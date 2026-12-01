// MainTabView.swift
import SwiftUI

struct MainTabView: View {
    @State private var playerViewModel = PlayerViewModel()
    @Environment(\.modelContext) private var modelContext
    @Environment(\.scenePhase) private var scenePhase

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

                SearchView(playerViewModel: playerViewModel)
                    .tabItem {
                        Label("Search", systemImage: "magnifyingglass")
                    }
            }

            MiniPlayerView(playerViewModel: playerViewModel)
        }
        .preferredColorScheme(.dark)
        .task {
            playerViewModel.restoreSession(context: modelContext)
            BuildExpiry.scheduleReminder()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { playerViewModel.saveSession() }
        }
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
