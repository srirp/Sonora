import Foundation
import Observation
import SwiftData

@Observable
@MainActor
final class PlayerViewModel: PlaybackEngineDelegate {
    let engine = PlaybackEngine()

    var currentTrack: Track?
    var isPlaying: Bool = false
    var currentTime: TimeInterval = 0
    var duration: TimeInterval = 0
    var isPlayerPresented: Bool = false

    // Queue management
    private(set) var queue: [Track] = []
    private(set) var currentIndex: Int = -1

    init() {
        engine.delegate = self
    }

    /// Load a queue and start playing at the given index
    func play(tracks: [Track], startIndex: Int = 0) {
        guard !tracks.isEmpty, startIndex < tracks.count else { return }
        queue = tracks
        currentIndex = startIndex
        let track = tracks[startIndex]
        currentTrack = track
        engine.load(track: track, autoPlay: true)
    }

    /// Play a single track (creates a queue of 1)
    func play(track: Track) {
        play(tracks: [track], startIndex: 0)
    }

    /// Play next track in queue
    func playNext() {
        guard !queue.isEmpty, currentIndex < queue.count - 1 else { return }
        currentIndex += 1
        let track = queue[currentIndex]
        currentTrack = track
        engine.load(track: track, autoPlay: true)
    }

    /// Play previous track in queue
    func playPrevious() {
        guard !queue.isEmpty, currentIndex > 0 else { return }
        currentIndex -= 1
        let track = queue[currentIndex]
        currentTrack = track
        engine.load(track: track, autoPlay: true)
    }

    func togglePlayPause() {
        if isPlaying {
            engine.pause()
        } else {
            engine.play()
        }
    }

    func seek(to time: TimeInterval) {
        engine.seek(to: time)
    }

    // PlaybackEngineDelegate
    func playbackEngineStateDidChange(isPlaying: Bool) {
        self.isPlaying = isPlaying
    }

    func playbackEngineTimeDidChange(currentTime: TimeInterval, duration: TimeInterval) {
        self.currentTime = currentTime
        self.duration = duration
    }

    func playbackEngineTrackDidFinish() {
        // Auto-advance to next track
        if currentIndex < queue.count - 1 {
            playNext()
        } else {
            self.isPlaying = false
        }
    }

    var canPlayNext: Bool {
        currentIndex < queue.count - 1
    }

    var canPlayPrevious: Bool {
        currentIndex > 0
    }

    /// Play audio from a pre-downloaded local file URL (streaming from Google Drive)
    /// The URL is a file:// URL pointing to a downloaded file in the app's sandbox
    /// We set it as both localFileURL (primary) and cloudURL for consistency
    func playFromCloud(url: URL, trackName: String) async {
        print("DEBUG PlayerViewModel.playFromCloud: Creating track for streaming from \(url)")
        print("DEBUG PlayerViewModel.playFromCloud: URL absoluteString: \(url.absoluteString)")

        let track = Track(
            title: trackName,
            artist: "Cloud",
            album: "Google Drive",
            duration: 0,
            localFileURL: url.absoluteString,  // Set localFileURL as primary since it's a local file
            cloudURL: url.absoluteString,       // Also set cloudURL for visibility
            isDownloaded: true,                 // Mark as downloaded since file is local
            artworkData: nil
        )

        // Check if file exists before setting up player
        if let path = url.path {
            let fileExists = FileManager.default.fileExists(atPath: path)
            print("DEBUG PlayerViewModel.playFromCloud: File exists at \(path): \(fileExists)")

            if !fileExists {
                print("DEBUG PlayerViewModel.playFromCloud: ERROR - File does not exist!")
                // We still proceed to trigger the error handling, but log the issue
            }

            if let attrs = try? FileManager.default.attributesOfItem(atPath: path) {
                print("DEBUG PlayerViewModel.playFromCloud: File size: \(attrs[.size] ?? "unknown") bytes")
            }
        }

        currentTrack = track
        isPlayerPresented = true

        // Load with autoPlay - the engine handles waiting for ready state internally
        engine.load(track: track, autoPlay: true)
    }
}