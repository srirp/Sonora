import Foundation
import AVFoundation
import UIKit
import Observation

/// Title/artist/album/duration read from the tags of a downloaded Drive song.
struct DriveMetadata: Codable {
    var title: String?
    var artist: String?
    var album: String?
    var duration: Double
    /// Where the cover came from: "embedded" (in the file), "online" (iTunes lookup), or "none"
    /// (looked up, nothing matched). nil = not resolved yet. Optional so older saved data still loads.
    var artworkSource: String?
}

/// Remembers tags and artwork for Drive songs. Drive only gives us file names, so tags are read
/// from the audio file the first time it is downloaded (played or prefetched) and kept afterwards.
@Observable
final class DriveMetadataStore {
    static let shared = DriveMetadataStore()

    private(set) var items: [String: DriveMetadata] = [:]
    /// Bumped whenever an artwork file is written, so lists showing covers refresh.
    private(set) var artworkRevision = 0

    @ObservationIgnored private var inFlight: Set<String> = []
    @ObservationIgnored private var artworkInFlight: Set<String> = []
    /// Songs searched by file name (not downloaded yet) with no online match.
    @ObservationIgnored private var noMatchIDs: Set<String> = []
    @ObservationIgnored private let noMatchURL: URL
    @ObservationIgnored private let imageCache = NSCache<NSString, UIImage>()
    @ObservationIgnored private let metadataURL: URL
    @ObservationIgnored private let artworkDirectory: URL

    private init() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        metadataURL = support.appendingPathComponent("drive_metadata.json")

        noMatchURL = support.appendingPathComponent("artwork_nomatch.json")
        if let data = try? Data(contentsOf: noMatchURL),
           let ids = try? JSONDecoder().decode(Set<String>.self, from: data) {
            noMatchIDs = ids
        }

        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        artworkDirectory = caches.appendingPathComponent("DriveArtwork", isDirectory: true)
        try? FileManager.default.createDirectory(at: artworkDirectory, withIntermediateDirectories: true)

        if let data = try? Data(contentsOf: metadataURL),
           let decoded = try? JSONDecoder().decode([String: DriveMetadata].self, from: data) {
            items = decoded
        }
    }

    // MARK: - Reading

    func metadata(for fileID: String) -> DriveMetadata? {
        items[fileID]
    }

    func artworkImage(for fileID: String) -> UIImage? {
        _ = artworkRevision // observed: re-render when a cover arrives
        let key = fileID as NSString
        if let cached = imageCache.object(forKey: key) { return cached }
        guard let data = artworkData(for: fileID), let image = UIImage(data: data) else { return nil }
        imageCache.setObject(image, forKey: key)
        return image
    }

    func artworkData(for fileID: String) -> Data? {
        try? Data(contentsOf: artworkURL(for: fileID))
    }

    /// Copies known tags and artwork onto a playable track.
    func apply(to track: Track, fileID: String) {
        if let meta = items[fileID] {
            if let title = meta.title { track.title = title }
            if let artist = meta.artist { track.artist = artist }
            if let album = meta.album { track.album = album }
            if meta.duration > 0 { track.duration = meta.duration }
        }
        track.artworkData = artworkData(for: fileID)
    }

    // MARK: - Extracting

    /// Reads the tags and embedded cover from a downloaded file (once; again only if the cover
    /// file was lost and could still come from the file).
    @MainActor
    func ensure(fileID: String, at url: URL) async {
        guard !inFlight.contains(fileID) else { return }
        if let existing = items[fileID], hasArtwork(fileID) || existing.artworkSource == "none" { return }
        inFlight.insert(fileID)
        defer { inFlight.remove(fileID) }

        let result = await Self.readMetadata(from: url)
        var meta = result.meta
        if let artwork = result.artwork {
            try? artwork.write(to: artworkURL(for: fileID))
            meta.artworkSource = "embedded"
            imageCache.removeObject(forKey: fileID as NSString)
            artworkRevision += 1
        }
        items[fileID] = meta
        save()
    }

    enum ArtworkOutcome { case have, found, none, failed, skipped }

    /// Fallback when the file has no embedded cover: look the song up online (iTunes). Works
    /// without the file being downloaded (uses the file name when there are no tags yet).
    /// Returns true if a cover is available afterwards.
    @MainActor
    @discardableResult
    func ensureArtwork(fileID: String, fileName: String) async -> Bool {
        let outcome = await fetchArtwork(fileID: fileID, fileName: fileName)
        return outcome == .have || outcome == .found
    }

    @MainActor
    func fetchArtwork(fileID: String, fileName: String, wifiOnly: Bool = false) async -> ArtworkOutcome {
        if hasArtwork(fileID) { return .have }
        var meta = items[fileID]
        guard meta?.artworkSource != "none", !noMatchIDs.contains(fileID),
              !artworkInFlight.contains(fileID) else { return .skipped }
        artworkInFlight.insert(fileID)
        defer { artworkInFlight.remove(fileID) }

        let result = await ArtworkLookup.shared.fetch(title: meta?.title, artist: meta?.artist,
                                                      fileName: fileName, wifiOnly: wifiOnly)
        switch result {
        case .found(let data):
            try? data.write(to: artworkURL(for: fileID))
            imageCache.removeObject(forKey: fileID as NSString)
            if var m = meta {
                m.artworkSource = "online"
                items[fileID] = m
                save()
            }
            artworkRevision += 1
            return .found
        case .notFound:
            if meta != nil {
                meta?.artworkSource = "none"
                items[fileID] = meta
                save()
            } else {
                noMatchIDs.insert(fileID)
                saveNoMatches()
            }
            return .none
        case .failed:
            return .failed
        }
    }

    /// True if a cover is missing and no search has ruled it out yet.
    func needsArtworkLookup(fileID: String) -> Bool {
        !hasArtwork(fileID) && items[fileID]?.artworkSource != "none" && !noMatchIDs.contains(fileID)
    }

    private func hasArtwork(_ fileID: String) -> Bool {
        FileManager.default.fileExists(atPath: artworkURL(for: fileID).path)
    }

    nonisolated private static func readMetadata(from url: URL) async -> (meta: DriveMetadata, artwork: Data?) {
        let asset = AVURLAsset(url: url)
        let seconds = (try? await asset.load(.duration))?.seconds ?? 0
        let common = (try? await asset.load(.commonMetadata)) ?? []

        var title: String?
        var artist: String?
        var album: String?
        var artwork: Data?

        for item in common {
            switch item.commonKey {
            case .commonKeyTitle:
                title = Self.nonEmpty(try? await item.load(.stringValue))
            case .commonKeyArtist:
                artist = Self.nonEmpty(try? await item.load(.stringValue))
            case .commonKeyAlbumName:
                album = Self.nonEmpty(try? await item.load(.stringValue))
            case .commonKeyArtwork:
                artwork = try? await item.load(.dataValue)
            default:
                break
            }
        }

        let meta = DriveMetadata(title: title, artist: artist, album: album,
                                 duration: seconds.isFinite ? seconds : 0, artworkSource: nil)
        return (meta, artwork)
    }

    nonisolated private static func nonEmpty(_ value: String?) -> String? {
        guard let value, !value.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        return value
    }

    // MARK: - Private

    private func artworkURL(for fileID: String) -> URL {
        artworkDirectory.appendingPathComponent(fileID).appendingPathExtension("img")
    }

    private func saveNoMatches() {
        if let data = try? JSONEncoder().encode(noMatchIDs) {
            try? data.write(to: noMatchURL, options: .atomic)
        }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(items) {
            try? data.write(to: metadataURL, options: .atomic)
        }
    }
}
