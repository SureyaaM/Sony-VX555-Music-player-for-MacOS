// PlaybackEngine.swift — AVAudioEngine with two crossfade channels.
//
// Architecture (macOS): two AVAudioPlayerNodes, each into its own
// AVAudioMixerNode, both into the mainMixerNode. The spectrum taps the
// mainMixer, so it sees the mixed (crossfaded) signal. Per-channel mixers
// give independent volume for the crossfade ramp; the mainMixer is the master.
//
// AVPlayer cannot be an engine node (it routes straight to the system), so it
// is not usable here — AVAudioPlayerNode is what decodes audio into the graph.
//
// Crossfades ramp PER CHANNEL (each channel owns its ramp timer), so the two
// sides of a blend always move together. A segment is "ended" only when its
// data fully played back; a reschedule/stop fires stale completions that are
// rejected via a per-channel segment id.
import AVFoundation
import Foundation

/// One crossfade channel: an AVAudioPlayerNode into a per-channel mixer.
final class Channel {
    let player = AVAudioPlayerNode()
    let mixer  = AVAudioMixerNode()
    var file: AVAudioFile?
    var sampleRate: Double = 44100
    var onFinished: (() -> Void)?

    /// Base position (file seconds) of the current segment.
    private var posBase: Double = 0
    /// Wall-clock instant the current playback (re)started. Position while
    /// playing = posBase + (now - clockRef). Deliberately NOT derived from
    /// `playerTime(forNodeTime: lastRenderTime)`: right after a (re)schedule
    /// that readout is a race — it briefly still reflects the PREVIOUS
    /// segment (or a rate-mismatched conversion), so the transport time and
    /// knob snapped back to the start even though the audio was at the seek
    /// target. A monotonic wall clock is immune to all of that.
    private var clockRef: CFTimeInterval = CACurrentMediaTime()

    /// Current playback position in FILE seconds.
    var time: Double {
        var t = posBase
        if player.isPlaying {
            t += CACurrentMediaTime() - clockRef
        }
        if let file, file.processingFormat.sampleRate > 0 {
            let dur = Double(file.length) / file.processingFormat.sampleRate
            return max(0, min(dur, t))
        }
        return max(0, t)
    }

    /// Call right before `player.pause()` — freeze the position and mark the
    /// segment as interrupted (a completion fired by this pause must not be
    /// treated as a natural EOF).
    func notePaused() { posBase = time; interruptedSinceSchedule = true }
    /// Call right before `player.play()` — restart the clock and clear the
    /// interruption flag (the segment is playing again, not stopped by intent).
    func noteResumed() { clockRef = CACurrentMediaTime(); interruptedSinceSchedule = false }
    /// Call when a hard stop tears down playback without rescheduling (queue
    /// exhausted). A completion fired from this stop is an intentional end, not
    /// a natural EOF — reject it downstream.
    func noteHardStop() { interruptedSinceSchedule = true }

    /// True once the currently-scheduled segment's data has fully played back.
    /// Lets the engine tell a natural track end from a channel being reloaded.
    private(set) var dataEnded = false

    /// Set when a user action (pause/hard stop) interrupts playback since the last
    /// schedule. AVAudioPlayerNode's completion callback is documented to fire on
    /// "file completely played OR player stopped", and Apple notes it can fire
    /// prematurely / spuriously — a completion that arrives while we interrupted
    /// playback (or far from the end of the file) must NOT be treated as a natural
    /// EOF. Reset by every schedule()/noteResumed(); set by notePaused() and
    /// noteHardStop(). Main thread only (all callers are on main).
    private var interruptedSinceSchedule = false

    /// Bumped on every (re)schedule. `player.stop()` may fire a completion for
    /// the superseded segment; that callback captures the OLD id and is rejected.
    /// The completion handler runs on the Core Audio render thread while the id
    /// is bumped on the main thread, so every read and write goes through the
    /// lock (an unsynchronized Int touched by two threads is undefined behavior).
    private var segmentID = 0
    private let segmentLock = NSLock()

    /// Next segment id, monotonic (a fresh schedule always wins). Main thread.
    /// `@discardableResult`: `endSegment` calls it purely to bump the id (so a
    /// stale completion is rejected) and ignores the returned value.
    @discardableResult
    private func nextSegmentID() -> Int {
        segmentLock.lock(); defer { segmentLock.unlock() }
        segmentID += 1
        return segmentID
    }

    /// Whether `id` is still the current segment. May be called from the audio
    /// thread (inside the scheduleSegment completion handler).
    private func isCurrentSegment(_ id: Int) -> Bool {
        segmentLock.lock(); defer { segmentLock.unlock() }
        return segmentID == id
    }

    /// 60 Hz volume-ramp timer for this channel (ramps run per channel so a
    /// crossfade fades both sides independently).
    private var rampTimer: Timer?

    deinit { rampTimer?.invalidate() }

    private var currentSegmentID: Int {
        segmentLock.lock(); defer { segmentLock.unlock() }
        return segmentID
    }

    /// Tolerance (seconds) for "near EOF" — generous enough to cover render lag,
    /// tight enough that a completion fired seconds into the track is rejected.
    private func endTolerance(_ duration: Double) -> Double { max(1.0, min(5.0, duration * 0.05)) }

    private func fileDuration() -> Double? {
        guard let file, file.processingFormat.sampleRate > 0 else { return nil }
        let d = Double(file.length) / file.processingFormat.sampleRate
        return d > 0 ? d : nil
    }

    private func debugLogReject(reason: String, position: Double, duration: Double?) {
        if ProcessInfo.processInfo.isDebugHooked {
            SpectrumAnalyzer.debugLog(String(format: "AURORA endSegment REJECTED (%@ pos=%.2f dur=%.1f playing=%@)",
                              reason, position, duration ?? -1, player.isPlaying ? "yes" : "no"))
        }
    }

    /// The scheduled segment's data has fully played back — but only accept it
    /// when it really looks like a natural EOF (no user interruption since the
    /// schedule, and position close to the end of the file). Otherwise log and
    /// leave everything playing: AVAudioPlayerNode can deliver this completion
    /// early/spuriously (Apple docs / issue #6209), and treating that as a real
    /// EOF would phantom-advance the queue mid-track. Main thread only.
    private func endSegment() {
        // Idempotent: AVFoundation can deliver the completion more than once
        // for the same segment (a double-fire would advance the queue twice
        // and "skip" a song at random).
        guard !dataEnded else { return }
        let duration = fileDuration()
        if interruptedSinceSchedule {
            debugLogReject(reason: "interrupted since schedule (pause/hard stop)", position: time, duration: duration)
            return
        }
        guard let dur = duration else { return }   // no file to compare against — leave playing
        if time < max(0, dur - endTolerance(dur)) {
            debugLogReject(reason: "far from EOF (position sanity)", position: time, duration: dur)
            return
        }
        cancelRamp()
        dataEnded = true
        // Bump the id FIRST so a completion fired by the stop() below is seen
        // as stale and rejected (no double onFinished → no phantom advance).
        nextSegmentID()
        // A finished AVAudioPlayerNode keeps reporting isPlaying == true even
        // after its data is exhausted — without this stop, the transport shows
        // a pause button and a time counter that runs away forever (16:13 /
        // -0:00), and controls look broken.
        player.stop()
        onFinished?()
    }

    /// Watchdog for natural EOF — called from the engine's position-refresh tick.
    /// Catches a genuine track end even if AVAudioPlayerNode never re-delivers its
    /// completion after an early/spurious callback was rejected, so the queue always
    /// advances at natural EOF by wall clock too (never mid-track).
    func naturalEndIfReached() {
        guard !dataEnded, let file else { return }
        if interruptedSinceSchedule { return }   // user-interrupted: not a natural EOF
        let duration = Double(file.length) / file.processingFormat.sampleRate
        guard duration > 0 else { return }
        guard time >= max(0, duration - endTolerance(duration)) else { return }
        cancelRamp()
        dataEnded = true
        nextSegmentID()   // stale completions rejected (same as endSegment)
        player.stop()
        onFinished?()
    }

    /// Schedule `file` from `seconds`; start playback when `autoplay`.
    private func schedule(_ file: AVAudioFile, from seconds: Double, autoplay: Bool = true) {
        sampleRate = file.processingFormat.sampleRate
        let start = AVAudioFramePosition(max(0, seconds * sampleRate))
        let remaining = AVAudioFrameCount(max(0, file.length - start))
        cancelRamp()
        dataEnded = false
        interruptedSinceSchedule = false   // fresh segment — any prior interruption is stale
        let id = nextSegmentID()
        player.stop()   // may fire a completion for the old segment → stale, rejected
        player.scheduleSegment(file, startingFrame: start, frameCount: remaining,
                               at: nil, completionCallbackType: .dataPlayedBack) { [weak self] status in
            guard let self else { return }
            if ProcessInfo.processInfo.isDebugHooked {
                SpectrumAnalyzer.debugLog(String(format: "AURORA seg done id=%d cur=%d status=%@ playing=%@", id, self.currentSegmentID, String(describing: status), self.player.isPlaying ? "yes" : "no"))
            }
            guard self.isCurrentSegment(id) else { return }   // stale callback
            DispatchQueue.main.async { self.endSegment() }
        }
        posBase = seconds
        clockRef = CACurrentMediaTime()
        if autoplay { player.play() }
    }

    /// Load `file`, play from `seconds`.
    func load(_ file: AVAudioFile, from seconds: Double) {
        self.file = file
        schedule(file, from: seconds)
    }

    /// Reschedule from `seconds` (used for seek). Keeps the play/pause state —
    /// scrubbing a paused track stays paused (Spotify behavior).
    func seek(to seconds: Double, playing: Bool) {
        guard let file else { return }
        schedule(file, from: seconds, autoplay: playing)
    }

    /// Linear volume ramp on this channel's mixer, at 60 Hz (main thread).
    func ramp(to target: Float, over secs: Double) {
        cancelRamp()
        if ProcessInfo.processInfo.isDebugHooked {
            SpectrumAnalyzer.debugLog(String(format: "AURORA ramp start target=%.2f over=%.2f isMain=%d cur=%.2f",
                                       target, secs, Thread.isMainThread ? 1 : 0, mixer.volume))
        }
        guard secs > 0.01 else { mixer.volume = target; return }
        let steps = max(2, Int(secs * 60))
        let start = mixer.volume
        var i = 0
        rampTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] t in
            guard let self else { t.invalidate(); return }
            i += 1
            let f = min(1, Double(i) / Double(steps))
            self.mixer.volume = start + (target - start) * Float(f)
            if i == 1, ProcessInfo.processInfo.isDebugHooked {
                SpectrumAnalyzer.debugLog(String(format: "AURORA ramp first step isMain=%d vol=%.3f", Thread.isMainThread ? 1 : 0, self.mixer.volume))
            }
            if f >= 1 { t.invalidate() }
        }
    }

    func cancelRamp() {
        rampTimer?.invalidate()
        rampTimer = nil
    }
}

final class PlaybackEngine: ObservableObject {
    @Published private(set) var isPlaying = false
    @Published private(set) var currentTime: Double = 0
    @Published private(set) var duration: Double = 0

    /// Fired on the main queue when the ACTIVE track's data ends.
    var onTrackFinished: (() -> Void)?

    private let engine = AVAudioEngine()
    private let channelA = Channel()
    private let channelB = Channel()
    private var active: Channel!
    private var spectrum: SpectrumAnalyzer?

    init(spectrum: SpectrumAnalyzer? = nil) {
        self.spectrum = spectrum
        active = channelA
        configure()
    }

    /// Wire the spectrum analyzer to the main-mixer tap (call after the analyzer exists).
    func attachSpectrum(_ s: SpectrumAnalyzer) {
        spectrum = s
        s.installTap(on: engine.mainMixerNode)
    }

    private func configure() {
        // Bootstrap wiring with the (placeholder) pre-start format: the engine
        // refuses to start an unconnected graph. These are re-connected below
        // with the REAL post-start format.
        let pre = engine.mainMixerNode.outputFormat(forBus: 0)
        for ch in [channelA, channelB] {
            engine.attach(ch.player)
            engine.attach(ch.mixer)
            engine.connect(ch.player, to: ch.mixer, format: pre)
            engine.connect(ch.mixer, to: engine.mainMixerNode, format: pre)
            ch.mixer.volume = (ch === channelA) ? 1 : 0
            ch.player.volume = 1
        }

        do { try engine.start() }
        catch { SpectrumAnalyzer.debugLog("Aurora: engine failed to start: \(error)") }

        // Start FIRST, then re-wire: before start the main-mixer output format
        // is a 44.1 kHz placeholder, but the device negotiates its real rate
        // at start time (often 48 kHz). Connections made with the pre-start
        // format leave the mixer inputs mismatched against the 48/96 kHz
        // output and Core Audio silently drops them — the engine runs but
        // renders total silence (and the post-start spectrum tap sees zeros).
        let fmt = engine.mainMixerNode.outputFormat(forBus: 0)
        for ch in [channelA, channelB] {
            engine.connect(ch.mixer, to: engine.mainMixerNode, format: fmt)
            // Placeholder: `play()` re-wires each channel's player with the
            // loaded file's own format (rate + channels) before scheduling.
            engine.connect(ch.player, to: ch.mixer, format: fmt)
        }
        spectrum?.installTap(on: engine.mainMixerNode)

        // End-of-track routing. `endSegment` already hops to main; the guard
        // makes a stale completion from a reloaded channel a no-op.
        for ch in [channelA, channelB] {
            ch.onFinished = { [weak self] in
                guard let self, self.active === ch, self.isPlaying else { return }
                self.onTrackFinished?()
            }
        }
    }

    /// Recompute the position readout. Reads the ACTIVE channel — the
    /// current song — not whichever side of a crossfade happens to be louder:
    /// during the first half of a blend the OLD song is still louder, and
    /// showing its time (under the new song's title) or deriving the blend
    /// handoff from it both read as broken transport behavior. The active
    /// channel's wall clock starts at 0:00 on every play, so the readout
    /// always tracks the song the user is looking at.
    func refreshTime() {
        if isPlaying, let a = active, a.file != nil {
            currentTime = a.time
            // Natural-EOF watchdog (wall clock) — belt-and-braces next to the flaky
            // completion callback; it can only fire near the end of the file and never
            // while paused/interrupted, so it cannot phantom-advance mid-track.
            a.naturalEndIfReached()
        }
        objectWillChange.send()
    }

    // MARK: Public transport

    /// Play `url` on the inactive channel, fading it in over `fade` seconds and
    /// fading the current channel out over the same span (a crossfade). With
    /// `fade == 0` the current channel is muted immediately (a hard cut).
    /// `AVAudioEngine` can stop on its own (output-device changes, sample-rate
    /// renegotiation, a failed `start()` after an interruption). A `player.play()`
    /// on a stopped engine looks active but renders silence — so every transport
    /// entry point re-arms the engine first.
    private func ensureEngineRunning() {
        guard !engine.isRunning else { return }
        SpectrumAnalyzer.debugLog("AURORA engine not running — restarting")
        do {
            try engine.start()
            // Re-negotiate formats after a cold start (pre-start formats are
            // stale until the device commits its rate).
            let fmt = engine.mainMixerNode.outputFormat(forBus: 0)
            for ch in [channelA, channelB] {
                engine.connect(ch.mixer, to: engine.mainMixerNode, format: fmt)
            }
        } catch {
            SpectrumAnalyzer.debugLog("Aurora: engine restart failed: \(error)")
        }
    }

    func play(url: URL? = nil, fade: Double = 0) {
        guard let url else { ensureEngineRunning(); resume(); return }
        ensureEngineRunning()
        guard let file = try? AVAudioFile(forReading: url) else {
            SpectrumAnalyzer.debugLog("Aurora: could not read \(url.path)")
            return
        }
        let old = active
        let new = (old === channelA) ? channelB : channelA
        new.file = file
        // Re-wire with the FILE's own format (rate + channel count) so the
        // player always renders what it's scheduled; the channel mixer up- or
        // down-mixes and resamples to the device rate on the way to the main
        // mixer. (A player connected to a fixed 48 kHz stereo format and fed a
        // 44.1 kHz mono file renders silence — channel-count mismatch.)
        engine.connect(new.player, to: new.mixer, format: file.processingFormat)
        new.mixer.volume = 0
        new.load(file, from: 0)   // load() cancels any stale ramp, stops, reschedules
        duration = Double(file.length) / file.processingFormat.sampleRate

        if fade > 0.01 {
            new.ramp(to: 1, over: fade)
            if let old, old.file != nil, !old.dataEnded {
                old.ramp(to: 0, over: fade)
            }
        } else {
            new.mixer.volume = 1
            if let old, old.file != nil, !old.dataEnded {
                old.cancelRamp()
                old.mixer.volume = 0
            }
        }

        active = new
        isPlaying = true
        currentTime = 0
        objectWillChange.send()
    }

    func pause() {
        for ch in [channelA, channelB] {
            if ch.file != nil, !ch.dataEnded, ch.player.isPlaying {
                ch.notePaused()
                ch.player.pause()
            }
        }
        if isPlaying { SpectrumAnalyzer.debugLog("AURORA pause") }
        isPlaying = false
        objectWillChange.send()
    }

    func resume() {
        ensureEngineRunning()
        var resumed = false
        for ch in [channelA, channelB] {
            if ch.file != nil, !ch.dataEnded, !ch.player.isPlaying {
                ch.noteResumed()
                ch.player.play()
                resumed = true
            }
        }
        if resumed { SpectrumAnalyzer.debugLog("AURORA resume") }
        guard resumed else { return }
        isPlaying = true
        objectWillChange.send()
    }

    /// Called when the queue is exhausted: clear ALL playback state so the
    /// transport reads as a fresh start — play triangle, 0:00, empty scrubber,
    /// nothing "playing". (A leftover isPlaying=true made the controls look
    /// broken afterwards.)
    func clearPlayback() {
        for ch in [channelA, channelB] {
            // Hard stop is an intentional end — any completion fired from this stop
            // must be rejected downstream (same guard as pause).
            ch.noteHardStop()
            if ch.player.isPlaying { ch.player.stop() }
        }
        currentTime = 0
        duration = 0
        if isPlaying { SpectrumAnalyzer.debugLog("AURORA pause") }
        isPlaying = false
        objectWillChange.send()
    }

    /// Seek the active channel (the current song). Targets `active` rather
    /// than whichever channel is louder: mid-crossfade the old song can still
    /// be the louder side, and seeking IT re-ignites the faded-out track
    /// (killing its fade-out ramp, rescheduling it at the seek point) while
    /// the song the user actually sees stays put — the scrubber snaps back
    /// and reads as "seek doesn't work after auto-advance".
    func seek(to seconds: Double) {
        guard let a = active, a.file != nil else { return }
        let target = max(0, min(max(0, duration), seconds))
        a.seek(to: target, playing: isPlaying)
        SpectrumAnalyzer.debugLog(String(format: "AURORA seek t=%.1f (dur=%.1f)", target, duration))
        currentTime = target
        objectWillChange.send()
    }

    func setVolume(_ v: Float) {
        engine.mainMixerNode.volume = min(1, max(0, v))
    }

    /// One-line graph state for AURORA_DEBUG silencing investigations.
    func diagString() -> String {
        func desc(_ ch: Channel, _ name: String) -> String {
            let pf = ch.player.outputFormat(forBus: 0)
            let mf = ch.mixer.outputFormat(forBus: 0)
            let last = ch.player.lastRenderTime
            let pt = last.flatMap { ch.player.playerTime(forNodeTime: $0) }
            let t = pt.map { Double($0.sampleTime) / max(1, $0.sampleRate) } ?? -1
            return "\(name): pFmt=\(Int(pf.sampleRate))/\(Int(pf.channelCount)) mFmt=\(Int(mf.sampleRate))/\(Int(mf.channelCount)) mVol=\(String(format: "%.2f", ch.mixer.volume)) playing=\(ch.player.isPlaying) t=\(String(format: "%.2f", t))"
        }
        let mf = engine.mainMixerNode.outputFormat(forBus: 0)
        return String(format: "MAIN rate=%.0f ch=%d vol=%.2f | %@ | %@ | running=%d",
                      mf.sampleRate, mf.channelCount, engine.mainMixerNode.volume,
                      desc(channelA, "A"), desc(channelB, "B"), engine.isRunning ? 1 : 0)
    }
}
