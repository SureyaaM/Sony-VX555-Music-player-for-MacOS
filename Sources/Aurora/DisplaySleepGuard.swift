// DisplaySleepGuard.swift — keep the display awake while music plays
//
// Takes IOKit power assertions while a track is playing and releases them on
// pause/stop, so the display never falls asleep mid-song while an idle
// machine can still sleep normally. (User-initiated sleep — lid close, power
// button — is unaffected.)
//
// The official movie-grade type (PreventDisplaySleep) is requested first.
// Some macOS releases refuse it for ordinary apps (kIOReturnUnsupported);
// in that case the same behavior is composed from the two types that are
// always honored:
//   • PreventUserIdleDisplaySleep — the display stays on while the user is
//     active, and
//   • a periodically re-armed UserIsActive claim (the standard `caffeinate -u`
//     mechanism) — keeps the display's idle timer from ever completing
//     mid-track, even if the user walks away.
import Foundation
import IOKit
import IOKit.pwr_mgt

final class DisplaySleepGuard {
    private var idleDisplayID: IOPMAssertionID = 0
    private var activityID: IOPMAssertionID = 0
    private var rearmTimer: Timer?
    private var active = false

    /// Create the assertions while `active` (playing), release them otherwise.
    func setActive(_ active: Bool) {
        // Dev/test escape: AURORA_NO_GUARD=1 skips the power assertions so
        // scripted runs never wake the display.
        guard ProcessInfo.processInfo.devEnv("AURORA_NO_GUARD") == nil else { return }
        if active, !self.active { arm() }
        if !active, self.active { disarm() }
    }

    private func arm() {
        active = true
        var id: IOPMAssertionID = 0
        let result = IOPMAssertionCreateWithName(
            "PreventDisplaySleep" as CFString,
            IOPMAssertionLevel(1),   // kIOPMAssertionOn
            "Aurora is playing music" as CFString,
            &id)
        if result == kIOReturnSuccess {
            idleDisplayID = id
            SpectrumAnalyzer.debugLog("AURORA display-assertion: PreventDisplaySleep (movie-grade) id=\(id)")
            return
        }
        SpectrumAnalyzer.debugLog(String(
            format: "AURORA display-assertion: PreventDisplaySleep refused (0x%x) — composing fallback",
            UInt32(truncatingIfNeeded: result)))
        // The display stays on while there is user activity…
        var idle: IOPMAssertionID = 0
        let r2 = IOPMAssertionCreateWithName(
            "PreventUserIdleDisplaySleep" as CFString,
            IOPMAssertionLevel(1),
            "Aurora is playing music" as CFString,
            &idle)
        if r2 == kIOReturnSuccess { idleDisplayID = idle }
        // …and user activity is claimed continuously, so the idle timer
        // never completes even if the user is away. 25 s re-arm (with the
        // 120 s claim below): the claim is always younger than its timeout,
        // i.e. a continuous activity stream for the duration of the playback
        // (exactly what a `caffeinate -u` loop provides). 25 s — not 60 —
        // because the SCREEN SAVER runs on the same idle clock, and its
        // "start after" can be as low as 1 min: a 60 s cadence can slip
        // past a 1-min saver between re-arms.
        rearmActivity()
        rearmTimer = Timer.scheduledTimer(withTimeInterval: 25, repeats: true) { [weak self] _ in
            self?.rearmActivity()
        }
    }

    /// 120 s claim, re-armed every 25 s: always an activity claim younger
    /// than its timeout, i.e. a continuous activity stream for the duration
    /// of the playback (exactly what a `caffeinate -u` loop provides).
    private func rearmActivity() {
        if activityID != 0 {
            IOPMAssertionRelease(activityID)
            activityID = 0
        }
        var id: IOPMAssertionID = 0
        let result = IOPMAssertionCreateWithDescription(
            "UserIsActive" as CFString,
            "Aurora is playing music" as CFString,
            nil, nil, nil,
            120,
            kIOPMAssertionTimeoutActionRelease as CFString,
            &id)
        if result == kIOReturnSuccess {
            activityID = id
            SpectrumAnalyzer.debugLog("AURORA display-assertion: activity re-armed id=\(id)")
        } else {
            SpectrumAnalyzer.debugLog(String(
                format: "AURORA display-assertion: activity re-arm failed (0x%x)",
                UInt32(truncatingIfNeeded: result)))
        }
    }

    private func disarm() {
        active = false
        rearmTimer?.invalidate()
        rearmTimer = nil
        if activityID != 0 { IOPMAssertionRelease(activityID); activityID = 0 }
        if idleDisplayID != 0 { IOPMAssertionRelease(idleDisplayID); idleDisplayID = 0 }
        SpectrumAnalyzer.debugLog("AURORA display-assertion: released")
    }

    deinit {
        rearmTimer?.invalidate()
        if activityID != 0 { IOPMAssertionRelease(activityID) }
        if idleDisplayID != 0 { IOPMAssertionRelease(idleDisplayID) }
    }
}
