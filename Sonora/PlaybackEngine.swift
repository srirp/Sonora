import Foundation
import AVFoundation
import MediaPlayer
import UIKit

/// Delegate protocol for PlaybackEngine state changes
protocol PlaybackEngineDelegate: AnyObject {
    func playbackEngineStateDidChange(isPlaying: Bool)
    func playbackEngineTimeDidChange(currentTime: TimeInterval, duration: TimeInterval)
    func playbackEngineTrackDidFinish()
}

@MainActor
final class PlaybackEngine {
    private var player: AVPlayer?
    private var timeObserverToken: Any?
    private var readinessContinuation: CheckedContinuation<Void, Error>?
    /// Real duration from the player item; Track.duration is 0 for cloud tracks.
    private var itemDuration: TimeInterval = 0
    private var readinessTimeoutTask: Task<Void, Never>?
    private var statusObservation: NSKeyValueObservation?
    private var playerItem: AVPlayerItem?

    weak var delegate: PlaybackEngineDelegate?

    /// Wired by the view model so steering-wheel / CarPlay / lock-screen skip buttons work.
    var onNextTrack: (() -> Void)?
    var onPreviousTrack: (() -> Void)?

    private(set) var currentTrack: Track?
    private(set) var isPlaying: Bool = false {
        didSet {
            delegate?.playbackEngineStateDidChange(isPlaying: isPlaying)
            updateNowPlayingInfo()
        }
    }

    init() {
        AudioSessionManager.shared.configureAudioSession()
        setupRemoteCommandCenter()
        observeAudioSession()
    }

    func load(track: Track, autoPlay: Bool = true) {
        currentTrack = track

        guard let urlString = track.localFileURL ?? track.cloudURL,
              let url = URL(string: urlString) else {
            print("DEBUG PlaybackEngine: Invalid track URL")
            isPlaying = false
            return
        }

        print("DEBUG PlaybackEngine: Loading track \(track.title)")
        print("DEBUG PlaybackEngine: URL: \(url)")
        print("DEBUG PlaybackEngine: URL scheme: \(url.scheme ?? "nil"), host: \(url.host ?? "nil")")

        // For file:// URLs, verify the file exists and is readable
        if url.scheme == "file" {
            let filePath = url.path
            print("DEBUG PlaybackEngine: File exists: \(FileManager.default.fileExists(atPath: filePath))")
            if let attrs = try? FileManager.default.attributesOfItem(atPath: filePath) {
                print("DEBUG PlaybackEngine: File size: \(attrs[.size] ?? "unknown") bytes")
            }
        }

        // Check if file exists before creating player item (for local files)
        // For file:// URLs, always check existence
        // For other URLs (network), we rely on AVPlayer to handle errors
        if url.scheme == "file" {
            let filePath = url.path
            guard FileManager.default.fileExists(atPath: filePath) else {
                print("DEBUG PlaybackEngine: ERROR - File does not exist at \(filePath)")
                let fileError = NSError(domain: "PlaybackError", code: 1001, userInfo: [NSLocalizedDescriptionKey: "File does not exist at path \(filePath)"])
                print("DEBUG PlaybackEngine: \(fileError.localizedDescription)")
                cleanupObservers()
                player?.pause()
                isPlaying = false
                return
            }
        }

        cleanupObservers()

        itemDuration = track.duration
        let newItem = AVPlayerItem(url: url)
        self.playerItem = newItem
        // Highest-quality time-stretch algorithm (only matters if rate != 1.0, but costs nothing).
        newItem.audioTimePitchAlgorithm = .spectral
        self.player = AVPlayer(playerItem: newItem)

        // Set up status observation on the player item
        self.statusObservation = newItem.observe(\.status) { [weak self] item, _ in
            MainActor.assumeIsolated {
            guard let self = self else { return }
            print("DEBUG PlaybackEngine: Player item status changed to: \(item.status.rawValue)")
            switch item.status {
            case .readyToPlay:
                print("DEBUG PlaybackEngine: Player item is ready to play")
                let duration = item.duration.seconds
                if !duration.isNaN {
                    print("DEBUG PlaybackEngine: Player item duration: \(duration)s")
                    self.itemDuration = duration
                    self.updateNowPlayingInfo()
                    self.delegate?.playbackEngineTimeDidChange(currentTime: 0, duration: duration)
                } else {
                    print("DEBUG PlaybackEngine: Duration is NaN")
                }
                self.finishReadiness(.success(()))
            case .failed:
                print("DEBUG PlaybackEngine: Player item failed!")
                if let error = item.error {
                    print("DEBUG PlaybackEngine: Player item error: \(error)")
                    print("DEBUG PlaybackEngine: Error: \(error.localizedDescription)")
                }
                self.finishReadiness(.failure(item.error ?? PlaybackError.unknown))
            case .unknown:
                print("DEBUG PlaybackEngine: Player item status is unknown")
            @unknown default:
                print("DEBUG PlaybackEngine: Unknown player item status")
            }
            }
        }

        // Add notification observers for end-of-playback tracking
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(itemDidPlayToEnd),
            name: .AVPlayerItemDidPlayToEndTime,
            object: newItem
        )

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(itemFailed(_:)),
            name: .AVPlayerItemFailedToPlayToEndTime,
            object: newItem
        )

        setupTimeObserver()

        if autoPlay {
            print("DEBUG PlaybackEngine: Calling play() after ready check")
            // Wait for player to be ready before playing
            // Since this class is @MainActor, we can safely call waitForReady
            Task {
                do {
                    try await waitForReady()
                    play()
                } catch {
                    print("DEBUG PlaybackEngine: Failed to load player: \(error)")
                    // A cancelled wait means a newer load replaced this one; don't touch state.
                    if (error as? PlaybackError) != .invalidPlayer {
                        self.isPlaying = false
                    }
                }
            }
        }
    }

    /// Wait for the player item to become ready to play
    private func waitForReady() async throws {
        guard let player = player,
              let playerItem = player.currentItem else {
            throw PlaybackError.invalidPlayer
        }

        print("DEBUG PlaybackEngine: Waiting for player to be ready...")

        // Status is checked inside the continuation block, right after storing it,
        // so a KVO callback can't fire in between and find no continuation.
        return try await withCheckedThrowingContinuation { continuation in
            self.readinessContinuation = continuation

            if playerItem.status == .readyToPlay {
                self.finishReadiness(.success(()))
                return
            }
            if playerItem.status == .failed {
                self.finishReadiness(.failure(playerItem.error ?? PlaybackError.unknown))
                return
            }

            self.readinessTimeoutTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(15))
                guard !Task.isCancelled else { return }
                print("DEBUG PlaybackEngine: waitForReady timed out")
                self?.finishReadiness(.failure(PlaybackError.timeout))
            }
        }
    }

    /// Resolves the pending readiness continuation exactly once and stops its timeout.
    private func finishReadiness(_ result: Result<Void, Error>) {
        readinessTimeoutTask?.cancel()
        readinessTimeoutTask = nil
        guard let continuation = readinessContinuation else { return }
        readinessContinuation = nil
        continuation.resume(with: result)
    }

    enum PlaybackError: LocalizedError, Equatable {
        case invalidPlayer
        case timeout
        case unknown

        var errorDescription: String? {
            switch self {
            case .invalidPlayer: return "Player is not properly initialized"
            case .timeout: return "Playback timed out while waiting for media to load"
            case .unknown: return "Unknown playback error"
            }
        }
    }

    func play() {
        print("DEBUG PlaybackEngine: play() called, current playerItem: \(player?.currentItem != nil)")
        player?.play()
        isPlaying = true
        print("DEBUG PlaybackEngine: isPlaying set to true")
    }

    func pause() {
        print("DEBUG PlaybackEngine: pause() called")
        player?.pause()
        isPlaying = false
    }

    func seek(to time: TimeInterval) {
        let cmTime = CMTime(seconds: time, preferredTimescale: 600)
        player?.seek(to: cmTime) { [weak self] _ in
            Task { @MainActor in self?.updateNowPlayingInfo() }
        }
        print("DEBUG PlaybackEngine: seeking to \(time)s")
    }

    private func setupTimeObserver() {
        let interval = CMTime(seconds: 0.5, preferredTimescale: 600)
        timeObserverToken = player?.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            guard let self = self, let currentItem = self.player?.currentItem else { return }
            let duration = currentItem.duration.seconds
            if !duration.isNaN {
                self.itemDuration = duration
                self.delegate?.playbackEngineTimeDidChange(currentTime: time.seconds, duration: duration)
            }
        }
    }

    @objc private func itemDidPlayToEnd() {
        print("DEBUG PlaybackEngine: itemDidPlayToEnd()")
        isPlaying = false
        delegate?.playbackEngineTrackDidFinish()
    }

    @objc private func itemFailed(_ notification: Notification) {
        if let item = notification.object as? AVPlayerItem {
            let error = item.error ?? NSError(domain: "PlaybackError", code: -1, userInfo: [NSLocalizedDescriptionKey: "Unknown playback failure"])
            print("DEBUG PlaybackEngine: item failed to play: \(error.localizedDescription)")
            isPlaying = false
        }
    }

    // MARK: - Cleanup

    private func cleanupObservers() {
        // Invalidate KVO observation first
        statusObservation?.invalidate()
        statusObservation = nil

        // Remove time observer from player
        if let token = timeObserverToken {
            player?.removeTimeObserver(token)
            timeObserverToken = nil
        }

        // Remove notification observers
        NotificationCenter.default.removeObserver(self, name: .AVPlayerItemDidPlayToEndTime, object: playerItem)
        NotificationCenter.default.removeObserver(self, name: .AVPlayerItemFailedToPlayToEndTime, object: playerItem)

        // Cancel any pending readiness wait
        finishReadiness(.failure(PlaybackError.invalidPlayer))
    }

    deinit {
        // NotificationCenter removes selector-based observers automatically on dealloc
        // (iOS 9+), and statusObservation/timeObserverToken are released with `player`,
        // which this engine owns. So no MainActor-isolated cleanup is needed here.
        NotificationCenter.default.removeObserver(self)
    }

    // Lock-screen & Control Center Integration
    private func setupRemoteCommandCenter() {
        let commandCenter = MPRemoteCommandCenter.shared()

        commandCenter.playCommand.addTarget { [weak self] _ in
            self?.play()
            return .success
        }

        commandCenter.pauseCommand.addTarget { [weak self] _ in
            self?.pause()
            return .success
        }

        commandCenter.togglePlayPauseCommand.addTarget { [weak self] _ in
            guard let self = self else { return .commandFailed }
            if self.isPlaying { self.pause() } else { self.play() }
            return .success
        }

        commandCenter.nextTrackCommand.addTarget { [weak self] _ in
            guard let self, let onNext = self.onNextTrack else { return .noActionableNowPlayingItem }
            onNext()
            return .success
        }

        commandCenter.previousTrackCommand.addTarget { [weak self] _ in
            guard let self, let onPrevious = self.onPreviousTrack else { return .noActionableNowPlayingItem }
            onPrevious()
            return .success
        }

        commandCenter.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            self?.seek(to: event.positionTime)
            return .success
        }
    }

    // MARK: - Interruptions & route changes (phone calls, Siri, car/Bluetooth disconnects)

    private func observeAudioSession() {
        let center = NotificationCenter.default

        center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            guard let info = note.userInfo,
                  let raw = info[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
            let optionsRaw = info[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            MainActor.assumeIsolated {
                guard let self else { return }
                switch type {
                case .began:
                    self.pause()
                case .ended:
                    if AVAudioSession.InterruptionOptions(rawValue: optionsRaw).contains(.shouldResume) {
                        try? AVAudioSession.sharedInstance().setActive(true)
                        self.play()
                    }
                @unknown default:
                    break
                }
            }
        }

        center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] note in
            guard let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                  AVAudioSession.RouteChangeReason(rawValue: raw) == .oldDeviceUnavailable else { return }
            // Headphones unplugged / car or Bluetooth disconnected: pause instead of blasting the speaker.
            MainActor.assumeIsolated { self?.pause() }
        }
    }

    private func updateNowPlayingInfo() {
        guard let track = currentTrack else {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            return
        }

        var nowPlayingInfo = [String: Any]()
        nowPlayingInfo[MPMediaItemPropertyTitle] = track.title
        nowPlayingInfo[MPMediaItemPropertyArtist] = track.artist
        nowPlayingInfo[MPMediaItemPropertyAlbumTitle] = track.album
        nowPlayingInfo[MPMediaItemPropertyPlaybackDuration] = itemDuration
        nowPlayingInfo[MPNowPlayingInfoPropertyElapsedPlaybackTime] = player?.currentTime().seconds ?? 0
        nowPlayingInfo[MPNowPlayingInfoPropertyPlaybackRate] = isPlaying ? 1.0 : 0.0

        if let data = track.artworkData, let image = UIImage(data: data) {
            nowPlayingInfo[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
        }

        MPNowPlayingInfoCenter.default().nowPlayingInfo = nowPlayingInfo
    }
}