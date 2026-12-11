#if os(iOS)
import RoamAppleTV
import SwiftUI

/// The remote's buttons as one touch surface: a header row with the device
/// name and a few tap zones, and a gesture field for navigation with a volume
/// rail over its left edge. The grammar lives in `TouchPadEngine`.
struct TouchPadView<Title: View>: View {
    let isActive: Bool
    /// The phone pager's bottom bar carries headphones mode, so its header
    /// has Power alone.
    let headphonesInBar: Bool
    /// Changes on each headphones press from the host's bar.
    var barHeadphonesPresses = 0
    /// Square top corners and no glass, for a host that runs the surface to
    /// the screen edges.
    let fullBleed: Bool
    /// Hide the pad's own header when the host wraps the pad in a remote card.
    var showsHeader = true
    /// Hide the bottom-trailing back zone when the host provides dedicated buttons.
    var showsBackZone = true
    let mediaActive: Bool
    /// Changes whenever volume moves outside the pad, to show the rail.
    let volumeActivity: Int
    let headphonesModeEnabled: Bool
    let headphonesModeUnsupported: Bool
    let volumeRoutedOverHDMI: Bool
    /// False for a device without headphones mode, such as an Apple TV.
    var showsHeadphones = true
    let action: (RemoteButton) -> Void
    let onTimedMute: (Int) -> Void
    /// Sends the field's touches as they happen instead of as arrow presses.
    var onRawTouch: ((AppleTVTouchPhase, CGPoint, TimeInterval) -> Void)?
    @ViewBuilder let title: () -> Title

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(UserDefaultKeys.touchPadCoachShown) private var coachShown = false
    @AppStorage(UserDefaultKeys.touchPadSwipeCount) private var swipeCount = 0

    @State private var model = TouchPadModel()
    @State private var showHeadphonesTip = false
    @State private var showHeadphonesUnsupportedTip = false
    @State private var showVolumeHint = false

    private var shape: AnyShape {
        if fullBleed {
            AnyShape(UnevenRoundedRectangle(bottomLeadingRadius: 28, bottomTrailingRadius: 28, style: .continuous))
        } else {
            AnyShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
        }
    }

    var body: some View {
        GeometryReader { proxy in
            let layout = TouchPadLayout(
                size: proxy.size, isRightToLeft: layoutDirection == .rightToLeft, showsBackZone: showsBackZone,
                showsHeadphonesZone: !headphonesInBar && showsHeadphones, showsHeader: showsHeader)
            // UIKit reports touches in unmirrored coordinates, so everything
            // here is placed left to right and `TouchPadLayout` does the mirroring.
            ZStack(alignment: .topLeading) {
                TouchPadDecor(
                    layout: layout,
                    model: model,
                    layoutDirection: layoutDirection,
                    headphonesModeEnabled: headphonesModeEnabled,
                    headphonesModeUnsupported: headphonesModeUnsupported,
                    showsHint: swipeCount < touchPadHintSwipeCount
                )
                if layout.showsHeader {
                    title()
                        .environment(\.layoutDirection, layoutDirection)
                        .frame(width: layout.titleFrame.width, height: layout.titleFrame.height)
                        .position(x: layout.titleFrame.midX, y: layout.titleFrame.midY)
                }
                TouchPadFeedback(layout: layout, model: model, reduceMotion: reduceMotion)
                    .clipShape(shape)
                TouchPadTouchSurface(
                    model: model,
                    isEnabled: isEnabled && isActive,
                    mediaActive: mediaActive,
                    onPress: handlePress,
                    onTimedMute: onTimedMute,
                    onSwipe: recordSwipe,
                    onRawTouch: onRawTouch
                )
                popoverAnchors(layout)
                timedMuteMenu(layout)
            }
            .environment(\.layoutDirection, .leftToRight)
            .onChange(of: layout, initial: true) { _, new in
                model.setLayout(new)
            }
        }
        .background(.regularMaterial, in: shape)
        .applyBuilder {
            // Glass would show a seam against the status bar strip the host draws above.
            if fullBleed {
                $0
            } else {
                $0.glassEffectIfSupported(isInteractive: false, in: shape)
            }
        }
        .overlay { coach }
        .opacity(isEnabled ? 1 : 0.5)
        .animation(.spring(duration: 0.25, bounce: 0.2), value: model.timedMuteMenu)
        // Keeps the pager and the swipe-down dismiss off touches that began on the pad.
        .preference(key: AppsScrollingPreferenceKey.self, value: model.isTouching)
        .onChange(of: volumeActivity) {
            model.revealRail()
        }
        .onChange(of: barHeadphonesPresses) {
            if isActive {
                handlePress(.headphonesMode)
            }
        }
        .onChange(of: isActive) { _, active in
            if !active {
                model.reset()
            }
        }
    }

    private func handlePress(_ button: RemoteButton) {
        let outcome = RemoteTipBookkeeping.record(
            button,
            headphonesModeUnsupported: headphonesModeUnsupported,
            volumeRoutedOverHDMI: volumeRoutedOverHDMI
        )
        if outcome.showsUnsupportedTip {
            showHeadphonesUnsupportedTip = true
        }
        if let promo = outcome.headphonesPromo {
            showHeadphonesTip = promo
        }
        if outcome.showsVolumeHint {
            showVolumeHint = true
        }
        guard outcome.sendsPress else { return }
        action(button)
    }

    private func recordSwipe() {
        if swipeCount < touchPadHintSwipeCount {
            swipeCount += 1
        }
    }

    @ViewBuilder
    private func popoverAnchors(_ layout: TouchPadLayout) -> some View {
        if let frame = layout.frame(for: .headphonesMode) ?? barHeadphonesAnchor(layout) {
            Color.clear
                .frame(width: frame.width, height: frame.height)
                .popover(isPresented: $showHeadphonesUnsupportedTip) {
                    HeadphonesUnsupportedTipContent()
                        .environment(\.layoutDirection, layoutDirection)
                }
                .popover(isPresented: $showHeadphonesTip) {
                    HeadphonesModeTipContent()
                        .environment(\.layoutDirection, layoutDirection)
                }
                .allowsHitTesting(false)
                .position(x: frame.midX, y: frame.midY)
        }
        Color.clear
            .frame(width: layout.rail.width, height: layout.rail.height)
            .popover(isPresented: $showVolumeHint) {
                VolumeOverHDMITipContent()
                    .environment(\.layoutDirection, layoutDirection)
            }
            .allowsHitTesting(false)
            .position(x: layout.rail.midX, y: layout.rail.midY)
    }

    /// Where the bar's headphones button sits under the pad, on its leading side.
    private func barHeadphonesAnchor(_ layout: TouchPadLayout) -> CGRect? {
        guard headphonesInBar else { return nil }
        let x = layoutDirection == .rightToLeft ? layout.size.width - 64 : 20
        return CGRect(x: x, y: layout.size.height - 44, width: 44, height: 44)
    }

    @ViewBuilder
    private func timedMuteMenu(_ layout: TouchPadLayout) -> some View {
        let menu = model.timedMuteMenu
        if menu.isVisible {
            let highlighted: Int? =
                if case .dragging(let index) = menu { index } else { nil }
            TimedMuteMenu(
                durations: TimedMuteController.durations,
                highlighted: highlighted,
                chipWidth: TouchPadTuning.chipWidth,
                chipSpacing: TouchPadTuning.chipSpacing,
                axis: .vertical,
                caretEdge: .leading,
                onSelect: model.pickTimedMute
            )
            .fixedSize()
            .animation(.spring(duration: 0.18), value: highlighted)
            .frame(width: 0, height: 0, alignment: Alignment(horizontal: .leading, vertical: .timedMuteMiddleChip))
            .position(layout.timedMuteAnchor)
            .allowsHitTesting(menu == .awaitingTap)
            .transition(
                .scale(scale: 0.85, anchor: .leading)
                    .combined(with: .opacity))
        }
    }

    @ViewBuilder
    private var coach: some View {
        if !coachShown {
            Button {
                withAnimation(.easeOut(duration: 0.2)) {
                    coachShown = true
                }
            } label: {
                VStack(spacing: 10) {
                    TouchPadLegend(style: .compact, kind: onRawTouch == nil ? .roku : .appleTV)
                    Text("Tap to start", comment: "Dismisses the touch pad's first-run gesture guide")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.tint)
                }
                .padding(16)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(.thickMaterial, in: shape)
                .contentShape(shape)
            }
            .buttonStyle(.plain)
            .transition(.opacity)
        }
    }
}

let touchPadHintSwipeCount = 5

/// Glyphs, the header separator, the rail and the idle hint. Kept apart from the
/// feedback layer so moving a finger does not redraw it.
private struct TouchPadDecor: View {
    let layout: TouchPadLayout
    let model: TouchPadModel
    let layoutDirection: LayoutDirection
    let headphonesModeEnabled: Bool
    let headphonesModeUnsupported: Bool
    let showsHint: Bool

    @AppStorageColor(UserDefaultKeys.customAccentColor) private var accentColor: Color = Color("AccentColor")
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        ZStack(alignment: .topLeading) {
            separators
            ForEach(layout.zones) { zone in
                zoneGlyph(zone)
                    .frame(width: zone.frame.width, height: zone.frame.height)
                    .position(x: zone.frame.midX, y: zone.frame.midY)
            }
            if showsHint {
                Text("Swipe to move, tap for OK", comment: "Hint inside the touch pad until the user has swiped a few times")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .environment(\.layoutDirection, layoutDirection)
                    .frame(width: max(0, layout.field.width - 120))
                    .position(x: layout.field.midX, y: layout.field.midY)
            }
            TouchPadRailRestCue(layout: layout)
                .opacity(model.railVisible ? 0 : 1)
                .animation(.easeInOut(duration: 0.2), value: model.railVisible)
            TouchPadRail(layout: layout, model: model)
                .opacity(model.railVisible ? 1 : 0)
                .animation(.easeInOut(duration: 0.2), value: model.railVisible)
        }
        .allowsHitTesting(false)
    }

    private var separators: some View {
        let hairline = 1 / displayScale
        return Path { path in
            guard layout.showsHeader, layout.header.height > 0 else { return }
            let header = layout.header
            path.addRect(CGRect(
                x: header.minX + 14, y: header.maxY - hairline / 2, width: max(0, header.width - 28), height: hairline))
        }
        .fill(Color.primary.opacity(0.1))
    }

    @ViewBuilder
    private func zoneGlyph(_ zone: TouchPadZone) -> some View {
        let flash = model.flashCount(zone.button)
        let icon = zone.button.systemIcon ?? "circle"
        switch zone.button {
        case .power:
            TouchPadGlyph(systemImage: icon, flash: flash, tint: .red, weight: .semibold)
        case .headphonesMode:
            TouchPadGlyph(
                systemImage: icon, flash: flash, tint: headphonesModeEnabled ? accentColor : nil)
                .opacity(headphonesModeUnsupported ? 0.55 : 1)
                .breatheEffect(headphonesModeEnabled)
        case .back:
            TouchPadBackGlyph(flash: flash)
                .environment(\.layoutDirection, layoutDirection)
        default:
            TouchPadGlyph(systemImage: icon, flash: flash)
        }
    }
}

/// Bottom-trailing Back / Home button rendered as a subtle concentric circle
/// with a left chevron, distinct from directional swipe arrows.
private struct TouchPadBackGlyph: View {
    let flash: Int

    @State private var lit = false

    var body: some View {
        Image(systemName: "chevron.backward")
            .font(.system(size: 18, weight: .semibold))
            .foregroundStyle(lit ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
            .symbolEffect(.bounce, value: flash)
            .frame(width: 44, height: 44)
            .background {
                Circle()
                    .fill(Color.primary.opacity(lit ? 0.16 : 0.07))
                    .overlay(Circle().strokeBorder(Color.primary.opacity(0.08)))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onChange(of: flash) {
                lit = true
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(120))
                    withAnimation(.easeOut(duration: 0.3)) {
                        lit = false
                    }
                }
            }
    }
}

struct TouchPadGlyph: View {
    let systemImage: String
    let flash: Int
    var tint: Color?
    var size: CGFloat = 19
    var weight: Font.Weight = .medium

    @State private var lit = false

    var body: some View {
        Image(systemName: systemImage)
            .font(.system(size: size, weight: weight))
            .foregroundStyle(foreground)
            .symbolEffect(.bounce, value: flash)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Color.primary.opacity(lit ? 0.1 : 0))
                    .padding(5)
            }
            .onChange(of: flash) {
                lit = true
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(120))
                    withAnimation(.easeOut(duration: 0.3)) {
                        lit = false
                    }
                }
            }
    }

    private var foreground: AnyShapeStyle {
        if let tint {
            return AnyShapeStyle(tint)
        }
        return lit ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary)
    }
}

private struct TouchPadChevron: View {
    let direction: RemoteButton
    let flash: Int

    private var outward: CGSize {
        switch direction {
        case .up: CGSize(width: 0, height: -5)
        case .down: CGSize(width: 0, height: 5)
        case .left: CGSize(width: -5, height: 0)
        default: CGSize(width: 5, height: 0)
        }
    }

    @State private var lit = false
    @State private var fade: Task<Void, Never>?

    /// The resting state is held in `lit` rather than a phase animator, which
    /// left an arrow showing when its return phase was interrupted.
    var body: some View {
        Image(systemName: direction.systemIcon ?? "chevron.up")
            .font(.system(size: 20, weight: .semibold))
            .foregroundStyle(.primary)
            .opacity(lit ? 0.9 : 0)
            .offset(lit ? outward : .zero)
            .onChange(of: flash) {
                fade?.cancel()
                withAnimation(.easeOut(duration: 0.07)) {
                    lit = true
                }
                fade = Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(70))
                    guard !Task.isCancelled else { return }
                    withAnimation(.easeIn(duration: 0.3)) {
                        lit = false
                    }
                }
            }
            .onDisappear {
                fade?.cancel()
                lit = false
            }
    }
}

enum TouchPadPulsePhase {
    case rest, start, end
}

/// Runs rest, start, end once per serial. Each phase is a state value, so an
/// interrupted animation still lands on the hidden `end` phase.
private struct TouchPadPulse<Content: View>: View {
    let serial: Int
    let rise: Animation
    let riseTime: Duration
    let fall: Animation
    @ViewBuilder let content: (TouchPadPulsePhase) -> Content

    @State private var phase = TouchPadPulsePhase.end
    @State private var shownSerial: Int?

    var body: some View {
        content(shownSerial == serial ? phase : .rest)
            .task(id: serial) {
                guard shownSerial != serial else { return }
                phase = .rest
                shownSerial = serial
                defer {
                    if phase != .end {
                        phase = .end
                    }
                }
                try? await Task.sleep(for: .milliseconds(16))
                guard !Task.isCancelled else { return }
                withAnimation(rise) { phase = .start }
                try? await Task.sleep(for: riseTime)
                guard !Task.isCancelled else { return }
                withAnimation(fall) { phase = .end }
            }
    }
}

/// Faint left-edge knurl ticks and speaker glyph shown while the rail is hidden,
/// so the volume edge is findable without competing with the swipe field.
private struct TouchPadRailRestCue: View {
    let layout: TouchPadLayout

    var body: some View {
        let rail = layout.rail
        if rail.height >= 40 {
            let showTicks = rail.height >= 88
            VStack(spacing: 4.5) {
                if showTicks {
                    tick(opacity: 0.1)
                    tick(opacity: 0.16)
                    tick(opacity: 0.22)
                }
                Image(systemName: "speaker.wave.2")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(Color.primary.opacity(0.28))
                    .padding(.vertical, showTicks ? 2 : 0)
                if showTicks {
                    tick(opacity: 0.22)
                    tick(opacity: 0.16)
                    tick(opacity: 0.1)
                }
            }
            .position(x: rail.minX + 13, y: rail.midY)
        }
    }

    private func tick(opacity: Double) -> some View {
        Capsule()
            .fill(Color.primary.opacity(opacity))
            .frame(width: 8, height: 1.5)
    }
}

/// Volume glyphs with a column of knurl ticks that follow the finger, so the
/// rail reads as a relative thumbwheel rather than a level.
private struct TouchPadRail: View {
    let layout: TouchPadLayout
    let model: TouchPadModel

    private let tickSpacing: CGFloat = 7
    private let glyphInset: CGFloat = 26

    var body: some View {
        let rail = layout.rail
        ZStack(alignment: .topLeading) {
            Canvas { context, _ in
                let gaps = [
                    (rail.minY + glyphInset * 2, rail.midY - glyphInset),
                    (rail.midY + glyphInset, rail.maxY - glyphInset * 2),
                ]
                var phase = model.knurlPhase.truncatingRemainder(dividingBy: tickSpacing)
                if phase < 0 {
                    phase += tickSpacing
                }
                for (top, bottom) in gaps where bottom > top {
                    var y = top + phase
                    while y < bottom {
                        let edgeFade = min(y - top, bottom - y) / 14
                        let rect = CGRect(x: rail.midX - 7, y: y, width: 14, height: 1.5)
                        context.fill(
                            Path(roundedRect: rect, cornerRadius: 0.75),
                            with: .color(.primary.opacity(0.22 * min(1, edgeFade))))
                        y += tickSpacing
                    }
                }
            }
            glyph(.volumeUp, y: rail.minY + glyphInset)
            glyph(.mute, y: rail.midY)
            glyph(.volumeDown, y: rail.maxY - glyphInset)
        }
    }

    private func glyph(_ button: RemoteButton, y: CGFloat) -> some View {
        TouchPadGlyph(systemImage: button.systemIcon ?? "speaker", flash: model.flashCount(button), size: 17)
            .frame(width: layout.rail.width, height: glyphInset * 2)
            .position(x: layout.rail.midX, y: y)
    }
}

/// Glow under each finger, the OK ripple, the arrow flashes and the centre echo.
private struct TouchPadFeedback: View {
    let layout: TouchPadLayout
    let model: TouchPadModel
    let reduceMotion: Bool

    /// Nothing shows at rest. Each arrow flashes by its edge of the field as it fires.
    private var arrows: [(button: RemoteButton, point: CGPoint)] {
        let field = layout.field
        let inset: CGFloat = 30
        return [
            (.up, CGPoint(x: field.midX, y: field.minY + inset)),
            (.down, CGPoint(x: field.midX, y: field.maxY - inset)),
            (.left, CGPoint(x: field.minX + inset, y: field.midY)),
            (.right, CGPoint(x: field.maxX - inset, y: field.midY)),
        ]
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.clear
            ZStack(alignment: .topLeading) {
                ForEach(model.glowPoints.keys.sorted(), id: \.self) { key in
                    if let point = model.glowPoints[key] {
                        Circle()
                            .fill(RadialGradient(
                                colors: [Color.primary.opacity(0.16), Color.primary.opacity(0)],
                                center: .center, startRadius: 0, endRadius: 64))
                            .frame(width: 128, height: 128)
                            .position(point)
                            .transition(.opacity)
                    }
                }
            }
            .animation(.easeOut(duration: 0.3), value: Set(model.glowPoints.keys))
            ForEach(arrows, id: \.button) { arrow in
                TouchPadChevron(direction: arrow.button, flash: model.flashCount(arrow.button))
                    .position(arrow.point)
            }
            if let ripple = model.ripple {
                TouchPadPulse(serial: ripple.serial, rise: .linear(duration: 0.01), riseTime: .milliseconds(10), fall: .easeOut(duration: 0.35)) { pulse in
                    Circle()
                        .stroke(Color.primary.opacity(0.4), lineWidth: 2)
                        .frame(width: 64, height: 64)
                        .scaleEffect(pulse == .end && !reduceMotion ? 1.3 : 0.4)
                        .opacity(pulse == .start ? 1 : 0)
                }
                .id(ripple.serial)
                .transition(.identity)
                .position(ripple.point)
            }
            if let echo = model.echo {
                TouchPadPulse(serial: echo.serial, rise: .easeOut(duration: 0.08), riseTime: .milliseconds(80), fall: .easeIn(duration: 0.42)) { pulse in
                    Image(systemName: echo.button.systemIcon ?? "circle")
                        .font(.system(size: 52, weight: .semibold))
                        .foregroundStyle(.primary)
                        .scaleEffect(reduceMotion ? 1 : (pulse == .rest ? 0.85 : pulse == .start ? 1 : 1.25))
                        .opacity(pulse == .start ? 0.9 : 0)
                }
                .id(echo.serial)
                .transition(.identity)
                .position(x: layout.field.midX, y: layout.field.midY)
            }
        }
        .allowsHitTesting(false)
    }
}
/// Headphones mode for the phone pager's bottom bar, which the pad's header
/// leaves to Back.
struct TouchPadHeadphonesButton: View {
    enum Style {
        case toolbar, floating
    }

    let style: Style
    let isEnabled: Bool
    let press: () -> Void

    @AppStorageColor(UserDefaultKeys.customAccentColor) private var accentColor: Color = Color("AccentColor")
    @State private var presses = 0

    var body: some View {
        Button {
            presses += 1
            press()
        } label: {
            glyph
        }
        .buttonStyle(.plain)
        .sensoryFeedback(.impact(weight: .medium), trigger: presses)
        .accessibilityLabel(RemoteButton.headphonesMode.description)
        .accessibilityAddTraits(isEnabled ? .isSelected : [])
        .accessibilityIdentifier("TouchPadHeadphonesButton")
    }

    /// A glass circle of its own, filled with the accent colour while
    /// streaming, with the glyph breathing inside it.
    private var glyph: some View {
        Image(systemName: RemoteButton.headphonesMode.systemIcon ?? "headphones")
            .font(style == .floating ? .title3 : .body)
            .foregroundStyle(isEnabled ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
            .symbolEffect(.breathe, options: .repeating, isActive: isEnabled)
            .frame(width: style == .toolbar ? 48 : 44, height: style == .toolbar ? 48 : 44)
            .background {
                if isEnabled {
                    Circle().fill(accentColor)
                } else if style == .floating {
                    Circle().fill(.regularMaterial)
                }
            }
            .glassEffectIfSupported(in: Circle())
            .contentShape(Circle())
            .animation(.smooth(duration: 0.25), value: isEnabled)
    }
}

/// Partial-screen remote console for iPad: a compact card holding header
/// controls, the swipe surface with its combined Back / Home corner button,
/// and keyboard + voice search at the bottom.
struct TouchPadPadRemote<Title: View, KeyboardButton: View, VoiceButton: View>: View {
    let isActive: Bool
    let mediaActive: Bool
    let volumeActivity: Int
    let headphonesModeEnabled: Bool
    let headphonesModeUnsupported: Bool
    let volumeRoutedOverHDMI: Bool
    let showsVoiceButton: Bool
    var showsHeadphones = true
    let pressCounter: (RemoteButton) -> Int
    let action: (RemoteButton) -> Void
    let onTimedMute: (Int) -> Void
    var onRawTouch: ((AppleTVTouchPhase, CGPoint, TimeInterval) -> Void)?
    @ViewBuilder let title: () -> Title
    @ViewBuilder let keyboardButton: () -> KeyboardButton
    @ViewBuilder let voiceButton: () -> VoiceButton

    @AppStorageColor(UserDefaultKeys.customAccentColor) private var accentColor: Color = Color("AccentColor")
    @State private var showHeadphonesTip = false
    @State private var showHeadphonesUnsupportedTip = false

    var body: some View {
        VStack(spacing: 16) {
            headerBar
            TouchPadView(
                isActive: isActive,
                headphonesInBar: true,
                fullBleed: false,
                showsHeader: false,
                showsBackZone: true,
                mediaActive: mediaActive,
                volumeActivity: volumeActivity,
                headphonesModeEnabled: headphonesModeEnabled,
                headphonesModeUnsupported: headphonesModeUnsupported,
                volumeRoutedOverHDMI: volumeRoutedOverHDMI,
                showsHeadphones: showsHeadphones,
                action: action,
                onTimedMute: onTimedMute,
                onRawTouch: onRawTouch
            ) {
                EmptyView()
            }
            .frame(minHeight: 180, idealHeight: 380, maxHeight: 440)
            .layoutPriority(1)

            bottomBar
        }
        .padding(18)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 38, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 38, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08))
        )
        .shadow(color: .black.opacity(0.12), radius: 20, y: 8)
        .frame(maxWidth: 380)
    }

    private var headerBar: some View {
        HStack(spacing: 8) {
            if showsHeadphones {
                headphonesButton
            } else {
                Color.clear.frame(width: 44, height: 44)
            }
            ZStack {
                title()
            }
            .frame(maxWidth: .infinity)
            powerButton
        }
        .frame(height: 44)
    }

    private var bottomBar: some View {
        HStack(spacing: 20) {
            keyboardButton()
            if showsVoiceButton {
                voiceButton()
            }
        }
        .frame(height: 48)
    }

    private var headphonesButton: some View {
        Button {
            press(.headphonesMode)
        } label: {
            Image(systemName: RemoteButton.headphonesMode.systemIcon ?? "headphones")
                .font(.body.weight(.medium))
                .foregroundStyle(headphonesModeEnabled ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
                .symbolEffect(.breathe, options: .repeating, isActive: headphonesModeEnabled)
                .frame(width: 44, height: 44)
                .background {
                    if headphonesModeEnabled {
                        Circle().fill(accentColor)
                    } else {
                        Circle().fill(.regularMaterial)
                    }
                }
                .glassEffectIfSupported(in: Circle())
                .overlay(Circle().strokeBorder(Color.primary.opacity(0.08)))
                .contentShape(Circle())
                .opacity(headphonesModeUnsupported ? 0.55 : 1)
                .animation(.smooth(duration: 0.25), value: headphonesModeEnabled)
        }
        .buttonStyle(.plain)
        .sensoryFeedback(.impact, trigger: pressCounter(.headphonesMode))
        .accessibilityLabel(RemoteButton.headphonesMode.description)
        .accessibilityAddTraits(headphonesModeEnabled ? .isSelected : [])
        .customKeyboardShortcut(.headphonesMode)
        .popover(isPresented: $showHeadphonesUnsupportedTip) {
            HeadphonesUnsupportedTipContent()
        }
        .popover(isPresented: $showHeadphonesTip) {
            HeadphonesModeTipContent()
        }
    }

    private var powerButton: some View {
        Button(role: .destructive) {
            press(.power)
        } label: {
            Image(systemName: RemoteButton.power.systemIcon ?? "power")
                .font(.body.weight(.semibold))
                .foregroundStyle(.white)
                .symbolEffect(.bounce, value: pressCounter(.power))
                .frame(width: 44, height: 44)
                .background(Circle().fill(.red))
                .glassEffectIfSupported(in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .sensoryFeedback(.impact, trigger: pressCounter(.power))
        .accessibilityLabel(RemoteButton.power.description)
        .customKeyboardShortcut(.power)
    }

    private func press(_ button: RemoteButton) {
        let outcome = RemoteTipBookkeeping.record(
            button,
            headphonesModeUnsupported: headphonesModeUnsupported,
            volumeRoutedOverHDMI: volumeRoutedOverHDMI
        )
        if outcome.showsUnsupportedTip {
            showHeadphonesUnsupportedTip = true
        }
        if let promo = outcome.headphonesPromo {
            showHeadphonesTip = promo
        }
        guard outcome.sendsPress else { return }
        action(button)
    }
}
#endif
