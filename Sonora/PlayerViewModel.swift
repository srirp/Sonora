import Foundation
import Observation
import SwiftData

/// One entry to queue: a track, plus its Drive file when it has to be downloaded first.
struct QueueItem {
    let track: Track
    let file: DriveFile?
}

enum RepeatMode: String {
    case off, all, one

    var next: RepeatMode {
        switch self {
        case .off: return .all
        case .all: return .one
        case .one: return .off
        }
    }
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
    /// When the sleep timer will stop playback (nil if off or set to the end of the song).
    private(set) var sleepEndDate: Date?
    private(set) var sleepAtEndOfSong = false
    var isSleepTimerActive: Bool { sleepEndDate != nil || sleepAtEndOfSong }
    var repeatMode: RepeatMode = .off
    /// The playlist most recently started from the Playlists screen or Home.
    private(set) var lastPlaylistID: UUID? = UserDefaults.standard.string(forKey: "sonora_last_playlist_id").flatMap(UUID.init)

    // Queue management
    private(set) var queue: [Track] = []
    private(set) var currentIndex: Int = -1

    /// Drive files for the current queue, by Drive file ID.
    private var driveFiles: [String: DriveFile] = [:]
    /// Queue order before shuffling, so shuffle can be switched off again.
    private var originalQueue: [Track] = []
    private var loadToken = UUID()
    private var consecutiveFailures = 0
    /// Set after restoring a Drive song that isn't downloaded yet: it loads (and seeks) on first play.
    private var pendingResume: TimeInterval?
    private var lastStateSave = Date.distantPast
    private var hasRestored = false
    private var lastRecordedID: UUID?
    private var sleepTask: Task<Void, Never>?
    /// Download behind the song that is currently streaming (not cached yet), if any.
    private var streamingDownload: DriveDownload?
    /// Streaming song has enough buffered that prefetching the next ones can't starve it.
    private var streamBufferReady = false
    /// True while the current song plays from the network (no equalizer until it has downloaded).
    var isStreaming: Bool { streamingDownload != nil }
    /// Seconds of buffer (ahead of the playhead) needed before prefetch starts while streaming.
    private let prefetchBufferSeconds: TimeInterval = 25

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
        persistQueue()
        startCurrent()
    }

    /// Play a playlist (or part of it) and remember it as the last played playlist.
    func playPlaylist(_ playlist: Playlist, items: [QueueItem], startIndex: Int = 0, shuffled: Bool = false) {
        lastPlaylistID = playlist.id
        UserDefaults.standard.set(playlist.id.uuidString, forKey: "sonora_last_playlist_id")
        play(items: items, startIndex: startIndex, shuffled: shuffled)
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

    func playNext() {
        guard !queue.isEmpty else { return }
        if currentIndex < queue.count - 1 {
            currentIndex += 1
        } else if repeatMode == .all {
            currentIndex = 0
        } else {
            return
        }
        startCurrent()
    }

    func playPrevious() {
        guard !queue.isEmpty else { return }
        // Like most players: past the first seconds, "previous" restarts the song.
        if !isLoadingTrack, currentTime > 3 || (currentIndex == 0 && repeatMode != .all) {
            seek(to: 0)
            return
        }
        currentIndex = currentIndex > 0 ? currentIndex - 1 : queue.count - 1
        startCurrent()
    }

    func togglePlayPause() {
        guard !isLoadingTrack else { return }
        if let resume = pendingResume {
            startCurrent(autoPlay: true, startAt: resume)
            return
        }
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
        currentIndex < queue.count - 1 || (repeatMode == .all && !queue.isEmpty)
    }

    var canPlayPrevious: Bool {
        currentIndex > 0 || currentTime > 3 || (repeatMode == .all && queue.count > 1)
    }

    // MARK: - Shuffle & repeat

    /// Turns shuffle on (randomizes what's still to come) or off (restores the original order).
    func setShuffle(_ on: Bool) {
        guard on != isShuffled else { return }
        isShuffled = on
        guard !queue.isEmpty, currentIndex >= 0, currentIndex < queue.count else {
            persistState()
            return
        }

        let current = queue[currentIndex]
        if on {
            let played = Array(queue[...currentIndex])
            let upcoming = Array(queue[(currentIndex + 1)...]).shuffled()
            queue = played + upcoming
        } else {
            queue = originalQueue
            currentIndex = queue.firstIndex { $0.id == current.id } ?? 0
        }
        queueChanged()
    }

    func cycleRepeatMode() {
        repeatMode = repeatMode.next
        persistState()
    }

    // MARK: - Sleep timer

    func startSleepTimer(minutes: Int) {
        cancelSleepTimer()
        let seconds = Double(minutes * 60)
        sleepEndDate = Date().addingTimeInterval(seconds)
        sleepTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled, let self else { return }
            await self.engine.fadeOutAndPause()
            self.sleepEndDate = nil
            self.sleepTask = nil
        }
    }

    /// Stops after the current song finishes instead of moving to the next one.
    func sleepAfterCurrentSong() {
        cancelSleepTimer()
        sleepAtEndOfSong = true
    }

    func cancelSleepTimer() {
        sleepTask?.cancel()
        sleepTask = nil
        sleepEndDate = nil
        sleepAtEndOfSong = false
    }

    // MARK: - Queue editing

    /// Songs after the current one.
    var upcoming: [Track] {
        guard currentIndex >= 0, currentIndex + 1 < queue.count else { return [] }
        return Array(queue[(currentIndex + 1)...])
    }

    /// Plays the song at this position in `upcoming`.
    func jump(toUpcoming offset: Int) {
        let target = currentIndex + 1 + offset
        guard queue.indices.contains(target) else { return }
        currentIndex = target
        startCurrent()
    }

    func removeUpcoming(at offsets: IndexSet) {
        let base = currentIndex + 1
        for index in offsets.sorted(by: >) {
            let position = base + index
            guard queue.indices.contains(position) else { continue }
            let removed = queue.remove(at: position)
            if let original = originalQueue.firstIndex(where: { $0.id == removed.id }) {
                originalQueue.remove(at: original)
            }
        }
        queueChanged()
    }

    func moveUpcoming(from source: IndexSet, to destination: Int) {
        var rest = upcoming
        rest.move(fromOffsets: source, toOffset: destination)
        queue = Array(queue[...currentIndex]) + rest
        queueChanged()
    }

    /// "Play Next": insert right after the current song.
    func queueNext(_ item: QueueItem) {
        insert(item, at: currentIndex + 1)
    }

    /// "Add to Queue": append at the end.
    func queueLast(_ item: QueueItem) {
        insert(item, at: queue.count)
    }

    private func insert(_ item: QueueItem, at index: Int) {
        guard !queue.isEmpty else {
            play(items: [item])
            return
        }
        if let file = item.file { driveFiles[file.id] = file }
        queue.insert(item.track, at: min(max(index, 0), queue.count))
        originalQueue.append(item.track)
        queueChanged()
    }

    private func queueChanged() {
        updateProtected()
        prefetchUpcoming()
        persistQueue()
    }

    // MARK: - Current track

    private func startCurrent(autoPlay: Bool = true, startAt: TimeInterval = 0) {
        let track = queue[currentIndex]
        currentTrack = track
        currentTime = startAt
        duration = track.duration
        pendingResume = nil
        streamingDownload = nil
        streamBufferReady = false
        updateProtected()
        persistState()

        guard let fileID = track.driveFileID else {
            let token = UUID()
            loadToken = token

            // First play of a song: measure loudness before starting (cached afterwards). Show the
            // loading spinner meanwhile instead of a paused-looking player.
            if let urlString = track.localFileURL, let url = URL(string: urlString),
               EqualizerSettings.shared.normalizationEnabled,
               LoudnessAnalyzer.cached(for: track.id) == nil {
                if autoPlay, engine.isPlaying { engine.pause() }
                isLoadingTrack = true
                Task { [weak self] in
                    await LoudnessAnalyzer.ensure(trackID: track.id, url: url)
                    guard let self, self.loadToken == token else { return }
                    self.isLoadingTrack = false
                    self.engine.load(track: track, autoPlay: autoPlay)
                    if startAt > 0 { self.engine.seek(to: startAt) }
                    if autoPlay { self.prefetchUpcoming() }
                }
                return
            }

            isLoadingTrack = false
            engine.load(track: track, autoPlay: autoPlay)
            if startAt > 0 { engine.seek(to: startAt) }
            if autoPlay { prefetchUpcoming() }
            return
        }

        guard let file = driveFiles[fileID] else {
            handleLoadFailure("Song is no longer in the queue.")
            return
        }

        // Not downloaded yet: play it from the network right away while it downloads.
        if !DriveCache.shared.isCached(fileID: file.id) {
            startStreaming(track: track, file: file, autoPlay: autoPlay, startAt: startAt)
            return
        }

        // Stop the previous song while this one loads.
        if autoPlay, engine.isPlaying { engine.pause() }
        isLoadingTrack = true
        let token = UUID()
        loadToken = token

        Task { [weak self] in
            do {
                let url = try await DriveCache.shared.localURL(for: file)
                await DriveMetadataStore.shared.ensure(fileID: file.id, at: url)
                await LoudnessAnalyzer.ensure(trackID: track.id, url: url)
                guard let self, self.loadToken == token else { return }
                DriveMetadataStore.shared.apply(to: track, fileID: file.id)
                track.localFileURL = url.absoluteString
                self.isLoadingTrack = false
                self.consecutiveFailures = 0
                debugLog("DEBUG PlayerViewModel: Drive song ready, loading \(track.title) autoPlay=\(autoPlay)")
                self.engine.load(track: track, autoPlay: autoPlay)
                if startAt > 0 { self.engine.seek(to: startAt) }
                // Only now start fetching the following songs, so they never slow down the current one.
                if autoPlay { self.prefetchUpcoming() }
                self.fetchArtworkInBackground(for: track, file: file)
            } catch {
                guard let self, self.loadToken == token else { return }
                self.handleLoadFailure(error.localizedDescription)
            }
        }
    }

    /// Skip a song that can't be loaded, but stop (and tell the user) after repeated failures,
    /// e.g. when offline, instead of racing through the whole queue.
    private func handleLoadFailure(_ message: String) {
        debugLog("DEBUG PlayerViewModel: failed to load track: \(message)")
        isLoadingTrack = false
        consecutiveFailures += 1
        if consecutiveFailures < 3, canPlayNext {
            playNext()
        } else {
            isPlaying = false
            playbackError = message
        }
    }

    /// Streams a song that isn't downloaded yet (no equalizer), while one download fills the cache.
    /// Once the file is complete the same song continues through the engine, with EQ.
    private func startStreaming(track: Track, file: DriveFile, autoPlay: Bool, startAt: TimeInterval) {
        let token = UUID()
        loadToken = token
        isLoadingTrack = true

        // The song being played gets the whole connection; other downloads resume later.
        DriveCache.shared.pauseDownloads(except: [file.id])
        let download = DriveCache.shared.download(for: file)
        streamingDownload = download
        streamBufferReady = false

        engine.onStreamReady = { [weak self] in
            guard let self, self.loadToken == token else { return }
            self.isLoadingTrack = false
            self.consecutiveFailures = 0
        }
        engine.onStreamFailed = { [weak self] message in
            guard let self, self.loadToken == token else { return }
            self.streamingDownload = nil
            self.handleLoadFailure(message)
        }
        engine.loadStream(track: track, loader: DriveStreamLoader(download: download), autoPlay: autoPlay, startAt: startAt)
        fetchArtworkInBackground(for: track, file: file)

        Task { [weak self] in
            do {
                let url = try await download.finished()
                await DriveMetadataStore.shared.ensure(fileID: file.id, at: url)
                // Measured before the switch so the volume doesn't jump when the engine takes over.
                await LoudnessAnalyzer.ensure(trackID: track.id, url: url)
                guard let self, self.loadToken == token else { return }
                DriveMetadataStore.shared.apply(to: track, fileID: file.id)
                track.localFileURL = url.absoluteString
                self.streamingDownload = nil
                self.engine.handoffToEngine(track: track)
                self.prefetchUpcoming()
            } catch {
                // If the stream can't continue either, the engine reports it via onStreamFailed.
                debugLog("DEBUG PlayerViewModel: download behind stream ended: \(error.localizedDescription)")
            }
        }
    }

    /// No cover in the file: look it up online without holding up playback.
    private func fetchArtworkInBackground(for track: Track, file: DriveFile) {
        guard track.artworkData == nil else { return }
        Task { [weak self] in
            guard await DriveMetadataStore.shared.ensureArtwork(fileID: file.id, fileName: file.name) else { return }
            track.artworkData = DriveMetadataStore.shared.artworkData(for: file.id)
            self?.engine.refreshNowPlayingInfo()
        }
    }

    /// Buffer ahead of the playhead for the streaming song, from the player and from how much has downloaded.
    private func streamBufferSeconds(of download: DriveDownload, duration: TimeInterval, currentTime: TimeInterval) -> TimeInterval {
        let total = download.totalBytes
        let viaBytes = (total > 0 && duration > 0)
            ? Double(download.downloadedBytes) / Double(total) * duration - currentTime
            : 0
        return max(engine.streamBufferedAhead, viaBytes, 0)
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
        guard queue.indices.contains(currentIndex) else { return }
        var protected = Set(upcomingDriveFiles().map(\.id))
        if let id = queue[currentIndex].driveFileID { protected.insert(id) }
        DriveCache.shared.protectedIDs = protected
    }

    private func prefetchUpcoming() {
        // While streaming, wait until the current song has a cushion, so prefetch can't make it stutter.
        if streamingDownload != nil, !streamBufferReady { return }
        DriveCache.shared.prefetch(upcomingDriveFiles())
    }

    // MARK: - Saving & restoring the session

    private func persistQueue() {
        let items = queue.map { track -> SavedQueueItem in
            if let id = track.driveFileID, let file = driveFiles[id] {
                return SavedQueueItem(trackID: nil, drive: SavedDriveFile(file))
            }
            return SavedQueueItem(trackID: track.id, drive: nil)
        }
        PlaybackSessionStore.save(queue: SavedQueue(items: items, originalOrder: originalQueue.map(\.id)))
        persistState()
    }

    private func persistState() {
        lastStateSave = Date()
        PlaybackSessionStore.save(state: SavedPlaybackState(
            currentTrackID: currentTrack?.id,
            currentIndex: currentIndex,
            time: pendingResume ?? currentTime,
            isShuffled: isShuffled,
            repeatMode: repeatMode.rawValue
        ))
    }

    /// Call when the app goes to the background.
    func saveSession() {
        persistState()
    }

    /// Rebuilds the queue from the last session, paused at the saved position.
    func restoreSession(context: ModelContext) {
        guard !hasRestored else { return }
        hasRestored = true
        guard queue.isEmpty,
              let saved = PlaybackSessionStore.loadQueue(),
              let state = PlaybackSessionStore.loadState() else { return }

        let localTracks = (try? context.fetch(FetchDescriptor<Track>())) ?? []
        let localByID = Dictionary(localTracks.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })

        var restored: [Track] = []
        var files: [String: DriveFile] = [:]
        for item in saved.items {
            if let id = item.trackID {
                if let track = localByID[id] { restored.append(track) }
            } else if let drive = item.drive {
                let file = drive.file
                files[file.id] = file
                restored.append(.driveTrack(from: file))
            }
        }
        guard !restored.isEmpty else { return }

        let byID = Dictionary(restored.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let original = saved.originalOrder.compactMap { byID[$0] }

        driveFiles = files
        queue = restored
        originalQueue = original.count == restored.count ? original : restored
        isShuffled = state.isShuffled
        repeatMode = RepeatMode(rawValue: state.repeatMode) ?? .off
        currentIndex = restored.firstIndex { $0.id == state.currentTrackID }
            ?? min(max(state.currentIndex, 0), restored.count - 1)

        let track = queue[currentIndex]
        let isReady = track.driveFileID.map { DriveCache.shared.isCached(fileID: $0) } ?? true
        if isReady {
            startCurrent(autoPlay: false, startAt: state.time)
        } else {
            // Not downloaded: show it in the mini player and fetch it only when the user presses play.
            currentTrack = track
            currentTime = state.time
            duration = track.duration
            pendingResume = state.time
            updateProtected()
        }
    }

    // MARK: - PlaybackEngineDelegate

    func playbackEngineStateDidChange(isPlaying: Bool) {
        self.isPlaying = isPlaying
        // Count a song as "played" once it actually starts playing.
        if isPlaying, let track = currentTrack, track.id != lastRecordedID {
            lastRecordedID = track.id
            PlayHistoryStore.shared.record(track: track, file: track.driveFileID.flatMap { driveFiles[$0] })
        }
        persistState()
    }

    func playbackEngineTimeDidChange(currentTime: TimeInterval, duration: TimeInterval) {
        self.currentTime = currentTime
        self.duration = duration
        if !streamBufferReady, let download = streamingDownload,
           streamBufferSeconds(of: download, duration: duration, currentTime: currentTime) >= prefetchBufferSeconds {
            streamBufferReady = true
            prefetchUpcoming()
        }
        if Date().timeIntervalSince(lastStateSave) > 5 { persistState() }
    }

    func playbackEngineTrackDidFinish() {
        if sleepAtEndOfSong {
            sleepAtEndOfSong = false
            isPlaying = false
            return
        }
        switch repeatMode {
        case .one:
            engine.seek(to: 0)
            engine.play()
        case .off, .all:
            if currentIndex < queue.count - 1 || (repeatMode == .all && !queue.isEmpty) {
                playNext()
            } else {
                isPlaying = false
            }
        }
    }
}
