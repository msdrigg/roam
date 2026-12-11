#if !os(watchOS)
import SwiftUI
#if os(macOS)
import AppKit
#elseif os(iOS) || os(visionOS)
import UIKit
#endif

private func copyTextToPasteboard(_ text: String) {
    #if os(macOS)
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
    #elseif os(iOS) || os(visionOS)
    UIPasteboard.general.string = text
    #endif
}

/// Terminal-style command card with full wrapped command text and explicit copy feedback.
struct CopyableCommandBox: View {
    let command: String
    var header: String = String(localized: "Terminal", comment: "Header label on a copyable Terminal command box")

    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Label(header, systemImage: "terminal")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 8)
                Button {
                    copyTextToPasteboard(command)
                    withAnimation(.easeInOut(duration: 0.15)) {
                        copied = true
                    }
                } label: {
                    Label(
                        copied
                            ? String(localized: "Copied", comment: "Confirmation label after copying a Terminal command")
                            : String(localized: "Copy", comment: "Button that copies a Terminal command"),
                        systemImage: copied ? "checkmark" : "doc.on.doc"
                    )
                    .font(.caption.weight(.medium))
                    .contentTransition(.symbolEffect(.replace))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .tint(copied ? .green : .accentColor)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)

            Divider()
                .opacity(0.6)

            Text(verbatim: command)
                .font(.footnote.monospaced())
                .foregroundStyle(.primary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .padding(10)
        }
        .background {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(.quaternary.opacity(0.45))
        }
        .overlay {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(.separator.opacity(0.6), lineWidth: 1)
        }
        #if !os(visionOS)
            .sensoryFeedback(.success, trigger: copied)
        #endif
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(2))
            withAnimation(.easeInOut(duration: 0.15)) {
                copied = false
            }
        }
    }
}

/// Compact key/value row with a monospaced copyable value (used for router route fields).
struct CopyableValueRow: View {
    let label: String
    let value: String

    @State private var copied = false

    var body: some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Text(verbatim: value)
                .font(.caption.monospaced())
                .foregroundStyle(.primary)
                .textSelection(.enabled)
            Button {
                copyTextToPasteboard(value)
                withAnimation(.easeInOut(duration: 0.15)) {
                    copied = true
                }
            } label: {
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    .font(.caption)
                    .foregroundStyle(copied ? .green : .secondary)
                    .contentTransition(.symbolEffect(.replace))
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(
                copied
                    ? String(localized: "Copied", comment: "Accessibility label after copying a value")
                    : String(localized: "Copy", comment: "Accessibility label for a copy button")
            )
            .help(String(localized: "Copy", comment: "Tooltip on a button that copies a value"))
        }
        #if !os(visionOS)
            .sensoryFeedback(.success, trigger: copied)
        #endif
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(2))
            withAnimation(.easeInOut(duration: 0.15)) {
                copied = false
            }
        }
    }
}

#if os(macOS)
enum CLIInstallStatus: Equatable {
    case installed(path: String, target: String, matchesCurrentApp: Bool)
    case notDetected

    var isInstalled: Bool {
        if case .installed = self { return true }
        return false
    }
}

/// Inspects readable locations on PATH for an existing `roam` symlink and
/// formats the `install-cli` Terminal commands.
@MainActor
enum CLIInstaller {
    static var executablePath: String {
        Bundle.main.executablePath ?? "/Applications/Roam.app/Contents/MacOS/Roam"
    }

    static var resolvedExecutablePath: String {
        URL(fileURLWithPath: executablePath).resolvingSymlinksInPath().path
    }

    /// Prints and runs the user-directory symlink script via the CLI itself (no sudo).
    static var userInstallCommand: String {
        "\(shellToken(executablePath)) install-cli | sh"
    }

    static var systemInstallCommand: String {
        "\(shellToken(executablePath)) install-cli --system | sudo sh"
    }

    static func detect() -> CLIInstallStatus {
        let current = resolvedExecutablePath

        var candidates: [String] = []
        if let rawPath = ProcessInfo.processInfo.environment["PATH"] {
            candidates.append(contentsOf: rawPath.split(separator: ":").map(String.init))
        }
        for standard in ["/usr/local/bin", "/opt/homebrew/bin"] where !candidates.contains(standard) {
            candidates.append(standard)
        }

        for dir in candidates where !dir.isEmpty {
            let linkPath = URL(fileURLWithPath: dir, isDirectory: true).appendingPathComponent("roam").path
            if let status = inspectLink(at: linkPath, currentExecutable: current) {
                return status
            }
        }

        return .notDetected
    }

    private static func inspectLink(at linkPath: String, currentExecutable: String) -> CLIInstallStatus? {
        guard let rawTarget = try? FileManager.default.destinationOfSymbolicLink(atPath: linkPath) else {
            return nil
        }
        let resolvedTarget = URL(
            fileURLWithPath: rawTarget,
            relativeTo: URL(fileURLWithPath: linkPath).deletingLastPathComponent()
        ).resolvingSymlinksInPath().path
        guard resolvedTarget.hasSuffix("/Contents/MacOS/Roam") else {
            return nil
        }
        return .installed(
            path: linkPath,
            target: resolvedTarget,
            matchesCurrentApp: resolvedTarget == currentExecutable
        )
    }

    private static func shellToken(_ value: String) -> String {
        let safe = !value.isEmpty
            && value.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "/._-".contains($0)) }
        if safe { return value }
        return "'\(value.replacingOccurrences(of: "'", with: "'\\''"))'"
    }
}

/// Installation and usage guide for the `roam` CLI bundled inside Roam.app.
struct CommandLineToolView: View {
    private struct Example: Identifiable {
        let command: String
        let summary: String
        var id: String { command }
    }

    @State private var status: CLIInstallStatus = CLIInstaller.detect()
    @State private var showInstallSection = false
    @State private var showSystemCommand = false

    private var examples: [Example] {
        [
            Example(
                command: "roam devices",
                summary: String(localized: "List saved devices (* marks the default)", comment: "CLI example summary")
            ),
            Example(
                command: "roam home",
                summary: String(localized: "Press a remote key (run `roam keys` for all names)", comment: "CLI example summary")
            ),
            Example(
                command: "roam press down:3 select",
                summary: String(localized: "Send several keys in order, with repeats", comment: "CLI example summary")
            ),
            Example(
                command: "roam launch YouTube --wait",
                summary: String(localized: "Launch a channel or app by name or ID", comment: "CLI example summary")
            ),
            Example(
                command: "roam type \"hello\" --enter",
                summary: String(localized: "Type into an open text field on the TV", comment: "CLI example summary")
            ),
            Example(
                command: "roam open https://youtu.be/...",
                summary: String(localized: "Open a streaming link in its TV app", comment: "CLI example summary")
            ),
            Example(
                command: "roam volume set 15",
                summary: String(localized: "Set volume on Roku TVs (up, down, and mute work on all)", comment: "CLI example summary")
            ),
            Example(
                command: "roam status",
                summary: String(localized: "Show power, foreground app, playback, and volume", comment: "CLI example summary")
            ),
            Example(
                command: "roam headphones",
                summary: String(localized: "Stream Roku audio through your Mac until Ctrl-C", comment: "CLI example summary")
            ),
            Example(
                command: "roam voice-route | sudo sh",
                summary: String(localized: "Configure Wi-Fi routing for Roku TV built-in voice search", comment: "CLI example summary")
            ),
            Example(
                command: "roam batch \"home; wait 2s; launch YouTube\"",
                summary: String(localized: "Run several commands over one connection", comment: "CLI example summary")
            ),
            Example(
                command: "roam --json status",
                summary: String(localized: "Print structured JSON output for scripts", comment: "CLI example summary")
            ),
        ]
    }

    var body: some View {
        Form {
            Section {
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: "terminal.fill")
                        .font(.title2)
                        .foregroundStyle(.tint)
                        .frame(width: 32, height: 32)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Control your TVs from Terminal", comment: "Title in the command line tool settings page")
                            .font(.headline)
                        Text(
                            "Roam ships with a `roam` command line tool for controlling your saved Roku and Apple TV devices from Terminal, shell scripts, and automation tools.",
                            comment: "Overview paragraph in the command line tool settings page"
                        )
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 2)

                if case let .installed(path, target, matchesCurrentApp) = status {
                    installedBanner(path: path, target: target, matchesCurrentApp: matchesCurrentApp)
                }
            }

            if status.isInstalled {
                Section {
                    DisclosureGroup(
                        String(localized: "Installation", comment: "Disclosure label for expanding CLI installation instructions when already installed"),
                        isExpanded: $showInstallSection
                    ) {
                        installationContent
                            .padding(.top, 8)
                    }
                    .disclosureGroupStyle(StandardDisclosureGroupStyle())
                }
            } else {
                Section(String(localized: "Installation", comment: "Settings section title for installing the command line tool")) {
                    installationContent
                }
            }

            Section {
                Text(
                    "Commands target your selected TV in Roam by default. Pass `-d <name|ip>` or set `ROAM_DEVICE` to target another saved device.",
                    comment: "Explanation of how the CLI chooses which TV to control"
                )
                .font(.callout)
                .foregroundStyle(.secondary)

                ForEach(examples) { example in
                    CLIExampleRow(command: example.command, summary: example.summary)
                }
            } header: {
                Text("Usage", comment: "Settings section title for command line tool usage examples")
            }

            Section(String(localized: "Notes", comment: "Settings section title for additional CLI notes")) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(
                        "Because Roam is sandboxed, the CLI cannot open file paths directly. Use shell redirection instead, such as `roam batch < script.txt` or `roam headphones --out wav > tv.wav`.",
                        comment: "Note explaining sandbox file redirection in the CLI"
                    )
                    Text(
                        "Run `roam help` for the complete reference, batch syntax, and exit codes.",
                        comment: "Note directing the user to roam help"
                    )
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .navigationTitle(String(localized: "Command Line Tool", comment: "Navigation title for the command line tool settings page"))
        .onAppear {
            status = CLIInstaller.detect()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            status = CLIInstaller.detect()
        }
    }

    private var installationContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(
                // swiftlint:disable:next line_length
                "Run this in Terminal to link `roam` into the first writable folder on your `PATH` (`~/.local/bin`, `~/bin`, `/opt/homebrew/bin`, or `/usr/local/bin`) with no `sudo`. Run without `| sh` first to preview.",
                comment: "Explanation above the no-sudo install-cli Terminal command"
            )
            .font(.callout)
            .foregroundStyle(.secondary)

            CopyableCommandBox(command: CLIInstaller.userInstallCommand)

            Text(
                "Because this creates a symlink to Roam.app, updating Roam keeps the tool up to date. Run `roam install-cli --uninstall | sh` to remove it.",
                comment: "Footnote explaining symlink updates and uninstalling the CLI"
            )
            .font(.caption)
            .foregroundStyle(.secondary)

            DisclosureGroup(
                String(localized: "System-wide install (/usr/local/bin with sudo)", comment: "Disclosure label for the sudo /usr/local/bin install command"),
                isExpanded: $showSystemCommand
            ) {
                VStack(alignment: .leading, spacing: 6) {
                    CopyableCommandBox(command: CLIInstaller.systemInstallCommand)
                    Text(
                        "Available to every user on this Mac and in default shell environments without editing `PATH`.",
                        comment: "Description of the /usr/local/bin install option"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                .padding(.top, 6)
            }
            .disclosureGroupStyle(StandardDisclosureGroupStyle())
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func installedBanner(path: String, target: String, matchesCurrentApp: Bool) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: matchesCurrentApp ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .font(.title3)
                .foregroundStyle(matchesCurrentApp ? .green : .orange)
            VStack(alignment: .leading, spacing: 2) {
                Text(
                    verbatim: matchesCurrentApp
                        ? String(localized: "Command line tool installed", comment: "Success banner title when the roam CLI symlink is installed")
                        : String(localized: "Installed for another copy of Roam", comment: "Warning banner title when the roam CLI symlink points to a different Roam.app")
                )
                .font(.subheadline.weight(.semibold))
                Text(verbatim: path)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                if !matchesCurrentApp {
                    Text(
                        "Points to \(target)",
                        comment: "Subtitle showing which Roam.app binary the existing roam symlink points to"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .background {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill((matchesCurrentApp ? Color.green : Color.orange).opacity(0.12))
        }
        .overlay {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder((matchesCurrentApp ? Color.green : Color.orange).opacity(0.35), lineWidth: 1)
        }
    }
}

private struct CLIExampleRow: View {
    let command: String
    let summary: String

    @State private var copied = false

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: command)
                    .font(.footnote.monospaced())
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)
                Text(summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Button {
                copyTextToPasteboard(command)
                withAnimation(.easeInOut(duration: 0.15)) {
                    copied = true
                }
            } label: {
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    .font(.caption)
                    .foregroundStyle(copied ? .green : .secondary)
                    .contentTransition(.symbolEffect(.replace))
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .help(String(localized: "Copy command", comment: "Tooltip on a button that copies an example CLI command"))
        }
        .padding(.vertical, 2)
        #if !os(visionOS)
            .sensoryFeedback(.success, trigger: copied)
        #endif
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(2))
            withAnimation(.easeInOut(duration: 0.15)) {
                copied = false
            }
        }
    }
}

#if DEBUG
#Preview("Command Line Tool", traits: .fixedLayout(width: 460, height: 640)) {
    NavigationStack {
        CommandLineToolView()
    }
}
#endif
#endif
#endif
