import Foundation
import AVFoundation

final class AudioSessionManager {
    static let shared = AudioSessionManager()

    private init() {}

    func configureAudioSession() {
        do {
            let session = AVAudioSession.sharedInstance()
            // .playback with no options: the app becomes the Now Playing app (lock-screen controls),
            // and Bluetooth A2DP output works by default for this category.
            try session.setCategory(.playback, mode: .default, options: [])
            // Prefer 48 kHz (CarPlay/Bluetooth/most DACs run at 44.1/48 kHz natively), avoiding extra resampling.
            // The system picks the closest rate the current route supports.
            try? session.setPreferredSampleRate(48_000)
            try session.setActive(true)
            print("DEBUG AudioSessionManager: Audio session configured successfully")
            print("DEBUG AudioSessionManager: Category: \(session.category.rawValue), Mode: \(session.mode.rawValue)")
        } catch {
            print("DEBUG AudioSessionManager: Failed to configure AVAudioSession: \(error.localizedDescription)")
        }
    }
}
