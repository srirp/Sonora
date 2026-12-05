import Foundation
import Observation

/// Size-limited cache for Google Drive audio. Songs are downloaded here just before they play
/// (and the next one is prefetched), never into the Library. Oldest files are evicted once the
/// cache exceeds its limit; the current and next song are never evicted. Lives in Caches/, so
/// iOS can also reclaim it when the phone runs low on space.
///
/// Songs the user chose to "Keep Offline" live in a separate folder that is never evicted.
@MainActor
@Observable
final class DriveCache {
    static let shared = DriveCache()

    static let limitOptionsMB = [250, 500, 1_000, 2_000, 5_000]
    static let aheadOptions = [1, 3, 5]
    private static let aheadKey = "sonora_drive_prefetch_count"
    private static let limitKey = "sonora_drive_cache_limit_mb"

    /// Drive file IDs that must not be evicted (current + next song).
    @ObservationIgnored var protectedIDs: Set<String> = []

    var limitMB: Int {
        get {
            let stored = UserDefaults.standard.integer(forKey: Self.limitKey)
            return stored > 0 ? stored : 1_000
        }
        set { UserDefaults.standard.set(newValue, forKey: Self.limitKey) }
    }

    /// How many upcoming songs to download in the background while the current one plays.
    var prefetchCount: Int {
        get {
            let stored = UserDefaults.standard.integer(forKey: Self.aheadKey)
            return stored > 0 ? stored : 3
        }
        set { UserDefaults.standard.set(newValue, forKey: Self.aheadKey) }
    }

    /// Waits for connectivity instead of failing when the signal drops (tunnels, weak coverage)
    /// and allows long stalls on slow connections.
    @ObservationIgnored private let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.waitsForConnectivity = true
        config.timeoutIntervalForRequest = 120
        config.timeoutIntervalForResource = 60 * 60
        return URLSession(configuration: config)
    }()

    @ObservationIgnored private var prefetchTask: Task<Void, Never>?
    @ObservationIgnored private let directory: URL
    @ObservationIgnored private let offlineDirectory: URL
    @ObservationIgnored private var downloads: [String: DriveDownload] = [:]
    @ObservationIgnored private let partialDirectory: URL
    @ObservationIgnored private var offlineCancelled = false

    /// Drive file IDs with a temporary cached copy / a permanent offline copy (for the UI).
    private(set) var cachedIDs: Set<String> = []
    private(set) var offlineIDs: Set<String> = []
    /// Set while "Keep Offline" is downloading several songs.
    private(set) var offlineProgress: OfflineProgress?

    struct OfflineProgress {
        var done: Int
        var total: Int
    }

    private init() {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        directory = caches.appendingPathComponent("DriveCache", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        // Downloads in progress live apart from the cache, so a half-finished file never counts as cached.
        partialDirectory = caches.appendingPathComponent("DriveCachePartial", isDirectory: true)
        try? FileManager.default.createDirectory(at: partialDirectory, withIntermediateDirectories: true)

        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        offlineDirectory = support.appendingPathComponent("Offline", isDirectory: true)
        try? FileManager.default.createDirectory(at: offlineDirectory, withIntermediateDirectories: true)

        removeLegacyStreamingFolder()
        removeStalePartials()
        refreshCachedIDs()
        refreshOfflineIDs()
    }

    // MARK: - Public

    /// Local file for a Drive song: cached copy if present, otherwise downloads it first.
    func localURL(for file: DriveFile) async throws -> URL {
        if let cached = cachedURL(forFileID: file.id) {
            touch(cached)
            return cached
        }
        return try await download(for: file).finished()
    }

    /// The running download of a song, or a new one (resuming a partial copy if there is one).
    /// The stream loader and any waiting caller share it.
    func download(for file: DriveFile) -> DriveDownload {
        if let running = downloads[file.id] { return running }
        let download = DriveDownload(
            file: file,
            baseURL: GoogleDriveService.shared.baseURL,
            partialURL: partialDirectory.appendingPathComponent("\(file.id).partial"),
            finalize: { partial, file in
                try await DriveCache.shared.finalizeDownload(partial: partial, for: file)
            }
        )
        downloads[file.id] = download
        download.onEnd = { [weak self] in
            Task { @MainActor in
                if self?.downloads[file.id] === download { self?.downloads[file.id] = nil }
            }
        }
        download.start()
        return download
    }

    /// Frees the connection for the song the user just picked: stops every other download
    /// (partial files are kept, so they resume later).
    func pauseDownloads(except keep: Set<String>) {
        prefetchTask?.cancel()
        prefetchTask = nil
        for (id, download) in downloads where !keep.contains(id) {
            download.cancel()
        }
    }

    /// Downloads the given songs one after another in the background (one at a time, so they
    /// don't compete with each other). Errors are ignored; playback retries on demand.
    func prefetch(_ files: [DriveFile]) {
        prefetchTask?.cancel()
        let pending = files.filter { cachedURL(forFileID: $0.id) == nil }
        guard !pending.isEmpty else { return }
        prefetchTask = Task {
            for file in pending {
                if Task.isCancelled { break }
                if let url = try? await localURL(for: file) {
                    await DriveMetadataStore.shared.ensure(fileID: file.id, at: url)
                    await LoudnessAnalyzer.ensure(trackID: Track.stableID(for: file.id), url: url)
                    await DriveMetadataStore.shared.ensureArtwork(fileID: file.id, fileName: file.name)
                }
            }
        }
    }

    func isCached(fileID: String) -> Bool {
        offlineIDs.contains(fileID) || cachedIDs.contains(fileID)
    }

    var sizeBytes: Int64 {
        entries().reduce(0) { $0 + $1.size }
    }

    func clear() {
        for entry in entries() where !protectedIDs.contains(entry.id) {
            try? FileManager.default.removeItem(at: entry.url)
        }
        // Half-downloaded copies that nothing is downloading right now.
        let partials = (try? FileManager.default.contentsOfDirectory(at: partialDirectory, includingPropertiesForKeys: nil)) ?? []
        for url in partials where downloads[url.deletingPathExtension().lastPathComponent] == nil {
            try? FileManager.default.removeItem(at: url)
        }
        refreshCachedIDs()
    }

    func trim() {
        let limit = Int64(limitMB) * 1_000_000
        var items = entries().sorted { $0.date < $1.date } // oldest first
        var total = items.reduce(0) { $0 + $1.size }
        while total > limit, let oldest = items.first(where: { !protectedIDs.contains($0.id) }) {
            try? FileManager.default.removeItem(at: oldest.url)
            total -= oldest.size
            items.removeAll { $0.id == oldest.id }
        }
        refreshCachedIDs()
    }

    // MARK: - Keep offline

    var offlineSizeBytes: Int64 {
        offlineEntries().reduce(0) { $0 + $1.size }
    }

    /// Downloads a song into permanent offline storage (it is not counted in, or evicted by, the cache limit).
    func keepOffline(_ file: DriveFile) async throws {
        guard !offlineIDs.contains(file.id) else { return }
        let source = try await localURL(for: file)
        let destination = offlineDirectory.appendingPathComponent(source.lastPathComponent)

        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.copyItem(at: source, to: destination)
        var excluded = URLResourceValues()
        excluded.isExcludedFromBackup = true
        var mutableDestination = destination
        try? mutableDestination.setResourceValues(excluded)

        // The temporary copy is now redundant (unless it's the song currently playing).
        if !protectedIDs.contains(file.id) {
            try? FileManager.default.removeItem(at: source)
        }
        refreshCachedIDs()
        refreshOfflineIDs()

        await DriveMetadataStore.shared.ensure(fileID: file.id, at: destination)
        await LoudnessAnalyzer.ensure(trackID: Track.stableID(for: file.id), url: destination)
        await DriveMetadataStore.shared.ensureArtwork(fileID: file.id, fileName: file.name)
    }

    /// Keeps several songs offline, one at a time. Returns how many failed.
    func keepOffline(_ files: [DriveFile]) async -> Int {
        guard offlineProgress == nil else { return 0 }
        let pending = files.filter { !offlineIDs.contains($0.id) }
        guard !pending.isEmpty else { return 0 }

        offlineCancelled = false
        offlineProgress = OfflineProgress(done: 0, total: pending.count)
        var failures = 0
        for file in pending {
            if offlineCancelled { break }
            do {
                try await keepOffline(file)
            } catch {
                failures += 1
            }
            offlineProgress?.done += 1
        }
        offlineProgress = nil
        return failures
    }

    func cancelOfflineDownloads() {
        offlineCancelled = true
    }

    func removeOffline(fileIDs: [String]) {
        for entry in offlineEntries() where fileIDs.contains(entry.id) {
            try? FileManager.default.removeItem(at: entry.url)
        }
        refreshOfflineIDs()
    }

    func removeAllOffline() {
        for entry in offlineEntries() {
            try? FileManager.default.removeItem(at: entry.url)
        }
        refreshOfflineIDs()
    }

    // MARK: - Private

    private struct Entry {
        let url: URL
        let id: String
        let size: Int64
        let date: Date
    }

    private func entries() -> [Entry] { entries(in: directory) }
    private func offlineEntries() -> [Entry] { entries(in: offlineDirectory) }

    private func refreshCachedIDs() {
        cachedIDs = Set(entries().filter { $0.size > 0 }.map(\.id))
    }

    private func refreshOfflineIDs() {
        offlineIDs = Set(offlineEntries().filter { $0.size > 0 }.map(\.id))
    }

    private func entries(in folder: URL) -> [Entry] {
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey]
        let urls = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys)) ?? []
        return urls.compactMap { url in
            guard let values = try? url.resourceValues(forKeys: Set(keys)) else { return nil }
            return Entry(url: url,
                         id: url.deletingPathExtension().lastPathComponent,
                         size: Int64(values.fileSize ?? 0),
                         date: values.contentModificationDate ?? .distantPast)
        }
    }

    /// Offline copy if there is one, otherwise the temporary cached copy.
    private func cachedURL(forFileID id: String) -> URL? {
        if let offline = offlineEntries().first(where: { $0.id == id && $0.size > 0 }) { return offline.url }
        return entries().first { $0.id == id && $0.size > 0 }?.url
    }

    private func touch(_ url: URL) {
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
    }

    /// Validates a finished download and moves it into the cache.
    private func finalizeDownload(partial: URL, for file: DriveFile) throws -> URL {
        // An error page saved as a file would fail confusingly later; catch it here.
        if let handle = try? FileHandle(forReadingFrom: partial) {
            let head = (try? handle.read(upToCount: 16)) ?? Data()
            try? handle.close()
            if let first = head.first, first == UInt8(ascii: "<") || first == UInt8(ascii: "{") {
                try? FileManager.default.removeItem(at: partial)
                throw GoogleDriveService.DriveError.streamingFailed("Drive returned an error page instead of audio.")
            }
        }

        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let destination = directory.appendingPathComponent(file.id).appendingPathExtension(fileExtension(for: file))
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: partial, to: destination)

        trim()
        return destination
    }

    /// Half-finished downloads that were never resumed.
    private func removeStalePartials() {
        let keys: [URLResourceKey] = [.contentModificationDateKey]
        let urls = (try? FileManager.default.contentsOfDirectory(at: partialDirectory, includingPropertiesForKeys: keys)) ?? []
        let cutoff = Date().addingTimeInterval(-3 * 24 * 3600)
        for url in urls {
            let date = (try? url.resourceValues(forKeys: Set(keys)))?.contentModificationDate ?? .distantPast
            if date < cutoff { try? FileManager.default.removeItem(at: url) }
        }
    }

    private func fileExtension(for file: DriveFile) -> String {
        let ext = (file.name as NSString).pathExtension.lowercased()
        if !ext.isEmpty, ext.count <= 5 { return ext }
        switch file.mimeType {
        case "audio/mp4", "audio/x-m4a": return "m4a"
        case "audio/flac": return "flac"
        case "audio/wav", "audio/x-wav": return "wav"
        case "audio/ogg": return "ogg"
        case "audio/aac": return "aac"
        default: return "mp3"
        }
    }

    /// Earlier versions saved every played Drive song permanently in Documents/Streaming.
    private func removeLegacyStreamingFolder() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        try? FileManager.default.removeItem(at: docs.appendingPathComponent("Streaming", isDirectory: true))
    }
}
