import AppKit
import SwiftUI
import ByteHoundCore

/// SpaceSniffer-style Log Console showing permission/scan warnings, quick auto-popup dismiss,
/// and a 1-click button to open macOS Full Disk Access System Settings.
final class LogConsoleWindowController: NSWindowController {
    init() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 660, height: 340),
            styleMask: [.titled, .closable, .resizable, .utilityWindow],
            backing: .buffered,
            defer: false
        )
        window.title = L10n.tr("log.title")
        window.minSize = NSSize(width: 480, height: 220)
        window.center()

        super.init(window: window)
        window.contentView = NSHostingView(rootView: LogConsoleView(onSuppress: { [weak self] in
            LogStore.shared.isPopupSuppressed = true
            self?.close()
        }))
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

private struct LogConsoleView: View {
    let onSuppress: () -> Void
    @State private var entries: [LogEntry] = LogStore.shared.entries
    @State private var hasPermErrors: Bool = LogStore.shared.hasPermissionErrors

    private static let timeFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss"
        return df
    }()

    var body: some View {
        VStack(spacing: 0) {
            if hasPermErrors {
                HStack(spacing: 10) {
                    Image(systemName: "lock.shield.fill")
                        .foregroundColor(.orange)
                        .font(.title3)
                    Text(L10n.tr("log.fda_banner"))
                        .font(.callout)
                    Spacer()
                    Button(L10n.tr("log.fda_button")) {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                }
                .padding(10)
                .background(Color.orange.opacity(0.14))
                Divider()
            }

            HStack {
                Button(L10n.tr("log.clear")) {
                    LogStore.shared.clear()
                }
                Spacer()
                Button {
                    onSuppress()
                } label: {
                    Label(L10n.tr("log.suppress"), systemImage: "bolt.slash")
                }
            }
            .padding(8)

            Divider()

            if entries.isEmpty {
                VStack {
                    Spacer()
                    Text(L10n.tr("log.empty"))
                        .foregroundColor(.secondary)
                    Spacer()
                }
            } else {
                List(entries.reversed()) { e in
                    HStack(alignment: .top, spacing: 8) {
                        Text(Self.timeFormatter.string(from: e.timestamp))
                            .font(.system(.caption, design: .monospaced))
                            .foregroundColor(.secondary)
                        Image(systemName: e.severity == .error ? "xmark.octagon.fill" : (e.severity == .warning ? "exclamationmark.triangle.fill" : "info.circle"))
                            .foregroundColor(e.severity == .error ? .red : (e.severity == .warning ? .orange : .blue))
                        VStack(alignment: .leading, spacing: 2) {
                            if let path = e.path {
                                Text(path)
                                    .font(.system(.caption, design: .monospaced))
                                    .lineLimit(1)
                            }
                            Text(e.message)
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: LogStore.didAppendNotification)) { _ in
            entries = LogStore.shared.entries
            hasPermErrors = LogStore.shared.hasPermissionErrors
        }
    }
}
