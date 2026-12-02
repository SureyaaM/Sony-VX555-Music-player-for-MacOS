// Settings.swift — theme (accent) + independent visualizer colors + physics,
// persisted; plus named COLOR PACKS (savable/appliable looks).
import SwiftUI
import Foundation

/// Three INDEPENDENT color controls (Spotify-style separation):
///   • theme  → accent color: icons, buttons, active states
///   • main   → visualizer bar color
///   • peak   → visualizer peak-cap color
/// The window background is ALWAYS deep black (OLED off) — no control, no tint.
final class VisualizerSettings: ObservableObject {
    @AppStorage("theme") var theme: String = "aurora"
    @AppStorage("accentHex") var accentHex: String = "#00E5FF"   // used when theme == "custom"
    @AppStorage("mainHex") var mainHex: String = "#00E5FF"       // visualization bars
    @AppStorage("peakHex") var peakHex: String = "#0B3B8C"       // visualization peak caps
    @AppStorage("hangMs") var hangMs: Double = 250        // 0…500 ms
    @AppStorage("accel") var accel: Double = 0.55         // points/frame², default (Sony-inspired)
    @AppStorage("shuffle") var shuffle: Bool = false
    @AppStorage("blend") var blend: Bool = false        // crossfade auto-advance (off by default)
    @AppStorage("blendSecs") var blendSecs: Double = 1.2
    @AppStorage("repeatRaw") var repeatRaw: Int = 0
    var repeatMode: RepeatMode {
        get { RepeatMode(rawValue: repeatRaw) ?? .off }
        set { repeatRaw = newValue.rawValue }
    }

    /// Accent presets — recolor icons/buttons ONLY. `main`/`peak` are never
    /// touched by a preset (they have their own color pickers).
    static let presets: [(id: String, name: String, accent: String)] = [
        ("aurora", "Aurora (cyan)",   "#00E5FF"),
        ("amber",  "Amber",           "#FFB300"),
        ("green",  "Green",           "#3CFF6E"),
        ("plasma", "Plasma (violet)", "#C77DFF"),
        ("ruby",   "Ruby",            "#FF5470"),
        ("custom", "Custom…",         "")
    ]

    init() {
        // One-time migration from the old coupled "custom" hex keys.
        let d = UserDefaults.standard
        if d.object(forKey: "mainHex") is String == false,
           let old = d.string(forKey: "customMainHex") { d.set(old, forKey: "mainHex") }
        if d.object(forKey: "peakHex") is String == false,
           let old = d.string(forKey: "customPeakHex") { d.set(old, forKey: "peakHex") }
    }

    // MARK: Resolved colors

    var accent: Color {
        let hex = theme == "custom"
            ? accentHex
            : Self.presets.first(where: { $0.id == theme })?.accent ?? "#00E5FF"
        return Color(hex: hex)
    }
    /// The accent as a hex string (what a color pack stores for it).
    var resolvedAccentHex: String {
        theme == "custom"
            ? accentHex
            : Self.presets.first(where: { $0.id == theme })?.accent ?? "#00E5FF"
    }
    var mainColor: Color { Color(hex: mainHex) }
    var peakColor: Color { Color(hex: peakHex) }

    // MARK: Fixed neutral surfaces (never theme-tinted)

    /// Window background: pure black — OLED pixels off.
    var bgBase: Color { .black }
    var bgTop: Color { .black }
    var bgBottom: Color { .black }
    /// Raised cards (transport card, turntable deck): barely-above-black.
    var panelColor: Color { Color(hex: "#101216") }
    var panelBorder: Color { Color(hex: "#23262C") }

    // MARK: Color packs — named saved looks (colors + physics)

    struct Pack: Codable, Identifiable, Hashable {
        var id: UUID = UUID()
        var name: String
        var accentHex: String
        var mainHex: String
        var peakHex: String
        var hangMs: Double
        var accel: Double
        var blendSecs: Double
    }

    private static let packsKey = "colorPacks.v1"

    var packs: [Pack] {
        guard let data = UserDefaults.standard.data(forKey: Self.packsKey),
              let list = try? JSONDecoder().decode([Pack].self, from: data) else { return [] }
        return list
    }

    private func setPacks(_ list: [Pack]) {
        if let data = try? JSONEncoder().encode(list) {
            UserDefaults.standard.set(data, forKey: Self.packsKey)
        }
        objectWillChange.send()
    }

    /// Save the current look under a name. Re-saving an existing name
    /// (case-insensitive) updates that pack in place.
    func savePack(name: String) {
        let n = name.trimmingCharacters(in: .whitespaces)
        guard !n.isEmpty else { return }
        var list = packs
        let current = Pack(name: n, accentHex: resolvedAccentHex, mainHex: mainHex,
                           peakHex: peakHex, hangMs: hangMs, accel: accel, blendSecs: blendSecs)
        if let i = list.firstIndex(where: { $0.name.caseInsensitiveCompare(n) == .orderedSame }) {
            var p = list[i]
            p.accentHex = current.accentHex; p.mainHex = current.mainHex
            p.peakHex = current.peakHex; p.hangMs = current.hangMs
            p.accel = current.accel; p.blendSecs = current.blendSecs
            list[i] = p
        } else {
            list.append(current)
        }
        setPacks(list)
    }

    func applyPack(_ p: Pack) {
        accentHex = p.accentHex
        theme = "custom"
        mainHex = p.mainHex
        peakHex = p.peakHex
        hangMs = p.hangMs
        accel = p.accel
        blendSecs = p.blendSecs
        objectWillChange.send()
    }

    func deletePack(_ id: UUID) {
        setPacks(packs.filter { $0.id != id })
    }
}

extension Color {
    init(hex: String) {
        var s = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("#") { s.removeFirst() }
        if s.count == 3 { s = s.map { "\($0)\($0)" }.joined() }
        var v: UInt64 = 0
        Scanner(string: s).scanHexInt64(&v)
        let r = Double((v & 0xFF0000) >> 16) / 255
        let g = Double((v & 0x00FF00) >> 8) / 255
        let b = Double(v & 0x0000FF) / 255
        self.init(red: r, green: g, blue: b)
    }
    /// sRGB hex string of this color (clamped to 0…1 so wide-gamut colors
    /// coming back from a ColorPicker round-trip safely).
    var hexString: String {
        let ns = NSColor(self).usingColorSpace(.sRGB) ?? .black
        func c2(_ x: CGFloat) -> String {
            String(format: "%02X", Int((min(1, max(0, x)) * 255).rounded()))
        }
        return "#\(c2(ns.redComponent))\(c2(ns.greenComponent))\(c2(ns.blueComponent))"
    }
}

extension String {
    /// True for #RGB / #RRGGBB (case-insensitive, optional '#').
    var isHexColor: Bool {
        var s = trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("#") { s.removeFirst() }
        guard s.count == 3 || s.count == 6 else { return false }
        return s.allSatisfy { $0.isHexDigit }
    }
    /// Uppercased, '#' -prefixed form (empty input stays empty).
    var normalizedHex: String {
        var s = trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if s.hasPrefix("#") { s.removeFirst() }
        guard !s.isEmpty else { return "" }
        if s.count == 3 { s = s.map { "\($0)\($0)" }.joined() }
        return "#\(s)"
    }
}
