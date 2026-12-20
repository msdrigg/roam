import SwiftUI

struct MessageBubble: View {
    let message: Message
    let previous: Message?
    var onRetry: ((String) -> Void)?
    var onAttachmentDownloaded: ((String, Message.SentAttachment) -> Void)?

    @Environment(\.colorScheme) var colorScheme

    @Environment(CelebrationController.self) private var celebration: CelebrationController?

    var shownWeekday: String? {
        if message.isLocallyGenerated {
            return nil
        }

        guard let currentDate = parseDiscordSnowflake(message.id) else {
            return nil
        }

        let calendar = Calendar.current
        let currentComponents = calendar.dateComponents([.year, .month, .day], from: currentDate)
        let formatter = DateFormatter()
        formatter.dateFormat = "EEEE"  // Full weekday name
        formatter.locale = Locale.autoupdatingCurrent
        formatter.timeZone = TimeZone.autoupdatingCurrent
        let weekday = formatter.string(from: currentDate)

        guard let previous, let previousDate = parseDiscordSnowflake(previous.id) else {
            return weekday
        }
        let previousComponents = calendar.dateComponents([.year, .month, .day], from: previousDate)

        if currentComponents != previousComponents {
            return weekday
        }

        return nil
    }

    @AppStorageColor(UserDefaultKeys.customAccentColor) private var meColor: Color = .accentColor

    var color: Color {
        if message.author == .me {
            meColor
        } else {
            Color.support
        }
    }

    var foregroundColor: Color {
        return colorScheme == .dark ? Color.white : Color.black
    }

    var body: some View {
        VStack(spacing: 4) {
            if let shownWeekday {
                HStack {
                    Spacer()
                    Text(shownWeekday)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.top, 4)
            }
            if !message.message.isEmpty {
                MessageFraming(message: message) {
                    MessageViewText(message)
                        // watchOS draws untinted text in the accent tint, which
                        // vanishes on the accent-coloured bubble.
                        .foregroundStyle(foregroundColor)
                        .background(color)
                        .overlay(alignment: .bottomTrailing) {
                            MessageMetadataOverlay(message: message, onRetry: onRetry)
                                .foregroundStyle(Color.secondary)
                        }
                        #if !os(watchOS)
                            #if !os(macOS)
                                .contentShape(
                                    [.contextMenuPreview], RoundedRectangle(cornerRadius: 15))
                            #endif
                            .contextMenu {
                                Button(
                                    action: {
                                        let copying = [message.messageTitle, message.message]
                                            .compactMap { $0 }.joined(separator: "\n")
                                        #if os(macOS)
                                            NSPasteboard.general.clearContents()
                                            NSPasteboard.general.setString(
                                                copying, forType: .string)
                                        #else
                                            UIPasteboard.general.string = copying
                                        #endif
                                    },
                                    label: {
                                        Label(
                                            String(
                                                localized: "Copy",
                                                comment: "Label on a button to copy the text"),
                                            systemImage: "document.on.document")
                                    })
                            }
                        #endif
                }
            }

            if message.id == Message.developerUnlockID {
                celebrateButton
            }

            ForEach(message.sentAttachments, id: \.id) { attachment in
                MessageFraming(message: message) {
                    if isDiagnostics(attachment.filename) {
                        diagnosticsBubble
                    } else {
                        AttachmentView(
                            attachment: attachment,
                            message: message,
                            onDownloaded: { downloaded in
                                onAttachmentDownloaded?(message.id, downloaded)
                            }
                        )
                            .background(color)
                            .frame(minWidth: 120, maxHeight: globalMaxThumbnailSize / 2)
                    }
                }
            }
            .frame(maxWidth: .infinity)

            if let attachment = message.unsentAttachment {
                MessageFraming(message: message) {
                    if isDiagnostics(attachment.filename) {
                        diagnosticsBubble
                    } else {
                        AttachmentView(attachment: attachment, message: message)
                            .background(color)
                            .frame(minWidth: 120, maxHeight: globalMaxThumbnailSize / 2)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func isDiagnostics(_ filename: String) -> Bool {
        filename == DiagnosticsImport.diagnosticsFilename
    }

    /// Stands in for the generic file bubble, which would show "JSON" and offer
    /// a download of a log file the user has no use for.
    private var diagnosticsBubble: some View {
        VStack(alignment: .trailing, spacing: 0) {
            Label {
                Text("Shared Diagnostics")
                    .font(.body.bold())
            } icon: {
                Image(systemName: "stethoscope")
            }
            .foregroundStyle(foregroundColor)
            .padding(.top, 10)
            .padding(.horizontal, 12)
            .padding(.bottom, 2)

            MessageMetadataOverlay(message: message, onRetry: onRetry)
                .foregroundStyle(Color.secondary)
        }
        .background(color)
    }

    /// Sits under the unlock bubble, aligned with it, so it reads as part of
    /// that message rather than as a stray control in the conversation.
    @ViewBuilder
    private var celebrateButton: some View {
        HStack {
            Button {
                celebration?.celebrate()
            } label: {
                Label(
                    String(localized: "Celebrate", comment: "Button that sets off confetti in the chat"),
                    systemImage: "party.popper.fill"
                )
            }
            .buttonStyle(.glassIfSupported(isProminent: true))

            Spacer()
        }
        .padding(.leading, 10)
        .padding(.top, 2)
    }
}

struct MessageMetadataOverlay: View {
    let message: Message
    /// Supplied where a failed message can actually be retried. The attachment
    /// previews reuse this overlay without a live outbox behind them, so it is
    /// optional and the control is inert rather than absent when it is missing.
    var onRetry: ((String) -> Void)?
    @ScaledMetric var fontSize: CGFloat = 12

    var body: some View {
        HStack(alignment: .center, spacing: 3) {
            if message.aiMessage {
                HStack(alignment: .center, spacing: 2) {
                    Text("AI")
                    Image(systemName: "cpu")
                        .imageScale(.small)
                }
                .accessibilityLabel(Text("AI response"))
            } else if message.humanSupportMessage {
                HStack(alignment: .center, spacing: 2) {
                    Text("Scott")
                    Image(systemName: "person.fill")
                        .imageScale(.small)
                }
                .accessibilityLabel(Text("Scott response"))
            }
            #if !os(watchOS)
                if let shownTime = message.shownTime {
                    Text(shownTime)
                }
            #endif
            if message.showSending {
                Image(systemName: "rays")
                    .symbolEffect(.variableColor)
            }
            if message.sendFailed {
                Button {
                    onRetry?(message.id)
                } label: {
                    Label("Not sent, tap to retry", systemImage: "exclamationmark.circle")
                }
                .buttonStyle(.plain)
                .foregroundStyle(.red)
                .disabled(onRetry == nil)
            }
        }
        .font(.caption)
        .padding(.bottom, 4)
        .padding(.horizontal, 10)
    }
}

struct MessageFraming<C: View>: View {
    let message: Message
    let content: () -> C

    init(message: Message, @ViewBuilder content: @escaping () -> C) {
        self.message = message
        self.content = content
    }

    var body: some View {
        HStack {
            if message.author == .me {
                Spacer()
                content()
                    .cornerRadius(15)
                    .padding(.trailing, 10)
                    #if !os(watchOS)
                        .containerRelativeFrame(
                            .horizontal, alignment: .topTrailing
                        ) { length, _ in
                            return length / 3.0 * 2.0
                        }
                    #endif
            } else {
                content()
                    .cornerRadius(15)
                    .padding(.leading, 10)
                    #if !os(watchOS)
                        .containerRelativeFrame(
                            .horizontal, alignment: .topLeading
                        ) { length, _ in
                            return length / 3.0 * 2.0
                        }
                    #endif
                Spacer()
            }
        }
    }
}

// swiftlint:disable:next force_try
@MainActor private let linkDetector = try! Regex(
    #"https?:\/\/(www\.)?[-a-zA-Z0-9@:%._\+~#=]{1,256}\.[a-zA-Z0-9()]{1,6}\b([-a-zA-Z0-9()@:%_\+.~#?&//=]*)"#
)

private struct LinkedText: View {
    let text: String
    let replaced: String

    init(_ text: String) {
        self.text = text

        // find the ranges of the string that have URLs
        replaced = text.replacing(
            linkDetector, with: { match in "[\(text[match.range])](\(text[match.range]))" })
    }

    var body: Text {
        Text(.init(replaced))
    }
}

struct SupportTypingIndicator: View {
    var body: some View {
        MessageFraming(
            message: Message(id: "support-typing-indicator", message: "", author: .support)
        ) {
            TypingIndicator()
                #if os(macOS)
                    .padding(.vertical, 8)
                #else
                    .padding(.vertical, 12)
                #endif
                .padding(.horizontal, 12)
                .background(Color.support)
        }
    }
}

extension Color {
    static var support: Color {
        Color.gray.opacity(0.5)
    }
}

private struct TypingIndicator: View {
    @State private var isAnimating = false

    var body: some View {
        HStack(spacing: 5) {
            ForEach(0..<3, id: \.self) { index in
                Circle()
                    .frame(width: 8, height: 8)
                    .foregroundColor(.gray)
                    .opacity(isAnimating ? 0.3 : 1.0)
                    .animation(
                        Animation.easeInOut(duration: 0.6)
                            .repeatForever()
                            .delay(Double(index) * 0.2),
                        value: isAnimating
                    )
            }
        }
        .onAppear {
            isAnimating = true
        }
    }
}
private struct MessageViewText: View {
    let message: Message

    init(_ message: Message) {
        self.message = message
    }

    var alignment: HorizontalAlignment {
        if message.author == .support {
            return .leading
        } else if message.author == .me {
            return .trailing
        } else {
            return .trailing
        }
    }

    var extraSpacing: String {
        var count: Int = 0
        #if !os(watchOS)
            if let st = message.shownTime {
                count += st.count * 4 / 3 + 4
            }

            if message.showSending && message.shownTime != nil {
                count += 2
            }
            if message.showSending {
                count += 2
            }
            if message.aiMessage {
                count += 5
            } else if message.humanSupportMessage {
                count += 9
            }
        #else
            if message.showSending {
                count += 4
            }
            if message.aiMessage {
                count += 3
            } else if message.humanSupportMessage {
                count += 7
            }
        #endif

        if count > 0 {
            return String(repeating: " ", count: count) + "⠀"
        } else {
            return ""
        }
    }

    var body: some View {
        VStack(alignment: alignment, spacing: 10) {
            if let title = message.messageTitle {
                Text(title)
                    .foregroundStyle(.secondary)
                    .textCase(.uppercase)
                    .font(.caption)
            }
            LinkedText(message.expandMessage() + extraSpacing)
            if message.robotMessage {
                Text("P.S. This is an auto-reply. 🤖")
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 10)
    }
}

extension Message {
    var shownTime: String? {
        if self.showSending {
            return Date.now.formatted(date: .omitted, time: .shortened)
        }
        if self.isLocallyGenerated {
            return nil
        }

        let time = parseDiscordSnowflake(self.id)
        return time?.formatted(date: .omitted, time: .shortened)
    }

    var showSending: Bool {
        // A message we have stopped retrying is not "sending" any more, and
        // saying otherwise leaves a spinner running forever over something that
        // will never move on its own.
        if self.sendFailed {
            return false
        }

        if self.lastSendAttempt != nil {
            return true
        }

        if !self.fetchedBackend && !self.isLocallyGenerated {
            return true
        }

        return false
    }
}

#if DEBUG
    #Preview("Typing Indicator") {
        SupportTypingIndicator()
            .padding()
    }

    #Preview("Messaging Attachment") {
        MessageBubble(message: getAttachmentMessage(), previous: nil)
            .padding()
    }

    func getAttachmentMessage() -> Message {
        var m = Message(
            id: "123",
            message: "Hi Scott, this is a test message",
            author: .me,
            attachments: [
                Message.SentAttachment(
                    id: "hi",
                    dataHash: "nil",
                    dataSize: 0,
                    filename: "diagnostics.json",
                    mimetype: "application/json"
                )
            ]
        )
        m.lastSendAttempt = .now
        return m
    }

    #Preview("Shared Diagnostics") {
        MessageBubble(
            message: Message(
                id: "124",
                message: "",
                author: .me,
                attachments: [
                    Message.SentAttachment(
                        id: "diag",
                        dataHash: "nil",
                        dataSize: 0,
                        filename: DiagnosticsImport.diagnosticsFilename,
                        mimetype: "application/json"
                    )
                ]
            ), previous: nil
        )
        .padding()
    }

    #Preview("Messaging Bubble") {
        MessageBubble(
            message: Message(
                id: "123",
                message: "Hi Scott, this is a test message",
                author: .me
            ), previous: nil
        )
        .padding()
    }

    #Preview("Messaging Bubble Response") {
        MessageBubble(
            message: Message(
                id: "123",
                message: "Hi dude, this is a response message with a https://example.com link",
                author: .support
            ), previous: nil
        )
        .padding()
    }

    #Preview("Messaging Bubble Response Robot") {
        MessageBubble(
            message: Message(
                id: "123",
                message: "Hi dude, this is a response message [https://test.com]",
                author: .support,
                robotMessage: true
            ), previous: nil
        )
        .padding()
    }
#endif
