#if !os(macOS)
import AVFoundation
import Foundation
#if canImport(MediaPlayer)
import MediaPlayer
#endif
import Observation
import os

/// Owns the headphones mode stream for the whole app, so it outlives the
/// remote page that started it. Pager pages are torn down and rebuilt on
/// rotation and while swiping, and a stream tied to one of them stopped with it.
@MainActor @Observable
final class HeadphonesModeController {
    /// The device currently streaming, or nil when headphones mode is off.
    private(set) var deviceId: String?
    /// Silent because the headphones went away; the TV stays muted until `resume()` or `stop()`.
    private(set) var isPaused = false
    var error: Error?
    private(set) var errorCount = 0

    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var visibleRemotes = 0
    @ObservationIgnored private var noRemoteStopTask: Task<Void, Never>?
    #if os(iOS) || os(visionOS)
        @ObservationIgnored private let nowPlaying = HeadphonesNowPlaying()
    #endif

    init() {
        HeadphonesOutputGate.shared.setOnChange { [weak self] paused in
            Task { @MainActor [weak self] in self?.outputGateChanged(paused: paused) }
        }
    }

    /// Lets the sound out again, through the speaker if no headphones came back.
    func resume() {
        HeadphonesOutputGate.shared.resume()
    }

    private func outputGateChanged(paused: Bool) {
        guard deviceId != nil else { return }
        isPaused = paused
        #if os(iOS) || os(visionOS)
            nowPlaying.setPaused(paused)
        #endif
    }

    func isEnabled(for deviceId: String?) -> Bool {
        #if DEBUG
            // Screenshots show the mode on without streaming: launch with
            // `-HeadphonesModePreview YES`.
            if Self.isPreview {
                return deviceId != nil
            }
        #endif
        return deviceId != nil && self.deviceId == deviceId
    }

    #if DEBUG
        private static let isPreview = UserDefaults.standard.bool(forKey: "HeadphonesModePreview")
    #endif

    func toggle(device: Device?, ecpSession: ECPWebsocketClient?) {
        if let device, isEnabled(for: device.id) {
            stop()
        } else {
            start(device: device, ecpSession: ecpSession)
        }
    }

    func ensureStarted(device: Device?, ecpSession: ECPWebsocketClient?) {
        guard let device, !isEnabled(for: device.id) else { return }
        start(device: device, ecpSession: ecpSession)
    }

    /// Stops the stream when the user has settled on a different device.
    func deviceSelected(_ id: String) {
        if let deviceId, deviceId != id {
            stop()
        }
    }

    func remoteAppeared() {
        visibleRemotes += 1
        noRemoteStopTask?.cancel()
        noRemoteStopTask = nil
    }

    /// Stops the stream once no remote is left on screen, e.g. after going
    /// back to the device grid. The grace period covers a page being rebuilt
    /// on rotation, where the new page can appear after the old one leaves.
    func remoteDisappeared() {
        visibleRemotes = max(0, visibleRemotes - 1)
        guard visibleRemotes == 0 else { return }
        noRemoteStopTask?.cancel()
        noRemoteStopTask = Task {
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, visibleRemotes == 0 else { return }
            stop()
        }
    }

    /// The stream's task deactivates the audio session itself once it has wound down.
    func stop() {
        guard deviceId != nil else { return }
        Log.headphones.notice("Stopping headphones mode")
        generation += 1
        task?.cancel()
        deviceId = nil
        endSession()
    }

    private func beginSession(device: Device, ecpSession: ECPWebsocketClient) {
        isPaused = false
        HeadphonesOutputGate.shared.arm()
        #if os(iOS) || os(visionOS)
            nowPlaying.start(deviceName: device.name, ecpSession: ecpSession) { [weak self] in
                self?.resume()
            }
        #endif
    }

    private func endSession() {
        isPaused = false
        HeadphonesOutputGate.shared.disarm()
        #if os(iOS) || os(visionOS)
            nowPlaying.stop()
        #endif
    }

    private func start(device: Device?, ecpSession: ECPWebsocketClient?) {
        guard let device, let ecpSession else { return }
        // The previous stream must release the audio session and port 6970 before this one claims them.
        let previous = task
        previous?.cancel()
        generation += 1
        let generation = generation
        let location = device.location
        let rtcpPort = device.rtcpPort
        deviceId = device.id
        beginSession(device: device, ecpSession: ecpSession)
        task = Task {
            await previous?.value
            do {
                try Task.checkCancellation()
                try await listenContinually(
                    ecpSession: ecpSession,
                    location: location,
                    rtcpPort: rtcpPort,
                    deviceId: device.id
                )
                Log.headphones.notice("Listencontinually returned \(#fileID, privacy: .public)")
            } catch HeadphonesModeError.headphonesDisconnected {
                Log.headphones.notice("Headphones disconnected, stopping headphones mode")
            } catch {
                Log.headphones.warning("Catching error in pl handler \(error, privacy: .public)")
                if !(error is CancellationError), generation == self.generation {
                    errorCount += 1
                    self.error = error
                }
            }
            if generation == self.generation {
                deviceId = nil
                endSession()
            }
            await deactivateAudioSession()
            if generation == self.generation {
                task = nil
            }
        }
    }

    private func deactivateAudioSession() async {
        #if os(iOS)
            do {
                try await AudioSessionConfigurator.shared.deactivate(category: .ambient)
            } catch {
                Log.headphones.notice(
                    "Unable to set AVAudioSession category to background: \(error, privacy: .public)")
            }
        #endif
    }
}

#if os(iOS) || os(visionOS)
    /// The lock screen and Control Center entry while headphones mode plays:
    /// the TV's current app as the title, and rewind, play/pause and fast
    /// forward sent to the TV. Play resumes local output when it is paused.
    @MainActor
    final class HeadphonesNowPlaying {
        private static let pollInterval: Duration = .seconds(5)

        private var ecpSession: ECPWebsocketClient?
        private var onResume: (() -> Void)?
        private var deviceName = ""
        private var isPaused = false
        private var activeApp: ActiveApp?
        private var artwork: MPMediaItemArtwork?
        private var artworkAppId: String?
        private var pollTask: Task<Void, Never>?
        private var commandTargets: [(MPRemoteCommand, Any)] = []

        func start(deviceName: String, ecpSession: ECPWebsocketClient, onResume: @escaping () -> Void) {
            stop()
            self.deviceName = deviceName
            self.ecpSession = ecpSession
            self.onResume = onResume
            registerCommands()
            publish()
            pollTask = Task { [weak self] in
                while !Task.isCancelled {
                    await self?.refreshActiveApp()
                    try? await Task.sleep(for: Self.pollInterval)
                }
            }
        }

        func stop() {
            pollTask?.cancel()
            pollTask = nil
            for (command, target) in commandTargets {
                command.removeTarget(target)
                command.isEnabled = false
            }
            commandTargets = []
            ecpSession = nil
            onResume = nil
            activeApp = nil
            artwork = nil
            artworkAppId = nil
            isPaused = false
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        }

        func setPaused(_ paused: Bool) {
            isPaused = paused
            publish()
        }

        private func registerCommands() {
            let center = MPRemoteCommandCenter.shared()
            add(center.playCommand) { $0.play() }
            add(center.togglePlayPauseCommand) { $0.isPaused ? $0.play() : $0.press(.playPause) }
            add(center.pauseCommand) { $0.isPaused ? .success : $0.press(.playPause) }
            add(center.previousTrackCommand) { $0.press(.rewind) }
            add(center.nextTrackCommand) { $0.press(.fastForward) }
        }

        private func add(_ command: MPRemoteCommand, _ handler: @escaping @MainActor (HeadphonesNowPlaying) -> MPRemoteCommandHandlerStatus) {
            command.isEnabled = true
            // MediaPlayer calls handlers on the main thread.
            let target = command.addTarget { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return .noActionableNowPlayingItem }
                    return handler(self)
                }
            }
            commandTargets.append((command, target))
        }

        private func play() -> MPRemoteCommandHandlerStatus {
            if isPaused {
                onResume?()
                return .success
            }
            return press(.playPause)
        }

        private func press(_ button: RemoteButton) -> MPRemoteCommandHandlerStatus {
            guard let ecpSession else { return .noActionableNowPlayingItem }
            Task {
                do {
                    try await ecpSession.pressButton(button)
                } catch {
                    Log.headphones.error("Lock screen \(button.description, privacy: .public) failed: \(error, privacy: .public)")
                }
            }
            return .success
        }

        private func refreshActiveApp() async {
            guard let ecpSession, let xml = try? await ecpSession.queryActiveApp() else { return }
            let app = ActiveApp(xml: xml)
            guard !Task.isCancelled, self.ecpSession === ecpSession else { return }
            if app != activeApp {
                activeApp = app
                publish()
            }
            guard let appId = app?.id, appId != artworkAppId else { return }
            artworkAppId = appId
            artwork = nil
            if let data = try? await ecpSession.getDeviceAppIcon(appId), let image = UIImage(data: data),
                self.ecpSession === ecpSession, artworkAppId == appId {
                artwork = Self.artwork(for: image)
                publish()
            }
        }

        private nonisolated static func artwork(for image: UIImage) -> MPMediaItemArtwork {
            MPMediaItemArtwork(boundsSize: image.size) { _ in image }
        }

        private func publish() {
            guard ecpSession != nil else { return }
            var info: [String: Any] = [
                MPMediaItemPropertyTitle: activeApp?.name ?? String(
                    localized: "TV audio",
                    comment: "Lock screen title while headphones mode plays and the TV's current app is unknown"
                ),
                MPMediaItemPropertyArtist: deviceName,
                MPNowPlayingInfoPropertyIsLiveStream: true,
                MPNowPlayingInfoPropertyPlaybackRate: isPaused ? 0.0 : 1.0,
            ]
            if let artwork, activeApp?.id == artworkAppId {
                info[MPMediaItemPropertyArtwork] = artwork
            }
            MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        }
    }

    /// `query-active-app`: `<active-app><app id="12" type="appl">Netflix</app></active-app>`,
    /// where the home screen is an `<app>` with no id.
    struct ActiveApp: Equatable {
        let id: String?
        let name: String

        init?(xml: String) {
            guard let data = xml.data(using: .utf8) else { return nil }
            let delegate = Parser()
            let parser = XMLParser(data: data)
            parser.delegate = delegate
            guard parser.parse(), let name = delegate.name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty
            else { return nil }
            self.id = delegate.id
            self.name = name
        }

        private final class Parser: NSObject, XMLParserDelegate {
            var id: String?
            var name: String?
            private var inApp = false

            func parser(_: XMLParser, didStartElement element: String, namespaceURI _: String?, qualifiedName _: String?,
                        attributes: [String: String]) {
                guard element == "app", name == nil else { return }
                inApp = true
                id = attributes["id"]
                name = ""
            }

            func parser(_: XMLParser, foundCharacters string: String) {
                if inApp { name? += string }
            }

            func parser(_: XMLParser, didEndElement element: String, namespaceURI _: String?, qualifiedName _: String?) {
                if element == "app" { inApp = false }
            }
        }
    }
#endif
#endif
