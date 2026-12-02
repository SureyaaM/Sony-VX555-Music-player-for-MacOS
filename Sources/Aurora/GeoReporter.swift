// GeoReporter.swift — reports a view's frame to the debug file
import SwiftUI
import Combine
import AppKit

/// Reports this view's frame (in the window's `.global` space) to the debug
/// file so scripted tests can click the exact reported center — no pixel
/// guessing, and it stays correct across any window size.
///
/// This app uses a hidden title bar, so the SwiftUI content view fills the
/// whole window and the `.global` origin coincides with the CGWindow bounds
/// top-left corner (what the `aurora_winid` helper reports).
///
/// The window is state-restored shortly after launch (a late resize), and the
/// layout reflows with it — so the frame is also re-reported on a 2 s clock
/// (`report` is a no-op unless AURORA_DEBUG is set). Tests read the LATEST
/// `AURORA geom <name>` line, which always reflects the current layout, no
/// matter how the window was restored.
struct GeoReporter: View {
    let name: String

    init(_ name: String) { self.name = name }

    var body: some View {
        GeometryReader { g in
            Color.clear
                .onAppear { report(g) }
                .onChange(of: g.size) { _ in report(g) }
                .onReceive(Self.clock) { _ in report(g) }
        }
    }

    /// One shared 2 s tick for all reporters. An empty stream in a normal launch
    /// (their `report` is a no-op then anyway) so a dozen or so views don't each
    /// keep a repeating main-runloop timer alive for nothing.
    static var clock: AnyPublisher<Date, Never> {
        guard ProcessInfo.processInfo.isDebugHooked else { return Empty().eraseToAnyPublisher() }
        return Timer.publish(every: 2.0, on: .main, in: .common).autoconnect().eraseToAnyPublisher()
    }

    private func report(_ g: GeometryProxy) {
        guard ProcessInfo.processInfo.isDebugHooked else { return }
        let f = g.frame(in: .global)
        SpectrumAnalyzer.debugLog(String(
            format: "AURORA geom %@ x=%.1f y=%.1f w=%.1f h=%.1f",
            name, f.minX, f.minY, f.width, f.height))
    }
}

/// Bridges to the hosting `NSWindow` (NSViewRepresentable exposes the window
/// its view is attached to) so a reporter can convert to SCREEN coordinates.
struct WindowProbe: NSViewRepresentable {
    let onWindow: (NSWindow?) -> Void
    func makeNSView(context: Context) -> NSView {
        let v = NSView(frame: .zero)
        DispatchQueue.main.async { onWindow(v.window) }
        return v
    }
    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async { onWindow(nsView.window) }
    }
}

final class ScreenGeoBox: ObservableObject {
    @Published var win: NSWindow?
}

/// Like GeoReporter, but logs the frame in SCREEN coordinates (window origin
/// + content-view inset + the view's `.global` frame, top-left origin). For
/// controls that live in the SETTINGS POPOVER — its SwiftUI `.global` space
/// is relative to the popover's own window, not the main one, so a plain
/// GeoReporter there can't be combined with the main window's origin. The
/// logged x/y are click-ready as-is.
struct ScreenGeo: View {
    let name: String
    @StateObject private var box = ScreenGeoBox()

    init(_ name: String) { self.name = name }

    static var clock: AnyPublisher<Date, Never> {
        guard ProcessInfo.processInfo.isDebugHooked else { return Empty().eraseToAnyPublisher() }
        return Timer.publish(every: 2.0, on: .main, in: .common).autoconnect().eraseToAnyPublisher()
    }

    var body: some View {
        GeometryReader { g in
            WindowProbe { box.win = $0 }
                .frame(width: 0, height: 0)
                .onAppear { report(g) }
                .onChange(of: g.size) { _ in report(g) }
                .onReceive(Self.clock) { _ in report(g) }
        }
    }

    private func report(_ g: GeometryProxy) {
        guard ProcessInfo.processInfo.isDebugHooked,
              let w = box.win, w.isVisible else { return }
        let f = g.frame(in: .global)
        let screenH = NSScreen.screens.first?.frame.height ?? 0
        // SwiftUI `.global` is the WINDOW's top-left (y down) — it already
        // includes the content-view inset, so only the window's screen
        // origin is added (NSWindow frames are bottom-left origin, y up).
        let winTop = screenH - w.frame.maxY
        SpectrumAnalyzer.debugLog(String(
            format: "AURORA geom %@ x=%.1f y=%.1f w=%.1f h=%.1f",
            name, w.frame.minX + f.minX,
                  winTop + f.minY,
                  f.width, f.height))
    }
}
