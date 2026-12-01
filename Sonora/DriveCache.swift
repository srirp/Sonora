import Foundation

/// Size-limited cache for Google Drive audio. Songs are downloaded here just before they play
/// (and the next one is prefetched), never into the Library. Oldest files are evicted once the
/// cache exceeds its limit; the current and next song are never evicted. Lives in Caches/, so
/// iOS can also reclaim it when the phone runs low on space.
@MainActor
final class DriveCache {
    static let shared = DriveCache()

    static let limitOptionsMB = [250, 500, 1_000, 2_000, 5_000]
    static let aheadOptions = [1, 3, 5]
    private static let aheadKey = "sonora_drive_prefetch_count"
    private static let limitKey = "sonora_drive_cache_limit_mb"

    /// Drive file IDs that must not be evicted (current + next song).
    var protectedIDs: Set<String> = []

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
    private let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.waitsForConnectivity = true
        config.timeoutIntervalForRequest = 120
        config.timeoutIntervalForResource = 60 * 60
        return URLSession(configuration: config)
    }()

    private var prefetchTask: Task<Void, Never>?
    private let directory: URL
    private var inFlight: [String: Task<URL, Error>] = [:]

    private init() {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        directory = caches.appendingPathComponent("DriveCache", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        removeLegacyStreamingFolder()
    }

    // MARK: - Public

    /// Local file for a Drive song: cached copy if present, otherwise downloads it first.
    func localURL(for file: DriveFile) async throws -> URL {
        if let cached = cachedURL(forFileID: file.id) {
            touch(cached)
            return cached
        }
        if let running = inFlight[file.id] {
            return try await running.value
        }
        let task = Task { try await self.download(file) }
        inFlight[file.id] = task
        defer { inFlight[file.id] = nil }
        return try await task.value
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
                }
            }
        }
    }

    func isCached(fileID: String) -> Bool {
        cachedURL(forFileID: fileID) != nil
    }

    var sizeBytes: Int64 {
        entries().reduce(0) { $0 + $1.size }
    }

    func clear() {
        for entry in entries() where !protectedIDs.contains(entry.id) {
            try? FileManager.default.removeItem(at: entry.url)
        }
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
    }

    // MARK: - Private

    private struct Entry {
        let url: URL
        let id: String
        let size: Int64
        let date: Date
    }

    private func entries() -> [Entry] {
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey]
        let urls = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys)) ?? []
        return urls.compactMap { url in
            guard let values = try? url.resourceValues(forKeys: Set(keys)) else { return nil }
            return Entry(url: url,
                         id: url.deletingPathExtension().lastPathComponent,
                         size: Int64(values.fileSize ?? 0),
                         date: values.contentModificationDate ?? .distantPast)
        }
    }

    private func cachedURL(forFileID id: String) -> URL? {
        entries().first { $0.id == id && $0.size > 0 }?.url
    }

    private func touch(_ url: URL) {
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
    }

    private func download(_ file: DriveFile) async throws -> URL {
        let service = GoogleDriveService.shared
        guard let url = URL(string: "\(service.baseURL)/files/\(file.id)?alt=media") else {
            throw GoogleDriveService.DriveError.invalidResponse
        }

        // Slow or flaky connections fail mid-download; retry, resuming from where it stopped when possible.
        var resumeData: Data?
        var lastError: Error = GoogleDriveService.DriveError.invalidResponse

        for attempt in 0..<4 {
            do {
                let temp: URL
                let response: URLResponse
                if let resumeData {
                    (temp, response) = try await session.download(resumeFrom: resumeData)
                } else {
                    let token = try await GoogleDriveAuthManager.shared.getValidAccessToken()
                    var request = URLRequest(url: url)
                    request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                    (temp, response) = try await session.download(for: request)
                }
                defer { try? FileManager.default.removeItem(at: temp) }
                return try store(temp, response: response, for: file)
            } catch GoogleDriveService.DriveError.unauthorized {
                // Token may have expired during a long download: start over with a fresh one.
                resumeData = nil
                lastError = GoogleDriveService.DriveError.unauthorized
                if attempt == 3 { throw lastError }
            } catch let error as GoogleDriveService.DriveError {
                throw error // permission denied, not found, error page: retrying won't help
            } catch {
                if (error as? URLError)?.code == .cancelled || Task.isCancelled { throw error }
                resumeData = (error as NSError).userInfo[NSURLSessionDownloadTaskResumeData] as? Data
                lastError = error
                print("DEBUG DriveCache: download attempt \(attempt + 1) failed: \(error.localizedDescription)")
                try? await Task.sleep(for: .seconds(2 * (attempt + 1)))
            }
        }
        throw lastError
    }

    /// Validates a finished download and moves it into the cache.
    private func store(_ temp: URL, response: URLResponse, for file: DriveFile) throws -> URL {
        guard let http = response as? HTTPURLResponse else {
            throw GoogleDriveService.DriveError.invalidResponse
        }
        switch http.statusCode {
        case 200: break
        case 401: throw GoogleDriveService.DriveError.unauthorized
        case 403: throw GoogleDriveService.DriveError.streamingFailed("Permission denied. Cannot access this file.")
        case 404: throw GoogleDriveService.DriveError.streamingFailed("File not found on Google Drive.")
        default: throw GoogleDriveService.DriveError.streamingFailed("Server returned status \(http.statusCode)")
        }

        // An error page saved as a file would fail confusingly later; catch it here.
        if let handle = try? FileHandle(forReadingFrom: temp) {
            let head = (try? handle.read(upToCount: 16)) ?? Data()
            try? handle.close()
            if let first = head.first, first == UInt8(ascii: "<") || first == UInt8(ascii: "{") {
                throw GoogleDriveService.DriveError.streamingFailed("Drive returned an error page instead of audio.")
            }
        }

        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let destination = directory.appendingPathComponent(file.id).appendingPathExtension(fileExtension(for: file))
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.copyItem(at: temp, to: destination)

        trim()
        return destination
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
