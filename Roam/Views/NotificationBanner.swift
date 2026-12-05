import SwiftUI
import Foundation

/// True while something occupies the remote's bottom banner slot. On iPhone
/// that slot otherwise sits under the pager's floating button bar.
struct BottomBannerVisibleKey: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        value = value || nextValue()
    }
}

#if os(watchOS)
struct NotificationBanner: View {
    let message: String
    let level: Level
    let onDismiss: (() -> Void)?
    let onClick: (() -> Void)?

    @Environment(\.colorScheme) private var colorScheme
    @AppStorageColor(UserDefaultKeys.customAccentColor) private var customAccentColor: Color = .accentColor

    init(message: String, onClick: (() -> Void)? = nil, onDismiss: (() -> Void)? = nil, level: Level = .error) {
        self.message = message
        self.onDismiss = onDismiss
        self.level = level
        self.onClick = onClick
    }

    var body: some View {
        VStack {
            if let onClick {
                Button(action: onClick, label: {
                    Text(message)
                        .font(.footnote)
                        .minimumScaleFactor(0.8)
                        .foregroundStyle(
                            colorScheme == .dark ? Color.white.opacity(0.8) : Color.black.opacity(0.8)
                        )
                        .frame(maxWidth: .infinity)
                        .padding()
                        .background(backgroundColor)
                        .cornerRadius(8)
                })
                .buttonStyle(.plain)
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text(message)
                            .font(.subheadline)
                        Spacer()
                    }

                    if let onDismiss {
                        Button("Dismiss", systemImage: "x.circle.fill", action: onDismiss)
                            .controlSize(.small)
                            .labelStyle(.titleAndIcon)
                            .buttonStyle(.plain)
                    }
                }
                .foregroundStyle(
                    Color.white.opacity(0.8)
                )
                .frame(maxWidth: .infinity)
                .padding()
                .background(backgroundColor)
                .cornerRadius(8)
            }
            Spacer()
        }
    }

    private var backgroundColor: Color {
        switch level {
        case .info:
            customAccentColor.opacity(0.3)
        case .warning:
            Color.orange.opacity(0.3)
        case .error:
            Color.red.opacity(0.3)
        }
    }

    enum Level {
        case warning, error, info
    }
}
#else
/// One line of status under the remote, styled like `TimedMuteStatusPill` so
/// stacked banners read as a set.
struct NotificationBanner: View {
    let message: String
    let level: Level
    let systemImage: String?
    let onDismiss: (() -> Void)?
    let onClick: (() -> Void)?

    @AppStorageColor(UserDefaultKeys.customAccentColor) private var customAccentColor: Color = .accentColor
    @State private var shownHeight: CGFloat = 0
    @State private var fullHeight: CGFloat = 0
    @State private var showsFullMessage = false

    init(
        message: String,
        onClick: (() -> Void)? = nil,
        onDismiss: (() -> Void)? = nil,
        level: Level = .error,
        systemImage: String? = nil
    ) {
        self.message = message
        self.onDismiss = onDismiss
        self.level = level
        self.systemImage = systemImage
        self.onClick = onClick
    }

    var body: some View {
        HStack(spacing: 8) {
            if let onClick {
                Button(action: onClick) {
                    HStack(spacing: 8) {
                        icon
                        messageText
                        Image(systemName: "chevron.forward")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            } else if isTruncated {
                Button {
                    showsFullMessage = true
                } label: {
                    HStack(spacing: 8) {
                        icon
                        messageText
                        Image(systemName: "chevron.forward")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint(String(
                    localized: "Shows the whole message",
                    comment: "Accessibility hint on a banner whose text is cut off"
                ))
                .popover(isPresented: $showsFullMessage) {
                    BannerFullMessage(message: message, systemImage: systemImage ?? level.systemImage, tint: tint)
                }
            } else {
                icon
                messageText
            }

            if let onDismiss {
                BannerDismissButton(action: onDismiss)
            }
        }
        .bannerPill(tint: tint)
        .help(message)
        .preference(key: BottomBannerVisibleKey.self, value: true)
    }

    private var icon: some View {
        Image(systemName: systemImage ?? level.systemImage)
            .foregroundStyle(tint)
    }

    private var isTruncated: Bool {
        fullHeight > shownHeight + 1
    }

    /// Measures the text at its full height beside the clipped one, so a
    /// message only becomes tappable when two lines cut it off.
    private var messageText: some View {
        Text(message)
            .truncationMode(.tail)
            .onGeometryChange(for: CGFloat.self, of: \.size.height) { shownHeight = $0 }
            .background {
                Text(message)
                    .lineLimit(nil)
                    .fixedSize(horizontal: false, vertical: true)
                    .hidden()
                    .onGeometryChange(for: CGFloat.self, of: \.size.height) { fullHeight = $0 }
            }
    }

    private var tint: Color {
        switch level {
        case .info:
            customAccentColor
        case .warning:
            Color.orange
        case .error:
            Color.red
        }
    }

    enum Level {
        case warning, error, info

        var systemImage: String {
            switch self {
            case .info: "info.circle.fill"
            case .warning: "exclamationmark.triangle.fill"
            case .error: "exclamationmark.octagon.fill"
            }
        }
    }
}

/// A banner's whole message, in a sheet sized to it on iPhone and a popover
/// elsewhere.
private struct BannerFullMessage: View {
    let message: String
    let systemImage: String
    let tint: Color

    var body: some View {
        #if os(iOS)
            FittedSheet { content }
        #else
            content
        #endif
    }

    private var content: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: systemImage)
                .foregroundStyle(tint)
            // The popover inherits the banner pill's two-line limit.
            Text(message)
                .lineLimit(nil)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .font(.body)
        .padding(20)
        .padding(.top, 8)
        .frame(idealWidth: 360)
    }
}

#if os(iOS)
    /// Sizes the detent to the scroll content plus the sheet's safe-area
    /// insets, and scrolls when that exceeds the screen at large type sizes.
    private struct FittedSheet<Content: View>: View {
        @ViewBuilder let content: Content
        @State private var height: CGFloat = 200

        var body: some View {
            ScrollView {
                content
            }
            .scrollBounceBehavior(.basedOnSize)
            .onScrollGeometryChange(for: CGFloat.self) { geometry in
                geometry.contentSize.height + geometry.contentInsets.top + geometry.contentInsets.bottom
            } action: { _, newHeight in
                height = newHeight
            }
            .presentationCompactAdaptation(.sheet)
            .presentationDetents([.height(height)])
            .presentationDragIndicator(.visible)
        }
    }
#endif

struct BannerDismissButton: View {
    let action: () -> Void

    var body: some View {
        Button(
            String(localized: "Dismiss", comment: "Button that hides a banner under the remote"),
            systemImage: "xmark.circle.fill",
            action: action
        )
        .labelStyle(.iconOnly)
        .foregroundStyle(.secondary)
        .buttonStyle(.plain)
    }
}

extension View {
    /// The shared banner shape: a capsule on one line, a rounded card on two.
    func bannerPill(tint: Color) -> some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        return self
            .font(.footnote.weight(.medium))
            .lineLimit(2)
            .multilineTextAlignment(.leading)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .frame(minHeight: 32)
            .background(tint.opacity(0.18), in: shape)
            .background(.regularMaterial, in: shape)
            .frame(maxWidth: 420)
    }
}
#endif

#if DEBUG
#Preview("Clickable") {
    NotificationBanner(message: String("Message (clickable)"), onDismiss: {})
        .padding()
}

#Preview("Not clickable") {
    NotificationBanner(message: String("Message (not clickable)"))
        .padding()
}

#Preview("Info") {
    NotificationBanner(message: String("Message (not clickable)"), level: .info)
        .padding()
}
#endif
