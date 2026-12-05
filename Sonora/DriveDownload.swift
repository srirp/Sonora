import Foundation

/// One progressive download of a Drive file into a ".partial" file. It can be watched by several
/// parties at once: whoever waits for the finished file (prefetch, "keep offline") and the stream
/// loader, which plays the bytes as they arrive. One download feeds both, so nothing is fetched twice.
///
/// Stopping it (`cancel`) keeps the partial file; the next download of the same file resumes from there.
final class DriveDownload: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    typealias DriveError = GoogleDriveService.DriveError

    let file: DriveFile
    let baseURL: String
    private let partialURL: URL
    /// Validates the finished partial file and moves it into the cache; returns the final location.
    private let finalize: @Sendable (URL, DriveFile) async throws -> URL

    /// Called once when the download ended, whatever the outcome.
    var onEnd: (@Sendable () -> Void)?

    private let lock = NSLock()
    private var downloaded: Int64 = 0
    private var total: Int64 = 0
    private var finalURL: URL?
    private var failure: Error?
    private var ended = false
    private var cancelled = false
    private var started = false
    private var attempt = 0
    private var waiters: [CheckedContinuation<URL, Error>] = []
    private var observers: [UUID: @Sendable () -> Void] = [:]
    private var writeHandle: FileHandle?
    private var readHandle: FileHandle?
    private var session: URLSession?
    private let delegateQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        return queue
    }()

    init(file: DriveFile, baseURL: String, partialURL: URL,
         finalize: @escaping @Sendable (URL, DriveFile) async throws -> URL) {
        self.file = file
        self.baseURL = baseURL
        self.partialURL = partialURL
        self.finalize = finalize
        let size = (try? FileManager.default.attributesOfItem(atPath: partialURL.path)[.size] as? NSNumber)?.int64Value
        downloaded = size ?? 0
        super.init()
    }

    // MARK: - State (thread-safe)

    var downloadedBytes: Int64 { lock.withLock { downloaded } }
    var totalBytes: Int64 { lock.withLock { total } }
    var failureError: Error? { lock.withLock { failure } }
    var isFinished: Bool { lock.withLock { finalURL != nil } }

    @discardableResult
    func addObserver(_ handler: @escaping @Sendable () -> Void) -> UUID {
        let id = UUID()
        lock.withLock { observers[id] = handler }
        return id
    }

    func removeObserver(_ id: UUID) {
        lock.withLock { observers[id] = nil }
    }

    /// Waits until the whole file is in the cache and returns its location.
    func finished() async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            if let url = finalURL {
                lock.unlock()
                continuation.resume(returning: url)
            } else if let failure {
                lock.unlock()
                continuation.resume(throwing: failure)
            } else {
                waiters.append(continuation)
                lock.unlock()
            }
        }
    }

    /// Bytes already on disk, for the stream loader (also works after the file was moved into the cache).
    func read(offset: Int64, length: Int) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        if readHandle == nil {
            readHandle = try? FileHandle(forReadingFrom: finalURL ?? partialURL)
        }
        guard let handle = readHandle else { return nil }
        do {
            try handle.seek(toOffset: UInt64(offset))
            return try handle.read(upToCount: length)
        } catch {
            return nil
        }
    }

    // MARK: - Control

    func start() {
        let shouldStart = lock.withLock { () -> Bool in
            guard !started, !ended else { return false }
            started = true
            return true
        }
        guard shouldStart else { return }
        Task { await beginAttempt() }
    }

    /// Stops downloading but keeps what was received, so a later download resumes.
    func cancel() {
        lock.lock()
        guard !ended else { lock.unlock(); return }
        cancelled = true
        let current = session
        session = nil
        lock.unlock()
        current?.invalidateAndCancel()
        closeWriteHandle()
        finish(.failure(CancellationError()))
    }

    // MARK: - Attempts

    private func beginAttempt() async {
        do {
            let token = try await GoogleDriveAuthManager.shared.getValidAccessToken()
            guard let url = URL(string: "\(baseURL)/files/\(file.id)?alt=media") else {
                throw DriveError.invalidResponse
            }
            var request = URLRequest(url: url)
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            let resumeFrom = lock.withLock { downloaded }
            if resumeFrom > 0 {
                request.setValue("bytes=\(resumeFrom)-", forHTTPHeaderField: "Range")
            }

            // Waits for connectivity instead of failing when the signal drops, and allows long stalls.
            let config = URLSessionConfiguration.default
            config.waitsForConnectivity = true
            config.timeoutIntervalForRequest = 120
            config.timeoutIntervalForResource = 60 * 60
            let newSession = URLSession(configuration: config, delegate: self, delegateQueue: delegateQueue)

            let run = lock.withLock { () -> Bool in
                if cancelled || ended { return false }
                session = newSession
                return true
            }
            if run {
                newSession.dataTask(with: request).resume()
            } else {
                newSession.invalidateAndCancel()
            }
        } catch {
            handleAttemptError(error)
        }
    }

    /// Network errors are retried (resuming where it stopped); permission/not-found errors are final.
    private func handleAttemptError(_ error: Error) {
        let isCancelled = lock.withLock { cancelled || ended }
        if isCancelled { return }

        if let driveError = error as? DriveError {
            if case .unauthorized = driveError, nextAttempt(maxAttempts: 3) {
                retryAfterDelay()
            } else {
                fail(driveError)
            }
            return
        }
        if (error as? URLError)?.code == .cancelled { return }
        if nextAttempt(maxAttempts: 4) {
            debugLog("DEBUG DriveDownload: attempt failed (\(error.localizedDescription)), resuming")
            retryAfterDelay()
        } else {
            fail(error)
        }
    }

    private func nextAttempt(maxAttempts: Int) -> Bool {
        lock.withLock {
            attempt += 1
            return attempt < maxAttempts
        }
    }

    private func retryAfterDelay() {
        let seconds = Double(lock.withLock { attempt }) * 2
        Task {
            try? await Task.sleep(for: .seconds(seconds))
            await beginAttempt()
        }
    }

    // MARK: - URLSessionDataDelegate

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard isCurrent(session) else { completionHandler(.cancel); return }
        guard let http = response as? HTTPURLResponse else {
            endAttempt(session, error: DriveError.invalidResponse)
            completionHandler(.cancel)
            return
        }

        switch http.statusCode {
        case 200:
            // Whole file: start over, even if a partial copy existed.
            resetPartial()
            lock.withLock { total = max(response.expectedContentLength, 0) }
        case 206:
            let rangeTotal = (http.value(forHTTPHeaderField: "Content-Range") ?? "")
                .split(separator: "/").last.flatMap { Int64($0) }
            lock.withLock { total = rangeTotal ?? (downloaded + max(response.expectedContentLength, 0)) }
        case 401:
            endAttempt(session, error: DriveError.unauthorized)
            completionHandler(.cancel)
            return
        case 403:
            endAttempt(session, error: DriveError.streamingFailed("Permission denied. Cannot access this file."))
            completionHandler(.cancel)
            return
        case 404:
            endAttempt(session, error: DriveError.streamingFailed("File not found on Google Drive."))
            completionHandler(.cancel)
            return
        case 416:
            // Our partial copy doesn't fit the file any more: start again from zero.
            resetPartial()
            endAttempt(session, error: URLError(.resourceUnavailable))
            completionHandler(.cancel)
            return
        default:
            endAttempt(session, error: DriveError.streamingFailed("Server returned status \(http.statusCode)"))
            completionHandler(.cancel)
            return
        }

        do {
            try openWriteHandle()
        } catch {
            endAttempt(session, error: error)
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard isCurrent(session) else { return }
        let toNotify: [@Sendable () -> Void]
        lock.lock()
        do {
            try writeHandle?.write(contentsOf: data)
            downloaded += Int64(data.count)
            toNotify = Array(observers.values)
            lock.unlock()
        } catch {
            lock.unlock()
            // Disk full or similar: retrying won't help.
            endAttempt(session, error: DriveError.streamingFailed("Couldn't save the song: \(error.localizedDescription)"))
            dataTask.cancel()
            return
        }
        toNotify.forEach { $0() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        endAttempt(session, error: error)
    }

    // MARK: - Finishing

    private func isCurrent(_ candidate: URLSession) -> Bool {
        lock.withLock { candidate === session && !ended && !cancelled }
    }

    /// Decides what a finished/failed request means. Stale callbacks (an older request) are ignored.
    private func endAttempt(_ finishedSession: URLSession, error: Error?) {
        let isCurrent = lock.withLock { () -> Bool in
            guard finishedSession === session, !ended, !cancelled else { return false }
            session = nil
            return true
        }
        guard isCurrent else { return }
        finishedSession.finishTasksAndInvalidate()
        closeWriteHandle()

        if let error {
            handleAttemptError(error)
            return
        }

        let (have, expected) = lock.withLock { (downloaded, total) }
        if expected > 0, have < expected {
            // Connection closed early: resume the rest.
            handleAttemptError(URLError(.networkConnectionLost))
            return
        }

        Task {
            do {
                let url = try await finalize(partialURL, file)
                finish(.success(url))
            } catch {
                resetPartial()
                fail(error)
            }
        }
    }

    private func fail(_ error: Error) {
        closeWriteHandle()
        finish(.failure(error))
    }

    private func finish(_ result: Result<URL, Error>) {
        lock.lock()
        guard !ended else { lock.unlock(); return }
        ended = true
        switch result {
        case .success(let url): finalURL = url
        case .failure(let error): failure = error
        }
        let waiting = waiters
        waiters = []
        let watching = Array(observers.values)
        lock.unlock()

        waiting.forEach { $0.resume(with: result) }
        watching.forEach { $0() }
        onEnd?()
    }

    // MARK: - Partial file

    private func openWriteHandle() throws {
        try lock.withLock {
            writeHandle?.closeFile()
            if !FileManager.default.fileExists(atPath: partialURL.path) {
                try FileManager.default.createDirectory(at: partialURL.deletingLastPathComponent(),
                                                        withIntermediateDirectories: true)
                FileManager.default.createFile(atPath: partialURL.path, contents: nil)
            }
            let handle = try FileHandle(forWritingTo: partialURL)
            try handle.truncate(atOffset: UInt64(downloaded))
            try handle.seekToEnd()
            writeHandle = handle
        }
    }

    private func closeWriteHandle() {
        lock.withLock {
            try? writeHandle?.close()
            writeHandle = nil
        }
    }

    private func resetPartial() {
        lock.withLock {
            try? writeHandle?.close()
            writeHandle = nil
            try? readHandle?.close()
            readHandle = nil
            try? FileManager.default.removeItem(at: partialURL)
            downloaded = 0
        }
    }
}
