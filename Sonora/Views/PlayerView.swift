import SwiftUI

struct PlayerView: View {
    @Bindable var playerViewModel: PlayerViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var showingEqualizer = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if let track = playerViewModel.currentTrack {
                VStack(spacing: 24) {
                    // Top bar with close button
                    HStack {
                        // Dismiss bar (drag indicator)
                        Capsule()
                            .fill(Color.gray.opacity(0.5))
                            .frame(width: 36, height: 5)

                        Spacer()

                        Button(action: { playerViewModel.setShuffle(!playerViewModel.isShuffled) }) {
                            Image(systemName: "shuffle")
                                .font(.title3)
                                .foregroundColor(playerViewModel.isShuffled ? .accentColor : .gray)
                        }
                        .padding(.trailing, 12)

                        Button(action: { showingEqualizer = true }) {
                            Image(systemName: "slider.vertical.3")
                                .font(.title3)
                                .foregroundColor(.gray)
                        }
                        .padding(.trailing, 12)

                        // Close button
                        Button(action: {
                            dismiss()
                        }) {
                            Image(systemName: "xmark.circle.fill")
                                .font(.title2)
                                .foregroundColor(.gray)
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 8)

                    Spacer()

                    // Artwork Placeholder
                    RoundedRectangle(cornerRadius: 16)
                        .fill(Color.gray.opacity(0.2))
                        .aspectRatio(1, contentMode: .fit)
                        .padding(.horizontal, 32)
                        .overlay(
                            Image(systemName: "music.note")
                                .font(.system(size: 64))
                                .foregroundColor(.gray)
                        )

                    // Track Details
                    VStack(spacing: 6) {
                        Text(track.title)
                            .font(.title2)
                            .fontWeight(.bold)
                            .foregroundColor(.white)
                        Text(track.artist)
                            .font(.body)
                            .foregroundColor(.gray)
                    }

                    // Seek Slider
                    VStack(spacing: 8) {
                        Slider(
                            value: Binding(
                                get: { playerViewModel.currentTime },
                                set: { playerViewModel.seek(to: $0) }
                            ),
                            in: 0...max(playerViewModel.duration, 1)
                        )
                        .tint(.white)

                        HStack {
                            Text(formatTime(playerViewModel.currentTime))
                            Spacer()
                            Text(formatTime(playerViewModel.duration))
                        }
                        .font(.caption)
                        .foregroundColor(.gray)
                    }
                    .padding(.horizontal, 32)

                    // Controls
                    HStack(spacing: 40) {
                        Button(action: {
                            playerViewModel.playPrevious()
                        }) {
                            Image(systemName: "backward.fill")
                                .font(.title)
                        }
                        .disabled(!playerViewModel.canPlayPrevious)
                        .opacity(playerViewModel.canPlayPrevious ? 1.0 : 0.4)

                        Button(action: {
                            playerViewModel.togglePlayPause()
                        }) {
                            if playerViewModel.isLoadingTrack {
                                ProgressView()
                                    .controlSize(.large)
                                    .tint(.white)
                                    .frame(width: 64, height: 64)
                            } else {
                                Image(systemName: playerViewModel.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                                    .font(.system(size: 64))
                            }
                        }

                        Button(action: {
                            playerViewModel.playNext()
                        }) {
                            Image(systemName: "forward.fill")
                                .font(.title)
                        }
                        .disabled(!playerViewModel.canPlayNext)
                        .opacity(playerViewModel.canPlayNext ? 1.0 : 0.4)
                    }
                    .foregroundColor(.white)

                    Spacer()
                }
            }
        }
        .sheet(isPresented: $showingEqualizer) {
            EqualizerView()
        }
    }

    private func formatTime(_ time: TimeInterval) -> String {
        let minutes = Int(time) / 60
        let seconds = Int(time) % 60
        return String(format: "%d:%02d", minutes, seconds)
    }
}
