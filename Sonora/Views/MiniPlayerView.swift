import SwiftUI

struct MiniPlayerView: View {
    @Bindable var playerViewModel: PlayerViewModel

    var body: some View {
        if let track = playerViewModel.currentTrack {
            HStack(spacing: 12) {
                // Album Art
                if let data = track.artworkData, let image = UIImage(data: data) {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 44, height: 44)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                } else {
                    RoundedRectangle(cornerRadius: 6)
                        .fill(Color.gray.opacity(0.3))
                        .frame(width: 44, height: 44)
                        .overlay(
                            Image(systemName: "music.note")
                                .foregroundColor(.white)
                        )
                }

                // Track Info
                VStack(alignment: .leading, spacing: 2) {
                    Text(track.title)
                        .font(.headline)
                        .lineLimit(1)
                        .foregroundColor(.white)
                    Text(track.artist)
                        .font(.subheadline)
                        .lineLimit(1)
                        .foregroundColor(.gray)
                }

                Spacer()

                // Controls
                HStack(spacing: 16) {
                    Button(action: {
                        playerViewModel.playPrevious()
                    }) {
                        Image(systemName: "backward.fill")
                            .font(.title3)
                            .foregroundColor(.white)
                    }
                    .disabled(!playerViewModel.canPlayPrevious)
                    .opacity(playerViewModel.canPlayPrevious ? 1.0 : 0.4)

                    Button(action: {
                        playerViewModel.togglePlayPause()
                    }) {
                        if playerViewModel.isLoadingTrack {
                            ProgressView()
                                .tint(.white)
                                .padding(8)
                        } else {
                            Image(systemName: playerViewModel.isPlaying ? "pause.fill" : "play.fill")
                                .font(.title2)
                                .foregroundColor(.white)
                                .padding(8)
                        }
                    }

                    Button(action: {
                        playerViewModel.playNext()
                    }) {
                        Image(systemName: "forward.fill")
                            .font(.title3)
                            .foregroundColor(.white)
                    }
                    .disabled(!playerViewModel.canPlayNext)
                    .opacity(playerViewModel.canPlayNext ? 1.0 : 0.4)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(Color(white: 0.12))
            .onTapGesture {
                playerViewModel.isPlayerPresented = true
            }
        }
    }
}
