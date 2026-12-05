import SwiftUI

/// Set to `true` while the apps row's horizontal `ScrollView` is in any
/// non-idle phase (tracking/interacting/decelerating/animating). The
/// enclosing pager observes this via `.onPreferenceChange` and applies
/// `.scrollDisabled` so the user's drag inside the apps row can't bleed
/// into a page swipe.
struct AppsScrollingPreferenceKey: PreferenceKey {
    static let defaultValue: Bool = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        value = value || nextValue()
    }
}

#if os(visionOS)
    let globalGridWidth: CGFloat = 100
    let globalGridSpacing: CGFloat = 20
    let globalGridRowSpacing: CGFloat = 20
    let globalGridHeightWithApps: CGFloat = 145
#elseif os(iOS)
    let globalGridWidth: CGFloat = 70
    let globalGridSpacing: CGFloat = 10
    let globalGridRowSpacing: CGFloat = 10
    let globalGridHeightWithApps: CGFloat = 92
#else
    let globalGridWidth: CGFloat = 52
    let globalGridSpacing: CGFloat = 10
    let globalGridRowSpacing: CGFloat = 2
    let globalGridHeightWithApps: CGFloat = 72
#endif

struct AppLinksView: View {
    var handleOpenApp: (AppLink) -> Void
    let rows: Int
    let deviceId: String?
    let showsIcons: Bool
    /// Smaller tiles, for the touch pad layout.
    let compact: Bool

    init(
        handleOpenApp: @escaping (AppLink) -> Void, rows: Int, deviceId: String?, showsIcons: Bool = true,
        compact: Bool = false
    ) {
        self.handleOpenApp = handleOpenApp
        self.rows = rows
        self.deviceId = deviceId
        self.showsIcons = showsIcons
        self.compact = compact
        self._appLoader = State(initialValue: Self.makeAppLoader(deviceId: deviceId))
        self._lastKnownHasApps = State(initialValue: Self.assumesApps(deviceId: deviceId))
    }

    // Devices seen with an empty app list this launch. Every other row starts
    // at full height so a page mounting mid-swipe doesn't grow once its apps
    // load and push the buttons up.
    @MainActor private static var devicesWithoutApps: Set<String> = []

    @MainActor
    private static func assumesApps(deviceId: String?) -> Bool {
        guard let deviceId else { return false }
        return !devicesWithoutApps.contains(deviceId)
    }

    @State private var appLoader: DeviceAppsLoader?
    @State private var lastKnownHasApps: Bool
    @State private var isInnerScrolling: Bool = false

    @ScaledMetric var gridWidth: CGFloat = globalGridWidth
    @ScaledMetric var gridSpacing: CGFloat = globalGridSpacing
    @ScaledMetric var gridRowSpacing: CGFloat = globalGridRowSpacing
    @ScaledMetric var populatedGridHeightScaled: CGFloat = globalGridHeightWithApps

    static let compactScale: CGFloat = 0.74

    var appLinks: [AppLink] {
        appLoader?.apps ?? []
    }

    private var confirmedHasApps: Bool? {
        guard let apps = appLoader?.apps else { return nil }
        return !apps.isEmpty
    }

    private var shouldShowApps: Bool {
        confirmedHasApps ?? lastKnownHasApps
    }

    var gridHeight: CGFloat {
        shouldShowApps ? populatedGridHeightScaled * (compact ? Self.compactScale : 1) : 1
    }

    var totalGridHeight: CGFloat {
        if !shouldShowApps {
            return gridHeight
        } else {
            return gridHeight * CGFloat(rows) + gridRowSpacing * CGFloat(max(rows - 1, 0))
        }
    }

    @Namespace var linkAnimation

    @MainActor
    init(
        deviceId: String?, rows: Int, showsIcons: Bool = true, compact: Bool = false,
        handleOpenApp: @escaping (AppLink) -> Void
    ) {
        self.init(
            handleOpenApp: handleOpenApp, rows: rows, deviceId: deviceId, showsIcons: showsIcons, compact: compact)
    }

    @MainActor
    private static func makeAppLoader(deviceId: String?) -> DeviceAppsLoader? {
        guard let deviceId else { return nil }
        return DeviceAppsLoader(deviceId: deviceId, dataHandler: RoamDataHandler.shared)
    }

    var body: some View {
        GeometryReader { geometry in
            if !appLinks.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHGrid(
                        rows: Array(
                            repeating: GridItem(.fixed(CGFloat(gridHeight)), spacing: gridRowSpacing),
                            count: rows
                        ),
                        spacing: gridSpacing
                    ) {
                        ForEach(Array(appLinks.enumerated()), id: \.element.id) { _, app in
                            AppLinkButton(
                                app: app,
                                showsIcon: showsIcons,
                                compact: compact,
                                action: handleOpenApp
                            )
                                .scrollTransition(.interactive) { content, phase in
                                    content
                                        .scaleEffect(phase != .identity ? 0.7 : 1)
                                        .opacity(phase != .identity ? 0.5 : 1)
                                }
                        }
                    }
                    .scrollTargetLayout()
                    // Lock the scroll content to a strict size: width pins
                    // to the ScrollView's viewport (so a short app list
                    // still spans the full bar for scroll snap), height
                    // matches the grid's intrinsic (rows × gridHeight +
                    // (rows-1) × gridRowSpacing). A `minHeight` here let
                    // LazyHGrid stretch and distribute the extra space
                    // between rows, leaving a visible gap between row 1
                    // and row 2 on visionOS (gridHeight 145pt). The
                    // surrounding `Spacer()`s were similarly redundant -
                    // the grid already fills the viewport width - and
                    // removing them avoids any extra vertical Spacer
                    // expansion inside the ScrollView's layout pass.
                    .frame(
                        minWidth: geometry.frame(in: .global).width,
                        idealHeight: CGFloat(gridHeight) * CGFloat(rows)
                            + gridRowSpacing * CGFloat(max(rows - 1, 0)),
                        maxHeight: CGFloat(gridHeight) * CGFloat(rows)
                            + gridRowSpacing * CGFloat(max(rows - 1, 0))
                    )
#if os(macOS)
                    .captureVerticalScrollWheel()
#endif
                }
                .scrollClipDisabled()
                // A row that fits without scrolling would otherwise hand a
                // sideways drag to the pager and nudge the whole page.
                .scrollBounceBehavior(.always, axes: .horizontal)
                .safeAreaPadding(.horizontal, 4)
                .onScrollPhaseChange { _, newPhase in
                    isInnerScrolling = newPhase != .idle
                }
            }
        }
            .onChange(of: deviceId) { _, newDeviceId in
                appLoader = Self.makeAppLoader(deviceId: newDeviceId)
            }
            .onChange(of: confirmedHasApps) { _, newValue in
                if let newValue {
                    lastKnownHasApps = newValue
                    if let deviceId {
                        if newValue {
                            Self.devicesWithoutApps.remove(deviceId)
                        } else {
                            Self.devicesWithoutApps.insert(deviceId)
                        }
                    }
                }
            }
            .foregroundStyle(.white.opacity(0.8))
            .frame(height: totalGridHeight)
            .animation(.default, value: shouldShowApps)
            .fixedSize(horizontal: false, vertical: true)
            .preference(key: AppsScrollingPreferenceKey.self, value: isInnerScrolling)
    }
}

struct AppLinkButton: View {
    let app: AppLink
    var showsIcon: Bool = true
    var compact: Bool = false
    let action: ( AppLink) -> Void

    @ScaledMetric private var fullGridWidth: CGFloat = globalGridWidth

    private var gridWidth: CGFloat {
        fullGridWidth * (compact ? AppLinksView.compactScale : 1)
    }

    private var appButtonSpacing: CGFloat {
        #if os(macOS)
        return 3
        #else
        return compact ? 5 : 8
        #endif
    }

    // The spinner reads better drawn smaller than a real icon, but it keeps the
    // full-width footprint (via padding rather than a smaller frame) so the row
    // doesn't shift when the icon lands and replaces it.
    private static let pendingIconScale: CGFloat = 0.6

    @ViewBuilder
    private var icon: some View {
        if !showsIcon {
            RoundedRectangle(cornerRadius: 8)
                .fill(.quaternary)
                .aspectRatio(4 / 3, contentMode: .fit)
                .frame(width: gridWidth)
        } else if app.iconIsPending {
            Image(systemName: "rays")
                .resizable()
                .aspectRatio(contentMode: .fit)
                // `.iterative` walks the highlight around one ray at a time,
                // which reads as a spinner; the default fills them cumulatively.
                .symbolEffect(.variableColor.iterative)
                .padding(gridWidth * (1 - Self.pendingIconScale) / 2)
                .frame(width: gridWidth)
        } else {
            FallibleImage(
                from: app.iconURL,
                fallback: "questionmark.app.fill",
                maxSize: gridWidth
            )
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .frame(width: gridWidth)
                .shadow(radius: 4)
        }
    }

    var body: some View {
        Button(action: {
            action(app)
        }, label: {
            VStack(spacing: appButtonSpacing) {
                icon

                Text(app.name)
                #if os(macOS)
                    .font(.caption2)
                #elseif os(visionOS)
                    .font(.body)
                #else
                    .font(compact ? .caption2 : .caption)
                #endif
                    .truncationMode(.tail)
                    .lineLimit(1)
                    .frame(maxWidth: gridWidth)
            }
        })
        .appLinkButtonStyle()
    }
}

private extension View {
    @ViewBuilder
    func appLinkButtonStyle() -> some View {
        self.buttonStyle(.plain)
    }
}

#if DEBUG
#Preview(
    "App Links",
    traits: .sampleData, .fixedLayout(width: 400, height: 300)
) {
    AppLinksView(deviceId: nil, rows: 2, handleOpenApp: { _ in })
        .padding(.bottom, 10)
        .padding(.horizontal, 10)
}
#endif
