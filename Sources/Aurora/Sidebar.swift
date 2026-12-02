// Sidebar.swift — library, recently played, playlists + song list
import SwiftUI

struct SidebarView: View {
    @EnvironmentObject var app: AppModel
    var settings: VisualizerSettings { app.settings }

    var body: some View {
        VStack(spacing: 0) {
            header("Library")
            sourceRow("music.note.list", "Aurora Library", count: app.library.songs.count,
                      active: app.selectedSource == .library) {
                app.select(source: .library)
            }
            .background(GeoReporter("btn-src-library"))
            sourceRow("clock", "Recently Played", count: app.library.recentlyPlayed.count,
                      active: app.selectedSource == .recent) {
                app.select(source: .recent)
            }
            .background(GeoReporter("btn-src-recent"))

            // Playlists — ALWAYS visible (Spotify-style), even when empty.
            header("Playlists", top: true)
            ForEach(app.library.playlists) { pl in
                sourceRow("text.line.3.text", pl.name,
                          count: pl.songIDs.count,
                          active: app.selectedSource == .playlist(pl.id.uuidString)) {
                    app.select(source: .playlist(pl.id.uuidString))
                }
                .contextMenu {
                    Button("Play", systemImage: "play.fill") {
                        if ProcessInfo.processInfo.isDebugHooked {
                            SpectrumAnalyzer.debugLog("AURORA trigger=playlistctx")
                        }
                        app.select(source: .playlist(pl.id.uuidString))
                        app.playAll()
                    }
                    Divider()
                    Button("Rename", systemImage: "pencil") {
                        let name = prompt("Rename playlist", current: pl.name)
                        if let name, !name.isEmpty {
                            app.renamePlaylist(name, id: pl.id.uuidString)
                        }
                    }
                    Button("Delete", systemImage: "trash", role: .destructive) {
                        app.deletePlaylist(id: pl.id.uuidString)
                    }
                }
            }
            Button {
                if let name = prompt("New playlist", current: ""), !name.isEmpty {
                    app.createPlaylist(name)
                }
            } label: {
                Label("New Playlist", systemImage: "plus.square")
                    .font(.callout)
                    .foregroundStyle(app.settings.accent)
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 14).padding(.vertical, 6)
            .background(GeoReporter("btn-newplaylist"))

            Divider().background(Color(hex: "#232C3E")).padding(.horizontal, 10)

            SongListView()
                .frame(maxHeight: .infinity)
        }
        .background(settings.panelColor.opacity(0.5))
    }

    private func header(_ text: String, top: Bool = false) -> some View {
        Text(text.uppercased())
            .font(.caption2).fontWeight(.bold)
            .kerning(1.2)
            .foregroundStyle(Color(hex: "#5A6478"))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 14)
            .padding(.top, top ? 14 : 10)
            .padding(.bottom, 4)
    }

    private func sourceRow(_ icon: String, _ name: String, count: Int, active: Bool,
                           action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 9) {
                Image(systemName: icon)
                    .font(.system(size: 14))
                    .foregroundStyle(active ? app.settings.accent : Color(hex: "#8A94A8"))
                Text(name)
                    .font(.system(size: 13))
                    .foregroundStyle(active ? Color(hex: "#E8EDF5") : Color(hex: "#8A94A8"))
                    .lineLimit(1)
                Spacer()
                Text("\(count)")
                    .font(.caption2)
                    .foregroundStyle(Color(hex: "#5A6478"))
            }
            .padding(.horizontal, 14).padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(active ? app.settings.accent.opacity(0.12) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func prompt(_ title: String, current: String) -> String? {
        if ProcessInfo.processInfo.isDebugHooked {
            SpectrumAnalyzer.debugLog("AURORA prompt open title=\(title)")
        }
        let alert = NSAlert()
        alert.messageText = title
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
        field.stringValue = current
        alert.accessoryView = field
        let resp = alert.runModal()
        guard resp == .alertFirstButtonReturn else { return nil }
        let v = field.stringValue
        return v.isEmpty ? nil : v
    }
}

/// Popover-local scroll state. Backed by an ObservableObject box because
/// this SDK generation backs @State as a macro the build can't load — the
/// same workaround ContentView/TransportStrip use for their local state.
final class ScrollBox: ObservableObject {
    @Published var target: Int? = nil
    @Published var nonce = 0
}

struct SongListView: View {
    @EnvironmentObject var app: AppModel
    /// Focus intent for the search field. AppKit parks the window's first
    /// responder on the first text field when the window becomes key, so the
    /// space bar would be typed into the search box instead of toggling
    /// playback; we release that focus on launch (and on every play), and the
    /// model's space-key monitor only exempts the field when the user has
    /// intentionally focused it.
    @FocusState private var searchFocused: Bool
    /// One-shot "scroll to row" requests (the AURORA_SCROLL_TO dev hook).
    @StateObject private var scroll = ScrollBox()

    /// The currently displayed list for the selected source (library / recently
    /// played / a playlist) — single source of truth in the model; the view just
    /// reads it. (Previously this duplicated the switch from AppModel.)
    var songs: [Song] { app.sourceSongs }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                TextField("Search", text: Binding(
                    get: { app.library.search },
                    set: { app.library.search = $0 }
                ))
                .textFieldStyle(.plain)
                .font(.caption)
                .focused($searchFocused)
                .padding(6)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color(hex: "#101216")))
                Image(systemName: "magnifyingglass").font(.caption2).foregroundStyle(Color(hex: "#5A6478"))
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .onAppear {
                // Strip the auto-assigned focus so the space bar toggles
                // playback (Spotify behavior), not the search box.
                searchFocused = false
                app.searchFieldFocused = false
                NSApp.keyWindow?.makeFirstResponder(NSApp.keyWindow)
            }
            .onChange(of: searchFocused) { app.searchFieldFocused = $0 }
            .onChange(of: app.searchFieldFocused) { newValue in
                searchFocused = newValue
                if !newValue { NSApp.keyWindow?.makeFirstResponder(NSApp.keyWindow) }
            }

            // Play All — plays the current list (what's shown, incl. search) in order.
            Button {
                app.playAll()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "play.fill").font(.system(size: 10, weight: .bold))
                    Text("Play All").font(.caption).fontWeight(.semibold)
                    Spacer()
                    if !app.sourceSongs.isEmpty {
                        Text("\(app.sourceSongs.count)").font(.caption2).monospacedDigit()
                            .foregroundStyle(Color(hex: "#8A94A8"))
                    }
                }
                .padding(.horizontal, 12).padding(.vertical, 7)
                .background(
                    RoundedRectangle(cornerRadius: 8)
                        .fill(app.settings.accent.opacity(app.sourceSongs.isEmpty ? 0.05 : 0.16))
                )
                .foregroundStyle(app.settings.accent.opacity(app.sourceSongs.isEmpty ? 0.4 : 1))
            }
            .buttonStyle(.plain)
            .disabled(app.sourceSongs.isEmpty)
            .padding(.horizontal, 12).padding(.bottom, 8)
            .help("Play every song in this list, in order")

            // List (NOT ScrollView+LazyVStack, NOT a SwiftUI List): lazy
            // containers on macOS recycle rows after a scroll and the
            // recycled rows can desync from what they display — a click
            // lands on the row that USED to be there (song 50's tap plays
            // song 52), and a SwiftUI overlay "fixing" taps swallows the
            // scroll. An AppKit NSTableView resolves clicks against live
            // geometry and scrolls natively; the rows host SwiftUI content
            // for visuals only. See SongTable.swift.
            SongTable(
                app: app,
                songs: songs,
                currentSongID: app.currentSong?.id,
                isPlaying: app.engine.isPlaying,
                playlists: app.library.playlists,
                onPlaySong: { song in
                    app.queue = songs
                    app.play(song: song)
                },
                scrollToken: scroll.target.map { (index: $0, nonce: scroll.nonce) }
            )
            .padding(.horizontal, 6)
            .frame(maxHeight: .infinity)
            .onAppear {
                // Debug hook for scripted tests: AURORA_SCROLL_TO=<index>
                // scrolls the list to that row (centered) and logs the
                // outcome. Retries until the library has loaded (onAppear
                // can fire first) — gives tests a deterministic, trackpad-
                // free way to reach a deep row.
                if let s = ProcessInfo.processInfo.environment["AURORA_SCROLL_TO"],
                   let idx = Int(s), idx >= 0 {
                    func attempt(_ n: Int) {
                        guard !songs.isEmpty else {
                            if n < 30 {
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { attempt(n + 1) }
                            }
                            return
                        }
                        let target = min(idx, songs.count - 1)
                        scroll.target = target
                        scroll.nonce += 1
                        SpectrumAnalyzer.debugLog("AURORA scrollTo idx=\(target) id=\(songs[target].id)")
                    }
                    attempt(0)
                }
            }
        }
    }
}

struct SongRow: View {
    let song: Song
    let isCurrent: Bool
    let isPlaying: Bool
    @EnvironmentObject var app: AppModel

    var body: some View {
        HStack(spacing: 8) {
            // No index numbering: numbers clipped/wrapped at 3 digits and ate
            // horizontal space for little value (the user asked for the titles
            // to have that room). The 16 pt slot is kept solely as the
            // equalizer home for the currently playing row, so non-current
            // rows start flush left and their titles get the full width.
            if isCurrent && isPlaying {
                HStack(spacing: 2) {
                    ForEach(0..<3) { i in
                        Capsule()
                            .fill(app.settings.accent)
                            .frame(width: 2.5, height: [6, 11, 5][i])
                            .transition(.scale)
                    }
                }
                .frame(width: 16)
                .frame(maxHeight: .infinity, alignment: .bottom)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(song.title)
                    .font(.system(size: 12.5))
                    .foregroundStyle(isCurrent ? app.settings.accent : Color(hex: "#E8EDF5"))
                    .lineLimit(1)
                Text(song.artist)
                    .font(.caption2)
                    .foregroundStyle(Color(hex: "#8A94A8"))
                    .lineLimit(1)
            }
            Spacer()
            Text(song.duration.map { format($0) } ?? "–:––")
                .font(.caption2).monospacedDigit()
                .foregroundStyle(Color(hex: "#5A6478"))
        }
        .padding(.horizontal, 10).padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(isCurrent ? app.settings.accent.opacity(0.12) : Color.clear)
        )
        // Display only. All row input (click to play, right-click menu) is
        // handled by the SongTable's row container — the hosting view this
        // row lives in is hit-test-invisible. Keeping any SwiftUI gesture or
        // context menu here would create a second, competing input path in a
        // nested hosting view (which neither fires reliably nor can trap-safely).
    }

    func format(_ s: Double) -> String {
        let i = Int(s)
        return String(format: "%d:%02d", i / 60, i % 60)
    }
}
