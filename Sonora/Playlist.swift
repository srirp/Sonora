import Foundation
import SwiftData

/// A playlist holds references to songs (on-device tracks and/or Google Drive files), not copies.
@Model
final class Playlist {
    @Attribute(.unique) var id: UUID
    var name: String
    var dateCreated: Date

    @Relationship(deleteRule: .cascade, inverse: \PlaylistEntry.playlist)
    var entries: [PlaylistEntry] = []

    init(name: String) {
        self.id = UUID()
        self.name = name
        self.dateCreated = Date()
    }

    var sortedEntries: [PlaylistEntry] {
        entries.sorted { $0.position < $1.position }
    }

    /// Playable entries in order. Entries whose local song was deleted are left out.
    func queueItems(localTracks: [Track]) -> [(entry: PlaylistEntry, item: QueueItem)] {
        let byID = Dictionary(localTracks.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return sortedEntries.compactMap { entry in
            if let id = entry.trackID {
                guard let track = byID[id] else { return nil }
                return (entry, QueueItem(track: track, file: nil))
            }
            if let file = entry.driveFile {
                return (entry, QueueItem(track: .driveTrack(from: file), file: file))
            }
            return nil
        }
    }

    func append(_ song: LibrarySong, in context: ModelContext) {
        let position = (entries.map(\.position).max() ?? -1) + 1
        let entry = PlaylistEntry(position: position, song: song)
        context.insert(entry)
        entry.playlist = self
    }

    /// Rewrites positions after a reorder or delete so they stay 0...n-1.
    func renumber(_ ordered: [PlaylistEntry]) {
        for (index, entry) in ordered.enumerated() {
            entry.position = index
        }
    }
}

/// One song in a playlist. Local songs reference `Track.id`; Drive songs store the Drive file ID
/// plus enough metadata to build a playable item without contacting Drive first.
@Model
final class PlaylistEntry {
    var position: Int
    var title: String
    var artist: String
    var trackID: UUID?
    var driveFileID: String?
    var driveName: String?
    var driveMimeType: String?
    var driveSize: String?
    var playlist: Playlist?

    init(position: Int, song: LibrarySong) {
        self.position = position
        switch song {
        case .local(let track):
            title = track.title
            artist = track.artist
            trackID = track.id
        case .drive(let drive):
            title = drive.title
            artist = "Google Drive"
            driveFileID = drive.fileID
            driveName = drive.name
            driveMimeType = drive.mimeType
            driveSize = drive.size
        }
    }

    var isDrive: Bool { driveFileID != nil }

    /// Drive songs pick up their real tags once known; the stored text is the fallback.
    var displayTitle: String {
        driveFileID.flatMap { DriveMetadataStore.shared.metadata(for: $0)?.title } ?? title
    }

    var displayArtist: String {
        driveFileID.flatMap { DriveMetadataStore.shared.metadata(for: $0)?.artist } ?? artist
    }

    var driveFile: DriveFile? {
        guard let driveFileID, let driveName, let driveMimeType else { return nil }
        return DriveFile(id: driveFileID, name: driveName, mimeType: driveMimeType, size: driveSize)
    }
}
