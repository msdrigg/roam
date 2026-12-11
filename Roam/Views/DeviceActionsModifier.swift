#if !os(watchOS)
import SwiftUI

/// Attaches the standard Edit + Delete actions, plus Find Remote for a Roku
/// whose remote can play a sound, to a device row or card.
///
/// On touch platforms the actions are exposed via `.swipeActions` so the user
/// can swipe-from-trailing on a sidebar card to reveal them. On every platform
/// (incl. macOS) the same actions are available via right-click / long-press
/// `.contextMenu`. Delete shows a confirmation alert before calling
/// `RoamDataHandler.deleteDevice(id:)`.
struct DeviceActionsModifier: ViewModifier {
    let deviceId: String
    let deviceName: String?
    let onEdit: () -> Void

    @State private var showDeleteConfirmation = false
    @State private var deviceError: Error?
    @State private var findRemoteError: Error?
    @State private var findRemoteSent = 0
    @State private var deviceLoader: DeviceLoader

    init(deviceId: String, deviceName: String?, onEdit: @escaping () -> Void) {
        self.deviceId = deviceId
        self.deviceName = deviceName
        self.onEdit = onEdit
        _deviceLoader = State(initialValue: DeviceLoader(deviceId: deviceId, dataHandler: .shared))
    }

    func body(content: Content) -> some View {
        content
        #if !os(macOS)
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                // No destructive role: SwiftUI deletes a destructive swipe's row
                // on tap, before the alert confirms, and UIKit then raises an
                // invalid item count because the device is still in the list.
                Button {
                    showDeleteConfirmation = true
                } label: {
                    Label(
                        String(localized: "Delete", comment: "Swipe action to delete a device"),
                        systemImage: "trash"
                    )
                }
                .tint(.red)

                Button {
                    onEdit()
                } label: {
                    Label(
                        String(localized: "Edit", comment: "Swipe action to edit a device"),
                        systemImage: "pencil"
                    )
                }
                .tint(.blue)
            }
        #endif
            .contextMenu {
                if let device = deviceLoader.device, device.canFindRemote {
                    Button {
                        findRemote(device)
                    } label: {
                        Label(
                            String(localized: "Find Remote", comment: "Context-menu action that makes a Roku remote play a sound"),
                            systemImage: "av.remote"
                        )
                    }
                }
                Button {
                    onEdit()
                } label: {
                    Label(
                        String(localized: "Edit", comment: "Context-menu action to edit a device"),
                        systemImage: "pencil"
                    )
                }
                Button(role: .destructive) {
                    showDeleteConfirmation = true
                } label: {
                    Label(
                        String(localized: "Delete", comment: "Context-menu action to delete a device"),
                        systemImage: "trash"
                    )
                }
            }
            // An alert, not a confirmationDialog: on iOS 27 the dialog is drawn in
            // place of the open context menu, and SwiftUI swapping the menu back
            // while the dialog's button is highlighted raises an out-of-bounds
            // NSInternalInconsistencyException in UIKit (1.65 crash reports).
            .alert(
                deleteConfirmationTitle,
                isPresented: $showDeleteConfirmation
            ) {
                Button(
                    String(localized: "Delete", comment: "Confirm button for deleting a device"),
                    role: .destructive
                ) {
                    performDelete()
                }
                Button(
                    String(localized: "Cancel", comment: "Cancel button for the delete-device dialog"),
                    role: .cancel
                ) {}
            } message: {
                Text(
                    "This will remove the device from Roam. You can always add it back later.",
                    comment: "Body text of the device delete confirmation dialog"
                )
            }
            .alertingError(message: String(localized: "Failed to Delete Device", comment: "Alert title when deleting a device fails"), error: $deviceError)
            .alertingError(
                message: String(localized: "Couldn't Find Remote", comment: "Alert title when the Find Remote request fails"),
                error: $findRemoteError
            )
        #if !os(visionOS)
            .sensoryFeedback(.success, trigger: findRemoteSent)
        #endif
    }

    private func findRemote(_ device: Device) {
        Task {
            do {
                try await clickButton(button: .findRemote, device: device)
                findRemoteSent += 1
                Log.userInteraction.notice("Find Remote sent to \(device.name, privacy: .public) from device menu")
            } catch {
                Log.userInteraction.error("Find Remote failed: \(error, privacy: .public)")
                findRemoteError = error
            }
        }
    }

    private var deleteConfirmationTitle: String {
        if let name = deviceName, !name.isEmpty {
            return String(
                format: String(
                    localized: "Delete “%@”?",
                    comment: "Title of the device delete confirmation dialog with the device name interpolated"
                ),
                name
            )
        }
        return String(
            localized: "Delete device?",
            comment: "Generic title of the device delete confirmation dialog when the device name is unknown"
        )
    }

    private func performDelete() {
        let id = deviceId
        Task {
            do {
                try await RoamDataHandler.shared.deleteDevice(id: id)
                Log.userInteraction.notice(
                    "Deleted device with id \(String(describing: id), privacy: .public) from sidebar action"
                )
            } catch let error as DataHandlerError {
                Log.userInteraction.error(
                    "Error deleting device \(error, privacy: .public)")
                deviceError = error
            } catch {
                Log.userInteraction.error(
                    "Error deleting device \(error, privacy: .public)")
                deviceError = error
            }
        }
    }
}

extension View {
    func deviceActions(
        deviceId: String,
        deviceName: String?,
        onEdit: @escaping () -> Void
    ) -> some View {
        modifier(DeviceActionsModifier(deviceId: deviceId, deviceName: deviceName, onEdit: onEdit))
    }
}
#endif
