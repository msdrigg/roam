import Foundation
import Testing
@testable import Roam

// The protocol, FEC, playout and capture-replay tests live in swift-roku-sas.

/// Runs only with `TEST_RUNNER_SAS_LIVE_TV=<tv ip>` in xcodebuild's environment:
/// streams from a real TV through the app's own ECP client and checks teardown.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["SAS_LIVE_TV"] != nil), .serialized)
struct MobileSASLiveTests {
    private func destinations(_ client: ECPWebsocketClient) async throws -> String {
        let result = try await client.sendCommand(.queryDeviceCapabilities(Roam.QueryAudioDevice(requestId: "")))
        guard case let .base(response) = result, let data = response.contentData else { return "" }
        return try XMLStreamDecoder().decode(AudioDevice.self, from: data).globalInfo.destinationList ?? ""
    }

    @Test func streamsThenRestoresTheTVSpeakers() async throws {
        let tv = try #require(ProcessInfo.processInfo.environment["SAS_LIVE_TV"])
        let location = "http://\(tv):8060/"
        let client = ECPWebsocketClient(location: URL(string: location)!)
        await client.start()
        #expect(await client.supportsMobileSAS())
        let task = Task { try await listenContinually(ecpSession: client, location: location, rtcpPort: nil) }
        try await Task.sleep(for: .seconds(6))
        let during = try await destinations(client)
        task.cancel()
        let result = await task.result
        try await Task.sleep(for: .milliseconds(500))
        let after = try await destinations(client)
        await client.shutdown()
        #expect(during == "mobile-sas")
        #expect(!after.contains("mobile-sas"), "after: \(after)")
        if case let .failure(error) = result {
            #expect(error is CancellationError, "\(error)")
        }
    }
}
