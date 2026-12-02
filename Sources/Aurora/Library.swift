// Library.swift — settings-folder roots, saved library list, scan-on-request,
// playlists. No scan happens at launch (the saved list loads instead) so the
// app never asks for folder access until the user hits Refresh (or adds a
// folder in Settings).
import Foundation
import AVFoundation
import UniformTypeIdentifiers

final class LibraryModel: ObservableObject {
    @Published var songs: [Song] = []
    @Published var playlists: [Playlist] = []
    @Published var scanning = false
    @Published var search: String = ""
    private var scanTask: Task<Void, Never>?

    // MARK: Roots — ONLY the folders the user added in Settings (persisted).
    // There is no hidden built-in root: on first launch the folder list is
    // empty and the import panel is the way in. The AURORA_MUSIC_ROOT env
    // override replaces everything (test hook).
    private static let rootsKey = "musicRoots.v1"
    @Published var musicRootPaths: [String] = []

    /// Roots may be stored home-relative (first launch) or absolute (picked in
    /// Settings) — resolve both correctly.
    static func resolveRoot(_ p: String) -> URL {
        if p.hasPrefix("/") { return URL(fileURLWithPath: p).resolvingSymlinksInPath() }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(p)
    }

    var allRoots: [URL] {
        if let override = ProcessInfo.processInfo.devEnv("AURORA_MUSIC_ROOT") {
            return [URL(fileURLWithPath: override).resolvingSymlinksInPath()]
        }
        return musicRootPaths.map { Self.resolveRoot($0) }
    }

    private func loadRoots() {
        let saved = UserDefaults.standard.stringArray(forKey: Self.rootsKey) ?? []
        // Drop roots that no longer exist on disk.
        let alive = saved.filter {
            var d: ObjCBool = false
            return FileManager.default.fileExists(
                atPath: Self.resolveRoot($0).path, isDirectory: &d) && d.boolValue
        }
        musicRootPaths = alive
        UserDefaults.standard.set(alive, forKey: Self.rootsKey)
    }

    func setMusicRoots(_ paths: [String]) {
        musicRootPaths = paths
        UserDefaults.standard.set(paths, forKey: Self.rootsKey)
    }

    // MARK: Saved library (JSON file — the launch-time source of truth)

    /// Data directory for persisted files. `AURORA_DATA_DIR` overrides it
    /// (test hook: lets the quicktest seed a library without touching the
    /// user's real one).
    static func dataDir() -> URL {
        let fm = FileManager.default
        let base: URL
        if let override = ProcessInfo.processInfo.devEnv("AURORA_DATA_DIR") {
            base = URL(fileURLWithPath: override)
        } else {
            base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("com.aurora.player")
        }
        try? fm.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }

    private struct LibraryDTO: Codable {
        var id: UUID?          // nil in seeds → assigned from the stable map
        var path: String
        var title: String
        var artist: String
        var album: String
        var duration: Double?
        var imported: Bool
    }

    /// Load the saved library at launch. NO folder enumeration happens here —
    /// a saved file's existence can't be checked through a denied TCC root,
    /// so saved entries are trusted as-is; Refresh (which the user triggers)
    /// is what reconciles them with the folders.
    func loadLibrary() {
        let url = Self.dataDir().appendingPathComponent("library.json")
        guard let data = try? Data(contentsOf: url) else {
            if ProcessInfo.processInfo.isDebugHooked {
                SpectrumAnalyzer.debugLog("AURORA loadLibrary: no library.json (first launch) at \(url.path)")
            }
            return
        }
        guard let list = try? JSONDecoder().decode([LibraryDTO].self, from: data) else {
            if ProcessInfo.processInfo.isDebugHooked {
                SpectrumAnalyzer.debugLog("AURORA loadLibrary: decode failed (\(data.count) bytes) — starting empty")
            }
            return
        }
        var loaded: [Song] = []
        for d in list {
            let u = URL(fileURLWithPath: d.path).resolvingSymlinksInPath()
            var s = Song(id: d.id ?? stableID(for: u), url: u,
                         title: d.title, artist: d.artist, album: d.album,
                         duration: d.duration)
            s.isImported = d.imported
            loaded.append(s)
        }
        Self.sortSongs(&loaded)
        songs = loaded
        if ProcessInfo.processInfo.isDebugHooked {
            SpectrumAnalyzer.debugLog("AURORA loadLibrary count=\(loaded.count)")
        }
    }

    func saveLibrary() {
        let dtos = songs.map {
            LibraryDTO(id: $0.id, path: $0.url.path, title: $0.title,
                       artist: $0.artist, album: $0.album,
                       duration: $0.duration, imported: $0.isImported)
        }
        guard let data = try? JSONEncoder().encode(dtos) else { return }
        let url = Self.dataDir().appendingPathComponent("library.json")
        do {
            try data.write(to: url, options: .atomic)
        } catch {
            if ProcessInfo.processInfo.isDebugHooked {
                SpectrumAnalyzer.debugLog("AURORA saveLibrary: write failed: \(error.localizedDescription)")
            }
            return
        }
        if ProcessInfo.processInfo.isDebugHooked {
            SpectrumAnalyzer.debugLog("AURORA saveLibrary count=\(dtos.count)")
        }
    }

    /// The one deterministic sort: imported first, then album/title, then a
    /// PATH tiebreaker (Swift's sort is not stable — identical tags would
    /// otherwise be ordered by whim on every rescan).
    static func sortSongs(_ list: inout [Song]) {
        list.sort {
            if $0.isImported != $1.isImported { return $0.isImported && !$1.isImported }
            let la = $0.album.lowercased(), ra = $1.album.lowercased()
            if la != ra { return la < ra }
            let lt = $0.title.lowercased(), rt = $1.title.lowercased()
            if lt != rt { return lt < rt }
            return $0.url.path < $1.url.path
        }
    }

    /// Re-sort the in-memory list in place (after an import).
    func resort() {
        Self.sortSongs(&songs)
    }

    init() {
        loadPlaylists()
        loadImported()
        loadRoots()
        // Last: the saved list (if any) is the superset of everything,
        // imported songs included.
        loadLibrary()
    }

    var filteredSongs: [Song] {
        guard !search.isEmpty else { return songs }
        let q = search.lowercased()
        return songs.filter {
            $0.title.lowercased().contains(q) ||
            $0.artist.lowercased().contains(q) ||
            $0.album.lowercased().contains(q)
        }
    }

    // MARK: User-imported songs (files picked via the import panel)

    func addSong(_ song: Song) {
        guard !songs.contains(where: { $0.url.path == song.url.path }) else { return }
        songs.append(song)
    }

    func markImported(paths: Set<String>) {
        for i in songs.indices {
            if paths.contains(songs[i].url.path) { songs[i].isImported = true }
        }
    }

    // MARK: Playlist mutation helpers (persisted; references only)

    private static let plistKey = "playlists.v1"

    func loadPlaylists() {
        guard let data = UserDefaults.standard.data(forKey: Self.plistKey),
              let pl = try? JSONDecoder().decode([Playlist].self, from: data) else { return }
        playlists = pl
    }

    func savePlaylists() {
        if let data = try? JSONEncoder().encode(playlists) {
            UserDefaults.standard.set(data, forKey: Self.plistKey)
        }
    }

    func addPlaylist(_ pl: Playlist) {
        playlists.append(pl)
        savePlaylists()
    }

    func addToPlaylist(songID: UUID, playlistID: UUID) {
        guard let idx = playlists.firstIndex(where: { $0.id == playlistID }),
              !playlists[idx].songIDs.contains(songID) else { return }
        playlists[idx].songIDs.append(songID)
        savePlaylists()
    }

    func removeFromPlaylist(songID: UUID, playlistID: UUID) {
        guard let idx = playlists.firstIndex(where: { $0.id == playlistID }) else { return }
        playlists[idx].songIDs.removeAll { $0 == songID }
        savePlaylists()
    }

    func removeSong(at index: Int, playlistID: UUID) {
        guard let idx = playlists.firstIndex(where: { $0.id == playlistID }),
              playlists[idx].songIDs.indices.contains(index) else { return }
        playlists[idx].songIDs.remove(at: index)
        savePlaylists()
    }

    func renamePlaylist(_ name: String, id: UUID) {
        guard let idx = playlists.firstIndex(where: { $0.id == id }) else { return }
        playlists[idx].name = name
        savePlaylists()
    }

    func deletePlaylist(id: UUID) {
        playlists.removeAll { $0.id == id }
        savePlaylists()
    }

    // MARK: Stable song identity

    /// Song ids are STABLE per file path (persisted), so a re-scan or a
    /// reload keeps the same UUIDs — rescan/reload never break the
    /// now-playing highlight, queue position, or playlist references.
    private static let songIDKey = "songIDs.v1"
    private var idMap: [String: String]?
    private let idLock = NSLock()

    /// UUID for a file path: the persisted one, or a freshly minted (and
    /// persisted) one. Safe to call repeatedly — the map is cached and the
    /// defaults are written at most once per batch.
    func stableID(for url: URL) -> UUID {
        let path = url.path
        idLock.lock()
        defer { idLock.unlock() }
        if idMap == nil {
            idMap = (UserDefaults.standard.dictionary(forKey: Self.songIDKey) as? [String: String]) ?? [:]
        }
        if let str = idMap?[path], let u = UUID(uuidString: str) { return u }
        let u = UUID()
        idMap?[path] = u.uuidString
        UserDefaults.standard.set(idMap, forKey: Self.songIDKey)
        return u
    }

    /// Refresh the id cache (call before a batch, e.g. a scan).
    func primeIDCache() {
        idLock.lock()
        defer { idLock.unlock() }
        idMap = (UserDefaults.standard.dictionary(forKey: Self.songIDKey) as? [String: String]) ?? [:]
    }

    /// Drop stable-ID entries whose path no longer maps to a current song.
    /// Called after a scan: without it the map grows forever, because renamed,
    /// moved, or deleted files leave orphan path→UUID entries in UserDefaults.
    func pruneIDCache(toPaths paths: Set<String>) {
        idLock.lock()
        defer { idLock.unlock() }
        guard var m = idMap else { return }
        let before = m.count
        for path in m.keys where !paths.contains(path) { m[path] = nil }
        if m.count != before {
            UserDefaults.standard.set(m, forKey: Self.songIDKey)
            idMap = m
        }
    }

    // MARK: Imported songs persistence (legacy defaults key; the library
    // file is the newer superset, but the defaults key is kept as the
    // pre-file-launch fallback).

    private struct ImportedDTO: Codable {
        var id: UUID?          // added later; old saves decode with nil
        var path: String
        var title: String
        var artist: String
        var album: String
        var duration: Double?
    }

    private static let importedKey = "importedSongs.v1"

    func loadImported() {
        guard let data = UserDefaults.standard.data(forKey: Self.importedKey),
              let list = try? JSONDecoder().decode([ImportedDTO].self, from: data) else { return }
        for d in list {
            let u = URL(fileURLWithPath: d.path).resolvingSymlinksInPath()
            var s = Song(id: d.id ?? stableID(for: u), url: u, title: d.title, artist: d.artist, album: d.album, duration: d.duration)
            s.isImported = true
            addSong(s)
        }
    }

    func saveImported() {
        let dtos = songs.filter { $0.isImported }.map {
            ImportedDTO(id: $0.id, path: $0.url.path, title: $0.title, artist: $0.artist, album: $0.album, duration: $0.duration)
        }
        if let data = try? JSONEncoder().encode(dtos) {
            UserDefaults.standard.set(data, forKey: Self.importedKey)
        }
    }

    // MARK: Scan (user-triggered ONLY: Refresh button, Library menu, or a
    // Settings folder change — never at launch, never on a timer)

    /// Scans every accessible settings root and reconciles with the saved
    /// list:
    ///   • an accessible root is AUTHORITATIVE — stale entries under it are
    ///     dropped (a file that vanished from a readable folder is gone),
    ///   • an INACCESSIBLE root (TCC denied, or removed since) keeps its
    ///     saved entries — `fileExists` can't tell "deleted" from "no
    ///     permission", and silently eating the user's library is the worst
    ///     failure mode,
    ///   • imported (user-picked) songs are always kept, and their flag is
    ///     carried onto the fresh scan instance.
    @discardableResult
    func rescan() -> [Song] {
        let fm = FileManager.default
        // New SDK: UTType(importedAs:) is non-optional.
        let mp3 = UTType(importedAs: "audio/mpeg")
        var found: [String: Song] = [:]
        // Roots are canonicalized in allRoots, and every song path in this
        // system is canonical (resolvingSymlinksInPath at import/scan/load),
        // so plain path-prefix comparison is the safe, deterministic check.
        let scannedRoots = Set(allRoots.map { $0.path })
        primeIDCache()
        for root in allRoots {
            guard accessOK(root) else { continue }   // denied/missing → keep saved
            if let en = fm.enumerator(
                at: root,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles, .skipsPackageDescendants]
            ) {
                for case let url0 as URL in en {
                    // Canonicalize (/tmp → /private/tmp, …) so path-based
                    // dedupe and stable IDs agree across import/scan/load.
                    let url = url0.resolvingSymlinksInPath()
                    let ext = url.pathExtension.lowercased()
                    let contentType = try? url.resourceValues(forKeys: [.contentTypeKey]).contentType
                    let ok = ext == "mp3" || contentType == mp3
                    guard ok, found[url.path] == nil else { continue }
                    let (dur, tags) = Self.probe(url)
                    found[url.path] = Song(id: stableID(for: url), url: url,
                                            title: tags.0, artist: tags.1, album: tags.2,
                                            duration: dur)
                }
            }
        }
        if ProcessInfo.processInfo.isDebugHooked {
            SpectrumAnalyzer.debugLog(String(
                format: "AURORA scan: found=%d rootsOK=%d/%d preScan=%d",
                found.count, scannedRoots.count, allRoots.count, songs.count))
        }

        func underScanned(_ path: String) -> Bool {
            let p = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
            return scannedRoots.contains { p == $0 || p.hasPrefix($0 + "/") }
        }

        var result = Array(found.values)
        var resultPaths = Set(result.map { $0.url.path })
        for s in songs where !resultPaths.contains(s.url.path) {
            // Keep saved entries UNLESS their root was actually scanned
            // (authoritative) and no longer contains the file.
            if underScanned(s.url.path) { continue }
            if !resultPaths.contains(s.url.path) {
                result.append(s)
                resultPaths.insert(s.url.path)
            }
        }
        // Carry the imported flag onto fresh scan instances.
        let importedPaths = Set(songs.filter { $0.isImported }.map { $0.url.path })
        for i in result.indices where importedPaths.contains(result[i].url.path) {
            result[i].isImported = true
        }
        Self.sortSongs(&result)
        pruneIDCache(toPaths: Set(result.map { $0.url.path }))
        return result
    }

    /// Non-blocking scan: runs on a background thread, updates the UI when
    /// done, and PERSISTS the result (the saved list must follow every
    /// scan, or the next launch would revert to stale data).
    func rescanAsync(_ done: (() -> Void)? = nil) {
        guard !scanning else { return }
        scanning = true
        let model = self
        let task = Task.detached(priority: .userInitiated) {
            let result = model.rescan()
            await MainActor.run {
                model.songs = result
                model.scanning = false
                model.objectWillChange.send()
                model.saveLibrary()
                if ProcessInfo.processInfo.isDebugHooked {
                    let first = result.isEmpty ? "" : " first=\(result.first!.title)"
                    SpectrumAnalyzer.debugLog(String(format: "AURORA scan finished count=%d%@", result.count, first))
                }
                done?()
            }
        }
        scanTask = task
    }

    private func accessOK(_ root: URL) -> Bool {
        let fm = FileManager.default
        var dir: ObjCBool = false
        guard fm.fileExists(atPath: root.path, isDirectory: &dir), dir.boolValue else { return false }
        return (try? fm.contentsOfDirectory(atPath: root.path)) != nil
    }

    // MARK: Metadata probing

    /// One AVURLAsset load per file (duration + tags together — halves the
    /// metadata I/O per song, which matters at 300+ files).
    static func probe(_ url: URL) -> (Double?, (String, String, String)) {
        let asset = AVURLAsset(url: url)
        let d = asset.duration.seconds
        let dur = d.isFinite && d >= 0 ? d : nil
        return (dur, readTags(asset, url: url))
    }

    /// Title/artist/album from an already-loaded asset, so every probe path
    /// shares one metadata read. Match on the raw commonKey values — the Swift
    /// spellings were renamed across SDKs, but the raw values are stable.
    private static func readTags(_ asset: AVAsset, url: URL) -> (String, String, String) {
        let fallback = url.deletingPathExtension().lastPathComponent
            .replacingOccurrences(of: "^\\d{1,3}\\s+", with: "", options: .regularExpression)
        var title = fallback
        var artist = "Unknown Artist"
        var album = "Unknown Album"
        for item in asset.metadata {
            let key = item.commonKey?.rawValue ?? ""
            let val = item.stringValue ?? ""
            switch key {
            case "title":  if !val.isEmpty { title = val }
            case "artist": if !val.isEmpty { artist = val }
            case "album":  if !val.isEmpty { album = val }
            default: break
            }
        }
        return (title, artist, album)
    }

    // MARK: Recently played (stored in UserDefaults)

    private static let recentKey = "recentPlayedURLs"
    private static let recentMax = 12

    func recordPlayed(_ song: Song) {
        var list = UserDefaults.standard.stringArray(forKey: Self.recentKey) ?? []
        list.removeAll { $0 == song.url.path }
        list.insert(song.url.path, at: 0)
        if list.count > Self.recentMax { list = Array(list.prefix(Self.recentMax)) }
        UserDefaults.standard.set(list, forKey: Self.recentKey)
    }

    var recentlyPlayed: [Song] {
        let paths = UserDefaults.standard.stringArray(forKey: Self.recentKey) ?? []
        return paths.compactMap { p in
            let u = URL(fileURLWithPath: p).resolvingSymlinksInPath()
            return songs.first { $0.url.path == p } ??
                   Song(id: UUID(), url: u, title: u.deletingPathExtension().lastPathComponent,
                        artist: "Unknown Artist", album: "Unknown Album", duration: nil)
        }
    }
}
