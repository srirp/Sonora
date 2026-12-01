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

    /// Matches Track.id of the playable track for this song.
    var favoriteID: UUID {
        switch self {
        case .local(let track): return track.id
        case .drive(let song): return Track.stableID(for: song.fileID)
        }
    }

    var album: String {
        switch self {
        case .local(let track): return track.album
        case .drive(let song): return DriveMetadataStore.shared.metadata(for: song.fileID)?.album ?? ""
        }
    }

    /// Every word typed must appear in the title, artist, album or (Drive) file name,
    /// ignoring case and accents. "pink floyd wall" finds "The Wall" by Pink Floyd.
    func matches(_ query: String) -> Bool {
        let words = query.split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty else { return true }
        var haystack = "\(title) \(artist) \(album)"
        if case .drive(let song) = self { haystack += " \(song.name)" }
        return words.allSatisfy {
            haystack.range(of: String($0), options: [.caseInsensitive, .diacriticInsensitive]) != nil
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
