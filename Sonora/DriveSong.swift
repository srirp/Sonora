import Foundation
import SwiftData

/// Locally cached index entry for an audio file in Google Drive, so Drive songs can appear in the
/// Library and playlists without browsing folders. Refreshed by DriveLibrarySync.
@Model
final class DriveSong {
    @Attribute(.unique) var fileID: String
    var name: String
    var title: String
    var mimeType: String
    var size: String?
    var modifiedDate: Date?

    init(file: DriveFile) {
        fileID = file.id
        name = file.name
        title = Self.title(from: file.name)
        mimeType = file.mimeType
        size = file.size
        modifiedDate = file.modifiedDate
    }

    func update(from file: DriveFile) {
        name = file.name
        title = Self.title(from: file.name)
        mimeType = file.mimeType
        size = file.size
        modifiedDate = file.modifiedDate
    }

    var driveFile: DriveFile {
        DriveFile(id: fileID, name: name, mimeType: mimeType, size: size, modifiedDate: modifiedDate)
    }

    private static func title(from name: String) -> String {
        let base = (name as NSString).deletingPathExtension
        return base.isEmpty ? name : base
    }
}

/// Refreshes the DriveSong index from Google Drive.
@MainActor
@Observable
final class DriveLibrarySync {
    var isSyncing = false
    var errorMessage: String?

    private static let lastSyncKey = "sonora_drive_last_sync"

    var isStale: Bool {
        guard let last = UserDefaults.standard.object(forKey: Self.lastSyncKey) as? Date else { return true }
        return Date().timeIntervalSince(last) > 60 * 60
    }

    func sync(context: ModelContext) async {
        guard !isSyncing else { return }
        isSyncing = true
        errorMessage = nil
        defer { isSyncing = false }

        do {
            var files: [DriveFile] = []
            var pageToken: String?
            var pages = 0
            repeat {
                let page = try await GoogleDriveService.shared.listAllAudioFiles(pageToken: pageToken)
                files += page.files
                pageToken = page.nextPageToken
                pages += 1
            } while pageToken != nil && pages < 50

            let existing = try context.fetch(FetchDescriptor<DriveSong>())
            let byID = Dictionary(existing.map { ($0.fileID, $0) }, uniquingKeysWith: { first, _ in first })
            let liveIDs = Set(files.map(\.id))

            for file in files {
                if let song = byID[file.id] {
                    song.update(from: file)
                } else {
                    context.insert(DriveSong(file: file))
                }
            }
            for song in existing where !liveIDs.contains(song.fileID) {
                context.delete(song)
            }
            try context.save()
            UserDefaults.standard.set(Date(), forKey: Self.lastSyncKey)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Removes the index (used on sign-out).
    func clear(context: ModelContext) {
        if let all = try? context.fetch(FetchDescriptor<DriveSong>()) {
            all.forEach(context.delete)
            try? context.save()
        }
        UserDefaults.standard.removeObject(forKey: Self.lastSyncKey)
    }
}
