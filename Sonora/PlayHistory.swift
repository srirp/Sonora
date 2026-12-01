import Foundation
import Observation

/// A song that was played, remembered for the Home screen.
struct RecentPlay: Codable, Identifiable {
    /// Track.id (for Drive songs this is derived from the Drive file ID).
    var id: UUID
    /// Set for Drive songs; nil for songs stored on the device.
    var drive: SavedDriveFile?
    var title: String
    var artist: String
    var date: Date
}

/// The last songs played, newest first.
@Observable
final class PlayHistoryStore {
    static let shared = PlayHistoryStore()

    private static let key = "sonora_play_history"
    private static let limit = 30

    private(set) var items: [RecentPlay] = []

    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.key),
           let decoded = try? JSONDecoder().decode([RecentPlay].self, from: data) {
            items = decoded
        }
    }

    func record(track: Track, file: DriveFile?) {
        items.removeAll { $0.id == track.id }
        items.insert(
            RecentPlay(id: track.id, drive: file.map(SavedDriveFile.init), title: track.title, artist: track.artist, date: Date()),
            at: 0
        )
        if items.count > Self.limit { items.removeLast(items.count - Self.limit) }
        if let data = try? JSONEncoder().encode(items) {
            UserDefaults.standard.set(data, forKey: Self.key)
        }
    }

    func clear() {
        items = []
        UserDefaults.standard.removeObject(forKey: Self.key)
    }
}
