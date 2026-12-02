// ContentView.swift — main window layout
import SwiftUI
import Combine

/// Local view state (the SDK backs @State as a macro we can't load, so we
/// back these with a @StateObject box instead).
final class UIBox: ObservableObject {
    @Published var sidebarVisible = true
    /// Animated amount (0 = closed, 1 = open) the mini panel icon shows —
    /// driven by the same withAnimation tick as sidebarVisible.
    @Published var sidebarK: Double = 1
    @Published var showSettings = false
    @Published var window: NSWindow?
}

struct ContentView: View {
    @EnvironmentObject var app: AppModel
    @StateObject private var ui = UIBox()

    var body: some View {
        HStack(spacing: 0) {
            if ui.sidebarVisible {
                SidebarView()
                    .frame(width: 240)
                    .transition(.move(edge: .leading).combined(with: .opacity))
            }
            VStack(spacing: 10) {
                VisualizerView()
                    // Small floor on purpose: on a short window the viz must
                    // COMPRESS (fewer rows), not push the transport off the
                    // bottom of the window.
                    .frame(minHeight: 56)
                TransportStrip()
            }
            .padding(14)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        .padding(.top, 38)
        // OUTERMOST on purpose: the window's safe-area top inset (the toolbar
        // band) varies across window states — 174 pt in the initial window,
        // 38 pt once state-restored — which reflowed the whole layout 136 pt
        // after launch and left a dead click-zone where rows "were" (and a
        // 136-px jump the user saw). Ignoring the safe area OUTSIDE the
        // constant 38-pt toolbar inset makes the layout identical in every
        // window state: content always starts 38 pt down, top-aligned.
        .ignoresSafeArea()
        .background(
            // Deep black — OLED pixels off. Themes never tint the background.
            Color.black.ignoresSafeArea()
        )
        .onAppear {
            ui.window = NSApp.keyWindow ?? NSApp.windows.first
            ui.window?.titlebarAppearsTransparent = true
            ui.window?.titleVisibility = .hidden
            ui.window?.isMovableByWindowBackground = true
            // Hard floor on the window size: below this the center column
            // (viz + transport) could overflow and clip the visualizer.
            ui.window?.contentMinSize = NSSize(width: 600, height: 300)
            // Dev channel (AURORA_DEBUG only): drive the popover via a control
            // file. WHY: while the popover is open, its NSWindow (arrow +
            // shadow hit area) extends over the very settings button that
            // toggles it — a synthesized click on the button lands in the
            // popover's own window and the toggle never fires (observed 3
            // runs running; the show=0 event simply never came). A file
            // command bypasses every window/key race: the harness writes
            // "open"/"close" (AURORA_POP_CONTROL), this polls it twice a second.
            if ProcessInfo.processInfo.isDebugHooked,
               let ctl = ProcessInfo.processInfo.environment["AURORA_POP_CONTROL"] {
                Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { _ in
                    let cmd = (try? String(contentsOfFile: ctl, encoding: .utf8))?
                        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    if cmd == "close" && ui.showSettings { ui.showSettings = false }
                    else if cmd == "open" && !ui.showSettings { ui.showSettings = true }
                }
            }
        }
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button {
                    let next = !ui.sidebarVisible
                    withAnimation(.easeInOut(duration: 0.22)) {
                        ui.sidebarVisible = next
                        ui.sidebarK = next ? 1 : 0
                    }
                } label: {
                    MiniSidebarIcon(k: ui.sidebarK, accent: app.settings.accent)
                }
                .help("Toggle sidebar")
            }
            ToolbarItem(placement: .automatic) {
                Button {
                    ui.showSettings.toggle()
                } label: {
                    Image(systemName: "slider.horizontal.3")
                }
                .background(GeoReporter("btn-settings"))
                .help("Visualizer settings")
                .popover(isPresented: $ui.showSettings, arrowEdge: .bottom) {
                    SettingsPopover()
                        .padding(18)
                        .frame(width: 320)
                }
                .onChange(of: ui.showSettings) { on in
                    if ProcessInfo.processInfo.isDebugHooked {
                        SpectrumAnalyzer.debugLog("AURORA popover show=" + (on ? "1" : "0"))
                    }
                }
            }
            ToolbarItem(placement: .automatic) {
                Button {
                    app.library.rescanAsync { [weak app] in app?.resyncQueue() }
                } label: {
                    if app.library.scanning {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                .disabled(app.library.scanning)
                .background(GeoReporter("btn-refresh"))
                .help("Refresh: re-scan the music folders in Settings")
            }
        }
    }
}

/// Miniature of the actual side-pane layout — a window outline with a left
/// stripe that grows (open) or collapses away (closed), animated via `k`.
/// Makes the toggle button show exactly what the pane looks like rather than a
/// static glyph.
struct MiniSidebarIcon: View {
    let k: Double                     // 1 = open, 0 = closed (animated)
    var accent: Color = .accentColor

    var body: some View {
        Canvas { ctx, size in
            // Window outline.
            let r = 2.5
            var bg = Path()
            bg.addRoundedRect(in: CGRect(x: 0, y: 0, width: size.width, height: size.height),
                              cornerSize: CGSize(width: r, height: r))
            ctx.stroke(bg, with: .color(Color.primary.opacity(0.85)), lineWidth: 1.2)
            // Left stripe — the side pane itself, at the real ~1:5 ratio
            // (the window is a 240pt pane in a ~1100pt layout) — grows
            // and collapses with `k`.
            let w = max(0, (size.width - 4) * k / 5)
            if w > 0.5 {
                var stripe = Path()
                stripe.addRoundedRect(in: CGRect(x: 1, y: 1, width: w - 2, height: size.height - 2),
                                      cornerSize: CGSize(width: r * 0.7, height: r * 0.7))
                ctx.fill(stripe, with: .color(accent.opacity(0.9)))
            }
        }
        .frame(width: 22, height: 17)
    }
}
