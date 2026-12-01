import Foundation
import AVFoundation

final class AudioSessionManager {
    static let shared = AudioSessionManager()

    private init() {}

    func configureAudioSession() {
        do {
            let session = AVAudioSession.sharedInstance()
            // Use .playback category with options for better background streaming support
            // .mixWithOthers allows audio to mix with other apps
            // .allowBluetoothA2DP supports Bluetooth streaming
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers, .allowBluetoothA2DP])
            try session.setActive(true)
            print("DEBUG AudioSessionManager: Audio session configured successfully")
            print("DEBUG AudioSessionManager: Category: \(session.category.rawValue), Mode: \(session.mode.rawValue)")
        } catch {
            print("DEBUG AudioSessionManager: Failed to configure AVAudioSession: \(error.localizedDescription)")
        }
    }
}
