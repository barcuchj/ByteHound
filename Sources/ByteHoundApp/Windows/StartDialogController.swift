import AppKit
import SwiftUI
import UniformTypeIdentifiers
import ByteHoundCore

final class StartDialogController: NSWindowController {
    private let onStartPaths: ([String]) -> Void
    private let onLoadSnapshot: (URL) -> Void

    init(
        onStartPaths: @escaping ([String]) -> Void,
        onLoadSnapshot: @escaping (URL) -> Void
    ) {
        self.onStartPaths = onStartPaths
        self.onLoadSnapshot = onLoadSnapshot

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 580, height: 390),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = L10n.tr("start.title")
        window.center()

        super.init(window: window)

        let rootView = StartDialogView(
            onStartPaths: { [weak self] paths in
                self?.close()
                onStartPaths(paths)
            },
            onLoadSnapshot: { [weak self] url in
                self?.close()
                onLoadSnapshot(url)
            },
            onCancel: { [weak self] in
                self?.close()
            }
        )
        window.contentView = NSHostingView(rootView: rootView)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

private struct StartDialogView: View {
    let onStartPaths: ([String]) -> Void
    let onLoadSnapshot: (URL) -> Void
    let onCancel: () -> Void

    @State private var selectedTab = 0
    @State private var volumes: [VolumeInfo] = VolumeInfo.mountedVolumes()
    @State private var selectedVolumeId: String? = VolumeInfo.mountedVolumes().first?.id
    @State private var pathText: String = ""
    @State private var snapshotPath: String = ""
    @State private var errorMessage: String?

    var body: some View {
        VStack(spacing: 12) {
            Picker("", selection: $selectedTab) {
                Text(L10n.tr("start.tab.drives")).tag(0)
                Text(L10n.tr("start.tab.snapshots")).tag(1)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 16)
            .padding(.top, 14)

            if selectedTab == 0 {
                drivesTab
            } else {
                snapshotsTab
            }

            if let errorMessage {
                Text(errorMessage)
                    .foregroundColor(.red)
                    .font(.caption)
                    .padding(.horizontal, 16)
            }

            Divider()

            HStack {
                Spacer()
                Button(L10n.tr("start.cancel_button")) {
                    onCancel()
                }
                .keyboardShortcut(.cancelAction)

                Button(L10n.tr("start.start_button")) {
                    handleStart()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 14)
        }
        .frame(width: 580, height: 390)
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            handleDrop(providers: providers)
        }
    }

    private var drivesTab: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L10n.tr("start.drives.hint"))
                .font(.caption)
                .foregroundColor(.secondary)
                .padding(.horizontal, 16)

            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 165), spacing: 10)], spacing: 10) {
                    ForEach(volumes) { vol in
                        VolumeCard(
                            volume: vol,
                            isSelected: selectedVolumeId == vol.id
                        )
                        .onTapGesture(count: 2) {
                            onStartPaths([vol.path])
                        }
                        .onTapGesture(count: 1) {
                            selectedVolumeId = vol.id
                            pathText = vol.path
                            errorMessage = nil
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 4)
            }
            .frame(maxHeight: .infinity)

            HStack(spacing: 8) {
                Text(L10n.tr("start.path.label"))
                    .font(.callout)
                TextField("/Users/...", text: $pathText)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { handleStart() }
                Button(L10n.tr("start.path.browse")) {
                    browseFolder()
                }
            }
            .padding(.horizontal, 16)
        }
    }

    private var snapshotsTab: some View {
        VStack(spacing: 14) {
            Spacer()
            Image(systemName: "doc.zipper")
                .font(.system(size: 40))
                .foregroundColor(.secondary)
            Text(L10n.tr("start.snapshot.hint"))
                .font(.callout)
                .foregroundColor(.secondary)

            HStack(spacing: 8) {
                TextField("/path/to/scan.bhs", text: $snapshotPath)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { handleStart() }
                Button(L10n.tr("start.snapshot.browse")) {
                    browseSnapshot()
                }
            }
            .padding(.horizontal, 28)
            Spacer()
        }
    }

    private func browseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        if panel.runModal() == .OK {
            pathText = panel.urls.map(\.path).joined(separator: ";")
            errorMessage = nil
        }
    }

    private func browseSnapshot() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowedContentTypes = [.data]
        if panel.runModal() == .OK, let url = panel.url {
            snapshotPath = url.path
            errorMessage = nil
        }
    }

    private func handleStart() {
        errorMessage = nil
        if selectedTab == 0 {
            let raw = pathText.trimmingCharacters(in: .whitespacesAndNewlines)
            let paths: [String]
            if raw.isEmpty {
                if let selId = selectedVolumeId {
                    paths = [selId]
                } else {
                    return
                }
            } else {
                paths = raw.split(separator: ";")
                    .map { DiskTree.normalizePath(String($0).trimmingCharacters(in: .whitespaces)) }
                    .filter { !$0.isEmpty }
            }
            for p in paths {
                if !FileManager.default.fileExists(atPath: p) {
                    errorMessage = L10n.tr("start.path.invalid", p)
                    return
                }
            }
            onStartPaths(paths)
        } else {
            let p = DiskTree.normalizePath(snapshotPath.trimmingCharacters(in: .whitespacesAndNewlines))
            guard !p.isEmpty, FileManager.default.fileExists(atPath: p) else {
                errorMessage = L10n.tr("start.path.invalid", snapshotPath)
                return
            }
            onLoadSnapshot(URL(fileURLWithPath: p))
        }
    }

    private func handleDrop(providers: [NSItemProvider]) -> Bool {
        for p in providers {
            p.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                guard let data = item as? Data,
                      let url = URL(dataRepresentation: data, relativeTo: nil) else { return }
                DispatchQueue.main.async {
                    if url.pathExtension.lowercased() == SnapshotCodec.fileExtension {
                        selectedTab = 1
                        snapshotPath = url.path
                    } else {
                        selectedTab = 0
                        pathText = url.path
                    }
                    errorMessage = nil
                }
            }
        }
        return true
    }
}

private struct VolumeCard: View {
    let volume: VolumeInfo
    let isSelected: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: volume.isLocal ? (volume.isRemovable ? "externaldrive.fill" : "internaldrive.fill") : "externaldrive.connected.to.line.below.fill")
                    .font(.title2)
                    .foregroundColor(isSelected ? .accentColor : Color(red: 0.85, green: 0.56, blue: 0.14))
                VStack(alignment: .leading, spacing: 1) {
                    Text(volume.name)
                        .font(.headline)
                        .lineLimit(1)
                    Text(volume.fileSystemType)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
                Spacer()
            }
            ProgressView(value: volume.usedFraction)
                .tint(volume.usedFraction > 0.88 ? .red : Color(red: 0.85, green: 0.56, blue: 0.14))
            Text(L10n.tr("start.volume.free", L10n.formatBytes(volume.availableBytes), L10n.formatBytes(volume.totalBytes)))
                .font(.caption2)
                .foregroundColor(.secondary)
                .lineLimit(1)
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(isSelected ? Color.accentColor.opacity(0.14) : Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(isSelected ? Color.accentColor : Color.gray.opacity(0.25), lineWidth: isSelected ? 1.5 : 1)
        )
    }
}
