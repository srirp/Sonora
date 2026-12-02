import Foundation
import AVFoundation
import AudioToolbox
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

    /// Apple's peak limiter: catches peaks from EQ boosts / normalization gain so they don't clip.
    private let limiter = AVAudioUnitEffect(audioComponentDescription: AudioComponentDescription(
        componentType: kAudioUnitType_Effect,
        componentSubType: kAudioUnitSubType_PeakLimiter,
        componentManufacturer: kAudioUnitManufacturer_Apple,
        componentFlags: 0,
        componentFlagsMask: 0
    ))

    private var audioFile: AVAudioFile?
    private var currentURL: URL?
    private var loudness: Loudness?
    /// Identifies the current load so late analysis results for an old track are ignored.
    private var loadToken = 0
    private var analyzingToken = -1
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
        engine.attach(limiter)
        configureLimiter()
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
        loadToken += 1
        let token = loadToken
        loudness = nil
        currentURL = nil

        generation += 1
        playerNode.stop()
        stopTimer()

        guard let urlString = track.localFileURL ?? track.cloudURL,
              let url = URL(string: urlString), url.scheme == "file" else {
            debugLog("DEBUG PlaybackEngine: \(PlaybackError.unsupportedURL.localizedDescription)")
            audioFile = nil
            isPlaying = false
            return
        }

        guard FileManager.default.fileExists(atPath: url.path) else {
            debugLog("DEBUG PlaybackEngine: File does not exist at \(url.path)")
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
            currentURL = url
            scheduleFrom(frame: 0)
            delegate?.playbackEngineTimeDidChange(currentTime: 0, duration: duration)

            if EqualizerSettings.shared.normalizationEnabled {
                if let cached = LoudnessAnalyzer.cached(for: track.id) {
                    loudness = cached
                } else {
                    // Measure before starting so the level doesn't jump mid-song (first play only; result is cached).
                    isPlaying = false
                    analyzingToken = token
                    Task { [weak self] in
                        let result = await Task.detached(priority: .userInitiated) {
                            LoudnessAnalyzer.analyze(url: url)
                        }.value
                        guard let self, self.loadToken == token else { return }
                        self.analyzingToken = -1
                        if let result {
                            self.loudness = result
                            LoudnessAnalyzer.store(result, for: track.id)
                        }
                        self.applyEQ()
                        if autoPlay { self.play() }
                    }
                    applyEQ()
                    return
                }
            }

            applyEQ()
            if autoPlay {
                play()
            } else {
                isPlaying = false
            }
        } catch {
            debugLog("DEBUG PlaybackEngine: Failed to open audio file: \(error)")
            audioFile = nil
            isPlaying = false
        }
    }

    // MARK: - Transport

    func play() {
        guard audioFile != nil else { return }
        try? AVAudioSession.sharedInstance().setActive(true)
        applyEQ()

        if !engine.isRunning {
            // Engine was stopped (interruption / route change): its queue is gone, so reschedule.
            var started = false
            for attempt in 1...2 {
                do {
                    try engine.start()
                    started = true
                    break
                } catch {
                    debugLog("DEBUG PlaybackEngine: engine.start() failed (attempt \(attempt)): \(error)")
                    try? AVAudioSession.sharedInstance().setActive(true)
                    engine.prepare()
                }
            }
            guard started else {
                isPlaying = false
                return
            }
            scheduleFrom(frame: AVAudioFramePosition(pausedTime * sampleRate))
        }
        debugLog("DEBUG PlaybackEngine: play() track=\(currentTrack?.title ?? "nil") running=\(engine.isRunning) start=\(pausedTime)")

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

    /// Gently lowers the volume to silence, then pauses (used by the sleep timer).
    func fadeOutAndPause(duration: TimeInterval = 6) async {
        let mixer = engine.mainMixerNode
        let startVolume = mixer.outputVolume
        let steps = 30
        for step in 1...steps {
            try? await Task.sleep(for: .seconds(duration / Double(steps)))
            if Task.isCancelled {
                mixer.outputVolume = startVolume
                return
            }
            mixer.outputVolume = startVolume * Float(1 - Double(step) / Double(steps))
        }
        pause()
        mixer.outputVolume = startVolume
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
        engine.disconnectNodeOutput(limiter)
        engine.connect(playerNode, to: eqUnit, format: format)
        engine.connect(eqUnit, to: limiter, format: format)
        engine.connect(limiter, to: engine.mainMixerNode, format: format)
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
        debugLog("DEBUG PlaybackEngine: track finished")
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

    private func configureLimiter() {
        let unit = limiter.audioUnit
        AudioUnitSetParameter(unit, AudioUnitParameterID(kLimiterParam_AttackTime), kAudioUnitScope_Global, 0, 0.003, 0)
        AudioUnitSetParameter(unit, AudioUnitParameterID(kLimiterParam_DecayTime), kAudioUnitScope_Global, 0, 0.05, 0)
        AudioUnitSetParameter(unit, AudioUnitParameterID(kLimiterParam_PreGain), kAudioUnitScope_Global, 0, 0, 0)
    }

    /// Pushes the current EqualizerSettings (EQ, normalization gain, limiter) into the audio units.
    func applyEQ() {
        let settings = EqualizerSettings.shared

        // The EQ unit is never bypassed: with the EQ off its bands are flattened, but
        // its output gain still carries the normalization gain.
        eqUnit.bypass = false
        for i in 0..<EqualizerSettings.bandCount {
            eqUnit.bands[i].gain = settings.isEnabled ? settings.bandGains[i] : 0
        }
        eqUnit.bands[EqualizerSettings.bandCount].gain = settings.isEnabled ? settings.bass : 0
        eqUnit.bands[EqualizerSettings.bandCount + 1].gain = settings.isEnabled ? settings.treble : 0

        var gain: Float = settings.isEnabled ? settings.effectiveGlobalGain : 0
        if settings.normalizationEnabled, let loudness {
            gain += LoudnessAnalyzer.gainDB(for: loudness, allowOver: settings.limiterEnabled ? 2 : 0)
        }
        eqUnit.globalGain = min(24, max(-96, gain))

        limiter.bypass = !settings.limiterEnabled

        // Normalization switched on mid-track: measure the current track now.
        if settings.normalizationEnabled, loudness == nil, analyzingToken != loadToken,
           let track = currentTrack, let url = currentURL {
            let token = loadToken
            analyzingToken = token
            Task { [weak self] in
                let result = await Task.detached(priority: .userInitiated) {
                    LoudnessAnalyzer.analyze(url: url)
                }.value
                guard let self, self.loadToken == token else { return }
                self.analyzingToken = -1
                if let result {
                    self.loudness = result
                    LoudnessAnalyzer.store(result, for: track.id)
                    self.applyEQ()
                }
            }
        }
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
                debugLog("DEBUG PlaybackEngine: Failed to restart engine: \(error)")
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

    /// Re-publishes lock-screen info, e.g. after a cover arrives late.
    func refreshNowPlayingInfo() { updateNowPlayingInfo() }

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
