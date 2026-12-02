// TransportStrip.swift — now playing + controls (small bottom area)
import SwiftUI
import Combine

/// Local drag state (backed by @StateObject; @State is a macro in this SDK).
final class TransportLocal: ObservableObject {
    @Published var dragTime: Double?
}

struct TransportStrip: View {
    @EnvironmentObject var app: AppModel
    @StateObject private var local = TransportLocal()

    private var accent: Color { app.settings.accent }
    private var panel: Color { app.settings.panelColor }
    private var border: Color { app.settings.panelBorder }

    var body: some View {
        // Two rows: [now playing | buttons] over [time ————— scrubber ————— time].
        // A single row needs ~640 pt and clipped at any realistic window size;
        // the full-width scrubber row keeps every control visible down to a
        // compact window.
        VStack(spacing: 12) {
            HStack(spacing: 18) {
                // Now playing — a mini TURNTABLE (record + tonearm). On a
                // song change the arm lifts, the old record slides out, the
                // new one slides in and the arm drops (see TurntableView).
                HStack(spacing: 12) {
                    TurntableView()
                    VStack(alignment: .leading, spacing: 3) {
                        Text(app.currentSong?.title ?? "Nothing playing")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(Color(hex: "#E8EDF5"))
                            .lineLimit(1)
                        Text(app.currentSong?.artist ?? "Pick a song from the sidebar")
                            .font(.caption)
                            .foregroundStyle(Color(hex: "#8A94A8"))
                            .lineLimit(1)
                    }
                }
                // Fill the row — let the title stretch right until the transport
                // buttons appear (the outer spacer keeps it pinned left).
                .frame(maxWidth: .infinity, alignment: .leading)

                Spacer(minLength: 8)

                // Transport buttons
                HStack(spacing: 16) {
                    Toggle("", isOn: Binding(
                        get: { app.settings.shuffle },
                        set: { _ in app.toggleShuffle() }
                    ))
                    .labelsHidden()
                    .toggleStyle(SpotifyShuffleStyle(accent: accent))
                    .tint(accent)
                    .help("Shuffle")

                    Button { app.playPrevious() } label: {
                        Image(systemName: "backward.fill").font(.system(size: 18))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color(hex: "#C7D0E0"))
                    .background(GeoReporter("btn-prev"))

                    Button { app.togglePlayPause() } label: {
                        Image(systemName: app.engine.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                            .font(.system(size: 40))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(accent)
                    .background(GeoReporter("btn-play"))

                    Button { app.playNext() } label: {
                        Image(systemName: "forward.fill").font(.system(size: 18))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color(hex: "#C7D0E0"))
                    .background(GeoReporter("btn-next"))

                    Button {
                        let r = app.settings.repeatMode
                        app.settings.repeatMode = r == .off ? .all : (r == .all ? .one : .off)
                    } label: {
                        Image(systemName: app.settings.repeatMode == .off ? "repeat"
                              : app.settings.repeatMode == .all ? "repeat" : "repeat.1")
                            .font(.system(size: 15))
                            .overlay(alignment: .bottomTrailing) {
                                if app.settings.repeatMode == .one {
                                    Text("1").font(.system(size: 7, weight: .black)).offset(x: -2, y: -1)
                                }
                            }
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(app.settings.repeatMode == .off ? Color(hex: "#5A6478") : accent)
                    .help(app.settings.repeatMode.label)
                }
            }

            // Transient error line (e.g. a corrupt track) — small red note under
            // the now-playing/buttons row; auto-clears after ~5 s in QueueManager.
            if let msg = app.errorMessage {
                Text(msg)
                    .font(.caption2)
                    .foregroundStyle(Color(hex: "#E5484D"))
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            // Scrubber row — the time readouts follow the pointer while
            // scrubbing (frozen to the drag target), like Spotify.
            HStack(spacing: 12) {
                let live = local.dragTime ?? app.engine.currentTime
                Text(timeText(live, paused: local.dragTime != nil))
                    .font(.caption2).monospacedDigit()
                    .foregroundStyle(Color(hex: "#8A94A8"))
                    .frame(width: 42, alignment: .leading)
                scrubber
                Text("-" + timeText(max(0, app.engine.duration - live)))
                    .font(.caption2).monospacedDigit()
                    .foregroundStyle(Color(hex: "#8A94A8"))
                    .frame(width: 42, alignment: .trailing)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .background(
            RoundedRectangle(cornerRadius: 14)
                .fill(panel)
                .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(border, lineWidth: 1))
        )
    }

    private var scrubber: some View {
        GeometryReader { geo in
            let w = geo.size.width
            // While the user is dragging, the pointer owns the position — the
            // engine's live time is ignored until release. (Reading the engine
            // during a drag made the knob jerk between the pointer and the
            // advancing playhead; Spotify freezes the display on the pointer.)
            let live = local.dragTime ?? app.engine.currentTime
            let frac = app.engine.duration > 0 ? min(1, live / app.engine.duration) : 0
            ZStack(alignment: .leading) {
                Capsule().fill(border).frame(height: 4)
                Capsule().fill(accent).frame(width: w * CGFloat(frac), height: 4)
                Circle()
                    .fill(accent)
                    .frame(width: 11, height: 11)
                    .shadow(color: accent.opacity(0.7), radius: 4)
                    .offset(x: w * CGFloat(frac) - 5.5)
                    .opacity(app.engine.duration > 0 ? 1 : 0)
            }
            .frame(height: 22)   // generous hit zone: the visible bar is 4 pt,
                                 // but the gesture needs a comfortable target
            .background(GeoReporter("seek"))
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0).onChanged { g in
                    let t = max(0, min(1, g.location.x / w)) * app.engine.duration
                    local.dragTime = t
                }
                .onEnded { _ in
                    if let t = local.dragTime { app.seek(to: t) }
                    local.dragTime = nil
                }
            )
        }
        .frame(height: 22)
        .frame(minWidth: 80, maxWidth: .infinity)
    }

    private func timeText(_ s: Double, paused: Bool = false) -> String {
        let i = max(0, Int(s))
        return String(format: "%d:%02d", i / 60, i % 60)
    }
}

/// Record-swap choreography: the tonearm lifts, the old record slides out,
/// the new one slides in, the arm drops. ~1.2 s, and the new song PLAYS
/// underneath the whole time (the engine is never touched by this).
final class TurntableState: ObservableObject {
    enum Phase: Equatable { case idle, needleUp, out, inPlace, settling }
    @Published var phase: Phase = .idle
    @Published var rotation: Double = 0          // degrees (visual only)
    @Published var slide: Double = 0             // -1 out left, +1 in from right, 0 seated
    @Published var needle: Double = 1            // 0 = on the groove, 1 = parked off the record
    @Published var spinning = false              // mirrors engine.isPlaying
    var lastSpin: CFTimeInterval?
    private var seq: Task<Void, Never>?

    /// One rotation ≈ 1.8 s (slow, turntable-ish). Counter-clockwise
    /// (the user's preferred direction).
    func spin(dt: Double, playing: Bool) {
        guard playing else { return }
        rotation = ((rotation - dt * 200).truncatingRemainder(dividingBy: 360) + 360).truncatingRemainder(dividingBy: 360)
    }

    /// Run the swap sequence (cancels whatever is mid-flight — a fast skip
    /// never shows two records or a ghost arm). Every move happens in TWO
    /// steps with an intermediate frame — the old one-shot animations read as
    /// three jumps (full / half / full); the two-step motion reads as
    /// continuous travel. Total ~1.4 s — the song keeps playing underneath.
    func swap() {
        seq?.cancel()
        phase = .needleUp
        seq = Task { @MainActor in
            phase = .needleUp
            withAnimation(.easeOut(duration: 0.13)) { needle = 0.55 }
            try? await Task.sleep(nanoseconds: 140_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.13)) { needle = 1 }
            try? await Task.sleep(nanoseconds: 150_000_000)
            guard !Task.isCancelled else { return }
            phase = .out
            withAnimation(.easeInOut(duration: 0.15)) { slide = -0.55 }
            try? await Task.sleep(nanoseconds: 160_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.16)) { slide = -1 }
            try? await Task.sleep(nanoseconds: 170_000_000)
            guard !Task.isCancelled else { return }
            phase = .inPlace
            slide = 1                            // jump unseen, record off the deck
            withAnimation(.easeOut(duration: 0.16)) { slide = 0.45 }
            try? await Task.sleep(nanoseconds: 170_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.16)) { slide = 0 }
            try? await Task.sleep(nanoseconds: 180_000_000)
            guard !Task.isCancelled else { return }
            phase = .settling
            withAnimation(.easeInOut(duration: 0.13)) { needle = 0.45 }
            try? await Task.sleep(nanoseconds: 140_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.15)) { needle = 0 }
        }
    }

    /// First-ever play of a session (no prior record to eject).
    func settle() {
        seq?.cancel()
        phase = .settling
        withAnimation(.easeInOut(duration: 0.25)) { needle = 0 }
    }

    /// Playback stopped / idle → park the arm off the record.
    func rest() {
        seq?.cancel()
        phase = .idle
        withAnimation(.easeOut(duration: 0.3)) { needle = 1 }
        slide = 0
        rotation = 0
    }
}

/// The per-frame drawing (split out so the TimelineView/Canvas body stays
/// small enough for the type-checker in this SDK).
struct TurntableCanvas: View {
    @ObservedObject var state: TurntableState
    let accent: Color

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !state.spinning)) { context in
            Canvas { ctx, size in
                // Per-tick advance (kept inside the single-expression body so
                // the TimelineView generic infers in this SDK).
                let t = context.date.timeIntervalSinceReferenceDate
                let dt = t - (state.lastSpin ?? t)
                state.lastSpin = t
                if dt > 0, dt < 1 { state.spin(dt: dt, playing: state.spinning) }
                draw(ctx: &ctx, size: size)
            }
        }
    }

    private func draw(ctx: inout GraphicsContext, size: CGSize) {
        // Proportions of a real square deck: platter in the left/main
        // portion (even spacing on the left, top and bottom), tonearm pivot
        // in the upper-right corner with its swing along the right edge.
        let cx: CGFloat = 24, cy: CGFloat = 26, R: CGFloat = 15
        let slideDist = cx + R                       // record fully clears the left edge at -1
        let rx = cx + slideDist * CGFloat(state.slide)

        // Platter ring — fixed to the deck (not to the sliding record), so
        // during a song change it reads as an actual plinth the record is set into.
        var plat = Path()
        plat.addEllipse(in: CGRect(x: cx - R - 3, y: cy - R - 3, width: (R + 3) * 2, height: (R + 3) * 2))
        ctx.fill(plat, with: .color(Color(hex: "#241B11")))
        ctx.stroke(plat, with: .color(Color(hex: "#6B4E2C").opacity(0.55)), lineWidth: 1)

        // Record — a visible step above the deck (and the window black) so the
        // disc reads as a disc, plus a faint rim and groove rings.
        var rec = Path()
        rec.addEllipse(in: CGRect(x: rx - R, y: cy - R, width: R * 2, height: R * 2))
        ctx.fill(rec, with: .color(Color(hex: "#1B1D21")))
        var rim = Path()
        rim.addEllipse(in: CGRect(x: rx - R, y: cy - R, width: R * 2, height: R * 2))
        ctx.stroke(rim, with: .color(.white.opacity(0.14)), lineWidth: 1)
        for f in [0.78, 0.6, 0.44] {
            var g = Path()
            g.addEllipse(in: CGRect(x: rx - R * f, y: cy - R * f, width: R * 2 * f, height: R * 2 * f))
            ctx.stroke(g, with: .color(.white.opacity(0.09)), lineWidth: 1)
        }
        // Center label rotates, with a marker dot so the spin is visible.
        let a = state.rotation * .pi / 180
        let lr: CGFloat = R * 0.45
        var lab = Path()
        lab.addEllipse(in: CGRect(x: rx - lr, y: cy - lr, width: lr * 2, height: lr * 2))
        ctx.fill(lab, with: .color(accent.opacity(0.9)))
        var dot = Path()
        dot.addEllipse(in: CGRect(x: rx + lr * 0.62 * sin(a) - 1.2,
                                  y: cy - lr * 0.62 * cos(a) - 1.2, width: 2.4, height: 2.4))
        ctx.fill(dot, with: .color(.black.opacity(0.5)))
        var hole = Path()
        hole.addEllipse(in: CGRect(x: rx - 1.2, y: cy - 1.2, width: 2.4, height: 2.4))
        ctx.fill(hole, with: .color(.white.opacity(0.6)))

        // Tonearm: pivot in the upper-right corner. ON (needle=0): tip on the
        // record at r≈10 from its center (mid-groove, clear of the label).
        // PARKED (needle=1): tip swung down along the right edge, past the
        // record's rim and outside its right edge — an unmistakable lift.
        let piv = CGPoint(x: 48, y: 7)
        let armLen: CGFloat = 21.0
        let theta = (143.0 - 48.0 * state.needle) * .pi / 180
        let tip = CGPoint(x: piv.x + CGFloat(cos(theta)) * armLen, y: piv.y + CGFloat(sin(theta)) * armLen)
        var arm = Path()
        arm.move(to: piv); arm.addLine(to: tip)
        ctx.stroke(arm, with: .color(Color(hex: "#C7D0E0")), style: StrokeStyle(lineWidth: 2, lineCap: .round))
        var pivot = Path()
        pivot.addEllipse(in: CGRect(x: piv.x - 2, y: piv.y - 2, width: 4, height: 4))
        ctx.fill(pivot, with: .color(Color(hex: "#8A94A8")))
        var head = Path()
        head.addEllipse(in: CGRect(x: tip.x - 1.6, y: tip.y - 1.6, width: 3.2, height: 3.2))
        ctx.fill(head, with: .color(Color(hex: "#E8EDF5")))
    }
}

/// A mini record player (the "thumbnail"): a spinning disc with a visible
/// marker dot + a swinging tonearm. Clipped to its 52 pt deck so records
/// visibly slide out/in on a song change.
struct TurntableView: View {
    @EnvironmentObject var app: AppModel
    @StateObject private var state = TurntableState()

    var body: some View {
        TurntableCanvas(state: state, accent: app.settings.accent)
            .frame(width: 52, height: 52)
            // The base itself — a muted wood/walnut finish (not the panel black)
            // so it reads as a record-player plinth sitting on the transport row.
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(LinearGradient(colors: [Color(hex: "#46321F"), Color(hex: "#2B1E12")],
                                         startPoint: .topLeading, endPoint: .bottomTrailing))
                    // brushed varnish highlight along the top edge
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .fill(LinearGradient(colors: [Color.white.opacity(0.18), Color.clear],
                                                startPoint: .top, endPoint: .center))
                    )
                    // subtle edge line so the plinth stands off the panel
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color(hex: "#5E452A"), lineWidth: 1))
            )
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .onAppear { state.spinning = app.engine.isPlaying }
            .onChange(of: app.engine.isPlaying) { playing in
                state.spinning = playing
                if playing { state.lastSpin = nil }   // fresh dt baseline on resume
            }
            .onChange(of: app.currentSong?.id) { newID in
                if newID == nil { state.rest() }
                else if app.currentSong != nil { state.swap() }
                else { state.settle() }
            }
    }
}

/// Plain toggle symbol — same look as the repeat button. No box, no fill —
/// only the glyph changes color on (Spotify-style).
struct SpotifyShuffleStyle: ToggleStyle {
    var accent: Color = .accentColor
    func makeBody(configuration: Configuration) -> some View {
        Button { configuration.isOn.toggle() } label: {
            Image(systemName: "shuffle")
                .font(.system(size: 15))
                .foregroundStyle(configuration.isOn ? accent : Color(hex: "#5A6478"))
        }
        .buttonStyle(.plain)
    }
}

extension AnyShapeStyle {
    var color: Color { self as? Color ?? Color.primary }
}
