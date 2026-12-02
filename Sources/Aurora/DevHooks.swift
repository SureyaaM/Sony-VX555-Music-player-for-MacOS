// DevHooks.swift — developer/test environment variables, gated behind AURORA_DEBUG.
//
// The dev harness (aurora-dev.sh, quicktest.sh) drives the app by setting a
// handful of AURORA_* environment variables: which files to import, which rows
// to click, which folders to scan, where to store the library, and so on. Those
// variables let a scripted run do things an end user should never be able to do
// — import arbitrary files, replay scripted UI clicks, point the app at an
// arbitrary directory.
//
// So every one of them is read through `devEnv`, which returns nil unless
// AURORA_DEBUG is set. In a normal launch (double-clicking the app) AURORA_DEBUG
// is never present, which makes the entire dev surface dead code for real users.

import Foundation

extension ProcessInfo {
    /// True while the dev harness is driving the app (`AURORA_DEBUG` set).
    var isDebugHooked: Bool {
        environment["AURORA_DEBUG"] != nil
    }

    /// Reads a developer/test environment variable, returning nil unless
    /// `AURORA_DEBUG` is also set. The app reads `AURORA_DEBUG` the same way
    /// everywhere else; this keeps each individual hook (import, click replay,
    /// folder override, data-dir override, no-guard) from leaking into a normal
    /// user launch.
    func devEnv(_ key: String) -> String? {
        guard environment["AURORA_DEBUG"] != nil else { return nil }
        return environment[key]
    }
}
