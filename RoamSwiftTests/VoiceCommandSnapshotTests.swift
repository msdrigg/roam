import SwiftUI
import Testing
@testable import Roam

/// Renders every voice command state of the macOS mic button and HUD to PNGs
/// in the test host's temporary directory. Off unless `ROAM_VOICE_SNAPSHOTS`
/// is set (`TEST_RUNNER_ROAM_VOICE_SNAPSHOTS=1` through xcodebuild).
@MainActor
@Suite(.enabled(if: ProcessInfo.processInfo.environment["ROAM_VOICE_SNAPSHOTS"] != nil))
struct VoiceCommandSnapshotTests {
    @Test(arguments: [ColorScheme.dark, .light])
    func renderStates(scheme: ColorScheme) throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("voice-snapshots")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for state in VoiceCommandController.previewStates {
            let controller = VoiceCommandController(monitor: ECPMonitor())
            controller.showPreview(state, apps: [])
            let view = VStack(alignment: .trailing, spacing: 12) {
                VoiceCommandButton(controller: controller, showsTip: false)
                VoiceCommandHUD(controller: controller)
            }
            .padding(16)
            .frame(width: 440)
            .background(scheme == .dark ? Color(white: 0.1) : Color(white: 0.95))
            .environment(\.colorScheme, scheme)
            .tint(Color("AccentColor"))
            let renderer = ImageRenderer(content: view)
            renderer.scale = 2
            let image = try #require(renderer.nsImage)
            let rep = try #require(image.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:)))
            let png = try #require(rep.representation(using: .png, properties: [:]))
            try png.write(to: folder.appendingPathComponent("macos-\(state)-\(scheme == .dark ? "dark" : "light").png"))
        }
    }
}
