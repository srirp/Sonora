import SwiftUI

struct PlayerView: View {
    @Bindable var playerViewModel: PlayerViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var showingEqualizer = false
    @State private var showingQueue = false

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

                    // Artwork
                    artwork(for: track)

                    // Track Details
                    VStack(spacing: 6) {
                        Text(track.title)
                            .font(.title2)
                            .fontWeight(.bold)
                            .foregroundColor(.white)
                        Text(track.artist)
                            .font(.body)
                            .foregroundColor(.gray)
                        if playerViewModel.isStreaming {
                            Label("Streaming · EQ starts once downloaded", systemImage: "arrow.down.circle")
                                .font(.caption)
                                .foregroundColor(.gray)
                        }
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

                    // Shuffle / repeat / queue / equalizer
                    HStack(spacing: 30) {
                        Button(action: { FavoritesStore.shared.toggle(track.id) }) {
                            let liked = FavoritesStore.shared.contains(track.id)
                            Image(systemName: liked ? "heart.fill" : "heart")
                                .foregroundColor(liked ? .red : .gray)
                        }
                        Button(action: { playerViewModel.setShuffle(!playerViewModel.isShuffled) }) {
                            Image(systemName: "shuffle")
                                .foregroundColor(playerViewModel.isShuffled ? .accentColor : .gray)
                        }
                        Button(action: { playerViewModel.cycleRepeatMode() }) {
                            Image(systemName: playerViewModel.repeatMode == .one ? "repeat.1" : "repeat")
                                .foregroundColor(playerViewModel.repeatMode == .off ? .gray : .accentColor)
                        }
                        Button(action: { showingQueue = true }) {
                            Image(systemName: "list.bullet")
                                .foregroundColor(.gray)
                        }
                        Button(action: { showingEqualizer = true }) {
                            Image(systemName: "slider.vertical.3")
                                .foregroundColor(.gray)
                        }
                        Menu {
                            ForEach([15, 30, 45, 60], id: \.self) { minutes in
                                Button("\(minutes) minutes") { playerViewModel.startSleepTimer(minutes: minutes) }
                            }
                            Button("End of this song") { playerViewModel.sleepAfterCurrentSong() }
                            if playerViewModel.isSleepTimerActive {
                                Button("Turn Off Timer", role: .destructive) { playerViewModel.cancelSleepTimer() }
                            }
                        } label: {
                            Image(systemName: playerViewModel.isSleepTimerActive ? "moon.zzz.fill" : "moon.zzz")
                                .foregroundColor(playerViewModel.isSleepTimerActive ? .accentColor : .gray)
                        }
                    }
                    .font(.title3)

                    if let end = playerViewModel.sleepEndDate {
                        Text("Sleep timer: \(Text(end, style: .timer))")
                            .font(.caption)
                            .foregroundColor(.gray)
                    } else if playerViewModel.sleepAtEndOfSong {
                        Text("Sleep timer: stops after this song")
                            .font(.caption)
                            .foregroundColor(.gray)
                    }

                    Spacer()
                }
            }
        }
        .sheet(isPresented: $showingEqualizer) {
            EqualizerView()
        }
        .sheet(isPresented: $showingQueue) {
            QueueView(playerViewModel: playerViewModel)
        }
    }

    @ViewBuilder
    private func artwork(for track: Track) -> some View {
        if let data = track.artworkData, let image = UIImage(data: data) {
            Image(uiImage: image)
                .resizable()
                .scaledToFill()
                .aspectRatio(1, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 16))
                .padding(.horizontal, 32)
        } else {
            RoundedRectangle(cornerRadius: 16)
                .fill(Color.gray.opacity(0.2))
                .aspectRatio(1, contentMode: .fit)
                .padding(.horizontal, 32)
                .overlay(
                    Image(systemName: "music.note")
                        .font(.system(size: 64))
                        .foregroundColor(.gray)
                )
        }
    }

    private func formatTime(_ time: TimeInterval) -> String {
        let minutes = Int(time) / 60
        let seconds = Int(time) % 60
        return String(format: "%d:%02d", minutes, seconds)
    }
}
