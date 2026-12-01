import SwiftUI
import SwiftData

/// Cloud storage integration view (Google Drive)
struct CloudView: View {
    @Environment(\.modelContext) private var modelContext
    @State private var authManager = GoogleDriveAuthManager.shared
    @State private var driveService = GoogleDriveService.shared
    @State private var currentFolderID: String? = nil
    @State private var folderStack: [DriveFile] = []
    @State private var audioFiles: [DriveFile] = []
    @State private var folders: [DriveFile] = []
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var showingError = false
    @State private var isDownloading = false
    @State private var downloadingFileID: String?
    @State private var isStreaming = false
    @State private var streamingFileID: String?

    let playerViewModel: PlayerViewModel

    var body: some View {
        NavigationStack {
            Group {
                if authManager.isSignedIn {
                    driveContent
                } else {
                    signInView
                }
            }
            .navigationTitle("Cloud")
            .toolbar {
                if authManager.isSignedIn {
                    ToolbarItem(placement: .primaryAction) {
                        Menu {
                            if let email = authManager.userEmail {
                                Text(email).font(.caption)
                            }
                            Divider()
                            Button("Sign Out", role: .destructive) {
                                Task { await authManager.signOut() }
                            }
                        } label: {
                            Image(systemName: "person.circle")
                        }
                    }
                }
            }
            .alert("Error", isPresented: $showingError) {
                Button("OK", role: .cancel) { errorMessage = nil }
                if errorMessage?.contains("Authentication") == true {
                    Button("Sign In Again") {
                        Task { await authManager.signIn() }
                    }
                }
            } message: {
                Text(errorMessage ?? "")
            }
            .task {
                if authManager.isSignedIn {
                    await loadContent()
                }
            }
            .onChange(of: authManager.isSignedIn) { _, signedIn in
                if signedIn {
                    Task { await loadContent() }
                } else {
                    currentFolderID = nil
                    folderStack = []
                    audioFiles = []
                    folders = []
                }
            }
        }
    }

    // MARK: - Sign In View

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
                Text("Connect your Google Drive to access your music library from the cloud.")
                    .font(.body)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 40)
            }

            VStack(spacing: 12) {
                FeatureRow(icon: "music.note.list", title: "Browse Audio Files", description: "MP3, M4A, FLAC, WAV, OGG, AAC")
                FeatureRow(icon: "folder.fill", title: "Folder Navigation", description: "Navigate your Drive folder structure")
                FeatureRow(icon: "arrow.down.circle.fill", title: "Download & Play", description: "Import tracks to your local library")
                FeatureRow(icon: "lock.fill", title: "Secure OAuth", description: "PKCE authentication, tokens in Keychain")
            }
            .padding(.horizontal, 20)

            Spacer()

            if authManager.isAuthenticating {
                ProgressView("Signing in...")
                    .padding()
            } else {
                Button(action: {
                    Task { await authManager.signIn() }
                }) {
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

    // MARK: - Drive Content View

    private var driveContent: some View {
        List {
            breadcrumbRow
            foldersSection
            audioSection
            emptyStateRow
        }
        .refreshable {
            await loadContent()
        }
        .overlay {
            if isLoading && audioFiles.isEmpty && folders.isEmpty {
                ProgressView("Loading...")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(.systemBackground).opacity(0.8))
            }
        }
    }

    @ViewBuilder
    private var breadcrumbRow: some View {
        if !folderStack.isEmpty {
            HStack(spacing: 4) {
                Button(action: navigateToRoot) {
                    Image(systemName: "chevron.left")
                        .font(.caption)
                        .foregroundColor(.blue)
                }
                ForEach(Array(folderStack.enumerated()), id: \.element.id) { index, folder in
                    Text(folder.name)
                        .font(.caption)
                        .foregroundColor(index == folderStack.count - 1 ? .primary : .blue)
                    if index < folderStack.count - 1 {
                        Image(systemName: "chevron.right")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                }
                Spacer()
            }
            .padding(.vertical, 4)
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
        }
    }

    @ViewBuilder
    private var foldersSection: some View {
        if !folders.isEmpty {
            Section("Folders") {
                ForEach(folders) { folder in
                    FolderRow(folder: folder) {
                        await navigateIntoFolder(folder)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var audioSection: some View {
        if !audioFiles.isEmpty {
            Section("Audio Files") {
                ForEach(audioFiles) { file in
                    AudioFileRow(
                        file: file,
                        isDownloading: isDownloading && downloadingFileID == file.id,
                        isStreaming: isStreaming && streamingFileID == file.id,
                        onDownload: { await handleFileTap(file) }
                    )
                }
            }
        }
    }

    @ViewBuilder
    private var emptyStateRow: some View {
        if folders.isEmpty && audioFiles.isEmpty && !isLoading {
            ContentUnavailableView {
                Label("No Audio Files Here", systemImage: "music.note.list")
            } description: {
                Text("This folder doesn't contain any supported audio files.")
            }
        }
    }

    // MARK: - Data Loading

    private func loadContent() async {
        isLoading = true
        defer { isLoading = false }

        do {
            async let audioTask = driveService.listAudioFiles(folderID: currentFolderID)
            async let folderTask = driveService.listFolders(folderID: currentFolderID)

            let (audioResponse, folderResponse) = try await (audioTask, folderTask)

            audioFiles = audioResponse.files
            folders = folderResponse.files
        } catch {
            errorMessage = error.localizedDescription
            showingError = true

            if error.localizedDescription.contains("Authentication") {
                await authManager.signOut()
            }
        }
    }

    // MARK: - Navigation

    private func navigateIntoFolder(_ folder: DriveFile) async {
        folderStack.append(folder)
        currentFolderID = folder.id
        await loadContent()
    }

    private func navigateToRoot() {
        currentFolderID = nil
        folderStack = []
        Task { await loadContent() }
    }

    private func navigateToFolder(at index: Int) {
        folderStack = Array(folderStack.prefix(index + 1))
        currentFolderID = folderStack[index].id
        Task { await loadContent() }
    }

    /// Handle file tap - stream audio files or download other files
    private func handleFileTap(_ file: DriveFile) async {
        if file.isAudio {
            await streamFromDrive(file)
        } else {
            await downloadAndImport(file)
        }
    }

    // MARK: - Download & Import

    private func downloadAndImport(_ file: DriveFile) async {
        downloadingFileID = file.id
        isDownloading = true

        do {
            let track = try await driveService.downloadAndImport(file: file, into: modelContext)
            // Add to model context
            modelContext.insert(track)
            try? modelContext.save()

            // Play the downloaded track
            playerViewModel.play(track: track)
        } catch {
            print("DEBUG downloadAndImport: Error: \(error)")
            errorMessage = "Failed to download \(file.name): \(error.localizedDescription)"
            showingError = true
        }

        isDownloading = false
        downloadingFileID = nil
    }

    /// Stream audio directly from Google Drive by first downloading to a local file
    /// This is necessary because AVPlayer cannot reliably stream from Google Drive's auth-protected URLs
    private func streamFromDrive(_ file: DriveFile) async {
        streamingFileID = file.id
        isStreaming = true

        do {
            // Get the streaming URL (downloads file to local storage and returns file:// URL)
            print("DEBUG streamFromDrive: Getting streaming URL for file \(file.name) (id: \(file.id))")
            let streamURL = try await driveService.getStreamingURL(for: file.id, fileName: file.name)
            print("DEBUG streamFromDrive: Resolved streaming URL: \(streamURL)")

            // Check if file exists
            if FileManager.default.fileExists(atPath: streamURL.path) {
                print("DEBUG streamFromDrive: File exists at \(streamURL.path)")
                if let attrs = try? FileManager.default.attributesOfItem(atPath: streamURL.path) {
                    print("DEBUG streamFromDrive: File size: \(attrs[.size] ?? "unknown")")
                }
            } else {
                print("DEBUG streamFromDrive: WARNING - File does NOT exist at \(streamURL.path)")
            }

            // Use the player view model to play from the local file URL
            await playerViewModel.playFromCloud(url: streamURL, trackName: file.name)

            print("DEBUG streamFromDrive: Successfully started streaming \(file.name)")

        } catch {
            print("DEBUG streamFromDrive: Error streaming \(file.name): \(error)")
            errorMessage = "Failed to stream \(file.name): \(error.localizedDescription)"
            showingError = true
        }

        isStreaming = false
        streamingFileID = nil
    }
}

// MARK: - Supporting Views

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

                VStack(alignment: .leading, spacing: 2) {
                    Text(folder.name)
                        .font(.body)
                        .foregroundColor(.primary)
                        .lineLimit(1)
                }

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
    let isDownloading: Bool
    let isStreaming: Bool
    let onDownload: () async -> Void

    var body: some View {
        Button(action: { Task { await onDownload() } }) {
            HStack(spacing: 12) {
                Image(systemName: "music.note")
                    .font(.title2)
                    .foregroundColor(.green)
                    .frame(width: 32)

                VStack(alignment: .leading, spacing: 2) {
                    Text(file.name)
                        .font(.body)
                        .foregroundColor(.primary)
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

                if isDownloading {
                    ProgressView()
                        .controlSize(.small)
                } else if isStreaming {
                    ProgressView("Streaming...")
                        .controlSize(.small)
                } else {
                    Image(systemName: file.isAudio ? "waveform" : "arrow.down.circle")
                        .font(.title3)
                        .foregroundColor(.blue)
                }
            }
            .padding(.vertical, 4)
        }
        .buttonStyle(.plain)
        .disabled(isDownloading || isStreaming)
    }
}