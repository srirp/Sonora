import Foundation
import AVFoundation
import UniformTypeIdentifiers

/// Lets AVPlayer play a Drive song while it is still downloading. AVPlayer asks for byte ranges;
/// they are answered from the partial file that the one running `DriveDownload` is filling.
/// If AVPlayer asks for something far beyond what has arrived (a seek, or an index stored at the
/// end of an .m4a), that range is fetched separately so playback doesn't wait for the download.
final class DriveStreamLoader: NSObject, AVAssetResourceLoaderDelegate, URLSessionDataDelegate, @unchecked Sendable {
    private let download: DriveDownload
    /// Everything below is touched only on this queue (AVFoundation and URLSession call us on it).
    private let queue = DispatchQueue(label: "sonora.drive-stream-loader")
    private var pending: [AVAssetResourceLoadingRequest] = []
    private var sideRequestIDs: Set<ObjectIdentifier> = []
    private var sideTasks: [Int: AVAssetResourceLoadingRequest] = [:]
    private var sideSession: URLSession?
    private var observerID: UUID?
    private let contentType: String

    /// Further than this beyond the downloaded part, a request gets its own connection.
    private let farGap: Int64 = 1_500_000
    private let chunkSize = 256 * 1024

    init(download: DriveDownload) {
        self.download = download
        let ext = Self.fileExtension(for: download.file)
        contentType = UTType(filenameExtension: ext)?.identifier ?? "public.mp3"
        super.init()
        observerID = download.addObserver { [weak self] in
            guard let self else { return }
            self.queue.async { self.process() }
        }
    }

    deinit {
        if let observerID { download.removeObserver(observerID) }
        sideSession?.invalidateAndCancel()
    }

    /// The asset to give AVPlayer. A custom scheme makes AVFoundation ask us for the bytes.
    func makeAsset() -> AVURLAsset {
        let ext = Self.fileExtension(for: download.file)
        let url = URL(string: "sonora-drive://stream/\(download.file.id).\(ext)")!
        let asset = AVURLAsset(url: url)
        asset.resourceLoader.setDelegate(self, queue: queue)
        return asset
    }

    // MARK: - AVAssetResourceLoaderDelegate

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest) -> Bool {
        pending.append(loadingRequest)
        process()
        return true
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader, didCancel loadingRequest: AVAssetResourceLoadingRequest) {
        remove(loadingRequest)
    }

    // MARK: - Answering requests

    private func process() {
        pending.removeAll { handle($0) }
    }

    /// Returns true when the request is finished (and should be dropped).
    private func handle(_ request: AVAssetResourceLoadingRequest) -> Bool {
        if request.isCancelled || request.isFinished { return true }

        let total = download.totalBytes
        guard total > 0 else { return failIfDownloadFailed(request) }

        if let info = request.contentInformationRequest {
            info.contentType = contentType
            info.contentLength = total
            info.isByteRangeAccessSupported = true
        }
        guard let dataRequest = request.dataRequest else {
            request.finishLoading()
            return true
        }
        // A separate connection is already serving this one.
        if sideRequestIDs.contains(ObjectIdentifier(request)) { return false }

        let end = dataRequest.requestsAllDataToEndOfResource
            ? total
            : min(total, dataRequest.requestedOffset + Int64(dataRequest.requestedLength))
        var offset = dataRequest.currentOffset
        let available = download.downloadedBytes
        let servable = min(end, available)

        while offset < servable {
            let length = Int(min(servable - offset, Int64(chunkSize)))
            guard let chunk = download.read(offset: offset, length: length), !chunk.isEmpty else { break }
            dataRequest.respond(with: chunk)
            offset += Int64(chunk.count)
        }

        if offset >= end {
            request.finishLoading()
            return true
        }
        if offset >= available + farGap, !download.isFinished, download.failureError == nil {
            startSideFetch(for: request, from: offset, to: end)
            return false
        }
        return failIfDownloadFailed(request)
    }

    private func failIfDownloadFailed(_ request: AVAssetResourceLoadingRequest) -> Bool {
        guard let error = download.failureError else { return false }
        request.finishLoading(with: error)
        return true
    }

    private func remove(_ request: AVAssetResourceLoadingRequest) {
        pending.removeAll { $0 === request }
        sideRequestIDs.remove(ObjectIdentifier(request))
        for (id, owner) in sideTasks where owner === request {
            sideSession?.getAllTasks { tasks in tasks.first { $0.taskIdentifier == id }?.cancel() }
            sideTasks[id] = nil
        }
    }

    // MARK: - Far-ahead requests (own connection)

    private func startSideFetch(for request: AVAssetResourceLoadingRequest, from offset: Int64, to end: Int64) {
        let id = ObjectIdentifier(request)
        guard !sideRequestIDs.contains(id) else { return }
        sideRequestIDs.insert(id)

        let fileID = download.file.id
        let baseURL = download.baseURL
        Task { [weak self] in
            let token = try? await GoogleDriveAuthManager.shared.getValidAccessToken()
            self?.queue.async {
                guard let self, self.sideRequestIDs.contains(id) else { return }
                guard let token, let url = URL(string: "\(baseURL)/files/\(fileID)?alt=media") else {
                    request.finishLoading(with: GoogleDriveService.DriveError.unauthorized)
                    self.remove(request)
                    return
                }
                var urlRequest = URLRequest(url: url)
                urlRequest.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                urlRequest.setValue("bytes=\(offset)-\(end - 1)", forHTTPHeaderField: "Range")
                let task = self.makeSideSession().dataTask(with: urlRequest)
                self.sideTasks[task.taskIdentifier] = request
                task.resume()
            }
        }
    }

    private func makeSideSession() -> URLSession {
        if let sideSession { return sideSession }
        let operations = OperationQueue()
        operations.maxConcurrentOperationCount = 1
        operations.underlyingQueue = queue
        let config = URLSessionConfiguration.default
        config.waitsForConnectivity = true
        config.timeoutIntervalForRequest = 60
        let session = URLSession(configuration: config, delegate: self, delegateQueue: operations)
        sideSession = session
        return session
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        if let http = response as? HTTPURLResponse, http.statusCode != 206,
           let request = sideTasks[dataTask.taskIdentifier] {
            request.finishLoading(with: GoogleDriveService.DriveError.serverError(http.statusCode))
            remove(request)
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let request = sideTasks[dataTask.taskIdentifier], !request.isCancelled, !request.isFinished else { return }
        request.dataRequest?.respond(with: data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let request = sideTasks[task.taskIdentifier] else { return }
        sideTasks[task.taskIdentifier] = nil
        if !request.isCancelled, !request.isFinished {
            if let error, (error as? URLError)?.code != .cancelled {
                request.finishLoading(with: error)
            } else if error == nil {
                request.finishLoading()
            }
        }
        remove(request)
    }

    // MARK: - Helpers

    private static func fileExtension(for file: DriveFile) -> String {
        let ext = (file.name as NSString).pathExtension.lowercased()
        if !ext.isEmpty, ext.count <= 5 { return ext }
        switch file.mimeType {
        case "audio/mp4", "audio/x-m4a": return "m4a"
        case "audio/flac": return "flac"
        case "audio/wav", "audio/x-wav": return "wav"
        case "audio/aac": return "aac"
        default: return "mp3"
        }
    }
}
