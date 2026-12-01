//
//  MusicImportService.swift
//  Sonora
//

import Foundation
import AVFoundation
import SwiftData
import UniformTypeIdentifiers

/// Handles importing audio files into SONORA:
/// - Copies the file into the app's Documents/Music folder (sandbox persistence)
/// - Reads duration, title, artist, album and artwork from file metadata
/// - Inserts a Track into SwiftData
@MainActor
final class MusicImportService {
    static let shared = MusicImportService()
    private init() {}

    enum ImportError: LocalizedError {
        case cannotAccessFile(String)
        case copyFailed(String)

        var errorDescription: String? {
            switch self {
            case .cannotAccessFile(let name): return "Could not access \"\(name)\"."
            case .copyFailed(let name): return "Failed to copy \"\(name)\" into the app."
            }
        }
    }

    /// Directory where imported files are stored permanently.
    private var musicDirectory: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("Music", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    /// Import multiple files. Returns the tracks that were successfully added.
    func importTracks(from urls: [URL], into context: ModelContext) async -> ([Track], [Error]) {
        var imported: [Track] = []
        var errors: [Error] = []

        for url in urls {
            do {
                let track = try await importTrack(from: url, into: context)
                imported.append(track)
            } catch {
                errors.append(error)
            }
        }
        return (imported, errors)
    }

    private func importTrack(from url: URL, into context: ModelContext) async throws -> Track {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }

        let originalName = url.deletingPathExtension().lastPathComponent
        let ext = url.pathExtension.isEmpty ? "mp3" : url.pathExtension
        let destination = musicDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension(ext)

        do {
            try FileManager.default.copyItem(at: url, to: destination)
        } catch {
            throw ImportError.copyFailed(originalName)
        }

        // Read metadata
        let asset = AVURLAsset(url: destination)
        let duration = (try? await asset.load(.duration))?.seconds ?? 0
        let commonMetadata = (try? await asset.load(.commonMetadata)) ?? []

        var title = originalName
        var artist = "Unknown Artist"
        var album = "Unknown Album"
        var artworkData: Data?

        for item in commonMetadata {
            switch item.commonKey {
            case .commonKeyTitle:
                if let value = item.stringValue, !value.isEmpty { title = value }
            case .commonKeyArtist:
                if let value = item.stringValue, !value.isEmpty { artist = value }
            case .commonKeyAlbumName:
                if let value = item.stringValue, !value.isEmpty { album = value }
            case .commonKeyArtwork:
                artworkData = item.dataValue
            default:
                break
            }
        }

        let track = Track(
            title: title,
            artist: artist,
            album: album,
            duration: duration,
            localFileURL: destination.absoluteString,
            isDownloaded: true,
            artworkData: artworkData
        )
        context.insert(track)
        try? context.save()
        return track
    }

    /// Deletes a local file (never touches cloud originals).
    func deleteLocalFile(for track: Track) {
        guard let urlString = track.localFileURL, let url = URL(string: urlString) else { return }
        try? FileManager.default.removeItem(at: url)
    }
}
