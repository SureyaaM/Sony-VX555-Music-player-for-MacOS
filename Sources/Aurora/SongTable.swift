// SongTable.swift — the song list, hosted on AppKit's NSTableView
//
// Why not a SwiftUI List (or ScrollView+LazyVStack): on macOS both kinds of
// lazy containers recycle rows after a scroll, and the recycled rows can
// desync from what they display — a click lands on the row that USED to be
// there ("I picked song 3, song 5 plays"), and only the second click works.
//
// An NSTableView resolves clicks and keys against the LIVE table geometry, so
// the row under the pointer is always the row that plays; scrolling is the
// table's own (a SwiftUI overlay on top of a lazy list swallows it). Row
// content (title, artist, duration, the equalizer) is still SwiftUI — each
// table row hosts a SongRow in a reused NSHostingView, visuals only; the row
// itself is the input target.
import AppKit
import SwiftUI

struct SongTable: NSViewRepresentable {
    /// Injected into every row's hosting view: the per-row NSHostingView is
    /// a detached hosting root and does NOT inherit the app's environment,
    /// so SongRow's @EnvironmentObject must be provided explicitly or it
    /// traps the moment a row body touches it.
    let app: AppModel
    var songs: [Song]
    var currentSongID: UUID?
    var isPlaying: Bool
    var playlists: [Playlist]
    var onPlaySong: (Song) -> Void
    /// Scroll to this row (centered) when the token changes; nil = don't touch.
    var scrollToken: (index: Int, nonce: Int)?

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        // Deep black (OLED) comes from the SwiftUI Color.black layer below.
        // NSScrollView's draw flag only covers the scroll view's own frame:
        // the CLIP VIEW (contentView) has its own separate drawsBackground
        // flag that defaults to true, and it paints the system control
        // background (dark grey in dark mode) behind the table — that was
        // the "grey pane". Both layers must opt out, and the table itself
        // must not paint its default control background either.
        scroll.drawsBackground = false
        scroll.contentView.drawsBackground = false
        scroll.contentView.backgroundColor = .clear
        scroll.borderType = .noBorder

        let table = NSTableView()
        table.headerView = nil
        table.style = .plain
        table.rowHeight = 39
        // The app's deep-black (OLED) background is a SwiftUI Color.black layer
        // underneath; the table must not paint its default control-background
        // (dark gray) over it. Rows themselves are transparent.
        table.backgroundColor = .clear
        table.intercellSpacing = NSSize(width: 0, height: 0)
        table.selectionHighlightStyle = .none
        table.usesAutomaticRowHeights = false
        table.allowsMultipleSelection = false
        table.allowsEmptySelection = true
        table.focusRingType = .none

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("song"))
        column.width = 220
        table.addTableColumn(column)

        let coord = context.coordinator
        table.dataSource = coord
        table.delegate = coord
        table.target = coord
        table.action = #selector(Coordinator.rowClicked(_:))

        scroll.documentView = table
        coord.table = table
        coord.scrollView = scroll
        coord.column = column
        return scroll
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.update(with: self)
    }
}

extension SongTable {
    /// One pooled row: the hosting view plus what it last rendered, so a
    /// re-render happens only when the row's visible state actually changed.
    ///
    /// THE ROW IS THE INPUT TARGET (Spotify's model): the hosting view is a
    /// purely visual layer — hit-test-invisible for ALL mouse events — so a
    /// left-click lands here, on the container, which knows its own row
    /// index and plays from the model directly. Nothing about which song
    /// plays depends on the hosting view or on the hosting's willingness to
    /// forward events it doesn't claim; the pooled container and its
    /// rowIndex move together with the table row, so the row under the
    /// pointer is always the song that plays. Right-click lands here too and
    /// presents the AppKit menu (no SwiftUI context menu in a nested
    /// hosting view ever fires — and its closure could trap on a missing
    /// environment object).
    final class RowContainer: NSView {
        let hosting = RowHostingView(rootView: AnyView(EmptyView()))
        var songID: UUID?
        var wasCurrent = false
        var wasPlaying = false
        var wasTitle: String?
        /// The table row this container is currently installed in.
        var rowIndex = -1
        /// The coordinator that built this container (menu presenter / tap target).
        weak var owner: Coordinator?

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            hosting.translatesAutoresizingMaskIntoConstraints = false
            addSubview(hosting)
            NSLayoutConstraint.activate([
                hosting.topAnchor.constraint(equalTo: topAnchor),
                hosting.bottomAnchor.constraint(equalTo: bottomAnchor),
                hosting.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
                hosting.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            ])
        }
        required init?(coder: NSCoder) { fatalError() }

        /// A click on a row plays even when the app is NOT frontmost: the
        /// click that activates the app is processed, not swallowed
        /// (NSView's default would make the first click merely bring the
        /// window forward and require a second click to do anything).
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        /// A scroll passing over this row: stamp the moment the list moved.
        /// A press landing within the settle window after such a move is a
        /// finger-drift artifact — the list shifted between what the user
        /// was looking at and the press — not an intent (see mouseDown).
        override func scrollWheel(with event: NSEvent) {
            owner?.noteMove()
            super.scrollWheel(with: event)
        }

        /// A click anywhere on the row: select (keeps keyboard/arrow-nav
        /// continuity) and play. Consumed here — the table never sees the
        /// event, so there is exactly one code path per click. The row is
        /// resolved from the click's LIVE position in the table, not from
        /// this container's cached rowIndex: a recycled container can lag a
        /// render or two behind a re-sorted list, and the position — not the
        /// cache — is the ground truth for which row the user hit.
        ///
        /// Settle guard: if the list moved (a scroll — trackpad finger
        /// drift — or a re-sort) within the settle window before this
        /// press, the pointer is over a different row than the one the
        /// user aimed at; the press is a race, not an intent. Apple Music
        /// and Spotify swallow such clicks; so do we (default 0.35 s,
        /// tunable via AURORA_CLICK_WINDOW).
        override func mouseDown(with event: NSEvent) {
            guard let owner else { return }
            let window = ProcessInfo.processInfo.environment["AURORA_CLICK_WINDOW"].flatMap(Double.init) ?? 0.35
            let sinceMove = Date().timeIntervalSince(owner.lastMoveAt)
            if sinceMove < window {
                if ProcessInfo.processInfo.isDebugHooked {
                    SpectrumAnalyzer.debugLog(String(
                        format: "AURORA trigger=tableclick idx=%d shown=%@ suppressed moved=%.0fms",
                        rowIndex, owner.shownTitle(at: rowIndex) ?? "?", sinceMove * 1000))
                }
                return
            }
            owner.rowTapped(row: rowIndex, event: event)
        }

        /// Right-click: the row's context menu, presented by the coordinator
        /// at the cursor (Play + per-playlist add/remove, built from live
        /// data). Row resolved from live geometry for the same reason as
        /// mouseDown above.
        override func rightMouseDown(with event: NSEvent) {
            owner?.showRowMenu(row: rowIndex, event: event)
        }
    }

    /// Purely visual host for the row's SwiftUI content. It claims no mouse
    /// events at all: hitTest returns nil for every event, so left clicks
    /// and right clicks both fall through to the RowContainer (the input
    /// target — see its comment). Rendering and the equalizer's state
    /// updates are unaffected by hit-testing.
    final class RowHostingView: NSHostingView<AnyView> {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        private static let rowID = NSUserInterfaceItemIdentifier("songrow")
        var parent: SongTable
        var app: AppModel
        weak var table: NSTableView?
        weak var scrollView: NSScrollView?
        weak var column: NSTableColumn?
        private var lastIDs: [UUID] = []
        private var lastScrollToken: Int?
        private var geomTimer: Timer?
        /// The last moment the list under the pointer moved — a scroll
        /// (trackpad finger drift) or a structural change (a re-sort moves
        /// rows out from under the user's gaze). A press within the settle
        /// window after this moment is a race, not an intent (RowContainer
        /// .mouseDown).
        var lastMoveAt = Date.distantPast
        func noteMove() { lastMoveAt = Date() }
        /// The title a row's installed container is currently displaying
        /// (the user's perception of what that row shows) — for the debug
        /// log's shown= field.
        func shownTitle(at row: Int) -> String? {
            guard row >= 0, row < table?.numberOfRows ?? 0 else { return nil }
            return (table?.view(atColumn: 0, row: row, makeIfNecessary: false) as? RowContainer)?.wasTitle
        }

        init(_ parent: SongTable) {
            self.parent = parent
            self.app = parent.app
            super.init()
            if ProcessInfo.processInfo.isDebugHooked {
                // Keep the geometry oracle fresh even when the scroll is
                // settled (the harness aims clicks at the LAST reported frame).
                geomTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
                    self?.geomReport()
                }
            }
        }

        deinit { geomTimer?.invalidate() }

        func update(with newParent: SongTable) {
            let ids = newParent.songs.map { $0.id }
            let structureChanged = ids != lastIDs
            parent = newParent
            app = newParent.app
            lastIDs = ids
            guard let t = table else { return }

            // The table must always be as wide as its slot.
            if let scroll = scrollView {
                column?.width = max(120.0, scroll.contentView.bounds.width)
            }
            if structureChanged {
                t.reloadData()
                // Rows just moved out from under the user's gaze — stamp the
                // move so a press within the settle window is treated as a
                // race, not an intent.
                lastMoveAt = Date()
            } else {
                renderVisibleRows(t)
            }
            if let token = parent.scrollToken, token.nonce != lastScrollToken {
                lastScrollToken = token.nonce
                centerRow(token.index, in: t)
                lastMoveAt = Date()
            }
        }

        /// Re-render the rows currently on screen whose visible state changed
        /// (current-song highlight, playing, title). Rows that scrolled away
        /// re-render via `viewFor` when they come back.
        private func renderVisibleRows(_ t: NSTableView) {
            guard let content = t.enclosingScrollView?.contentView else { return }
            let top = content.bounds.origin.y
            let bottom = top + content.bounds.height
            for row in 0..<t.numberOfRows {
                let y = t.rect(ofRow: row).minY
                guard y >= top - t.rowHeight, y < bottom else { continue }
                guard let c = t.view(atColumn: 0, row: row, makeIfNecessary: false) as? RowContainer else { continue }
                let song = parent.songs[row]
                let isCurrent = song.id == parent.currentSongID
                if c.songID != song.id || c.wasCurrent != isCurrent || c.wasPlaying != parent.isPlaying || c.wasTitle != song.title {
                    c.hosting.rootView = AnyView(rowContent(song: song, isCurrent: isCurrent))
                    c.songID = song.id
                    c.wasCurrent = isCurrent
                    c.wasPlaying = parent.isPlaying
                    c.wasTitle = song.title
                }
                // Keep the cached row index in step with wherever the table
                // actually has this container installed (it is the fallback
                // for live-geometry resolution in rowTapped/showRowMenu).
                c.rowIndex = row
            }
        }

        private func centerRow(_ index: Int, in t: NSTableView) {
            guard t.numberOfRows > 0 else { return }
            let row = max(0, min(index, t.numberOfRows - 1))
            t.scrollRowToVisible(row)
            if let scroll = scrollView {
                let rowH = t.rowHeight
                let mid = CGFloat(row) * rowH + rowH / 2
                let target = max(0.0, mid - scroll.contentView.bounds.height / 2)
                scroll.contentView.scroll(to: NSPoint(x: 0, y: target))
                scroll.contentView.display()
            }
            renderVisibleRows(t)
            geomReport()
        }

        // MARK: Data source

        func numberOfRows(in tableView: NSTableView) -> Int {
            parent.songs.count
        }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard row < parent.songs.count else { return nil }
            // Identifier-based pooling: the table hands back a container it
            // already unattached from another row, so a container can never
            // be installed in two rows at once.
            let container = (tableView.makeView(withIdentifier: Self.rowID, owner: nil) as? RowContainer)
                ?? makeRowView()
            let song = parent.songs[row]
            let isCurrent = song.id == parent.currentSongID
            container.hosting.rootView = AnyView(rowContent(song: song, isCurrent: isCurrent))
            container.songID = song.id
            container.wasCurrent = isCurrent
            container.wasPlaying = parent.isPlaying
            container.wasTitle = song.title
            container.rowIndex = row
            container.owner = self
            return container
        }

        /// The SwiftUI content of one row, with the app's environment
        /// injected (the hosting view is a detached root — see SongTable.app).
        /// Display only: all input (click, right-click) is handled by the
        /// RowContainer, so the row carries no callbacks of its own.
        private func rowContent(song: Song, isCurrent: Bool) -> AnyView {
            AnyView(
                SongRow(song: song, isCurrent: isCurrent,
                         isPlaying: parent.isPlaying)
                .environmentObject(app)
            )
        }

        private func makeRowView() -> RowContainer {
            let container = RowContainer(frame: .zero)
            container.identifier = Self.rowID
            container.owner = self
            return container
        }

        // MARK: Input

        /// Resolve the row a click actually hit, from its live position in
        /// the table. Falls back to the container's cached rowIndex when the
        /// table is gone (it cannot be — the container lives in it — but the
        /// fallback keeps the path total).
        private func resolveRow(_ cached: Int, at event: NSEvent?) -> Int {
            guard let t = table, let e = event else { return cached }
            let p = t.convert(e.locationInWindow, from: nil)
            let live = t.row(at: p)
            if live >= 0, live < t.numberOfRows { return live }
            return cached
        }

        /// A left-click landed on a row container (the hosting view is
        /// hit-test-invisible, so the click can only arrive here). Select the
        /// row in the table — which keeps arrow-key navigation anchored where
        /// the user just clicked — then play. This is the single, direct
        /// click path: no reliance on the event reaching the table, on the
        /// table's selection change, or on a hosting view forwarding it.
        func rowTapped(row: Int, event: NSEvent? = nil) {
            let resolved = resolveRow(row, at: event)
            guard resolved >= 0, resolved < parent.songs.count else { return }
            table?.selectRowIndexes(IndexSet(integer: resolved), byExtendingSelection: false)
            if ProcessInfo.processInfo.isDebugHooked {
                // "shown" is the title the clicked container is DISPLAYING —
                // the user's perception of what they clicked. The test
                // harness asserts shown == played; a desync between the two
                // is exactly the "click plays another song" bug.
                var line = "AURORA trigger=tableclick idx=\(resolved)"
                if resolved != row { line += " (container row=\(row))" }
                line += " shown=\(shownTitle(at: row) ?? "?")"
                line += String(format: " sinceMove=%.0fms", Date().timeIntervalSince(lastMoveAt) * 1000)
                SpectrumAnalyzer.debugLog(line)
            }
            parent.onPlaySong(parent.songs[resolved])
        }

        /// Fires on selection changes the TABLE itself makes — i.e. keyboard
        /// navigation (arrow keys). Mouse clicks are consumed by the row
        /// container (see rowTapped) and never reach the table, so this path
        /// cannot double-fire with a click.
        @objc func rowClicked(_ sender: Any?) {
            guard let t = table else { return }
            let row = t.selectedRow
            guard row >= 0, row < parent.songs.count else { return }
            if ProcessInfo.processInfo.isDebugHooked {
                SpectrumAnalyzer.debugLog(String(format: "AURORA trigger=tableclick idx=%d", row))
            }
            parent.onPlaySong(parent.songs[row])
        }

        /// The row's context menu, built from live data. Presented by the
        /// row container on a right-click (the hosting view is hit-test-
        /// invisible for the right button, so the event lands on the
        /// container, which calls this) — and also by the table's own
        /// menuFor: delegate if a right-click ever lands on the table
        /// directly.
        private func buildMenu(for row: Int) -> NSMenu? {
            guard row >= 0, row < parent.songs.count else { return nil }
            let song = parent.songs[row]
            let menu = NSMenu()
            let play = NSMenuItem(title: "Play", action: #selector(contextPlayAction(_:)), keyEquivalent: "")
            play.target = self
            play.representedObject = ["row": row] as [String: Any]
            menu.addItem(play)
            if !parent.playlists.isEmpty { menu.addItem(.separator()) }
            for pl in parent.playlists {
                let has = pl.songIDs.contains(song.id)
                let item = NSMenuItem(title: has ? "Remove from \(pl.name)" : "Add to \(pl.name)",
                                      action: #selector(contextPlaylistAction(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = ["row": row, "pl": pl.id.uuidString,
                                          "remove": has] as [String: Any]
                menu.addItem(item)
            }
            if ProcessInfo.processInfo.isDebugHooked {
                SpectrumAnalyzer.debugLog(String(format: "AURORA menu row=%d items=%d", row, menu.numberOfItems))
            }
            return menu
        }

        /// Right-click on a row container: present the menu at the cursor.
        /// Row resolved from live geometry (same rationale as rowTapped).
        func showRowMenu(row: Int, event: NSEvent? = nil) {
            let resolved = resolveRow(row, at: event)
            guard let menu = buildMenu(for: resolved) else { return }
            let at = event?.locationInWindow ?? NSPoint.zero
            menu.popUp(positioning: nil, at: at, in: nil)
        }

        func tableView(_ tableView: NSTableView, menuForTableColumn tableColumn: NSTableColumn?, row: Int) -> NSMenu? {
            buildMenu(for: row)
        }

        @objc private func contextPlayAction(_ sender: NSMenuItem) {
            guard let d = sender.representedObject as? [String: Any],
                  let row = d["row"] as? Int, row < parent.songs.count else { return }
            let song = parent.songs[row]
            if ProcessInfo.processInfo.isDebugHooked {
                SpectrumAnalyzer.debugLog(String(format: "AURORA trigger=tablectx idx=%d", row))
            }
            parent.onPlaySong(song)
        }

        @objc private func contextPlaylistAction(_ sender: NSMenuItem) {
            guard let d = sender.representedObject as? [String: Any],
                  let row = d["row"] as? Int, let pl = d["pl"] as? String,
                  row < parent.songs.count else { return }
            let song = parent.songs[row]
            if ProcessInfo.processInfo.isDebugHooked {
                SpectrumAnalyzer.debugLog(String(format: "AURORA trigger=tablectx idx=%d pl=%@", row, pl))
            }
            if let remove = d["remove"] as? Bool, remove {
                app.removeFromPlaylist(song, playlistID: pl)
            } else {
                app.addToPlaylist(song, playlistID: pl)
            }
        }

        // MARK: Geometry oracle (AURORA_DEBUG)

        func scrollViewDidScroll(_ notification: Notification) {
            if ProcessInfo.processInfo.isDebugHooked { geomReport() }
        }

        private func geomReport() {
            guard ProcessInfo.processInfo.isDebugHooked,
                  let t = table, let window = t.window,
                  let content = t.enclosingScrollView?.contentView else { return }
            let winH = window.frame.height
            let top = content.bounds.origin.y
            let bottom = top + content.bounds.height
            for row in 0..<min(t.numberOfRows, 400) {
                let rect = t.rect(ofRow: row)
                guard rect.minY >= top - t.rowHeight, rect.minY < bottom else { continue }
                let inWindow = content.convert(
                    NSRect(x: 0, y: rect.minY, width: rect.width, height: rect.height), to: nil)
                // Convert AppKit's bottom-left origin to the top-left space the
                // scripted tests aim at.
                SpectrumAnalyzer.debugLog(String(
                    format: "AURORA geom row%d x=%.1f y=%.1f w=%.1f h=%.1f",
                    row, inWindow.minX, winH - inWindow.maxY, inWindow.width, inWindow.height))
            }
        }
    }
}
