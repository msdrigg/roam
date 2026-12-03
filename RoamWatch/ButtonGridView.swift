import Foundation
import os.log
import SwiftUI

struct ButtonGridView: View {
    let device: Device?
    let controls: [[RemoteButton?]]

    @Environment(\.layoutDirection) var layoutDirection
    @EnvironmentObject private var appDelegate: RoamWatchAppDelegate

    @State var buttonPresses: [RemoteButton: Int] = [:]
    @State private var errorMessage: String?

    private func press(_ button: RemoteButton) {
        incrementButtonPressCount(button)
        Task {
            do {
                try await clickButton(button: button, device: device)
            } catch {
                Log.userInteraction.error(
                    "Error pressing button \(String(describing: button), privacy: .public): \(error, privacy: .public)"
                )
                if remoteErrorIsControlRestriction(error), let device {
                    appDelegate.controlRestriction.helpDevice = device
                } else if let message = userVisibleRemoteErrorMessage(error) {
                    errorMessage = message
                }
            }
        }
    }
    func buttonPressCount(_ key: RemoteButton) -> Int {
        buttonPresses[key] ?? 0
    }

    func incrementButtonPressCount(_ key: RemoteButton) {
        buttonPresses[key] = (buttonPresses[key] ?? 0) + 1
    }

    var body: some View {
        Grid(horizontalSpacing: 1, verticalSpacing: 1) {
            ForEach(controls, id: \.self) { row in
                GridRow {
                    ForEach(row, id: \.self) { button in
                        if let button {
                            if button == .power {
                                Button(action: {
                                    press(button)
                                }, label: {
                                    button.label
                                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                                        .lineLimit(1)
                                        .minimumScaleFactor(0.8)
                                        .foregroundStyle(.red)
                                        .environment(\.layoutDirection, layoutDirection)
                                })
                                .buttonStyle(.plain)
                                .sensoryFeedback(.impact, trigger: buttonPressCount(button))
                                .symbolEffect(.bounce, value: buttonPressCount(button))
                            } else if [.up, .down, .left, .right, .select].contains(button) {
                                Button(action: {
                                    press(button)
                                }, label: {
                                    button.label
                                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                                        .lineLimit(1)
                                        .minimumScaleFactor(0.8)
                                }).buttonStyle(.borderedProminent)
                                    .sensoryFeedback(.impact, trigger: buttonPressCount(button))
                                    .symbolEffect(.bounce, value: buttonPressCount(button))
                            } else {
                                Button(action: {
                                    press(button)
                                }, label: {
                                    button.label
                                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                                        .lineLimit(1)
                                        .minimumScaleFactor(0.8)
                                })
                                .sensoryFeedback(.impact, trigger: buttonPressCount(button))
                                .symbolEffect(.bounce, value: buttonPressCount(button))
                            }
                        } else {
                            Spacer()
                        }
                    }
                }
            }
        }
        .fontDesign(.rounded)
        .font(.body.bold())
        .buttonBorderShape(.roundedRectangle)
        .buttonStyle(.bordered)
        .controlSize(.small)
        .labelStyle(.iconOnly)
        .environment(\.layoutDirection, .leftToRight)
        .customAccentColorTint()
        .alert(
            Text("Couldn't control the TV", comment: "Title of the watch alert when a remote command could not be delivered"),
            isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } }),
            actions: {},
            message: { Text(errorMessage ?? "") }
        )
    }
}
