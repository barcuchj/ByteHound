import AppKit
import SwiftUI
import ByteHoundCore

extension View {
    @ViewBuilder
    func compatibleGroupedForm() -> some View {
        if #available(macOS 13.0, *) {
            self.formStyle(.grouped)
        } else {
            self.padding(12)
        }
    }
}

final class HelpWindowController: NSWindowController {
    enum Topic {
        case filtering
        case tagging
        case cli
        case about
    }

    init(topic: Topic) {
        let titleKey: String
        let bodyText: String
        switch topic {
        case .filtering:
            titleKey = "help.filtering.title"
            bodyText = L10n.tr("help.filtering.body")
        case .tagging:
            titleKey = "help.tagging.title"
            bodyText = L10n.tr("help.tagging.body")
        case .cli:
            titleKey = "help.cli.title"
            bodyText = L10n.tr("help.cli.body")
        case .about:
            titleKey = "help.about.title"
            bodyText = ""
        }

        let size = topic == .about ? NSSize(width: 460, height: 300) : NSSize(width: 620, height: 480)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = L10n.tr(titleKey)
        window.center()

        super.init(window: window)
        if topic == .about {
            window.contentView = NSHostingView(rootView: AboutView())
        } else {
            window.contentView = NSHostingView(rootView: HelpTextView(text: bodyText))
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

private struct HelpTextView: View {
    let text: String
    var body: some View {
        ScrollView {
            Text(text)
                .font(.system(size: 12, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
        }
    }
}

private struct AboutView: View {
    var body: some View {
        VStack(spacing: 11) {
            Image(systemName: "square.grid.3x3.topleft.filled")
                .font(.system(size: 46))
                .foregroundColor(Color(red: 0.88, green: 0.57, blue: 0.14))
            Text(L10n.tr("app.name"))
                .font(.title.bold())
            Text(L10n.tr("app.tagline"))
                .font(.callout)
                .foregroundColor(.secondary)
            Text("Version 1.1.0 — Universal (Apple Silicon & Intel) • macOS 12+")
                .font(.caption)
                .foregroundColor(.secondary)
            Divider().padding(.horizontal, 32)
            Text("Free & Open-Source Treemap Disk Space Analyzer for macOS.\nZero telemetry • Cloud-safe (iCloud/OneDrive/GDrive) • Real-time FSEvents")
                .font(.caption)
                .multilineTextAlignment(.center)
                .foregroundColor(.secondary)
                .padding(.horizontal, 20)
            HStack(spacing: 14) {
                Link("GitHub Repository", destination: URL(string: "https://github.com/barcuchj/ByteHound")!)
                Text("•").foregroundColor(.secondary)
                Link("ForgeCrawl Labs on Apify", destination: URL(string: "https://apify.com/forgecrawl?fpr=forgecrawl")!)
            }
            .font(.caption.weight(.medium))
            .padding(.top, 2)
            Spacer()
        }
        .padding(.top, 18)
        .frame(width: 460, height: 300)
    }
}
