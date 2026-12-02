// Models.swift — Song, Playlist, RepeatMode
import Foundation

struct Song: Identifiable, Hashable {
    let id: UUID
    let url: URL
    var title: String
    var artist: String
    var album: String
    var duration: Double?     // seconds, filled in after probing
    var isImported: Bool = false   // added via the import panel (not from the ~/Music scan)

    static func == (l: Song, r: Song) -> Bool { l.id == r.id }
    func hash(into h: inout Hasher) { h.combine(id) }
}

struct Playlist: Identifiable, Codable, Hashable {
    var id: UUID = UUID()
    var name: String
    var songIDs: [UUID] = []
}

enum RepeatMode: Int, CaseIterable {
    case off, all, one
    var symbol: String {
        switch self {
        case .off: return "repeat"
        case .all: return "repeat"
        case .one: return "repeat.1"
        }
    }
    var label: String {
        switch self {
        case .off: return "Repeat off"
        case .all: return "Repeat all"
        case .one: return "Repeat one"
        }
    }
}
