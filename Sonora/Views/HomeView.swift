import SwiftUI
import SwiftData

struct HomeView: View {
    @Query private var tracks: [Track]
    @Query private var driveSongs: [DriveSong]
    @Query(sort: \Playlist.dateCreated) private var playlists: [Playlist]

    var playerViewModel: PlayerViewModel
    private var history: PlayHistoryStore { PlayHistoryStore.shared }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 28) {
                    expiryBanner

                    if playerViewModel.currentTrack != nil {
                        continueCard
                    }

                    quickActions

                    let recents = resolvedRecents()
                    if !recents.isEmpty {
                        section("Recently Played") {
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(alignment: .top, spacing: 14) {
                                    ForEach(Array(recents.enumerated()), id: \.element.recent.id) { index, entry in
                                        SongTile(
                                            image: artwork(for: entry.recent, item: entry.item),
                                            title: displayTitle(entry.recent),
                                            subtitle: displayArtist(entry.recent),
                                            isDrive: entry.recent.drive != nil
                                        ) {
                                            playerViewModel.play(items: recents.map(\.item), startIndex: index)
                                        }
                                    }
                                }
                                .padding(.horizontal, 16)
                            }
                        }
                    }

                    let liked = likedSongs
                    if !playlists.isEmpty || !liked.isEmpty {
                        section("Your Playlists") {
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(alignment: .top, spacing: 14) {
                                    if !liked.isEmpty {
                                        CollectionTile(
                                            title: "Liked Songs",
                                            subtitle: "\(liked.count) songs",
                                            systemImage: "heart.fill",
                                            colors: [.pink, .red]
                                        ) {
                                            playerViewModel.play(items: liked.map(\.queueItem), startIndex: 0)
                                        }
                                        .contextMenu {
                                            Button {
                                                playerViewModel.play(
                                                    items: liked.map(\.queueItem),
                                                    startIndex: Int.random(in: liked.indices),
                                                    shuffled: true
                                                )
                                            } label: {
                                                Label("Shuffle", systemImage: "shuffle")
                                            }
                                        }
                                    }
                                    ForEach(playlists) { playlist in
                                        CollectionTile(
                                            title: playlist.name,
                                            subtitle: "\(playlist.entries.count) songs",
                                            systemImage: "music.note.list",
                                            colors: [.accentColor.opacity(0.7), .purple.opacity(0.5)]
                                        ) {
                                            play(playlist, shuffled: false)
                                        }
                                        .contextMenu {
                                            Button { play(playlist, shuffled: false) } label: {
                                                Label("Play", systemImage: "play.fill")
                                            }
                                            Button { play(playlist, shuffled: true) } label: {
                                                Label("Shuffle", systemImage: "shuffle")
                                            }
                                        }
                                    }
                                }
                                .padding(.horizontal, 16)
                            }
                        }
                    }

                    if playerViewModel.currentTrack == nil && recents.isEmpty && playlists.isEmpty {
                        welcome
                    }
                }
                .padding(.vertical, 16)
            }
            .background(Color.black.ignoresSafeArea())
            .navigationTitle(greeting)
            .toolbarColorScheme(.dark, for: .navigationBar)
        }
    }

    // MARK: - Install expiry warning

    @ViewBuilder
    private var expiryBanner: some View {
        if BuildExpiry.isExpiringSoon, let expiry = BuildExpiry.expirationDate {
            let expired = expiry <= Date()
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.title3)
                    .foregroundStyle(expired ? .red : .orange)
                VStack(alignment: .leading, spacing: 4) {
                    Text(expired ? "This install has expired" : "This install expires soon")
                        .font(.headline)
                        .foregroundStyle(.white)
                    Text("Reinstall from Xcode \(expired ? "now" : "before") \(Text(expiry, format: .dateTime.weekday().month().day().hour().minute())) to keep using SrikiPlay. Your songs and settings are kept.")
                        .font(.subheadline)
                        .foregroundStyle(.gray)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(white: 0.12), in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(expired ? Color.red : Color.orange, lineWidth: 1))
            .padding(.horizontal, 16)
        }
    }

    // MARK: - Continue listening

    @ViewBuilder
    private var continueCard: some View {
        if let track = playerViewModel.currentTrack {
            let progress = playerViewModel.duration > 0 ? min(playerViewModel.currentTime / playerViewModel.duration, 1) : 0
            VStack(alignment: .leading, spacing: 12) {
                Text(playerViewModel.isPlaying ? "Now Playing" : "Continue Listening")
                    .font(.headline)
                    .foregroundStyle(.white)

                HStack(spacing: 14) {
                    ArtworkView(image: track.artworkData.flatMap { UIImage(data: $0) },
                                size: 72, isDrive: track.driveFileID != nil)

                    VStack(alignment: .leading, spacing: 4) {
                        Text(track.title)
                            .font(.headline)
                            .foregroundStyle(.white)
                            .lineLimit(2)
                        Text(track.artist)
                            .font(.subheadline)
                            .foregroundStyle(.gray)
                            .lineLimit(1)
                    }

                    Spacer()

                    Button {
                        playerViewModel.togglePlayPause()
                    } label: {
                        if playerViewModel.isLoadingTrack {
                            ProgressView().tint(.white).frame(width: 52, height: 52)
                        } else {
                            Image(systemName: playerViewModel.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                                .font(.system(size: 52))
                                .foregroundStyle(.white)
                        }
                    }
                }

                ProgressView(value: progress)
                    .tint(.white)
            }
            .padding(16)
            .background(Color(white: 0.12), in: RoundedRectangle(cornerRadius: 16))
            .padding(.horizontal, 16)
            .contentShape(Rectangle())
            .onTapGesture { playerViewModel.isPlayerPresented = true }
        }
    }

    // MARK: - Quick actions

    private var quickActions: some View {
        let lastPlaylist = playlists.first { $0.id == playerViewModel.lastPlaylistID }
        let hasSongs = !tracks.isEmpty || !driveSongs.isEmpty

        return HStack(spacing: 12) {
            Button {
                shuffleAll()
            } label: {
                Label("Shuffle All", systemImage: "shuffle")
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.borderedProminent)
            .disabled(!hasSongs)

            Button {
                if let lastPlaylist { play(lastPlaylist, shuffled: false) }
            } label: {
                Label(lastPlaylist?.name ?? "Last Playlist", systemImage: "music.note.list")
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.bordered)
            .disabled(lastPlaylist == nil)
        }
        .padding(.horizontal, 16)
    }

    private var welcome: some View {
        VStack(spacing: 12) {
            Image(systemName: "waveform")
                .font(.system(size: 60))
                .foregroundColor(.accentColor)
            Text("Welcome to SONORA")
                .font(.title2).fontWeight(.bold)
                .foregroundColor(.white)
            Text("Add music in the Library tab and it will show up here.")
                .font(.subheadline)
                .foregroundColor(.gray)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 40)
    }

    // MARK: - Helpers

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title)
                .font(.title3).fontWeight(.bold)
                .foregroundStyle(.white)
                .padding(.horizontal, 16)
            content()
        }
    }

    private var greeting: String {
        switch Calendar.current.component(.hour, from: Date()) {
        case 5..<12: return "Good Morning"
        case 12..<18: return "Good Afternoon"
        default: return "Good Evening"
        }
    }

    private var likedSongs: [LibrarySong] {
        let all = tracks.map { LibrarySong.local($0) } + driveSongs.map { LibrarySong.drive($0) }
        return all
            .filter { FavoritesStore.shared.contains($0.favoriteID) }
            .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    private func shuffleAll() {
        let songs = tracks.map { LibrarySong.local($0) } + driveSongs.map { LibrarySong.drive($0) }
        guard !songs.isEmpty else { return }
        playerViewModel.play(items: songs.map(\.queueItem), startIndex: Int.random(in: songs.indices), shuffled: true)
    }

    private func play(_ playlist: Playlist, shuffled: Bool) {
        let items = playlist.queueItems(localTracks: tracks).map(\.item)
        guard !items.isEmpty else { return }
        playerViewModel.playPlaylist(
            playlist, items: items,
            startIndex: shuffled ? Int.random(in: items.indices) : 0,
            shuffled: shuffled
        )
    }

    /// History entries that can still be played (a deleted local song is dropped).
    private func resolvedRecents() -> [(recent: RecentPlay, item: QueueItem)] {
        let byID = Dictionary(tracks.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return history.items.prefix(20).compactMap { recent in
            if let drive = recent.drive {
                let file = drive.file
                return (recent, QueueItem(track: .driveTrack(from: file), file: file))
            }
            if let track = byID[recent.id] {
                return (recent, QueueItem(track: track, file: nil))
            }
            return nil
        }
    }

    private func displayTitle(_ recent: RecentPlay) -> String {
        recent.drive.flatMap { DriveMetadataStore.shared.metadata(for: $0.id)?.title } ?? recent.title
    }

    private func displayArtist(_ recent: RecentPlay) -> String {
        recent.drive.flatMap { DriveMetadataStore.shared.metadata(for: $0.id)?.artist } ?? recent.artist
    }

    private func artwork(for recent: RecentPlay, item: QueueItem) -> UIImage? {
        if let drive = recent.drive {
            return DriveMetadataStore.shared.artworkImage(for: drive.id)
        }
        return item.track.artworkData.flatMap { UIImage(data: $0) }
    }
}

// MARK: - Tiles

private struct ArtworkView: View {
    let image: UIImage?
    let size: CGFloat
    let isDrive: Bool

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                Rectangle()
                    .fill(Color.gray.opacity(0.3))
                    .overlay(
                        Image(systemName: isDrive ? "icloud.fill" : "music.note")
                            .font(.system(size: size * 0.35))
                            .foregroundStyle(.white.opacity(0.8))
                    )
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }
}

private struct SongTile: View {
    let image: UIImage?
    let title: String
    let subtitle: String
    let isDrive: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 6) {
                ArtworkView(image: image, size: 130, isDrive: isDrive)
                Text(title)
                    .font(.subheadline).fontWeight(.medium)
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.gray)
                    .lineLimit(1)
            }
            .frame(width: 130, alignment: .leading)
        }
        .buttonStyle(.plain)
    }
}

private struct CollectionTile: View {
    let title: String
    let subtitle: String
    let systemImage: String
    let colors: [Color]
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 6) {
                RoundedRectangle(cornerRadius: 10)
                    .fill(LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing))
                    .frame(width: 130, height: 130)
                    .overlay(
                        Image(systemName: systemImage)
                            .font(.system(size: 40))
                            .foregroundStyle(.white.opacity(0.9))
                    )
                Text(title)
                    .font(.subheadline).fontWeight(.medium)
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.gray)
            }
            .frame(width: 130, alignment: .leading)
        }
        .buttonStyle(.plain)
    }
}
