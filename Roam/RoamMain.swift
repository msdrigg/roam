import SwiftUI

@main
enum RoamMain {
    @MainActor
    static func main() {
        #if os(macOS)
            if RoamCLI.shouldHandle(CommandLine.arguments) {
                RoamCLI.start(CommandLine.arguments)
            }
        #endif
        RoamApp.main()
    }
}
