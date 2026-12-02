// Spectrum.swift — real-time 25-band spectrum + gravity-peak physics
//
// Runs a real-signal forward FFT via vDSP_fft_zrop (Accelerate) over a
// 2048-sample Hann-windowed mono window, then folds the per-bin magnitudes
// into 25 log-spaced frequency bands. A full FFT (rather than a DFT to 25
// centers) means a tone at ANY frequency within a band lights that band,
// which is what real music needs.
//
// New-SDK (macOS 26/27, Swift 6.4) vDSP API notes — verified empirically:
//   • vDSP_create_fftsetup takes LOG2(n): create with 11, not 2048, and
//     returns the opaque `FFTSetup` type (the old `fft_complex_setup_t`
//     and `_DSPcomplex` types no longer exist).
//   • vDSP_fft_zrop is out-of-place with an explicit direction and takes a
//     `DSPSplitComplex` (two pointers). The coerced real input h is built
//     from the split: h[2j] = realp[j], h[2j+1] = imagp[j] — so for a
//     contiguous in-order signal W, realp = even samples, imagp = odd
//     samples (the classic vDSP_vint de-interleave helper was removed from
//     the new SDK, so this is a plain loop).
//   • The forward transform is SCALED BY 2 relative to the plain unnormal-
//     ized DFT (documented "scale = 2"), and the output is in NATURAL
//     order: slot 0 packs DC (realp[0]) + Nyquist (imagp[0]), slot k
//     (1…N/2−1) holds H[k]. A refAmp-amplitude on-bin tone with periodic
//     Hann (coherent gain 0.5) therefore peaks at 2·0.5·N·refAmp = N·refAmp
//     == norm → 0 dB. All of this was verified empirically against the
//     hand-rolled FFT (see tools/fft_test.swift).
// If the setup cannot be created, a hand-rolled Cooley–Tukey FFT (magnitudes
// doubled to match the vDSP scale) runs as the fallback.
import Foundation
import AVFoundation
import QuartzCore
import Accelerate

/// Owns the per-band values (0…1) and the peak-block state.
/// Audio taps feed `push` (background analysis queue); the UI reads
/// `displayBands`/`peaks` and calls `step` each frame.
final class SpectrumAnalyzer {
    static let bands = 25

    // Raw band energy, 0…1 (instant attack / smooth release). Owned by the
    // analysis queue; the UI never reads it directly.
    private var bands = [Float](repeating: 0, count: 25)

    // Snapshot of `bands`, taken under the lock inside `step()` — the surface
    // the UI draws. `step` is main-thread-only, so the UI read needs no lock.
    private(set) var displayBands = [Float](repeating: 0, count: 25)

    // Peak-block physics state, 0…1 of canvas height. Main-thread only.
    private(set) var peaks = [Double](repeating: 0, count: 25)
    private var peakVy = [Double](repeating: 0, count: 25)
    private var hangUntil = [CFTimeInterval](repeating: 0, count: 25)

    /// The loudest band right now (0…1) — the max of the displayed spectrum.
    /// Main-thread read (UI/diagnostics); safe because `displayBands` is only
    /// ever mutated inside `step()` on the main thread.
    var peak: Float { displayBands.max() ?? 0 }

    /// Highest peak-block level (0…1) — main-thread only (`peaks` is mutated
    /// in `step()`). Used by the visualizer's idle detection.
    var maxPeak: Double { peaks.max() ?? 0 }

    /// Latest RAW band level (0…1), read under the lock — the analysis queue
    /// updates it even while the UI timeline is paused, so the wake check sees
    /// audio that started before the next draw.
    var liveLevel: Float {
        lock.lock()
        defer { lock.unlock() }
        return bands.max() ?? 0
    }

    private let lock = NSLock()
    private let analysisQueue = DispatchQueue(label: "aurora.spectrum.analysis", qos: .userInitiated)

    // AURORA_DEBUG logging. `NSLog` content is privacy-redacted in the unified
    // log for GUI-launched apps, so AURORA_DEBUG_FILE additionally mirrors to
    // a plain file (works for both direct-exec and `open` launches).
    private static let logQueue = DispatchQueue(label: "aurora.debug.log")
    private static let logFile = ProcessInfo.processInfo.environment["AURORA_DEBUG_FILE"]

    static func debugLog(_ msg: String) {
        guard ProcessInfo.processInfo.isDebugHooked else { return }
        NSLog("%@", msg)
        if let path = logFile, let data = (msg + "\n").data(using: .utf8) {
            logQueue.async {
                // FileHandle(forWritingAtPath:) returns nil when the file does
                // not exist yet — create it on first use, otherwise every line
                // is silently dropped for GUI launches.
                if !FileManager.default.fileExists(atPath: path) {
                    try? data.write(to: URL(fileURLWithPath: path))
                    return
                }
                if let h = FileHandle(forWritingAtPath: path) {
                    h.seekToEndOfFile()
                    h.write(data)
                    h.closeFile()
                }
            }
        }
    }

    // Analysis window: a rolling buffer that always holds the newest samples.
    private let winSize = 2048
    private let log2Win = 11                   // log2(2048) — new SDK create_fftsetup takes LOG2(n)
    private let hopSize = 1024                 // analysis hop (audio frames) — half the window
    private let window: [Float]            // periodic Hann, winSize
    private var history = [Float]()        // accumulated mono (trimmed to winSize after each hop pass)

    // Reusable FFT buffers (analysisQueue only).
    //
    // `windowed` — the full in-order windowed frame (N samples).
    // `fftRe`/`fftIm` — the frame de-interleaved: realp = even samples,
    // imagp = odd samples — the exact input layout vDSP_fft_zrop coerces into
    // its real signal (h[2j] = realp[j], h[2j+1] = imagp[j]).
    // (The classic vDSP_vint/vDSP_vcopy helpers were removed from the new
    // SDK, so the de-interleave is a plain loop.)
    private var windowed = [Float](repeating: 0, count: 2048)
    private var fftRe = [Float](repeating: 0, count: 1024)
    private var fftIm = [Float](repeating: 0, count: 1024)
    private var mags = [Float](repeating: 0, count: 1024)

    // vDSP real-signal forward setup (not thread-safe; analysisQueue only).
    // New SDK: created with LOG2(winSize) and typed `FFTSetup`.
    private let fftSetup: FFTSetup?

    // Per-band raw-bin ranges, recomputed on sample-rate change.
    private var bandLo = [Int](repeating: 0, count: 25)
    private var bandHi = [Int](repeating: 0, count: 25)
    private var setupRate: Double = 0

    private let minHz: Double = 20.0
    private let maxHz: Double = 20_000.0
    private let refAmp: Double = 0.8          // this loudness maps to a full band
    private let dBRange: Float = 60           // 0 dB → full, −60 dB → 0
    /// Release time constant (seconds): bands decay toward their new value with
    /// τ = releaseTau, independent of buffer size → consistent snappy release.
    // VX555-inspired: slower, longer exponential falloff (~150–600 ms band
    // smoothing) instead of a snappier release.
    private let releaseTau: Double = 0.18

    init() {
        window = Self.periodicHann(winSize)
        // New-SDK vDSP takes LOG2(n) — 2^11 = 2048.
        fftSetup = vDSP_create_fftsetup(vDSP_Length(log2Win), FFTRadix(FFT_FORWARD))
    }

    deinit {
        if let s = fftSetup { vDSP_destroy_fftsetup(s) }
    }

    /// Periodic Hann window (no discontinuity across the analysis boundary).
    private static func periodicHann(_ n: Int) -> [Float] {
        var w = [Float](repeating: 0, count: n)
        let nf = Float(n)
        for k in 0..<n { w[k] = 0.5 * (1 - Float(cos(2 * .pi * Float(k) / nf))) }
        return w
    }

    /// Set up the per-band bin ranges for a sample rate (once per rate change).
    func ensureSetup(sampleRate: Double) {
        guard sampleRate > 0, abs(sampleRate - setupRate) > 0.5 else { return }
        setupRate = sampleRate
        lock.lock(); defer { lock.unlock() }
        let half = winSize / 2
        let ns = Double(winSize)
        for b in 0..<Self.bands {
            let flo = minHz * pow(maxHz / minHz, Double(b) / Double(Self.bands))
            let fhi = minHz * pow(maxHz / minHz, Double(b + 1) / Double(Self.bands))
            let bLo = max(0, Int((flo * ns / sampleRate).rounded(.down)))
            let bHi = min(half - 1, max(bLo + 1, Int((fhi * ns / sampleRate).rounded(.up))))
            bandLo[b] = bLo
            bandHi[b] = bHi
        }
    }

    /// Install a tap on any audio node (called by the playback engine).
    /// The tap callback runs on the REAL-TIME audio thread, so it only does the
    /// cheap mono downmix here and hands off the FFT work to a background queue.
    /// NOTE: Core Audio ignores the requested tap buffer size and delivers the
    /// engine's render quantum (often 4800 frames / 100 ms), so the UPDATE RATE
    /// is decoupled from the tap in `push` by hopping — the analysis always
    /// advances hopSize frames at a time, whatever size the tap delivered.
    func installTap(on node: AVAudioNode) {
        let format = node.outputFormat(forBus: 0)
        // Do NOT gate on sampleRate > 0 here: before the engine starts the
        // output format can report 0, and that used to silently leave the band
        // ranges unset (everything mapped to the DC bin → a flat visualizer).
        // We re-derive the rate from each real buffer in `push` instead.
        guard format.channelCount >= 1 else { return }
        node.removeTap(onBus: 0)   // idempotent: safe if called more than once
        node.installTap(onBus: 0, bufferSize: AVAudioFrameCount(hopSize), format: format) { [weak self] buffer, _ in
            guard let self, buffer.frameLength > 0, let ch = buffer.floatChannelData else { return }
            let frames = Int(buffer.frameLength)
            let chCount = Int(buffer.format.channelCount)
            var mono = [Float](repeating: 0, count: frames)
            if chCount >= 2 {
                for k in 0..<frames { mono[k] = (ch[0][k] + ch[1][k]) * 0.5 }
            } else {
                for k in 0..<frames { mono[k] = ch[0][k] }
            }
            if ProcessInfo.processInfo.isDebugHooked {
                var peak: Float = 0
                for k in 0..<frames { if abs(mono[k]) > peak { peak = abs(mono[k]) } }
                Self.debugLog(String(format: "AURORA tap peak=%.4f rate=%.0f", peak, buffer.format.sampleRate))
            }
            // The delivered buffer always carries a valid rate (post-resample),
            // so this is the reliable source of truth for the band mapping.
            self.analysisQueue.async { self.push(mono, sampleRate: buffer.format.sampleRate) }
        }
    }

    /// Feed one mono buffer (analysisQueue only). Accumulates a rolling stream
    /// and, because Core Audio delivers the engine's render quantum (often
    /// 4800 frames / 100 ms per tap push), HOPS through it: each hop advances
    /// hopSize frames and analyzes a window, so one push yields several band
    /// updates (≈ 50 Hz effective at 48 kHz) instead of one.
    /// `sampleRate` comes from the delivered buffer (always valid once audio
    /// flows) and is used to (re)map the 25 bands the first time a real rate
    /// arrives.
    func push(_ mono: [Float], sampleRate: Double = 0) {
        guard !mono.isEmpty else { return }
        // A 0 rate (device not yet ready at install time) is a known hazard that
        // used to leave every band on the DC bin → a flat visualizer; fall back
        // to the engine's working rate.
        let rate = sampleRate > 0 ? sampleRate : 48_000
        ensureSetup(sampleRate: rate)   // idempotent per rate
        lock.lock(); defer { lock.unlock() }

        history.append(contentsOf: mono)
        if history.count > winSize + hopSize * 8 {
            history.removeFirst(history.count - (winSize + hopSize * 8))
        }
        guard history.count >= winSize else { return }   // still ramping up

        // Time-constant release: the per-hop decay fraction is a function of
        // hop duration, so perceived release speed is independent of whatever
        // size the tap happened to deliver.
        let dt = Double(hopSize) / rate
        let k = Float(1 - exp(-dt / releaseTau))

        // Analyze the newest window plus up to 8 earlier hop positions, oldest
        // first, so the bands walk forward in time.
        let newest = history.count - winSize
        let extra = min(8, max(0, newest / hopSize))
        var hops = 0
        for i in stride(from: extra, through: 0, by: -1) {
            analyzeWindow(at: newest - i * hopSize, k: k)
            hops += 1
        }
        if history.count > winSize {
            history.removeFirst(history.count - winSize)
        }

        if ProcessInfo.processInfo.isDebugHooked {
            let mn = bands.min() ?? 0, mx = bands.max() ?? 0
            let distinct = Set(bands.map { Int(($0 * 1000).rounded()) }).count
            Self.debugLog(String(format: "AURORA push rate=%.1f frames=%d hist=%d hops=%d bands min=%.3f max=%.3f distinct=%d",
                                  rate, mono.count, history.count, hops, mn, mx, distinct))
        }
    }

    /// One FFT over the windowed sample range `history[offset ..< offset+winSize]`
    /// (analysisQueue only, lock held) — de-interleave, transform, bands.
    private func analyzeWindow(at offset: Int, k: Float) {
        let half = winSize / 2
        history.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            vDSP_vmul(base.advanced(by: offset), 1, window, 1, &windowed, 1, vDSP_Length(winSize))
        }
        // De-interleave: vDSP_fft_zrop expects realp = even samples,
        // imagp = odd samples (h[2j] = realp[j], h[2j+1] = imagp[j]).
        for j in 0..<half {
            fftRe[j] = windowed[2 * j]
            fftIm[j] = windowed[2 * j + 1]
        }
        runFFT()

        // Normalization: vDSP's forward real transform applies a ×2 scale, so
        // with periodic Hann (coherent gain 0.5) a refAmp tone peaks at
        // 2·0.5·N·refAmp = N·refAmp == norm → 0 dB.
        let norm = Float(winSize) * Float(refAmp)
        for b in 0..<Self.bands {
            var maxMag: Float = 0
            for kk in bandLo[b]...bandHi[b] {
                if mags[kk] > maxMag { maxMag = mags[kk] }
            }
            let lin = max(maxMag / norm, 1e-3)
            let dB = 20 * log10(lin)
            // VX555-inspired: after the dB mapping, apply a gentle gamma ease
            // (pow < 1 lifts the quiet-band region upward) — strictly still a
            // dB log mapping, just smoother to read with few bands.
            var v = powf(max(0, 1 + dB / dBRange), 0.8)
            v = max(0, min(1, v))
            if v > bands[b] {
                bands[b] = v                                    // instant attack
            } else {
                bands[b] += (v - bands[b]) * k                 // smooth release
            }
        }
    }

    /// Run the FFT over the windowed frame and fill `mags[0…winSize/2−1]`.
    /// Prefers vDSP_fft_zrop (real in → natural-order out); falls back to the
    /// hand-rolled FFT when the setup could not be created.
    private func runFFT() {
        let half = winSize / 2
        if let s = fftSetup {
            fftRe.withUnsafeMutableBufferPointer { rb in
                fftIm.withUnsafeMutableBufferPointer { ib in
                    var split = DSPSplitComplex(realp: rb.baseAddress!, imagp: ib.baseAddress!)
                    vDSP_fft_zrop(s, &split, 1, &split, 1, vDSP_Length(log2Win),
                                  FFTDirection(FFT_FORWARD))
                    vDSP_zvabs(&split, 1, &mags, 1, vDSP_Length(half))
                }
            }
            // zvabs computes sqrt(real² + imag²); slot 0 packs DC + Nyquist, so
            // re-derive slot 0 as DC alone (band 0 only ever needs DC — the
            // Nyquist bin is unused, since bandHi is capped at N/2−1).
            mags[0] = abs(fftRe[0])
        } else {
            // Fallback: hand-rolled FFT over the in-order frame. The vDSP path
            // carries a ×2 scale vs the plain unnormalized DFT, so double the
            // fallback magnitudes to keep the two paths on the same norm.
            var re = windowed
            var im = [Float](repeating: 0, count: winSize)
            Self.fft(&re, &im)
            for k in 0..<half {
                mags[k] = 2 * Float((re[k] * re[k] + im[k] * im[k]).squareRoot())
            }
        }
    }

    /// In-place, iterative, radix-2 Cooley–Tukey FFT (decimation in time) —
    /// the fallback for when the vDSP setup is unavailable.
    static func fft(_ re: inout [Float], _ im: inout [Float]) {
        let n = re.count
        guard n > 1, n & (n - 1) == 0 else { return }   // must be a power of two

        // Bit-reversal permutation of the INPUT (standard iterative radix-2 DIT:
        // bit-reversed input + butterflies → natural-order output).
        var j = 0
        for i in 1..<n {
            var bit = n >> 1
            while j & bit != 0 { j ^= bit; bit >>= 1 }
            j ^= bit
            if i < j {
                re.swapAt(i, j)
                im.swapAt(i, j)
            }
        }

        // Butterfly stages; all weights are Float so every op is Float.
        var len = 2
        while len <= n {
            let ang = -2 * Double.pi / Double(len)
            let wlenR = Float(cos(ang))
            let wlenI = Float(sin(ang))
            let half = len >> 1
            var i = 0
            while i < n {
                var wr: Float = 1
                var wi: Float = 0
                for k in 0..<half {
                    let a = i + k
                    let b = i + k + half
                    let tr = wr * re[b] - wi * im[b]
                    let ti = wr * im[b] + wi * re[b]
                    re[b] = re[a] - tr
                    im[b] = im[a] - ti
                    re[a] += tr
                    im[a] += ti
                    let nwr = wr * wlenR - wi * wlenI
                    wi = wr * wlenI + wi * wlenR
                    wr = nwr
                }
                i += len
            }
            len <<= 1
        }
    }

    // MARK: Gravity-peak physics — called from the UI once per frame

    /// Advance the physics by `dt` seconds (frame-rate independent: the UI
    /// drives this from the display refresh, 60 Hz or 120 Hz ProMotion).
    /// `accel` is in points per 60Hz-frame² (the user's setting); it is scaled
    /// to the actual dt so the fall speed is identical at any refresh rate.
    /// hangMs: how long a peak holds in the air before falling.
    func step(height: CGFloat, hangMs: Double, accel: Double, dt: Double) {
        lock.lock()
        displayBands = bands
        lock.unlock()
        let now = CACurrentMediaTime()
        guard height > 1 else { return }
        // Express the step in "60 Hz frames" (clamped so a stalled app that
        // resumes with a huge dt doesn't fling the peaks).
        let dtN = min(dt, 1.0 / 15.0) * 60.0
        let accelPts = accel / Double(height)
        for i in 0..<Self.bands {
            let r = Double(displayBands[i])
            if r > peaks[i] {
                peaks[i] = r                          // rise is instant
                peakVy[i] = 0
                hangUntil[i] = now + hangMs / 1000   // start the hang
            } else if peaks[i] - r > 0.004 {
                if now >= hangUntil[i] {             // hang expired: accelerate down
                    peakVy[i] += accelPts * dtN
                    peaks[i] -= peakVy[i] * dtN
                    if peaks[i] <= r {               // collision: rest on column
                        peaks[i] = r
                        peakVy[i] = 0
                    }
                }
            } else {
                peaks[i] = r
                peakVy[i] = 0
            }
        }
    }
}
