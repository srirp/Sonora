import SwiftUI
import SwiftData
import UniformTypeIdentifiers

/// One list with every song: imported tracks and Google Drive songs together.
struct LibraryView: View {
    @Environment(\.modelContext) private var modelContext
    @Query private var tracks: [Track]
    @Query private var driveSongs: [DriveSong]

    var playerViewModel: PlayerViewModel

    @State private var driveModel = DriveBrowserModel()
    @State private var sync = DriveLibrarySync()
    @State private var authManager = GoogleDriveAuthManager.shared
    @State private var search = ""
    @State private var isImporterPresented = false
    @State private var alertTitle = ""
    @State private var alertMessage: String?
    @State private var songToAdd: LibrarySong?
    @State private var showingDriveFolders = false
    @State private var autoSyncTried = false

    /// Local and Drive songs merged, sorted by title, filtered by the search text.
    /// Rebuilt only when its inputs change, not on every screen update (sorting thousands of songs is slow).
    @State private var songs: [LibrarySong] = []

    private struct RefreshKey: Equatable {
        let trackCount: Int
        let driveCount: Int
        let metadataCount: Int
        let search: String
    }

    private var refreshKey: RefreshKey {
        RefreshKey(trackCount: tracks.count, driveCount: driveSongs.count,
                   metadataCount: DriveMetadataStore.shared.items.count, search: search)
    }

    private func rebuildSongs() {
        let all = tracks.map { LibrarySong.local($0) } + driveSongs.map { LibrarySong.drive($0) }
        songs = all
            .filter { $0.matches(search) }
            .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    var body: some View {
        NavigationStack {
            List {
                driveSection

                if !songs.isEmpty {
                    Section("Songs (\(songs.count))") {
                        ForEach(Array(songs.enumerated()), id: \.element.id) { index, song in
                            SongRow(
                                song: song,
                                isCurrent: isCurrent(song),
                                onTap: { playerViewModel.play(items: songs.map(\.queueItem), startIndex: index) }
                            )
                            .swipeActions(edge: .leading) {
                                Button { songToAdd = song } label: {
                                    Label("Add to Playlist", systemImage: "text.badge.plus")
                                }
                                .tint(.indigo)
                            }
                            .swipeActions(edge: .trailing) { trailingAction(for: song) }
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
                                if case .drive(let drive) = song {
                                    offlineButton(for: drive)
                                    Button { save(drive) } label: {
                                        Label("Save to Library", systemImage: "arrow.down.circle")
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .overlay {
                if songs.isEmpty && !sync.isSyncing {
                    emptyState
                }
            }
            .onChange(of: refreshKey, initial: true) { _, _ in rebuildSongs() }
            .refreshable { await refreshDrive() }
            .searchable(text: $search, prompt: "Songs or artists")
            .navigationTitle("Library")
            .toolbar { toolbarContent(songs: songs) }
            .navigationDestination(isPresented: $showingDriveFolders) {
                DriveBrowserView(model: driveModel, playerViewModel: playerViewModel)
            }
            .sheet(item: $songToAdd) { song in
                AddToPlaylistSheet(song: song)
            }
            .fileImporter(
                isPresented: $isImporterPresented,
                allowedContentTypes: [.audio],
                allowsMultipleSelection: true
            ) { result in
                handleImport(result)
            }
            .alert(alertTitle, isPresented: Binding(
                get: { alertMessage != nil },
                set: { if !$0 { alertMessage = nil } }
            )) {
                Button("OK", role: .cancel) { alertMessage = nil }
            } message: {
                Text(alertMessage ?? "")
            }
            .task { await autoSyncIfNeeded() }
            .onChange(of: authManager.isSignedIn) { _, signedIn in
                if signedIn {
                    autoSyncTried = false
                    Task { await autoSyncIfNeeded() }
                } else {
                    sync.clear(context: modelContext)
                }
            }
            .onChange(of: ArtworkBulkFetcher.shared.stopReason) { _, reason in
                if let reason { show("Artwork", reason) }
            }
            .onChange(of: sync.errorMessage) { _, message in
                if let message { show("Drive Sync Failed", message) }
            }
        }
    }

    // MARK: - Pieces

    @ViewBuilder
    private var driveSection: some View {
        if authManager.isSignedIn {
            Section {
                Button { showingDriveFolders = true } label: {
                    HStack {
                        Label("Browse Drive Folders", systemImage: "folder.fill")
                        Spacer()
                        if sync.isSyncing {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "chevron.right")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .foregroundStyle(.primary)
            } footer: {
                if sync.isSyncing {
                    Text("Syncing your Drive songs…")
                } else if sync.failedQuietly {
                    Text("Couldn't sync Drive. Pull down to try again.")
                } else if let last = sync.lastSync {
                    Text("Last synced \(last, format: .relative(presentation: .named)). Pull down to sync.")
                }
            }
        } else {
            Section {
                Button {
                    Task { await authManager.signIn() }
                } label: {
                    Label("Connect Google Drive to see your Drive songs", systemImage: "cloud")
                }
            }
        }
    }

    @ViewBuilder
    private var emptyState: some View {
        if search.isEmpty {
            ContentUnavailableView {
                Label("No Music Yet", systemImage: "music.note.list")
            } description: {
                Text("Import songs from the Files app or connect Google Drive.")
            } actions: {
                Button("Import Music") { isImporterPresented = true }
                    .buttonStyle(.borderedProminent)
            }
        } else {
            ContentUnavailableView.search(text: search)
        }
    }

    @ToolbarContentBuilder
    private func toolbarContent(songs: [LibrarySong]) -> some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            Button {
                guard !songs.isEmpty else { return }
                playerViewModel.play(items: songs.map(\.queueItem), startIndex: Int.random(in: songs.indices), shuffled: true)
            } label: {
                Image(systemName: "shuffle")
            }
            .disabled(songs.isEmpty)
        }
        ToolbarItem(placement: .primaryAction) {
            Menu {
                Button { isImporterPresented = true } label: {
                    Label("Import Music", systemImage: "square.and.arrow.down")
                }
                if authManager.isSignedIn {
                    Button { Task { await sync.sync(context: modelContext) } } label: {
                        Label("Sync Drive Now", systemImage: "arrow.triangle.2.circlepath")
                    }
                    let fetcher = ArtworkBulkFetcher.shared
                    if fetcher.isRunning {
                        Button { fetcher.cancel() } label: {
                            Label("Stop Fetching Artwork (\(fetcher.done)/\(fetcher.total))", systemImage: "stop.circle")
                        }
                    } else {
                        let missing = fetcher.missingCount(in: driveSongs)
                        Button { fetcher.start(songs: driveSongs) } label: {
                            Label("Fetch Missing Artwork (\(missing))", systemImage: "photo.on.rectangle")
                        }
                        .disabled(missing == 0)
                    }
                    Button(role: .destructive) { Task { await authManager.signOut() } } label: {
                        Label("Sign Out of Drive", systemImage: "rectangle.portrait.and.arrow.right")
                    }
                } else {
                    Button { Task { await authManager.signIn() } } label: {
                        Label("Connect Google Drive", systemImage: "cloud")
                    }
                }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
        }
    }

    @ViewBuilder
    private func trailingAction(for song: LibrarySong) -> some View {
        switch song {
        case .local(let track):
            Button(role: .destructive) { delete(track) } label: {
                Label("Delete", systemImage: "trash")
            }
        case .drive(let drive):
            Button { save(drive) } label: {
                Label("Save to Library", systemImage: "arrow.down.circle")
            }
            .tint(.blue)
        }
    }

    // MARK: - Actions

    @ViewBuilder
    private func offlineButton(for drive: DriveSong) -> some View {
        if DriveCache.shared.offlineIDs.contains(drive.fileID) {
            Button {
                DriveCache.shared.removeOffline(fileIDs: [drive.fileID])
            } label: {
                Label("Remove Offline Copy", systemImage: "icloud.and.arrow.up")
            }
        } else {
            Button {
                Task {
                    do {
                        try await DriveCache.shared.keepOffline(drive.driveFile)
                    } catch {
                        show("Download Failed", "Couldn't keep \"\(drive.name)\" offline: \(error.localizedDescription)")
                    }
                }
            } label: {
                Label("Keep Offline", systemImage: "arrow.down.circle")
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

    /// The only automatic sync: when signed in but there is no saved list yet. Once per sign-in,
    /// so a failure doesn't retry every time this screen appears.
    private func autoSyncIfNeeded() async {
        guard authManager.isSignedIn, driveSongs.isEmpty, !autoSyncTried else { return }
        autoSyncTried = true
        await sync.sync(context: modelContext, userInitiated: false)
    }

    private func refreshDrive() async {
        if authManager.isSignedIn {
            await sync.sync(context: modelContext)
        }
    }

    private func show(_ title: String, _ message: String) {
        alertTitle = title
        alertMessage = message
    }

    private func save(_ drive: DriveSong) {
        Task {
            do {
                try await driveModel.saveToLibrary(drive.driveFile, context: modelContext)
                show("Saved", "Saved \"\(drive.name)\" to your Library.")
            } catch {
                show("Save Failed", "Failed to save \(drive.name): \(error.localizedDescription)")
            }
        }
    }

    private func delete(_ track: Track) {
        MusicImportService.shared.deleteLocalFile(for: track)
        modelContext.delete(track)
        try? modelContext.save()
    }

    private func handleImport(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            Task {
                let (_, errors) = await MusicImportService.shared.importTracks(from: urls, into: modelContext)
                if let first = errors.first {
                    show("Import Failed", first.localizedDescription)
                }
            }
        case .failure(let error):
            show("Import Failed", error.localizedDescription)
        }
    }
}

struct SongRow: View {
    let song: LibrarySong
    let isCurrent: Bool
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 12) {
                artwork

                VStack(alignment: .leading, spacing: 2) {
                    Text(song.title)
                        .font(.body)
                        .foregroundStyle(isCurrent ? Color.accentColor : Color.primary)
                        .lineLimit(1)
                    Text(song.artist)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer()

                if FavoritesStore.shared.contains(song.favoriteID) {
                    Image(systemName: "heart.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
                if case .drive(let drive) = song {
                    availabilityIcon(for: drive.fileID)
                }
                if isCurrent {
                    Image(systemName: "waveform")
                        .foregroundStyle(Color.accentColor)
                }
            }
            .padding(.vertical, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// Saved for offline / temporarily downloaded / only in the cloud.
    @ViewBuilder
    private func availabilityIcon(for fileID: String) -> some View {
        let cache = DriveCache.shared
        if cache.offlineIDs.contains(fileID) {
            Image(systemName: "arrow.down.circle.fill").font(.caption).foregroundStyle(.green)
        } else if cache.cachedIDs.contains(fileID) {
            Image(systemName: "arrow.down.circle").font(.caption).foregroundStyle(.secondary)
        } else {
            Image(systemName: "icloud").font(.caption).foregroundStyle(.secondary)
        }
    }

    private var artworkImage: UIImage? {
        switch song {
        case .local(let track):
            return track.artworkData.flatMap { UIImage(data: $0) }
        case .drive(let drive):
            return DriveMetadataStore.shared.artworkImage(for: drive.fileID)
        }
    }

    @ViewBuilder
    private var artwork: some View {
        if let image = artworkImage {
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
                    Image(systemName: song.isDrive ? "icloud.fill" : "music.note")
                        .foregroundStyle(.white.opacity(0.8))
                )
        }
    }
}
