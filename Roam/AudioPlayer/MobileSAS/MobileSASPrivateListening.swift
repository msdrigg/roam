import Foundation
import RokuSAS

/// Which stream headphones mode asks the TV for. `automatic` uses mobile SAS
/// when the TV lists it and falls back to the RTP datagram stream otherwise.
/// Override for debugging with `defaults write <bundle id> privateListeningTransport mobile-sas`
/// (or `datagram`), or the launch argument `-privateListeningTransport mobile-sas`.
enum PrivateListeningTransport: String {
    case automatic = "auto"
    case mobileSAS = "mobile-sas"
    case datagram

    static var configured: Self {
        UserDefaults.standard.string(forKey: UserDefaultKeys.privateListeningTransport).flatMap(Self.init) ?? .automatic
    }
}

func listenContinually(
    ecpSession: ECPWebsocketClient,
    location: String,
    rtcpPort: UInt16?,
    deviceId: String? = nil
) async throws {
    let transport = PrivateListeningTransport.configured
    if transport != .datagram {
        let supported = transport == .mobileSAS ? true : await ecpSession.supportsMobileSAS()
        if supported {
            do {
                try await listenMobileSAS(ecpSession: ecpSession, deviceId: deviceId)
                return
            } catch {
                guard transport == .automatic, MobileSASFallback.applies(to: error) else { throw error }
                Log.headphones.warning("Mobile SAS failed (\(error, privacy: .public)), falling back to the datagram stream")
            }
        }
    }
    try await listenDatagram(ecpSession: ecpSession, location: location, rtcpPort: rtcpPort)
}

private enum MobileSASFallback {
    static func applies(to error: Error) -> Bool {
        if error is CancellationError { return false }
        if case MobileSASError.noAudio = error { return true }
        if case ECPWebsocketClient.ECPError.requestFailed = error { return true }
        return false
    }
}

extension ECPWebsocketClient {
    nonisolated func supportsMobileSAS() async -> Bool {
        do {
            return try await mobileSASSupport()
        } catch {
            Log.headphones.warning("Could not read audio capabilities: \(error, privacy: .public)")
            return false
        }
    }

    /// Whether the TV lists the mobile SAS destination; throws when it can't be asked.
    nonisolated func mobileSASSupport() async throws -> Bool {
        let result = try await sendCommand(.queryDeviceCapabilities(QueryAudioDevice(requestId: "")))
        guard case let .base(response) = result, let data = response.contentData else { return false }
        let device = try XMLStreamDecoder().decode(AudioDevice.self, from: data)
        let destinations = device.capabilities.allDestinations?.split(separator: ",") ?? []
        return destinations.contains { $0.trimmingCharacters(in: .whitespaces) == "mobile-sas" }
    }
}

private func mobileSASGuid() -> String {
    if let guid = UserDefaults.standard.string(forKey: UserDefaultKeys.mobileSASGuid) {
        return guid
    }
    let guid = UUID().uuidString
    UserDefaults.standard.set(guid, forKey: UserDefaultKeys.mobileSASGuid)
    return guid
}

private func osVersionParameter() -> String {
    let v = ProcessInfo.processInfo.operatingSystemVersion
    #if os(macOS)
        let name = "macOS"
    #elseif os(visionOS)
        let name = "visionOS"
    #else
        let name = "iOS"
    #endif
    return "\(name)_\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
}

/// Minimum jitter-ring headroom (in ms) preserved when clamping user audio sync
/// offsets, leaving room for Wi-Fi jitter and the 5-packet GF(16) FEC window.
private let mobileSASMinHeadroomMs = 60

/// Streams mobile SAS until cancelled. Every exit sends `mobile-sas-disconnect`
/// first, since the TV keeps its own speakers muted until it gets one.
/// `output` plays the stream; `followsHeadphones` ends it when this device's own
/// headphones go away, which a relay to the watch does not want.
func listenMobileSAS(
    ecpSession: ECPWebsocketClient,
    output: SASAudioOutputDevice = GatedSASEngineOutput(),
    followsHeadphones: Bool = true,
    deviceId: String? = nil
) async throws {
    let address = try await ecpSession.privateListeningAddress()
    guard let decoder = SASOpusDecoder() else { throw MobileSASError.decoderUnavailable }
    let session = MobileSASSession(output: output, decoder: decoder) { message in
        Log.headphones.notice("\(message, privacy: .public)")
    }
    let guid = mobileSASGuid()
    let (watchdog, watchdogContinuation) = AsyncStream<Void>.makeStream()
    session.onWatchdog = { watchdogContinuation.yield() }
    var accepted = false

    do {
        let port = try await session.start(localAddress: address)
        let initialLatency = Int((session.output.latency * 1000).rounded())
        let initialUserOffset = AudioSyncPreferences.offsetMs(for: deviceId)
        session.setAlgorithmicDelay(
            milliseconds: initialLatency + initialUserOffset,
            minimumHeadroomMs: mobileSASMinHeadroomMs
        )
        Log.headphones.notice("Requesting mobile SAS to \(address, privacy: .public):\(port, privacy: .public)")
        try await ecpSession.sendCommand(.custom(CustomRequest(request: "set-audio-output", requestId: "", customParams: [
            "audioOutput": "mobile-sas",
            "sasIpAddress": address,
            "sasPort": String(port),
            "sasMinVersion": String(SAS.minVersion),
            "sasMaxVersion": String(SAS.maxVersion),
            "guid": guid,
            "appBuild": Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1",
            "osVersion": osVersionParameter(),
        ])))
        accepted = true

        try await withThrowingDiscardingTaskGroup { group in
            group.addTask {
                try await Task.sleep(for: .seconds(4))
                if session.snapshot().receiver.datagrams == 0 {
                    throw MobileSASError.noAudio
                }
            }
            group.addTask {
                for await _ in watchdog {
                    throw MobileSASError.watchdog
                }
            }
            group.addTask {
                await syncHeadsetDelay(
                    ecpSession: ecpSession,
                    session: session,
                    guid: guid,
                    deviceId: deviceId,
                    initialLatency: initialLatency,
                    initialUserOffset: initialUserOffset
                )
            }
            #if !os(macOS)
                if followsHeadphones {
                    group.addTask {
                        try await RTPSession.waitForHeadphonesRemoved()
                    }
                }
            #endif
            group.addTask {
                await Task.sleepUntilCancelled()
            }
        }
    } catch {
        await endMobileSAS(ecpSession: ecpSession, session: session, guid: guid, accepted: accepted)
        throw error
    }
    await endMobileSAS(ecpSession: ecpSession, session: session, guid: guid, accepted: accepted)
}

/// Keeps the TV's headset delay and the local early-play delay at the output
/// latency, which changes with the route. The TV's sync offset does not move
/// with `set-mobile-pl-headset-delay`, so the local delay does the aligning.
private func syncHeadsetDelay(
    ecpSession: ECPWebsocketClient,
    session: MobileSASSession,
    guid: String,
    deviceId: String?,
    initialLatency: Int,
    initialUserOffset: Int
) async {
    _ = try? await ecpSession.sendCommand(.custom(CustomRequest(
        request: "get-mobile-pl-headset-delay", requestId: "", customParams: ["id": guid]
    )))
    let (offsetStream, offsetContinuation) = AsyncStream<Int>.makeStream()
    let observer = NotificationCenter.default.addObserver(
        forName: .roamAudioSyncOffsetDidChange,
        object: nil,
        queue: nil
    ) { note in
        guard let changedId = note.userInfo?["deviceId"] as? String,
              changedId == deviceId,
              let newOffset = note.userInfo?["offsetMs"] as? Int
        else { return }
        offsetContinuation.yield(newOffset)
    }
    defer {
        NotificationCenter.default.removeObserver(observer)
        offsetContinuation.finish()
    }

    await withTaskGroup(of: Void.self) { group in
        group.addTask {
            for await newOffset in offsetStream {
                let latencyMs = Int((session.output.latency * 1000).rounded())
                session.setAlgorithmicDelay(
                    milliseconds: latencyMs + newOffset,
                    minimumHeadroomMs: mobileSASMinHeadroomMs
                )
            }
        }
        group.addTask {
            var appliedLatency = initialLatency
            var appliedUserOffset = initialUserOffset
            var sentToTV: Int?
            while !Task.isCancelled {
                let milliseconds = Int((session.output.latency * 1000).rounded())
                let userOffset = AudioSyncPreferences.offsetMs(for: deviceId)
                if milliseconds != appliedLatency || userOffset != appliedUserOffset {
                    appliedLatency = milliseconds
                    appliedUserOffset = userOffset
                    session.setAlgorithmicDelay(
                        milliseconds: milliseconds + userOffset,
                        minimumHeadroomMs: mobileSASMinHeadroomMs
                    )
                }
                if milliseconds != sentToTV {
                    sentToTV = milliseconds
                    Log.headphones.notice("Mobile SAS headset delay \(milliseconds, privacy: .public) ms")
                    _ = try? await ecpSession.sendCommand(.custom(CustomRequest(
                        request: "set-mobile-pl-headset-delay", requestId: "", customParams: ["id": guid, "delay": String(milliseconds)]
                    )))
                }
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }
}

private func endMobileSAS(ecpSession: ECPWebsocketClient, session: MobileSASSession, guid: String, accepted: Bool) async {
    if accepted {
        // A fresh task: the caller is usually cancelled, and a cancelled
        // sendCommand fails before anything is sent.
        await Task {
            do {
                try await ecpSession.sendCommand(.custom(CustomRequest(
                    request: "mobile-sas-disconnect", requestId: "", customParams: ["guid": guid, "devname": guid]
                )), timeout: 3)
            } catch {
                Log.headphones.error("mobile-sas-disconnect failed: \(error, privacy: .public)")
            }
        }.value
    }
    let s = session.snapshot()
    Log.headphones.notice(
        "Mobile SAS ended: \(s.receiver.datagrams, privacy: .public) datagrams, \(s.receiver.recovered, privacy: .public) recovered, \(s.playout.framesDecoded, privacy: .public) frames decoded, \(s.playout.framesConcealed, privacy: .public) concealed, delay=\(s.appliedDelayMs, privacy: .public)ms"
    )
    session.stop()
}
