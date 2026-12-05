import Foundation
import SwiftUI
import os

struct DevicePicker: View {
    @Environment(\.layoutDirection) var layoutDirection
    @EnvironmentObject private var appDelegate: RoamWatchAppDelegate

    var offset: CGFloat {
        layoutDirection == .rightToLeft ? 10 : 0
    }

    @State var deviceListLoader = DeviceListLoader(dataHandler: RoamDataHandler.shared)
    let device: Device?
    @Binding var showingPicker: Bool
    @State var navPath: [NavigationDestination] = []
    @State private var deviceError: Error?
    @State private var search = PhoneDeviceSearch()
    /// Hidden the moment the swipe fires: the list removes the row at once, and
    /// a data source that still holds it until the async delete lands makes
    /// UIKit throw an inconsistent-update exception.
    @State private var deletingIds: Set<String> = []

    private var visibleDevices: [String] {
        (deviceListLoader.devices ?? []).filter { !deletingIds.contains($0) }
    }

    private func delete(_ id: String) {
        deletingIds.insert(id)
        Task {
            do {
                try await RoamDataHandler.shared.deleteDevice(id: id)
            } catch {
                Log.connection.error("Error deleting device \(error, privacy: .public)")
                deletingIds.remove(id)
                deviceError = error
            }
        }
    }

    var deviceStatusColor: Color {
        DeviceLivenessMonitor.shared.isOnline(device) ? Color.green : Color.secondary
    }

    var mainButton: some View {
        Button(
            action: { showingPicker.toggle() },
            label: {
                // watchOS 26 toolbar glass fills with the tint, so the symbol
                // needs its own contrasting colour or it disappears.
                Image(systemName: "list.bullet")
                    .foregroundStyle(.white)
                    .accessibilityLabel("Devices")
            }
        )
        .tint(deviceStatusColor)
        .accessibilityIdentifier("DevicePicker")
        .handGestureShortcut(.primaryAction, isEnabled: inScreenshotTestingContext())
    }

    var body: some View {
        mainButton
            .sheet(isPresented: $showingPicker) {
                SettingsNavigationWrapper(path: $navPath) {
                    List {
                        Section("Devices") {
                            ForEach(visibleDevices, id: \.self) { listItemDevice in
                                DevicePickerItem(
                                    id: listItemDevice,
                                    isSelected: listItemDevice == device?.id,
                                    action: { device in
                                        Task {
                                            do {
                                                try await RoamDataHandler.shared.makePrimaryDevice(
                                                    id: device.id)
                                            } catch {
                                                Log.connection.error(
                                                    "Error setting selected \(error, privacy: .public)"
                                                )
                                                deviceError = error
                                            }
                                        }
                                        showingPicker = false
                                    }
                                )
                                .swipeActions(edge: .trailing) {
                                    Button(role: .destructive) {
                                        delete(listItemDevice)
                                    } label: {
                                        Label("Delete", systemImage: "trash")
                                    }
                                }
                            }

                            if visibleDevices.isEmpty {
                                Text("No devices")
                                    .foregroundStyle(.secondary)
                            }
                        }

                        Section {
                            PhoneSearchButton(search: search)
                        } footer: {
                            PhoneSearchStatus(search: search)
                        }

                        if let device, appDelegate.controlRestriction.needsFix(device.id) {
                            NavigationLink {
                                ControlLimitedHelp(device: device)
                            } label: {
                                Label {
                                    Text("Watch control is limited", comment: "Title of the watch card shown when the TV refuses direct control")
                                } icon: {
                                    Image(systemName: "lock.shield.fill").foregroundStyle(.orange)
                                }
                            }
                        }

                        NavigationLink(value: NavigationDestination.settingsDestination(.global)) {
                            Label("Settings", systemImage: "gear")
                        }
                        .labelStyle(.titleAndIcon)
                        .accessibilityIdentifier("SettingsButton")
                    }
                }
            }
            .onChange(of: deviceListLoader.devices) { _, devices in
                deletingIds.formIntersection(devices ?? [])
            }
            .alertingError(message: String(localized: "Device Selection Failed", comment: "Alert title on Apple Watch when selecting a device fails"), error: $deviceError)
    }
}

struct DevicePickerItem: View {
    let id: String
    let isSelected: Bool
    let action: (Device) -> Void

    @State var deviceLoader: DeviceLoader

    init(id: String, isSelected: Bool, action: @escaping (Device) -> Void) {
        self.id = id
        self.isSelected = isSelected
        self.action = action
        self._deviceLoader = State(
            initialValue: DeviceLoader(deviceId: id, dataHandler: RoamDataHandler.shared)
        )
    }

    var body: some View {
        Button(
            action: {
                if let device = deviceLoader.device {
                    action(device)
                }
            },
            label: {
                if let device = deviceLoader.device {
                    Label(device.name, systemImage: isSelected ? "checkmark.circle.fill" : "tv")
                } else {
                    Label("Loading...", systemImage: "")
                }
            }
        ).tag(id)
    }
}
