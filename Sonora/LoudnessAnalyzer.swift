import Foundation
import AVFoundation

/// Measured loudness of a track, in dBFS.
struct Loudness: Codable, Sendable {
    /// Average RMS level of the non-silent parts.
    var rmsDB: Float
    /// Highest sample peak.
    var peakDB: Float
}

/// Measures track loudness (for volume normalization) and caches results per track.
enum LoudnessAnalyzer {
    /// Normalization target (RMS dBFS). Below typical mastering levels so most tracks need little or negative gain.
    static let targetRMS: Float = -16
    static let maxCut: Float = 12
    static let maxBoost: Float = 6

    /// Gain (dB) that brings a track to the target level.
    /// `allowOver` is how far above 0 dBFS the peaks may go before the limiter catches them.
    static func gainDB(for loudness: Loudness, allowOver: Float) -> Float {
        var gain = min(max(targetRMS - loudness.rmsDB, -maxCut), maxBoost)
        if gain > 0 {
            gain = min(gain, max(0, allowOver - loudness.peakDB))
        }
        return gain
    }

    /// Decodes the whole file and measures it. Safe to call off the main thread.
    nonisolated static func analyze(url: URL) -> Loudness? {
        guard let file = try? AVAudioFile(forReading: url) else { return nil }
        let format = file.processingFormat
        let capacity: AVAudioFrameCount = 65_536
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return nil }

        let channels = Int(format.channelCount)
        var peak: Float = 0
        var weightedMeanSquare: Double = 0
        var measuredFrames: Double = 0
        let silenceThreshold: Float = 1e-7 // about -70 dBFS; ignore silence so it doesn't skew the average

        while file.framePosition < file.length {
            do { try file.read(into: buffer, frameCount: capacity) } catch { break }
            let frames = Int(buffer.frameLength)
            if frames == 0 { break }
            guard let data = buffer.floatChannelData else { return nil }

            var sumSquares: Double = 0
            for c in 0..<channels {
                let samples = data[c]
                var channelSum: Float = 0
                for i in 0..<frames {
                    let v = samples[i]
                    channelSum += v * v
                    let a = abs(v)
                    if a > peak { peak = a }
                }
                sumSquares += Double(channelSum)
            }

            let meanSquare = Float(sumSquares / Double(frames * channels))
            if meanSquare > silenceThreshold {
                weightedMeanSquare += Double(meanSquare) * Double(frames)
                measuredFrames += Double(frames)
            }
        }

        guard measuredFrames > 0, peak > 0 else { return nil }
        let rms = Float(weightedMeanSquare / measuredFrames).squareRoot()
        return Loudness(rmsDB: 20 * log10(rms), peakDB: 20 * log10(peak))
    }

    // MARK: - Cache

    private static let cacheKey = "sonora_loudness_cache"

    @MainActor static func cached(for id: UUID) -> Loudness? {
        guard let data = UserDefaults.standard.data(forKey: cacheKey),
              let cache = try? JSONDecoder().decode([String: Loudness].self, from: data) else { return nil }
        return cache[id.uuidString]
    }

    @MainActor static func store(_ loudness: Loudness, for id: UUID) {
        var cache: [String: Loudness] = [:]
        if let data = UserDefaults.standard.data(forKey: cacheKey),
           let existing = try? JSONDecoder().decode([String: Loudness].self, from: data) {
            cache = existing
        }
        cache[id.uuidString] = loudness
        if let data = try? JSONEncoder().encode(cache) {
            UserDefaults.standard.set(data, forKey: cacheKey)
        }
    }
}
