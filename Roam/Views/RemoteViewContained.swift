#if !os(macOS)
    import AppIntents
    import AVFoundation
    import Intents
    import os
    import RoamAppleTV
    import StoreKit
    import SwiftUI
    import TipKit
    import Foundation

    let globalToolbarShrinkWidth: CGFloat = 300

    let globalMajorActions: [RemoteButton] = [.power, .playPause, .mute, .headphonesMode]

    enum KeyboardFocus {
        case entry
        case monitor
    }

    struct RemoteViewContained: View {
        @Environment(\.openWindow) var openWindow
        @Environment(\.requestReview) private var requestReview

        @EnvironmentObject private var appDelegate: RoamAppDelegate

        @Environment(\.dismiss) var dismiss

        @State private var showKeyboardEntryManual: Bool = false
        @State private var keyboardLeaving: Bool = false
        @State var buttonPresses: [RemoteButton: Int] = [:]
        // Used by `decoratedRemotePage` to re-probe local-network permission on
        // foreground, which visionOS needs too - so it lives outside the
        // iOS-only block below.
        @Environment(\.scenePhase) private var scenePhase
        #if os(iOS)
            @AppStorageColor(UserDefaultKeys.customAccentColor) private var customAccentColor:
                Color = Color("AccentColor")
            // The entry's field exists only while no show or hide animation
            // runs. See `setKeyboardEntryShown`.
            @State private var entryMounted: Bool = false
            @State private var entryGeneration: Int = 0
            private let pasteVideoLinkTip = PasteVideoLinkTip()
        #endif
        #if os(iOS)
            @AppStorage(UserDefaultKeys.touchPadEnabled) private var touchPadEnabled = false
            @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled
            @Environment(\.accessibilitySwitchControlEnabled) private var switchControlEnabled
            @State private var mediaPlayerActive = false
            @State private var volumeActivity = 0
        #endif
        @State private var bottomBannerVisible: Bool = false
        @State private var errorTrigger: Int = 0
        @State private var showAudioSyncSheet: Bool = false
        @AppStorage(UserDefaultKeys.localNetworkPermissionGranted) private
            var networkPermissionGranted: Bool = false
        @AllCustomKeyboardShortcuts private var allKeyboardShortcuts: [CustomKeyboardShortcut]

        private let device: Device?
        private let unreadMessages: Int
        private let isInMenuBar: Bool
        private let externalShowKeyboard: Binding<Bool>?
        private let hidesKeyboardToolbarButton: Bool
        private let isActive: Bool
        private let preloads: Bool
        /// The phone pager hosts the pad: edge to edge, with headphones mode
        /// in the pager's bottom bar.
        #if os(iOS)
            @Environment(\.deviceSwitcher) private var deviceSwitcher
        #endif
        private let touchPadInPager: Bool
        private let barHeadphonesPresses: Int

        // Whether the app row loads its icons. Set once and kept, so paging
        // back to a page doesn't load them again.
        @State private var iconsLoaded: Bool

        private var ecpSessionState: ECPMonitor {
            appDelegate.ecpMonitor
        }

        private var ecpSession: ECPWebsocketClient? {
            appDelegate.ecpMonitor.ecpClient
        }

        private var remote: DeviceRemote? {
            appDelegate.ecpMonitor.remote
        }

        private var isAppleTV: Bool {
            selectedDevice?.isAppleTV ?? false
        }

        private var timedMuteAction: ((Int) -> Void)? {
            if isAppleTV {
                return nil
            }
            return { startTimedMute($0) }
        }

        private var appleTVTouch: ((AppleTVTouchPhase, CGPoint, TimeInterval) -> Void)? {
            guard isAppleTV, let session = appDelegate.ecpMonitor.appleTVSession else { return nil }
            return { phase, point, uptime in
                session.touch(phase, x: point.x, y: point.y, uptime: uptime)
            }
        }

        private var headphonesMode: HeadphonesModeController {
            appDelegate.headphonesMode
        }

        private var headphonesModeEnabled: Bool {
            headphonesMode.isEnabled(for: selectedDevice?.id)
        }

        private var voiceCommands: VoiceCommandController {
            appDelegate.voiceCommands
        }

        private var hidesAppsForVoice: Bool {
            showsVoiceCommands && voiceCommands.phase != .idle
        }

        private var showsVoiceCommands: Bool {
            isActive && selectedDevice != nil && voiceCommands.isAvailable(appleTV: isAppleTV)
        }

        private var showsHeaderMic: Bool {
            #if os(iOS)
                showsVoiceCommands && UIDevice.current.userInterfaceIdiom != .phone
            #else
                showsVoiceCommands
            #endif
        }

        // Only the active page presents the error, so neighbor pages in the
        // pager don't stack duplicate alerts.
        private var headphonesError: Binding<Error?> {
            Binding(
                get: { isActive ? headphonesMode.error : nil },
                set: { headphonesMode.error = $0 }
            )
        }

        private var timedMutePhase: TimedMutePhase {
            appDelegate.timedMute.phase(forDevice: selectedDevice?.id)
        }

        private var showKeyboardEntry: Bool {
            return showKeyboardEntryManual
        }

        init(
            device: Device? = nil,
            unreadMessages: Int = 0,
            isInMenuBar: Bool = false,
            externalShowKeyboard: Binding<Bool>? = nil,
            hidesKeyboardToolbarButton: Bool = false,
            isActive: Bool = true,
            preloads: Bool = false,
            touchPadInPager: Bool = false,
            barHeadphonesPresses: Int = 0
        ) {
            self.device = device
            self.unreadMessages = unreadMessages
            self.isInMenuBar = isInMenuBar
            self.externalShowKeyboard = externalShowKeyboard
            self.hidesKeyboardToolbarButton = hidesKeyboardToolbarButton
            self.isActive = isActive
            self.preloads = preloads
            self.touchPadInPager = touchPadInPager
            self.barHeadphonesPresses = barHeadphonesPresses
            self._iconsLoaded = State(initialValue: isActive)
        }

        var headphonesModeDisabled: Bool {
            !(selectedDevice?.supportsDatagram ?? true)
        }

        /// True when the device tells us it isn't a TV, i.e. a stick or Express
        /// with no speakers of its own. Volume still gets sent - it leaves over
        /// HDMI-CEC - this only drives a one-time hint about enabling CEC.
        var volumeRoutedOverHDMI: Bool {
            selectedDevice?.isTV == false
        }

        var hideAppsForKeyboardEntry: Bool {
            #if os(visionOS)
                return showKeyboardEntry
            #else
                return false
            #endif
        }

        @AppStorage(UserDefaultKeys.shouldControlVolumeWithHWButtons) private
            var controlVolumeWithHWButtons: Bool = true

        @Environment(\.horizontalSizeClass) var horizontalSizeClass
        @Environment(\.verticalSizeClass) var verticalSizeClass

        @FocusState var focusKeyboardMonitor: KeyboardFocus?

        private var appLinkRows: Int {
            if verticalSizeClass == .compact {
                return 1
            }
            #if os(iOS)
                // iPhone Duo's outer display (644pt for the remote) and its
                // inner display held sideways are too short for a second row
                // once a banner shows. iPhone 16e gets 711pt.
                if UIDevice.current.userInterfaceIdiom == .phone, remoteHeight > 0, remoteHeight < 660 {
                    return 1
                }
            #endif
            return 2
        }

        #if os(iOS)
            @State var windowScene: UIWindowScene?

            // The negative bottom padding intentionally pulls content below the
            // safe area when nothing renders at the bottom edge. Switch to a
            // positive value while a banner or the pasted-URL offer is showing
            // so that content stays above the pager's floating button bar
            // instead of clipping below it - the flexible Spacers above
            // compress to absorb the difference.
            private var iOSBottomPadding: CGFloat {
                // The pad takes every point of height it is given, so nothing
                // above the apps row gives way when it reaches into the bar.
                if bottomBannerVisible || usesTouchPad {
                    return 10
                }
                if UIDevice.current.userInterfaceIdiom == .phone {
                    return isHorizontal ? -16 : -32
                }
                return 10
            }
        #endif

        private var selectedDevice: Device? {
            device
        }

        private var devicePresence: DevicePresence {
            DeviceLivenessMonitor.shared.presence(selectedDevice)
        }

        @State var controlledIsHorizontal: Bool?
        @State private var remoteHeight: CGFloat = 0
        @AppStorage(UserDefaultKeys.macosKeysWindowHorizontal) private var windowWasLastHorizontal:
            Bool = false

        var isHorizontal: Bool {
            if let controlledIsHorizontal {
                return controlledIsHorizontal
            }
            #if os(visionOS)
                return windowWasLastHorizontal
            #else
                return UIDevice.current.orientation.isLandscape
            #endif
        }

        @State var volume: Float = 0
        @State var lastVolumeChangeFromTv: Bool = false

        @ScaledMetric var buttonRadius = globalButtonRadius

        @Namespace var animation

        func buttonPressCount(_ key: RemoteButton) -> Int {
            buttonPresses[key] ?? 0
        }

        private func keepFocusTask() async {
            focusKeyboardMonitor = .monitor
            while !Task.isCancelled {
                try? await Task.sleep(duration: 1)
                if !showKeyboardEntry {
                    focusKeyboardMonitor = .monitor
                }
            }
        }

        private func restoreFocusIfNeeded() {
            if focusKeyboardMonitor == nil && !showKeyboardEntry {
                focusKeyboardMonitor = .monitor
            }
            if !showKeyboardEntry {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                    if !showKeyboardEntry {
                        focusKeyboardMonitor = .monitor
                    }
                }
            }
        }

        private func handleTextEditStatusChange(old: TextEditStatus, new: TextEditStatus) {
            if old.isActive && !new.isActive {
                setKeyboardEntryShown(false)
            } else if !old.isActive && new.isActive {
                setKeyboardEntryShown(true)
            }
        }

        private func handleShowKeyboardChange() {
            if !showKeyboardEntry {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                    if !showKeyboardEntry {
                        focusKeyboardMonitor = .monitor
                    }
                }
            }
        }

        private func networkPermissionTask() async {
            do {
                Log.network.notice("\("Checking", privacy: .public) for local network permission")
                let permission = try await requestLocalNetworkAuthorization()
                Log.network.notice("Got permission check result \(permission, privacy: .public)")
                self.networkPermissionGranted = permission
            } catch {
                Log.network.error(
                    "Error requesting local network authorization \(error, privacy: .public)")
            }
        }

        private func handleAppear() {
            MainThreadStallMonitor.checkpoint(
                "Remote appeared active=\(isActive) preloads=\(preloads) iconsLoaded=\(iconsLoaded) hasDevice=\(device != nil)")
            Log.lifecycle.notice("Showing \(#fileID, privacy: .public) view")
            headphonesMode.remoteAppeared()
        }

        private func handleDisappear() {
            Log.lifecycle.notice("Closing \(#fileID, privacy: .public) view")
            headphonesMode.remoteDisappeared()
        }

        private func refreshDeviceBackoffTask() async {
            // Only the active page may refresh: inactive pager pages share the
            // same ECP session, which points at the *active* device - refreshing
            // through it would write another device's info into this record.
            // The refresh writes to the shared database, so it waits for the
            // foreground (see `discoveryPaused`).
            guard isActive, !discoveryPaused(for: scenePhase) else { return }
            for await _ in exponentialBackoff(min: 30, max: 3600) {
                if Task.isCancelled {
                    return
                }
                guard let selectedDevice else {
                    Log.connection
                        .info("No selected device to refresh")
                    return
                }
                if selectedDevice.isAppleTV {
                    if let session = appDelegate.ecpMonitor.appleTVSession, session.deviceID == selectedDevice.id {
                        await session.refreshApps()
                    }
                    continue
                }
                // At launch this tick can beat `ecpSessionLocationTask`, and
                // skipping it would leave new icons loading until the next
                // tick, 30 seconds later.
                guard let ecpSession = await sessionForDevice(at: selectedDevice.location)
                else {
                    Log.connection
                        .info("Skipping refresh because shared ECP session is not for this device")
                    continue
                }
                Log.connection
                    .info(
                        "Refreshing device \(selectedDevice.location, privacy: .public) after backoff"
                    )
                let handler = RoamDataHandler.shared
                await handler.refreshDevice(
                    client: ECPWebsocketRefreshClient(
                        id: selectedDevice.id,
                        client: ecpSession,
                        location: selectedDevice.location
                    )
                )
            }
        }

        private func sessionForDevice(at location: String) async -> ECPWebsocketClient? {
            for _ in 0..<20 {
                if let ecpSession, ecpSession.location.absoluteString == location {
                    return ecpSession
                }
                try? await Task.sleep(for: .milliseconds(250))
                if Task.isCancelled { return nil }
            }
            return nil
        }

        private func ecpSessionLocationTask() async {
            // Only the active page owns the shared ECP session. In the phone
            // pager, neighbor pages appear during a swipe - without this guard
            // they steal the session mid-swipe, and if the swipe bounces back
            // the visible page (which never disappeared) never re-claims it,
            // leaving the session pointed at the wrong device.
            guard isActive else { return }
            Log.connection.notice(
                "Creating ecp session with location \(String(describing: selectedDevice?.location), privacy: .public)"
            )
            if let device = selectedDevice {
                headphonesMode.deviceSelected(device.id)
                self.ecpSessionState.setDevice(device)
            } else {
                self.ecpSessionState.setDevice(nil)
            }
            voiceCommands.setDevice(selectedDevice)
        }

        // Neighbor pages load their icons after a pause, so a swipe that
        // lands keeps the main thread for the page coming into view.
        private func loadIconsTask() async {
            guard !iconsLoaded else { return }
            if isActive {
                MainThreadStallMonitor.checkpoint("Remote enabled active-page icons")
                iconsLoaded = true
            } else if preloads {
                try? await Task.sleep(for: .milliseconds(800))
                if !Task.isCancelled {
                    MainThreadStallMonitor.checkpoint("Remote enabled neighboring-page icons")
                    iconsLoaded = true
                }
            }
        }

        private func syncExternalKeyboardOnAppear() {
            if let externalShowKeyboard {
                setKeyboardEntryShown(externalShowKeyboard.wrappedValue, animated: false)
            }
        }

        private func propagateKeyboardManualChange(_ new: Bool) {
            if let externalShowKeyboard,
                externalShowKeyboard.wrappedValue != new
            {
                externalShowKeyboard.wrappedValue = new
            }
        }

        private func propagateExternalKeyboardChange(_ new: Bool?) {
            guard let new, showKeyboardEntryManual != new else { return }
            if new {
                // `keyboardLeaving` is the edge-triggered signal that tells
                // `KeyboardEntry` to resign focus synchronously inside
                // `dismissKeyboardEntry`, before the parent's view-removal
                // animation commits. If it's still `true` from the previous
                // close, the next `dismissKeyboardEntry` is a no-op edge and
                // the iOS keyboard lingers until the view tears down. Reset
                // it here on the external-binding open path; the toolbar
                // path (`toggleKeyboardEntry`) already does this implicitly
                // via `keyboardLeaving = showKeyboardEntry`.
                keyboardLeaving = false
            }
            setKeyboardEntryShown(new)
        }

        var body: some View {
            if runningInPreview {
                remotePage
                    .onAppear(perform: syncExternalKeyboardOnAppear)
            } else {
                decoratedRemotePage
            }
        }

        private var decoratedRemotePage: some View {
            remotePage
                .task { await keepFocusTask() }
                .defaultFocus($focusKeyboardMonitor, .monitor, priority: .userInitiated)
                .onChange(of: focusKeyboardMonitor) { restoreFocusIfNeeded() }
                .onChange(of: ecpSessionState.textEditStatus) { old, new in
                    handleTextEditStatusChange(old: old, new: new)
                }
                .onChange(of: showKeyboardEntry) { handleShowKeyboardChange() }
                // Re-probe whenever the app returns to the foreground so the
                // permission banner clears (or appears) without a relaunch.
                .task(id: scenePhase) {
                    guard scenePhase != .background else { return }
                    await networkPermissionTask()
                }
                .onAppear(perform: handleAppear)
                .onDisappear(perform: handleDisappear)
                // Both ids include `isActive` so a page (re)claims the shared
                // session and resumes refreshing the moment it becomes the
                // active pager page - not just when it appears.
                .task(
                    id: "\(isActive),\(discoveryPaused(for: scenePhase)),\(selectedDevice?.id ?? "--")",
                    priority: .medium
                ) {
                    await refreshDeviceBackoffTask()
                }
                .task(id: "\(isActive),\(selectedDevice?.location ?? "--")", priority: .medium) {
                    await ecpSessionLocationTask()
                }
                .task(id: "\(isActive),\(preloads)", priority: .background) { await loadIconsTask() }
                #if os(iOS)
                    // Re-check whenever the page becomes the active pager page,
                    // the app foregrounds, or the device changes.
                    .dropDestination(for: URL.self) { urls, _ in handleDroppedUrls(urls) }
                    .background {
                        PasteGestureTarget(
                            wantsPaste: isActive && hidesKeyboardToolbarButton && !showKeyboardEntry,
                            onPaste: handleGesturePaste
                        )
                    }
                    .task(id: "\(usesTouchPad),\(isActive),\(scenePhase == .active),\(selectedDevice?.location ?? "--")") {
                        await mediaPlayerPollTask()
                    }
                #endif
                .onChange(of: focusKeyboardMonitor) { restoreFocusIfNeeded() }
                .onChange(of: showKeyboardEntry) { handleShowKeyboardChange() }
                .onAppear(perform: syncExternalKeyboardOnAppear)
                .onChange(of: showKeyboardEntryManual) { _, new in
                    propagateKeyboardManualChange(new)
                }
                .onChange(of: externalShowKeyboard?.wrappedValue) { _, new in
                    propagateExternalKeyboardChange(new)
                }
                .onChange(of: voiceCommands.successCount) { oldCount, newCount in
                    guard isActive, newCount > oldCount else { return }
                    recordReviewAction(weight: 3, isDelightMoment: true, delay: .milliseconds(1200))
                }
                .task(id: "\(isActive),\(headphonesModeEnabled),\(selectedDevice?.id ?? "--")") {
                    guard isActive, headphonesModeEnabled, let deviceId = selectedDevice?.id else { return }
                    try? await Task.sleep(for: .seconds(4))
                    guard !Task.isCancelled,
                        isActive,
                        headphonesMode.isEnabled(for: deviceId),
                        headphonesMode.error == nil
                    else { return }
                    recordReviewAction(weight: 3, isDelightMoment: true)
                }
                .sheet(isPresented: $showAudioSyncSheet) {
                    if let device = selectedDevice {
                        AudioSyncSheet(
                            deviceId: device.id,
                            deviceName: device.name,
                            device: device,
                            ecpSession: ecpSession
                        )
                    }
                }
        }

        private func toggleKeyboardEntry() {
            keyboardLeaving = showKeyboardEntry
            setKeyboardEntryShown(!showKeyboardEntry)
        }

        private func setKeyboardEntryShown(_ shown: Bool, animated: Bool = true) {
            guard shown != showKeyboardEntryManual else { return }
            #if os(iOS)
                entryGeneration += 1
                let generation = entryGeneration
                guard animated else {
                    showKeyboardEntryManual = shown
                    DispatchQueue.main.async { settleKeyboardEntry(generation) }
                    return
                }
                // The field takes and gives up first responder only once this
                // animation is gone. While SwiftUI renders an animation on its
                // own thread it holds the view-graph lock and waits for
                // CoreAnimation, and UIKit's keyboard handling on the main
                // thread takes the two in the other order.
                withAnimation(.easeOut(duration: 0.15), completionCriteria: .removed) {
                    showKeyboardEntryManual = shown
                } completion: {
                    DispatchQueue.main.async { settleKeyboardEntry(generation) }
                }
            #else
                withAnimation(animated ? .default : nil) {
                    showKeyboardEntryManual = shown
                }
            #endif
        }

        #if os(visionOS)
            private func handleVisionOSShortcutKeyPress(_ ke: KeyPress) -> KeyPress.Result {
                for shortcut in allKeyboardShortcuts {
                    if shortcut.key == ke.key && shortcut.modifiers == ke.modifiers {
                        let title = shortcut.title
                        Log.headphones.notice(
                            "Not handling key press because found shortcut with title \(title, privacy: .public)"
                        )
                        if let rb = title.matchingRemoteButton {
                            pressButton(rb)
                            return .handled
                        }
                        if title == .chatWithDeveloper {
                            appDelegate.navigationPath.openMessages()
                        } else if title == .keyboardShortcuts {
                            appDelegate.navigationPath.openKeyboardShortcuts()
                        } else {
                            Log.userInteraction.warning(
                                "Unknown function for keyboard shortcut \(title, privacy: .public)")
                        }
                        return .handled
                    }
                }
                pressKey(ke.key, modifiers: ke.modifiers)
                return .handled
            }

            private var visionOSKeyboardHeader: some View {
                HStack(alignment: .center) {
                    if !hidesKeyboardToolbarButton {
                        Button(
                            action: toggleKeyboardEntry,
                            label: {
                                Label(
                                    String(
                                        localized: "Keyboard",
                                        comment: "Label on a button to open the keyboard"),
                                    systemImage: "keyboard")
                            }
                        )
                        .accessibilityIdentifier("KeyboardButton")
                        .focusable(true, interactions: [.activate, .edit])
                        .focused($focusKeyboardMonitor, equals: .monitor)
                        .onKeyPress { ke in handleVisionOSShortcutKeyPress(ke) }
                        .controlSize(.large)
                        .font(.headline)
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .disabled(selectedDevice == nil)
                    }

                    Spacer()

                    deviceTitleHeader

                    Spacer()

                    if showsVoiceCommands {
                        VoiceCommandButton(controller: voiceCommands, diameter: 44)
                    }
                }
                .padding(.bottom, 14)
            }
        #endif

        #if !os(visionOS)
            private var toolbarKeyboardButton: some View {
                Button(
                    action: toggleKeyboardEntry,
                    label: {
                        Label(
                            String(
                                localized: "Keyboard",
                                comment: "Label on a button to open the keyboard"),
                            systemImage: "keyboard")
                    }
                )
                .accessibilityIdentifier("KeyboardButton")
                .focusable(true, interactions: [.activate, .edit])
                .focused($focusKeyboardMonitor, equals: .monitor)
                .onKeyPress { ke in handleToolbarKeyPress(ke) }
                .controlSize(.large)
                .font(.headline)
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .disabled(selectedDevice == nil)
                .font(.headline)
            }

            private func handleToolbarPaste() {
                Log.userInteraction.notice("Trying to paste: \(#fileID, privacy: .public)")
                guard let id = ecpSessionState.textEditStatus.texteditId,
                    UIPasteboard.general.hasStrings
                else {
                    Log.userInteraction.notice(
                        "Not pasting due to empty textedit id (\(ecpSessionState.textEditStatus.texteditId ?? "none", privacy: .public)) or false UI pasteboard hasStrings (\(UIPasteboard.general.hasStrings), privacy: .public)"
                    )
                    return
                }
                guard let text = UIPasteboard.general.string else {
                    Log.userInteraction.warning("No text to paste: \(#fileID, privacy: .public)")
                    return
                }
                Log.userInteraction.notice("Trying to paste \(text, privacy: .public)")
                Task {
                    do {
                        try await remote?.setTextEdit(text, texteditId: id)
                    } catch {
                        Log.userInteraction.error("Error cutting text: \(error, privacy: .public)")
                    }
                }
            }

            private func handleToolbarCut() {
                if let text = ecpSessionState.textEditStatus.text {
                    UIPasteboard.general.string = text
                }
                if let id = ecpSessionState.textEditStatus.texteditId {
                    Task {
                        do {
                            try await remote?.setTextEdit("", texteditId: id)
                        } catch {
                            Log.userInteraction.error(
                                "Error cutting text: \(error, privacy: .public)")
                        }
                    }
                }
            }

            private func handleToolbarKeyPress(_ ke: KeyPress) -> KeyPress.Result {
                for shortcut in allKeyboardShortcuts {
                    if shortcut.key == ke.key && shortcut.modifiers == ke.modifiers {
                        let title = shortcut.title
                        Log.userInteraction.notice(
                            "Not handling key press because found shortcut with title \(title, privacy: .public)"
                        )
                        if let rb = title.matchingRemoteButton {
                            pressButton(rb)
                            return .handled
                        }
                        if title == .chatWithDeveloper {
                            appDelegate.navigationPath.openMessages()
                        } else if title == .keyboardShortcuts {
                            appDelegate.navigationPath.openKeyboardShortcuts()
                        } else if title == .copy {
                            if let text = ecpSessionState.textEditStatus.text {
                                UIPasteboard.general.string = text
                            }
                        } else if title == .cut {
                            handleToolbarCut()
                        } else if title == .paste {
                            handleToolbarPaste()
                        } else {
                            Log.userInteraction.warning(
                                "Unknown function for keyboard shortcut \(title, privacy: .public)")
                        }
                        return .handled
                    }
                }
                pressKey(ke.key, modifiers: ke.modifiers)
                return .handled
            }
        #endif

        #if os(iOS)
            private func handleVolumeEvent(_ volumeEvent: VolumeEvent) {
                let key: RemoteButton =
                    switch volumeEvent.direction {
                    case .up: .volumeUp
                    case .down: .volumeDown
                    }
                Log.connection.notice(
                    "Pressing button \(String(describing: key), privacy: .public) with volume \(volume, privacy: .public) after volume event \(String(describing: volumeEvent), privacy: .public)"
                )
                volumeActivity += 1
                pressButton(key)
            }

            @ViewBuilder
            private var volumeOverlay: some View {
                // Gate on `isActive` so off-screen pager pages don't also install
                // hardware volume button interceptors - only the visible page should
                // be live.
                if controlVolumeWithHWButtons && !headphonesModeEnabled && isActive {
                    CustomVolumeSliderOverlay(volume: $volume, changeVolume: handleVolumeEvent)
                        .id("VolumeOverlay")
                        .frame(maxWidth: 1)
                }
            }

            // MARK: - Video links

            /// A link dropped on the remote opens on the TV, with no pasteboard
            /// access.
            private func handleDroppedUrls(_ urls: [URL]) -> Bool {
                guard isActive, selectedDevice != nil, let url = urls.first else { return false }
                openVideoLink(url.absoluteString)
                return true
            }

            /// Only the phone layouts take a three-finger paste, and only the
            /// visible remote shows the tip.
            private var showsPasteVideoLinkTip: Bool {
                isActive && hidesKeyboardToolbarButton && selectedDevice != nil
            }

            /// A three-finger paste opens a video link, or fills the TV's text
            /// field when one is open and the text is not a link.
            private func handleGesturePaste(_ text: String) {
                if let texteditId = ecpSessionState.textEditStatus.texteditId,
                    parsePastedUrl(text) == nil
                {
                    Task {
                        do {
                            try await remote?.setTextEdit(text, texteditId: texteditId)
                        } catch {
                            Log.userInteraction.error("Error pasting into text field: \(error, privacy: .public)")
                        }
                    }
                    return
                }
                openVideoLink(text)
            }

            private func openVideoLink(_ link: String?) {
                guard let link, let remote, isAppleTV || parsePastedUrl(link) != nil else {
                    Log.userInteraction.notice(
                        "Video link did not parse to a launchable app")
                    errorTrigger += 1
                    return
                }
                incrementButtonPressCount(.inputAV1)
                Task {
                    do {
                        if try await !remote.openLink(link) {
                            errorTrigger += 1
                        }
                    } catch {
                        Log.connection.error("Error opening pasted url: \(error, privacy: .public)")
                        errorTrigger += 1
                    }
                }
            }
        #endif

        private func dismissKeyboardEntry() {
            keyboardLeaving = true
            setKeyboardEntryShown(false)
        }

        private var keyboardEntryShowingBinding: Binding<Bool> {
            Binding<Bool>(
                get: { showKeyboardEntry },
                set: { newVal in setKeyboardEntryShown(newVal) }
            )
        }

        private func handleKeyboardEntryPress(_ char: KeyEquivalent) async {
            await self.pressKeyAsync(char, modifiers: EventModifiers())
        }

        private var keyboardEntryField: some View {
            KeyboardEntry(
                showing: keyboardEntryShowingBinding,
                onKeyPress: handleKeyboardEntryPress,
                leaving: keyboardLeaving
            )
            .frame(maxWidth: isHorizontal ? 480 : .infinity)
        }

        #if os(iOS)
            @ViewBuilder
            private var keyboardScrim: some View {
                if showKeyboardEntry {
                    Button(action: dismissKeyboardEntry) {
                        Color.black.opacity(0.55).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityHidden(true)
                    .transition(.opacity)
                }
            }

            private func settleKeyboardEntry(_ generation: Int) {
                guard generation == entryGeneration, entryMounted != showKeyboardEntry else { return }
                if entryMounted {
                    UIApplication.shared.sendAction(
                        #selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                }
                entryMounted = showKeyboardEntry
            }

            @ViewBuilder
            private var keyboardEntryFloating: some View {
                if entryMounted {
                    KeyboardFollowingContainer(
                        content: keyboardEntryField
                            .padding(.horizontal, 16)
                            .padding(.bottom, 10),
                        visible: showKeyboardEntry
                    )
                }
            }
        #else
            @ViewBuilder
            private var keyboardEntryOverlay: some View {
                if showKeyboardEntry {
                    VStack(spacing: 0) {
                        Spacer()
                        keyboardEntryField
                            .padding(.bottom, 10)
                            .padding(.horizontal, 10)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                }
            }
        #endif

        @ViewBuilder
        private var mobileOverlays: some View {
            #if os(iOS)
                volumeOverlay
                #if DEBUG
                    if CommandLine.arguments.contains("-StressAsyncGlass") {
                        AsyncGlassStressShape()
                    }
                #endif
            #else
                keyboardEntryOverlay
            #endif
        }

        private func handleRemoteSizeChange(_ size: CGSize) {
            MainThreadStallMonitor.checkpoint(
                "Remote layout size=\(size.width)x\(size.height) active=\(isActive) horizontal=\(size.width > size.height)")
            remoteHeight = size.height
            let horizontal = size.width > size.height
            guard horizontal != controlledIsHorizontal else { return }
            withAnimation {
                Log.userInteraction.notice(
                    "Remote layout horizontal changed to \(horizontal, privacy: .public)")
                controlledIsHorizontal = horizontal
                windowWasLastHorizontal = horizontal
            }
        }

        #if os(iOS)
            @ViewBuilder
            private var iOSDeviceNameHeader: some View {
                if selectedDevice?.name != nil, !usesTouchPad || (showsHeaderMic && !isPadTouchPad) {
                    if isHorizontal {
                        Spacer()
                    }

                    // iPhone keeps the mic in the pager's bottom bar, in thumb reach.
                    deviceTitleHeader
                        .padding(.horizontal, showsHeaderMic ? 52 : 0)
                        .frame(maxWidth: .infinity)
                        .overlay(alignment: .trailing) {
                            if showsHeaderMic {
                                VoiceCommandButton(controller: voiceCommands, diameter: 44)
                            }
                        }
                    // In portrait, the trailing Spacer separates the device name
                    // from the body's TopBar. In landscape there's no headroom for
                    // it - keeping it competes with `horizontalBody`'s internal
                    // Spacers and pushes the title above the visible area.
                    if !isHorizontal {
                        Spacer()
                    }
                }
            }
        #endif

        @ViewBuilder
        private var deviceTitleHeader: some View {
            if let deviceName = selectedDevice?.name {
                #if os(iOS)
                    if let deviceSwitcher, deviceSwitcher.devices.count > 1 {
                        deviceMenu(deviceSwitcher, label: deviceTitleLabel(deviceName, showsChevron: true))
                    } else {
                        deviceTitleLabel(deviceName, showsChevron: false)
                    }
                #else
                    deviceTitleLabel(deviceName, showsChevron: false)
                #endif
            }
        }

        private func deviceTitleLabel(_ deviceName: String, showsChevron: Bool) -> some View {
            HStack(spacing: 8) {
                DevicePresenceIndicator(presence: devicePresence)
                Text(deviceName)
                    .font(.headline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if showsChevron {
                    Image(systemName: "chevron.down")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
            }
            .accessibilityElement(children: .combine)
        }

        #if os(iOS)
            private func deviceMenu(_ switcher: DeviceSwitcher, label: some View) -> some View {
                Menu {
                    Picker(
                        String(localized: "Device", comment: "Title of the menu that switches the remote to another device"),
                        selection: Binding(
                            get: { switcher.selectedId ?? "" },
                            set: { switcher.select($0) })
                    ) {
                        ForEach(switcher.devices, id: \.id) { device in
                            Text(device.name).tag(device.id)
                        }
                    }
                } label: {
                    label.contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint(String(
                    localized: "Switches to another device",
                    comment: "Accessibility hint on the device name, which opens a menu of devices"))
                .accessibilityIdentifier("DeviceSwitcherMenu")
            }
        #endif

        @ViewBuilder
        private var topHeader: some View {
            #if os(iOS)
                iOSDeviceNameHeader
            #elseif os(visionOS)
                visionOSKeyboardHeader
            #endif
        }

        private func openMessages() {
            appDelegate.navigationPath.openMessages()
        }

        @ViewBuilder
        private var banners: some View {
            TimedMuteStatusPill(
                phase: timedMutePhase,
                onUnmute: appDelegate.timedMute.unmuteNow,
                onDismiss: appDelegate.timedMute.dismissMessage
            )
            .padding(.bottom, 8)
            .animation(.spring(duration: 0.3), value: timedMutePhase)
            if headphonesModeEnabled && headphonesMode.isPaused {
                NotificationBanner(
                    message: String(
                        localized: "Headphones disconnected. The TV stays quiet. Tap to keep listening on this device's speaker.",
                        comment: "Banner when headphones disconnect during headphones mode; tapping resumes playback on the speaker"
                    ), onClick: headphonesMode.resume, level: .info, systemImage: "headphones")
                .padding(.bottom, 8)
            } else if headphonesModeEnabled && !inScreenshotTestingContext() {
                Button {
                    showAudioSyncSheet = true
                } label: {
                    Label(
                        String(localized: "Audio Sync", comment: "Compact pill shown while headphones mode is active to open audio sync calibration"),
                        systemImage: "slider.horizontal.3"
                    )
                    .font(.caption.weight(.medium))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(.regularMaterial, in: Capsule())
                }
                .buttonStyle(.plain)
                .padding(.bottom, 8)
                .preference(key: BottomBannerVisibleKey.self, value: true)
            }
            // Suppress the unread-developer-message banner under
            // screenshot tests - it's data-driven by an untrusted
            // count from the testing data fixture and clutters
            // marketing captures.
            if unreadMessages > 0 && !inScreenshotTestingContext() {
                NotificationBanner(
                    message: String(
                        localized: "The developer chatted you back",
                        comment:
                            "Notification indicator that there was is message response waiting to be read"
                    ), onClick: openMessages, level: .info, systemImage: "bubble.left.fill")
                .padding(.bottom, 8)
            }
            NetworkConnectivityBanner(device: selectedDevice)
        }

        private var directionalBody: some View {
            Group {
                #if os(iOS)
                    if isPadTouchPad {
                        padTouchPadBody()
                    } else if isHorizontal {
                        horizontalBody()
                    } else {
                        verticalBody()
                    }
                #else
                    if isHorizontal {
                        horizontalBody()
                    } else {
                        verticalBody()
                    }
                #endif
            }
            .disabled(selectedDevice == nil)
            .font(.title2)
            .fontDesign(.rounded)
            // On iOS, compact vertical (landscape iPhone) doesn't have the
            // headroom for `.extraLarge` bordered buttons - the natural
            // HStack height pushes the device-name header off the top of the
            // screen. Step down to `.large` so the layout fits without
            // clipping. Other platforms keep `.extraLarge` unconditionally.
            #if os(iOS)
                .controlSize(verticalSizeClass == .compact ? .large : .extraLarge)
            #else
                .controlSize(.extraLarge)
            #endif
            .buttonStyle(.bordered)
            .buttonBorderShape(.roundedRectangle)
            .labelStyle(.iconOnly)
        }

        private var mainColumn: some View {
            VStack(alignment: .center, spacing: 0) {
                topHeader
                directionalBody
                banners
                    .padding(.horizontal, edgeInset)
                #if !os(iOS)
                    if showKeyboardEntry {
                        Spacer()
                    }
                #endif
            }
            .onPreferenceChange(BottomBannerVisibleKey.self) { visible in
                withAnimation(.spring(duration: 0.3)) {
                    bottomBannerVisible = visible
                }
            }
        }

        var remotePage: some View {
            // The orientation is read from the space the page is offered, not
            // from the ZStack below: a ZStack grows to its tallest child, so on
            // a screen too short for the vertical layout it would report that
            // overflow as a portrait size and keep the vertical layout.
            GeometryReader { proxy in
                remoteStack
                    .frame(width: proxy.size.width, height: proxy.size.height)
                    .onChange(of: proxy.size, initial: true) { _, size in
                        handleRemoteSizeChange(size)
                    }
            }
            // Over the app row, which voice replaces, so the d-pad and buttons stay usable.
            .overlay {
                if showsVoiceCommands {
                    VoiceCommandOverlay(controller: voiceCommands)
                }
            }
            #if os(iOS)
                // The keyboard never resizes the remote. Only the entry
                // follows it, from the keyboard's frame notifications.
                .ignoresSafeArea(.keyboard)
                .overlay {
                    keyboardScrim
                        .ignoresSafeArea()
                }
                .overlay { keyboardEntryFloating }
            #endif
            .customAccentColorTint()
            .defaultFocus($focusKeyboardMonitor, .monitor, priority: .userInitiated)
        }

        /// The side padding the app row and banners take on themselves when the
        /// touch pad runs edge to edge. Zero while the whole page is padded.
        private var edgeInset: CGFloat {
            #if os(iOS)
                fullBleedPad ? 20 : 0
            #else
                0
            #endif
        }

        private var hidesToolbarKeyboard: Bool {
            #if os(iOS)
                hidesKeyboardToolbarButton || isPadTouchPad
            #else
                hidesKeyboardToolbarButton
            #endif
        }

        private var compactApps: Bool {
            #if os(iOS)
                usesTouchPad
            #else
                false
            #endif
        }

        private var remoteStack: some View {
            ZStack {
                HStack(alignment: .top, spacing: edgeInset == 0 ? nil : 0) {
                    Spacer(minLength: edgeInset == 0 ? nil : 0)
                    mainColumn
                        .frame(maxHeight: .infinity)
                    Spacer(minLength: edgeInset == 0 ? nil : 0)
                }
                .frame(maxHeight: .infinity)
                .overlay { mobileOverlays }
                .padding(.horizontal, edgeInset == 0 ? 20 : 0)
                #if os(visionOS)
                    .applyBuilder {
                        if #available(macOS 15.0, *) {
                            $0
                            .padding(.top, 10)
                        } else {
                            $0
                            .padding(.top, 20)
                        }
                    }
                #else
                    .padding(.top, edgeInset == 0 ? 20 : 0)
                #endif
                #if os(iOS)
                    .padding(.bottom, iOSBottomPadding)
                #else
                    .padding(.bottom, 10)
                #endif
                #if !os(visionOS)
                    .toolbar(id: "remote") {
                        if !hidesToolbarKeyboard {
                            ToolbarItem(id: "keyboard", placement: .topBarLeading) {
                                toolbarKeyboardButton
                            }
                        }
                    }
                #endif
                #if !os(visionOS)
                    .sensoryFeedback(.error, trigger: errorTrigger)
                    .sensoryFeedback(.error, trigger: headphonesMode.errorCount) { _, _ in isActive }
                #endif
                .alertingError(message: String(localized: "Headphones mode error", comment: "Alert title when headphones mode fails to start or stops with an error"), error: headphonesError)
            }
        }

        @ViewBuilder
        private var horizontalControls: some View {
            #if os(iOS)
                if usesTouchPad {
                    touchPad(minHeight: 150)
                        .frame(maxWidth: fullBleedPad ? .infinity : 960, maxHeight: .infinity)
                        .layoutPriority(1)
                } else {
                    horizontalButtons
                }
            #else
                horizontalButtons
            #endif
        }

        private var horizontalButtons: some View {
            HStack(alignment: .center, spacing: globalButtonSpacing * 2) {
                Spacer()
                VStack {
                    Spacer().frame(maxHeight: 100)
                    // Center Controller with directional buttons
                    CenterController(pressCounter: buttonPressCount, action: pressButton)
                        .transition(.scale.combined(with: .opacity))
                        .matchedGeometryEffect(id: "centerController", in: animation)
                    Spacer().frame(maxHeight: 100)
                }
                Spacer()

                VStack(alignment: .center) {

                    // Row with Back and Home buttons
                    TopBar(pressCounter: buttonPressCount, action: pressButton)
                        .matchedGeometryEffect(id: "topBar", in: animation)

                    Spacer().frame(maxHeight: 60)

                    // Grid of 9 buttons
                    ButtonGrid(
                        pressCounter: buttonPressCount,
                        action: pressButton,
                        enabled: headphonesModeEnabled ? Set([.headphonesMode]) : Set([]),
                        disabled: Set([]),
                        volumeRoutedOverHDMI: volumeRoutedOverHDMI,
                        headphonesModeUnsupported: headphonesModeDisabled,
                        hidesHeadphonesMode: isAppleTV,
                        onTimedMute: timedMuteAction,
                        onAudioSync: { showAudioSyncSheet = true }
                    )
                    .transition(.scale.combined(with: .opacity))
                    .matchedGeometryEffect(id: "buttonGrid", in: animation)
                    .zIndex(1)
                }
                Spacer()
            }
            .frame(maxWidth: 600)
        }

        func horizontalBody() -> some View {
            VStack(alignment: .center) {
                horizontalControls

                if !hideAppsForKeyboardEntry && selectedDevice != nil {
                    Spacer()
                    AppLinksView(
                        deviceId: selectedDevice?.udn, rows: appLinkRows, showsIcons: iconsLoaded,
                        compact: compactApps, handleOpenApp: launchApp
                    )
                    .padding(.horizontal, edgeInset)
                    #if os(iOS)
                        .popoverTip(showsPasteVideoLinkTip ? pasteVideoLinkTip : nil, arrowEdge: .bottom)
                    #endif
                    .matchedGeometryEffect(id: "appLinksBar", in: animation)
                    // The voice card sits here; the apps step aside rather than show half-covered.
                    .opacity(hidesAppsForVoice ? 0 : 1)
                    .animation(.easeOut(duration: 0.2), value: hidesAppsForVoice)
                    .allowsHitTesting(isActive)
                    #if !os(visionOS)
                        .sensoryFeedback(
                            SensoryFeedback.impact, trigger: buttonPressCount(.inputAV1))
                    #endif
                } else {
                    Spacer()
                }
            }
            // Landscape iPhone otherwise crowds the buttons + app row against
            // each other; visually shrink the whole horizontal layout 10%.
            .scaleEffect(edgeInset == 0 ? 0.9 : 1)
        }

        func verticalBody() -> some View {
            #if os(macOS)
                return VStack(alignment: .center, spacing: 30) {
                    TopBar(pressCounter: buttonPressCount, action: pressButton)
                        .matchedGeometryEffect(id: "topBar", in: animation)
                        .focusSection()

                    CenterController(pressCounter: buttonPressCount, action: pressButton)
                        .transition(.scale.combined(with: .opacity))
                        .matchedGeometryEffect(id: "centerController", in: animation)
                        .focusSection()

                    ButtonGrid(
                        pressCounter: buttonPressCount,
                        action: pressButton,
                        enabled: headphonesModeEnabled ? Set([.headphonesMode]) : Set([]),
                        disabled: Set([]),
                        volumeRoutedOverHDMI: volumeRoutedOverHDMI,
                        headphonesModeUnsupported: headphonesModeDisabled,
                        hidesHeadphonesMode: isAppleTV,
                        onAudioSync: { showAudioSyncSheet = true }
                    )
                    .transition(.scale.combined(with: .opacity))
                    .matchedGeometryEffect(id: "buttonGrid", in: animation)
                    .focusSection()

                    if !hideAppsForKeyboardEntry && selectedDevice != nil {
                        AppLinksView(
                            deviceId: selectedDevice?.udn, rows: appLinkRows, showsIcons: iconsLoaded,
                            handleOpenApp: launchApp
                        )
                        .matchedGeometryEffect(id: "appLinksBar", in: animation)
                        // The voice card sits here; the apps step aside rather than show half-covered.
                        .opacity(hidesAppsForVoice ? 0 : 1)
                        .animation(.easeOut(duration: 0.2), value: hidesAppsForVoice)
                        .allowsHitTesting(isActive)
                        .sensoryFeedback(
                            SensoryFeedback.impact, trigger: buttonPressCount(.inputAV1))
                    }
                }
                .fixedSize()
            #else
                VStack(alignment: .center, spacing: 0) {
                    verticalControls

                    if !hideAppsForKeyboardEntry && selectedDevice != nil {
                        Spacer()
                        AppLinksView(
                            deviceId: selectedDevice?.udn, rows: appLinkRows, showsIcons: iconsLoaded,
                            compact: compactApps, handleOpenApp: launchApp
                        )
                        .padding(.horizontal, edgeInset)
                        #if os(iOS)
                            .popoverTip(showsPasteVideoLinkTip ? pasteVideoLinkTip : nil, arrowEdge: .bottom)
                        #endif
                        .matchedGeometryEffect(id: "appLinksBar", in: animation)
                        // The voice card sits here; the apps step aside rather than show half-covered.
                        .opacity(hidesAppsForVoice ? 0 : 1)
                        .animation(.easeOut(duration: 0.2), value: hidesAppsForVoice)
                        .allowsHitTesting(isActive)
                        #if !os(visionOS)
                            .sensoryFeedback(
                                SensoryFeedback.impact, trigger: buttonPressCount(.inputAV1))
                        #endif
                    } else {
                        Spacer()
                    }
                    Spacer()
                }
            #endif
        }

        #if !os(macOS)
            @ViewBuilder
            private var verticalControls: some View {
                #if os(iOS)
                    if usesTouchPad {
                        touchPad(minHeight: 300)
                            .frame(maxWidth: fullBleedPad ? .infinity : 640, maxHeight: .infinity)
                            .layoutPriority(1)
                            .padding(.bottom, 10)
                    } else {
                        verticalButtons
                    }
                #else
                    verticalButtons
                #endif
            }

            @ViewBuilder
            private var verticalButtons: some View {
                Spacer()
                    .frame(maxHeight: 30)

                // Row with Back and Home buttons
                TopBar(pressCounter: buttonPressCount, action: pressButton)
                    .matchedGeometryEffect(id: "topBar", in: animation)

                Spacer()

                // Center Controller with directional buttons
                CenterController(pressCounter: buttonPressCount, action: pressButton)
                    .transition(.scale.combined(with: .opacity))
                    .matchedGeometryEffect(id: "centerController", in: animation)

                Spacer()
                // Grid of 9 buttons
                ButtonGrid(
                    pressCounter: buttonPressCount,
                    action: pressButton,
                    enabled: headphonesModeEnabled ? Set([.headphonesMode]) : Set([]),
                    disabled: Set([]),
                    volumeRoutedOverHDMI: volumeRoutedOverHDMI,
                    headphonesModeUnsupported: headphonesModeDisabled,
                    hidesHeadphonesMode: isAppleTV,
                    onTimedMute: timedMuteAction,
                    onAudioSync: { showAudioSyncSheet = true }
                )
                .transition(.scale.combined(with: .opacity))
                .matchedGeometryEffect(id: "buttonGrid", in: animation)
                .zIndex(1)
            }
        #endif

        #if os(iOS)
            private var usesTouchPad: Bool {
                touchPadEnabled && !voiceOverEnabled && !switchControlEnabled
            }

            /// On iPad the touch pad renders as a centered partial-screen remote card.
            private var isPadTouchPad: Bool {
                usesTouchPad && UIDevice.current.userInterfaceIdiom == .pad
            }

            /// In the phone pager the pad runs edge to edge and up to the status bar.
            private var fullBleedPad: Bool {
                usesTouchPad && touchPadInPager
            }

            private var padConsoleKeyboardButton: some View {
                Button(action: toggleKeyboardEntry) {
                    Image(systemName: "keyboard")
                        .font(.title3.weight(.medium))
                        .foregroundStyle(.primary)
                        .frame(width: 48, height: 48)
                        .background(.regularMaterial, in: Circle())
                        .glassEffectIfSupported(in: Circle())
                        .overlay(Circle().strokeBorder(Color.primary.opacity(0.08)))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(String(
                    localized: "Keyboard",
                    comment: "Label on a button to open the keyboard"
                ))
                .accessibilityIdentifier("KeyboardButton")
                .focusable(true, interactions: [.activate, .edit])
                .focused($focusKeyboardMonitor, equals: .monitor)
                .onKeyPress { ke in handleToolbarKeyPress(ke) }
                .disabled(selectedDevice == nil)
            }

            private func padTouchPadBody() -> some View {
                VStack(alignment: .center, spacing: 18) {
                    Spacer(minLength: 0)
                    TouchPadPadRemote(
                        isActive: isActive,
                        mediaActive: mediaPlayerActive,
                        volumeActivity: volumeActivity,
                        headphonesModeEnabled: headphonesModeEnabled,
                        headphonesModeUnsupported: headphonesModeDisabled,
                        volumeRoutedOverHDMI: volumeRoutedOverHDMI,
                        showsVoiceButton: showsHeaderMic,
                        showsHeadphones: !isAppleTV,
                        pressCounter: buttonPressCount,
                        action: pressButton,
                        onTimedMute: startTimedMute,
                        onRawTouch: appleTVTouch,
                        title: { deviceTitleHeader },
                        keyboardButton: { padConsoleKeyboardButton },
                        voiceButton: {
                            VoiceCommandButton(controller: voiceCommands, diameter: 48)
                        }
                    )
                    .zIndex(1)

                    if !hideAppsForKeyboardEntry && selectedDevice != nil {
                        AppLinksView(
                            deviceId: selectedDevice?.udn, rows: appLinkRows, showsIcons: iconsLoaded,
                            compact: true, handleOpenApp: launchApp
                        )
                        .frame(maxWidth: 460)
                        .popoverTip(showsPasteVideoLinkTip ? pasteVideoLinkTip : nil, arrowEdge: .bottom)
                        .matchedGeometryEffect(id: "appLinksBar", in: animation)
                        .opacity(hidesAppsForVoice ? 0 : 1)
                        .animation(.easeOut(duration: 0.2), value: hidesAppsForVoice)
                        .allowsHitTesting(isActive)
                        .sensoryFeedback(
                            SensoryFeedback.impact, trigger: buttonPressCount(.inputAV1))
                    }
                    Spacer(minLength: 0)
                }
            }

            private func touchPad(minHeight: CGFloat) -> some View {
                TouchPadView(
                    isActive: isActive,
                    headphonesInBar: touchPadInPager,
                    barHeadphonesPresses: barHeadphonesPresses,
                    fullBleed: fullBleedPad,
                    mediaActive: mediaPlayerActive,
                    volumeActivity: volumeActivity,
                    headphonesModeEnabled: headphonesModeEnabled,
                    headphonesModeUnsupported: headphonesModeDisabled,
                    volumeRoutedOverHDMI: volumeRoutedOverHDMI,
                    showsHeadphones: !isAppleTV,
                    action: pressButton,
                    onTimedMute: startTimedMute,
                    onRawTouch: appleTVTouch
                ) {
                    // Where the header carries the mic, the host header stays
                    // in place and the pad leaves its title slot empty.
                    if !showsHeaderMic {
                        deviceTitleHeader
                    }
                }
                .frame(minHeight: minHeight)
            }

            /// Polls `query-media-player` while the touch pad is on screen, so a
            /// sideways swipe-and-rest can scan instead of repeating the arrow.
            private func mediaPlayerPollTask() async {
                mediaPlayerActive = false
                guard usesTouchPad, isActive, scenePhase == .active else { return }
                while !Task.isCancelled {
                    if let ecpSession, ecpSession.location.absoluteString == selectedDevice?.location {
                        let active: Bool
                        do {
                            let response = try await ecpSession.sendCommand(
                                .custom(CustomRequest(request: "query-media-player", requestId: "", customParams: [:])),
                                timeout: 3)
                            if case .base(let base) = response, let data = base.contentData {
                                active = TouchPadEngine.mediaPlayerIsActive(data)
                            } else {
                                active = false
                            }
                        } catch {
                            active = false
                        }
                        if !Task.isCancelled, active != mediaPlayerActive {
                            Log.userInteraction.info("Media player active \(active, privacy: .public)")
                            mediaPlayerActive = active
                        }
                    }
                    try? await Task.sleep(for: .seconds(2))
                }
            }
        #endif

        func incrementButtonPressCount(_ key: RemoteButton) {
            buttonPresses[key] = (buttonPresses[key] ?? 0) + 1
        }

        func donateButtonIntent(_ key: RemoteButton) {
            switch key {
            case .power:
                let intent = PowerIntent()
                intent.device = selectedDevice
                intent.donate()
            case .select:
                let intent = OkIntent()
                intent.device = selectedDevice
                intent.donate()
            case .mute:
                let intent = MuteIntent()
                intent.device = selectedDevice
                intent.donate()
            case .volumeUp:
                let intent = VolumeUpIntent()
                intent.device = selectedDevice
                intent.donate()
            case .volumeDown:
                let intent = VolumeDownIntent()
                intent.device = selectedDevice
                intent.donate()
            case .playPause:
                let intent = PlayIntent()
                intent.device = selectedDevice
                intent.donate()
            default:
                return
            }
        }

        func donateAppLaunchIntent(_ link: AppLink) {
            let intent = LaunchAppIntent()
            intent.app = link
            intent.device = selectedDevice
            intent.donate()
        }

        func launchApp(_ app: AppLink) {
            donateAppLaunchIntent(app)
            incrementButtonPressCount(.inputAV1)
            Task {
                guard let remote else { return }
                do {
                    try await remote.launchApp(app.id)
                    recordReviewAction()
                } catch {
                    Log.connection.error(
                        "Error opening app \(app.id, privacy: .public): \(error, privacy: .public)")
                }
            }
        }

        func pressButton(_ button: RemoteButton) {
            incrementButtonPressCount(button)
            donateButtonIntent(button)
            if button == .headphonesMode {
                guard !isAppleTV else { return }
                headphonesMode.toggle(device: selectedDevice, ecpSession: ecpSession)
                return
            }
            if button == .mute {
                // A manual toggle means the user has taken mute back over.
                if timedMutePhase.isInFlight {
                    appDelegate.timedMute.cancel()
                } else {
                    appDelegate.timedMute.dismissMessage()
                }
            }

            let isMajor = globalMajorActions.contains(button)
            Task {
                guard let remote else { return }
                do {
                    try await remote.pressButton(button)
                    if isMajor {
                        recordReviewAction()
                    }
                } catch {
                    Log.connection.notice(
                        "Error sending button to device via ecp: \(error, privacy: .public)")
                }
            }
            #if DEBUG
                // Crash-recovery exercise, on only with `-SimulateDebugCrashes`
                // and never during UI or screenshot capture, where a random
                // fatalError corrupts the run.
                if CommandLine.arguments.contains("-SimulateDebugCrashes"),
                    Int.random(in: 1...100) == 1, !inUITestingContext()
                {
                    fatalError("Debug crash simulation")
                }
            #endif
        }

        func startTimedMute(_ seconds: Int) {
            guard let selectedDevice else { return }
            guard !isAppleTV else {
                pressButton(.mute)
                return
            }
            incrementButtonPressCount(.mute)
            if ecpSession != nil {
                recordReviewAction()
            }
            appDelegate.timedMute.start(TimedMuteTarget(device: selectedDevice), duration: TimeInterval(seconds))
        }

        func pressKeyAsync(_ key: KeyEquivalent, modifiers: EventModifiers) async {
            let character = key.character
            Log.userInteraction.debug("Getting keyboard press \(character, privacy: .public)")
            var isMajor = false
            if let button = RemoteButton.fromCharacter(character: character) {
                incrementButtonPressCount(button)
                isMajor = globalMajorActions.contains(button)
                donateButtonIntent(button)
            }

            if let remote {
                do {
                    try await remote.pressCharacter(
                        getModifiedCharacter(key, modifiers: modifiers))
                    if isMajor {
                        recordReviewAction()
                    }
                } catch {
                    Log.connection.error(
                        "Error pressing character \(key.character, privacy: .public) on device \(error, privacy: .public)"
                    )
                }
            }
        }

        func pressKey(_ key: KeyEquivalent, modifiers: EventModifiers) {
            Task {
                await pressKeyAsync(key, modifiers: modifiers)
            }
        }

        @MainActor
        private func recordReviewAction(
            weight: Int = 1,
            isDelightMoment: Bool = false,
            delay: Duration = .milliseconds(500)
        ) {
            guard !runningInPreview, !inUITestingContext(), !inScreenshotTestingContext() else {
                return
            }
            guard ReviewPromptPolicy.recordActionAndShouldPrompt(
                weight: weight,
                isDelightMoment: isDelightMoment
            ) else {
                return
            }
            Task { @MainActor in
                try? await Task.sleep(for: delay)
                requestReview()
            }
        }
    }

    #if DEBUG
        #Preview(
            "Remote horizontal",
            traits: .sampleData, .fixedLayout(width: 400, height: 800)
        ) {
            RemoteView()
                .environmentObject(RoamAppDelegate())
        }
    #endif
#if os(iOS)
        /// An invisible first responder, so the system's three-finger paste
        /// gesture reaches the remote. A paste from that gesture counts as the
        /// user's own, so reading the pasteboard here shows no paste prompt.
        struct PasteGestureTarget: UIViewRepresentable {
            let wantsPaste: Bool
            let onPaste: (String) -> Void

            func makeUIView(context: Context) -> PasteGestureTargetView {
                let view = PasteGestureTargetView()
                view.isUserInteractionEnabled = false
                return view
            }

            func updateUIView(_ view: PasteGestureTargetView, context: Context) {
                view.onPaste = onPaste
                view.wantsPaste = wantsPaste
            }

            static func dismantleUIView(_ view: PasteGestureTargetView, coordinator: ()) {
                view.wantsPaste = false
            }
        }

        final class PasteGestureTargetView: UIView {
            var onPaste: ((String) -> Void)?
            var wantsPaste = false {
                didSet {
                    guard wantsPaste != oldValue else { return }
                    if wantsPaste {
                        claimIfFree()
                    } else if isFirstResponder {
                        resignFirstResponder()
                    }
                }
            }

            override init(frame: CGRect) {
                super.init(frame: frame)
                let center = NotificationCenter.default
                center.addObserver(
                    self, selector: #selector(claimIfFree),
                    name: UIResponder.keyboardDidHideNotification, object: nil)
                center.addObserver(
                    self, selector: #selector(claimIfFree),
                    name: UIApplication.didBecomeActiveNotification, object: nil)
            }

            @available(*, unavailable)
            required init?(coder: NSCoder) {
                fatalError("init(coder:) has not been implemented")
            }

            override var canBecomeFirstResponder: Bool { wantsPaste }

            override func didMoveToWindow() {
                super.didMoveToWindow()
                claimIfFree()
            }

            /// Never takes focus from a text field or anything else holding it.
            @objc private func claimIfFree() {
                guard wantsPaste, window != nil, !isFirstResponder, UIResponder.roamCurrent == nil
                else { return }
                becomeFirstResponder()
            }

            override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
                if action == #selector(paste(_:)) {
                    return wantsPaste && (UIPasteboard.general.hasURLs || UIPasteboard.general.hasStrings)
                }
                return super.canPerformAction(action, withSender: sender)
            }

            override func paste(_ sender: Any?) {
                guard let text = UIPasteboard.general.url?.absoluteString ?? UIPasteboard.general.string
                else { return }
                Log.userInteraction.notice("Pasted with the system gesture")
                onPaste?(text)
            }
        }

        @MainActor
        extension UIResponder {
            private static weak var reportedFirstResponder: UIResponder?

            /// The app's first responder, found by sending an action to nil.
            static var roamCurrent: UIResponder? {
                reportedFirstResponder = nil
                UIApplication.shared.sendAction(
                    #selector(roamReportFirstResponder), to: nil, from: nil, for: nil)
                return reportedFirstResponder
            }

            @objc private func roamReportFirstResponder() {
                UIResponder.reportedFirstResponder = self
            }
        }
    #endif
#endif
