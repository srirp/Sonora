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

    /// Computed property to check if this is an audio file
    var isAudio: Bool {
        let audioMimeTypes = [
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
        return audioMimeTypes.contains(mimeType)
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
            print("DEBUG listAudioFiles: status \(httpResponse.statusCode), body: \(String(data: data, encoding: .utf8) ?? "nil")")
            throw DriveError.serverError(httpResponse.statusCode)
        }

        do {
            return try JSONDecoder().decode(DriveFileListResponse.self, from: data)
        } catch {
            print("DEBUG listAudioFiles decode error: \(error)")
            print("DEBUG listAudioFiles body: \(String(data: data, encoding: .utf8) ?? "nil")")
            throw error
        }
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
            print("DEBUG listFolders: response is not HTTPURLResponse")
            throw DriveError.invalidResponse
        }

        guard httpResponse.statusCode == 200 else {
            print("DEBUG listFolders: status \(httpResponse.statusCode), body: \(String(data: data, encoding: .utf8) ?? "nil")")
            throw DriveError.invalidResponse
        }

        // Print response body for debugging
        print("DEBUG listFolders response body: \(String(data: data, encoding: .utf8) ?? "nil")")
        do {
            return try JSONDecoder().decode(DriveFileListResponse.self, from: data)
        } catch {
            print("DEBUG listFolders decode error: \(error)")
            print("DEBUG listFolders body: \(String(data: data, encoding: .utf8) ?? "nil")")
            throw error
        }
    }

    // MARK: - File Download

    /// Get streaming URL for a file
    /// Downloads the file to a local file and returns a file:// URL for AVPlayer
    /// This approach is necessary because AVPlayer cannot reliably stream from Google Drive's auth-protected URLs
    func getStreamingURL(for fileID: String, fileName: String = "stream") async throws -> URL {
        print("DEBUG getStreamingURL: Starting for fileID: \(fileID), fileName: \(fileName)")
        let token = try await authManager.getValidAccessToken()
        print("DEBUG getStreamingURL: Got valid token, length: \(token.count)")

        let url = URL(string: "\(baseURL)/files/\(fileID)?alt=media")!
        print("DEBUG getStreamingURL: Requesting URL from Google Drive Files API: \(url)")

        var request = URLRequest(url: url)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.httpMethod = "GET"

        // Download the media content to a local file for AVPlayer to stream
        // AVPlayer needs a stable file:// URL to stream from
        print("DEBUG getStreamingURL: Downloading file for AVPlayer")

        let (tempURL, response) = try await URLSession.shared.download(for: request)

        guard let httpResponse = response as? HTTPURLResponse else {
            throw DriveError.invalidResponse
        }

        print("DEBUG getStreamingURL: Download completed, status: \(httpResponse.statusCode)")

        // Check for HTTP errors
        if httpResponse.statusCode != 200 {
            // Try to read the response body to understand the error
            let errorBody = try? String(contentsOf: tempURL)
            print("DEBUG getStreamingURL: HTTP error \(httpResponse.statusCode), body: \(errorBody?.prefix(500) ?? "unknown")")

            // Clean up the temp file
            try? FileManager.default.removeItem(at: tempURL)

            if httpResponse.statusCode == 403 {
                throw DriveError.streamingFailed("Permission denied. Cannot access this file.")
            } else if httpResponse.statusCode == 401 {
                throw DriveError.unauthorized
            } else if httpResponse.statusCode == 404 {
                throw DriveError.streamingFailed("File not found on Google Drive.")
            } else {
                throw DriveError.streamingFailed("Server returned status \(httpResponse.statusCode)")
            }
        }

        // Verify the file was downloaded
        guard FileManager.default.fileExists(atPath: tempURL.path) else {
            throw DriveError.streamingFailed("Downloaded file not found at \(tempURL.path)")
        }

        let fileSize = try FileManager.default.attributesOfItem(atPath: tempURL.path)[.size] as? NSNumber
        print("DEBUG getStreamingURL: Downloaded file size: \(fileSize?.intValue ?? 0) bytes")

        // Move the temp file to a persistent location in Documents
        let documentsDir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let streamingDir = documentsDir.appending(path: "Streaming")

        // Create Streaming directory if it doesn't exist (suppress error if already exists)
        do {
            try FileManager.default.createDirectory(at: streamingDir, withIntermediateDirectories: true, attributes: nil)
        } catch {
            // Directory might already exist, try to continue
            if (error as NSError).code != 152 { // NSFileWriteAlreadyExistsError
                print("DEBUG getStreamingURL: Failed to create Streaming directory: \(error)")
                throw DriveError.streamingFailed("Failed to create streaming directory: \(error.localizedDescription)")
            }
        }

        // Generate unique filename to avoid collisions
        let cleanName = fileName.replacingOccurrences(of: "/", with: "_")
        let uniqueName = "\(UUID().uuidString)_\(cleanName)"
        let destinationURL = streamingDir.appending(path: uniqueName)

        print("DEBUG getStreamingURL: Moving file from \(tempURL) to \(destinationURL)")

        // Move the file (this ensures the file is persisted)
        do {
            try FileManager.default.moveItem(at: tempURL, to: destinationURL)
        } catch {
            // If move fails (e.g., file already exists), copy instead
            print("DEBUG getStreamingURL: Move failed, copying instead: \(error)")
            try FileManager.default.copyItem(at: tempURL, to: destinationURL)
            // Try to clean up the temp file
            try? FileManager.default.removeItem(at: tempURL)
        }

        // Verify the file exists at the destination
        guard FileManager.default.fileExists(atPath: destinationURL.path) else {
            throw DriveError.streamingFailed("File not found after move to \(destinationURL.path)")
        }

        let finalSize = try FileManager.default.attributesOfItem(atPath: destinationURL.path)[.size] as? NSNumber
        print("DEBUG getStreamingURL: Final file size: \(finalSize?.intValue ?? 0) bytes at \(destinationURL)")

        // Read the first few bytes to verify it's a valid audio file
        do {
            let fileHandle = try FileHandle(forReadingFrom: destinationURL)
            let header = fileHandle.readData(ofLength: 16)
            fileHandle.closeFile()

            // Convert header to bytes for comparison
            let headerBytes = [UInt8](header)

            // Check for common audio file signatures by comparing bytes
            func hasPrefix(_ bytes: [UInt8], _ prefix: [UInt8]) -> Bool {
                guard bytes.count >= prefix.count else { return false }
                for i in 0..<prefix.count {
                    if bytes[i] != prefix[i] { return false }
                }
                return true
            }

            // Convert string literals to byte values for comparison
            // Note: ID3v2 starts with "ID3" (0x49, 0x44, 0x33) or 0xFF 0xFB for raw MP3
            let id3v2Bytes: [UInt8] = [0x49, 0x44, 0x33] // "ID3" - MP3 with ID3v2 tag
            let id3v1Bytes: [UInt8] = [0xFF, 0xFB] // MP3 frame sync (first two bytes)
            let ftypBytes: [UInt8] = [0x66, 0x74, 0x79, 0x70] // "ftyp" - MP4/M4A
            let moovBytes: [UInt8] = [0x6D, 0x6F, 0x6F, 0x76] // "moov" - MP4/M4A
            let flacBytes: [UInt8] = [0x66, 0x4C, 0x41, 0x43] // "fLaC"
            let riffBytes: [UInt8] = [0x52, 0x49, 0x46, 0x46] // "RIFF"
            let oggBytes: [UInt8] = [0x4F, 0x67, 0x67, 0x53] // "OggS"
            let aacBytes: [UInt8] = [0x00, 0x00, 0x00, 0x1C, 0x66, 0x74, 0x79, 0x70, 0x61, 0x61, 0x63] // ADTS/AAC
            let wavBytes: [UInt8] = [0x52, 0x49, 0x46, 0x46] // "RIFF" for WAV (followed by file size then "WAVE")

            // Check for MP3 (ID3v2 tag or raw MP3 frame sync)
            let isMP3 = hasPrefix(headerBytes, id3v2Bytes) ||
                        (headerBytes.count >= 2 && headerBytes[0] == id3v1Bytes[0] && headerBytes[1] == id3v1Bytes[1])

            // Check for MP4/M4A (ftyp box at start or moov box)
            // MP4 files can have ftyp at byte 0 or at offset 4 in moov box structure
            let isMP4 = hasPrefix(headerBytes, ftypBytes) ||
                        (headerBytes.count >= 8 && headerBytes[4] == ftypBytes[0] && headerBytes[5] == ftypBytes[1] && headerBytes[6] == ftypBytes[2] && headerBytes[7] == ftypBytes[3])

            // Check for AAC in MP4 container (starts with ftyp and contains 'aac' or 'm4a')
            let isAAC = isMP4 // AAC is typically in MP4 wrapper

            // Check for other formats
            let isFLAC = hasPrefix(headerBytes, flacBytes)
            let isWAV = hasPrefix(headerBytes, riffBytes)
            let isOGG = hasPrefix(headerBytes, oggBytes)
            // Check for raw AAC/ADTS (sync word 0xFFF or 0xFFE - first byte 0xFF, second byte top 3 bits = 111)
            let isRawAAC = headerBytes.count >= 2 && (headerBytes[0] == 0xFF && (headerBytes[1] & 0xE0) == 0xE0)

            let isAudio = isMP3 || isMP4 || isFLAC || isWAV || isOGG || isRawAAC

            print("DEBUG getStreamingURL: Audio format detection - MP3: \(isMP3), MP4: \(isMP4), FLAC: \(isFLAC), WAV: \(isWAV), OGG: \(isOGG), RawAAC: \(isRawAAC)")

            if !isAudio {
                // Check if first bytes look like HTML or JSON (error response)
                if hasPrefix(headerBytes, [0x3C]) { // '<' - HTML
                    let preview = String(data: header.prefix(200), encoding: .utf8) ?? "binary"
                    print("DEBUG getStreamingURL: ERROR - File appears to be HTML: \(preview.prefix(200))")
                    throw DriveError.streamingFailed("Downloaded file is not an audio file (HTML response)")
                }
                if hasPrefix(headerBytes, [0x7B, 0x22]) || hasPrefix(headerBytes, [0x7B]) { // '{' - JSON
                    let preview = String(data: header.prefix(200), encoding: .utf8) ?? "binary"
                    print("DEBUG getStreamingURL: ERROR - File appears to be JSON: \(preview.prefix(200))")
                    throw DriveError.streamingFailed("Downloaded file is not an audio file (JSON response)")
                }
                print("DEBUG getStreamingURL: ERROR - File is not a recognized audio format. Size: \(finalSize?.intValue ?? 0) bytes")
                throw DriveError.streamingFailed("Downloaded file is not a recognized audio format")
            }
        } catch let error as DriveError {
            throw error
        } catch {
            print("DEBUG getStreamingURL: Could not read file header: \(error)")
        }

        return destinationURL
    }

    /// Download a file to local storage and import into SONORA
    func downloadAndImport(file: DriveFile, into context: ModelContext) async throws -> Track {
        print("DEBUG downloadAndImport: starting download for file \(file.id) - \(file.name)")
        let token = try await authManager.getValidAccessToken()
        guard let url = URL(string: "\(baseURL)/files/\(file.id)?alt=media") else {
            throw DriveError.invalidResponse
        }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

        // URLSession keeps the Authorization header on same-host redirects and handles Google's redirects itself.
        let (downloaded, response) = try await URLSession.shared.download(for: request)
        guard let http = response as? HTTPURLResponse else {
            try? FileManager.default.removeItem(at: downloaded)
            throw DriveError.invalidResponse
        }
        guard http.statusCode == 200 else {
            try? FileManager.default.removeItem(at: downloaded)
            throw http.statusCode == 401 ? DriveError.unauthorized
                : DriveError.streamingFailed("Server returned status \(http.statusCode)")
        }

        // The temp file has a .tmp extension; give it the real name so the importer picks the right type.
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let tempURL = tempDir.appendingPathComponent(file.name.replacingOccurrences(of: "/", with: "_"))
        try FileManager.default.moveItem(at: downloaded, to: tempURL)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Import using existing MusicImportService
        let (tracks, errors) = await MusicImportService.shared.importTracks(from: [tempURL], into: context)

        if let error = errors.first {
            print("DEBUG downloadAndImport: import error: \(error)")
            throw error
        }

        guard let track = tracks.first else {
            print("DEBUG downloadAndImport: no track returned from import")
            throw DriveError.importFailed
        }

        print("DEBUG downloadAndImport: successfully imported track \(track)")
        return track
    }

    // MARK: - Helpers

    private func buildAudioQuery(folderID: String?) -> String {
        let mimeTypes = [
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

        let mimeQuery = mimeTypes.map { "mimeType = '\($0)'" }.joined(separator: " or ")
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