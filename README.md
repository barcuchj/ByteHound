# ByteHound

**Find lost disk space the easy way — a free, open-source macOS treemap disk analyzer inspired by SpaceSniffer, and a zero-bloat alternative to CleanMyMac Space Lens and DaisyDisk.**

[![macOS 12+ (Monterey or later)](https://img.shields.io/badge/macOS-12%2B%20(Monterey%20or%20later)-000000?logo=apple&logoColor=white)](https://www.apple.com/macos/)
[![Apple Silicon & Intel (Universal 2)](https://img.shields.io/badge/Universal%202-Apple%20Silicon%20%26%20Intel-E8961E)](https://support.apple.com/en-us/116943)
[![Swift 6](https://img.shields.io/badge/Swift-6.0-F05138?logo=swift&logoColor=white)](https://swift.org/)
[![License: MIT](https://img.shields.io/badge/License-MIT-7CB3E6.svg)](./LICENSE)

**Website & Interactive Preview:** [barcuchj.github.io/ByteHound](https://barcuchj.github.io/ByteHound/) &bull; **Latest Download (`.dmg`):** [`ByteHound-1.1.0-universal.dmg`](https://github.com/barcuchj/ByteHound/releases/latest/download/ByteHound-1.1.0-universal.dmg) (3.0 MB &bull; Universal 2) &bull; [All Releases](https://github.com/barcuchj/ByteHound/releases/latest)

ByteHound brings the fast, interactive, nested-treemap workflow of classic **SpaceSniffer** to modern macOS—positioned cleanly as a free, open-source alternative to **CleanMyMac Space Lens** and **DaisyDisk** with zero subscription, zero background daemon, and zero telemetry. Written from scratch in **Swift 6** and **CoreGraphics**, it scans APFS volumes at native speed via `getattrlistbulk`, never accidentally downloads cloud-only files from iCloud/OneDrive/Google Drive, watches your filesystem live with `FSEvents`, finds exact duplicates with **zero-loss APFS Copy-on-Write cloning**, and includes a built-in **Smart Cleanup Advisor** with official Terminal commands for macOS, dev toolchains, and AI coding agents.

---

## Full Walkthrough Video & Screenshots

![ByteHound v1.1.0 Full Walkthrough — Launch, DynaZoom, File Classes, APFS Duplicates & Smart Cleanup CLI](docs/screenshots/bytehound-demo.gif)

*Prefer crisp 30 FPS HD video with clickable chapter jumps? Watch it on [barcuchj.github.io/ByteHound/#walkthrough](https://barcuchj.github.io/ByteHound/#walkthrough) (or download [`bytehound-walkthrough.mp4`](docs/screenshots/bytehound-walkthrough.mp4)).*

| Duplicate Finder (`⌘D`) + APFS Clones & Official CLI Cleanup | Classic Nested Treemap + Path Safety Advisor | File Classes (`⌘T`) — Zoomed Breakdown |
| :---: | :---: | :---: |
| ![ByteHound Duplicate Finder & Smart Cleanup Advisor](docs/screenshots/duplicates-advisor.png) | ![ByteHound Classic Treemap](docs/screenshots/treemap-classic.png) | ![ByteHound File Classes](docs/screenshots/treemap-classes.png) |

---

## Key Features

- **Retina CoreGraphics Nested Treemap**: Crisp squarified layout with classic warm amber/tan folders (`#DFB889`) and steel-blue files (`#7CB3E6`), depth-based shading, hover halo across parent levels, optional mouse trail, left viewable-percent bar, animated **DynaZoom**, and native **Quick Look** (`Space`).
- **Cloud-Safe `getattrlistbulk` Scanner**: Reads `SF_DATALESS` flags directly from kernel bulk attributes—detecting iCloud Drive, OneDrive, Google Drive, and Dropbox placeholders without hydrating them (`0 B` on disk, tagged `.offline`), respecting APFS firmlinks/mount boundaries, and deduplicating hardlinks.
- **Real-Time `FSEvents` + Blinking**: Automatically updates sizes and flashes modified treemap blocks as files change on disk, with **DynaSmooth** adaptive FPS.
- **Single-Line Power Filtering**: SpaceSniffer-compatible filter bar with **Hide** or **Gray-Out** (`⌘G`) modes—combine file masks, folder masks, size/age comparisons, tags, APFS attributes, and file classes in one line.
- **4-Color Tagging & Temporary Hide**: Press `1`–`4` over any tile to tag Red/Yellow/Green/Blue, use **Hide Temporarily** (`|:red`) to clear huge clutter out of your way without deleting it, or pair two views (`⌘N`) for a "shopping cart" cleanup workflow.
- **Shared Multi-Window Cache**: Opening multiple views on the same path shares the scanned `DiskTree` and `FSEvents` stream with zero duplicate scanning.
- **Snapshots (`.bhs`) & Custom Export Engine**: Save portable `.bhs` snapshots for offline inspection, or export reports using SpaceSniffer-compatible `<%tag%>` and `{command}` templates (built-in **Grouped**, **Flat**, **CSV**, and **Shell script** profiles).
- **Cloud-Safe, APFS-Aware Duplicate Finder (`⌘D`)**: Built-in 4-stage deduplication engine (size bucketing → `F_LOG2PHYS_EXT` APFS clone check + partial SHA-256 → streaming full SHA-256 → parallel bottom-up Merkle folder detection) that **never hydrates iCloud/OneDrive/GDrive placeholders**. Stream results progressively without cursor-jumping, highlight duplicates on the treemap (`:dup` / `|:dup`), use **Smart Select** (always preserving ≥ 1 copy), or reclaim gigabytes **without deleting a single file** via **APFS Copy-on-Write clone deduplication** (`clonefile`).
- **Smart Cleanup Advisor (`⇧⌘D` / `✨` Toolbar Icon) & Official Terminal Commands**: Dedicated zero-I/O sidebar that instantly scans the in-memory tree against 39 curated rules—covering Xcode `CoreSimulator`/`DerivedData`, Time Machine local snapshots (**Unknown Space**), Chrome `code_sign_clone`, Docker, Homebrew, npm/pnpm/uv/pip/Gradle, and **AI coding tools** (OpenAI **Codex** `~/.codex/tmp` & `worktrees`, **Antigravity**, **Claude Code**, **Cursor/VS Code**, **Ollama**, **Hugging Face**, **LM Studio**). Shows total **Safe** vs. **Review** GB savings estimates, highlights actionable rules at the top while dimming `0 B` rules below, and offers one-click copy or `Enter`-confirmed Terminal launch of official cleanup commands plus privacy-sanitized **What Is This? Search Google…** lookup.
- **Finder Services & CLI**: Right-click any folder in Finder → **Services → Scan with ByteHound**, or script automated scans/exports from the terminal.
- **Bilingual UI**: Ships with full **English** and **Czech** (`Čeština`) localizations with instant switching in **Configure → Behavior**.

---

## SSD-Safe & Zero-Write Architecture (Apple Silicon & Intel Friendly)

ByteHound is built to protect your Mac's internal SSD lifespan (TBW):

- **100% Read-Only Scanning**: Uses `open(..., O_RDONLY)` + kernel `getattrlistbulk` metadata reads only — **zero bytes written to SSD** during scans, and file contents are never read.
- **No Accidental Cloud Hydration**: Inspects `SF_DATALESS` flags directly, so iCloud Drive, OneDrive, Google Drive, and Dropbox placeholders are **never downloaded onto your SSD**.
- **No Background Database or Index**: Live updates rely passively on macOS's existing `FSEvents` stream (`fseventsd`) with zero local index files.
- **Ultra-Low RAM Flat Arena, Zero Idle CPU**: Stores millions of files in a contiguous 64-byte flat arena (~70–75% less RAM than object trees) and pauses rendering + `FSEvents` when hidden, locked, or asleep (catching up seamlessly on unlock).
- **Only Explicit Writes**: The only files ByteHound ever writes are a tiny `~4 KB` `config.json` (when you change settings) and exports/snapshots you explicitly request.

---

## Filter Syntax Cheat Sheet

Combine multiple rules with `;` (semicolon). Prefix any term with `|` (pipe) to exclude matching items.

| Category | Example | Meaning |
| :--- | :--- | :--- |
| **File masks** | `*.mp4;*.mov` | Show only `.mp4` and `.mov` files |
| **Exclude files** | `\|*.tmp;\|*.log` | Hide `.tmp` and `.log` files |
| **Folder masks** | `\node_modules` or `/Caches` | Match files inside `node_modules` or `Caches` (bold borders) |
| **Exclude folders** | `\|\Library` or `\|/DerivedData` | Exclude everything inside matching folders |
| **Allocated disk size** | `>100mb` or `disksize<50kb` | Match by APFS allocated disk size (default) |
| **Logical file size** | `logicalsize>1gb` | Match by logical file size (useful for cloud placeholders) |
| **Modified age** | `>1year` or `<7days` | Not modified in >1 year, or modified within 7 days |
| **Created / Accessed** | `create>6months`; `access>30days` | Filter by creation or last-access age |
| **Tags** | `:red`, `:1`, `:all`, `:tag:red+green-blue` | Match or combine temporary color tags (`\|:red` hides Red) |
| **Duplicates** | `:dup`, `\|:dup`, `:dup;*.mp4;>50mb` | Show or hide verified duplicate files (after `⌘D` scan) |
| **macOS / APFS attrs** | `:attr:offline`, `:attr:xattr`, `:attr:compressed` | Match cloud dataless, xattr/rsrc, APFS-compressed, `hidden`, `locked`, `symlink` |
| **File classes** | `:class:Video`, `\|:class:Archives` | Match or exclude configured File Class extension groups |

---

## Keyboard & Mouse Shortcuts

| Shortcut | Action |
| :--- | :--- |
| **Double-click folder** | Animated DynaZoom into folder |
| **Double-click file** / `Space` | Open native macOS **Quick Look** preview |
| **Right-click** | Context menu (Zoom, Reveal in Finder, Quick Look, Terminal, **What Is This? Search Google…**, Tag, Hide Temporarily, Trash/Delete) |
| `⌫` (`Backspace`) / `⌘[` | Go Back in navigation history |
| `⇧⌫` (`Shift+Backspace`) / `⌘]` | Go Forward in navigation history |
| `⌘↑` / `⌘⇧↑` | Go Up one level / Jump to Root (Home) |
| `⌘-` / `⌘+` | Less Detail / More Detail |
| `⌘L` | Focus Filter bar |
| `⌘G` | Toggle **Gray-Out** vs. **Hide** filter mode |
| `⌘T` | Toggle **File Classes** colors vs. classic palette |
| `⌘D` / `⇧⌘D` | Open / toggle **Find Duplicates** (`⌘D`) or **Smart Cleanup Advisor** (`⇧⌘D`) sidebar |
| `⌘F` / `⌘U` | Show/hide **Free Space** / **Unknown Space** |
| `1` `2` `3` `4` (or `⌃1`–`⌃4`) | Toggle **Red / Yellow / Green / Blue** tag on hovered or selected item |
| `0` (or `⌃0`) | Clear all tags inside the current view |
| `⌘N` / `⌘O` / `⌘S` / `⌘E` | New View / Open Snapshot (`.bhs`) / Save Snapshot / Export View |
| `⌘R` / `⌘K` / `⌘,` | Start or Stop Master Scan / Log Console / Configure ByteHound |

---

## Download & First Launch on macOS (No Paid Apple Certificate)

Download the latest [`ByteHound-1.1.0-universal.dmg`](https://github.com/barcuchj/ByteHound/releases/latest/download/ByteHound-1.1.0-universal.dmg) (Universal 2 for Apple Silicon `arm64` + Intel `x86_64`) from **[GitHub Releases](https://github.com/barcuchj/ByteHound/releases/latest)** (see the illustrated guide on [barcuchj.github.io/ByteHound](https://barcuchj.github.io/ByteHound/#first-launch)).

Because ByteHound is a free, open-source project without a paid $99/yr Apple Developer ID certificate, macOS Gatekeeper will show a standard one-time warning on first launch:

1. **Install:** Open `ByteHound-1.1.0-universal.dmg` and drag `ByteHound.app` into your `Applications` folder.
2. **First Launch Dialog:** When macOS displays *"Apple could not verify ByteHound"* (normal for unsigned open-source Mac apps), click **Done** / **OK**.
3. **Allow One-Time:** Open **System Settings → Privacy & Security**, scroll down, and click **Open Anyway**.

<details>
<summary>Power-user alternative (Terminal)</summary>

```zsh
xattr -dr com.apple.quarantine /Applications/ByteHound.app
```

</details>

---

## Build, Test & Run

### Requirements
- **macOS 12+ (Monterey or later)** — Universal 2 (`arm64` Apple Silicon + `x86_64` Intel)
- **Xcode 16+** or Swift 6 toolchain (`swift --version` ≥ 6.0)

### Run Unit Tests
```zsh
swift test
```

### Build the `.app` Bundle & `.dmg` Installer
```zsh
./Scripts/build-app.sh
open build/ByteHound.app

# Package a distributable drag-and-drop .dmg image
./Scripts/build-dmg.sh
```
`Scripts/build-app.sh` compiles the Universal 2 release binary (`arm64` + `x86_64`), copies localization resources, generates `AppIcon.icns`, writes `Info.plist` (registering `.bhs` snapshots and Finder Services), and ad-hoc signs `build/ByteHound.app`. `./Scripts/build-dmg.sh` packages `ByteHound.app` into a clean `.dmg` (`ByteHound-1.1.0-universal.dmg`) with an `Applications` shortcut.

### Command Line Usage
You can invoke the executable inside the app bundle (or `.build/release/ByteHound`) directly:
```zsh
# Scan a directory with an initial filter
./build/ByteHound.app/Contents/MacOS/ByteHound scan "/Users/$USER" filter "*.mp4;>100mb"

# Automated scan -> CSV export -> quit
./build/ByteHound.app/Contents/MacOS/ByteHound scan "/Users/$USER" filter ">1year" export "CSV" "/tmp/old-files.csv" autoclose

# Save a portable .bhs snapshot headlessly
./build/ByteHound.app/Contents/MacOS/ByteHound scan "/" save "/tmp/mac-snapshot.bhs" autoclose

# Reload a snapshot and export
./build/ByteHound.app/Contents/MacOS/ByteHound load "/tmp/mac-snapshot.bhs" filter ":attr:offline" export "Flat file list" "/tmp/icloud-dataless.txt" autoclose
```

---

## Built By ForgeCrawl Labs

ByteHound is crafted with ❤️ by **[ForgeCrawl Labs](https://apify.com/forgecrawl?fpr=forgecrawl)** ([GitHub](https://github.com/barcuchj/ByteHound) &bull; [Website](https://barcuchj.github.io/ByteHound/)).

If you also work with LLM data pipelines, SEO/GEO audits, or serverless web extraction, check out our public Actors on **Apify**:

- **[Webpage to Clean Markdown & RAG Extractor](https://apify.com/forgecrawl/fast-markdown-extractor?fpr=forgecrawl)** — Fast zero-browser HTML-to-Markdown for LLM & RAG pipelines
- **[Fast Recursive Sitemap & URL Extractor](https://apify.com/forgecrawl/fast-sitemap-extractor?fpr=forgecrawl)** — Free XML sitemap & `robots.txt` URL discovery
- **[Bulk URL Redirect Chain & Sitemap Auditor](https://apify.com/forgecrawl/url-redirect-auditor?fpr=forgecrawl)** — HTTP status codes, redirect chains & broken link audits
- **[AI Readiness, GEO & llms.txt Auditor](https://apify.com/forgecrawl/ai-readiness-auditor?fpr=forgecrawl)** — Audit `llms.txt`, AI crawler access & Schema.org readiness
- **[HTML Table Extractor](https://apify.com/forgecrawl/html-table-extractor?fpr=forgecrawl)** — Instant JSON/CSV/Excel table extraction without brittle CSS selectors

👉 **[Browse all ForgeCrawl Labs Actors on Apify](https://apify.com/forgecrawl?fpr=forgecrawl)**

---

## License

Released under the [MIT License](./LICENSE). Copyright © 2026 ForgeCrawl Labs & ByteHound Contributors.
