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

                CloudView(playerViewModel: playerViewModel)
                    .tabItem {
                        Label("Cloud", systemImage: "cloud.fill")
                    }
            }

            MiniPlayerView(playerViewModel: playerViewModel)
        }
        .preferredColorScheme(.dark)
        .fullScreenCover(isPresented: $playerViewModel.isPlayerPresented) {
            PlayerView(playerViewModel: playerViewModel)
        }
    }
}
