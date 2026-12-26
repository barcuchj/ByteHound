# Changelog

All notable changes to **ByteHound** will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [1.1.0] - 2026-12-26

### Added

- **Cloud-Safe, APFS-Aware Duplicate Finder (`⌘D`)**: Built-in 4-stage deduplication engine (`DuplicateFinder`, `DuplicateActions`) operating directly over the flat `DiskTree` arena:
  - **Zero-Loss APFS Copy-on-Write Clone Deduplication**: Replace redundant copies with APFS CoW clones via `clonefile` + atomic `rename`—freeing real gigabytes while keeping every file at its original path. Also detects existing APFS clones (`F_LOG2PHYS_EXT`) and `(dev, inode)` hardlinks so 0-byte-savings copies are never misreported.
  - **100% Cloud-Safe (`SF_DATALESS`)**: Never opens or hydrates iCloud Drive, OneDrive, Google Drive, or Dropbox placeholders.
  - **Fast Parallel Duplicate Folder Detection**: Bottom-up Merkle SHA-256 verification accelerated by an in-memory recursive structural pre-filter (eliminating ~85–95% of non-matching folder candidates before disk I/O), bounded multi-threaded hashing with determinate progress, and a one-click **Skip Folders** button.
  - **Progressive Non-Jumping Sidebar UI**: Streams largest-savings duplicate groups as soon as they verify, displays Files immediately before Folder detection completes, and automatically freezes list reordering on hover/selection (`+N new groups [Refresh]` floating pill) so items never jump under the cursor.
  - **Resizable Split Sidebar + Auto-Stretch (`↔`) + Live Treemap Overlay (`:dup` / `|:dup`)**: Freely drag the sidebar divider or click Auto-Stretch to read full filenames, filter duplicates in the main treemap with `:dup` / `|:dup`, click any folder on the map to filter duplicates inside it, and highlight kept (emerald) vs. selected-for-action (crimson) copies live on the canvas.
  - **Smart Select & Hard Safety Guards**: One-click Smart Select rules (*Keep Oldest*, *Keep Newest*, *Keep Shortest Path*, *Keep Outside Downloads/Desktop*) that strictly preserve ≥ 1 copy per group, never auto-select protected macOS paths, and verify live `(dev, inode, size)` via `lstat` before trashing or cloning.
- **Smart Cleanup Advisor Sidebar (`⇧⌘D` / `✨` Toolbar Icon) & Official Terminal Launcher**:
  - Dedicated resizable right-hand **Smart Cleanup** panel (`CleanupAnalyzer`, `CleanupSidebarView`) that evaluates 39 curated macOS, Xcode, Dev, and AI Coding Agent rules directly against the in-memory `DiskTree` with **zero disk I/O** (< 50 ms) and double-count-free **Safe vs. Review** GB savings estimates.
  - Displays actionable rules (`> 0 B`) sorted largest-first at the top with category filters (`All`, `Safe`, `Review`, `AI Tools`, `Dev / Xcode`, `macOS / Apps`), live treemap highlighting, and dims/grays out `0 B` inactive rules below (toggleable) so you immediately see which official cleanup commands will actually free space on your Mac.
  - Covers macOS & Xcode (`CoreSimulator`, `DerivedData`, `mediaanalysisd`, `Messages`, `Podcasts`, Chrome `code_sign_clone`, Time Machine local snapshots in **Unknown Space**), **AI coding tools & local LLMs** (OpenAI **Codex** `~/.codex/tmp` / `worktrees` / `sessions`, **Antigravity**, **Claude Code**, **Cursor / Windsurf / VS Code**, **Ollama**, **Hugging Face**, **LM Studio**), developer toolchains (Docker, Homebrew, npm/pnpm/yarn/bun, pip/uv/poetry/conda, Go, Gradle, Playwright, CocoaPods, RubyGems), and everyday apps (Adobe, Telegram, Spotify).
  - **Safe Interactive Terminal Launcher**: Copy official vendor CLI commands (e.g. `xcrun simctl delete unavailable`, `tmutil listlocalsnapshots /`, `brew cleanup --prune=all`, `docker system prune`) or launch them in Terminal via an interactive self-deleting `.command` script that always asks `Enter` to confirm (zero macOS Automation permission prompts).
  - **Duplicates & Cleanup UX Polish**: Added right-click **Expand All / Collapse All** context menus over both sidebars, plus single-click card header map highlighting (with chevron single-click / header double-click to expand or collapse) and inline privacy-sanitized **Google Search** (`🔍`).

### Changed & Fixed

- **Default View Settings**: Enabled **Show Free Space** and **Show Unknown Space** by default on fresh installs so full APFS disk usage (including Time Machine snapshots) is visible immediately.
- **Single-Window Launch Fix**: Fixed duplicate windows opening when launching ByteHound via `open -a ByteHound.app --args scan <path>`.

## [1.0.1] - 2026-12-25

### Performance & Reliability

- **Flat-Arena Memory Architecture (~70–75% Lower RAM)**: Replaced per-file heap objects and the `nodesById` dictionary with a contiguous 64-byte (`NodeRecord`, single CPU cache line) flat arena, a packed UTF-8 `namePool`, interned `UInt16` extension IDs, directory-only `DirMeta`, and sparse side tables for xattrs/blinks—cutting full-disk RAM usage by ~3–4× (under ~90–100 bytes/file).
- **Zero-CPU Pause on Screen Lock, Display Sleep & Hidden Windows**: ByteHound now stops all refresh/animation timers and pauses `FSEventsMonitor` whenever the Mac is locked, asleep, or all viewer windows are hidden/minimized—eliminating background CPU and `WindowServer` load. On unlock/resume, `FSEventsMonitor` seamlessly replays missed events from its saved `lastEventId` journal cursor so views stay up to date automatically.
- **Smarter `FSEventsMonitor` Filtering & Coalescing**: Shares `FastScanner`'s special-path exclusions (`/System/Volumes/Data`, `/Volumes`, `/dev`, etc.), respects `st_dev` mount boundaries, remaps symlinked root paths (e.g. `/var` ↔ `/private/var`), coalesces bursts over 1.5s without `NoDefer`, batches `lstat` calls outside the tree lock, and starts live watching only after the initial master scan finishes.
- **Cached Retina Treemap Rendering & Precomputed Colors**: Renders the static treemap once into an offscreen Retina `CGImage` and blits it during hover, tooltips, and DynaZoom—drawing only lightweight dynamic overlays on top—paired with `TreemapColorPalette` to eliminate repeated hex parsing and color-space conversions (~90% lower interaction CPU).
- **Async Off-Main-Thread Filtering & Layout**: Moves `FilterEngine.evaluate` (now matching UTF-8 bytes directly in `namePool` with zero `String` allocations for ASCII names) and `SquarifiedLayout.compute` onto a background queue with cached filter evaluations, and caps post-scan FSEvents redraws at 2 FPS.
- **O(1) Scanner Queue**: Replaced `Array.removeFirst()` in `FastScanner`'s worker queue with an amortized O(1) head-index queue, eliminating `memmove` spikes during large directory scans.

## [1.0.0] - 2026-12-25

### Added

- **Native Universal 2 Treemap Engine (`arm64` + `x86_64`, macOS 12+ Monterey or later)**: Built in Swift 6 (`swift-tools-version: 6.0`) as a Universal 2 native macOS app supporting both Apple Silicon (`arm64`) and Intel (`x86_64`) Macs on **macOS 12+ (Monterey or later)**, with a Retina CoreGraphics squarified nested treemap canvas (`TreemapNSView`, `SquarifiedLayout`), featuring depth-based shading, customizable border/level contrast, hover halo across parent levels, optional mouse trail, left viewable-percent bar, edge-clamped rich tooltips, animated **DynaZoom**, and native Quick Look (`Space`).
- **Universal 2 Installer (`ByteHound-1.0.0-universal.dmg`, 1.8 MB)**: Distributed as a drag-and-drop Universal 2 disk image (`Apple Silicon & Intel (Universal 2)`) supporting **macOS 12+ (Monterey or later)**.
- **Cloud-Safe `getattrlistbulk` Scanner**: High-throughput concurrent macOS scanner (`FastScanner`) using `getattrlistbulk` that inspects `SF_DATALESS` flags directly to detect iCloud Drive, OneDrive, Google Drive, and Dropbox FileProvider placeholders without triggering cloud file hydration (`diskSize = 0`, `.offline` attribute). Includes APFS firmlink/mount-boundary safety (skipping `/System/Volumes/Data`, `/dev`, and `/Volumes` on `/` scans, staying within `st_dev`) and `(dev, inode)` hardlink deduplication.
- **Real-Time `FSEvents` Watcher & Blinking**: Live filesystem monitoring (`FSEventsMonitor`) updates directory sizes incrementally and blinks modified or newly scanned treemap blocks in real time, with **DynaSmooth** adaptive scan animation FPS.
- **SpaceSniffer-Compatible Single-Line Filtering**: Full `FilterParser` & `FilterEngine` supporting `;` combinations, `|` negation, file masks (`*.mp4`), folder masks (`\node_modules`, `/Caches`), fuzzy size/age directives (`>100mb`, `logicalsize>1gb`, `create>6months`, `access>30days`), tags (`:red`, `:tag:red+green-blue`), macOS/APFS attributes (`:attr:offline`, `:attr:xattr`, `:attr:compressed`, `:attr:hidden`, `:attr:locked`, `:attr:symlink`), and file classes (`:class:Video`). Supports both **Hide** and **Gray-Out** (`⌘G`) visualization modes.
- **4-Color Tagging & Temporary Hide Workflow**: In-memory Red/Yellow/Green/Blue tagging via `1`–`4` (or `⌃1`–`⌃4`) and `0`/`⌃0` to clear in view, one-click **"Hide Temporarily (Tag Red + |:red)"** context menu action, and dual-window **Shopping Cart** review workflows.
- **Shared Cache Across Multiple Windows**: `ScanSessionManager` shares live `DiskTree`, `FastScanner`, and `FSEventsMonitor` instances across multiple views (`⌘N`) of the same path for instant side-by-side filtering and comparison without rescanning.
- **Portable `.bhs` Snapshots**: `SnapshotCodec` saves and reloads complete scanned disk trees—including logical/disk sizes, timestamps, attributes, tags, and free/unknown space—as `.bhs` snapshot files with Finder document-type integration.
- **Customizable Export Scripting Engine**: `ExportEngine` supports SpaceSniffer-compatible `<%tag%>` placeholders and nested `{command}` directives (`{script}`, `{&br}`, `{&tab}`, `{nest{...}}`, `{leftpad{}{}{}}`, `{rightpad{}{}{}}`, `{if{a}op{b}?{then}[:{else}]}`), with live preview and built-in **Grouped by folder**, **Flat file list**, **CSV**, and **Shell script** profiles.
- **SpaceSniffer-Compatible CLI Parameters**: `CLIParser` supports `scan`, `load`, `filter`, `save`, `export`, `autoclose`, and `help` flags for automated audits and headless snapshot/report pipelines.
- **Finder Services Integration**: Bundles `NSServices` (`Scan with ByteHound` for `public.folder`) and folder drop/Open-With support via `Info.plist`.
- **English & Czech Localization**: Complete `en` and `cs` `.lproj` localization bundles (`L10n`) with live language switching in **Configure → Behavior** and automatic system locale detection.
