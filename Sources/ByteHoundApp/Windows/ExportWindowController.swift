import AppKit
import SwiftUI
import ByteHoundCore

/// SpaceSniffer-style Export Module supporting both ByteHound Snapshots (`.bhs`)
/// and customizable text/CSV/script export profiles with live debounced preview.
final class ExportWindowController: NSWindowController {
    init(tree: DiskTree, focusNodeId: NodeID, evaluation: FilterEvaluation) {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 720, height: 540),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = L10n.tr("export.title")
        window.minSize = NSSize(width: 600, height: 420)
        window.center()

        let focusName = tree.withReadLock {
            tree.isValidUnlocked(focusNodeId) ? tree.nameUnlocked(of: focusNodeId) : tree.rootDisplayName
        }

        super.init(window: window)
        window.contentView = NSHostingView(rootView: ExportDialogView(
            tree: tree,
            focusNodeId: focusNodeId,
            focusName: focusName,
            evaluation: evaluation,
            hostWindow: window
        ))
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

private struct ExportDialogView: View {
    let tree: DiskTree
    let focusNodeId: NodeID
    let focusName: String
    let evaluation: FilterEvaluation
    weak var hostWindow: NSWindow?

    private static let snapshotChoiceId = "__SNAPSHOT__"

    @State private var profiles: [ExportProfile] = ConfigStore.shared.config.exportProfiles
    @State private var selectedChoice: String = ConfigStore.shared.config.exportProfiles.first?.id.uuidString ?? "__SNAPSHOT__"
    @State private var designMode: Bool = false
    @State private var previewText: String = ""
    @State private var statusMessage: String = ""
    @State private var previewWorkItem: DispatchWorkItem?

    private var selectedProfileIndex: Int? {
        profiles.firstIndex { $0.id.uuidString == selectedChoice }
    }

    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                Text(L10n.tr("export.profile"))
                Picker("", selection: $selectedChoice) {
                    Text("ByteHound Binary Snapshot (.bhs)").tag(Self.snapshotChoiceId)
                    Divider()
                    ForEach(profiles) { p in
                        Text("\(p.name) (.\(p.fileExtension))").tag(p.id.uuidString)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 280)

                Toggle(isOn: $designMode) {
                    Label(L10n.tr("export.customize"), systemImage: "wrench")
                }
                .toggleStyle(.button)
                .onChange(of: designMode) { enabled in
                    if enabled && selectedChoice == Self.snapshotChoiceId {
                        if let first = profiles.first {
                            selectedChoice = first.id.uuidString
                        }
                    }
                }

                Spacer()

                Button(L10n.tr("export.export_button")) {
                    runExport()
                }
                .buttonStyle(.borderedProminent)
            }
            .padding(.horizontal, 14)
            .padding(.top, 12)

            if selectedChoice == Self.snapshotChoiceId {
                VStack(spacing: 12) {
                    Spacer()
                    Image(systemName: "archivebox.fill")
                        .font(.system(size: 42))
                        .foregroundColor(.accentColor)
                    Text(L10n.tr("export.snapshot_desc"))
                        .multilineTextAlignment(.center)
                        .foregroundColor(.secondary)
                        .padding(.horizontal, 40)
                    Spacer()
                }
            } else {
                if designMode, let idx = selectedProfileIndex {
                    designEditor(index: idx)
                        .frame(height: 230)
                        .padding(.horizontal, 14)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text(L10n.tr("export.preview"))
                        .font(.caption)
                        .foregroundColor(.secondary)
                    ScrollView([.vertical, .horizontal]) {
                        Text(previewText)
                            .font(.system(size: 11, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                    }
                    .background(Color(nsColor: .textBackgroundColor))
                    .border(Color.gray.opacity(0.3))
                }
                .padding(.horizontal, 14)
            }

            if !statusMessage.isEmpty {
                Text(statusMessage)
                    .font(.caption)
                    .foregroundColor(.green)
                    .padding(.horizontal, 14)
            }

            Spacer(minLength: 4)
        }
        .padding(.bottom, 10)
        .onAppear { schedulePreview() }
        .onChange(of: selectedChoice) { _ in schedulePreview() }
        .onChange(of: profiles) { updated in
            ConfigStore.shared.update { $0.exportProfiles = updated }
            schedulePreview()
        }
    }

    private func designEditor(index: Int) -> some View {
        TabView {
            Form {
                HStack {
                    TextField(L10n.tr("export.name"), text: $profiles[index].name)
                    TextField(L10n.tr("export.extension"), text: $profiles[index].fileExtension)
                        .frame(width: 90)
                }
                HStack {
                    Picker(L10n.tr("export.block_sort"), selection: $profiles[index].blockSort) {
                        Text("None").tag(ExportBlockSort.none)
                        Text("Folders first").tag(ExportBlockSort.foldersFirst)
                        Text("Files first").tag(ExportBlockSort.filesFirst)
                    }
                    Picker(L10n.tr("export.fine_sort"), selection: $profiles[index].fineSort) {
                        Text("None").tag(ExportFineSort.none)
                        Text("Name").tag(ExportFineSort.name)
                        Text("Logical Size").tag(ExportFineSort.size)
                        Text("Disk Size").tag(ExportFineSort.diskSize)
                        Text("Modified Date").tag(ExportFineSort.modifiedDate)
                    }
                    Toggle(L10n.tr("export.descending"), isOn: $profiles[index].descending)
                }
                HStack {
                    Button(L10n.tr("export.new_profile")) {
                        let p = ExportProfile(
                            name: "Custom Export",
                            fileExtension: "txt",
                            detailTemplate: "<%disksize%>  <%pathfile%>\n"
                        )
                        profiles.append(p)
                        selectedChoice = p.id.uuidString
                    }
                    Button(L10n.tr("export.delete_profile")) {
                        if profiles.count > 1 {
                            profiles.remove(at: index)
                            selectedChoice = profiles.first?.id.uuidString ?? Self.snapshotChoiceId
                        }
                    }
                    .disabled(profiles.count <= 1)
                }
            }
            .compatibleGroupedForm()
            .tabItem { Text(L10n.tr("export.tab.global")) }

            TextEditor(text: $profiles[index].headerTemplate)
                .font(.system(size: 11, design: .monospaced))
                .tabItem { Text(L10n.tr("export.tab.header")) }

            TextEditor(text: $profiles[index].detailTemplate)
                .font(.system(size: 11, design: .monospaced))
                .tabItem { Text(L10n.tr("export.tab.detail")) }

            TextEditor(text: $profiles[index].footerTemplate)
                .font(.system(size: 11, design: .monospaced))
                .tabItem { Text(L10n.tr("export.tab.footer")) }
        }
    }

    private func schedulePreview() {
        previewWorkItem?.cancel()
        guard let idx = selectedProfileIndex else {
            previewText = ""
            return
        }
        let profile = profiles[idx]
        let work = DispatchWorkItem {
            let rendered = ExportEngine.render(
                profile: profile,
                tree: tree,
                focusNodeId: focusNodeId,
                evaluation: evaluation,
                maxItems: 60
            )
            DispatchQueue.main.async {
                previewText = rendered
            }
        }
        previewWorkItem = work
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.35, execute: work)
    }

    private func runExport() {
        let panel = NSSavePanel()
        if selectedChoice == Self.snapshotChoiceId {
            panel.nameFieldStringValue = "\(focusName).\(SnapshotCodec.fileExtension)"
        } else if let idx = selectedProfileIndex {
            let ext = profiles[idx].fileExtension
            panel.nameFieldStringValue = "\(focusName)_export.\(ext)"
        }

        let handler: (NSApplication.ModalResponse) -> Void = { resp in
            guard resp == .OK, let url = panel.url else { return }
            do {
                if selectedChoice == Self.snapshotChoiceId {
                    try SnapshotCodec.save(tree: tree, focusNodeId: focusNodeId, evaluation: evaluation, to: url)
                } else if let idx = selectedProfileIndex {
                    let text = ExportEngine.render(
                        profile: profiles[idx],
                        tree: tree,
                        focusNodeId: focusNodeId,
                        evaluation: evaluation
                    )
                    try text.write(to: url, atomically: true, encoding: .utf8)
                }
                statusMessage = L10n.tr("export.success", url.path)
            } catch {
                NSAlert(error: error).runModal()
            }
        }

        if let hostWindow {
            panel.beginSheetModal(for: hostWindow, completionHandler: handler)
        } else if panel.runModal() == .OK {
            handler(.OK)
        }
    }
}
