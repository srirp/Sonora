import SwiftUI

struct EqualizerView: View {
    @State private var settings = EqualizerSettings.shared
    @Environment(\.dismiss) private var dismiss
    /// Freezes page scrolling while a band is being dragged so vertical drags don't scroll the page.
    @State private var isAdjustingBand = false

    private static let labels = ["32", "64", "125", "250", "500", "1k", "2k", "4k", "8k", "16k"]

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 24) {
                    VStack(spacing: 4) {
                        Toggle("Volume normalization", isOn: Binding(
                            get: { settings.normalizationEnabled },
                            set: { settings.setNormalizationEnabled($0) }
                        ))
                        Text("Evens out loudness between songs.")
                            .font(.caption).foregroundColor(.gray)
                            .frame(maxWidth: .infinity, alignment: .leading)

                        Toggle("Limiter", isOn: Binding(
                            get: { settings.limiterEnabled },
                            set: { settings.setLimiterEnabled($0) }
                        ))
                        .padding(.top, 8)
                        Text("Prevents distortion on loud peaks and EQ boosts.")
                            .font(.caption).foregroundColor(.gray)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .tint(.accentColor)

                    Toggle("Equalizer", isOn: Binding(
                        get: { settings.isEnabled },
                        set: { settings.setEnabled($0) }
                    ))
                    .tint(.accentColor)

                    VStack(spacing: 24) {
                    Picker("Preset", selection: Binding(
                        get: { settings.presetName },
                        set: { settings.applyPreset(named: $0) }
                    )) {
                        if settings.presetName == EqualizerSettings.customPresetName {
                            Text(EqualizerSettings.customPresetName).tag(EqualizerSettings.customPresetName)
                        }
                        ForEach(EqualizerSettings.presets) { preset in
                            Text(preset.name).tag(preset.name)
                        }
                    }
                    .pickerStyle(.menu)
                    .frame(maxWidth: .infinity, alignment: .leading)

                    VStack(spacing: 16) {
                        gainRow(title: "Bass", value: settings.bass) { settings.setBass($0) }
                        gainRow(title: "Treble", value: settings.treble) { settings.setTreble($0) }
                        gainRow(title: "Preamp", value: settings.preamp) { settings.setPreamp($0) }
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        Text("Bands")
                            .font(.headline)
                        HStack(alignment: .top, spacing: 0) {
                            ForEach(0..<EqualizerSettings.bandCount, id: \.self) { index in
                                bandColumn(index)
                            }
                        }
                    }

                    Button("Reset", role: .destructive) { settings.reset() }
                    }
                    .opacity(settings.isEnabled ? 1 : 0.5)
                    .animation(.default, value: settings.isEnabled)
                }
                .padding(20)
            }
            .scrollDisabled(isAdjustingBand)
            .background(Color.black.ignoresSafeArea())
            .foregroundColor(.white)
            .navigationTitle("Equalizer")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarColorScheme(.dark, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    private func gainRow(title: String, value: Float, onChange: @escaping (Float) -> Void) -> some View {
        VStack(spacing: 4) {
            HStack {
                Text(title)
                Spacer()
                Text(format(value)).foregroundColor(.gray).monospacedDigit()
            }
            Slider(
                value: Binding(get: { Double(value) }, set: { onChange(Float($0)) }),
                in: Double(EqualizerSettings.gainRange.lowerBound)...Double(EqualizerSettings.gainRange.upperBound),
                step: 0.5
            )
        }
    }

    private func bandColumn(_ index: Int) -> some View {
        let gain = settings.bandGains[index]
        return VStack(spacing: 6) {
            Text(format(gain, short: true))
                .font(.system(size: 10))
                .foregroundColor(.gray)
                .monospacedDigit()

            VerticalBandSlider(
                value: Binding(get: { gain }, set: { settings.setBand(index, gain: $0) }),
                range: EqualizerSettings.gainRange,
                onDragging: { isAdjustingBand = $0 }
            )
            .frame(width: 32, height: 160)

            Text(Self.labels[index])
                .font(.system(size: 10))
                .foregroundColor(.gray)
        }
        .frame(maxWidth: .infinity)
    }

    private func format(_ value: Float, short: Bool = false) -> String {
        if short { return String(format: "%+.0f", value) }
        return String(format: "%+.1f dB", value)
    }
}


/// Vertical slider driven by a zero-distance drag, so it grabs the touch immediately
/// instead of competing with the surrounding ScrollView.
private struct VerticalBandSlider: View {
    @Binding var value: Float
    let range: ClosedRange<Float>
    let onDragging: (Bool) -> Void

    private let thumbSize: CGFloat = 20

    var body: some View {
        GeometryReader { geo in
            let height = geo.size.height
            let usable = height - thumbSize
            let span = range.upperBound - range.lowerBound
            let fraction = CGFloat((value - range.lowerBound) / span)
            let thumbCenterY = thumbSize / 2 + (1 - fraction) * usable
            let zeroY = thumbSize / 2 + (1 - CGFloat((0 - range.lowerBound) / span)) * usable

            ZStack(alignment: .topLeading) {
                Capsule()
                    .fill(Color.gray.opacity(0.35))
                    .frame(width: 4, height: usable)
                    .position(x: geo.size.width / 2, y: height / 2)

                Capsule()
                    .fill(Color.accentColor)
                    .frame(width: 4, height: abs(thumbCenterY - zeroY))
                    .position(x: geo.size.width / 2, y: (thumbCenterY + zeroY) / 2)

                Rectangle()
                    .fill(Color.gray.opacity(0.7))
                    .frame(width: 12, height: 1)
                    .position(x: geo.size.width / 2, y: zeroY)

                Circle()
                    .fill(Color.white)
                    .frame(width: thumbSize, height: thumbSize)
                    .position(x: geo.size.width / 2, y: thumbCenterY)
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { drag in
                        onDragging(true)
                        let y = min(max(drag.location.y - thumbSize / 2, 0), usable)
                        let newFraction = 1 - Float(y / usable)
                        let raw = range.lowerBound + newFraction * span
                        value = (raw * 2).rounded() / 2 // 0.5 dB steps
                    }
                    .onEnded { _ in onDragging(false) }
            )
        }
    }
}
