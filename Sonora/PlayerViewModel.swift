import Foundation
import Observation
import SwiftData

/// One entry to queue: a track, plus its Drive file when it has to be downloaded first.
struct QueueItem {
    let track: Track
    let file: DriveFile?
}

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
    var isShuffled: Bool = false

    // Queue management
    private(set) var queue: [Track] = []
    private(set) var currentIndex: Int = -1

    /// Drive files for the current queue, by Drive file ID.
    private var driveFiles: [String: DriveFile] = [:]
    /// Queue order before shuffling, so shuffle can be switched off again.
    private var originalQueue: [Track] = []
    private var loadToken = UUID()
    private var consecutiveFailures = 0

    init() {
        engine.delegate = self
        engine.onNextTrack = { [weak self] in self?.playNext() }
        engine.onPreviousTrack = { [weak self] in self?.playPrevious() }
    }

    // MARK: - Starting playback

    /// Queue a mixed list of local and Drive songs. With `shuffled`, `startIndex` plays first and the
    /// rest follow in random order.
    func play(items: [QueueItem], startIndex: Int = 0, shuffled: Bool = false) {
        guard items.indices.contains(startIndex) else { return }
        driveFiles = [:]
        for item in items {
            if let file = item.file { driveFiles[file.id] = file }
        }
        originalQueue = items.map(\.track)

        if shuffled {
            var rest = items
            let first = rest.remove(at: startIndex)
            rest.shuffle()
            queue = ([first] + rest).map(\.track)
            currentIndex = 0
        } else {
            queue = originalQueue
            currentIndex = startIndex
        }
        isShuffled = shuffled
        consecutiveFailures = 0
        startCurrent()
    }

    /// Load a queue of local tracks and start playing at the given index
    func play(tracks: [Track], startIndex: Int = 0) {
        play(items: tracks.map { QueueItem(track: $0, file: nil) }, startIndex: startIndex)
    }

    /// Play a single track (creates a queue of 1)
    func play(track: Track) {
        play(tracks: [track], startIndex: 0)
    }

    /// Queue a whole Drive folder and start at `startIndex`. Songs download just before they play;
    /// the next ones are prefetched so the queue plays hands-free.
    func playDrive(files: [DriveFile], startIndex: Int) {
        play(items: files.map { QueueItem(track: .driveTrack(from: $0), file: $0) }, startIndex: startIndex)
    }

    /// Turns shuffle on (randomizes what's still to come) or off (restores the original order).
    func setShuffle(_ on: Bool) {
        guard on != isShuffled else { return }
        isShuffled = on
        guard !queue.isEmpty, currentIndex >= 0, currentIndex < queue.count else { return }

        let current = queue[currentIndex]
        if on {
            let played = Array(queue[...currentIndex])
            let upcoming = Array(queue[(currentIndex + 1)...]).shuffled()
            queue = played + upcoming
        } else {
            queue = originalQueue
            currentIndex = queue.firstIndex { $0.id == current.id } ?? 0
        }
        updateProtected()
        prefetchUpcoming()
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
