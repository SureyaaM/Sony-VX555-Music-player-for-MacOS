// QueueManager.swift — the play queue and transport navigation.
//
// Owns the queue state (which songs, where we are, and the shuffle/repeat/
// blend decisions) plus the navigation logic (advance, next, previous, play,
// play-all). It depends on the playback engine (to actually render), the
// library (to record plays and read the active source list), and the settings
// (shuffle / repeat / blend).
//
// AppModel composes a QueueManager and forwards the public transport API onto
// it, so the UI keeps talking to a single `app` object. AppModel stays the
// orchestrator (it owns the sidebar source, the search-field focus, and the
// import panel); this is where the queue itself lives.
import Foundation
import Combine
import AVFoundation

final class QueueManager: ObservableObject {
    let engine: PlaybackEngine
    let library: LibraryModel
    let settings: VisualizerSettings

    /// Currently playing song (nil = idle).
    @Published var currentSong: Song?
    /// Songs queued through right now (the active source list).
    @Published var queue: [Song] = []
    /// Position in the queue.
    @Published var queueIndex: Int = 0
    /// Shuffled order of queue indices (used when shuffle is on).
    @Published var shuffleOrder: [Int] = []
    /// Transient error surfaced to the UI (e.g. a track that failed to read).
    @Published var errorMessage: String?
    /// Token for auto-clearing the error after a few seconds; each failure gets
    /// its own token so an older timer can't wipe a newer message.
    private var errorToken = UUID()

    /// True when a blend handoff has just fired (prevents the 0.1 s timer from
    /// immediately re-arming after play() resets it at the top).
    private var blendArmed = false

    /// Called at the start of every play (user pick or auto-advance). AppModel
    /// sets this to release the search field's focus so the Space key controls
    /// playback again — the queue never reaches back into AppModel for it.
    var onPlay: (() -> Void)?

    init(engine: PlaybackEngine,
         library: LibraryModel,
         settings: VisualizerSettings) {
        self.engine = engine
        self.library = library
        self.settings = settings
    }

    /// Full queue rebuild on an explicit source switch. `songs` is the list the
    /// user is currently viewing (AppModel passes its source list in — this type
    /// never reaches back into AppModel). Keeps the current song's position if
    /// it is still in the list, else starts at the top.
    func reloadQueue(_ songs: [Song]) {
        queue = songs
        if let current = currentSong, let i = songs.firstIndex(where: { $0.id == current.id }) {
            queueIndex = i
        } else {
            queueIndex = 0
        }
        rebuildShuffle()
    }

    /// Re-derive the queue after the library array has been replaced (a scan
    /// finished). CONSERVATIVE: song ids are stable per file, so
    ///   • current song still present + same song SET → adopt the fresh
    ///     instance, but keep the existing queue and index untouched (a scan
    ///     must never shuffle the queue out from under a click/advance),
    ///   • song SET changed (files added/removed) → rebuild, re-index to the
    ///     current song,
    ///   • current song vanished (file deleted) → keep the old queue; the
    ///     track keeps playing undisturbed.
    func resync(_ songs: [Song]) {
        if let current = currentSong {
            if let i = songs.firstIndex(where: { $0.id == current.id }) {
                currentSong = songs[i]
                let sameSet = queue.count == songs.count &&
                    Set(queue.map { $0.id }) == Set(songs.map { $0.id })
                if !sameSet {
                    queue = songs
                    queueIndex = i
                }
            }
        }
        if queue.isEmpty || currentSong == nil {
            queue = songs
            queueIndex = 0
        }
        rebuildShuffle()
    }

    /// Flip shuffle and rebuild the order immediately — keeping the current
    /// song at position 0 (rebuildShuffle already does this when turning it ON).
    func toggleShuffle() {
        settings.shuffle = !settings.shuffle
        rebuildShuffle()
    }

    // MARK: Navigation

    private func rebuildShuffle() {
        if settings.shuffle && !queue.isEmpty {
            var order = Array(0..<queue.count)
            if let cur = currentSong, let i = order.firstIndex(where: { queue[$0].id == cur.id }) {
                let first = order.remove(at: i)
                order.shuffle()
                order.insert(first, at: 0)
            } else {
                order.shuffle()
            }
            shuffleOrder = order
        } else {
            shuffleOrder = Array(0..<queue.count)
        }
    }

    var currentPosition: Int {
        if settings.shuffle, let cur = currentSong,
           let i = queue.firstIndex(where: { $0.id == cur.id }),
           let s = shuffleOrder.firstIndex(of: i) {
            return s
        }
        return queueIndex
    }

    func songAt(_ position: Int) -> Song? {
        guard !queue.isEmpty else { return nil }
        let pos = settings.shuffle && !shuffleOrder.isEmpty
            ? shuffleOrder[((position % shuffleOrder.count) + shuffleOrder.count) % shuffleOrder.count]
            : ((position % queue.count) + queue.count) % queue.count
        return queue[pos]
    }

    /// Called when the ACTIVE channel's data has fully played (the repeat-one
    /// case is handled by AppModel's track-end handler before this is reached).
    /// NOTE: the engine only routes the active channel's end events here (a
    /// crossfaded-out old channel is a no-op), so a blend handoff can never
    /// cause a double advance — do not add a blendArmed guard here.
    func advance() {
        if !queue.isEmpty, let song = currentSong, let next = resolveNext(after: song) {
            // queueIndex is set inside play() once the track validates — don't
            // advance it here (an unreadable track must leave all state untouched).
            if ProcessInfo.processInfo.isDebugHooked {
                SpectrumAnalyzer.debugLog(String(format: "AURORA advance %@ -> %@", song.title, next.title))
            }
            play(song: next)
        } else {
            if ProcessInfo.processInfo.isDebugHooked {
                SpectrumAnalyzer.debugLog("AURORA advance: queue exhausted, stopping")
            }
            currentSong = nil
            engine.clearPlayback()   // stops nodes, clears time/duration/isPlaying
            engine.setVolume(1)
        }
    }

    /// The track that should follow `song` under the current repeat mode (nil = queue exhausted).
    private func resolveNext(after song: Song) -> Song? {
        if settings.repeatMode == .one { return song }
        let next = currentPosition + 1
        if next < queue.count { return songAt(next) }
        return settings.repeatMode == .all ? songAt(0) : nil
    }

    /// If blend is on and the current track is about to end, start a crossfade
    /// into the next track now (this is what eliminates the silent gap).
    func checkBlendHandoff() {
        guard settings.blend, engine.isPlaying, !blendArmed,
              engine.duration > 0, let song = currentSong else { return }
        let remaining = engine.duration - engine.currentTime
        guard remaining > 0, remaining <= settings.blendSecs + 0.2 else { return }
        guard let next = resolveNext(after: song) else { return }
        if ProcessInfo.processInfo.isDebugHooked {
            SpectrumAnalyzer.debugLog("AURORA trigger=blend -> " + next.title)
        }
        play(song: next, fade: min(settings.blendSecs, max(0.1, remaining)))
        blendArmed = true   // play() resets the flag; re-assert it
    }

    func seek(to t: Double) {
        engine.seek(to: t)
        blendArmed = false
    }

    /// Show a transient error in the UI; clears itself after ~5 s (or earlier
    /// when the next successful play calls clearErrorMessage()).
    private func setErrorMessage(_ msg: String) {
        let token = UUID()
        errorToken = token
        errorMessage = msg
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self, self.errorToken == token else { return }
            self.errorMessage = nil
        }
    }

    /// Clear any pending error immediately (called on a successful play).
    private func clearErrorMessage() {
        errorToken = UUID()   // invalidate any scheduled auto-clear
        if errorMessage != nil { errorMessage = nil }
    }

    /// Play `song`, crossfading over `fade` when given. Records the play in the
    /// recently-played list and moves the queue index to it.
    func play(song: Song, fade: Double? = nil) {
        // Validate readability BEFORE touching any state (currentSong, the
        // recently-played list, queueIndex) — a corrupt/unreadable file must
        // leave the old track and all bookkeeping untouched.
        guard (try? AVAudioFile(forReading: song.url)) != nil else {
            let msg = "Couldn't read '\(song.title)' — file is unreadable"
            SpectrumAnalyzer.debugLog("Aurora: could not read \(song.url.path) (rejected in play())")
            setErrorMessage(msg)
            return
        }
        clearErrorMessage()
        onPlay?()   // AppModel: release the search field's focus (Spotify)
        library.recordPlayed(song)
        currentSong = song
        blendArmed = false
        if let i = queue.firstIndex(where: { $0.id == song.id }) { queueIndex = i }
        let f = fade ?? 0
        // Explicit picks (fade == nil) hard-cut to the new track — the Spotify
        // behavior. Crossfades happen only on auto-advance, which passes an
        // explicit fade. A crossfade on every click left the old song ringing
        // out under the new one (reads as "playing another song").
        if ProcessInfo.processInfo.isDebugHooked {
            SpectrumAnalyzer.debugLog(String(format: "AURORA play title=%@ queue=%d idx=%d", song.title, queue.count, queueIndex))
        }
        engine.play(url: song.url, fade: f)
    }

    func playAll(_ songs: [Song]) {
        if ProcessInfo.processInfo.isDebugHooked {
            SpectrumAnalyzer.debugLog("AURORA trigger=playall")
        }
        guard !songs.isEmpty else { return }
        queue = songs
        queueIndex = 0
        rebuildShuffle()
        if let first = songs.first { play(song: first) }
    }

    func playNext() {
        if ProcessInfo.processInfo.isDebugHooked {
            SpectrumAnalyzer.debugLog("AURORA trigger=next")
        }
        // Spotify behavior: at the END of the queue the next button does
        // nothing (repeat off) — songAt() modulo-wraps, so without this guard
        // the button silently restarted the queue at song 1 (the "next skips
        // several songs" W4-2 report).
        if currentPosition + 1 >= queue.count && settings.repeatMode != .all { return }
        if let s = songAt(currentPosition + 1) {
            play(song: s)   // queueIndex is set inside play() once the track validates
        }
    }

    func playPrevious() {
        if ProcessInfo.processInfo.isDebugHooked {
            SpectrumAnalyzer.debugLog("AURORA trigger=prev")
        }
        if engine.currentTime > 3 {
            seek(to: 0)
            return
        }
        let p = currentPosition - 1
        // Spotify behavior: at the START of the queue, previous restarts the
        // first song (never wraps to the end) unless repeating all.
        if p < 0 && settings.repeatMode != .all {
            seek(to: 0)
            return
        }
        if let s = songAt(p < 0 ? max(0, queue.count - 1) : p) {
            play(song: s)   // queueIndex is set inside play() once the track validates
        }
    }

    func togglePlayPause() {
        if ProcessInfo.processInfo.isDebugHooked {
            SpectrumAnalyzer.debugLog("AURORA trigger=togglepp current=" + (currentSong?.title ?? "nil") + " playing=" + (engine.isPlaying ? "1" : "0"))
        }
        if currentSong != nil {
            if engine.isPlaying { engine.pause() } else { engine.resume() }
        } else {
            if let first = songAt(0) { play(song: first) }
        }
    }
}
