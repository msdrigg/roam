import OSLog
import RoamAppleTV
import SwiftUI

/// Apple TVs on the network that Roam has not paired with. Tapping one pairs it.
struct AppleTVDiscoveredSection: View {
    /// Shows a searching row while nothing has been found, instead of hiding the section.
    var showsSearching = false
    /// Owned by a view outside the list: a sheet hosted inside a lazy `Form`
    /// row is dismissed and re-presented whenever discovery reloads the rows.
    @Binding var pairing: AppleTVService?

    @State private var candidates = AppleTVCandidates.shared
    @State private var deviceListLoader = DeviceListLoader(dataHandler: .shared)
    @State private var hiddenDeviceListLoader = HiddenDeviceListLoader(dataHandler: .shared)

    private var services: [AppleTVService] {
        var services = candidates.unpaired(
            excluding: (deviceListLoader.devices ?? []) + (hiddenDeviceListLoader.devices ?? []))
        // Kept in the list until its sheet closes, so saving the device does not
        // pull the sheet's host out from under it.
        if let pairing, !services.contains(where: { $0.id == pairing.id }) {
            services.append(pairing)
        }
        return services
    }

    var body: some View {
        if showsSearching || !services.isEmpty {
            Section {
                if services.isEmpty {
                    HStack(spacing: 10) {
                        ProgressView()
                            .controlSize(.small)
                        Text("Looking for Apple TVs…", comment: "Row shown while Roam searches the network for Apple TVs")
                            .foregroundStyle(.secondary)
                    }
                } else {
                    ForEach(services) { service in
                        row(service)
                    }
                }
            } header: {
                Text("Apple TV", comment: "Header above the list of Apple TVs found on the network")
            } footer: {
                if !services.isEmpty {
                    Text(
                        "Choose an Apple TV to pair it. It will show a code to enter here.",
                        comment: "Footer under the list of Apple TVs that can be paired"
                    )
                }
            }
        }
    }

    private func row(_ service: AppleTVService) -> some View {
        Button {
            pairing = service
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "appletv.fill")
                    .font(.title3)
                    .foregroundStyle(.tint)
                    .frame(width: 32)
                VStack(alignment: .leading, spacing: 2) {
                    Text(service.name)
                        .foregroundStyle(.primary)
                    if let model = service.model {
                        Text(AppleTVDevices.friendlyModelName(model))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Text("Pair", comment: "Label on a row that starts pairing with an Apple TV")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.tint)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// Pairs one Apple TV: the TV shows a 4-digit code, the user types it here.
extension View {
    func appleTVPairingSheet(item: Binding<AppleTVService?>, onPaired: @escaping () -> Void = {}) -> some View {
        sheet(item: item) { service in
            AppleTVPairingSheet(service: service) { paired in
                item.wrappedValue = nil
                if paired {
                    onPaired()
                }
            }
        }
    }
}

struct AppleTVPairingSheet: View {
    let service: AppleTVService
    /// Called with true once the TV is saved and selected, false on cancel.
    let onFinish: (Bool) -> Void

    private enum Phase: Equatable {
        case starting
        /// The TV asked us to wait before trying again.
        case waiting(until: Date)
        case enterCode
        case verifying
        case failed
        case paired
    }

    @State private var phase: Phase = .starting
    @State private var code = ""
    @State private var wrongAttempts = 0
    @State private var message: String?
    @State private var pairing: AppleTVPairing?
    @State private var flow: Task<Void, Never>?
    @State private var automaticRetries = 0
    @FocusState private var codeFocused: Bool

    private static let beginTimeout: TimeInterval = 45
    private static let finishTimeout: TimeInterval = 30
    private static let maxAutomaticRetries = 4
    private static let maxAutomaticWait = 90

    var body: some View {
        VStack(spacing: 18) {
            header
            if phase == .enterCode || phase == .verifying {
                PINCodeField(code: $code, focused: $codeFocused, isEnabled: phase == .enterCode)
                    .modifier(ShakeEffect(animatableData: CGFloat(wrongAttempts)))
                    .onChange(of: code) { _, new in
                        if new.count == PINCodeField.length, phase == .enterCode {
                            submit(new)
                        }
                    }
            }
            statusLine
            Spacer(minLength: 0)
            buttons
        }
        .padding(24)
        .frame(maxWidth: 420)
        #if os(macOS)
            .frame(width: 380, height: 340)
        #else
            .presentationDetents([.medium])
            .presentationDragIndicator(.visible)
        #endif
        .interactiveDismissDisabled(phase == .verifying)
        #if !os(visionOS)
            .sensoryFeedback(.error, trigger: wrongAttempts)
            .sensoryFeedback(.success, trigger: phase == .paired)
        #endif
        .onAppear {
            // onAppear can run again for the same sheet; one pairing is already under way.
            if pairing == nil {
                begin()
            }
        }
        .onDisappear {
            if phase != .paired {
                cancelPairing()
            }
        }
    }

    private var header: some View {
        VStack(spacing: 10) {
            Image(systemName: phase == .paired ? "checkmark.circle.fill" : "appletv.fill")
                .font(.system(size: 44, weight: .regular))
                .foregroundStyle(phase == .paired ? AnyShapeStyle(.green) : AnyShapeStyle(.tint))
                .contentTransition(.symbolEffect(.replace))
            Text(service.name)
                .font(.title2.bold())
                .multilineTextAlignment(.center)
            Text(instructions)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var instructions: String {
        switch phase {
        case .starting:
            String(
                localized: "Connecting to your Apple TV…",
                comment: "Shown while Roam asks an Apple TV to display a pairing code"
            )
        case .waiting:
            String(
                localized: "Your Apple TV needs a moment before it can pair again.",
                comment: "Shown while Roam waits for an Apple TV that refused pairing because of recent attempts"
            )
        case .enterCode, .verifying:
            String(localized: "Enter the code shown on your Apple TV", comment: "Instruction in the Apple TV pairing sheet")
        case .failed:
            String(localized: "Pairing didn't finish", comment: "Title shown when Apple TV pairing fails")
        case .paired:
            String(localized: "Paired", comment: "Shown when an Apple TV has been paired")
        }
    }

    @ViewBuilder
    private var statusLine: some View {
        if phase == .starting || phase == .verifying {
            ProgressView()
                .controlSize(.small)
        } else if case .waiting(let until) = phase {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let seconds = max(Int(until.timeIntervalSince(context.date).rounded(.up)), 0)
                Label(
                    String(
                        localized: "Trying again in \(seconds)s",
                        comment: "Countdown before Roam retries pairing with an Apple TV"
                    ),
                    systemImage: "clock"
                )
                .font(.footnote)
                .foregroundStyle(.secondary)
                .monospacedDigit()
            }
        } else if let message, phase == .enterCode || phase == .failed {
            Text(message)
                .font(.footnote)
                .foregroundStyle(phase == .failed ? AnyShapeStyle(.secondary) : AnyShapeStyle(.red))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .transition(.opacity)
        }
    }

    private var buttons: some View {
        HStack(spacing: 12) {
            Button(role: .cancel) {
                cancelPairing()
                onFinish(false)
            } label: {
                Text("Cancel", comment: "Button that stops pairing with an Apple TV")
                    .frame(maxWidth: .infinity)
            }
            .keyboardShortcut(.cancelAction)
            .disabled(phase == .paired)
            if phase == .failed {
                Button {
                    message = nil
                    automaticRetries = 0
                    begin()
                } label: {
                    Text("Try Again", comment: "Button that restarts pairing with an Apple TV")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .controlSize(.large)
        #if !os(macOS)
            .buttonStyle(.bordered)
        #endif
    }

    /// Every attempt needs a fresh `begin()`, which makes the TV show a new code.
    private func begin() {
        flow?.cancel()
        let previous = pairing
        let fresh = AppleTVPairing(service: service, clientName: Self.clientName)
        pairing = fresh
        code = ""
        withAnimation { phase = .starting }
        flow = Task {
            await previous?.cancel()
            do {
                try await withTimeout(delay: Self.beginTimeout) {
                    try await fresh.begin()
                }
                guard !Task.isCancelled else { return }
                withAnimation { phase = .enterCode }
                // The field only exists after this render pass.
                try? await Task.sleep(for: .milliseconds(150))
                codeFocused = true
            } catch {
                guard !Task.isCancelled else { return }
                if !retryAfterWaiting(error) {
                    fail(error, stage: .start)
                }
            }
        }
    }

    /// Waits out a TV that is rate limiting or busy, then starts over. False once
    /// the automatic retries are used up.
    private func retryAfterWaiting(_ error: any Error) -> Bool {
        let wait: Int
        switch error {
        case AppleTVError.backOff(let seconds): wait = seconds ?? 10
        case AppleTVError.busy: wait = 5
        default: return false
        }
        guard automaticRetries < Self.maxAutomaticRetries, wait <= Self.maxAutomaticWait else { return false }
        automaticRetries += 1
        Log.connection.notice("Apple TV asked to wait \(wait, privacy: .public)s before pairing")
        let until = Date.now.addingTimeInterval(TimeInterval(wait + 1))
        withAnimation { phase = .waiting(until: until) }
        flow = Task {
            try? await Task.sleep(until: .now + .seconds(wait + 1), clock: .continuous)
            guard !Task.isCancelled else { return }
            begin()
        }
        return true
    }

    private func submit(_ pin: String) {
        guard let pairing else { return }
        codeFocused = false
        withAnimation { phase = .verifying }
        let service = service
        flow = Task {
            do {
                let credentials = try await withTimeout(delay: Self.finishTimeout) {
                    try await pairing.finish(pin: pin)
                }
                try await AppleTVDevices.savePaired(service, credentials: credentials)
                guard !Task.isCancelled else { return }
                message = nil
                withAnimation { phase = .paired }
                try? await Task.sleep(for: .milliseconds(800))
                onFinish(true)
            } catch AppleTVError.wrongPIN {
                guard !Task.isCancelled else { return }
                Log.connection.notice("Wrong Apple TV pairing code")
                withAnimation(.linear(duration: 0.4)) { wrongAttempts += 1 }
                message = String(
                    localized: "That code didn't match. Enter the new code on your Apple TV.",
                    comment: "Error after a wrong Apple TV pairing code, when the TV shows a new one"
                )
                begin()
            } catch {
                guard !Task.isCancelled else { return }
                if !retryAfterWaiting(error) {
                    fail(error, stage: .code)
                }
            }
        }
    }

    private enum Stage: String {
        case start, code
    }

    private func fail(_ error: any Error, stage: Stage) {
        Log.connection.error(
            "Apple TV pairing failed at \(stage.rawValue, privacy: .public): \(error, privacy: .public)")
        message = Self.describe(error, stage: stage)
        withAnimation { phase = .failed }
    }

    private func cancelPairing() {
        flow?.cancel()
        flow = nil
        if let pairing {
            Task { await pairing.cancel() }
        }
    }

    private static func describe(_ error: any Error, stage: Stage) -> String {
        let timedOut = error is TimeoutError || (error as? AppleTVError) == .timeout
        return switch error {
        case _ where timedOut && stage == .start:
            String(
                localized: "Your Apple TV took too long to show a code. Make sure it's on, then try again.",
                comment: "Apple TV pairing error when the TV does not show a pairing code in time"
            )
        case _ where timedOut:
            String(
                localized: "Your Apple TV didn't confirm the code in time. Try again with the new code it shows.",
                comment: "Apple TV pairing error when the TV does not answer after the code is entered"
            )
        case AppleTVError.backOff, AppleTVError.busy:
            String(
                localized: "Your Apple TV is still refusing to pair after several tries. Wait a minute, then try again.",
                comment: "Apple TV pairing error after the TV kept refusing because of recent attempts"
            )
        case AppleTVError.connectionFailed:
            String(
                localized: "Roam couldn't reach your Apple TV. Make sure it's on and connected to the same Wi-Fi network.",
                comment: "Apple TV pairing error when the connection fails"
            )
        case let error as AppleTVPairingFailure:
            error.errorDescription ?? ""
        default:
            String(
                localized: "Something went wrong while pairing. Try again.",
                comment: "Generic Apple TV pairing error"
            )
        }
    }

    /// The name the Apple TV lists under its paired remotes.
    private static var clientName: String {
        #if os(macOS)
            Host.current().localizedName.map { "Roam on \($0)" } ?? "Roam"
        #else
            "Roam"
        #endif
    }
}

/// Four digit boxes over a hidden field that takes the typing.
private struct PINCodeField: View {
    static let length = 4

    @Binding var code: String
    var focused: FocusState<Bool>.Binding
    let isEnabled: Bool

    var body: some View {
        content
            .onChange(of: code) { _, new in
                let digits = String(new.filter(\.isASCII).filter(\.isNumber).prefix(Self.length))
                if digits != new {
                    code = digits
                }
            }
    }

    #if os(macOS)
        // SwiftUI focus inside a nested sheet drops back to the window about 100 ms
        // after a click, so an AppKit responder behind the boxes takes the keys.
        private var content: some View {
            boxes
                .allowsHitTesting(false)
                .background(
                    PINKeyCatcher(
                        isEnabled: isEnabled,
                        onFocusChange: { focused.wrappedValue = $0 },
                        onKey: handle
                    )
                )
                .accessibilityElement()
                .accessibilityLabel(
                    String(localized: "Code", comment: "Accessibility label for the Apple TV pairing code field"))
                .accessibilityValue(code)
        }

        private func handle(_ key: PINKeyCatcher.Key) -> Bool {
            guard isEnabled else { return false }
            switch key {
            case .delete:
                guard !code.isEmpty else { return true }
                code.removeLast()
            case .clear:
                guard !code.isEmpty else { return false }
                code = ""
            case .text(let text):
                let digits = text.filter { $0.isASCII && $0.isNumber }
                guard !digits.isEmpty else { return false }
                code += digits
            }
            return true
        }

        private var boxes: some View {
            HStack(spacing: 12) {
                ForEach(0..<Self.length, id: \.self) { index in
                    box(index)
                }
            }
            .contentShape(Rectangle())
        }
    #else
        private var content: some View {
            HStack(spacing: 12) {
                ForEach(0..<Self.length, id: \.self) { index in
                    box(index)
                }
            }
            .accessibilityHidden(true)
            .overlay {
                TextField(
                    String(localized: "Code", comment: "Accessibility label for the Apple TV pairing code field"),
                    text: $code
                )
                    .focused(focused)
                    .keyboardType(.numberPad)
                    .textContentType(.oneTimeCode)
                    .autocorrectionDisabled()
                    .textFieldStyle(.plain)
                    .foregroundStyle(.clear)
                    .tint(.clear)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .opacity(0.02)
                    .disabled(!isEnabled)
            }
        }
    #endif

    private func box(_ index: Int) -> some View {
        let characters = Array(code)
        let isCurrent = index == characters.count && focused.wrappedValue && isEnabled
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        return Text(index < characters.count ? String(characters[index]) : " ")
            .font(.system(size: 30, weight: .semibold, design: .rounded))
            .monospacedDigit()
            .frame(width: 52, height: 62)
            .background(shape.fill(Color.primary.opacity(0.08)))
            .overlay(
                shape.strokeBorder(
                    isCurrent ? Color.accentColor : Color.primary.opacity(0.12),
                    lineWidth: isCurrent ? 2 : 1
                )
            )
            .opacity(isEnabled ? 1 : 0.6)
            .animation(.easeOut(duration: 0.15), value: isCurrent)
    }
}

#if os(macOS)
    private struct PINKeyCatcher: NSViewRepresentable {
        enum Key {
            case delete, clear
            case text(String)
        }

        let isEnabled: Bool
        let onFocusChange: (Bool) -> Void
        let onKey: (Key) -> Bool

        func makeNSView(context _: Context) -> CatcherView {
            CatcherView()
        }

        func updateNSView(_ view: CatcherView, context _: Context) {
            view.onFocusChange = onFocusChange
            view.onKey = onKey
            let wasEnabled = view.isEnabled
            view.isEnabled = isEnabled
            if isEnabled, !wasEnabled {
                view.claimFocus()
            }
        }

        final class CatcherView: NSView {
            var onFocusChange: (Bool) -> Void = { _ in }
            var onKey: (Key) -> Bool = { _ in false }
            var isEnabled = false

            override var acceptsFirstResponder: Bool { isEnabled }

            override func viewDidMoveToWindow() {
                super.viewDidMoveToWindow()
                claimFocus()
            }

            func claimFocus() {
                DispatchQueue.main.async { [weak self] in
                    guard let self, isEnabled, let window else { return }
                    window.makeFirstResponder(self)
                }
            }

            override func mouseDown(with event: NSEvent) {
                window?.makeFirstResponder(self)
            }

            override func becomeFirstResponder() -> Bool {
                onFocusChange(true)
                return true
            }

            override func resignFirstResponder() -> Bool {
                onFocusChange(false)
                // When focus falls to the bare window rather than another control, take it back.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                    guard let self, let window, window.firstResponder === window else { return }
                    claimFocus()
                }
                return true
            }

            override func keyDown(with event: NSEvent) {
                let handled: Bool
                switch event.keyCode {
                case 51, 117: handled = onKey(.delete) // delete, forward delete
                case 53: handled = onKey(.clear) // escape
                default:
                    if event.modifierFlags.isDisjoint(with: [.command, .control, .option]), let chars = event.characters {
                        handled = onKey(.text(chars))
                    } else {
                        handled = false
                    }
                }
                if !handled {
                    super.keyDown(with: event)
                }
            }

            @objc func paste(_: Any?) {
                if let text = NSPasteboard.general.string(forType: .string) {
                    _ = onKey(.text(text))
                }
            }
        }
    }
#endif
