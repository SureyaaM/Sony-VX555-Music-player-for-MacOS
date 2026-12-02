// SettingsPopover.swift — theme + colors (well AND hex field) + physics +
// color packs + music folders (the ONLY scan roots).
import SwiftUI
import Combine

/// Popover-local state (@State is a macro in this SDK → ObservableObject box).
final class PopBox: ObservableObject {
    @Published var packName: String = ""
}

/// A well + a hex field, bound two ways: picking a color updates the hex
/// text; typing a valid #RGB/#RRGGBB (on return) updates the color.
struct HexField: View {
    let label: String
    let accent: Color
    let hex: String
    let onCommit: (String) -> Void
    @StateObject private var box: HexFieldBox

    init(label: String, accent: Color, hex: String, onCommit: @escaping (String) -> Void) {
        self.label = label; self.accent = accent; self.hex = hex; self.onCommit = onCommit
        self._box = StateObject(wrappedValue: HexFieldBox())
    }

    final class HexFieldBox: ObservableObject {
        @Published var draft: String?
    }

    var body: some View {
        HStack(spacing: 3) {
            Text(label.uppercased()).font(.caption2).foregroundStyle(Color(hex: "#5A6478"))
            TextField("", text: Binding(
                get: { box.draft ?? hex },
                set: { box.draft = $0 }
            ))
            .textFieldStyle(.plain).font(.caption).monospaced()
            .frame(width: 66)
            .background(RoundedRectangle(cornerRadius: 4).fill(Color(hex: "#101216")))
            .onSubmit {
                let d = box.draft ?? ""
                if d.isHexColor { onCommit(d.normalizedHex) }
                box.draft = nil
            }
            // The well's color changed underneath (or we committed) → resync.
            .onChange(of: hex) { _ in box.draft = nil }
            // Popover controls need SCREEN coordinates (ScreenGeo) for the
            // scripted test; a no-op in normal use (no AURORA_DEBUG).
            .background(ScreenGeo("pop-hex\(label)"))
        }
    }
}

struct SettingsPopover: View {
    @EnvironmentObject var app: AppModel
    @StateObject private var box = PopBox()

    var body: some View {
        let s = app.settings
        VStack(alignment: .leading, spacing: 14) {
            // ── THEME (icons / buttons / accents only — bg stays deep black)
            VStack(alignment: .leading, spacing: 8) {
                Text("THEME").font(.caption2).foregroundStyle(Color(hex: "#5A6478"))
                    .tracking(1.2)
                ForEach(VisualizerSettings.presets, id: \.id) { p in
                    HStack(spacing: 8) {
                        Circle().fill(Color(hex: p.accent)).frame(width: 10, height: 10)
                        Text(p.name).font(.caption)
                        if s.theme == p.id {
                            Image(systemName: "checkmark").font(.caption2).foregroundStyle(s.accent)
                        }
                        Spacer()
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { s.theme = p.id }
                }
                if s.theme == "custom" {
                    HStack(spacing: 8) {
                        ColorPicker("Accent", selection: Binding(
                            get: { Color(hex: s.accentHex) },
                            set: { s.accentHex = $0.hexString }
                        )).labelsHidden()
                        HexField(label: "accent", accent: s.accent, hex: s.accentHex) {
                            s.accentHex = $0
                        }
                        Spacer()
                    }
                }
            }

            Divider().overlay(Color(hex: "#23262C"))

            // ── VISUALIZER COLORS (one well + one hex field each)
            VStack(alignment: .leading, spacing: 8) {
                Text("VISUALIZER COLORS").font(.caption2).foregroundStyle(Color(hex: "#5A6478"))
                    .tracking(1.2)
                HStack(spacing: 8) {
                    ColorPicker("Bar", selection: Binding(
                        get: { Color(hex: s.mainHex) },
                        set: { s.mainHex = $0.hexString }
                    )).labelsHidden()
                    HexField(label: "bar", accent: s.mainColor, hex: s.mainHex) { s.mainHex = $0 }
                    Spacer()
                }
                HStack(spacing: 8) {
                    ColorPicker("Peak", selection: Binding(
                        get: { Color(hex: s.peakHex) },
                        set: { s.peakHex = $0.hexString }
                    )).labelsHidden()
                    HexField(label: "peak", accent: s.peakColor, hex: s.peakHex) { s.peakHex = $0 }
                    Spacer()
                }
            }

            Divider().overlay(Color(hex: "#23262C"))

            // ── PHYSICS (explicit bindings: `s` is a plain let here)
            VStack(alignment: .leading, spacing: 8) {
                Text("RESPONSE").font(.caption2).foregroundStyle(Color(hex: "#5A6478")).tracking(1.2)
                HStack {
                    Text("Fall").font(.caption)
                    Slider(value: Binding(get: { s.accel }, set: { s.accel = $0 }), in: 0.1...2.0).tint(s.accent)
                    Text("\(Int((s.accel * 10).rounded() / 10))").font(.caption2).frame(width: 28, alignment: .trailing)
                }
                HStack {
                    Text("Hold").font(.caption)
                    Slider(value: Binding(get: { s.hangMs }, set: { s.hangMs = $0 }), in: 0...500).tint(s.accent)
                    Text("\(Int(s.hangMs))ms").font(.caption2).frame(width: 40, alignment: .trailing)
                }
                HStack(spacing: 8) {
                    Toggle("Crossfade next song", isOn: Binding(get: { s.blend }, set: { s.blend = $0 }))
                        .font(.caption).toggleStyle(.switch).tint(s.accent).fixedSize()
                    if s.blend {
                        Slider(value: Binding(get: { s.blendSecs }, set: { s.blendSecs = $0 }), in: 0.3...3.0).tint(s.accent)
                        Text(String(format: "%.1fs", s.blendSecs)).font(.caption2).frame(width: 32, alignment: .trailing)
                    }
                }
            }

            Divider().overlay(Color(hex: "#23262C"))

            // ── COLOR PACKS (save the current look as a named theme)
            VStack(alignment: .leading, spacing: 8) {
                Text("COLOR PACKS").font(.caption2).foregroundStyle(Color(hex: "#5A6478")).tracking(1.2)
                HStack(spacing: 8) {
                    TextField("Pack name", text: $box.packName)
                        .textFieldStyle(.plain).font(.caption)
                        .padding(6)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Color(hex: "#101216")))
                        .frame(width: 150)
                        .background(ScreenGeo("pop-packname"))
                    Button {
                        s.savePack(name: box.packName)
                        box.packName = ""
                    } label: {
                        Label("Save", systemImage: "square.and.arrow.down").font(.caption)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(s.accent)
                    .background(ScreenGeo("pop-packsave"))
                }
                ForEach(s.packs) { p in
                    HStack(spacing: 8) {
                        Circle().fill(Color(hex: p.accentHex)).frame(width: 8, height: 8)
                        Text(p.name).font(.caption).lineLimit(1)
                        Spacer()
                        Button("Apply") { s.applyPack(p) }
                            .buttonStyle(.plain).font(.caption).foregroundStyle(s.accent)
                        Button { s.deletePack(p.id) } label: {
                            Image(systemName: "xmark").font(.caption2).foregroundStyle(Color(hex: "#5A6478"))
                        }
                        .buttonStyle(.plain)
                    }
                }
                if s.packs.isEmpty {
                    Text("Save your current colors + response as a reusable pack.")
                        .font(.caption2).foregroundStyle(Color(hex: "#5A6478"))
                }
            }

            Divider().overlay(Color(hex: "#23262C"))

            // ── MUSIC FOLDERS — the ONLY things Aurora scans, and only on
            // Refresh. (There is no hidden built-in folder.)
            VStack(alignment: .leading, spacing: 8) {
                Text("MUSIC FOLDERS").font(.caption2).foregroundStyle(Color(hex: "#5A6478")).tracking(1.2)
                if app.library.musicRootPaths.isEmpty {
                    Text("No folders yet. Add your music folders below — Aurora scans only when you add a folder or hit Refresh.")
                        .font(.caption2).foregroundStyle(Color(hex: "#5A6478"))
                        .fixedSize(horizontal: false, vertical: true)
                }
                ForEach(app.library.musicRootPaths, id: \.self) { p in
                    HStack {
                        Image(systemName: "folder").font(.caption).foregroundStyle(s.accent)
                        Text(p).font(.caption).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Button {
                            app.library.setMusicRoots(app.library.musicRootPaths.filter { $0 != p })
                            app.library.rescanAsync { [weak app] in app?.resyncQueue() }
                        } label: {
                            Image(systemName: "minus.circle.fill").font(.caption).foregroundStyle(Color(hex: "#5A6478"))
                        }
                        .buttonStyle(.plain)
                    }
                }
                Button {
                    let panel = NSOpenPanel()
                    panel.canChooseDirectories = true
                    panel.canChooseFiles = false
                    panel.allowsMultipleSelection = true
                    panel.prompt = "Add"
                    if panel.runModal() == .OK {
                        var paths = app.library.musicRootPaths
                        for u in panel.urls where !paths.contains(u.path) { paths.append(u.path) }
                        app.library.setMusicRoots(paths)
                        // A folder change IS a refresh request (user intent
                        // just stated) — scan so the new folder shows up.
                        app.library.rescanAsync { [weak app] in app?.resyncQueue() }
                    }
                } label: {
                    Label("Add folder…", systemImage: "plus")
                        .font(.caption).foregroundStyle(s.accent)
                }
                .buttonStyle(.plain)
            }

            Divider().overlay(Color(hex: "#23262C"))

            Button("Reset to defaults") {
                s.theme = "aurora"; s.accentHex = "#00E5FF"
                s.mainHex = "#00E5FF"; s.peakHex = "#0B3B8C"
                s.hangMs = 250; s.accel = 0.55; s.blendSecs = 1.2; s.blend = false
                if let d = UserDefaults.standard.data(forKey: "colorPacks.v1") {
                    let list = (try? JSONDecoder().decode([VisualizerSettings.Pack].self, from: d)) ?? []
                    if let data = try? JSONEncoder().encode(list) {
                        UserDefaults.standard.set(data, forKey: "colorPacks.v1")
                    }
                }
            }
            .buttonStyle(.plain).font(.caption).foregroundStyle(Color(hex: "#5A6478"))

            Spacer(minLength: 0)
        }
        .padding(16)
        .frame(width: 330)
        .background(RoundedRectangle(cornerRadius: 12).fill(s.panelColor))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(s.panelBorder))
    }
}
