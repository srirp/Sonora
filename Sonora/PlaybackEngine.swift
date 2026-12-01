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

/// Plays local audio files through AVAudioEngine so an equalizer can sit in the signal path:
/// playerNode -> EQ -> mainMixer -> output.
@MainActor
final class PlaybackEngine {
    private let engine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()
    private let eqUnit = AVAudioUnitEQ(numberOfBands: EqualizerSettings.eqUnitBandCount)

    private var audioFile: AVAudioFile?
    private var sampleRate: Double = 44_100
    private var totalFrames: AVAudioFramePosition = 0
    /// File frame at which the currently scheduled segment starts (changes on seek).
    private var startFrame: AVAudioFramePosition = 0
    private var pausedTime: TimeInterval = 0
    private var lastKnownTime: TimeInterval = 0
    /// Bumped whenever scheduled audio is replaced, so stale completion callbacks are ignored.
    private var generation = 0
    private var timer: Timer?
    private(set) var duration: TimeInterval = 0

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

    enum PlaybackError: LocalizedError, Equatable {
        case unsupportedURL
        case unknown

        var errorDescription: String? {
            switch self {
            case .unsupportedURL: return "Only local audio files can be played"
            case .unknown: return "Unknown playback error"
            }
        }
    }

    init() {
        AudioSessionManager.shared.configureAudioSession()

        engine.attach(playerNode)
        engine.attach(eqUnit)
        configureEQBands()

        setupRemoteCommandCenter()
        observeAudioSession()

        // Notification (not a single callback) because SwiftUI may construct throwaway
        // PlayerViewModel/PlaybackEngine instances; a single callback would point at the wrong one.
        NotificationCenter.default.addObserver(forName: EqualizerSettings.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyEQ() }
        }
        applyEQ()
    }

    // MARK: - Loading

    func load(track: Track, autoPlay: Bool = true) {
        currentTrack = track

        generation += 1
        playerNode.stop()
        stopTimer()

        guard let urlString = track.localFileURL ?? track.cloudURL,
              let url = URL(string: urlString), url.scheme == "file" else {
            print("DEBUG PlaybackEngine: \(PlaybackError.unsupportedURL.localizedDescription)")
            audioFile = nil
            isPlaying = false
            return
        }

        guard FileManager.default.fileExists(atPath: url.path) else {
            print("DEBUG PlaybackEngine: File does not exist at \(url.path)")
            audioFile = nil
            isPlaying = false
            return
        }

        do {
            let file = try AVAudioFile(forReading: url)
            audioFile = file
            sampleRate = file.processingFormat.sampleRate
            totalFrames = file.length
            duration = Double(totalFrames) / sampleRate
            startFrame = 0
            pausedTime = 0
            lastKnownTime = 0

            connectGraph(format: file.processingFormat)
            applyEQ()
            scheduleFrom(frame: 0)
            delegate?.playbackEngineTimeDidChange(currentTime: 0, duration: duration)

            if autoPlay {
                play()
            } else {
                isPlaying = false
            }
        } catch {
            print("DEBUG PlaybackEngine: Failed to open audio file: \(error)")
            audioFile = nil
            isPlaying = false
        }
    }

    // MARK: - Transport

    func play() {
        guard audioFile != nil else { return }
        try? AVAudioSession.sharedInstance().setActive(true)
        applyEQ()

        do {
            if !engine.isRunning {
                // Engine was stopped (interruption / route change): its queue is gone, so reschedule.
                try engine.start()
                scheduleFrom(frame: AVAudioFramePosition(pausedTime * sampleRate))
            }
        } catch {
            print("DEBUG PlaybackEngine: Failed to start engine: \(error)")
            isPlaying = false
            return
        }

        playerNode.play()
        isPlaying = true
        startTimer()
    }

    func pause() {
        pausedTime = engine.isRunning ? currentTime : lastKnownTime
        playerNode.pause()
        stopTimer()
        isPlaying = false
    }

    func seek(to time: TimeInterval) {
        guard audioFile != nil else { return }
        let wasPlaying = isPlaying
        let target = min(max(time, 0), duration)
        pausedTime = target
        lastKnownTime = target
        scheduleFrom(frame: AVAudioFramePosition(target * sampleRate))
        if wasPlaying && engine.isRunning { playerNode.play() }
        publishTime()
        updateNowPlayingInfo()
    }

    /// Current position in seconds.
    var currentTime: TimeInterval {
        guard isPlaying,
              let nodeTime = playerNode.lastRenderTime,
              let playerTime = playerNode.playerTime(forNodeTime: nodeTime) else {
            return pausedTime
        }
        let seconds = (Double(startFrame) + Double(playerTime.sampleTime)) / playerTime.sampleRate
        return min(max(seconds, 0), duration)
    }

    // MARK: - Graph & scheduling

    private func connectGraph(format: AVAudioFormat) {
        playerNode.stop()
        engine.disconnectNodeOutput(playerNode)
        engine.disconnectNodeOutput(eqUnit)
        engine.connect(playerNode, to: eqUnit, format: format)
        engine.connect(eqUnit, to: engine.mainMixerNode, format: format)
        engine.prepare()
    }

    private func scheduleFrom(frame: AVAudioFramePosition) {
        guard let file = audioFile else { return }
        let start = min(max(frame, 0), totalFrames)
        startFrame = start

        generation += 1
        let gen = generation
        playerNode.stop()

        let remaining = totalFrames - start
        guard remaining > 0 else {
            segmentFinished(generation: gen)
            return
        }

        playerNode.scheduleSegment(
            file,
            startingFrame: start,
            frameCount: AVAudioFrameCount(remaining),
            at: nil,
            completionCallbackType: .dataPlayedBack
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.segmentFinished(generation: gen)
            }
        }
    }

    private func segmentFinished(generation gen: Int) {
        guard gen == generation else { return }
        print("DEBUG PlaybackEngine: track finished")
        stopTimer()
        pausedTime = duration
        lastKnownTime = duration
        isPlaying = false
        delegate?.playbackEngineTrackDidFinish()
    }

    // MARK: - Timer

    private func startTimer() {
        stopTimer()
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.publishTime() }
        }
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    private func publishTime() {
        let time = currentTime
        lastKnownTime = time
        delegate?.playbackEngineTimeDidChange(currentTime: time, duration: duration)
    }

    // MARK: - Equalizer

    private func configureEQBands() {
        for i in 0..<EqualizerSettings.bandCount {
            let band = eqUnit.bands[i]
            band.filterType = .parametric
            band.frequency = EqualizerSettings.frequencies[i]
            band.bandwidth = 1.0 // octaves
            band.bypass = false
        }

        let bass = eqUnit.bands[EqualizerSettings.bandCount]
        bass.filterType = .lowShelf
        bass.frequency = EqualizerSettings.bassShelfFrequency
        bass.bypass = false

        let treble = eqUnit.bands[EqualizerSettings.bandCount + 1]
        treble.filterType = .highShelf
        treble.frequency = EqualizerSettings.trebleShelfFrequency
        treble.bypass = false
    }

    /// Pushes the current EqualizerSettings into the EQ unit.
    func applyEQ() {
        let settings = EqualizerSettings.shared
        eqUnit.bypass = !settings.isEnabled

        for i in 0..<EqualizerSettings.bandCount {
            eqUnit.bands[i].gain = settings.bandGains[i]
        }
        eqUnit.bands[EqualizerSettings.bandCount].gain = settings.bass
        eqUnit.bands[EqualizerSettings.bandCount + 1].gain = settings.treble
        eqUnit.globalGain = settings.effectiveGlobalGain
    }

    // MARK: - Interruptions, route & configuration changes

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

        // The engine stops itself when the output format changes (e.g. connecting to a car).
        center.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleConfigurationChange() }
        }
    }

    private func handleConfigurationChange() {
        guard let file = audioFile else { return }
        let wasPlaying = isPlaying
        let resumeTime = lastKnownTime
        pausedTime = resumeTime

        connectGraph(format: file.processingFormat)
        applyEQ()
        scheduleFrom(frame: AVAudioFramePosition(resumeTime * sampleRate))

        if wasPlaying {
            do {
                try engine.start()
                playerNode.play()
            } catch {
                print("DEBUG PlaybackEngine: Failed to restart engine: \(error)")
                stopTimer()
                isPlaying = false
            }
        }
    }

    // MARK: - Lock-screen & Control Center integration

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

    private func updateNowPlayingInfo() {
        guard let track = currentTrack else {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            return
        }

        var nowPlayingInfo = [String: Any]()
        nowPlayingInfo[MPMediaItemPropertyTitle] = track.title
        nowPlayingInfo[MPMediaItemPropertyArtist] = track.artist
        nowPlayingInfo[MPMediaItemPropertyAlbumTitle] = track.album
        nowPlayingInfo[MPMediaItemPropertyPlaybackDuration] = duration
        nowPlayingInfo[MPNowPlayingInfoPropertyElapsedPlaybackTime] = currentTime
        nowPlayingInfo[MPNowPlayingInfoPropertyPlaybackRate] = isPlaying ? 1.0 : 0.0

        if let data = track.artworkData, let image = UIImage(data: data) {
            nowPlayingInfo[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
        }

        MPNowPlayingInfoCenter.default().nowPlayingInfo = nowPlayingInfo
    }
}
