# Sonora

A personal music player for iPhone, built with SwiftUI. It plays music stored on the device and music in your own Google Drive, with an equalizer tuned for listening in the car.

## Features

- **One Library** for imported songs and Google Drive songs, with search, shuffle all, sorting by title, and tags/artwork read from the files
- **Google Drive**: browse folders, play a whole folder hands-free, "Keep Offline" for songs, playlists and folders
- **Smart caching**: Drive songs download just before they play, the next few are prefetched (works on slow connections, with retries), and a size-limited cache cleans itself
- **Playlists** that mix device and Drive songs, plus **Liked Songs**
- **Player**: queue (play next, add to queue, reorder), shuffle, repeat, sleep timer, resume where you left off
- **Sound**: 10-band equalizer with bass/treble, presets (including Car), volume normalization and a limiter
- **Lock screen / car controls**: play, pause, next, previous and seek, plus interruption and route-change handling
- **Home** with Continue Listening, quick actions, recently played and playlists
- **Search** across the device, Drive and playlists, plus YouTube search (plays in YouTube's own embedded player; nothing is downloaded)

## Requirements

- Xcode 16 or later, iOS 18.4+
- A Google Cloud project with the **Google Drive API** enabled and an **iOS OAuth client**

## Setup

1. Open `Sonora.xcodeproj`.
2. Google sign-in: create an iOS OAuth client in Google Cloud Console (bundle ID `com.sriki.Sonora`, or your own). Put its client ID in `Sonora/GoogleDriveAuthManager.swift` (`clientID`, `redirectURI`) and its reversed form in `Config/Info.plist` (`CFBundleURLSchemes`).
3. YouTube search (optional): enable **YouTube Data API v3**, create an API key, restrict it to the app's bundle ID, and paste it in the app under Search → YouTube → Add API Key. It is stored in the Keychain, never in the repo.
4. Select your team under Signing & Capabilities and run.

## Project layout

| Path | What it holds |
| --- | --- |
| `Sonora/PlaybackEngine.swift` | `AVAudioEngine` playback: player → EQ → limiter, interruptions, lock-screen commands |
| `Sonora/PlayerViewModel.swift` | Queue, shuffle, repeat, sleep timer, session restore |
| `Sonora/DriveCache.swift` | Drive downloads, prefetch, retry/resume, eviction, offline storage |
| `Sonora/GoogleDrive*.swift` | OAuth (PKCE, tokens in Keychain) and the Drive API |
| `Sonora/EqualizerSettings.swift`, `LoudnessAnalyzer.swift` | EQ state and loudness normalization |
| `Sonora/Playlist.swift`, `DriveSong.swift`, `Track.swift` | SwiftData models |
| `Sonora/Views/` | SwiftUI screens |
| `SonoraTests/` | Unit tests for queue/shuffle/repeat, models, EQ and normalization math |
| `Config/Info.plist` | Background audio mode and the Google URL scheme |

## Notes

- Debug logging goes through `debugLog`, which is compiled out of release builds and never logs tokens or codes.
- Not implemented yet: CarPlay browsing screen (needs Apple's CarPlay audio entitlement), gapless playback, crossfade.
