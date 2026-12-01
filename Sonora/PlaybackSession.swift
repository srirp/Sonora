import Foundation

/// What gets saved so the queue and position survive the app being closed.
/// The queue (large) is saved only when it changes; the position/state (small) is saved often.
struct SavedDriveFile: Codable {
    var id: String
    var name: String
    var mimeType: String
    var size: String?

    init(_ file: DriveFile) {
        id = file.id
        name = file.name
        mimeType = file.mimeType
        size = file.size
    }

    var file: DriveFile {
        DriveFile(id: id, name: name, mimeType: mimeType, size: size)
    }
}

struct SavedQueueItem: Codable {
    /// Local song (Track.id), or nil for a Drive song.
    var trackID: UUID?
    var drive: SavedDriveFile?
}

struct SavedQueue: Codable {
    var items: [SavedQueueItem]
    /// Track IDs in the pre-shuffle order.
    var originalOrder: [UUID]
}

struct SavedPlaybackState: Codable {
    var currentTrackID: UUID?
    var currentIndex: Int
    var time: Double
    var isShuffled: Bool
    var repeatMode: String
}

enum PlaybackSessionStore {
    private static let queueKey = "sonora_session_queue"
    private static let stateKey = "sonora_session_state"

    static func save(queue: SavedQueue) {
        if let data = try? JSONEncoder().encode(queue) {
            UserDefaults.standard.set(data, forKey: queueKey)
        }
    }

    static func save(state: SavedPlaybackState) {
        if let data = try? JSONEncoder().encode(state) {
            UserDefaults.standard.set(data, forKey: stateKey)
        }
    }

    static func loadQueue() -> SavedQueue? {
        guard let data = UserDefaults.standard.data(forKey: queueKey) else { return nil }
        return try? JSONDecoder().decode(SavedQueue.self, from: data)
    }

    static func loadState() -> SavedPlaybackState? {
        guard let data = UserDefaults.standard.data(forKey: stateKey) else { return nil }
        return try? JSONDecoder().decode(SavedPlaybackState.self, from: data)
    }
}
