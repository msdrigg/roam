#if !os(watchOS)
import AVFoundation
import SwiftUI
#if os(iOS)
import UIKit
#endif

struct AudioSyncSheet: View {
    let deviceId: String
    let deviceName: String
    let device: Device?
    let ecpSession: ECPWebsocketClient?
    let isHeadphonesActiveOverride: Bool?
    let onStartHeadphones: (() -> Void)?

    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var appDelegate: RoamAppDelegate
    @State private var model: AudioSyncCalibrationModel
    @State private var isStartingHeadphones = false
    @State private var headphonesStartError: String?
    @State private var ownedECPClient: ECPWebsocketClient?
    #if os(iOS)
        @State private var launchedAVSyncOnTV = false
        @State private var isLaunchingAVSyncOnTV = false
        @State private var previousAppId: String?
        @State private var avSyncLaunchTask: Task<Void, Never>?
    #endif
    #if os(macOS)
        @State private var localMacHeadphonesActive = false
        @State private var localMacHeadphonesTask: Task<Void, Never>?
    #endif

    init(
        deviceId: String,
        deviceName: String,
        device: Device? = nil,
        ecpSession: ECPWebsocketClient? = nil,
        isHeadphonesActive: Bool? = nil,
        onStartHeadphones: (() -> Void)? = nil
    ) {
        self.deviceId = deviceId
        self.deviceName = deviceName
        self.device = device
        self.ecpSession = ecpSession
        isHeadphonesActiveOverride = isHeadphonesActive
        self.onStartHeadphones = onStartHeadphones
        _model = State(initialValue: AudioSyncCalibrationModel(deviceId: deviceId))
    }

    private var isHeadphonesActive: Bool {
        #if !os(macOS)
            appDelegate.headphonesMode.isEnabled(for: deviceId)
        #else
            (isHeadphonesActiveOverride ?? false) || localMacHeadphonesActive
        #endif
    }

    private var formattedOffset: String {
        if model.offsetMs == 0 {
            return "0 ms"
        }
        return model.offsetMs > 0 ? "+\(model.offsetMs) ms" : "\(model.offsetMs) ms"
    }

    private var activeECPClient: ECPWebsocketClient? {
        if let ecpSession { return ecpSession }
        if let ownedECPClient { return ownedECPClient }
        return appDelegate.ecpMonitor.ecpClient
    }

    var body: some View {
        NavigationStack {
            Form {
                if !isHeadphonesActive {
                    headphonesStatusSection
                }

                #if os(iOS)
                    autoCaptureSection
                #endif

                sliderSection
            }
            .navigationTitle(String(localized: "Audio Sync", comment: "Navigation title for headphones audio sync calibration sheet"))
            #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(String(localized: "Done", comment: "Dismiss button for audio sync sheet")) {
                        dismiss()
                    }
                }
            }
            .onAppear {
                #if !os(macOS)
                    appDelegate.headphonesMode.remoteAppeared()
                #endif
            }
            .task {
                await startHeadphonesIfNeeded()
            }
            #if os(iOS)
                .onChange(of: model.cameraState) { _, newState in
                    if case .completed = newState {
                        stopRokuAVSyncOnTV()
                    }
                }
            #endif
            .onDisappear {
                #if os(iOS)
                    avSyncLaunchTask?.cancel()
                    avSyncLaunchTask = nil
                    model.stopCameraCalibration()
                #endif
                cleanupOwnedResources()
            }
        }
        #if os(macOS)
            .frame(minWidth: 400, minHeight: 300)
        #endif
    }

    private var headphonesStatusSection: some View {
        Section {
            if isStartingHeadphones {
                HStack(spacing: 10) {
                    ProgressView()
                    Text(String(
                        localized: "Starting headphones mode...",
                        comment: "Status shown in audio sync sheet while headphones mode is connecting"
                    ))
                    .foregroundStyle(.secondary)
                }
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    Button {
                        Task {
                            await startHeadphonesIfNeeded()
                        }
                    } label: {
                        Label(
                            String(localized: "Start Headphones Mode", comment: "Button in audio sync sheet to start headphones mode"),
                            systemImage: "headphones"
                        )
                    }
                    if let errorText = currentHeadphonesError {
                        Text(errorText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private var currentHeadphonesError: String? {
        if let headphonesStartError {
            return headphonesStartError
        }
        #if !os(macOS)
            return appDelegate.headphonesMode.error?.localizedDescription
        #else
            return nil
        #endif
    }

    #if os(iOS)
        private var autoCaptureSection: some View {
            Section {
                VStack(spacing: 12) {
                    if model.cameraState == .calibrating {
                        CameraPreviewView(session: model.camera.session)
                            .frame(height: 190)
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                            .overlay {
                                RoundedRectangle(cornerRadius: 10)
                                    .strokeBorder(
                                        model.flashIndicatorActive ? Color.yellow : Color.white.opacity(0.8),
                                        lineWidth: model.flashIndicatorActive ? 3 : 1.5
                                    )
                                    .frame(width: 110, height: 80)
                            }

                        HStack(spacing: 12) {
                            pulseBadge(
                                title: String(localized: "Light", comment: "Indicator label for TV screen flash detection"),
                                systemImage: "sun.max.fill",
                                active: model.flashIndicatorActive,
                                level: model.lightLevel
                            )
                            pulseBadge(
                                title: String(localized: "Sound", comment: "Indicator label for headphones audio beep detection"),
                                systemImage: "waveform",
                                active: model.beepIndicatorActive,
                                level: model.audioLevel
                            )
                        }

                        VStack(alignment: .leading, spacing: 6) {
                            ProgressView(
                                value: Double(min(model.measurementsMs.count, model.targetPulses)),
                                total: Double(model.targetPulses)
                            )
                            Text(
                                isLaunchingAVSyncOnTV
                                    ? String(localized: "Starting Roku AV Sync on TV...", comment: "Status while launching Roku AV Sync channel on TV")
                                    : String(
                                        localized: "\(model.measurementsMs.count) of \(model.targetPulses) pulses matched",
                                        comment: "Progress label during automatic camera audio sync calibration"
                                    )
                            )
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                    } else if case let .completed(appliedDeltaMs, finalOffsetMs) = model.cameraState {
                        HStack(spacing: 8) {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                            Text(String(
                                localized: "Auto capture applied \(appliedDeltaMs >= 0 ? "+\(appliedDeltaMs)" : "\(appliedDeltaMs)") ms (now \(finalOffsetMs >= 0 ? "+\(finalOffsetMs)" : "\(finalOffsetMs)") ms).",
                                comment: "Result message when automatic camera audio sync finishes"
                            ))
                            .font(.subheadline)
                            Spacer()
                        }
                    } else if model.cameraState == .denied {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(String(
                                localized: "Camera access is off. Enable Camera for Roam in Settings to use auto capture.",
                                comment: "Message when camera permission is denied during audio sync"
                            ))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            if let url = URL(string: UIApplication.openSettingsURLString) {
                                Link(
                                    String(localized: "Open Settings", comment: "Link to iOS Settings for camera permission"),
                                    destination: url
                                )
                                .font(.caption.weight(.semibold))
                            }
                        }
                    } else if model.cameraState == .unavailable {
                        Text(String(
                            localized: "Rear camera is unavailable on this device.",
                            comment: "Error when rear camera cannot be opened for audio sync"
                        ))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }

                    if model.cameraState == .calibrating {
                        Button(role: .destructive) {
                            stopAutoCapture()
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "stop.fill")
                                Text(String(localized: "Stop Capture", comment: "Stop automatic camera audio sync calibration"))
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                    } else {
                        Button {
                            startAutoCapture()
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "camera.viewfinder")
                                Text(String(localized: "Start Auto Capture", comment: "Start automatic camera audio sync calibration"))
                            }
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
                .padding(.vertical, 4)
            } header: {
                Text(String(localized: "Auto Capture", comment: "Section header for automatic camera audio sync"))
            } footer: {
                Text(String(
                    localized: "Starts Roku's built-in AV Sync test on your TV and matches screen flashes against the headphones audio stream, then returns to your previous app once synced.",
                    comment: "Instructions footer for automatic camera audio sync"
                ))
            }
        }

        private func startAutoCapture() {
            model.startCameraCalibration()
            avSyncLaunchTask?.cancel()
            avSyncLaunchTask = Task {
                await startHeadphonesIfNeeded()
                guard let client = await resolveActiveOrNewECPClient() else { return }

                if !launchedAVSyncOnTV {
                    if let xml = try? await client.queryActiveApp(),
                       let appId = ActiveApp(xml: xml)?.id,
                       appId != "639619"
                    {
                        previousAppId = appId
                    } else {
                        previousAppId = nil
                    }
                }

                isLaunchingAVSyncOnTV = true
                launchedAVSyncOnTV = true
                await client.launchRokuAVSync()

                // Allow the channel switch and video startup to settle so the
                // transition frame is not paired as a calibration flash.
                try? await Task.sleep(for: .milliseconds(1500))
                guard !Task.isCancelled else { return }
                isLaunchingAVSyncOnTV = false
                if model.cameraState == .calibrating {
                    model.resetMeasurements()
                }
            }
        }

        private func stopAutoCapture() {
            avSyncLaunchTask?.cancel()
            avSyncLaunchTask = nil
            model.stopCameraCalibration()
            stopRokuAVSyncOnTV()
        }

        private func stopRokuAVSyncOnTV() {
            avSyncLaunchTask?.cancel()
            avSyncLaunchTask = nil
            isLaunchingAVSyncOnTV = false
            guard launchedAVSyncOnTV else { return }
            launchedAVSyncOnTV = false
            let restoreAppId = previousAppId
            previousAppId = nil
            guard let client = activeECPClient else { return }
            Task {
                await Self.exitRokuAVSync(using: client, restoreAppId: restoreAppId)
            }
        }

        private static func exitRokuAVSync(using client: ECPWebsocketClient, restoreAppId: String?) async {
            if let restoreAppId {
                try? await client.launchApp(restoreAppId, mode: "async")
            } else {
                try? await client.pressButton(.home)
            }
        }

        private func pulseBadge(title: String, systemImage: String, active: Bool, level: Double) -> some View {
            HStack(spacing: 6) {
                Image(systemName: systemImage)
                    .foregroundStyle(active ? Color.accentColor : Color.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.caption.weight(.medium))
                    ProgressView(value: min(1, max(0, level)))
                        .tint(active ? .accentColor : .secondary)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(active ? Color.accentColor.opacity(0.15) : Color.secondary.opacity(0.08))
            )
        }
    #endif

    private var sliderSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(deviceName)
                            .font(.subheadline.weight(.medium))
                        HStack(spacing: 5) {
                            Circle()
                                .fill(isHeadphonesActive ? Color.green : Color.secondary.opacity(0.5))
                                .frame(width: 7, height: 7)
                            Text(
                                isHeadphonesActive
                                    ? String(localized: "Headphones live", comment: "Badge showing headphones audio is actively streaming")
                                    : String(localized: "Headphones off", comment: "Badge showing headphones audio is not active")
                            )
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    Text(formattedOffset)
                        .font(.title3.weight(.semibold).monospacedDigit())
                }

                Slider(
                    value: Binding(
                        get: { Double(model.offsetMs) },
                        set: { model.offsetMs = Int($0.rounded()) }
                    ),
                    in: Double(AudioSyncPreferences.minOffsetMs) ... Double(AudioSyncPreferences.maxOffsetMs),
                    step: 10
                )

                HStack {
                    Text(String(localized: "Audio later", comment: "Left label for audio sync slider"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(String(localized: "Audio earlier", comment: "Right label for audio sync slider"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                HStack(spacing: 12) {
                    Button("-10 ms") {
                        model.stepOffset(by: -10)
                    }
                    .buttonStyle(.bordered)

                    Button("+10 ms") {
                        model.stepOffset(by: 10)
                    }
                    .buttonStyle(.bordered)

                    Spacer()

                    Button(String(localized: "Reset", comment: "Reset audio sync offset to 0 ms")) {
                        model.resetOffset()
                    }
                    .buttonStyle(.bordered)
                    .disabled(model.offsetMs == 0)
                }
            }
            .padding(.vertical, 4)
        } header: {
            Text(String(localized: "Manual Offset", comment: "Section header for manual audio sync slider"))
        } footer: {
            Text(String(
                localized: "Saved per TV. If speech plays after the lips move, slide right (Audio earlier). Changes apply live while listening.",
                comment: "Explanation footer for the audio sync slider"
            ))
        }
    }

    private func startHeadphonesIfNeeded() async {
        guard !isHeadphonesActive, !isStartingHeadphones else { return }
        isStartingHeadphones = true
        headphonesStartError = nil
        defer { isStartingHeadphones = false }

        #if !os(macOS)
            let resolvedDevice = await resolveDevice()
            guard let resolvedDevice else {
                headphonesStartError = String(
                    localized: "Could not find this TV to start headphones mode.",
                    comment: "Error in audio sync sheet when device record is missing"
                )
                return
            }

            let client = await resolveECPClient(for: resolvedDevice)
            guard let client else {
                headphonesStartError = String(
                    localized: "Could not connect to this TV.",
                    comment: "Error in audio sync sheet when TV URL is invalid"
                )
                return
            }

            appDelegate.headphonesMode.ensureStarted(device: resolvedDevice, ecpSession: client)
        #else
            if let onStartHeadphones {
                onStartHeadphones()
                return
            }
            guard let resolvedDevice = await resolveDevice(),
                  let client = await resolveECPClient(for: resolvedDevice)
            else {
                headphonesStartError = String(
                    localized: "Could not connect to this TV.",
                    comment: "Error in audio sync sheet when TV URL is invalid"
                )
                return
            }
            localMacHeadphonesTask?.cancel()
            localMacHeadphonesActive = true
            localMacHeadphonesTask = Task { @MainActor in
                do {
                    try await listenContinually(
                        ecpSession: client,
                        location: resolvedDevice.location,
                        rtcpPort: resolvedDevice.rtcpPort,
                        deviceId: resolvedDevice.id
                    )
                } catch is CancellationError {
                } catch {
                    headphonesStartError = error.localizedDescription
                }
                localMacHeadphonesActive = false
            }
        #endif
    }

    private func resolveDevice() async -> Device? {
        if let device {
            return device
        }
        return await RoamDataHandler.shared.requestDevice(id: deviceId)
    }

    private func resolveActiveOrNewECPClient() async -> ECPWebsocketClient? {
        if let client = activeECPClient {
            return client
        }
        guard let resolvedDevice = await resolveDevice() else { return nil }
        return await resolveECPClient(for: resolvedDevice)
    }

    private func resolveECPClient(for resolvedDevice: Device) async -> ECPWebsocketClient? {
        if let ecpSession {
            return ecpSession
        }
        if let ownedECPClient {
            return ownedECPClient
        }
        guard let url = URL(string: resolvedDevice.location) else {
            return nil
        }
        if let monitorClient = appDelegate.ecpMonitor.ecpClient, monitorClient.location == url {
            return monitorClient
        }
        let client = ECPWebsocketClient(
            location: url,
            macs: resolvedDevice.macs(),
            firmware: resolvedDevice.softwareVersion,
            model: resolvedDevice.modelNumber ?? resolvedDevice.friendlyModelName
        )
        ownedECPClient = client
        await client.start()
        return client
    }

    private func cleanupOwnedResources() {
        #if os(macOS)
            localMacHeadphonesTask?.cancel()
            localMacHeadphonesTask = nil
            localMacHeadphonesActive = false
        #endif

        #if os(iOS)
            let shouldExitAVSync = launchedAVSyncOnTV
            launchedAVSyncOnTV = false
            isLaunchingAVSyncOnTV = false
            let restoreAppId = previousAppId
            previousAppId = nil
            let exitClient = activeECPClient
        #endif

        let owned = ownedECPClient
        ownedECPClient = nil
        if owned != nil {
            #if !os(macOS)
                if appDelegate.headphonesMode.isEnabled(for: deviceId) {
                    appDelegate.headphonesMode.stop()
                }
            #endif
        }

        Task {
            #if os(iOS)
                if shouldExitAVSync, let exitClient {
                    await Self.exitRokuAVSync(using: exitClient, restoreAppId: restoreAppId)
                }
            #endif
            if let owned {
                await owned.shutdown()
            }
        }

        #if !os(macOS)
            appDelegate.headphonesMode.remoteDisappeared()
        #endif
    }
}

#if os(iOS)
private struct CameraPreviewView: UIViewRepresentable {
    let session: AVCaptureSession

    func makeUIView(context _: Context) -> PreviewUIView {
        let view = PreviewUIView()
        view.previewLayer?.session = session
        view.previewLayer?.videoGravity = .resizeAspectFill
        return view
    }

    func updateUIView(_ uiView: PreviewUIView, context _: Context) {
        if uiView.previewLayer?.session !== session {
            uiView.previewLayer?.session = session
        }
    }

    final class PreviewUIView: UIView {
        override static var layerClass: AnyClass {
            AVCaptureVideoPreviewLayer.self
        }

        var previewLayer: AVCaptureVideoPreviewLayer? {
            layer as? AVCaptureVideoPreviewLayer
        }
    }
}
#endif
#endif
