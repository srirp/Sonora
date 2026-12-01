import SwiftUI
import SwiftData

/// Search across songs on the device, songs in Google Drive, and playlists.
struct SearchView: View {
    enum Scope: String, CaseIterable, Identifiable {
        case all = "All"
        case device = "On Device"
        case drive = "Drive"
        case youtube = "YouTube"
        var id: String { rawValue }
    }

    @Query private var tracks: [Track]
    @Query private var driveSongs: [DriveSong]
    @Query(sort: \Playlist.name) private var playlists: [Playlist]
    @State private var authManager = GoogleDriveAuthManager.shared

    var playerViewModel: PlayerViewModel

    @State private var query = ""
    @State private var scope: Scope = .all
    @State private var songToAdd: LibrarySong?

    // YouTube
    @State private var youtubeResults: [YouTubeVideo] = []
    @State private var youtubeSearchedFor = ""
    @State private var isSearchingYouTube = false
    @State private var youtubeError: String?
    @State private var selectedVideo: YouTubeVideo?
    @State private var showingKeySheet = false
    @State private var hasYouTubeKey = YouTubeService.shared.hasKey

    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespaces) }

    private var songResults: [LibrarySong] {
        guard scope != .youtube else { return [] }
        var all: [LibrarySong] = []
        if scope != .drive { all += tracks.map { LibrarySong.local($0) } }
        if scope != .device { all += driveSongs.map { LibrarySong.drive($0) } }
        return all
            .filter { $0.matches(trimmedQuery) }
            .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    private var playlistResults: [Playlist] {
        guard scope == .all else { return [] }
        let words = trimmedQuery.split(whereSeparator: \.isWhitespace)
        return playlists.filter { playlist in
            words.allSatisfy { playlist.name.range(of: String($0), options: [.caseInsensitive, .diacriticInsensitive]) != nil }
        }
    }

    var body: some View {
        NavigationStack {
            Group {
                if scope == .youtube {
                    youtubeContent
                } else {
                    libraryContent
                }
            }
            .navigationTitle("Search")
            .searchable(text: $query, prompt: scope == .youtube ? "Search YouTube" : "Songs, artists, albums, playlists")
            .onSubmit(of: .search) {
                if scope == .youtube { Task { await searchYouTube() } }
            }
            .searchScopes($scope) {
                ForEach(Scope.allCases) { Text($0.rawValue).tag($0) }
            }
            .toolbar {
                if scope == .youtube && hasYouTubeKey {
                    ToolbarItem(placement: .primaryAction) {
                        Button { showingKeySheet = true } label: { Image(systemName: "key") }
                    }
                }
            }
            .sheet(item: $songToAdd) { song in
                AddToPlaylistSheet(song: song)
            }
            .sheet(item: $selectedVideo) { video in
                YouTubePlayerSheet(video: video)
            }
            .sheet(isPresented: $showingKeySheet) {
                YouTubeKeySheet { hasYouTubeKey = YouTubeService.shared.hasKey }
            }
        }
    }

    // MARK: - YouTube

    @ViewBuilder
    private var youtubeContent: some View {
        if !hasYouTubeKey {
            ContentUnavailableView {
                Label("YouTube Search", systemImage: "play.rectangle")
            } description: {
                Text("Add a YouTube API key to search YouTube and play videos in the app.")
            } actions: {
                Button("Add API Key") { showingKeySheet = true }
                    .buttonStyle(.borderedProminent)
            }
        } else if isSearchingYouTube {
            ProgressView("Searching YouTube…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let youtubeError {
            ContentUnavailableView {
                Label("Search Failed", systemImage: "exclamationmark.triangle")
            } description: {
                Text(youtubeError)
            }
        } else if youtubeResults.isEmpty {
            if youtubeSearchedFor.isEmpty {
                ContentUnavailableView(
                    "Search YouTube",
                    systemImage: "play.rectangle",
                    description: Text("Type a song or artist and tap Search.")
                )
            } else {
                ContentUnavailableView.search(text: youtubeSearchedFor)
            }
        } else {
            List {
                Section {
                    ForEach(youtubeResults) { video in
                        Button { selectedVideo = video } label: {
                            HStack(spacing: 12) {
                                AsyncImage(url: video.thumbnailURL) { image in
                                    image.resizable().scaledToFill()
                                } placeholder: {
                                    Rectangle().fill(Color.gray.opacity(0.3))
                                }
                                .frame(width: 96, height: 54)
                                .clipShape(RoundedRectangle(cornerRadius: 6))

                                VStack(alignment: .leading, spacing: 2) {
                                    Text(video.title)
                                        .font(.subheadline)
                                        .foregroundStyle(.primary)
                                        .lineLimit(2)
                                    Text(video.channel)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer()
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                } footer: {
                    Text("Plays in YouTube's own player. It pauses if you leave the app or lock the phone.")
                }
            }
        }
    }

    private func searchYouTube() async {
        let text = trimmedQuery
        guard !text.isEmpty, hasYouTubeKey else { return }

        // Don't let the song that's playing talk over the video.
        if playerViewModel.isPlaying { playerViewModel.togglePlayPause() }

        isSearchingYouTube = true
        youtubeError = nil
        youtubeSearchedFor = text
        defer { isSearchingYouTube = false }
        do {
            youtubeResults = try await YouTubeService.shared.search(text)
        } catch {
            youtubeResults = []
            youtubeError = error.localizedDescription
        }
    }

    // MARK: - Songs and playlists

    @ViewBuilder
    private var libraryContent: some View {
        let songs = songResults
        let matchingPlaylists = playlistResults

        List {
                if !trimmedQuery.isEmpty {
                    if !matchingPlaylists.isEmpty {
                        Section("Playlists") {
                            ForEach(matchingPlaylists) { playlist in
                                NavigationLink {
                                    PlaylistDetailView(playlist: playlist, playerViewModel: playerViewModel)
                                } label: {
                                    Label {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(playlist.name).lineLimit(1)
                                            Text("\(playlist.entries.count) songs")
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                        }
                                    } icon: {
                                        Image(systemName: "music.note.list")
                                    }
                                }
                            }
                        }
                    }

                    if !songs.isEmpty {
                        Section("Songs (\(songs.count))") {
                            ForEach(Array(songs.enumerated()), id: \.element.id) { index, song in
                                SongRow(
                                    song: song,
                                    isCurrent: isCurrent(song),
                                    onTap: { playerViewModel.play(items: songs.map(\.queueItem), startIndex: index) }
                                )
                                .contextMenu {
                                    Button { playerViewModel.queueNext(song.queueItem) } label: {
                                        Label("Play Next", systemImage: "text.insert")
                                    }
                                    Button { playerViewModel.queueLast(song.queueItem) } label: {
                                        Label("Add to Queue", systemImage: "text.append")
                                    }
                                    Button { songToAdd = song } label: {
                                        Label("Add to Playlist", systemImage: "text.badge.plus")
                                    }
                                    Button { FavoritesStore.shared.toggle(song.favoriteID) } label: {
                                        if FavoritesStore.shared.contains(song.favoriteID) {
                                            Label("Remove from Liked Songs", systemImage: "heart.slash")
                                        } else {
                                            Label("Add to Liked Songs", systemImage: "heart")
                                        }
                                    }
                                }
                                .swipeActions(edge: .leading) {
                                    Button { songToAdd = song } label: {
                                        Label("Add to Playlist", systemImage: "text.badge.plus")
                                    }
                                    .tint(.indigo)
                                }
                            }
                        }
                    }

                    if scope == .drive && !authManager.isSignedIn {
                        Section {
                            Button {
                                Task { await authManager.signIn() }
                            } label: {
                                Label("Connect Google Drive to search it", systemImage: "cloud")
                            }
                        }
                    }
                }
            }
            .overlay {
                if trimmedQuery.isEmpty {
                    ContentUnavailableView(
                        "Search Your Music",
                        systemImage: "magnifyingglass",
                        description: Text("Find songs by title, artist or album on your device and in Google Drive, and your playlists.")
                    )
                } else if songs.isEmpty && matchingPlaylists.isEmpty && !(scope == .drive && !authManager.isSignedIn) {
                    ContentUnavailableView.search(text: trimmedQuery)
                }
            }
    }

    private func isCurrent(_ song: LibrarySong) -> Bool {
        guard let current = playerViewModel.currentTrack else { return false }
        switch song {
        case .local(let track): return current.id == track.id
        case .drive(let drive): return current.driveFileID == drive.fileID
        }
    }
}
