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

    /// Local and Drive songs merged, sorted by title, filtered by the search text.
    private var songs: [LibrarySong] {
        var all = tracks.map { LibrarySong.local($0) } + driveSongs.map { LibrarySong.drive($0) }
        let query = search.trimmingCharacters(in: .whitespaces)
        if !query.isEmpty {
            all = all.filter {
                $0.title.localizedCaseInsensitiveContains(query) || $0.artist.localizedCaseInsensitiveContains(query)
            }
        }
        return all.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    var body: some View {
        NavigationStack {
            let songs = songs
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
                                if case .drive(let drive) = song {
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
            .task {
                if authManager.isSignedIn && (driveSongs.isEmpty || sync.isStale) {
                    await sync.sync(context: modelContext)
                }
            }
            .onChange(of: authManager.isSignedIn) { _, signedIn in
                if signedIn {
                    Task { await sync.sync(context: modelContext) }
                } else {
                    sync.clear(context: modelContext)
                }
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
                if sync.isSyncing { Text("Syncing your Drive songs…") }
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

    private func isCurrent(_ song: LibrarySong) -> Bool {
        guard let current = playerViewModel.currentTrack else { return false }
        switch song {
        case .local(let track): return current.id == track.id
        case .drive(let drive): return current.driveFileID == drive.fileID
        }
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

private struct SongRow: View {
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

                if song.isDrive {
                    Image(systemName: "icloud")
                        .font(.caption)
                        .foregroundStyle(.secondary)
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
