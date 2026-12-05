#if os(iOS)
import SwiftUI

/// The phone's remote screen in one of three layouts. Selection survives
/// changes between them.
enum PhoneRemoteLayout {
    /// The inner display: a device sidebar beside one remote.
    case sidebar
    /// The compact grid's full-screen swipe pager.
    case pager
    /// Exactly one device: the remote alone, with no device navigation.
    case single
}

struct PhoneDeviceDetailPager: View {
    @EnvironmentObject private var appDelegate: RoamAppDelegate
    @Environment(\.layoutDirection) private var layoutDirection
    @AppStorage(UserDefaultKeys.phoneSidebarHidden) private var sidebarHidden = false
    @AppStorage(UserDefaultKeys.touchPadEnabled) private var touchPadEnabled = false
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled
    @Environment(\.accessibilitySwitchControlEnabled) private var switchControlEnabled

    let allDeviceIds: [String]
    let unreadMessages: Int
    let layout: PhoneRemoteLayout
    let onScan: () async -> Void
    let onBackToHome: (() -> Void)?
    let onBlocksDismissChange: ((Bool) -> Void)?

    @Binding private var selectedDeviceId: String?
    @State private var sidebarDropTargetId: String?
    // The page order is frozen at push time. `allDeviceIds` reorders itself
    // underneath us - discovery inserts new devices at the front, and the
    // "recently used" sort moves whatever page the user lands on to the top -
    // and letting that reach the ForEach would slide pages sideways under the
    // user's thumb. Only membership changes are reconciled; see `syncPages`.
    @State private var pagerDeviceIds: [String]
    @State private var showKeyboard: Bool = CommandLine.arguments.contains("-OpenKeyboard")
    @State private var isAppsScrolling: Bool = false
    @State private var lastPagerWidth: CGFloat = 0
    // The ScrollView's `.scrollPosition` binding. Held separately from
    // `selectedDeviceId` so we can briefly drive it to `nil` and back on
    // width changes to force a re-snap to the current page (otherwise
    // rotation leaves the page half-scrolled at the old pixel offset).
    @State private var scrollPositionId: String?
    // Debounces the re-snap so we don't fire mid-rotation when the
    // PreferenceKey reports each intermediate width - wait for the
    // animation to settle, then snap once.
    @State private var resnapTask: Task<Void, Never>?
    // Set once a scroll leaves idle. The page under the scroll position is
    // only committed as the selection when that scroll comes to rest, since
    // the position flips to a neighbor as soon as a swipe starts and drifts
    // while a rotation re-lays out the pages.
    @State private var scrollMoved = false
    // Kept in state so the toolbar waits until the sidebar geometry is ready.
    @State private var sidebarRoom: CGFloat?
    // Whether the bottom bar stands along the trailing edge, as it does on
    // the outer display held sideways. The axis is only readable from inside
    // toolbar content, so the keyboard item reports it here.
    @State private var toolbarIsVertical = false
    // Global frame of the empty slot a vertical bar reserves for the page
    // dots, so the capsule drawn over it lines up in every posture.
    @State private var dotsSlotFrame: CGRect?
    // First page shown by the page dots. Shared by every place the dots are
    // drawn so the window does not jump when the bar changes axis.
    @State private var dotsWindowStart = 0

    init(
        selectedDeviceId: Binding<String?>,
        allDeviceIds: [String],
        unreadMessages: Int,
        layout: PhoneRemoteLayout,
        onScan: @escaping () async -> Void,
        onBackToHome: (() -> Void)? = nil,
        onBlocksDismissChange: ((Bool) -> Void)? = nil
    ) {
        self.layout = layout
        self.onScan = onScan
        self.allDeviceIds = allDeviceIds
        self.unreadMessages = unreadMessages
        self.onBackToHome = onBackToHome
        self.onBlocksDismissChange = onBlocksDismissChange
        _selectedDeviceId = selectedDeviceId
        _scrollPositionId = State(initialValue: selectedDeviceId.wrappedValue)
        _pagerDeviceIds = State(initialValue: allDeviceIds)
    }

    var body: some View {
        GeometryReader { proxy in
            HStack(spacing: 0) {
                if showsSidebar, let sidebarRoom {
                    deviceSidebar
                        .frame(width: sidebarRoom)
                        .ignoresSafeArea(.container, edges: proxy.size.width > proxy.size.height ? [] : .top)
                        .transition(.move(edge: .leading))
                }
                if layout == .pager {
                    pager
                } else if let selectedDeviceId {
                    PhoneDetailPage(
                        deviceId: selectedDeviceId,
                        unreadMessages: unreadMessages,
                        isActive: true,
                        externalShowKeyboard: $showKeyboard
                    )
                    .id(selectedDeviceId)
                } else {
                    ContentUnavailableView(
                        String(localized: "Scanning for devices"),
                        systemImage: "rays"
                    )
                }
            }
            .overlay { verticalBarDots }
            .overlay(alignment: .top) { touchPadStatusStrip }
            // An AppStorage write lands through UserDefaults observation,
            // outside the toggle's withAnimation transaction, so the
            // animation is keyed to the value instead.
            .animation(.snappy, value: showsSidebar)
            .onChange(of: sidebarWidth(in: proxy), initial: true) { _, width in
                sidebarRoom = width
            }
        }
        // The remote stays put under the keyboard; the entry tracks the
        // keyboard on its own. The bar stays too, since hiding it would
        // change the bottom safe area and resize every page.
        .ignoresSafeArea(.keyboard)
        #if DEBUG
            // `-StressKeyboardToggle` opens and closes the entry on its own, the
            // way the keyboard button does, faster than XCUITest can, which
            // waits for the app to go idle before each tap.
            .task {
                guard CommandLine.arguments.contains("-StressKeyboardToggle") else { return }
                var toggles = 0
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(700))
                    toggles += 1
                    Log.userInteraction.notice("Stress keyboard toggle \(toggles, privacy: .public)")
                    withAnimation { showKeyboard.toggle() }
                }
            }
        #endif
        .toolbar(.hidden, for: .navigationBar)
        .applyBuilder {
            if #available(iOS 26.0, *) {
                $0
                    .toolbar { pagerToolbar }
            } else {
                $0
                    .safeAreaInset(edge: .bottom, spacing: 0) {
                        floatingButtonBar
                            .padding(.horizontal, 18)
                            .padding(.top, 8)
                            .padding(.bottom, -10)
                            // Without this, SwiftUI applies its default slow fade to
                            // the inset when the pager zooms in, stretching it
                            // long after the zoom ends.
                            .transaction { $0.animation = nil }
                    }
                    .toolbar(.hidden, for: .bottomBar)
            }
        }
        // A swipe down to the grid would fight typing and the apps row.
        .onChange(of: showKeyboard || isAppsScrolling, initial: true) { _, blocks in
            onBlocksDismissChange?(blocks)
        }
        .onChange(of: allDeviceIds) { _, newIds in
            syncPages(with: newIds)
        }
        .onChange(of: selectedDeviceId, initial: true) { _, newId in
            scrollPositionId = newId
            guard let newId else { return }
            Task {
                do {
                    try await RoamDataHandler.shared.makePrimaryDevice(id: newId)
                } catch {
                    Log.userInteraction.error(
                        "Error setting selected device from pager \(error, privacy: .public)")
                }
            }
        }
    }

    /// Paging steps by the scroll view's full width, but a horizontal safe
    /// area (a vertical toolbar, a landscape notch) narrows the pages to less
    /// than that. The neighbours then peek in and the pages drift off their
    /// stops, so the pager spans the full width and each page insets itself.
    private var pager: some View {
        GeometryReader { bounds in
            pagerScrollView(insets: bounds.safeAreaInsets)
        }
        .ignoresSafeArea(.container, edges: .horizontal)
    }

    private func pagerScrollView(insets: EdgeInsets) -> some View {
        ScrollView(.horizontal) {
            LazyHStack(spacing: 0) {
                ForEach(pagerDeviceIds, id: \.self) { deviceId in
                    PhoneDetailPage(
                        deviceId: deviceId,
                        unreadMessages: unreadMessages,
                        isActive: deviceId == selectedDeviceId,
                        preloads: isNeighborOfSelection(deviceId),
                        externalShowKeyboard: $showKeyboard
                    )
                    .padding(.leading, insets.leading)
                    .padding(.trailing, insets.trailing)
                    .id(deviceId)
                    .containerRelativeFrame(.horizontal)
                }
            }
            .scrollTargetLayout()
        }
        .scrollIndicators(.hidden)
        .scrollTargetBehavior(.paging)
        .scrollPosition(id: $scrollPositionId)
        .scrollDisabled(isAppsScrolling || showKeyboard)
        // While typing, a sideways swipe closes the keyboard instead of paging.
        .simultaneousGesture(
            DragGesture(minimumDistance: 20).onChanged { value in
                if abs(value.translation.width) > abs(value.translation.height) {
                    withAnimation { showKeyboard = false }
                }
            },
            isEnabled: showKeyboard
        )
        .onPreferenceChange(AppsScrollingPreferenceKey.self) { newValue in
            isAppsScrolling = newValue
        }
        .onScrollPhaseChange { _, newPhase in
            handleScrollPhase(newPhase)
        }
        // When the layout width changes (typically on rotation), the paged
        // ScrollView keeps its pixel offset, which leaves the current page
        // half-scrolled. Drive the position to `nil` and then back to the
        // selected device on the next runloop tick so the scroll view
        // re-snaps cleanly.
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { newWidth in
            handleWidthChange(newWidth)
        }
    }

    private func isNeighborOfSelection(_ deviceId: String) -> Bool {
        guard let selected = pagerDeviceIds.firstIndex(where: { $0 == selectedDeviceId }),
            let index = pagerDeviceIds.firstIndex(of: deviceId)
        else {
            return false
        }
        return abs(index - selected) == 1
    }

    // MARK: - Sidebar

    private var sidebarAvailable: Bool {
        layout == .sidebar && sidebarRoom != nil
    }

    private var showsSidebar: Bool {
        sidebarAvailable && !sidebarHidden
    }

    /// A vertical fold reserves the first panel so remote controls stay
    /// clear of the crease. Flat layouts use a compact sidebar in either orientation.
    private func sidebarWidth(in proxy: GeometryProxy) -> CGFloat {
        if #available(iOS 27.1, *),
            let fold = proxy.reservedRegions(kind: .division).first,
            fold.frame.height > fold.frame.width
        {
            return fold.frame.maxX
        }
        return min(240, proxy.size.width * 0.3)
    }

    private var deviceSidebar: some View {
        ScrollView {
            VStack(spacing: 8) {
                ForEach(allDeviceIds, id: \.self) { deviceId in
                    Button {
                        withAnimation(.snappy) { selectedDeviceId = deviceId }
                    } label: {
                        DeviceSidebarCard(deviceId: deviceId)
                            .background {
                                RoundedRectangle(cornerRadius: 18, style: .continuous)
                                    .fill(deviceId == selectedDeviceId
                                        ? AnyShapeStyle(Color.accentColor.opacity(0.25))
                                        : AnyShapeStyle(.regularMaterial))
                            }
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("SidebarDevice_\(deviceId)")
                    .accessibilityAddTraits(deviceId == selectedDeviceId ? .isSelected : [])
                    .deviceActions(
                        deviceId: deviceId,
                        deviceName: nil,
                        onEdit: { appDelegate.navigationPath.showEditDevice = deviceId }
                    )
                    .overlay {
                        if sidebarDropTargetId == deviceId {
                            RoundedRectangle(cornerRadius: 18, style: .continuous)
                                .strokeBorder(Color.accentColor, lineWidth: 2)
                        }
                    }
                    .draggable(deviceId)
                    .dropDestination(for: String.self) { items, _ in
                        sidebarDropTargetId = nil
                        guard let draggedId = items.first else { return false }
                        return moveSidebarDevice(draggedId, toPositionOf: deviceId)
                    } isTargeted: { isTargeted in
                        withAnimation(.snappy) {
                            if isTargeted {
                                sidebarDropTargetId = deviceId
                            } else if sidebarDropTargetId == deviceId {
                                sidebarDropTargetId = nil
                            }
                        }
                    }
                }
            }
            .animation(.snappy, value: allDeviceIds)
            .padding(.horizontal, 12)
            .padding(.top, 24)
            .padding(.bottom, 12)
        }
        .scrollIndicators(.hidden)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            DeviceSidebarFooter(deviceCount: allDeviceIds.count)
        }
        .refreshable { await onScan() }
        .background(.background.secondary)
    }

    private func moveSidebarDevice(_ draggedId: String, toPositionOf targetId: String) -> Bool {
        guard draggedId != targetId,
            let from = allDeviceIds.firstIndex(of: draggedId),
            let to = allDeviceIds.firstIndex(of: targetId)
        else {
            return false
        }

        // The insertion offset uses indices from before the source is removed.
        let destination = to > from ? to + 1 : to
        Task {
            do {
                try await RoamDataHandler.shared.reorderDevices(
                    fromOffsets: IndexSet(integer: from), toOffset: destination)
            } catch {
                Log.userInteraction.error("Error reordering sidebar devices \(error, privacy: .public)")
            }
        }
        return true
    }

    /// Reconciles the frozen page order with the live device list: devices
    /// that went away are dropped and new ones are appended at the end, but
    /// the pages already on screen keep the positions the user learned.
    private func syncPages(with newIds: [String]) {
        guard Set(newIds) != Set(pagerDeviceIds) else { return }
        var next = pagerDeviceIds.filter(newIds.contains)
        next.append(contentsOf: newIds.filter { !next.contains($0) })
        pagerDeviceIds = next
    }

    private func handleScrollPhase(_ phase: ScrollPhase) {
        guard phase == .idle else {
            scrollMoved = true
            return
        }
        guard scrollMoved else { return }
        scrollMoved = false
        guard resnapTask == nil, let settledId = scrollPositionId, settledId != selectedDeviceId else {
            return
        }
        selectedDeviceId = settledId
    }

    /// On a real width change (rotation, split-view resize) the paged
    /// scroll view keeps its old pixel offset, which leaves the current
    /// page half-scrolled. Wait for the rotation animation to settle,
    /// then drive the position binding through a `nil → selected`
    /// re-snap to force a clean alignment. The PreferenceKey fires
    /// multiple times as the layout interpolates, so cancel any
    /// in-flight task on each new value and only the last one runs.
    private func handleWidthChange(_ newWidth: CGFloat) {
        guard newWidth > 0 else { return }
        let previousWidth = lastPagerWidth
        lastPagerWidth = newWidth
        guard abs(newWidth - previousWidth) > 1 else { return }
        let target = selectedDeviceId
        // The zoom-in first lays the pager out at zero width, where every
        // page sits at offset 0, so the initial position lands on the first
        // page. Snap as soon as there is a real width.
        let isFirstLayout = previousWidth == 0
        resnapTask?.cancel()
        resnapTask = Task { @MainActor in
            // Wait past the iOS rotation animation (~0.3s) plus a small
            // buffer so the LazyHStack has settled into the new page
            // widths before we ask the scroll view to snap.
            if !isFirstLayout {
                try? await Task.sleep(for: .milliseconds(450))
            }
            guard !Task.isCancelled else { return }
            scrollPositionId = nil
            // One runloop tick so SwiftUI registers the change before
            // we set it back to the target.
            try? await Task.sleep(for: .milliseconds(16))
            guard !Task.isCancelled else { return }
            scrollPositionId = target
            resnapTask = nil
        }
    }

    @available(iOS 26.0, *)
    @ToolbarContentBuilder
    private var pagerToolbar: some ToolbarContent {
        if showsTouchPadBack {
            ToolbarItem(placement: .bottomBar) {
                TouchPadBackButton(style: .toolbar, press: pressOnActiveDevice)
            }
        }
        if sidebarAvailable {
            ToolbarItem(placement: .bottomBar) {
                Button {
                    sidebarHidden.toggle()
                } label: {
                    Label(
                        String(
                            localized: "Devices",
                            comment: "Accessibility label for the toolbar button that shows or hides the device sidebar on iPhone Duo"
                        ),
                        systemImage: "sidebar.left"
                    )
                }
                .accessibilityIdentifier("SidebarButton")
                .tint(.primary)
            }
        }
        ToolbarItem(placement: .bottomBar) {
            ToolbarAxisReader { isVertical in
                Button {
                    withAnimation { showKeyboard.toggle() }
                } label: {
                    Label(keyboardTitle, systemImage: "keyboard")
                }
                .accessibilityIdentifier("KeyboardButton")
                .tint(.primary)
                .onChange(of: isVertical, initial: true) { _, isVertical in
                    toolbarIsVertical = isVertical
                }
            }
        }
        ToolbarSpacer(.flexible, placement: .bottomBar)
        if appDelegate.voiceCommands.isSupported {
            ToolbarItem(placement: .bottomBar) {
                VoiceCommandButton(controller: appDelegate.voiceCommands)
            }
            .sharedBackgroundVisibility(.hidden)
            ToolbarSpacer(.flexible, placement: .bottomBar)
        }
        ToolbarItem(placement: .bottomBar) {
            if layout != .pager {
                settingsButton
            } else {
                // One item for the dots and the grid, so the bar never runs
                // out of room and moves this into its overflow menu.
                Button {
                    onBackToHome?()
                } label: {
                    HStack(spacing: 10) {
                        if pagerDeviceIds.count > 1, !toolbarIsVertical {
                            pageDots
                        }
                        Image(systemName: "square.grid.2x2")
                    }
                    .padding(.horizontal, 4)
                }
                .accessibilityIdentifier("AllDevicesButton")
                .accessibilityLabel(allDevicesTitle)
                .accessibilityValue(pageIndicatorAccessibility)
                .tint(.primary)
            }
        }
        if layout == .pager, pagerDeviceIds.count > 1, toolbarIsVertical, #available(iOS 27.1, *) {
            // The dots stay horizontal, which a vertical bar cannot hold, so
            // the bar ends with an empty slot below the last button and
            // `verticalBarDots` draws the capsule over it.
            ToolbarItem(placement: .bottomBar) {
                Color.clear
                    .frame(width: 44, height: 44)
                    .onGeometryChange(for: CGRect.self) { proxy in
                        proxy.frame(in: .global)
                    } action: { frame in
                        dotsSlotFrame = frame
                    }
            }
            .axisBehavior(.verticalPreferred)
            .sharedBackgroundVisibility(.hidden)
        }
    }

    /// The page dots for a vertical bar: a capsule as tall as the bar's
    /// buttons, ending at the reserved slot's trailing edge and extending
    /// left over the page.
    @ViewBuilder
    private var verticalBarDots: some View {
        if layout == .pager, toolbarIsVertical, pagerDeviceIds.count > 1, let slot = dotsSlotFrame {
            // Global frames are left to right and the system bar does not
            // mirror in right-to-left languages, so neither does this.
            GeometryReader { proxy in
                let bounds = proxy.frame(in: .global)
                pageDotsOverlay
                    .environment(\.layoutDirection, layoutDirection)
                    .frame(height: slot.height)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                    .padding(.trailing, bounds.maxX - slot.maxX)
                    .padding(.bottom, bounds.maxY - slot.maxY)
            }
            .environment(\.layoutDirection, .leftToRight)
            .ignoresSafeArea()
        }
    }

    private var keyboardTitle: String {
        String(
            localized: "Keyboard",
            comment: "Accessibility label for the floating keyboard toggle on iPhone detail"
        )
    }

    private var settingsButton: some View {
        Button {
            appDelegate.navigationPath.append(.settingsDestination(.global))
        } label: {
            Label(String(localized: "Settings"), systemImage: "gear")
        }
        .accessibilityIdentifier("SettingsButton")
        .tint(.primary)
    }

    private var allDevicesTitle: String {
        String(
            localized: "All devices",
            comment: "Accessibility label for the floating button that returns to the device grid"
        )
    }

    private var pageDots: some View {
        PageDots(
            count: pagerDeviceIds.count,
            selectedIndex: pagerDeviceIds.firstIndex(where: { $0 == selectedDeviceId }) ?? 0,
            windowStart: $dotsWindowStart
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(pageIndicatorAccessibility)
    }

    /// Carries the touch pad's surface up behind the status bar.
    @ViewBuilder
    private var touchPadStatusStrip: some View {
        if showsTouchPadBack, layout != .sidebar {
            Color.clear
                .frame(maxWidth: .infinity)
                .frame(height: 0)
                .background(.regularMaterial, ignoresSafeAreaEdges: .top)
                .allowsHitTesting(false)
        }
    }

    /// Matches `RemoteViewContained`, which shows the pad's own buttons under
    /// VoiceOver and Switch Control.
    private var showsTouchPadBack: Bool {
        touchPadEnabled && !voiceOverEnabled && !switchControlEnabled
    }

    /// Back and Home from the bar, sent to the device the active page controls.
    private func pressOnActiveDevice(_ button: RemoteButton) {
        guard let client = appDelegate.ecpMonitor.ecpClient else { return }
        Task {
            do {
                try await client.pressButton(button)
            } catch {
                Log.connection.notice("Error sending \(button.rawValue, privacy: .public) from the bar: \(error, privacy: .public)")
            }
        }
    }

    private var floatingButtonBar: some View {
        HStack(spacing: 12) {
            if showsTouchPadBack {
                TouchPadBackButton(style: .floating, press: pressOnActiveDevice)
            }
            keyboardButton
            Spacer()
            if layout != .pager {
                settingsButton
            } else {
                allDevicesButton
            }
        }
    }

    private var pageDotsOverlay: some View {
        pageDots
            .padding(.horizontal, 18)
            .frame(maxHeight: .infinity)
            .background(.regularMaterial, in: Capsule())
            .glassEffectIfSupported(in: Capsule())
    }

    private var pageIndicatorAccessibility: String {
        guard let idx = pagerDeviceIds.firstIndex(where: { $0 == selectedDeviceId }) else {
            return ""
        }
        return String(
            format: String(
                localized: "Page %d of %d",
                comment: "Accessibility label for the iPhone detail pager indicator. First int is the current page, second is the total."
            ),
            idx + 1,
            pagerDeviceIds.count
        )
    }

    private var keyboardButton: some View {
        Button {
            withAnimation { showKeyboard.toggle() }
        } label: {
            Image(systemName: "keyboard")
                .font(.title3)
                .frame(width: 44, height: 44)
                .background(.regularMaterial, in: Circle())
                .glassEffectIfSupported(tint: Color.accentColor.opacity(0.18), in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("KeyboardButton")
        .accessibilityLabel(keyboardTitle)
    }

    private var allDevicesButton: some View {
        Button {
            onBackToHome?()
        } label: {
            HStack(spacing: 10) {
                if pagerDeviceIds.count > 1 {
                    pageDots
                }
                Image(systemName: "square.grid.2x2")
                    .font(.title3)
            }
            .padding(.horizontal, 12)
            .frame(minWidth: 44, minHeight: 44)
            .background(.regularMaterial, in: Capsule())
            .glassEffectIfSupported(tint: Color.accentColor.opacity(0.18), in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("AllDevicesButton")
        .accessibilityLabel(allDevicesTitle)
        .accessibilityValue(pageIndicatorAccessibility)
    }
}

private struct PhoneDetailPage: View {
    let deviceId: String
    let unreadMessages: Int
    let isActive: Bool
    var preloads: Bool = false
    @Binding var externalShowKeyboard: Bool

    @State private var deviceLoader: DeviceLoader

    init(
        deviceId: String, unreadMessages: Int, isActive: Bool, preloads: Bool = false,
        externalShowKeyboard: Binding<Bool>
    ) {
        self.deviceId = deviceId
        self.unreadMessages = unreadMessages
        self.isActive = isActive
        self.preloads = preloads
        self._externalShowKeyboard = externalShowKeyboard
        _deviceLoader = State(initialValue: DeviceLoader(deviceId: deviceId, dataHandler: .shared))
    }

    var body: some View {
        RemoteViewContained(
            device: deviceLoader.device,
            unreadMessages: unreadMessages,
            externalShowKeyboard: $externalShowKeyboard,
            hidesKeyboardToolbarButton: true,
            isActive: isActive,
            preloads: preloads,
            touchPadBackInBar: true
        )
    }
}

/// Up to five dots for a horizontally paged view. Past five pages a window
/// slides to keep the selection inside it, and an edge dot shrinks when
/// pages continue beyond it.
private struct PageDots: View {
    static let windowSize = 5
    static let dotSize: CGFloat = 7
    static let edgeDotSize: CGFloat = 4

    let count: Int
    let selectedIndex: Int
    @Binding var windowStart: Int

    var body: some View {
        // Clamp locally: `count` can shrink before `onChange` has moved the
        // window, and a range with start past end would trap.
        let start = min(max(windowStart, 0), max(count - Self.windowSize, 0))
        let end = min(start + Self.windowSize, count)
        HStack(spacing: 8) {
            ForEach(start..<end, id: \.self) { index in
                let continuesBefore = index == start && start > 0
                let continuesAfter = index == end - 1 && end < count
                let size = continuesBefore || continuesAfter ? Self.edgeDotSize : Self.dotSize
                Circle()
                    .fill(index == selectedIndex ? Color.primary : Color.secondary.opacity(0.45))
                    .frame(width: size, height: size)
                    .frame(width: Self.dotSize, height: Self.dotSize)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: selectedIndex)
        .animation(.easeInOut(duration: 0.2), value: start)
        .onChange(of: selectedIndex, initial: true) { _, index in
            windowStart = Self.windowStart(containing: index, from: windowStart, count: count)
        }
        .onChange(of: count) { _, count in
            windowStart = Self.windowStart(containing: selectedIndex, from: windowStart, count: count)
        }
    }

    /// Moves the window only when the selection lands on an edge dot that
    /// has pages beyond it, so paging within the window leaves it still.
    static func windowStart(containing selected: Int, from start: Int, count: Int) -> Int {
        let maxStart = count - windowSize
        guard maxStart > 0 else { return 0 }
        let start = min(max(start, 0), maxStart)
        let firstFull = start + (start > 0 ? 1 : 0)
        let lastFull = start + windowSize - 1 - (start < maxStart ? 1 : 0)
        if selected < firstFull {
            return max(selected - 1, 0)
        }
        if selected > lastFull {
            return min(selected - (windowSize - 2), maxStart)
        }
        return start
    }
}
#endif
