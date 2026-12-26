import AppKit
import ByteHoundCore

/// Safely copies or opens curated official cleanup commands in macOS Terminal without requiring
/// Automation permissions or running anything silently in the background.
@MainActor
enum TerminalLauncher {
    static func copyCommand(_ command: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(command, forType: .string)
    }

    /// Generates an interactive `.command` script in `/tmp` and opens it with the user's Terminal app.
    /// Non-read-only commands pause and wait for explicit `Enter` confirmation (or `Ctrl+C` to cancel)
    /// so the user always sees the exact command and full live output.
    static func openInTerminal(_ cmd: PathCleanupCommand) {
        let tmpDir = FileManager.default.temporaryDirectory
        let scriptURL = tmpDir.appendingPathComponent("ByteHound_\(UUID().uuidString.prefix(8)).command")

        let safeTitle = cmd.title.replacingOccurrences(of: "'", with: "'\\''")
        let safeCmdDisplay = cmd.command.replacingOccurrences(of: "'", with: "'\\''")

        var lines: [String] = [
            "#!/bin/zsh",
            "setopt NULL_GLOB",
            "clear",
            "echo '============================================================'",
            "echo '  ByteHound — \(safeTitle)'",
            "echo '============================================================'",
            "echo ''",
            "echo 'Command:'",
            "echo '  \(safeCmdDisplay)'",
            "echo ''"
        ]

        if cmd.isReadOnly {
            lines.append(cmd.command)
        } else {
            lines.append("echo '\(L10n.tr("terminal.confirm_prompt").replacingOccurrences(of: "'", with: "'\\''"))'")
            lines.append("read -r _")
            lines.append("echo ''")
            lines.append(cmd.command)
        }

        lines.append("EXIT_CODE=$?")
        lines.append("echo ''")
        lines.append("echo '------------------------------------------------------------'")
        lines.append("echo \"Done (exit code $EXIT_CODE). You can close this window.\"")
        lines.append("rm -f \"$0\"")

        let script = lines.joined(separator: "\n") + "\n"
        do {
            try script.write(to: scriptURL, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptURL.path)
            NSWorkspace.shared.open(scriptURL)
        } catch {
            NSAlert(error: error).runModal()
        }
    }

    static func openSystemSettings(_ urlString: String) {
        if let url = URL(string: urlString) {
            NSWorkspace.shared.open(url)
        }
    }
}
