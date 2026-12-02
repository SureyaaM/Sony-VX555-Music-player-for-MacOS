// AppModel.swift — shared state wiring playback, library, settings, spectrum
import SwiftUI
import Combine
import AppKit

/// Shared app model wiring the subsystems together.
final class AppModel: ObservableObject {
    let library = LibraryModel()
    let engine = PlaybackEngine()
    let settings = VisualizerSettings()
    let spectrum = SpectrumAnalyzer()
    let displayGuard = DisplaySleepGuard()
    /// The play queue + transport navigation (advance/next/previous, shuffle,
    /// repeat/blend decisions). Composed in (see init); the UI observes AppModel
    /// and the queue's state is forwarded from here, so every view keeps talking
    /// to a single `app` object.
    let queueManager: QueueManager

    private var cancellables = Set<AnyCancellable>()

    /// The currently selected sidebar source.
    @Published var selectedSource: SourceKind = .library

    /// True only when the user intentionally focused the search field.
    /// AppKit auto-parks the window's first responder on the search text
    /// field at launch (without user intent) — we must not treat that as
    /// "the user is typing" when the space bar lands.
    @Published var searchFieldFocused = false
    // The queue state lives in the composed QueueManager; these forwards let the
    // rest of the app (and the UI) keep reading a single `app` object. The
    // QueueManager's objectWillChange is forwarded up to AppModel (see init), so
    // the UI re-renders whenever the queue changes.
    /// Currently playing song (nil = idle).
    var currentSong: Song? { queueManager.currentSong }
    /// Songs the user is queued through right now (library scan or a playlist).
    var queue: [Song] {
        get { queueManager.queue }
        set { queueManager.queue = newValue }
    }
    /// Position in the queue.
    var queueIndex: Int {
        get { queueManager.queueIndex }
        set { queueManager.queueIndex = newValue }
    }
    /// Shuffled order of queue indices (used when shuffle is on).
    var shuffleOrder: [Int] {
        get { queueManager.shuffleOrder }
        set { queueManager.shuffleOrder = newValue }
    }
    /// Transient error surfaced to the UI (e.g. a track that failed to read).
    var errorMessage: String? {
        get { queueManager.errorMessage }
        set { queueManager.errorMessage = newValue }
    }

    enum SourceKind: Hashable {
        case library, recent
        case playlist(String)   // playlist id (uuid string)
    }

    /// App-wide space bar = play/pause (Spotify behavior). A local key
    /// monitor makes this work no matter which control holds keyboard focus —
    /// a button clicked with the mouse eats the space key and re-triggers
    /// itself instead. Text fields are exempt so search input is unaffected.
    private func installSpaceKeyMonitor() {
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == 49 else { return event }   // 49 = space
            let fr = NSApp.keyWindow?.firstResponder
            let intent = self?.searchFieldFocused ?? false
            if ProcessInfo.processInfo.isDebugHooked {
                SpectrumAnalyzer.debugLog("AURORA space-key: keyWindow=\(NSApp.keyWindow != nil) firstResponder=\(fr.map { String(describing: type(of: $0)) } ?? "nil") intent=\(intent)")
            }
            // Exempt only when the user INTENTIONALLY focused the search
            // field; a leftover field editor (auto-assigned at launch) must
            // not eat the space bar.
            if let fr = fr, (fr is NSText || fr is NSTextField), intent {
                return event   // actively typing — let the space type
            }
            self?.togglePlayPause()
            return nil         // consumed
        }
    }

    init() {
        // Compose the queue first (it needs the subsystems, all initialized above),
        // so the object is fully formed before any closure captures `self`.
        self.queueManager = QueueManager(engine: engine, library: library, settings: settings)
        installSpaceKeyMonitor()
        // The UI observes AppModel, not the QueueManager — forward the queue's
        // change signal up so SwiftUI re-renders whenever the queue changes.
        queueManager.objectWillChange
            .sink { [weak self] in self?.objectWillChange.send() }
            .store(in: &cancellables)
        // Every play (a click or an auto-advance) releases the search field's
        // focus so the Space key controls playback again (Spotify behavior).
        queueManager.onPlay = { [weak self] in self?.searchFieldFocused = false }
        // The spectrum must tap the engine's main-mixer; attach it once both exist.
        engine.attachSpectrum(spectrum)

        // Keep the display awake while audio plays (movie-style), release it
        // on pause/stop so an idle machine can still sleep normally.
        engine.$isPlaying
            .receive(on: RunLoop.main)
            .sink { [weak self] playing in
                self?.displayGuard.setActive(playing)
            }
            .store(in: &cancellables)

        // Wire track end -> advance (respecting blend).
        engine.onTrackFinished = { [weak self] in
            guard let self else { return }
            if self.settings.repeatMode == .one {
                if ProcessInfo.processInfo.isDebugHooked { SpectrumAnalyzer.debugLog("AURORA trigger=repeat-one") }
                if let song = self.currentSong { self.play(song: song) }
                return
            }
            self.advance()
        }

        // Refresh UI clock + drive spectrum physics.
        var diagTick = 0
        if ProcessInfo.processInfo.isDebugHooked {
            SpectrumAnalyzer.debugLog("AURORA init: isMainThread=" + (Thread.isMainThread ? "1" : "0"))
        }
        Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            self?.engine.refreshTime()
            self?.checkBlendHandoff()
            self?.objectWillChange.send()
            if ProcessInfo.processInfo.isDebugHooked, let self {
                diagTick += 1
                if diagTick % 10 == 0 {
                    SpectrumAnalyzer.debugLog("AURORA diag: " + self.engine.diagString())
                    // One line per second: the transport's truth. Tests use
                    // this to verify the clock (frozen while paused, advanced
                    // while playing) and tests use it to catch phantom
                    // advances (a play line appearing where none was expected).
                    SpectrumAnalyzer.debugLog(String(
                        format: "AURORA clock t=%.2f dur=%.2f playing=%d song=%@",
                        self.engine.currentTime, self.engine.duration,
                        self.engine.isPlaying ? 1 : 0,
                        self.currentSong?.title ?? "-"))
                }
            }
        }

        // Kick off the library scan. Offer the import panel only when the scan has
        // actually FINISHED and found nothing (a fixed-delay timer raced the scan and
        // popped a modal dialog over healthy launches). Never when the dev hook
        // already imported files.
        let devImport = ProcessInfo.processInfo.devEnv("AURORA_IMPORT")
        // NO scan at launch: load the SAVED library list (a JSON file — zero
        // folder access, so no Music/Apple-Music permission prompts until the
        // user hits Refresh or adds a folder in Settings). A truly empty
        // library (first launch, nothing saved) gets the import panel.
        library.loadLibrary()
        resyncQueue()
        if library.songs.isEmpty, devImport == nil {
            // Let the window come up before the modal panel.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                guard let self, self.library.songs.isEmpty else { return }
                if ProcessInfo.processInfo.isDebugHooked {
                    SpectrumAnalyzer.debugLog("AURORA panel: opening import panel (library empty)")
                }
                self.openPanel { urls in
                    if ProcessInfo.processInfo.isDebugHooked {
                        SpectrumAnalyzer.debugLog(String(format: "AURORA panel: user chose %d items", urls.count))
                    }
                    self.importURLs(urls)
                }
            }
        }

        // Dev/verification hook: AURORA_IMPORT="<path>" — one path PER LINE
        // (paths may contain spaces, so lines are the separator). Imports those
        // files and auto-plays the FIRST one (used to validate the full pipeline
        // without the file panel; no effect when unset).
        if let raw = devImport, !raw.isEmpty {
            let paths = raw.split(separator: "\n").map(String.init)
            let urls = paths.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath() }.filter { FileManager.default.fileExists(atPath: $0.path) }
            if !urls.isEmpty, let firstURL = urls.first {
                importURLs(urls)
                if let song = library.songs.first(where: { $0.url.path == firstURL.path }) {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                        self?.play(song: song)
                    }
                }
            }
        }

        // Dev hook (headless click replay): AURORA_CLICK_TEST="4,9,2,4;R;0,4,2"
        // — numbers are row indices of the CURRENT displayed source; R/L switch
        // to Recently Played / Library. Each step waits AURORA_CLICK_INTERVAL
        // seconds (default 2), ';' waits 12 s (load/transition). Every
        // simulated click logs the song displayed at that row, performs the
        // same model ops the SongTable handler does (queue = list; play(song:))
        // and dumps the whole displayed list afterwards — a mis-play shows up
        // here if the model data flow is at fault, and NOT if it is the
        // AppKit hit-test layer (which this hook bypasses).
        if let test = ProcessInfo.processInfo.devEnv("AURORA_CLICK_TEST"), !test.isEmpty {
            let interval = ProcessInfo.processInfo.environment["AURORA_CLICK_INTERVAL"].flatMap { Double($0) } ?? 2.0
            Task { @MainActor in
                func displayedList() -> [Song] {
                    switch self.selectedSource {
                    case .library: return self.library.filteredSongs
                    case .recent: return self.library.recentlyPlayed
                    case .playlist(let id):
                        if let pl = self.library.playlists.first(where: { $0.id == UUID(uuidString: id) }) {
                            return pl.songIDs.compactMap { sid in self.library.songs.first { $0.id == sid } }
                        }
                        return []
                    }
                }
                try? await Task.sleep(nanoseconds: 10_000_000_000) // loadLibrary settles
                for step in test.split(separator: ";") {
                    for token in step.split(separator: ",") {
                        let t = token.trimmingCharacters(in: .whitespaces)
                        try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                        if t == "R" { self.select(source: .recent) }
                        else if t == "L" { self.select(source: .library) }
                        else if let r = Int(t) {
                            let displayed = displayedList()
                            guard displayed.indices.contains(r) else {
                                SpectrumAnalyzer.debugLog("AURORA testclick OOR row=\(r) count=\(displayed.count)")
                                continue
                            }
                            let song = displayed[r]
                            SpectrumAnalyzer.debugLog("AURORA testclick src=\(self.selectedSource == .recent ? "recent" : "lib") row=\(r) shown=\(song.title)")
                            self.queue = displayed
                            self.play(song: song)
                        }
                        SpectrumAnalyzer.debugLog("AURORA testmap [\(displayedList().prefix(15).map(\.title).joined(separator: ","))]")
                    }
                    try? await Task.sleep(nanoseconds: 12_000_000_000)
                }
                SpectrumAnalyzer.debugLog("AURORA clicktest done")
            }
        }

        // Keep the active queue in step with the library. NOTE: this is the
        // CONSERVATIVE path (resyncQueue), not select(source:): a scan
        // finishing while the user has a queue must not rebuild it out from
        // under them unless the song SET actually changed — that rebuild was
        // moving the highlight/queue index (and thus the advance order) when
        // a scan's ordering differed, which read as "I picked song 5, it
        // plays 7". Explicit source switches still call select(source:).
        library.$songs
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.resyncQueue()
            }
            .store(in: &cancellables)
    }

    // MARK: Import (user-chosen files/folders, when ~/Music is inaccessible)

    private func openPanel(_ done: @escaping ([URL]) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.prompt = "Open"
        panel.message = "Choose music files or folders to import (the app can't read ~/Music without permission)."
        if panel.runModal() == .OK {
            var out: [URL] = []
            for url in panel.urls {
                if url.pathExtension.lowercased() == "mp3" {
                    out.append(url)
                } else if let items = try? FileManager.default.contentsOfDirectory(
                        at: url, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
                    out.append(contentsOf: items.filter { $0.pathExtension.lowercased() == "mp3" })
                }
            }
            done(out)
        }
    }

    func importURLs(_ urls: [URL]) {
        for url0 in urls {
            let url = url0.resolvingSymlinksInPath()   // canonical dedupe paths
            let (dur, tags) = LibraryModel.probe(url)   // one load: duration + tags
            var s = Song(id: library.stableID(for: url), url: url, title: tags.0, artist: tags.1, album: tags.2, duration: dur)
            s.isImported = true
            library.addSong(s)
        }
        let paths = Set(urls.map { $0.path })
        library.markImported(paths: paths)
        // No rescan here — a folder walk would re-trigger permission prompts
        // for exactly what the user just asked for. The imported songs are
        // merged in memory, re-sorted and PERSISTED; the next Refresh
        // reconciles them with the folders.
        library.resort()
        library.saveImported()
        library.saveLibrary()
        queue = library.songs
        resyncQueue()
        objectWillChange.send()
    }

    // MARK: Sources

    var sourceSongs: [Song] {
        switch selectedSource {
        case .library:  return library.filteredSongs
        case .recent:   return library.recentlyPlayed
        case .playlist(let id):
            guard let pl = library.playlists.first(where: { $0.id.uuidString == id }) else { return [] }
            return pl.songIDs.compactMap { sid in library.songs.first { $0.id == sid } }
        }
    }

    func select(source: SourceKind) {
        if ProcessInfo.processInfo.isDebugHooked {
            SpectrumAnalyzer.debugLog("AURORA trigger=select " + String(describing: source) + " current=" + (currentSong?.title ?? "nil"))
        }
        selectedSource = source
        queueManager.reloadQueue(sourceSongs)
    }

    /// Re-derive the queue after the library array has been replaced (a scan
    /// finished). CONSERVATIVE — the re-derivation rules (adopt the fresh
    /// instance, rebuild only when the song SET changed, keep the queue when the
    /// current song vanished) live in the QueueManager.
    func resyncQueue() {
        queueManager.resync(sourceSongs)
        objectWillChange.send()
    }

    // MARK: Navigation (forwarded to the QueueManager)

    var currentPosition: Int { queueManager.currentPosition }

    func songAt(_ position: Int) -> Song? { queueManager.songAt(position) }

    /// Called when the ACTIVE channel's data has fully played (the repeat-one
    /// case is handled above, in the track-end wiring).
    func advance() { queueManager.advance() }

    /// If blend is on and the current track is about to end, start a crossfade
    /// into the next track now (this is what eliminates the silent gap).
    private func checkBlendHandoff() { queueManager.checkBlendHandoff() }

    func seek(to t: Double) { queueManager.seek(to: t) }

    /// Play `song`, crossfading over `fade` when given (the search-field
    /// unfocus happens inside the QueueManager via its `onPlay` callback).
    func play(song: Song, fade: Double? = nil) { queueManager.play(song: song, fade: fade) }

    /// Start the whole list from the top (the "Play" button).
    func playAll() { queueManager.playAll(sourceSongs) }

    func playNext() { queueManager.playNext() }

    func playPrevious() { queueManager.playPrevious() }

    func togglePlayPause() { queueManager.togglePlayPause() }

    /// Flip shuffle and rebuild the order immediately (keeping the current song first).
    func toggleShuffle() { queueManager.toggleShuffle() }

    // MARK: Playlists (stored as references — original files never copied)

    func createPlaylist(_ name: String = "New Playlist") {
        if ProcessInfo.processInfo.isDebugHooked {
            SpectrumAnalyzer.debugLog("AURORA trigger=createplaylist (prompt already returned)")
        }
        library.addPlaylist(Playlist(name: name))
        objectWillChange.send()
    }

    func addToPlaylist(_ song: Song, playlistID: String) {
        guard let id = UUID(uuidString: playlistID) else { return }
        library.addToPlaylist(songID: song.id, playlistID: id)
        objectWillChange.send()
    }

    func removeAt(index: Int, playlistID: String) {
        guard let id = UUID(uuidString: playlistID) else { return }
        library.removeSong(at: index, playlistID: id)
        objectWillChange.send()
    }

    func removeFromPlaylist(_ song: Song, playlistID: String) {
        guard let id = UUID(uuidString: playlistID) else { return }
        library.removeFromPlaylist(songID: song.id, playlistID: id)
        objectWillChange.send()
    }

    func renamePlaylist(_ name: String, id: String) {
        guard let uuid = UUID(uuidString: id) else { return }
        library.renamePlaylist(name, id: uuid)
        objectWillChange.send()
    }

    func deletePlaylist(id: String) {
        guard let uuid = UUID(uuidString: id) else { return }
        library.deletePlaylist(id: uuid)
        if case .playlist(let cur) = selectedSource, cur == id {
            select(source: .library)
        }
    }
}
