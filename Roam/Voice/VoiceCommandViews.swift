import SwiftUI
import TipKit

/// First-use hint on the mic button.
struct VoiceCommandTip: Tip {
    var title: Text {
        Text("Talk to your TV", comment: "Title of the tip that introduces voice commands")
    }

    var message: Text? {
        Text(
            "Tap the mic and say “Open Netflix”, “Search for comedies” or “Pause”. Hold it to talk, release to send.",
            comment: "Message of the tip that introduces voice commands")
    }

    var image: Image? { Image(systemName: "mic.fill") }
}

/// The mic control, drawn the same everywhere. A tap starts listening and a
/// second tap, or a pause in speech, ends it; holding it talks until release.
struct VoiceCommandButton: View {
    let controller: VoiceCommandController
    var diameter: CGFloat = 52
    var showsTip = true

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pressed = false
    private let tip = VoiceCommandTip()

    var body: some View {
        control
            .accessibilityElement()
            .accessibilityLabel(Text("Voice command", comment: "Accessibility label of the mic button"))
            .accessibilityValue(accessibilityValue)
            .accessibilityHint(Text(
                "Starts listening for a command. Activate again to stop.",
                comment: "Accessibility hint of the mic button"))
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { controller.toggle() }
            .accessibilityIdentifier("VoiceCommandButton")
            #if os(iOS)
            .sensoryFeedback(.start, trigger: controller.startCount)
            .sensoryFeedback(.stop, trigger: controller.stopCount)
            .sensoryFeedback(.success, trigger: controller.successCount)
            .sensoryFeedback(.warning, trigger: controller.errorCount)
            #endif
            .applyBuilder { view in
                if showsTip, !inScreenshotTestingContext(), !Self.hidesTipForPreview {
                    view.popoverTip(tip, arrowEdge: .bottom)
                } else {
                    view
                }
            }
    }

    private var control: some View {
        ZStack {
            if isListening {
                Circle()
                    .fill(.tint.opacity(0.28))
                    .scaleEffect(reduceMotion ? 1.12 : 1.08 + CGFloat(controller.level) * 0.5)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: controller.level)
            }
            Circle()
                .fill(.tint)
                .shadow(
                    color: Color.accentColor.opacity(isListening ? 0.7 : 0.35),
                    radius: isListening && !reduceMotion ? 4 + CGFloat(controller.level) * 14 : 4)
            glyph
                .foregroundStyle(.white)
                .contentTransition(.symbolEffect(.replace))
        }
        .frame(width: diameter, height: diameter)
        .scaleEffect(pressed ? 0.9 : 1)
        .animation(.spring(duration: 0.2), value: pressed)
        .animation(.spring(duration: 0.3), value: controller.phase)
        .contentShape(Circle())
        #if os(macOS)
            .onTapGesture {
                tip.invalidate(reason: .actionPerformed)
                controller.toggle()
            }
            .help(Text("Voice command", comment: "Tooltip of the mic button"))
        #else
            .gesture(pressGesture)
        #endif
    }

    private static var hidesTipForPreview: Bool {
        #if DEBUG
            VoiceCommandController.previewState != nil
        #else
            false
        #endif
    }

    private var pressGesture: some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { _ in
                guard !pressed else { return }
                pressed = true
                tip.invalidate(reason: .actionPerformed)
                controller.pressBegan()
            }
            .onEnded { _ in
                pressed = false
                controller.pressEnded()
            }
    }

    private var isListening: Bool {
        controller.phase == .listening || controller.phase == .preparing
    }

    @ViewBuilder
    private var glyph: some View {
        let size = diameter * 0.4
        switch controller.phase {
        case .processing:
            ProgressView()
                .controlSize(diameter > 40 ? .regular : .small)
                .tint(.white)
        case .listening, .preparing:
            Image(systemName: "waveform")
                .font(.system(size: size, weight: .semibold))
                .symbolEffect(.variableColor.iterative, isActive: !reduceMotion)
        default:
            Image(systemName: "mic.fill")
                .font(.system(size: size, weight: .semibold))
        }
    }

    private var accessibilityValue: Text {
        switch controller.phase {
        case .preparing, .listening: Text("Listening", comment: "Accessibility value of the mic button while listening")
        case .processing: Text("Working", comment: "Accessibility value of the mic button while a command runs")
        default: Text("")
        }
    }
}

/// Where the card sits: the bottom of the remote, directly above the mic.
/// While listening a tap anywhere else cancels.
struct VoiceCommandOverlay: View {
    let controller: VoiceCommandController
    var bottomPadding: CGFloat = 8

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .bottom) {
                if controller.isListening {
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture { controller.cancel() }
                        .accessibilityHidden(true)
                }
                // Bounds the card so a long error at large text scrolls instead of growing off screen.
                VoiceCommandHUD(controller: controller)
                    .padding(.horizontal, 16)
                    .padding(.bottom, bottomPadding)
                    .frame(maxWidth: .infinity, maxHeight: proxy.size.height * 0.62, alignment: .bottom)
            }
            .frame(width: proxy.size.width, height: proxy.size.height, alignment: .bottom)
        }
    }
}

/// The card that shows what is heard and what was done. Width and position
/// stay fixed across states; only the height animates.
struct VoiceCommandHUD: View {
    let controller: VoiceCommandController

    @Environment(\.openURL) private var openURL
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @AppStorage(UserDefaultKeys.touchPadEnabled) private var touchPadEnabled = false

    static let glyphSize: CGFloat = 40

    var body: some View {
        ZStack(alignment: .bottom) {
            if controller.phase != .idle {
                card
                    .transition(reduceMotion
                        ? .opacity
                        : .scale(scale: 0.5, anchor: .bottom).combined(with: .opacity))
            }
        }
        .frame(maxWidth: .infinity)
        .animation(reduceMotion ? .easeInOut(duration: 0.2) : .spring(duration: 0.4, bounce: 0.2), value: controller.phase)
        .onChange(of: controller.phase) { _, phase in
            announce(phase)
        }
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 12) {
            content
                .id(kind)
                .transition(.opacity.combined(with: .scale(scale: 0.98, anchor: .bottom)))
        }
        .padding(14)
        .frame(maxWidth: 460, alignment: .leading)
        .background(.thickMaterial, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .strokeBorder(borderColor, lineWidth: 1)
        )
        #if !os(visionOS)
            .shadow(color: .black.opacity(0.3), radius: 18, y: 8)
        #endif
        #if os(iOS)
            // The band shows as a box over a lighter surface: the touch pad, the macOS remote, visionOS glass.
            .background(alignment: .bottom) {
                if !touchPadEnabled { backdrop }
            }
        #endif
        .fontDesign(.rounded)
        .dynamicTypeSize(...DynamicTypeSize.accessibility3)
        .accessibilityIdentifier("VoiceCommandHUD")
    }

    /// Hides whatever the card overlaps, fading into the remote above it.
    private var backdrop: some View {
        Rectangle()
            .fill(.background)
            .mask {
                VStack(spacing: 0) {
                    LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom)
                        .frame(height: 24)
                    Rectangle()
                }
            }
            .padding(.top, -36)
            .padding(.horizontal, -60)
            .padding(.bottom, -240)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    private enum Kind: Hashable { case listening, processing, succeeded, failed, idle }

    private var kind: Kind {
        switch controller.phase {
        case .preparing, .listening: .listening
        case .processing: .processing
        case .succeeded: .succeeded
        case .failed: .failed
        case .idle: .idle
        }
    }

    private var borderColor: Color {
        if case .failed = controller.phase { return .orange.opacity(0.45) }
        return .primary.opacity(0.08)
    }

    @ViewBuilder
    private var content: some View {
        switch controller.phase {
        case .idle:
            EmptyView()
        case .preparing, .listening:
            listening
        case .processing:
            header(glyph: AnyView(processingGlyph), status: workingTitle, title: transcriptText, detail: nil)
        case .succeeded(let summary):
            header(glyph: AnyView(SuccessGlyph(glyph: summary.glyph, reduceMotion: reduceMotion)),
                   status: nil, title: Text(summary.title), detail: summary.detail)
        case .failed(let summary):
            failed(summary)
        }
    }

    private var listening: some View {
        VStack(alignment: .leading, spacing: 10) {
            header(
                glyph: AnyView(ListeningGlyph(level: controller.level, reduceMotion: reduceMotion)),
                status: statusTitle,
                title: controller.transcript.isEmpty ? nil : transcriptText,
                detail: listeningHint
            )
            VoiceLevelView(levels: controller.levels, level: controller.level, reduceMotion: reduceMotion)
                .frame(height: 36)
                .accessibilityHidden(true)
        }
    }

    private var listeningHint: String? {
        if controller.downloadingModel, !controller.heardSpeech {
            return String(localized: "One time only. Keep talking.", comment: "Shown while the speech model downloads on first use")
        }
        if !controller.heardSpeech {
            return String(
                localized: "Try “Open Netflix”, “Search for comedies” or “Pause”",
                comment: "Examples shown while a voice command is listening")
        }
        return nil
    }

    /// Settled words in full colour, the words still arriving dimmer.
    private var transcriptText: Text {
        let words = controller.transcript.split(separator: " ")
        let arriving = min(controller.arrivingWordCount, words.count)
        let settled = words.dropLast(arriving).joined(separator: " ")
        let fresh = words.suffix(arriving).joined(separator: " ")
        let gap = settled.isEmpty || fresh.isEmpty ? "" : " "
        return Text(verbatim: settled + gap) + Text(verbatim: fresh).foregroundStyle(.secondary)
    }

    private var statusTitle: String {
        if controller.downloadingModel {
            return String(localized: "Downloading speech model…", comment: "Voice command status while the speech model downloads")
        }
        if controller.phase == .preparing {
            return String(localized: "Getting ready…", comment: "Voice command status while speech recognition starts")
        }
        return String(localized: "Listening…", comment: "Voice command status while listening")
    }

    private var workingTitle: String {
        String(localized: "Working on it…", comment: "Voice command status while the command runs")
    }

    private var processingGlyph: some View {
        ProgressView()
            .frame(width: Self.glyphSize, height: Self.glyphSize)
            .background(Color.primary.opacity(0.08), in: Circle())
    }

    /// One layout for every card: glyph, text, close button.
    private func header(glyph: AnyView, status: String?, title: Text?, detail: String?) -> some View {
        HStack(alignment: .top, spacing: 12) {
            glyph
                .frame(width: Self.glyphSize, height: Self.glyphSize)
            VStack(alignment: .leading, spacing: 3) {
                if let status {
                    Text(status)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                if let title {
                    title
                        .font(status == nil ? .headline : .title3.weight(.semibold))
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 3)
                        .contentTransition(.interpolate)
                        .animation(.easeOut(duration: 0.15), value: controller.transcript)
                }
                if let detail {
                    Text(detail)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 3)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(minHeight: Self.glyphSize, alignment: status == nil && detail == nil ? .center : .top)
            .accessibilityElement(children: .combine)
            closeButton
        }
    }

    private func failed(_ summary: VoiceFailureSummary) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            // Scrolls only when the text no longer fits, so the button stays on screen.
            ViewThatFits(in: .vertical) {
                failureHeader(summary)
                ScrollView { failureHeader(summary) }
            }
            if let title = actionTitle(summary.action) {
                Button {
                    perform(summary.action)
                } label: {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(2)
                        .frame(maxWidth: .infinity)
                        .frame(minHeight: 32)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .accessibilityIdentifier("VoiceCommandErrorAction")
            }
        }
    }

    private func failureHeader(_ summary: VoiceFailureSummary) -> some View {
        header(
            glyph: AnyView(FailureGlyph(symbol: summary.symbol, reduceMotion: reduceMotion)),
            status: nil, title: Text(summary.title), detail: summary.message)
    }

    private var closeButton: some View {
        Button {
            if controller.phase.isActive {
                controller.cancel()
            } else {
                controller.dismiss()
            }
        } label: {
            Image(systemName: "xmark")
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(.secondary)
                .frame(width: 28, height: 28)
                .background(Color.primary.opacity(0.1), in: Circle())
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.top, -8)
        .padding(.trailing, -8)
        .keyboardShortcut(.cancelAction)
        .accessibilityLabel(controller.phase.isActive
            ? Text("Cancel voice command", comment: "Accessibility label of the button that stops listening")
            : Text("Dismiss", comment: "Accessibility label of the button that hides a voice command message"))
        .accessibilityIdentifier("VoiceCommandCancel")
    }

    private func actionTitle(_ action: VoiceFailureSummary.Action) -> String? {
        switch action {
        case .openMicrophoneSettings:
            String(localized: "Open Settings", comment: "Button that opens system settings from a voice command error")
        case .stopPrivateListening:
            String(localized: "Turn Off Private Listening", comment: "Button that stops private listening from a voice command error")
        case .retry:
            String(localized: "Try Again", comment: "Button that starts a new voice command after an error")
        case .none:
            nil
        }
    }

    private func perform(_ action: VoiceFailureSummary.Action) {
        if let url = Self.settingsURL(for: action) {
            openURL(url)
        }
        controller.perform(action)
    }

    static func settingsURL(for action: VoiceFailureSummary.Action) -> URL? {
        guard action == .openMicrophoneSettings else { return nil }
        #if os(macOS)
            return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
        #else
            return URL(string: UIApplication.openSettingsURLString)
        #endif
    }

    private func announce(_ phase: VoiceCommandController.Phase) {
        let text: String? =
            switch phase {
            case .listening: String(localized: "Listening", comment: "VoiceOver announcement when a voice command starts listening")
            case .succeeded(let summary): summary.title
            case .failed(let summary): "\(summary.title). \(summary.message)"
            default: nil
            }
        guard let text else { return }
        AccessibilityNotification.Announcement(text).post()
    }
}

/// A mic disc that swells with the input level.
private struct ListeningGlyph: View {
    let level: Float
    let reduceMotion: Bool

    var body: some View {
        ZStack {
            Circle()
                .fill(.tint.opacity(0.25))
                .scaleEffect(reduceMotion ? 1 : 0.8 + CGFloat(level) * 0.45)
            Circle()
                .fill(.tint)
                .frame(width: 30, height: 30)
            Image(systemName: "mic.fill")
                .font(.system(size: 14, weight: .bold))
                .foregroundStyle(.white)
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: level)
    }
}

/// The result glyph, which pops in once when the card appears.
private struct SuccessGlyph: View {
    let glyph: VoiceCommandSummary.Glyph
    let reduceMotion: Bool
    @State private var shown = false

    var body: some View {
        Group {
            switch glyph {
            case .symbol(let name):
                Image(systemName: name)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.white)
                    .symbolEffect(.bounce, value: shown)
                    .frame(width: VoiceCommandHUD.glyphSize, height: VoiceCommandHUD.glyphSize)
                    .background(.tint, in: Circle())
            case .app(let app):
                FallibleImage(from: app.iconURL, fallback: "square.grid.2x2.fill", maxSize: 80)
                    .frame(width: VoiceCommandHUD.glyphSize, height: VoiceCommandHUD.glyphSize)
                    .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
            }
        }
        .scaleEffect(shown || reduceMotion ? 1 : 0.6)
        .animation(.spring(duration: 0.45, bounce: 0.45), value: shown)
        .accessibilityHidden(true)
        .onAppear { shown = true }
    }
}

private struct FailureGlyph: View {
    let symbol: String
    let reduceMotion: Bool
    @State private var shown = false

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 17, weight: .semibold))
            .foregroundStyle(.white)
            .symbolEffect(.wiggle, options: .nonRepeating, value: reduceMotion ? false : shown)
            .frame(width: VoiceCommandHUD.glyphSize, height: VoiceCommandHUD.glyphSize)
            .background(Color.orange.gradient, in: Circle())
            .accessibilityHidden(true)
            .onAppear { shown = true }
    }
}

/// A waveform drawn from the capture component's recent levels, mirrored
/// around the centre line. With Reduce Motion on it becomes a static meter.
struct VoiceLevelView: View {
    let levels: [Float]
    let level: Float
    let reduceMotion: Bool

    var body: some View {
        if reduceMotion {
            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.12))
                    Capsule().fill(.tint)
                        .frame(width: max(8, proxy.size.width * CGFloat(level)))
                }
                .frame(height: 8)
                .frame(maxHeight: .infinity)
            }
        } else {
            GeometryReader { proxy in
                let count = levels.count
                let spacing: CGFloat = 4
                let barWidth = max(2, (proxy.size.width - spacing * CGFloat(count - 1)) / CGFloat(count))
                HStack(alignment: .center, spacing: spacing) {
                    ForEach(Array(levels.enumerated()), id: \.offset) { index, value in
                        Capsule()
                            .fill(.tint.opacity(0.45 + 0.55 * Double(index) / Double(max(1, count - 1))))
                            .frame(width: barWidth, height: max(4, proxy.size.height * CGFloat(value)))
                    }
                }
                .frame(width: proxy.size.width, height: proxy.size.height)
                .animation(.easeOut(duration: 0.1), value: levels)
            }
        }
    }
}

#if DEBUG
    private struct VoiceCommandPreviewRow: View {
        let state: String
        @State private var controller = VoiceCommandController(monitor: ECPMonitor())

        var body: some View {
            VStack(spacing: 8) {
                VoiceCommandHUD(controller: controller)
                VoiceCommandButton(controller: controller, showsTip: false)
            }
            .onAppear { controller.showPreview(state, apps: []) }
        }
    }

    #Preview("Voice command states") {
        ScrollView {
            VStack(spacing: 20) {
                ForEach(VoiceCommandController.previewStates, id: \.self) { state in
                    VoiceCommandPreviewRow(state: state)
                }
            }
            .padding()
        }
    }
#endif
