import SwiftUI
import SwiftData

/// Search across songs on the device, songs in Google Drive, and playlists.
struct SearchView: View {
    enum Scope: String, CaseIterable, Identifiable {
        case all = "All"
        case device = "On Device"
        case drive = "Drive"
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

    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespaces) }

    private var songResults: [LibrarySong] {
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
            .navigationTitle("Search")
            .searchable(text: $query, prompt: "Songs, artists, albums, playlists")
            .searchScopes($scope) {
                ForEach(Scope.allCases) { Text($0.rawValue).tag($0) }
            }
            .sheet(item: $songToAdd) { song in
                AddToPlaylistSheet(song: song)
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
