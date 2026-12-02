// VisualizerView.swift — 25-band VFD spectrum with gravity-peak physics
//
// Drawn inside TimelineView(.animation(minimumInterval: nil, paused:)), so it
// redraws at the DISPLAY's refresh rate — 60 Hz, or 120 Hz on the M1 Max
// ProMotion panel. The peak physics is integrated with a real dt (seconds)
// and scaled by the canvas height, so the fall speed is identical at either
// rate: 120 Hz simply makes the peaks fall smoother.
//
// The panel has NO background of its own — it IS the app's deep black (OLED
// off), no bounding box. When the panel is idle the timeline PAUSES (zero
// CPU) and draws a static FLOOR: one peak-color cap on the bottom row of
// every column — where the gravity peaks fall to. The caps stay visible with
// no music, and get pushed up again the moment audio returns (a 4 Hz wake
// check re-arms the timeline).
import SwiftUI
import Combine

/// Local per-view state (backed by @StateObject; @State is a macro in this SDK).
final class VizLocalState: ObservableObject {
    /// True when the panel is idle → the TimelineView pauses (zero CPU).
    /// While paused the canvas shows the static cap floor, not a blank.
    /// @Published because the `paused:` parameter is read in body.
    @Published var idle: Bool = true
    /// Wall-clock of the last physics tick. Plain var on purpose: written
    /// from the draw closure every frame, must not trigger re-renders.
    var lastTick: CFTimeInterval? = nil
}

struct VisualizerView: View {
    @EnvironmentObject var app: AppModel
    @StateObject private var local = VizLocalState()

    var body: some View {
        TimelineView(.animation(minimumInterval: nil, paused: local.idle)) { context in
            Canvas { ctx, size in
                // Drive the peak physics from the display tick. dt-based, so
                // 60 Hz and 120 Hz ProMotion produce the same fall speed;
                // scaled by the CANVAS height.
                let t = context.date.timeIntervalSinceReferenceDate
                let dt = t - (local.lastTick ?? t)
                local.lastTick = t
                if dt > 0 {
                    app.spectrum.step(height: max(1, size.height),
                                      hangMs: app.settings.hangMs,
                                      accel: app.settings.accel,
                                      dt: dt)
                }
                // Idle → pause the timeline. Only the transition mutates the
                // @Published flag, so a steady playing/idle state never
                // re-enters the render loop.
                let idleNow = !app.engine.isPlaying &&
                    (app.spectrum.peak < 0.003) && (app.spectrum.maxPeak < 0.003)
                if local.idle != idleNow {
                    local.idle = idleNow
                    if idleNow { local.lastTick = nil }   // fresh dt baseline on wake
                }
                // Idle: the static floor (caps on the bottom row — visible
                // even with no music). Playing: lit columns + live caps.
                if local.idle {
                    drawFloor(ctx: &ctx, size: size)
                } else {
                    draw(ctx: &ctx, size: size)
                }
            }
        }
        // No background, no bounding box, no title overlay — the panel IS the
        // app's deep black and the user wants a clean display. Bar scaling
        // derives from the canvas size, so this changes nothing about the bars.
        // Wake check: while the timeline is paused the draw closure never
        // runs, so a 4 Hz timer has to notice audio returning. `liveLevel`
        // reads the analyzer's RAW bands (updated on the audio thread even
        // while the UI is asleep); isPlaying covers the gap before the first
        // analysis hop arrives. Negligible cost while playing (a no-op).
        .onReceive(Timer.publish(every: 0.25, on: .main, in: .common).autoconnect()) { _ in
            if local.idle, app.engine.isPlaying || app.spectrum.liveLevel > 0.001 {
                local.idle = false
                local.lastTick = nil
            }
        }
        // Clicking anywhere on the spectrum pane toggles play/pause.
        .onTapGesture { app.togglePlayPause() }
    }

    /// Segment geometry, derived from the canvas size. Shared by the playing
    /// render and the idle floor so BOTH use identical bar sizing:
    /// 25 columns of small rounded rectangles, aspect 4:1 (wider than tall),
    /// all the SAME size; the row count adapts to the panel (8 on tall
    /// panels, up to 120 on wide ones) so the display fills its space.
    private struct VizGeo {
        let n: Int
        let bw: CGFloat
        let bandGap: CGFloat
        let segH: CGFloat
        let rGap: CGFloat
        let rows: Int
        let originX: CGFloat
        let baseY: CGFloat
    }

    private func geometry(size: CGSize) -> VizGeo? {
        let pad: CGFloat = 12
        let w = size.width - pad * 2
        let h = size.height - pad * 2
        guard w > 60, h > 24 else { return nil }

        let n = app.spectrum.displayBands.count
        let gap: CGFloat = 0.5, rowGap: CGFloat = 0.5   // in segment-height units
        let widthUnits = CGFloat(n) * 4 + CGFloat(n - 1) * gap   // total width in segH units
        let segH_w = w / widthUnits                 // size that fills the WIDTH
        let segH_h8 = h / (8 * (1 + rowGap))        // size that fills the HEIGHT with 8 rows

        var segH: CGFloat
        var rows: Int
        if segH_w <= segH_h8 {
            // Wide/normal panel: width binds; let the ROWS fill whatever
            // height remains — with a 1-row floor, not 8. A short canvas
            // (small window) must get FEWER rows, never a grid taller than
            // itself: the old 8-row floor made the grid overflow the top of
            // the panel exactly when the window was short.
            segH = segH_w
            rows = max(1, min(Int(h / ((1 + rowGap) * segH)), 120))
        } else {
            // Tall/narrow panel: height binds with the base 8-row look.
            segH = segH_h8
            rows = 8
        }

        // Final safety clamp: rounding can still put the grid a hair over
        // the canvas — if so, shrink the segments until it fits. The grid
        // must NEVER overflow the panel in either direction.
        var bw = segH * 4
        var bandGap = segH * gap
        var rGap = segH * rowGap
        var colH = CGFloat(rows) * segH + CGFloat(rows - 1) * rGap
        if colH > h {
            let k = h / colH
            segH *= k; bw *= k; bandGap *= k; rGap *= k; colH = h
        }

        let totalW = bw * CGFloat(n) + bandGap * CGFloat(n - 1)
        let originX = pad + max(0, (w - totalW) / 2)
        // BOTTOM-ANCHORED: the baseline (and the idle floor) ALWAYS sit on
        // the bottom of the panel; any slack goes ABOVE the grid. So high
        // middle channels rise into the slack and can never push anything
        // out of the top of the screen.
        let baseY = pad + h
        return VizGeo(n: n, bw: bw, bandGap: bandGap, segH: segH, rGap: rGap,
                      rows: rows, originX: originX, baseY: baseY)
    }

    /// Idle state: the static FLOOR — one peak-color cap on the BOTTOM row of
    /// every column. This is where the gravity peaks fall to, and they remain
    /// visible (the user's reference line) even when no music plays; while
    /// playing, draw() pushes them up to the tops of the lit columns.
    private func drawFloor(ctx: inout GraphicsContext, size: CGSize) {
        guard let g = geometry(size: size) else { return }
        let radius = max(1, g.segH * 0.15)
        var path = Path()
        for i in 0..<g.n {
            let x = g.originX + CGFloat(i) * (g.bw + g.bandGap)
            let y = g.baseY - g.segH   // row 0 — the bottom row
            path.addRoundedRect(in: CGRect(x: x, y: y, width: g.bw, height: g.segH),
                                cornerSize: CGSize(width: radius, height: radius))
        }
        ctx.fill(path, with: .color(app.settings.peakColor))
    }

    private func draw(ctx: inout GraphicsContext, size: CGSize) {
        guard let g = geometry(size: size) else { return }
        let main = app.settings.mainColor
        let peak = app.settings.peakColor
        let spec = app.spectrum

        // Two batched paths (one fill each) keep 1000+ segments cheap.
        var litPath = Path()
        var tailPath = Path()
        let radius = max(1, g.segH * 0.15)

        for i in 0..<g.n {
            let v = CGFloat(spec.displayBands[i])
            let pv = CGFloat(spec.peaks[i])
            let x = g.originX + CGFloat(i) * (g.bw + g.bandGap)
            let lit = min(g.rows, Int((v * CGFloat(g.rows)).rounded()))
            let peakRow = min(g.rows, Int((pv * CGFloat(g.rows)).rounded()))

            for r in 0..<lit {
                let y = g.baseY - CGFloat(r + 1) * g.segH - CGFloat(max(0, r)) * g.rGap
                litPath.addRoundedRect(in: CGRect(x: x, y: y, width: g.bw, height: g.segH),
                                        cornerSize: CGSize(width: radius, height: radius))
            }
            // Peak cap: drawn at max(peak, lit) — while a column is RISING or
            // steady it rides directly on top of the lit column (the "pushed
            // up" part), and when the level drops it separates and falls under
            // gravity. Clamped to the topmost existing row so a fully-lit
            // column can't push the cap one row above the panel.
            // Peak cap: ALWAYS drawn, on every column, at max(peak, lit).
            // A silent column keeps its cap resting on the BOTTOM row (row 0) —
            // pixel-identical to the idle floor — so caps are never "missing".
            // While a column is RISING or steady the cap rides on top of the
            // lit column (the "pushed up" part); when the level drops it
            // separates and falls back to the floor under gravity. Clamped to
            // the topmost row so a fully-lit column can't push it above panel.
            let capRow = min(g.rows - 1, max(peakRow, lit))
            let y = g.baseY - CGFloat(capRow + 1) * g.segH - CGFloat(max(0, capRow)) * g.rGap
            tailPath.addRoundedRect(in: CGRect(x: x, y: y, width: g.bw, height: g.segH),
                                     cornerSize: CGSize(width: radius, height: radius))
        }

        if !litPath.isEmpty { ctx.fill(litPath, with: .color(main)) }
        if !tailPath.isEmpty { ctx.fill(tailPath, with: .color(peak)) }
    }
}
