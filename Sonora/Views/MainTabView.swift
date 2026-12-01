// MainTabView.swift
import SwiftUI

struct MainTabView: View {
    @State private var playerViewModel = PlayerViewModel()

    var body: some View {
        VStack(spacing: 0) {
            TabView {
                HomeView(playerViewModel: playerViewModel)
                    .tabItem {
                        Label("Home", systemImage: "house.fill")
                    }

                LibraryView(playerViewModel: playerViewModel)
                    .tabItem {
                        Label("Library", systemImage: "music.note.house.fill")
                    }

                PlaylistsView(playerViewModel: playerViewModel)
                    .tabItem {
                        Label("Playlists", systemImage: "music.note.list")
                    }
            }

            MiniPlayerView(playerViewModel: playerViewModel)
        }
        .preferredColorScheme(.dark)
        .alert("Playback Error", isPresented: Binding(
            get: { playerViewModel.playbackError != nil },
            set: { if !$0 { playerViewModel.playbackError = nil } }
        )) {
            Button("OK", role: .cancel) { playerViewModel.playbackError = nil }
        } message: {
            Text(playerViewModel.playbackError ?? "")
        }
        .fullScreenCover(isPresented: $playerViewModel.isPlayerPresented) {
            PlayerView(playerViewModel: playerViewModel)
        }
    }
}
