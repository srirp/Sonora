import Foundation
import Observation

/// User-adjustable equalizer state, persisted in UserDefaults.
/// 10 parametric bands + a bass shelf + a treble shelf + preamp.
@MainActor
@Observable
final class EqualizerSettings {
    static let shared = EqualizerSettings()

    static let frequencies: [Float] = [32, 64, 125, 250, 500, 1_000, 2_000, 4_000, 8_000, 16_000]
    static let bandCount = 10
    /// 10 parametric bands + low shelf + high shelf
    static let eqUnitBandCount = 12
    static let bassShelfFrequency: Float = 100
    static let trebleShelfFrequency: Float = 10_000
    static let gainRange: ClosedRange<Float> = -12...12

    struct Preset: Identifiable {
        var id: String { name }
        let name: String
        let gains: [Float]
    }

    static let customPresetName = "Custom"

    static let presets: [Preset] = [
        Preset(name: "Flat",         gains: [0, 0, 0, 0, 0, 0, 0, 0, 0, 0]),
        Preset(name: "Car",          gains: [4, 3, 1, 0, -1, -1, 0, 2, 3, 4]),
        Preset(name: "Bass Boost",   gains: [6, 5, 4, 2, 0, 0, 0, 0, 0, 0]),
        Preset(name: "Treble Boost", gains: [0, 0, 0, 0, 0, 1, 2, 4, 5, 6]),
        Preset(name: "Vocal",        gains: [-2, -2, -1, 1, 3, 3, 2, 1, 0, -1]),
        Preset(name: "Rock",         gains: [5, 4, 2, 0, -1, -1, 1, 3, 4, 5]),
        Preset(name: "Pop",          gains: [-1, 1, 3, 4, 3, 0, -1, -1, 1, 2]),
        Preset(name: "Jazz",         gains: [3, 2, 1, 2, -1, -1, 0, 1, 2, 3]),
        Preset(name: "Classical",    gains: [4, 3, 2, 1, -1, -1, 0, 2, 3, 4]),
        Preset(name: "Loudness",     gains: [6, 4, 1, 0, -1, 0, -0.5, 1, 4, 5]),
    ]

    var isEnabled: Bool
    var presetName: String
    var bandGains: [Float]
    var bass: Float
    var treble: Float
    var preamp: Float
    var normalizationEnabled: Bool
    var limiterEnabled: Bool

    /// Posted after every change so playback engines can re-apply settings.
    nonisolated static let didChangeNotification = Notification.Name("SonoraEqualizerSettingsDidChange")

    private struct Stored: Codable {
        var isEnabled: Bool
        var presetName: String
        var bandGains: [Float]
        var bass: Float
        var treble: Float
        var preamp: Float
        var normalizationEnabled: Bool?
        var limiterEnabled: Bool?
    }

    private static let defaultsKey = "sonora_equalizer_settings"

    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.defaultsKey),
           let stored = try? JSONDecoder().decode(Stored.self, from: data),
           stored.bandGains.count == Self.bandCount {
            isEnabled = stored.isEnabled
            presetName = stored.presetName
            bandGains = stored.bandGains
            bass = stored.bass
            treble = stored.treble
            preamp = stored.preamp
            normalizationEnabled = stored.normalizationEnabled ?? true
            limiterEnabled = stored.limiterEnabled ?? true
        } else {
            isEnabled = true
            presetName = "Flat"
            bandGains = Array(repeating: 0, count: Self.bandCount)
            bass = 0
            treble = 0
            preamp = 0
            normalizationEnabled = true
            limiterEnabled = true
        }
    }

    // MARK: - Derived

    /// Gain applied to the whole signal. The largest boost is subtracted so boosted
    /// bands don't push the signal past 0 dBFS (digital clipping/distortion).
    var effectiveGlobalGain: Float {
        let maxBoost = max(0, (bandGains + [bass, treble]).max() ?? 0)
        return min(24, max(-96, preamp - maxBoost))
    }

    // MARK: - Mutations

    func setEnabled(_ value: Bool) {
        isEnabled = value
        commit()
    }

    func setNormalizationEnabled(_ value: Bool) {
        normalizationEnabled = value
        commit()
    }

    func setLimiterEnabled(_ value: Bool) {
        limiterEnabled = value
        commit()
    }

    func setBand(_ index: Int, gain: Float) {
        guard bandGains.indices.contains(index) else { return }
        bandGains[index] = Self.clamp(gain)
        presetName = Self.customPresetName
        commit()
    }

    func setBass(_ gain: Float) {
        bass = Self.clamp(gain)
        commit()
    }

    func setTreble(_ gain: Float) {
        treble = Self.clamp(gain)
        commit()
    }

    func setPreamp(_ gain: Float) {
        preamp = Self.clamp(gain)
        commit()
    }

    func applyPreset(named name: String) {
        guard let preset = Self.presets.first(where: { $0.name == name }) else { return }
        presetName = preset.name
        bandGains = preset.gains
        commit()
    }

    func reset() {
        presetName = "Flat"
        bandGains = Array(repeating: 0, count: Self.bandCount)
        bass = 0
        treble = 0
        preamp = 0
        commit()
    }

    // MARK: - Private

    private static func clamp(_ value: Float) -> Float {
        min(gainRange.upperBound, max(gainRange.lowerBound, value))
    }

    private func commit() {
        let stored = Stored(isEnabled: isEnabled, presetName: presetName, bandGains: bandGains,
                            bass: bass, treble: treble, preamp: preamp,
                            normalizationEnabled: normalizationEnabled, limiterEnabled: limiterEnabled)
        if let data = try? JSONEncoder().encode(stored) {
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        }
        NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
    }
}
