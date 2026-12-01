import SwiftUI
import WebKit

// MARK: - Embedded player

/// YouTube's own embedded player. It must stay visible, and it stops when the app is backgrounded
/// or the phone is locked (YouTube doesn't allow background playback in embeds).
private struct YouTubeEmbedView: UIViewRepresentable {
    let videoID: String

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.isOpaque = false
        webView.backgroundColor = .black
        webView.scrollView.isScrollEnabled = false

        let html = """
        <!doctype html>
        <html><head>
        <meta name="viewport" content="width=device-width, initial-scale=1, maximum-scale=1">
        <style>html,body{margin:0;background:#000;height:100%}iframe{border:0;width:100%;height:100%}</style>
        </head><body>
        <iframe src="https://www.youtube.com/embed/\(videoID)?playsinline=1&autoplay=1&rel=0&modestbranding=1"
          allow="autoplay; encrypted-media; picture-in-picture" allowfullscreen
          referrerpolicy="strict-origin-when-cross-origin"></iframe>
        </body></html>
        """
        // YouTube asks embedding apps to identify themselves with a Referer derived from the bundle ID.
        let origin = "https://\((Bundle.main.bundleIdentifier ?? "sonora.app").lowercased())"
        webView.loadHTMLString(html, baseURL: URL(string: origin))
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {}

    static func dismantleUIView(_ webView: WKWebView, coordinator: ()) {
        // Stop playback when the sheet closes.
        webView.loadHTMLString("", baseURL: nil)
    }
}

struct YouTubePlayerSheet: View {
    let video: YouTubeVideo
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 16) {
                YouTubeEmbedView(videoID: video.id)
                    .aspectRatio(16 / 9, contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 12))

                VStack(alignment: .leading, spacing: 4) {
                    Text(video.title)
                        .font(.headline)
                    Text(video.channel)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }

                Link(destination: video.watchURL) {
                    Label("Open in YouTube", systemImage: "arrow.up.right.square")
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.bordered)

                Text("Plays in YouTube's player, so it pauses if you leave the app or lock the phone. Equalizer and queue don't apply.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Spacer()
            }
            .padding(16)
            .navigationTitle("YouTube")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .presentationDetents([.large])
    }
}

// MARK: - API key

struct YouTubeKeySheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var key = ""
    var onSaved: () -> Void

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    SecureField("API key", text: $key)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } footer: {
                    Text("""
                    Create a key in Google Cloud Console: enable "YouTube Data API v3" for your project, then \
                    Credentials → Create credentials → API key (restrict it to this app's bundle ID). \
                    The key is stored in this device's Keychain. Each search uses 100 of the 10,000 free daily quota units.
                    """)
                }

                if YouTubeService.shared.hasKey {
                    Section {
                        Button("Remove Saved Key", role: .destructive) {
                            YouTubeService.shared.saveKey("")
                            onSaved()
                            dismiss()
                        }
                    }
                }
            }
            .navigationTitle("YouTube API Key")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        YouTubeService.shared.saveKey(key)
                        onSaved()
                        dismiss()
                    }
                    .disabled(key.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
    }
}
