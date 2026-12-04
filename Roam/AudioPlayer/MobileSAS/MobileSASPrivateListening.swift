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

func listenContinually(ecpSession: ECPWebsocketClient, location: String, rtcpPort: UInt16?) async throws {
    let transport = PrivateListeningTransport.configured
    if transport != .datagram {
        let supported = transport == .mobileSAS ? true : await ecpSession.supportsMobileSAS()
        if supported {
            do {
                try await listenMobileSAS(ecpSession: ecpSession)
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

/// Streams mobile SAS until cancelled. Every exit sends `mobile-sas-disconnect`
/// first, since the TV keeps its own speakers muted until it gets one.
/// `output` plays the stream; `followsHeadphones` ends it when this device's own
/// headphones go away, which a relay to the watch does not want.
func listenMobileSAS(
    ecpSession: ECPWebsocketClient,
    output: SASAudioOutputDevice = GatedSASEngineOutput(),
    followsHeadphones: Bool = true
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
                await syncHeadsetDelay(ecpSession: ecpSession, session: session, guid: guid)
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
private func syncHeadsetDelay(ecpSession: ECPWebsocketClient, session: MobileSASSession, guid: String) async {
    _ = try? await ecpSession.sendCommand(.custom(CustomRequest(
        request: "get-mobile-pl-headset-delay", requestId: "", customParams: ["id": guid]
    )))
    var applied: Int?
    while !Task.isCancelled {
        let milliseconds = Int((session.output.latency * 1000).rounded())
        if milliseconds != applied {
            applied = milliseconds
            session.setAlgorithmicDelay(milliseconds: milliseconds)
            Log.headphones.notice("Mobile SAS headset delay \(milliseconds, privacy: .public) ms")
            _ = try? await ecpSession.sendCommand(.custom(CustomRequest(
                request: "set-mobile-pl-headset-delay", requestId: "", customParams: ["id": guid, "delay": String(milliseconds)]
            )))
        }
        try? await Task.sleep(for: .seconds(2))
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
        "Mobile SAS ended: \(s.receiver.datagrams, privacy: .public) datagrams, \(s.receiver.recovered, privacy: .public) recovered, \(s.playout.framesDecoded, privacy: .public) frames decoded, \(s.playout.framesConcealed, privacy: .public) concealed"
    )
    session.stop()
}
