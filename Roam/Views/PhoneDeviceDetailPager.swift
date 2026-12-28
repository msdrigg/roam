#if os(iOS)
import RoamAppleTV
import SwiftUI

/// Lets the remote's device name list the pager's devices and switch to one.
struct DeviceSwitcher {
    let devices: [(id: String, name: String)]
    let selectedId: String?
    let select: (String) -> Void
}

extension EnvironmentValues {
    @Entry var deviceSwitcher: DeviceSwitcher?
}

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
    @State private var unpairedAppleTVs = UnpairedAppleTVList()
    @State private var appleTVPairing: AppleTVService?
    // The page order is frozen at push time. `allDeviceIds` reorders itself
    // underneath us - discovery inserts new devices at the front, and the
    // "recently used" sort moves whatever page the user lands on to the top -
    // and letting that reach the ForEach would slide pages sideways under the
    // user's thumb. Only membership changes are reconciled; see `syncPages`.
    @State private var pagerDeviceIds: [String]
    @State private var showKeyboard: Bool = CommandLine.arguments.contains("-OpenKeyboard")
    // Each headphones tap in the bar, handled by the active page.
    @State private var barHeadphonesPresses = 0
    @State private var showAudioSyncSheet = false
    @State private var deviceNames: [String: String] = [:]
    // Whether the touch on the dots capsule has moved far enough to be a
    // swipe, so lifting it does not also open the device grid.
    @State private var dotsSwiping = false
    @GestureState private var dotsDragActive = false
    // When the current touch on the capsule landed. One held long enough to
    // open the context menu does not also open the grid when it lifts.
    @State private var dotsTouchStart = Date.distantPast
    @State private var pagerScroll = PagerScrollHandle()
    @State private var isAppsScrolling: Bool = false
    @State private var lastPagerWidth: CGFloat = 0
    // The ScrollView's position. Held separately from `selectedDeviceId` so
    // we can briefly clear it and scroll back on width changes to force a
    // re-snap to the current page (otherwise rotation leaves the page
    // half-scrolled at the old pixel offset), and so a swipe on the bar can
    // move the pages by points.
    @State private var scrollPosition: ScrollPosition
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
        _scrollPosition = State(initialValue: selectedDeviceId.wrappedValue.map { ScrollPosition(id: $0) }
            ?? ScrollPosition(idType: String.self))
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
                        externalShowKeyboard: $showKeyboard,
                        barHeadphonesPresses: barHeadphonesPresses,
                        touchPadFullBleed: layout != .sidebar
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
            guard let newId else { return }
            scrollPosition.scrollTo(id: newId)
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
                        externalShowKeyboard: $showKeyboard,
                        barHeadphonesPresses: barHeadphonesPresses
                    )
                    .padding(.leading, insets.leading)
                    .padding(.trailing, insets.trailing)
                    .id(deviceId)
                    .containerRelativeFrame(.horizontal)
                }
            }
            .scrollTargetLayout()
            .background(EnclosingScrollViewReader(handle: pagerScroll))
        }
        .scrollIndicators(.hidden)
        .environment(\.deviceSwitcher, deviceSwitcher)
        .sensoryFeedback(.selection, trigger: selectedDeviceId)
        .task(id: pagerDeviceIds) {
            var names: [String: String] = [:]
            for id in pagerDeviceIds {
                names[id] = await RoamDataHandler.shared.requestDevice(id: id)?.name
            }
            deviceNames = names
        }
        .scrollTargetBehavior(.paging)
        // The bottom bar otherwise draws its scroll edge blur over the pager,
        // which only scrolls sideways, as a constant strip behind the buttons.
        .applyBuilder {
            if #available(iOS 26.0, *) {
                $0.scrollEdgeEffectHidden(true, for: .bottom)
            } else {
                $0
            }
        }
        .scrollPosition($scrollPosition)
        // One device fits the pager, which should then not bounce under a
        // drag that missed the pad and the apps row.
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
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
        .onGeometryChange(for: CGFloat.self, of: \.size.width) { newWidth in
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
                ForEach(unpairedAppleTVs.services) { service in
                    Button {
                        appleTVPairing = service
                    } label: {
                        UnpairedAppleTVCard(service: service)
                            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("UnpairedAppleTV_\(service.id)")
                }
            }
            .animation(.snappy, value: allDeviceIds)
            .padding(.horizontal, 12)
            .padding(.top, 24)
            .padding(.bottom, 12)
        }
        .appleTVPairingSheet(item: $appleTVPairing)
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
        guard resnapTask == nil, !dotsDragActive else { return }
        // A rest between pages, where no page id is reported, goes back to
        // the selected page.
        guard let settledId = scrollPosition.viewID(type: String.self) else {
            settleOnSelectedPage()
            return
        }
        if settledId != selectedDeviceId {
            selectedDeviceId = settledId
        }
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
            scrollPosition = ScrollPosition(idType: String.self)
            // One runloop tick so SwiftUI registers the change before
            // we scroll back to the target.
            try? await Task.sleep(for: .milliseconds(16))
            guard !Task.isCancelled else { return }
            if let target {
                scrollPosition.scrollTo(id: target)
            }
            resnapTask = nil
        }
    }

    @available(iOS 26.0, *)
    @ToolbarContentBuilder
    private var pagerToolbar: some ToolbarContent {
        if barCarriesHeadphones {
            ToolbarItem(placement: .bottomBar) {
                headphonesButton(.toolbar)
            }
            .sharedBackgroundVisibility(.hidden)
            ToolbarSpacer(.flexible, placement: .bottomBar)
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
        if usesTouchPad {
            // With headphones mode on its own, the mic shares the keyboard's capsule.
            if showsVoiceButton {
                ToolbarItem(placement: .bottomBar) {
                    VoiceCommandButton(controller: appDelegate.voiceCommands, diameter: 36)
                }
            }
            ToolbarSpacer(.flexible, placement: .bottomBar)
        } else {
            ToolbarSpacer(.flexible, placement: .bottomBar)
            if showsVoiceButton {
                ToolbarItem(placement: .bottomBar) {
                    VoiceCommandButton(controller: appDelegate.voiceCommands)
                }
                .sharedBackgroundVisibility(.hidden)
                ToolbarSpacer(.flexible, placement: .bottomBar)
            }
        }
        ToolbarItem(placement: .bottomBar) {
            if layout != .pager {
                settingsButton
            } else {
                // One item for the dots and the grid, so the bar never runs
                // out of room and moves this into its overflow menu.
                allDevicesControl(showsDots: !toolbarIsVertical, font: .body)
            }
        }
        .sharedBackgroundVisibility(layout == .pager ? .hidden : .automatic)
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

    private func openSettings() {
        appDelegate.navigationPath.append(.settingsDestination(.global))
    }

    private var settingsButton: some View {
        Button(action: openSettings) {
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

    private var deviceSwitcher: DeviceSwitcher? {
        guard layout == .pager, pagerDeviceIds.count > 1 else { return nil }
        return DeviceSwitcher(
            devices: pagerDeviceIds.map { ($0, deviceNames[$0] ?? "") }.filter { !$0.name.isEmpty },
            selectedId: selectedDeviceId,
            select: { id in withAnimation(.snappy) { selectedDeviceId = id } }
        )
    }

    /// A sideways drag across the dots scrolls the pages, magnified, like
    /// swiping Safari's tab bar, while a tap still opens the grid.
    private var pagingSwipe: some Gesture {
        DragGesture(minimumDistance: 0)
            .updating($dotsDragActive) { _, active, _ in active = true }
            .onChanged { value in
                if !dotsSwiping, abs(value.translation.width) > 12 {
                    dotsSwiping = true
                }
                guard dotsSwiping else { return }
                pagerScroll.drag(by: value.translation.width * Self.barDragGain)
            }
            .onEnded { value in
                guard dotsSwiping else {
                    if value.time.timeIntervalSince(dotsTouchStart) < 0.45 {
                        onBackToHome?()
                    }
                    return
                }
                dotsSwiping = false
                settleBarDrag(velocity: value.velocity.width * Self.barDragGain)
            }
    }

    private var selectedIndex: Int? {
        pagerDeviceIds.firstIndex(where: { $0 == selectedDeviceId })
    }

    /// Pages travelled per point of thumb travel on the dots, so a short
    /// slide across the capsule moves a whole page.
    private static let barDragGain: CGFloat = 2.5

    /// Lands a bar drag on a whole page the way a paging scroll view does:
    /// the nearest page, or the next one after a flick, then commits the
    /// selection once the scroll view is there.
    private func settleBarDrag(velocity: CGFloat) {
        guard let landed = pagerScroll.settle(velocity: velocity, pageCount: pagerDeviceIds.count) else {
            settleOnSelectedPage()
            return
        }
        let target = pagerDeviceIds[landed]
        pagerScroll.animate(toPage: landed, velocity: velocity) {
            selectedDeviceId = target
        }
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
        if usesTouchPad, layout != .sidebar {
            Color.clear
                .frame(maxWidth: .infinity)
                .frame(height: 0)
                .background(.regularMaterial, ignoresSafeAreaEdges: .top)
                .allowsHitTesting(false)
        }
    }

    /// Matches `RemoteViewContained`, which shows the button grid instead of
    /// the pad under VoiceOver and Switch Control.
    private var usesTouchPad: Bool {
        touchPadEnabled && !voiceOverEnabled && !switchControlEnabled
    }

    /// Beside the sidebar the pad is an inset card with headphones in its own header.
    private var barCarriesHeadphones: Bool {
        usesTouchPad && layout != .sidebar && !appDelegate.ecpMonitor.isAppleTV
    }

    private var showsVoiceButton: Bool {
        appDelegate.voiceCommands.isAvailable(appleTV: appDelegate.ecpMonitor.isAppleTV)
    }

    private func headphonesButton(_ style: TouchPadHeadphonesButton.Style) -> some View {
        TouchPadHeadphonesButton(
            style: style,
            isEnabled: appDelegate.headphonesMode.isEnabled(for: selectedDeviceId),
            press: { barHeadphonesPresses += 1 })
        .contextMenu {
            Button {
                showAudioSyncSheet = true
            } label: {
                Label(
                    String(localized: "Audio Sync", comment: "Context menu action on headphones button to open audio sync calibration"),
                    systemImage: "slider.horizontal.3"
                )
            }
        }
        .sheet(isPresented: $showAudioSyncSheet) {
            if let deviceId = selectedDeviceId {
                AudioSyncSheet(
                    deviceId: deviceId,
                    deviceName: deviceNames[deviceId] ?? String(localized: "TV", comment: "Fallback TV name in audio sync sheet")
                )
            }
        }
    }

    private var floatingButtonBar: some View {
        HStack(spacing: 12) {
            if barCarriesHeadphones {
                headphonesButton(.floating)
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
        allDevicesControl(showsDots: true, font: .title3)
    }

    /// The dots and the grid glyph as one control. A system bar button holds
    /// a touch until it lifts, so this is drawn here and reads the drag
    /// itself: a tap opens the grid and a drag moves the pages.
    private func allDevicesControl(showsDots: Bool, font: Font) -> some View {
        HStack(spacing: 10) {
            if showsDots, pagerDeviceIds.count > 1 {
                pageDots
            }
            Image(systemName: "square.grid.2x2")
                .font(font)
        }
        .padding(.horizontal, 14)
        .frame(minWidth: 48, minHeight: 48)
        .background(.regularMaterial, in: Capsule())
        .glassEffectIfSupported(tint: Color.accentColor.opacity(0.18), isInteractive: false, in: Capsule())
        .contentShape(Capsule())
        .scaleEffect(dotsDragActive && !dotsSwiping ? 0.94 : 1)
        .animation(.spring(duration: 0.2), value: dotsDragActive && !dotsSwiping)
        .gesture(pagingSwipe)
        .contentShape(.contextMenuPreview, Capsule())
        .contextMenu {
            Button(String(localized: "Settings"), systemImage: "gear", action: openSettings)
        }
        .onChange(of: dotsDragActive) { _, active in
            // A drag the system cancelled never reaches `onEnded`.
            if active {
                dotsTouchStart = Date()
            } else {
                settleBarDrag(velocity: 0)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("AllDevicesButton")
        .accessibilityLabel(allDevicesTitle)
        .accessibilityValue(pageIndicatorAccessibility)
        .accessibilityAction { onBackToHome?() }
        .accessibilityAction(named: String(localized: "Settings"), openSettings)
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: stepPage(1)
            case .decrement: stepPage(-1)
            @unknown default: break
            }
        }
    }

    private func stepPage(_ delta: Int) {
        guard let index = selectedIndex, pagerDeviceIds.indices.contains(index + delta) else { return }
        let target = pagerDeviceIds[index + delta]
        withAnimation(.smooth(duration: 0.3)) {
            selectedDeviceId = target
            scrollPosition.scrollTo(id: target)
        }
    }

    /// Puts the pager back on a whole page after a drag from the bar.
    private func settleOnSelectedPage() {
        dotsSwiping = false
        guard !pagerScroll.isAnimating, let selectedDeviceId, scrollPosition.viewID(type: String.self) != selectedDeviceId else { return }
        withAnimation(.smooth(duration: 0.3)) {
            scrollPosition.scrollTo(id: selectedDeviceId)
        }
    }
}

/// The UIKit scroll view behind the pager, so a drag on the bar can move it
/// the way a finger on the pages does. SwiftUI's scroll position snaps any
/// point it is given to a page.
@MainActor
final class PagerScrollHandle {
    weak var scrollView: UIScrollView?
    private var dragStartX: CGFloat?
    private(set) var isAnimating = false

    /// Content offsets grow to the right on screen unless a right-to-left
    /// layout mirrored the scroll view.
    private var screenDirection: CGFloat {
        guard let scrollView else { return 1 }
        let origin = scrollView.convert(CGPoint.zero, to: nil)
        let unit = scrollView.convert(CGPoint(x: 1, y: 0), to: nil)
        return unit.x >= origin.x ? 1 : -1
    }

    func drag(by translation: CGFloat) {
        guard let scrollView, !isAnimating else { return }
        let start = dragStartX ?? scrollView.contentOffset.x
        dragStartX = start
        let maxX = max(0, scrollView.contentSize.width - scrollView.bounds.width)
        var x = start - translation * screenDirection
        // Rubber band past either end, as a scroll view would.
        if x < 0 {
            x *= 0.2
        } else if x > maxX {
            x = maxX + (x - maxX) * 0.2
        }
        scrollView.contentOffset.x = x
    }

    /// The page a released drag lands on, or nil when no drag moved the pager.
    /// Clears the drag, so a second call for the same drag returns nil.
    func settle(velocity: CGFloat, pageCount: Int) -> Int? {
        defer { dragStartX = nil }
        guard let scrollView, let start = dragStartX, scrollView.bounds.width > 0, pageCount > 0 else { return nil }
        let width = scrollView.bounds.width
        let startPage = Int((start / width).rounded())
        let position = scrollView.contentOffset.x / width
        let contentVelocity = -velocity * screenDirection
        var page = Int(position.rounded())
        if contentVelocity > 300, position > CGFloat(startPage) {
            page = startPage + 1
        } else if contentVelocity < -300, position < CGFloat(startPage) {
            page = startPage - 1
        }
        return min(max(page, 0), pageCount - 1)
    }

    /// Springs to the page, starting at the finger's speed so a flick
    /// carries into the snap and a slow release settles gently. Driven a
    /// frame at a time: a UIView animation sets the final offset at once, and
    /// the lazy pager then drops the page being left while it is on screen.
    func animate(toPage page: Int, velocity: CGFloat = 0, completion: @escaping () -> Void) {
        guard let scrollView else {
            completion()
            return
        }
        snap?.cancel()
        isAnimating = true
        let target = CGFloat(page) * scrollView.bounds.width
        snap = PagerSnap(
            scrollView: scrollView,
            target: target,
            velocity: -velocity * screenDirection
        ) { [weak self] in
            self?.isAnimating = false
            self?.snap = nil
            completion()
        }
    }

    private var snap: PagerSnap?
}

/// A critically damped spring on a scroll view's horizontal offset.
@MainActor
private final class PagerSnap: NSObject {
    /// Stiffness of the spring; settles in a little over half a second.
    private static let omega: CGFloat = 10

    private weak var scrollView: UIScrollView?
    private let target: CGFloat
    private let startDisplacement: CGFloat
    private let startVelocity: CGFloat
    private let completion: () -> Void
    private var link: CADisplayLink?
    private var startTime: CFTimeInterval?

    init(scrollView: UIScrollView, target: CGFloat, velocity: CGFloat, completion: @escaping () -> Void) {
        self.scrollView = scrollView
        self.target = target
        startDisplacement = scrollView.contentOffset.x - target
        startVelocity = velocity
        self.completion = completion
        super.init()
        let link = CADisplayLink(target: self, selector: #selector(step(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    func cancel() {
        link?.invalidate()
        link = nil
    }

    @objc private func step(_ link: CADisplayLink) {
        guard let scrollView else {
            finish()
            return
        }
        let start = startTime ?? link.timestamp
        startTime = start
        let t = CGFloat(link.targetTimestamp - start)
        let omega = Self.omega
        let decay = exp(-omega * t)
        let displacement = (startDisplacement + (startVelocity + omega * startDisplacement) * t) * decay
        let speed = (startVelocity - omega * (startVelocity + omega * startDisplacement) * t) * decay
        if abs(displacement) < 0.5, abs(speed) < 20 || t > 1.5 {
            scrollView.contentOffset.x = target
            finish()
        } else {
            scrollView.contentOffset.x = target + displacement
        }
    }

    private func finish() {
        cancel()
        completion()
    }
}

/// Hands the nearest enclosing `UIScrollView` to a `PagerScrollHandle`.
private struct EnclosingScrollViewReader: UIViewRepresentable {
    let handle: PagerScrollHandle

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {
        DispatchQueue.main.async {
            var current = view.superview
            while let candidate = current, !(candidate is UIScrollView) {
                current = candidate.superview
            }
            handle.scrollView = current as? UIScrollView
        }
    }
}

private struct PhoneDetailPage: View {
    let deviceId: String
    let unreadMessages: Int
    let isActive: Bool
    var preloads: Bool = false
    @Binding var externalShowKeyboard: Bool
    let barHeadphonesPresses: Int
    let touchPadFullBleed: Bool

    @State private var deviceLoader: DeviceLoader

    init(
        deviceId: String, unreadMessages: Int, isActive: Bool, preloads: Bool = false,
        externalShowKeyboard: Binding<Bool>, barHeadphonesPresses: Int, touchPadFullBleed: Bool = true
    ) {
        self.touchPadFullBleed = touchPadFullBleed
        self.deviceId = deviceId
        self.unreadMessages = unreadMessages
        self.isActive = isActive
        self.preloads = preloads
        self._externalShowKeyboard = externalShowKeyboard
        self.barHeadphonesPresses = barHeadphonesPresses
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
            touchPadInPager: touchPadFullBleed,
            barHeadphonesPresses: barHeadphonesPresses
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
