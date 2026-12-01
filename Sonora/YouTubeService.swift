import Foundation

struct YouTubeVideo: Identifiable, Hashable {
    let id: String
    let title: String
    let channel: String
    let thumbnailURL: URL?

    var watchURL: URL { URL(string: "https://www.youtube.com/watch?v=\(id)")! }
}

/// Searches YouTube through the official YouTube Data API. Videos are only played in YouTube's own
/// embedded player; nothing is downloaded or extracted.
@MainActor
final class YouTubeService {
    static let shared = YouTubeService()
    private init() {}

    private let keychainKey = "youtube_api_key"

    enum YouTubeError: LocalizedError {
        case missingKey
        case api(String)
        case invalidResponse

        var errorDescription: String? {
            switch self {
            case .missingKey: return "Add a YouTube API key to search YouTube."
            case .api(let message): return message
            case .invalidResponse: return "YouTube returned an unexpected response."
            }
        }
    }

    // MARK: - API key (kept in the Keychain, never in the repo)

    var apiKey: String? {
        try? KeychainHelper.shared.loadString(forKey: keychainKey)
    }

    var hasKey: Bool { apiKey?.isEmpty == false }

    func saveKey(_ key: String) {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            try? KeychainHelper.shared.delete(forKey: keychainKey)
        } else {
            try? KeychainHelper.shared.saveString(trimmed, forKey: keychainKey)
        }
    }

    // MARK: - Search

    /// Music videos that are allowed to be embedded.
    func search(_ query: String) async throws -> [YouTubeVideo] {
        guard let key = apiKey, !key.isEmpty else { throw YouTubeError.missingKey }

        var components = URLComponents(string: "https://www.googleapis.com/youtube/v3/search")!
        components.queryItems = [
            URLQueryItem(name: "part", value: "snippet"),
            URLQueryItem(name: "type", value: "video"),
            URLQueryItem(name: "videoCategoryId", value: "10"), // Music
            URLQueryItem(name: "videoEmbeddable", value: "true"),
            URLQueryItem(name: "maxResults", value: "25"),
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "key", value: key)
        ]

        var request = URLRequest(url: components.url!)
        // Lets the key be restricted to this app in Google Cloud Console.
        if let bundleID = Bundle.main.bundleIdentifier {
            request.setValue(bundleID, forHTTPHeaderField: "X-Ios-Bundle-Identifier")
        }

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw YouTubeError.invalidResponse }

        guard http.statusCode == 200 else {
            if let apiError = try? JSONDecoder().decode(APIErrorResponse.self, from: data) {
                throw YouTubeError.api(apiError.error.message)
            }
            throw YouTubeError.api("YouTube search failed (status \(http.statusCode)).")
        }

        let decoded = try JSONDecoder().decode(SearchResponse.self, from: data)
        return decoded.items.compactMap { item in
            guard let id = item.id.videoId else { return nil }
            return YouTubeVideo(
                id: id,
                title: Self.decodeEntities(item.snippet.title),
                channel: Self.decodeEntities(item.snippet.channelTitle),
                thumbnailURL: (item.snippet.thumbnails.medium ?? item.snippet.thumbnails.default).flatMap { URL(string: $0.url) }
            )
        }
    }

    // MARK: - Decoding

    private struct SearchResponse: Decodable {
        struct Item: Decodable {
            struct ID: Decodable { let videoId: String? }
            struct Snippet: Decodable {
                struct Thumbnail: Decodable { let url: String }
                struct Thumbnails: Decodable {
                    let medium: Thumbnail?
                    let `default`: Thumbnail?
                }
                let title: String
                let channelTitle: String
                let thumbnails: Thumbnails
            }
            let id: ID
            let snippet: Snippet
        }
        let items: [Item]
    }

    private struct APIErrorResponse: Decodable {
        struct Detail: Decodable { let message: String }
        let error: Detail
    }

    /// The API returns titles with HTML entities (&amp; &#39; ...).
    private static func decodeEntities(_ text: String) -> String {
        text.replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
    }
}
