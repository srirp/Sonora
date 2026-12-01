import SwiftUI
import SwiftData

// MARK: - Playlists tab

struct PlaylistsView: View {
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \Playlist.dateCreated) private var playlists: [Playlist]
    @Query private var tracks: [Track]
    @Query private var driveSongs: [DriveSong]

    var playerViewModel: PlayerViewModel

    private var likedCount: Int {
        let favorites = FavoritesStore.shared
        return tracks.filter { favorites.contains($0.id) }.count
            + driveSongs.filter { favorites.contains(Track.stableID(for: $0.fileID)) }.count
    }

    @State private var showingNewPlaylist = false
    @State private var newName = ""

    var body: some View {
        NavigationStack {
            List {
                NavigationLink {
                    LikedSongsView(playerViewModel: playerViewModel)
                } label: {
                    HStack(spacing: 12) {
                        RoundedRectangle(cornerRadius: 6)
                            .fill(LinearGradient(colors: [.pink, .red], startPoint: .topLeading, endPoint: .bottomTrailing))
                            .frame(width: 44, height: 44)
                            .overlay(Image(systemName: "heart.fill").foregroundStyle(.white))
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Liked Songs")
                            Text("\(likedCount) songs")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                ForEach(playlists) { playlist in
                    NavigationLink {
                        PlaylistDetailView(playlist: playlist, playerViewModel: playerViewModel)
                    } label: {
                        HStack(spacing: 12) {
                            RoundedRectangle(cornerRadius: 6)
                                .fill(Color.gray.opacity(0.3))
                                .frame(width: 44, height: 44)
                                .overlay(Image(systemName: "music.note.list").foregroundStyle(.white.opacity(0.8)))
                            VStack(alignment: .leading, spacing: 2) {
                                Text(playlist.name).lineLimit(1)
                                Text("\(playlist.entries.count) songs")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .onDelete { offsets in
                    for index in offsets { modelContext.delete(playlists[index]) }
                    try? modelContext.save()
                }

                if playlists.isEmpty {
                    Section {
                        Button("New Playlist") { startNewPlaylist() }
                    } footer: {
                        Text("Create a playlist and mix songs from your device and Google Drive.")
                    }
                }
            }
            .navigationTitle("Playlists")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button { startNewPlaylist() } label: { Image(systemName: "plus") }
                }
            }
            .alert("New Playlist", isPresented: $showingNewPlaylist) {
                TextField("Name", text: $newName)
                Button("Create") {
                    let name = newName.trimmingCharacters(in: .whitespaces)
                    if !name.isEmpty {
                        modelContext.insert(Playlist(name: name))
                        try? modelContext.save()
                    }
                }
                Button("Cancel", role: .cancel) {}
            }
        }
    }

    private func startNewPlaylist() {
        newName = ""
        showingNewPlaylist = true
    }
}

// MARK: - Playlist detail

struct PlaylistDetailView: View {
    @Environment(\.modelContext) private var modelContext
    @Query private var tracks: [Track]

    @Bindable var playlist: Playlist
    var playerViewModel: PlayerViewModel

    @State private var showingPicker = false
    @State private var showingRename = false
    @State private var offlineMessage: String?
    @State private var draftName = ""

    private var playable: [(entry: PlaylistEntry, item: QueueItem)] {
        playlist.queueItems(localTracks: tracks)
    }

    private var driveFiles: [DriveFile] {
        playlist.sortedEntries.compactMap(\.driveFile)
    }

    var body: some View {
        let playable = playable
        let entries = playlist.sortedEntries

        List {
            if let progress = DriveCache.shared.offlineProgress {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Downloading for offline: \(progress.done) of \(progress.total)")
                            .font(.subheadline)
                        ProgressView(value: Double(progress.done), total: Double(max(progress.total, 1)))
                        Button("Cancel", role: .destructive) { DriveCache.shared.cancelOfflineDownloads() }
                            .font(.caption)
                    }
                }
            }

            if !entries.isEmpty {
                Section {
                    HStack(spacing: 12) {
                        Button {
                            playerViewModel.playPlaylist(playlist, items: playable.map(\.item), startIndex: 0)
                        } label: {
                            Label("Play", systemImage: "play.fill").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)

                        Button {
                            playerViewModel.playPlaylist(
                                playlist,
                                items: playable.map(\.item),
                                startIndex: Int.random(in: 0..<max(playable.count, 1)),
                                shuffled: true
                            )
                        } label: {
                            Label("Shuffle", systemImage: "shuffle").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                    }
                    .disabled(playable.isEmpty)
                    .listRowBackground(Color.clear)
                }
            }

            Section {
                ForEach(entries) { entry in
                    let index = playable.firstIndex { $0.entry.persistentModelID == entry.persistentModelID }
                    Button {
                        if let index {
                            playerViewModel.playPlaylist(playlist, items: playable.map(\.item), startIndex: index)
                        }
                    } label: {
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(entry.displayTitle)
                                    .font(.body)
                                    .lineLimit(1)
                                Text(index == nil ? "Unavailable (removed from device)" : entry.displayArtist)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            if let id = entry.driveFileID {
                                let cache = DriveCache.shared
                                Image(systemName: cache.offlineIDs.contains(id) ? "arrow.down.circle.fill"
                                      : cache.cachedIDs.contains(id) ? "arrow.down.circle" : "icloud")
                                    .font(.caption)
                                    .foregroundStyle(cache.offlineIDs.contains(id) ? Color.green : Color.secondary)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .opacity(index == nil ? 0.5 : 1)
                    .contextMenu {
                        if let index {
                            Button { playerViewModel.queueNext(playable[index].item) } label: {
                                Label("Play Next", systemImage: "text.insert")
                            }
                            Button { playerViewModel.queueLast(playable[index].item) } label: {
                                Label("Add to Queue", systemImage: "text.append")
                            }
                        }
                    }
                }
                .onDelete { offsets in
                    var ordered = entries
                    for index in offsets { modelContext.delete(ordered[index]) }
                    ordered.remove(atOffsets: offsets)
                    playlist.renumber(ordered)
                    try? modelContext.save()
                }
                .onMove { source, destination in
                    var ordered = entries
                    ordered.move(fromOffsets: source, toOffset: destination)
                    playlist.renumber(ordered)
                    try? modelContext.save()
                }
            }
        }
        .overlay {
            if entries.isEmpty {
                ContentUnavailableView {
                    Label("Empty Playlist", systemImage: "music.note")
                } description: {
                    Text("Add songs from your device or Google Drive.")
                } actions: {
                    Button("Add Songs") { showingPicker = true }
                        .buttonStyle(.borderedProminent)
                }
            }
        }
        .navigationTitle(playlist.name)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { showingPicker = true } label: { Image(systemName: "plus") }
            }
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    EditButton()
                    Button {
                        draftName = playlist.name
                        showingRename = true
                    } label: {
                        Label("Rename", systemImage: "pencil")
                    }
                    if !driveFiles.isEmpty {
                        Button {
                            Task {
                                let failed = await DriveCache.shared.keepOffline(driveFiles)
                                if failed > 0 { offlineMessage = "\(failed) song(s) couldn't be downloaded. Try again with a better connection." }
                            }
                        } label: {
                            Label("Keep Playlist Offline", systemImage: "arrow.down.circle")
                        }
                        Button {
                            DriveCache.shared.removeOffline(fileIDs: driveFiles.map(\.id))
                        } label: {
                            Label("Remove Offline Copies", systemImage: "icloud.and.arrow.up")
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
        }
        .sheet(isPresented: $showingPicker) {
            SongPickerView(playlist: playlist)
        }
        .alert("Offline Download", isPresented: Binding(
            get: { offlineMessage != nil },
            set: { if !$0 { offlineMessage = nil } }
        )) {
            Button("OK", role: .cancel) { offlineMessage = nil }
        } message: {
            Text(offlineMessage ?? "")
        }
        .alert("Rename Playlist", isPresented: $showingRename) {
            TextField("Name", text: $draftName)
            Button("Save") {
                let name = draftName.trimmingCharacters(in: .whitespaces)
                if !name.isEmpty {
                    playlist.name = name
                    try? modelContext.save()
                }
            }
            Button("Cancel", role: .cancel) {}
        }
    }
}

// MARK: - Add many songs to a playlist

struct SongPickerView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss
    @Query private var tracks: [Track]
    @Query private var driveSongs: [DriveSong]

    let playlist: Playlist

    @State private var search = ""
    @State private var selection: Set<String> = []

    private var songs: [LibrarySong] {
        var all = tracks.map { LibrarySong.local($0) } + driveSongs.map { LibrarySong.drive($0) }
        all = all.filter { $0.matches(search) }
        return all.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    var body: some View {
        NavigationStack {
            List(songs) { song in
                Button {
                    if selection.contains(song.id) {
                        selection.remove(song.id)
                    } else {
                        selection.insert(song.id)
                    }
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: selection.contains(song.id) ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(selection.contains(song.id) ? Color.accentColor : Color.secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(song.title).lineLimit(1)
                            Text(song.artist)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer()
                        if song.isDrive {
                            Image(systemName: "icloud")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .searchable(text: $search, prompt: "Songs or artists")
            .navigationTitle("Add Songs")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add (\(selection.count))") {
                        for song in songs where selection.contains(song.id) {
                            playlist.append(song, in: modelContext)
                        }
                        try? modelContext.save()
                        dismiss()
                    }
                    .disabled(selection.isEmpty)
                }
            }
        }
    }
}

// MARK: - Add one song to a playlist (from the Library)

struct AddToPlaylistSheet: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss
    @Query(sort: \Playlist.dateCreated) private var playlists: [Playlist]

    let song: LibrarySong

    @State private var showingNew = false
    @State private var newName = ""

    var body: some View {
        NavigationStack {
            List {
                Button {
                    newName = ""
                    showingNew = true
                } label: {
                    Label("New Playlist…", systemImage: "plus.circle.fill")
                }

                ForEach(playlists) { playlist in
                    Button {
                        add(to: playlist)
                    } label: {
                        HStack {
                            Text(playlist.name)
                            Spacer()
                            Text("\(playlist.entries.count)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .navigationTitle("Add to Playlist")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .alert("New Playlist", isPresented: $showingNew) {
                TextField("Name", text: $newName)
                Button("Create") {
                    let name = newName.trimmingCharacters(in: .whitespaces)
                    guard !name.isEmpty else { return }
                    let playlist = Playlist(name: name)
                    modelContext.insert(playlist)
                    add(to: playlist)
                }
                Button("Cancel", role: .cancel) {}
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func add(to playlist: Playlist) {
        playlist.append(song, in: modelContext)
        try? modelContext.save()
        dismiss()
    }
}

// MARK: - Liked songs

struct LikedSongsView: View {
    @Query private var tracks: [Track]
    @Query private var driveSongs: [DriveSong]

    var playerViewModel: PlayerViewModel

    private var songs: [LibrarySong] {
        let all = tracks.map { LibrarySong.local($0) } + driveSongs.map { LibrarySong.drive($0) }
        return all
            .filter { FavoritesStore.shared.contains($0.favoriteID) }
            .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    var body: some View {
        let songs = songs
        List {
            if !songs.isEmpty {
                Section {
                    HStack(spacing: 12) {
                        Button {
                            playerViewModel.play(items: songs.map(\.queueItem), startIndex: 0)
                        } label: {
                            Label("Play", systemImage: "play.fill").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)

                        Button {
                            playerViewModel.play(
                                items: songs.map(\.queueItem),
                                startIndex: Int.random(in: songs.indices),
                                shuffled: true
                            )
                        } label: {
                            Label("Shuffle", systemImage: "shuffle").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                    }
                    .listRowBackground(Color.clear)
                }

                Section {
                    ForEach(Array(songs.enumerated()), id: \.element.id) { index, song in
                        SongRow(
                            song: song,
                            isCurrent: playerViewModel.currentTrack?.id == song.favoriteID,
                            onTap: { playerViewModel.play(items: songs.map(\.queueItem), startIndex: index) }
                        )
                        .swipeActions(edge: .trailing) {
                            Button(role: .destructive) {
                                FavoritesStore.shared.toggle(song.favoriteID)
                            } label: {
                                Label("Unlike", systemImage: "heart.slash")
                            }
                        }
                        .contextMenu {
                            Button { playerViewModel.queueNext(song.queueItem) } label: {
                                Label("Play Next", systemImage: "text.insert")
                            }
                            Button { playerViewModel.queueLast(song.queueItem) } label: {
                                Label("Add to Queue", systemImage: "text.append")
                            }
                        }
                    }
                }
            }
        }
        .overlay {
            if songs.isEmpty {
                ContentUnavailableView(
                    "No Liked Songs",
                    systemImage: "heart",
                    description: Text("Tap the heart on the player, or long-press a song, to like it.")
                )
            }
        }
        .navigationTitle("Liked Songs")
    }
}
