<div align="center">

<img src="Design/AppIcon-1024.png" width="136" height="136" alt="Cloud Gallery App Icon" />

# ☁️🖼️ Cloud Gallery

### *Your cloud photos, unified like Apple Photos — streamed straight to your Mac, never hoarded on disk.*

<p>
  <img src="https://img.shields.io/badge/macOS-14%2B%20%7C%2026%20Liquid%20Glass-007AFF?style=for-the-badge&logo=apple&logoColor=white" alt="macOS 14+ & macOS 26 Liquid Glass" />
  <img src="https://img.shields.io/badge/Swift-5.9%2B%20Pure%20Native-F05138?style=for-the-badge&logo=swift&logoColor=white" alt="Swift 5.9+" />
  <img src="https://img.shields.io/badge/Homebrew-Formula%20%26%20Cask-FBB040?style=for-the-badge&logo=homebrew&logoColor=black" alt="Homebrew Formula & Cask" />
  <img src="https://img.shields.io/badge/Updates-In--App%20Auto--Install-34C759?style=for-the-badge" alt="In-App Auto-Install Updates" />
</p>

**[🎬 Visual Tour](#-visual-tour)** • **[🍺 Install](#-install--quick-start)** • **[✨ Features](#-whats-inside)** • **[☁️ Cloud Setup](#️-connecting-your-clouds)** • **[🔍 Search](#-power-search-syntax)** • **[🏗️ Architecture](#️-architecture-blueprint)**

</div>

---

## 🎬 Visual Tour

https://github.com/user-attachments/assets/a596d13a-ad91-40ae-be39-24a7a7db6527

---

## 🌌 The Idea: A Cloud-Native Darkroom

Most photo apps force a painful choice: **download gigabytes** of duplicates onto your SSD, or squint through sluggish web drives.

**Cloud Gallery** bridges **OneDrive**, **Google Drive**, **Dropbox**, **iCloud Drive**, and **local Mac folders** into a single fluid SwiftUI timeline that feels right at home on macOS — complete with **Live Photo streaming**, **on-device Vision face grouping**, **clustered Places maps**, **lossless video trimming**, **macOS 26 Liquid Glass**, and **one-click in-app auto-updates**.

> 🫧 **Stream, don't hoard.** Full-resolution photos load straight into RAM and vanish when you swipe past. Videos and Live Photos stream on demand via ranged `AVPlayer` requests over ephemeral sessions — **zero URL cache**, **zero surprise disk bloat**.

---

## 🍺 Install & Quick Start

**Requirements:** macOS 14+ • Zero third-party Swift dependencies

### ⚡ Option 1: One-Line Installer *(No Homebrew Needed)*

Downloads the latest DMG from GitHub Releases, verifies the SHA-256 checksum, installs `CloudGallery.app` into `/Applications`, and clears Gatekeeper quarantine:

```bash
curl -fsSL https://raw.githubusercontent.com/balshaansingh29/CloudGallery/main/Scripts/install.sh | bash
```

### 🍺 Option 2: Homebrew Formula *(One-Liner — Builds from Source → `/Applications` + `cloud-gallery` CLI)*

```bash
brew tap balshaansingh29/tap && brew trust balshaansingh29/tap && brew install --formula balshaansingh29/tap/cloud-gallery && ditto "$(brew --prefix)/opt/cloud-gallery/CloudGallery.app" /Applications/CloudGallery.app
```

Installs into `/Applications/CloudGallery.app` and links `cloud-gallery` in your `PATH` (also copies into `/Applications` automatically on first `cloud-gallery` launch if missing).

### 🍻 Option 3: Homebrew Cask *(One-Liner — Pre-Built DMG → `/Applications`)*

```bash
brew tap balshaansingh29/tap && brew trust balshaansingh29/tap && brew install --cask --no-quarantine balshaansingh29/tap/cloud-gallery
```

*(Upgrade anytime with `brew upgrade cloud-gallery` or `brew upgrade --cask cloud-gallery`.)*

### 📦 Option 4: Direct DMG Download

Download the latest `CloudGallery.dmg` directly from [**GitHub Releases**](https://github.com/balshaansingh29/CloudGallery/releases/latest) and drag **Cloud Gallery** to **Applications** (right-click → **Open** on first launch).

### 🔄 In-App Auto-Update *(Built Into All Installs)*

Once installed, Cloud Gallery checks GitHub Releases directly from **Cloud Gallery → Check for Updates…** or **Settings (`⌘,`) → About**:
- 📡 Checks `releases/latest` automatically (or on demand)
- 🔐 Downloads the DMG with live progress and verifies SHA-256 integrity
- ⚡ Swaps `CloudGallery.app` in place and **relaunches automatically** — no manual DMG dragging

*(Optional: enable **"Automatically download and install updates"** in **Settings → About** for hands-free updates.)*

### 🛠️ Option 5: Build from Source

```bash
# 1️⃣ Run directly in Xcode
open Package.swift   # Select "CloudGallery" scheme → ⌘R

# 2️⃣ Or launch straight from Terminal
swift run

# 3️⃣ Build a signed .app bundle (compiles layered macOS 26 icon if Xcode 26 is present)
./Scripts/build-app.sh && open CloudGallery.app

# 4️⃣ Package a drag-to-Applications DMG
./Scripts/make-dmg.sh
```

> 💡 **Instant Test Drive:** **Folder on this Mac** works out of the box with zero configuration — point it at any photo folder (or your already-synced OneDrive / Google Drive / Dropbox / iCloud Drive folder) to explore the full UI immediately.

---

## ✨ What's Inside

<table>
  <tr>
    <td width="50%" valign="top">
      <h3>🌊 Stream-First Engine</h3>
      <ul>
        <li>⚡ <b>Ephemeral memory viewing</b> — next photo pre-fetches quietly; current photo frees on move</li>
        <li>🎬 <b>Ranged video & Live Photo streaming</b> — instant playback via <code>AVPlayer</code></li>
        <li>🔄 <b>Incremental delta sync</b> — OneDrive delta, Drive changes feed, Dropbox cursor</li>
        <li>⏱️ <b>Smart auto-refresh</b> — cloud sources refresh every 5 min &amp; on foreground</li>
        <li>💾 <b>Tiny metadata catalog</b> — <code>catalog.json</code> + capped thumbnail cache you control</li>
      </ul>
    </td>
    <td width="50%" valign="top">
      <h3>🧬 On-Device Intelligence</h3>
      <ul>
        <li>👤 <b>People (Apple Vision)</b> — groups faces locally from cached thumbnails; rename or merge</li>
        <li>🗺️ <b>Places &amp; Map</b> — off-main-thread clustering + <code>CLGeocoder</code> city names</li>
        <li>👯 <b>Zero-Download Deduper</b> — compares kind, byte size, pixels &amp; timestamps</li>
        <li>🎞️ <b>Live Photo Pairing</b> — merges matching <code>.HEIC</code>/<code>.JPG</code> + <code>.MOV</code> (&lt; 40 MB)</li>
        <li>🗂️ <b>Smart Sidebar</b> — auto-folded folder tree, Smart Albums &amp; custom <b>My Albums</b></li>
      </ul>
    </td>
  </tr>
  <tr>
    <td width="50%" valign="top">
      <h3>🎨 Darkroom &amp; Studio</h3>
      <ul>
        <li>🪄 <b>Photo Editor</b> — Auto-Enhance, Exposure, Contrast, Saturation, Highlights/Shadows, Warmth, Sharpness, Vignette, Filters</li>
        <li>📐 <b>Geometry</b> — Aspect-ratio crop, rotate &amp; flip while preserving EXIF &amp; GPS</li>
        <li>✂️ <b>Lossless Video Trim</b> — slice clips without re-encoding</li>
        <li>🛡️ <b>Safe Saving</b> — <i>Save as Copy</i> by default, or atomic <i>Replace Original…</i> (old file → Trash)</li>
      </ul>
    </td>
    <td width="50%" valign="top">
      <h3>🫧 Liquid Glass &amp; Fluid Motion</h3>
      <ul>
        <li>🪟 <b>macOS 26 Liquid Glass</b> — native <code>glassEffect</code> controls, Clear ↔ Frosted slider &amp; accent tint</li>
        <li>🧊 <b>Graceful Fallback</b> — automatic system blur materials on macOS 14–15</li>
        <li>🧲 <b>Interruptible Springs</b> — 1:1 swipe tracking, velocity-aware snap &amp; rubber-band edges</li>
        <li>👁️ <b>Force Touch / Space Peek</b> — instant large preview with arrow-key scrubbing</li>
        <li>🚀 <b>Self-Updating</b> — built-in GitHub Releases downloader with SHA-256 verify &amp; auto-relaunch</li>
      </ul>
    </td>
  </tr>
</table>

---

## ☁️ Connecting Your Clouds

### 🟢 Option A: One-Click Synced Folders *(Recommended — Zero Setup)*

Open **Settings (`⌘,`) → Sources → Add from this Mac**.  
If OneDrive, Google Drive, Dropbox, or iCloud Drive is installed on your Mac, Cloud Gallery detects its folder automatically — just click **Add**.

- ✅ No API keys, no OAuth app registration, no extra logins
- ✅ Works seamlessly with *Files On-Demand* (listed without downloading until opened)
- ✅ Full support for in-place **Edit**, **Trim**, **Move to Trash**, and Finder drag-out

---

### 🔐 Option B: Direct Cloud API Streaming *(OAuth 2.0 + PKCE)*

Want pure cloud streaming with **zero local sync client**? Flip `AppConfig.enableAPISignIn = true` in [`Core/Config.swift`](Sources/CloudGallery/Core/Config.swift) and supply client IDs via environment variables or `UserDefaults`. Tokens stay locked in your macOS **Keychain** and refresh automatically.

<details>
<summary>🟦 <b>OneDrive</b> — <code>ONEDRIVE_CLIENT_ID</code></summary>

1. Open [Azure Portal](https://portal.azure.com) → **App registrations** → **New registration**.
2. Supported account types: **Personal Microsoft accounts** (or any directory + personal).
3. **Authentication** → Add platform **Mobile and desktop applications** → redirect URI `msauth.com.cloudgallery.app://auth` → enable **Allow public client flows**.
4. **API permissions** → Microsoft Graph (Delegated): `Files.Read`, `User.Read`, `offline_access`.
5. Copy the **Application (client) ID**.

</details>

<details>
<summary>🟩 <b>Google Drive</b> — <code>GOOGLE_CLIENT_ID</code></summary>

1. Open [Google Cloud Console](https://console.cloud.google.com) → create project → enable **Google Drive API**.
2. **OAuth consent screen**: External, add yourself as a test user, add scope `…/auth/drive.readonly`.
3. **Credentials** → **Create credentials** → **OAuth client ID** → type **iOS**, bundle ID `com.cloudgallery.app`.
4. Copy the client ID (`…apps.googleusercontent.com`).  
   *(Note: `drive.readonly` is a restricted scope — personal Testing mode tokens expire after 7 days unless verified.)*

</details>

<details>
<summary>🟪 <b>Dropbox</b> — <code>DROPBOX_APP_KEY</code></summary>

1. Open [Dropbox App Console](https://www.dropbox.com/developers/apps) → **Create app** → Scoped access → **Full Dropbox**.
2. **Permissions**: `files.metadata.read`, `files.content.read`, `account_info.read` → **Submit**.
3. **Settings** → add redirect URI `cloudgallery://dropbox-auth`.
4. Copy the **App key**.

</details>

---

## 🔍 Power Search Syntax

Combine plain keywords with live-suggested smart tokens right in the search bar:

| Token | Matches | Example |
| :--- | :--- | :--- |
| `type:` | Media kind (`photo`, `video`, `live`) | `type:live` |
| `is:` | Smart states (`favorite`, `live`, `screenshot`) | `is:favorite` |
| `has:` | Metadata presence (`location`, `gps`) | `has:location` |
| `year:` | Capture year | `year:2024` |
| `after:` / `before:` | Date bounds (`yyyy-MM-dd`) | `after:2024-01-31 before:2024-06-01` |
| `in:` | Folder path substring | `in:Camera` |
| `ext:` | File extension | `ext:heic` |
| `size:` | File size threshold (`>`, `<` in `b`, `kb`, `mb`, `gb`) | `size:>5mb size:<50mb` |

---

## ⌨️ Keyboard & Trackpad Mastery

| Action | Shortcut / Gesture |
| :--- | :--- |
| 🔍 **Peek Preview** | `Space` or **Force Touch** (firm press) on any thumbnail |
| 🧭 **Navigate / Extend Selection** | `←` `→` `↑` `↓` and `⇧` + Arrows |
| 🖼️ **Open Viewer / Clear Selection** | `Return` to open • `Esc` to clear |
| 🎞️ **Play Live Photo / Video** | Hover `LIVE` badge or press & hold photo • `Space` in viewer |
| ➕ **Add Source / New Album** | `⇧⌘N` (Add Source) • `⌥⌘N` (New Album) |
| ☑️ **Select All / Zoom Grid** | `⌥⌘A` (Select All) • `⌘+` / `⌘-` (Thumbnail Size) |
| 🔄 **Sync All Sources** | `⌘R` |
| 📤 **Export / Move to Trash** | `⇧⌘E` (Export…) • `⌘⌫` (Move to Trash) |
| ⚙️ **Preferences** | `⌘,` |

---

## 🏗️ Architecture Blueprint

Pure SwiftUI + `@Observable`, zero external packages, clean separation between providers, caching, updater, intelligence, and glass UI:

```text
CloudGallery/
├── 🍺 Formula/
│   └── cloud-gallery.rb            Homebrew Formula (builds from source, installs CLI + .app)
├── 🍻 Casks/
│   └── cloud-gallery.rb            Homebrew Cask (pre-built DMG; both synced in balshaansingh29/homebrew-tap)
├── 🎨 Design/
│   ├── AppIcon.icon                Layered Icon Composer icon (Default/Dark/Clear/Tinted)
│   ├── AppIcon-1024.png            Hero app icon PNG
│   └── promo.mp4                   Full HD promo video with audio
├── 🛠️ Scripts/
│   ├── install.sh                  One-line curl installer (latest DMG + SHA-256 verify)
│   ├── build-app.sh                Release .app bundle builder + actool icon compiler
│   └── make-dmg.sh                 DMG packager
└── Sources/CloudGallery/
    ├── 🚀 App/
    │   └── CloudGalleryApp.swift   Entry point, macOS menus, update sheet, Settings scene
    ├── 🧠 Core/
    │   ├── Models.swift            Account, MediaItem, Album, CloudProvider protocol
    │   ├── Config.swift            OAuth endpoints, client ID lookup, app support paths
    │   ├── Auth.swift              Keychain storage, PKCE sign-in, auto-refreshing TokenManager
    │   ├── HTTP.swift              Authenticated client (401 refresh, 429/5xx backoff)
    │   ├── Caching.swift           Memory + bounded disk thumbnail cache, original streaming
    │   ├── LibraryStore.swift      @Observable brain: sync orchestration, indexing, persistence
    │   ├── Search.swift            Tokenized query parser & live filter engine
    │   ├── Insights.swift          On-device Vision face grouping & CLGeocoder city naming
    │   ├── Duplicates.swift        Zero-download duplicate detection & keeper suggestions
    │   ├── ImageEditing.swift      CoreImage photo pipeline & AVFoundation lossless video trim
    │   ├── Sharing.swift           System Share Sheet & temporary export cleanup
    │   └── Updater.swift           GitHub Releases checker, SHA-256 verifier & auto-installer
    ├── ☁️ Providers/
    │   ├── OneDriveProvider.swift  Microsoft Graph delta sync & streaming
    │   ├── GoogleDriveProvider.swift Drive v3 changes feed & streaming
    │   ├── DropboxProvider.swift   Dropbox cursor sync & ranged streaming
    │   └── LocalFolderProvider.swift Parallel local EXIF/GPS & synced-folder scanner
    └── 🪟 UI/
        ├── ContentView.swift       Sidebar, Smart Albums, Places, People, Albums tree
        ├── GalleryGridView.swift   Virtualized grid, drag-to-album, selection bar, keyboard nav
        ├── ViewerView.swift        Full-size viewer, Live Photo playback, info inspector
        ├── PeekView.swift          Space / Force Touch quick-look overlay
        ├── Filmstrip.swift         Interactive scrubbing filmstrip
        ├── PhotoEditor.swift       Non-destructive-feeling editor UI with before/after
        ├── VideoTrim.swift         Lossless timeline trimmer
        ├── PeopleViews.swift       Face clusters, rename & merge workflows
        ├── PlacesMapView.swift     Clustered MapKit explorer
        ├── DuplicatesView.swift    Side-by-side duplicate review & trash action
        ├── AlbumMenu.swift         Album creation & assignment menus
        ├── SourcesView.swift       One-click Mac folder discovery & OAuth sign-in
        ├── SettingsView.swift      General, Appearance (Liquid Glass), Sources, About & Updates
        ├── UpdateView.swift        Interactive update sheet with progress & auto-relaunch
        ├── Glass.swift             macOS 26 glassEffect + macOS 14–15 material fallback
        └── Motion.swift            Fluid springs, rubber-banding, Reduce Motion support
```

### 🧩 Plugging In Another Cloud (S3, WebDAV, Box, Immich…)
1. Conform to `CloudProvider` in [`Models.swift`](Sources/CloudGallery/Core/Models.swift) (`connect`, `sync`, `thumbnail`, `access`, optional `disconnect`).
2. Add a case to `ProviderKind` and wire it in `Providers.make`.
3. The sidebar, search, albums, viewer, and cache pick it up automatically.

---

## 🎨 App Icon & Releases

- **`Design/AppIcon.icon`** — layered **Icon Composer** artwork (soft cloud + mountain peaks over a blue gradient).
- **macOS 26 Adaptive Appearances** — when built with Xcode 26, [`Scripts/build-app.sh`](Scripts/build-app.sh) compiles `AppIcon.icon` via `actool` into `Assets.car` for automatic **Default, Dark, Clear, and Tinted** icon themes.
- **Universal Fallback** — older toolchains automatically bundle [`Resources/AppIcon.icns`](Resources/AppIcon.icns) (regenerable anytime with `python3 Design/make-icns.py`).
- **GitHub Actions CI** — tagging `v*` (or dispatching manually) triggers [`.github/workflows/build-dmg.yml`](.github/workflows/build-dmg.yml) to build `CloudGallery.dmg`, compute `CloudGallery.dmg.sha256`, and publish a GitHub Release automatically.
- *First launch note:* because `CloudGallery.app` is ad-hoc signed, right-click → **Open** on first launch (or install via the one-line installer, Homebrew Formula, or `brew install --cask --no-quarantine`).

---

<details>
<summary>📌 <b>Known Limits &amp; Roadmap Ideas</b></summary>

- Catalog persistence uses JSON (`~/Library/Application Support/CloudGallery/catalog.json`) — fast up to tens of thousands of items; very large libraries (>100k items) would benefit from SQLite/SwiftData.
- Streaming video relies on `AVPlayer`, so non-Apple containers (`.mkv`, `.avi`) won't play inline.
- Live Photo pairing matches same-folder basename + `.MOV` under 40 MB; Android Motion Photos (embedded MP4 inside JPEG) aren't unpacked yet.
- Face recognition uses cached thumbnails on-device; adjust strictness via `InsightsEngine.threshold` (lower = stricter).
- Direct API sources are intentionally read-only; editing and trashing work on synced/local Mac folders.

</details>

---

<div align="center">

Made with ❤️, ☁️, and pure **SwiftUI** on macOS.

</div>
