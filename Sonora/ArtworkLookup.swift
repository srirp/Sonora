import Foundation

/// Finds cover art online (iTunes Search API, free, no key) for songs whose file has no embedded
/// picture. For film songs the album art is usually the movie poster.
actor ArtworkLookup {
    static let shared = ArtworkLookup()

    enum Result {
        case found(Data)
        case notFound   // searched fine, nothing matched: don't ask again
        case failed     // network/rate-limit problem: try again later
    }

    /// The API allows roughly 20 requests a minute; stay well below that.
    private let minSpacing: TimeInterval = 3.5
    private var lastRequest = Date.distantPast
    private var blockedUntil = Date.distantPast

    private let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 15
        config.waitsForConnectivity = false
        return URLSession(configuration: config)
    }()

    /// For bulk jobs: never uses cellular or Low Data Mode connections.
    private let wifiSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 15
        config.allowsCellularAccess = false
        config.allowsExpensiveNetworkAccess = false
        config.allowsConstrainedNetworkAccess = false
        return URLSession(configuration: config)
    }()

    /// `title`/`artist` come from the file's tags when it has them; `fileName` is the fallback.
    func fetch(title: String?, artist: String?, fileName: String, wifiOnly: Bool = false) async -> Result {
        let session = wifiOnly ? wifiSession : self.session
        if Date() < blockedUntil { return .failed }

        let tagTitle = Self.clean(title ?? "")
        let hasTags = !tagTitle.isEmpty
        let artistText = Self.clean(artist ?? "")
        let useArtist = artistText.isEmpty || artistText == "google drive" ? "" : artistText
        let query = hasTags ? "\(tagTitle) \(useArtist)" : Self.clean((fileName as NSString).deletingPathExtension)
        let queryTokens = Self.tokens(query)
        guard !queryTokens.isEmpty,
              var components = URLComponents(string: "https://itunes.apple.com/search") else { return .notFound }

        components.queryItems = [
            URLQueryItem(name: "term", value: queryTokens.joined(separator: " ")),
            URLQueryItem(name: "entity", value: "song"),
            URLQueryItem(name: "country", value: "IN"),
            URLQueryItem(name: "limit", value: "8"),
        ]
        guard let url = components.url else { return .notFound }

        // One request at a time, spaced out.
        let wait = minSpacing - Date().timeIntervalSince(lastRequest)
        if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
        lastRequest = Date()

        do {
            let (data, response) = try await session.data(from: url)
            if let http = response as? HTTPURLResponse {
                if http.statusCode == 403 || http.statusCode == 429 {
                    blockedUntil = Date().addingTimeInterval(120)
                    return .failed
                }
                guard http.statusCode == 200 else { return .failed }
            }
            let decoded = try JSONDecoder().decode(SearchResponse.self, from: data)
            guard let match = Self.bestMatch(in: decoded.results, queryTokens: Set(queryTokens)),
                  let artworkURL = Self.largeArtworkURL(match.artworkUrl100) else { return .notFound }

            let (image, imageResponse) = try await session.data(from: artworkURL)
            guard (imageResponse as? HTTPURLResponse)?.statusCode == 200, !image.isEmpty else { return .failed }
            return .found(image)
        } catch {
            return .failed
        }
    }

    // MARK: - Matching

    private struct SearchResponse: Decodable {
        let results: [Item]
    }

    private struct Item: Decodable {
        let trackName: String?
        let artistName: String?
        let artworkUrl100: String?
    }

    /// A result counts only if (nearly) every word of its song title appears in our query, so a
    /// loose search hit doesn't put the wrong cover on a song. iTunes ranks by relevance, so the
    /// first acceptable result wins.
    private static func bestMatch(in items: [Item], queryTokens: Set<String>) -> Item? {
        items.first { item in
            guard item.artworkUrl100 != nil, let name = item.trackName else { return false }
            // Drop "(From \"Kantara\")"-style brackets so a film tag doesn't count against the match.
            let nameTokens = tokens(clean(name))
            guard !nameTokens.isEmpty else { return false }
            let hits = nameTokens.filter { queryTokens.contains($0) }.count
            return Double(hits) / Double(nameTokens.count) >= 0.8
        }
    }

    private static func largeArtworkURL(_ small: String?) -> URL? {
        guard let small else { return nil }
        return URL(string: small.replacingOccurrences(of: "100x100", with: "600x600"))
    }

    // MARK: - Text cleanup

    /// Lower-cased, with bracketed parts, site names and format noise removed.
    private static func clean(_ text: String) -> String {
        var s = text.lowercased()
        s = s.replacingOccurrences(of: "_", with: " ")
        s = s.replacingOccurrences(of: #"[\(\[\{][^\)\]\}]*[\)\]\}]"#, with: " ", options: .regularExpression)
        s = s.replacingOccurrences(of: #"(www\.)?[a-z0-9\-]+\.(com|net|org|in|co|me|info)\b"#, with: " ", options: .regularExpression)
        s = s.replacingOccurrences(of: #"\b\d{2,3}\s?kbps\b"#, with: " ", options: .regularExpression)
        let noise = ["official video", "official audio", "video song", "lyrical video", "lyric video",
                     "full video", "audio song", "full song", "hd", "320", "128"]
        let pattern = "\\b(" + noise.joined(separator: "|") + ")\\b"
        s = s.replacingOccurrences(of: pattern, with: " ", options: .regularExpression)
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func tokens(_ text: String) -> [String] {
        let folded = text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
        return folded
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
    }
}

/// Fills in missing covers for the whole Drive library, by file name only (no audio is
/// downloaded: about 100 KB per song). Wi-Fi only, one search every few seconds.
@MainActor
@Observable
final class ArtworkBulkFetcher {
    static let shared = ArtworkBulkFetcher()

    private(set) var isRunning = false
    private(set) var done = 0
    private(set) var total = 0
    private(set) var found = 0
    /// Set when the job stopped early (e.g. no Wi-Fi), for the UI to show.
    private(set) var stopReason: String?

    @ObservationIgnored private var task: Task<Void, Never>?

    /// Songs that still need a cover, not counting ones already searched with no match.
    func missingCount(in songs: [DriveSong]) -> Int {
        songs.filter { DriveMetadataStore.shared.needsArtworkLookup(fileID: $0.fileID) }.count
    }

    func start(songs: [DriveSong]) {
        guard !isRunning else { return }
        let pending = songs
            .filter { DriveMetadataStore.shared.needsArtworkLookup(fileID: $0.fileID) }
            .map { (id: $0.fileID, name: $0.name) }
        guard !pending.isEmpty else { return }

        isRunning = true
        done = 0
        found = 0
        total = pending.count
        stopReason = nil

        task = Task { [weak self] in
            var consecutiveFailures = 0
            for item in pending {
                if Task.isCancelled { break }
                guard let self else { return }
                let outcome = await DriveMetadataStore.shared.fetchArtwork(fileID: item.id, fileName: item.name, wifiOnly: true)
                switch outcome {
                case .found:
                    self.found += 1
                    consecutiveFailures = 0
                case .failed:
                    consecutiveFailures += 1
                    if consecutiveFailures >= 3 {
                        self.stopReason = "Stopped: no Wi-Fi connection or Apple's service is busy. Try again later."
                        self.finish()
                        return
                    }
                default:
                    consecutiveFailures = 0
                }
                self.done += 1
            }
            self?.finish()
        }
    }

    func cancel() { task?.cancel() }

    private func finish() {
        isRunning = false
        task = nil
    }
}
