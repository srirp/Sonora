import SwiftUI
import SwiftData
import UniformTypeIdentifiers

/// Host for the on-device Library and Google Drive, switched by a segmented control.
struct LibraryView: View {
    enum Source: String, CaseIterable, Identifiable {
        case device = "On Device"
        case drive = "Drive"
        var id: String { rawValue }
    }

    var playerViewModel: PlayerViewModel

    @State private var source: Source = .device
    @State private var driveModel = DriveBrowserModel()

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("Source", selection: $source) {
                    ForEach(Source.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)

                switch source {
                case .device:
                    OnDeviceView(playerViewModel: playerViewModel)
                case .drive:
                    DriveBrowserView(model: driveModel, playerViewModel: playerViewModel)
                }
            }
            .navigationTitle("Library")
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}

private struct OnDeviceView: View {
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \Track.title) private var tracks: [Track]

    var playerViewModel: PlayerViewModel

    @State private var isImporterPresented = false
    @State private var importError: String?

    var body: some View {
        Group {
                if tracks.isEmpty {
                    ContentUnavailableView {
                        Label("No Music Yet", systemImage: "music.note.list")
                    } description: {
                        Text("Import songs from the Files app to get started.")
                    } actions: {
                        Button("Import Music") { isImporterPresented = true }
                            .buttonStyle(.borderedProminent)
                    }
                } else {
                    List {
                        ForEach(Array(tracks.enumerated()), id: \.element.id) { index, track in
                            TrackRow(track: track)
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    playerViewModel.play(tracks: tracks, startIndex: index)
                                }
                        }
                        .onDelete(perform: deleteTracks)
                    }
                }
            }
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        print("DEBUG: + button tapped")
                        isImporterPresented = true
                    } label: {
                        Image(systemName: "plus")
                    }
                }
            }
            .fileImporter(
                isPresented: $isImporterPresented,
                allowedContentTypes: [.audio],
                allowsMultipleSelection: true
            ) { result in
                print("DEBUG: fileImporter triggered")
                handleImport(result)
            }
            .alert("Import Failed", isPresented: Binding(
                get: { importError != nil },
                set: { if !$0 { importError = nil } }
            )) {
                Button("OK", role: .cancel) { importError = nil }
            } message: {
                Text(importError ?? "")
            }
    }

    private func handleImport(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            Task {
                print("DEBUG: importing \(urls.count) files")
                let (_, errors) = await MusicImportService.shared
                    .importTracks(from: urls, into: modelContext)
                if let first = errors.first {
                    importError = first.localizedDescription
                }
            }
        case .failure(let error):
            importError = error.localizedDescription
        }
    }

    private func deleteTracks(offsets: IndexSet) {
        print("DEBUG: deleteTracks called with \(offsets)")
        for index in offsets {
            let track = tracks[index]
            MusicImportService.shared.deleteLocalFile(for: track)
            modelContext.delete(track)
        }
        try? modelContext.save()
    }
}

private struct TrackRow: View {
    let track: Track

    var body: some View {
        HStack(spacing: 12) {
            artwork

            VStack(alignment: .leading, spacing: 2) {
                Text(track.title)
                    .font(.body)
                    .lineLimit(1)
                Text(track.artist)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer()

            Text(format(track.duration))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private var artwork: some View {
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
                        .foregroundStyle(.white.opacity(0.8))
                )
        }
    }

    private func format(_ time: TimeInterval) -> String {
        guard time.isFinite, time > 0 else { return "--:--" }
        let minutes = Int(time) / 60
        let seconds = Int(time) % 60
        return String(format: "%d:%02d", minutes, seconds)
    }
}