import Foundation
import SwiftData
import CoreFoundation
import AVFoundation

// MARK: - Drive File Model

/// Represents a file or folder from Google Drive
struct DriveFile: Identifiable, Codable {
    let id: String
    let name: String
    let mimeType: String
    let size: String?
    let modifiedDate: Date?
    let parents: [String]?
    let thumbnailLink: String?

    init(id: String, name: String, mimeType: String, size: String? = nil,
         modifiedDate: Date? = nil, parents: [String]? = nil, thumbnailLink: String? = nil) {
        self.id = id
        self.name = name
        self.mimeType = mimeType
        self.size = size
        self.modifiedDate = modifiedDate
        self.parents = parents
        self.thumbnailLink = thumbnailLink
    }

    enum CodingKeys: String, CodingKey {
        case id, name, mimeType, size, parents, thumbnailLink
        case modifiedDate = "modifiedTime"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        mimeType = try c.decode(String.self, forKey: .mimeType)
        size = try c.decodeIfPresent(String.self, forKey: .size)
        parents = try c.decodeIfPresent([String].self, forKey: .parents)
        thumbnailLink = try c.decodeIfPresent(String.self, forKey: .thumbnailLink)
        // Drive returns RFC 3339 with fractional seconds (e.g. 2024-01-02T03:04:05.000Z).
        // A bad date should never fail the whole list, so fall back to nil.
        if let raw = try c.decodeIfPresent(String.self, forKey: .modifiedDate) {
            let withFraction = ISO8601DateFormatter()
            withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            modifiedDate = withFraction.date(from: raw) ?? ISO8601DateFormatter().date(from: raw)
        } else {
            modifiedDate = nil
        }
    }

    static let audioMimeTypes = [
        "audio/mpeg",      // MP3
        "audio/mp4",       // M4A
        "audio/flac",      // FLAC
        "audio/wav",       // WAV
        "audio/x-wav",     // WAV alt
        "audio/ogg",       // OGG
        "audio/aac",       // AAC
        "audio/x-m4a",     // M4A alt
        "audio/webm",      // WebM audio
        "audio/3gpp",      // 3GPP
        "audio/3gpp2",     // 3GPP2
    ]

    /// Computed property to check if this is an audio file
    var isAudio: Bool {
        Self.audioMimeTypes.contains(mimeType)
    }

    /// Computed property to check if this is a folder
    var isFolder: Bool {
        mimeType == "application/vnd.google-apps.folder"
    }

    /// Formatted size string
    var formattedSize: String {
        guard let size = size, let bytes = Int(size) else {
            return "--"
        }

        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useMB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: Int64(bytes))
    }
}

/// Response from Google Drive files.list API
struct DriveFileListResponse: Codable {
    let nextPageToken: String?
    let files: [DriveFile]

    enum CodingKeys: String, CodingKey {
        case nextPageToken = "nextPageToken"
        case files
    }
}

/// Google Drive API service for browsing and downloading audio files
@MainActor
final class GoogleDriveService {
    static let shared = GoogleDriveService()
    private init() {}

    let baseURL = "https://www.googleapis.com/drive/v3"
    private let authManager = GoogleDriveAuthManager.shared

    /// For the library sync: waits for connectivity and tolerates slow connections.
    private let listSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.waitsForConnectivity = true
        config.timeoutIntervalForRequest = 45
        config.timeoutIntervalForResource = 180
        return URLSession(configuration: config)
    }()

    // MARK: - File Listing

    /// List audio files in Google Drive (optionally in a specific folder)
    func listAudioFiles(folderID: String? = nil, pageToken: String? = nil) async throws -> DriveFileListResponse {
        let token = try await authManager.getValidAccessToken()

        var components = URLComponents(string: "\(baseURL)/files")!
        var queryItems: [URLQueryItem] = [
            URLQueryItem(name: "q", value: buildAudioQuery(folderID: folderID)),
            URLQueryItem(name: "fields", value: "nextPageToken,files(id,name,mimeType,size,modifiedTime,parents,thumbnailLink)"),
            URLQueryItem(name: "orderBy", value: "modifiedTime desc"),
            URLQueryItem(name: "pageSize", value: "100")
        ]

        if let pageToken = pageToken {
            queryItems.append(URLQueryItem(name: "pageToken", value: pageToken))
        }

        components.queryItems = queryItems

        var request = URLRequest(url: components.url!)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

        let (data, response) = try await URLSession.shared.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse else {
            throw DriveError.invalidResponse
        }

        if httpResponse.statusCode == 401 {
            throw DriveError.unauthorized
        }

        guard httpResponse.statusCode == 200 else {
            debugLog("DEBUG listAudioFiles: status \(httpResponse.statusCode), body: \(String(data: data, encoding: .utf8) ?? "nil")")
            throw DriveError.serverError(httpResponse.statusCode)
        }

        do {
            return try JSONDecoder().decode(DriveFileListResponse.self, from: data)
        } catch {
            debugLog("DEBUG listAudioFiles decode error: \(error)")
            debugLog("DEBUG listAudioFiles body: \(String(data: data, encoding: .utf8) ?? "nil")")
            throw error
        }
    }

    /// List every audio file in the whole Drive (all folders), for the unified Library index.
    func listAllAudioFiles(pageToken: String? = nil) async throws -> DriveFileListResponse {
        let token = try await authManager.getValidAccessToken()

        let mimeQuery = DriveFile.audioMimeTypes.map { "mimeType = '\($0)'" }.joined(separator: " or ")
        var components = URLComponents(string: "\(baseURL)/files")!
        var queryItems: [URLQueryItem] = [
            URLQueryItem(name: "q", value: "(\(mimeQuery)) and trashed = false"),
            URLQueryItem(name: "fields", value: "nextPageToken,files(id,name,mimeType,size,modifiedTime)"),
            URLQueryItem(name: "pageSize", value: "1000")
        ]
        if let pageToken {
            queryItems.append(URLQueryItem(name: "pageToken", value: pageToken))
        }
        components.queryItems = queryItems

        var request = URLRequest(url: components.url!)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

        let (data, response) = try await listSession.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw DriveError.invalidResponse }
        if http.statusCode == 401 { throw DriveError.unauthorized }
        guard http.statusCode == 200 else { throw DriveError.serverError(http.statusCode) }
        return try JSONDecoder().decode(DriveFileListResponse.self, from: data)
    }

    /// List folders in Google Drive (for navigation)
    func listFolders(folderID: String? = nil) async throws -> DriveFileListResponse {
        let token = try await authManager.getValidAccessToken()

        var components = URLComponents(string: "\(baseURL)/files")!
        let folderQuery = folderID.map { "'\($0)' in parents" } ?? "'root' in parents"
        let query = "\(folderQuery) and mimeType = \'application/vnd.google-apps.folder\' and trashed = false"

        components.queryItems = [
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "fields", value: "files(id,name,mimeType,parents)"),
            URLQueryItem(name: "orderBy", value: "name"),
            URLQueryItem(name: "pageSize", value: "100")
        ]

        var request = URLRequest(url: components.url!)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

        let (data, response) = try await URLSession.shared.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse else {
            debugLog("DEBUG listFolders: response is not HTTPURLResponse")
            throw DriveError.invalidResponse
        }

        guard httpResponse.statusCode == 200 else {
            debugLog("DEBUG listFolders: status \(httpResponse.statusCode), body: \(String(data: data, encoding: .utf8) ?? "nil")")
            throw DriveError.invalidResponse
        }

        do {
            return try JSONDecoder().decode(DriveFileListResponse.self, from: data)
        } catch {
            debugLog("DEBUG listFolders decode error: \(error)")
            debugLog("DEBUG listFolders body: \(String(data: data, encoding: .utf8) ?? "nil")")
            throw error
        }
    }

    private func buildAudioQuery(folderID: String?) -> String {
        let mimeQuery = DriveFile.audioMimeTypes.map { "mimeType = '\($0)'" }.joined(separator: " or ")
        let folderQuery = folderID.map { "'\($0)' in parents" } ?? "'root' in parents"

        return "(\(mimeQuery)) and \(folderQuery) and trashed = false"
    }

    // MARK: - Error Types

    enum DriveError: LocalizedError {
        case invalidResponse
        case unauthorized
        case serverError(Int)
        case importFailed
        case notSignedIn
        case streamingFailed(String)
        case unsupportedFormat(String)

        var errorDescription: String? {
            switch self {
            case .invalidResponse: return "Invalid response from Google Drive"
            case .unauthorized: return "Authentication expired. Please sign in again."
            case .serverError(let code): return "Google Drive error: \(code)"
            case .importFailed: return "Failed to import downloaded file"
            case .notSignedIn: return "Not signed in to Google Drive"
            case .streamingFailed(let detail): return "Streaming failed: \(detail)"
            case .unsupportedFormat(let format): return "Unsupported audio format: \(format). Please use MP3, M4A, AAC, WAV, or OGG."
            }
        }
    }
}