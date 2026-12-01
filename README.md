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

## Run Sonora on your own iPhone

You build the app yourself with Xcode and your own free accounts. Nothing is shared with anyone else: your music stays in your own Google Drive and on your phone.

**You need:** a Mac with Xcode 16+, an iPhone on iOS 18.4+ with a cable, a free Apple ID, and a Google account.

### 1. Get the code
```
git clone <this repo>
open Sonora.xcodeproj
```

### 2. Create a Google sign-in (free, about 10 minutes)
1. Go to <https://console.cloud.google.com> and create a new project.
2. **APIs & Services → Library**: enable **Google Drive API**.
3. **APIs & Services → OAuth consent screen**: choose **External**, fill in an app name and your email. Under **Test users**, add **your own Google account**. (While the app is in "Testing", only listed test users can sign in.)
4. **APIs & Services → Credentials → Create credentials → OAuth client ID**: type **iOS**, and for **Bundle ID** use the same ID you choose in step 3 below. Copy the **Client ID** (it looks like `123456789012-abcdef….apps.googleusercontent.com`).

### 3. Add your settings
```
cp Config/Local.xcconfig.example Config/Local.xcconfig
```
Edit `Config/Local.xcconfig`:
- `BUNDLE_ID`: any unique ID for your Apple account, e.g. `com.yourname.Sonora`. It must match the bundle ID in your Google client.
- `GOOGLE_CLIENT_ID_PREFIX`: your Client ID **without** the `.apps.googleusercontent.com` ending.
- Leave `DEVELOPMENT_TEAM` empty.

`Local.xcconfig` is required (the shared defaults are placeholders) and is ignored by git, so your settings never get committed.

### 4. Sign and run
1. In Xcode: select the **Sonora** target → **Signing & Capabilities** → choose your **Personal Team**. (Xcode edits the project file for this; don't commit that change.)
2. On the iPhone: **Settings → Privacy & Security → Developer Mode → On**, then restart when asked.
3. Connect the iPhone, pick it as the run destination, press **Run**.
4. First launch only: **Settings → General → VPN & Device Management →** your Apple ID **→ Trust**.
5. In the app open **Library → Connect Google Drive**. Google will say the app isn't verified: tap **Advanced → Go to … (unsafe)** and allow access. It's your own project, so this is expected.

### Every 7 days
A free Apple ID only signs apps for 7 days, and Google also asks you to sign in again every 7 days while the project is in "Testing". Press **Run** in Xcode again to reinstall (your songs and settings are kept) and sign in to Drive again if asked. Sonora shows a banner on Home and sends a notification a day before the install expires. Connecting the iPhone over Wi-Fi (Xcode → Window → Devices and Simulators → "Connect via network") saves needing the cable.

### Troubleshooting
| Problem | Fix |
| --- | --- |
| "Failed to register bundle identifier" | Someone already used that ID; change `BUNDLE_ID` |
| "Google sign-in isn't set up for this build" | `GOOGLE_CLIENT_ID_PREFIX` is missing in `Local.xcconfig` |
| Google error `redirect_uri_mismatch` | The bundle ID in your Google iOS client must equal `BUNDLE_ID` exactly |
| Google error `access_denied` / "app not verified" | Add your Google account under OAuth consent screen → Test users |
| App won't open, "Unable to verify" | The 7 days ended; press Run again |

### Optional: YouTube search
Enable **YouTube Data API v3** in the same Google project, create an **API key**, restrict it to your bundle ID, and paste it in the app under **Search → YouTube → Add API Key**. It is stored in the iPhone's Keychain, never in the repo.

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
| `Config/Shared.xcconfig`, `Local.xcconfig.example` | Per-person settings: bundle ID, Google client ID |
| `Config/Info.plist` | Background audio mode and the Google URL scheme (filled in from the xcconfig) |

## Notes

- Debug logging goes through `debugLog`, which is compiled out of release builds and never logs tokens or codes.
- Not implemented yet: CarPlay browsing screen (needs Apple's CarPlay audio entitlement), gapless playback, crossfade.
