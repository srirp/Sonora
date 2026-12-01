import SwiftUI
import SwiftData

/// Browsing state for Google Drive. Owned by LibraryView so it survives switching segments.
@MainActor
@Observable
final class DriveBrowserModel {
    var folderStack: [DriveFile] = []
    var audioFiles: [DriveFile] = []
    var folders: [DriveFile] = []
    var isLoading = false
    var errorMessage: String?
    var infoMessage: String?

    private var currentFolderID: String? { folderStack.last?.id }
    private let service = GoogleDriveService.shared
    private let auth = GoogleDriveAuthManager.shared

    func loadContent() async {
        isLoading = true
        defer { isLoading = false }

        do {
            async let folderResponse = service.listFolders(folderID: currentFolderID)
            var files: [DriveFile] = []
            var pageToken: String?
            var pages = 0
            repeat {
                let page = try await service.listAudioFiles(folderID: currentFolderID, pageToken: pageToken)
                files += page.files
                pageToken = page.nextPageToken
                pages += 1
            } while pageToken != nil && pages < 10

            audioFiles = files
            let folderList = try await folderResponse
            folders = folderList.files
        } catch {
            errorMessage = error.localizedDescription
            if error.localizedDescription.contains("Authentication") {
                await auth.signOut()
            }
        }
    }

    func open(_ folder: DriveFile) async {
        folderStack.append(folder)
        await loadContent()
    }

    func navigateUp() {
        guard !folderStack.isEmpty else { return }
        folderStack.removeLast()
        Task { await loadContent() }
    }

    func navigateToRoot() {
        guard !folderStack.isEmpty else { return }
        folderStack = []
        Task { await loadContent() }
    }

    func navigate(toDepth index: Int) {
        folderStack = Array(folderStack.prefix(index + 1))
        Task { await loadContent() }
    }

    func reset() {
        folderStack = []
        audioFiles = []
        folders = []
    }

    /// Copies a Drive song into the permanent on-device Library.
    func saveToLibrary(_ file: DriveFile, context: ModelContext) async throws {
        let cached = try await DriveCache.shared.localURL(for: file)
        // Give the copy its real name so the importer uses it as the title fallback.
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        let named = temp.appendingPathComponent(file.name.replacingOccurrences(of: "/", with: "_"))
        try FileManager.default.copyItem(at: cached, to: named)

        let (_, errors) = await MusicImportService.shared.importTracks(from: [named], into: context)
        if let error = errors.first { throw error }
    }
}

/// Google Drive browser (sign-in, folders, songs). Tapping a song plays the whole folder as a queue.
struct DriveBrowserView: View {
    @Environment(\.modelContext) private var modelContext
    @State private var authManager = GoogleDriveAuthManager.shared
    @State private var cacheRefresh = 0
    @Bindable var model: DriveBrowserModel
    var playerViewModel: PlayerViewModel

    var body: some View {
        Group {
            if authManager.isSignedIn {
                driveContent
            } else {
                signInView
            }
        }
        .navigationTitle("Drive Folders")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if authManager.isSignedIn {
                ToolbarItem(placement: .primaryAction) { accountMenu }
            }
        }
        .alert("Error", isPresented: Binding(
            get: { model.errorMessage != nil },
            set: { if !$0 { model.errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) { model.errorMessage = nil }
            if model.errorMessage?.contains("Authentication") == true {
                Button("Sign In Again") { Task { await authManager.signIn() } }
            }
        } message: {
            Text(model.errorMessage ?? "")
        }
        .alert("Saved", isPresented: Binding(
            get: { model.infoMessage != nil },
            set: { if !$0 { model.infoMessage = nil } }
        )) {
            Button("OK", role: .cancel) { model.infoMessage = nil }
        } message: {
            Text(model.infoMessage ?? "")
        }
        .task {
            if authManager.isSignedIn && model.audioFiles.isEmpty && model.folders.isEmpty {
                await model.loadContent()
            }
        }
        .onChange(of: authManager.isSignedIn) { _, signedIn in
            if signedIn {
                Task { await model.loadContent() }
            } else {
                model.reset()
            }
        }
    }

    private func toggleOffline(_ file: DriveFile) {
        if DriveCache.shared.offlineIDs.contains(file.id) {
            DriveCache.shared.removeOffline(fileIDs: [file.id])
        } else {
            Task {
                do {
                    try await DriveCache.shared.keepOffline(file)
                } catch {
                    model.errorMessage = "Couldn't keep \(file.name) offline: \(error.localizedDescription)"
                }
            }
        }
    }

    private func keepFolderOffline() {
        let files = model.audioFiles
        Task {
            let failed = await DriveCache.shared.keepOffline(files)
            if failed > 0 {
                model.errorMessage = "\(failed) song(s) couldn't be downloaded. Try again with a better connection."
            }
        }
    }

    private func save(_ file: DriveFile) async {
        do {
            try await model.saveToLibrary(file, context: modelContext)
            model.infoMessage = "Saved \"\(file.name)\" to your Library."
        } catch {
            model.errorMessage = "Failed to save \(file.name): \(error.localizedDescription)"
        }
    }

    // MARK: - Account / cache menu

    private var accountMenu: some View {
        Menu {
            if let email = authManager.userEmail {
                Text(email).font(.caption)
            }
            Divider()
            Text("Cache: \(cacheSizeText)")
            Picker("Cache limit", selection: Binding(
                get: { DriveCache.shared.limitMB },
                set: { DriveCache.shared.limitMB = $0; DriveCache.shared.trim(); cacheRefresh += 1 }
            )) {
                ForEach(DriveCache.limitOptionsMB, id: \.self) { mb in
                    Text(mb >= 1_000 ? "\(mb / 1_000) GB" : "\(mb) MB").tag(mb)
                }
            }
            Picker("Download ahead", selection: Binding(
                get: { DriveCache.shared.prefetchCount },
                set: { DriveCache.shared.prefetchCount = $0; cacheRefresh += 1 }
            )) {
                ForEach(DriveCache.aheadOptions, id: \.self) { count in
                    Text(count == 1 ? "1 song" : "\(count) songs").tag(count)
                }
            }
            Divider()
            Text("Offline: \(DriveCache.shared.offlineIDs.count) songs, \(offlineSizeText)")
            if !model.audioFiles.isEmpty {
                Button { keepFolderOffline() } label: {
                    Label("Keep This Folder Offline", systemImage: "arrow.down.circle")
                }
            }
            if !DriveCache.shared.offlineIDs.isEmpty {
                Button(role: .destructive) {
                    DriveCache.shared.removeAllOffline()
                    cacheRefresh += 1
                } label: {
                    Label("Remove All Offline Songs", systemImage: "trash")
                }
            }
            Divider()
            Button("Clear Cache") {
                DriveCache.shared.clear()
                cacheRefresh += 1
            }
            Divider()
            Button("Sign Out", role: .destructive) {
                Task { await authManager.signOut() }
            }
        } label: {
            Image(systemName: "person.circle")
        }
    }

    private var offlineSizeText: String {
        _ = cacheRefresh
        return ByteCountFormatter.string(fromByteCount: DriveCache.shared.offlineSizeBytes, countStyle: .file)
    }

    private var cacheSizeText: String {
        _ = cacheRefresh
        return ByteCountFormatter.string(fromByteCount: DriveCache.shared.sizeBytes, countStyle: .file)
    }

    // MARK: - Sign in

    private var signInView: some View {
        VStack(spacing: 24) {
            Spacer()

            Image(systemName: "cloud.fill")
                .font(.system(size: 80))
                .foregroundColor(.blue)

            VStack(spacing: 8) {
                Text("Google Drive")
                    .font(.title)
                    .fontWeight(.bold)
                Text("Connect your Google Drive to play your music from the cloud.")
                    .font(.body)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 40)
            }

            VStack(spacing: 12) {
                FeatureRow(icon: "music.note.list", title: "Browse Audio Files", description: "MP3, M4A, FLAC, WAV, OGG, AAC")
                FeatureRow(icon: "folder.fill", title: "Folder Navigation", description: "Navigate your Drive folder structure")
                FeatureRow(icon: "play.circle.fill", title: "Play a Folder", description: "Tap a song and the rest of the folder plays next")
                FeatureRow(icon: "lock.fill", title: "Secure OAuth", description: "PKCE authentication, tokens in Keychain")
            }
            .padding(.horizontal, 20)

            Spacer()

            if authManager.isAuthenticating {
                ProgressView("Signing in...")
                    .padding()
            } else {
                Button(action: { Task { await authManager.signIn() } }) {
                    Label("Sign in with Google", systemImage: "globe")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .padding(.horizontal, 40)
            }

            if let error = authManager.errorMessage {
                Text(error)
                    .font(.caption)
                    .foregroundColor(.red)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 40)
            }

            Spacer()
        }
    }

    // MARK: - Drive content

    private var driveContent: some View {
        VStack(spacing: 0) {
            breadcrumbBar
            driveList
        }
    }

    private var driveList: some View {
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

            if !model.folders.isEmpty {
                Section("Folders") {
                    ForEach(model.folders) { folder in
                        FolderRow(folder: folder) { await model.open(folder) }
                    }
                }
            }

            if !model.audioFiles.isEmpty {
                Section("Audio Files") {
                    ForEach(Array(model.audioFiles.enumerated()), id: \.element.id) { index, file in
                        AudioFileRow(
                            file: file,
                            isOffline: DriveCache.shared.offlineIDs.contains(file.id),
                            isCurrent: playerViewModel.currentTrack?.driveFileID == file.id,
                            isLoading: playerViewModel.isLoadingTrack && playerViewModel.currentTrack?.driveFileID == file.id,
                            onTap: { playerViewModel.playDrive(files: model.audioFiles, startIndex: index) },
                            onSave: { Task { await save(file) } },
                            onToggleOffline: { toggleOffline(file) }
                        )
                    }
                }
            }

            if model.folders.isEmpty && model.audioFiles.isEmpty && !model.isLoading {
                ContentUnavailableView {
                    Label("No Audio Files Here", systemImage: "music.note.list")
                } description: {
                    Text("This folder doesn't contain any supported audio files.")
                }
            }
        }
        .refreshable { await model.loadContent() }
        .overlay {
            if model.isLoading && model.audioFiles.isEmpty && model.folders.isEmpty {
                ProgressView("Loading...")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(.systemBackground).opacity(0.8))
            }
        }
    }

    /// Back button plus tappable path (My Drive > Folder > Subfolder), with full-size tap targets.
    @ViewBuilder
    private var breadcrumbBar: some View {
        if !model.folderStack.isEmpty {
            HStack(spacing: 0) {
                Button(action: { model.navigateUp() }) {
                    Label("Back", systemImage: "chevron.left")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 12)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 2) {
                        crumb("My Drive", isLast: false) { model.navigateToRoot() }
                        ForEach(Array(model.folderStack.enumerated()), id: \.element.id) { index, folder in
                            let isLast = index == model.folderStack.count - 1
                            Image(systemName: "chevron.right")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                            crumb(folder.name, isLast: isLast) { model.navigate(toDepth: index) }
                        }
                    }
                }
            }
            .background(Color(.secondarySystemBackground))
        }
    }

    private func crumb(_ title: String, isLast: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline)
                .foregroundColor(isLast ? .primary : .accentColor)
                .lineLimit(1)
                .padding(.horizontal, 8)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isLast)
    }
}

// MARK: - Supporting views

private struct FeatureRow: View {
    let icon: String
    let title: String
    let description: String

    var body: some View {
        HStack(spacing: 16) {
            Image(systemName: icon)
                .font(.title2)
                .foregroundColor(.blue)
                .frame(width: 32)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline)
                    .fontWeight(.medium)
                Text(description)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Spacer()
        }
    }
}

private struct FolderRow: View {
    let folder: DriveFile
    let action: () async -> Void

    var body: some View {
        Button(action: { Task { await action() } }) {
            HStack(spacing: 12) {
                Image(systemName: "folder.fill")
                    .font(.title2)
                    .foregroundColor(.blue)
                    .frame(width: 32)

                Text(folder.name)
                    .font(.body)
                    .foregroundColor(.primary)
                    .lineLimit(1)

                Spacer()

                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .padding(.vertical, 4)
        }
        .buttonStyle(.plain)
    }
}

private struct AudioFileRow: View {
    let file: DriveFile
    let isOffline: Bool
    let isCurrent: Bool
    let isLoading: Bool
    let onTap: () -> Void
    let onSave: () -> Void
    let onToggleOffline: () -> Void

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 12) {
                Image(systemName: "music.note")
                    .font(.title2)
                    .foregroundColor(.green)
                    .frame(width: 32)

                VStack(alignment: .leading, spacing: 2) {
                    Text(file.name)
                        .font(.body)
                        .foregroundColor(isCurrent ? .accentColor : .primary)
                        .lineLimit(1)

                    HStack(spacing: 12) {
                        Text(file.formattedSize)
                            .font(.caption)
                            .foregroundColor(.secondary)
                        if let date = file.modifiedDate {
                            Text(date, style: .date)
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                }

                Spacer()

                if isLoading {
                    ProgressView()
                        .controlSize(.small)
                } else if isCurrent {
                    Image(systemName: "waveform")
                        .font(.title3)
                        .foregroundColor(.accentColor)
                } else if isOffline {
                    Image(systemName: "arrow.down.circle.fill")
                        .foregroundColor(.green)
                }
            }
            .padding(.vertical, 4)
        }
        .buttonStyle(.plain)
        .swipeActions(edge: .trailing) {
            Button(action: onSave) {
                Label("Save to Library", systemImage: "arrow.down.circle")
            }
            .tint(.blue)
        }
        .contextMenu {
            Button(action: onToggleOffline) {
                Label(isOffline ? "Remove Offline Copy" : "Keep Offline",
                      systemImage: isOffline ? "icloud.and.arrow.up" : "arrow.down.circle")
            }
            Button(action: onSave) {
                Label("Save to Library", systemImage: "arrow.down.circle")
            }
        }
    }
}
