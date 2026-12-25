# Changelog

All notable changes to **ByteHound** will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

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
