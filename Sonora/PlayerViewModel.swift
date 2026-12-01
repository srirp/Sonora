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
    /// True while a Drive song is being downloaded before it can start.
    var isLoadingTrack: Bool = false
    var playbackError: String?

    // Queue management
    private(set) var queue: [Track] = []
    private(set) var currentIndex: Int = -1

    /// Drive files for the current queue, by Drive file ID.
    private var driveFiles: [String: DriveFile] = [:]
    private var loadToken = UUID()
    private var consecutiveFailures = 0

    init() {
        engine.delegate = self
        engine.onNextTrack = { [weak self] in self?.playNext() }
        engine.onPreviousTrack = { [weak self] in self?.playPrevious() }
    }

    // MARK: - Starting playback

    /// Load a queue of local tracks and start playing at the given index
    func play(tracks: [Track], startIndex: Int = 0) {
        guard !tracks.isEmpty, tracks.indices.contains(startIndex) else { return }
        driveFiles = [:]
        queue = tracks
        currentIndex = startIndex
        consecutiveFailures = 0
        startCurrent()
    }

    /// Play a single track (creates a queue of 1)
    func play(track: Track) {
        play(tracks: [track], startIndex: 0)
    }

    /// Queue a whole Drive folder and start at `startIndex`. Songs download just before they play;
    /// the next one is prefetched so the queue plays hands-free.
    func playDrive(files: [DriveFile], startIndex: Int) {
        guard files.indices.contains(startIndex) else { return }
        driveFiles = Dictionary(files.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        queue = files.map { Track.driveTrack(from: $0) }
        currentIndex = startIndex
        consecutiveFailures = 0
        startCurrent()
    }

    func playNext() {
        guard !queue.isEmpty, currentIndex < queue.count - 1 else { return }
        currentIndex += 1
        startCurrent()
    }

    func playPrevious() {
        guard !queue.isEmpty, currentIndex > 0 else { return }
        currentIndex -= 1
        startCurrent()
    }

    func togglePlayPause() {
        guard !isLoadingTrack else { return }
        if isPlaying {
            engine.pause()
        } else {
            engine.play()
        }
    }

    func seek(to time: TimeInterval) {
        engine.seek(to: time)
    }

    var canPlayNext: Bool {
        currentIndex < queue.count - 1
    }

    var canPlayPrevious: Bool {
        currentIndex > 0
    }

    // MARK: - Current track

    private func startCurrent() {
        let track = queue[currentIndex]
        currentTrack = track
        currentTime = 0
        duration = track.duration
        updateProtected()

        guard let fileID = track.driveFileID else {
            loadToken = UUID()
            isLoadingTrack = false
            engine.load(track: track, autoPlay: true)
            prefetchUpcoming()
            return
        }

        guard let file = driveFiles[fileID] else {
            handleLoadFailure("Song is no longer in the queue.")
            return
        }

        // Stop the previous song while this one downloads.
        if engine.isPlaying { engine.pause() }
        isLoadingTrack = true
        let token = UUID()
        loadToken = token

        Task { [weak self] in
            do {
                let url = try await DriveCache.shared.localURL(for: file)
                guard let self, self.loadToken == token else { return }
                track.localFileURL = url.absoluteString
                self.isLoadingTrack = false
                self.consecutiveFailures = 0
                self.engine.load(track: track, autoPlay: true)
                // Only now start fetching the following songs, so they never slow down the current one.
                self.prefetchUpcoming()
            } catch {
                guard let self, self.loadToken == token else { return }
                self.handleLoadFailure(error.localizedDescription)
            }
        }
    }

    /// Skip a song that can't be loaded, but stop (and tell the user) after repeated failures,
    /// e.g. when offline, instead of racing through the whole queue.
    private func handleLoadFailure(_ message: String) {
        print("DEBUG PlayerViewModel: failed to load track: \(message)")
        isLoadingTrack = false
        consecutiveFailures += 1
        if consecutiveFailures < 3, canPlayNext {
            playNext()
        } else {
            isPlaying = false
            playbackError = message
        }
    }

    private func upcomingDriveFiles() -> [DriveFile] {
        let end = min(queue.count, currentIndex + 1 + DriveCache.shared.prefetchCount)
        guard currentIndex + 1 < end else { return [] }
        return queue[(currentIndex + 1)..<end].compactMap { track in
            track.driveFileID.flatMap { driveFiles[$0] }
        }
    }

    /// Current + upcoming Drive songs must survive cache eviction.
    private func updateProtected() {
        var protected = Set(upcomingDriveFiles().map(\.id))
        if let id = queue[currentIndex].driveFileID { protected.insert(id) }
        DriveCache.shared.protectedIDs = protected
    }

    private func prefetchUpcoming() {
        DriveCache.shared.prefetch(upcomingDriveFiles())
    }

    // MARK: - PlaybackEngineDelegate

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
}
