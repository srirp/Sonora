import SwiftUI

/// Now Playing + Up Next. Tap to jump, drag to reorder, swipe to remove.
struct QueueView: View {
    @Bindable var playerViewModel: PlayerViewModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            let upcoming = playerViewModel.upcoming
            List {
                if let current = playerViewModel.currentTrack {
                    Section("Now Playing") {
                        QueueRow(track: current, highlight: true)
                    }
                }

                Section {
                    ForEach(Array(upcoming.enumerated()), id: \.offset) { offset, track in
                        Button {
                            playerViewModel.jump(toUpcoming: offset)
                        } label: {
                            QueueRow(track: track, highlight: false)
                        }
                        .buttonStyle(.plain)
                    }
                    .onDelete { playerViewModel.removeUpcoming(at: $0) }
                    .onMove { playerViewModel.moveUpcoming(from: $0, to: $1) }
                } header: {
                    Text("Up Next (\(upcoming.count))")
                } footer: {
                    if playerViewModel.repeatMode == .all {
                        Text("Repeat is on: the queue starts over after the last song.")
                    }
                }
            }
            .overlay {
                if playerViewModel.currentTrack == nil {
                    ContentUnavailableView("Nothing Playing", systemImage: "music.note")
                }
            }
            .navigationTitle("Queue")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { EditButton() }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

private struct QueueRow: View {
    let track: Track
    let highlight: Bool

    var body: some View {
        HStack(spacing: 12) {
            artwork
            VStack(alignment: .leading, spacing: 2) {
                Text(track.title)
                    .font(.body)
                    .foregroundStyle(highlight ? Color.accentColor : Color.primary)
                    .lineLimit(1)
                Text(track.artist)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            if highlight {
                Image(systemName: "waveform").foregroundStyle(Color.accentColor)
            } else if track.driveFileID != nil {
                Image(systemName: "icloud").font(.caption).foregroundStyle(.secondary)
            }
        }
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private var artwork: some View {
        if let data = track.artworkData, let image = UIImage(data: data) {
            Image(uiImage: image)
                .resizable()
                .scaledToFill()
                .frame(width: 40, height: 40)
                .clipShape(RoundedRectangle(cornerRadius: 6))
        } else {
            RoundedRectangle(cornerRadius: 6)
                .fill(Color.gray.opacity(0.3))
                .frame(width: 40, height: 40)
                .overlay(Image(systemName: "music.note").foregroundStyle(.white.opacity(0.8)))
        }
    }
}
