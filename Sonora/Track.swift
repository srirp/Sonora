import Foundation
import SwiftData
import CryptoKit

@Model
final class Track {
    @Attribute(.unique) var id: UUID
    var title: String
    var artist: String
    var album: String
    var duration: TimeInterval
    var localFileURL: String?
    var cloudURL: String?
    var isDownloaded: Bool
    var artworkData: Data?
    var dateAdded: Date

    init(
        id: UUID = UUID(),
        title: String,
        artist: String = "Unknown Artist",
        album: String = "Unknown Album",
        duration: TimeInterval = 0,
        localFileURL: String? = nil,
        cloudURL: String? = nil,
        isDownloaded: Bool = false,
        artworkData: Data? = nil,
        dateAdded: Date = Date()
    ) {
        self.id = id
        self.title = title
        self.artist = artist
        self.album = album
        self.duration = duration
        self.localFileURL = localFileURL
        self.cloudURL = cloudURL
        self.isDownloaded = isDownloaded
        self.artworkData = artworkData
        self.dateAdded = dateAdded
    }
}

extension Track {
    /// Drive file ID if this is a (not yet downloaded) Google Drive track.
    var driveFileID: String? {
        guard let cloudURL, cloudURL.hasPrefix("drive://") else { return nil }
        return String(cloudURL.dropFirst("drive://".count))
    }

    /// Transient (never inserted into SwiftData) track for a Drive file. The ID is derived from
    /// the Drive file ID, so per-track data such as the loudness cache survives between plays.
    static func driveTrack(from file: DriveFile) -> Track {
        let fileTitle = (file.name as NSString).deletingPathExtension
        let meta = DriveMetadataStore.shared.metadata(for: file.id)
        return Track(
            id: stableUUID(from: file.id),
            title: meta?.title ?? (fileTitle.isEmpty ? file.name : fileTitle),
            artist: meta?.artist ?? "Google Drive",
            album: meta?.album ?? "Google Drive",
            duration: meta?.duration ?? 0,
            cloudURL: "drive://\(file.id)"
        )
    }

    private static func stableUUID(from string: String) -> UUID {
        let b = Array(SHA256.hash(data: Data(string.utf8)).prefix(16))
        return UUID(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7],
                           b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]))
    }
}
