import Foundation

/// A song in the unified Library: either stored on the device or in Google Drive.
enum LibrarySong: Identifiable {
    case local(Track)
    case drive(DriveSong)

    var id: String {
        switch self {
        case .local(let track): return "local-\(track.id.uuidString)"
        case .drive(let song): return "drive-\(song.fileID)"
        }
    }

    var title: String {
        switch self {
        case .local(let track): return track.title
        case .drive(let song): return DriveMetadataStore.shared.metadata(for: song.fileID)?.title ?? song.title
        }
    }

    var artist: String {
        switch self {
        case .local(let track): return track.artist
        case .drive(let song): return DriveMetadataStore.shared.metadata(for: song.fileID)?.artist ?? "Google Drive"
        }
    }

    var isDrive: Bool {
        if case .drive = self { return true }
        return false
    }

    /// What the player needs to queue this song.
    var queueItem: QueueItem {
        switch self {
        case .local(let track):
            return QueueItem(track: track, file: nil)
        case .drive(let song):
            let file = song.driveFile
            return QueueItem(track: .driveTrack(from: file), file: file)
        }
    }
}
