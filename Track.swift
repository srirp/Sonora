import Foundation
import SwiftData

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
