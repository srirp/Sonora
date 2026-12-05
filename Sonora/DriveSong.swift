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

/// Refreshes the DriveSong index from Google Drive. Runs only when asked (pull to refresh, menu)
/// and once automatically when there is no saved list yet.
@MainActor
@Observable
final class DriveLibrarySync {
    var isSyncing = false
    var errorMessage: String?
    /// An automatic sync (nobody asked for it) failed: shown as a quiet hint, not an alert.
    var failedQuietly = false
    private(set) var lastSync: Date? = UserDefaults.standard.object(forKey: "sonora_drive_last_sync") as? Date

    private static let lastSyncKey = "sonora_drive_last_sync"

    /// Replaces the saved list only when the whole listing succeeded; on failure it stays as it was.
    func sync(context: ModelContext, userInitiated: Bool = true) async {
        guard !isSyncing else { return }
        isSyncing = true
        errorMessage = nil
        failedQuietly = false
        defer { isSyncing = false }

        do {
            var files: [DriveFile] = []
            var pageToken: String?
            var pages = 0
            repeat {
                let page = try await Self.withRetry {
                    try await GoogleDriveService.shared.listAllAudioFiles(pageToken: pageToken)
                }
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
            let now = Date()
            UserDefaults.standard.set(now, forKey: Self.lastSyncKey)
            lastSync = now
        } catch {
            if userInitiated {
                errorMessage = Self.friendlyMessage(for: error)
            } else {
                failedQuietly = true
            }
        }
    }

    /// Removes the index (used on sign-out).
    func clear(context: ModelContext) {
        if let all = try? context.fetch(FetchDescriptor<DriveSong>()) {
            all.forEach(context.delete)
            try? context.save()
        }
        UserDefaults.standard.removeObject(forKey: Self.lastSyncKey)
        lastSync = nil
    }

    /// Network hiccups are retried with a short delay; auth and server errors are not.
    private static func withRetry<T>(_ work: () async throws -> T) async throws -> T {
        var attempt = 0
        while true {
            do {
                return try await work()
            } catch let error as URLError where attempt < 3 && error.code != .cancelled {
                attempt += 1
                try await Task.sleep(for: .seconds(2 * attempt))
            }
        }
    }

    private static func friendlyMessage(for error: Error) -> String {
        if error is URLError {
            return "Couldn't reach Google Drive. Your saved songs are unchanged. Try again when the connection is better."
        }
        return error.localizedDescription
    }
}
