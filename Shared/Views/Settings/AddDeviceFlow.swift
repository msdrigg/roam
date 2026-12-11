import SwiftUI
#if !os(watchOS)
    import RoamAppleTV
#endif
#if !os(macOS)
import UIKit
#endif

struct AddDeviceFlow: View {
    @Environment(\.dismiss) private var dismiss
    @State private var ipAddress: String = ""
    @State private var globalError: String?
    @State private var ipAddressError: String?
    private let isConnecting: AsyncLock = AsyncLock()
    @State private var connectionStatus: ConnectionStatus = .idle
    @State private var selfIpGuess: String = "192.168.1.1"
    @State private var connectTask: Task<Void, Never>?
    @FocusState private var isIpAddressFocused: Bool
    #if !os(watchOS)
        @State private var appleTVPairing: AppleTVService?
        @State private var unpairedAppleTVs = UnpairedAppleTVList()
    #endif
    @State private var prefilledPrefix: String?

    enum ConnectionStatus {
        case idle
        case connecting
        case success
        case permissionFailed
        case failure(AddDeviceError)

        var isSuccess: Bool {
            switch self {
            case .success: return true
            default: return false
            }
        }
        var isIdle: Bool {
            switch self {
            case .idle: return true
            default: return false
            }
        }
        var isInvalidIp: Bool {
            switch self {
            case .failure(let error):
                if case .invalidIPAddress = error {
                    return true
                } else {
                    return false
                }
            default: return false
            }
        }
    }

    var deviceTypeName: String {
        #if os(macOS)
        String(localized: "Mac")
        #elseif os(visionOS)
        String(localized: "Vision Pro")
        #elseif os(watchOS)
        String(localized: "Apple Watch")
        #else
        if UIDevice.current.userInterfaceIdiom == .pad {
            String(localized: "iPad")
        } else {
            String(localized: "iPhone")
        }
        #endif
    }
    var ipHint: String {
        selfIpGuess.split(separator: ".").dropLast(1).joined(separator: ".") + ".*"
    }
    var runningInLocalDevMode: Bool {
        #if DEBUG
        true
        #else
        false
        #endif
    }

    var body: some View {
        if runningInPreview {
            bodyContent
                .preferredColorScheme(.dark)
                .preferredColorScheme(.dark)
        } else {
            bodyContent
                .preferredColorScheme(.dark)
                .preferredColorScheme(.dark)
                .task {
                    let localInterfaces = await allAddressedInterfaces()
                    #if os(watchOS)
                        // watchOS denies NWPathMonitor, so no interface ever
                        // gets a type and `isNormal` never matches there.
                        let watchAddress = localInterfaces.first {
                            $0.isIPv4 && !$0.isLoopback && $0.name.hasPrefix("en")
                        }?.address.addressString
                        if let watchAddress {
                            selfIpGuess = watchAddress
                            prefillSubnet(from: watchAddress)
                        }
                    #else
                        selfIpGuess = localInterfaces.filter({ localInterface in
                            localInterface.isNormal
                        }).first?.address.addressString ?? "192.168.1.1"
                    #endif
                }
        }
    }

    @ViewBuilder
    var bodyContent: some View {
        #if os(watchOS)
        watchBody
        #else
        formBody
        #endif
    }

    @ViewBuilder
    var formBody: some View {
        VStack(spacing: 0) {
            #if !os(watchOS)
            HStack(spacing: 0) {
                ZStack {
                    Circle()
                        .fill(Color.secondary.opacity(0.4))
                        .frame(width: 55, height: 55)

                    HStack(alignment: .center) {
                        Image(systemName: "tv.badge.wifi")
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(width: 35, height: 35)
                            .symbolEffect(.variableColor)
                            .offset(x: 4, y: 0)
                    }
                }
                .padding(.horizontal, 20)

                Spacer()

                Text("Add Device")
#if os(macOS)
                    .font(.title3.bold())
#else
                    .font(.title.bold())
#endif
                Spacer()

                #if os(visionOS) || os(macOS)
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.title3.weight(.semibold))
                }
                #if os(visionOS)
                .buttonBorderShape(.circle)
                #else
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                #endif
                .keyboardShortcut(.cancelAction)
                .accessibilityLabel(String(localized: "Cancel", comment: "Accessibility label for the close button on the Add Device sheet"))
                .padding(.trailing, 20)
                #else
                Spacer()
                    .frame(maxWidth: 95)
                #endif
            }
            .padding(.top, 30)
            #if os(visionOS)
            .padding(.bottom, 30)
            #endif
            #endif

            Form {
                #if !os(watchOS)
                    Section {
                        if unpairedAppleTVs.services.isEmpty {
                            HStack(spacing: 10) {
                                ProgressView()
                                    .controlSize(.small)
                                Text("Looking for devices…", comment: "Row in the Add Device sheet while Roam searches the network")
                                    .foregroundStyle(.secondary)
                            }
                        } else {
                            ForEach(unpairedAppleTVs.services) { service in
                                UnpairedAppleTVSettingsRow(service: service) { appleTVPairing = service }
                            }
                        }
                    } header: {
                        Text("Found on your network", comment: "Header in the Add Device sheet above devices Roam discovered by itself")
                    } footer: {
                        Text(
                            "Roku devices are added as soon as Roam finds them. An Apple TV shows here until you pair it.",
                            comment: "Footer in the Add Device sheet under the discovered devices"
                        )
                    }
                #endif
                Section {
                    TextField("IP Address", text: $ipAddress)
                        .disabled(connectionStatus.isSuccess)
#if !os(macOS) && !os(watchOS)
                        .keyboardType(.numbersAndPunctuation)
#endif
                        .focused($isIpAddressFocused)
                        .onChange(of: ipAddress) {
                            validateAndConnect()
                        }
                        .autocorrectionDisabled()
                } header: {
                    Text("Add by IP address", comment: "Header in the Add Device sheet above the field for typing a device's IP address")
                }
                Section {
                    if !connectionStatus.isIdle {
                        connectionStatusView(status: connectionStatus)
                            .transaction { transaction in
                                transaction.animation = nil
                            }
                    }
                    if connectionStatus.isIdle || connectionStatus.isInvalidIp {
                        Text("Find the IP address of your Roku by going to **Settings > Network > About** in your Roku device's Settings. Your Roku's IP address will look something like **\(ipHint)**")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                    }
                }
            }
            .onSubmit {
                submit()
            }
            .scrollContentBackground(.hidden)
            .formStyle(.grouped)
            .presentationBackground(.thickMaterial)
            .presentationDetents([.medium, .large])
        }
        .defaultFocus($isIpAddressFocused, true, priority: .userInitiated)
        #if !os(watchOS)
            .appleTVPairingSheet(item: $appleTVPairing, onPaired: { dismiss() })
            .task {
                await AppleTVCandidates.shared.browse()
            }
        #endif
    }

    @ViewBuilder
    private func connectionStatusView(status: ConnectionStatus) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 12) {
                Group {
                    switch status {
                    case .idle:
                        Circle()
                            .fill(Color.gray.opacity(0.3))
                            .frame(width: 10, height: 10)
                    case .connecting:
                        ProgressView()
                            .controlSize(.small)
                    case .success:
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundColor(.green)
                    case .failure, .permissionFailed:
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundColor(.red)
                    }
                }
                .frame(width: 20)

                switch status {
                case .idle:
                    Text("Waiting to connect")
                        .foregroundColor(.secondary)
                case .connecting:
                    Text("Connecting to device...")
                        .foregroundColor(.secondary)
                case .success:
                    Text("Added device successfully")
                        .foregroundColor(.green)
                        .fontWeight(.medium)
                case .failure:
                    Text("Failed to add device")
                        .foregroundColor(.red)
                        .fontWeight(.medium)
                case .permissionFailed:
                    Text("TV permission disabled")
                        .foregroundColor(.red)
                        .fontWeight(.medium)
                }

                Spacer()
                #if !os(watchOS)
                if case .success = status {
                    Button("Close", action: {dismiss()})
                        .foregroundStyle(.primary)
                }
                #endif
            }

            if case .permissionFailed = status {
                // swiftlint:disable:next line_length
                Text("You need to enable \"Control by mobile apps\" in your TV's settings. You can update this setting by going to **Settings > System > Advanced system settings > Control by mobile apps > Network access** and make sure it's set to 'Permissive' or 'Enabled'")
            }

            if case .failure(let error) = status {
                Text(error.errorDescription ?? "Connection failed")
                    .font(.callout)
                    .foregroundColor(.primary.opacity(0.8))

                if let suggestion = error.recoverySuggestion {
                    Text(suggestion)
                        .font(.callout)
                        .foregroundColor(.red.opacity(0.8))
                }

                if runningInLocalDevMode {
                    Button("Force add device", action: {
                        Task {
                            await forceAddDevice()
                        }
                    })
                    .disabled(ipAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    #if !os(watchOS)
                    .buttonStyle(.bordered)
                    #endif
                }
            }
        }

        if case .permissionFailed = status {
            Button("Try again", action: {
                Task {
                    await tryConnect()
                }
            }).foregroundStyle(.primary)
            #if !os(watchOS)
                .buttonStyle(.bordered)
            #endif
        }

#if os(watchOS)
        if case .success = status {
            Button("Close", action: {dismiss()})
                .foregroundStyle(Color.primary)
        }
#endif
    }

    #if os(watchOS)
    /// Laid out like the system passcode entry: the address and every key fit
    /// on one screen, because watchOS has no numeric keyboard and the full
    /// keyboard buried the digits and the dot.
    private var watchBody: some View {
        VStack(spacing: 4) {
            if connectionStatus.isSuccess {
                Spacer(minLength: 0)
                Image(systemName: "checkmark.circle.fill")
                    .font(.title)
                    .foregroundStyle(.green)
                Text("Added device successfully")
                    .font(.footnote)
                    .multilineTextAlignment(.center)
                Spacer(minLength: 0)
                Button(String(localized: "Done", comment: "Button to dismiss the add device screen")) {
                    dismiss()
                }
            } else {
                HStack(spacing: 4) {
                    watchStatusIcon
                    watchStatusCaption
                }
                ipKeypad
            }
        }
        .padding(.horizontal, 4)
        .ignoresSafeArea(edges: .bottom)
        .onChange(of: ipAddress) {
            validateAndConnect()
        }
        // The address being typed is the title, so the keypad gets the room a
        // separate address row would take.
        .navigationTitle(ipAddress.isEmpty ? String(localized: "IP Address") : ipAddress)
        .navigationBarTitleDisplayMode(.inline)
    }

    @ViewBuilder
    private var watchStatusIcon: some View {
        switch connectionStatus {
        case .connecting:
            ProgressView()
                .controlSize(.mini)
                .frame(width: 12, height: 12)
        case .success:
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
        case .failure, .permissionFailed:
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
        case .idle:
            EmptyView()
        }
    }

    /// One line, so the keypad keeps its room. The full explanation lives on
    /// the iPhone flow; here the caption only says what went wrong.
    @ViewBuilder
    private var watchStatusCaption: some View {
        Group {
            switch connectionStatus {
            case .connecting:
                Text("Connecting to device...")
            case .failure(let error):
                Text(error.errorDescription ?? String(localized: "Failed to add device"))
                    .foregroundStyle(.red)
            case .permissionFailed:
                Button {
                    Task { await tryConnect() }
                } label: {
                    Label("TV permission disabled", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.plain)
                .foregroundStyle(.red)
            case .idle, .success:
                Text(verbatim: ipHint)
            }
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .minimumScaleFactor(0.7)
    }

    private var ipKeypad: some View {
        let rows: [[String]] = [["1", "2", "3"], ["4", "5", "6"], ["7", "8", "9"], [".", "0", "⌫"]]
        return Grid(horizontalSpacing: 3, verticalSpacing: 3) {
            ForEach(rows, id: \.self) { row in
                GridRow {
                    ForEach(row, id: \.self) { key in
                        Button {
                            pressKey(key)
                        } label: {
                            Group {
                                if key == "⌫" {
                                    Image(systemName: "delete.left")
                                        .accessibilityLabel(String(localized: "Delete"))
                                } else {
                                    Text(key)
                                }
                            }
                            .font(.system(.body, design: .rounded).weight(.semibold))
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                        .buttonStyle(KeypadKeyStyle())
                    }
                }
            }
        }
    }

    private func pressKey(_ key: String) {
        switch key {
        case "⌫":
            if !ipAddress.isEmpty {
                ipAddress.removeLast()
            }
        case ".":
            let dots = ipAddress.filter { $0 == "." }.count
            guard !ipAddress.isEmpty, !ipAddress.hasSuffix("."), dots < 3 else { return }
            ipAddress.append(".")
        default:
            let octet = ipAddress.split(separator: ".", omittingEmptySubsequences: false).last ?? ""
            guard octet.count < 3 else { return }
            ipAddress.append(key)
        }
    }

    /// Starts the entry at the watch's own /24, so a typical address needs only
    /// its last digits.
    private func prefillSubnet(from address: String) {
        let parts = address.split(separator: ".")
        guard ipAddress.isEmpty, parts.count == 4 else { return }
        let prefix = parts.dropLast().joined(separator: ".") + "."
        prefilledPrefix = prefix
        ipAddress = prefix
    }
    #endif

    private func isValidIPAddress(_ string: String) -> Bool {
        let components = string.components(separatedBy: ".")
        guard components.count == 4 else { return false }

        for component in components {
            guard let num = Int(component), (0...255).contains(num) else { return false }
        }

        return true
    }

    private func validateAndConnect() {
        globalError = nil

        // The prefilled prefix is not an address yet; probing it would only
        // flash an "invalid IP" error before the user has typed anything.
        guard !ipAddress.isEmpty, ipAddress != prefilledPrefix, !ipAddress.hasSuffix(".") else {
            connectTask?.cancel()
            withAnimation {
                connectionStatus = .idle
            }
            return
        }

        if ipAddress.filter({ $0 == "." }).count >= 1 {
            connectTask?.cancel()
            connectTask = Task {
                await tryConnect()
            }
        }
    }

    private func tryConnect() async {
        try? await isConnecting.withLock {
            await MainActor.run {
                withAnimation {
                    connectionStatus = .connecting
                }
            }

            let isValidIp = await isValidIPAddress(ipAddress)

            do {
                let location = "http://\(await ipAddress):8060/"
                Log.connection.info("Connecting to \(location, privacy: .public)")

                let preConnectInfo: PreconnectionDeviceInfo
                do {
                    preConnectInfo = try await fetchPreconnectionInfo(location: location)
                } catch {
                    if isValidIp {
                        throw AddDeviceError.deviceNotFound
                    } else {
                        throw AddDeviceError.invalidIPAddress
                    }
                }
                do {
                    try await addDevice(preConnectInfo: preConnectInfo, location: location)
                    await MainActor.run {
                        withAnimation {
                            connectionStatus = .success
                        }
                    }
                } catch let error as LocalizedError {
                    Log.data.warning("Error adding the device: \(error, privacy: .public)")
                    throw AddDeviceError.saveDeviceError(error)
                }
            } catch let error as AddDeviceError {
                await MainActor.run {
                    withAnimation {
                        globalError = error.errorDescription
                        connectionStatus = .failure(error)
                    }
                }
            } catch let error as DataHandlerError {
                await MainActor.run {
                    withAnimation {
                        globalError = error.errorDescription
                        connectionStatus = .failure(.saveDeviceError(error))
                    }
                }
            } catch {
                let deviceError = AddDeviceError.unknown(error.localizedDescription)
                await MainActor.run {
                    withAnimation {
                        globalError = deviceError.errorDescription
                        connectionStatus = .failure(deviceError)
                    }
                }
            }
        }
    }

    private func addDevice(preConnectInfo: PreconnectionDeviceInfo, location: String) async throws {
        let dataHandler = RoamDataHandler.shared

        let device = try await dataHandler.addDevice(
            location: location,
            friendlyDeviceName: preConnectInfo.friendlyName,
            udn: preConnectInfo.udn,
            serial: preConnectInfo.serial,
            hidden: false
        )

        try await dataHandler.makePrimaryDevice(id: device)
    }

    private func forceAddDevice() async {
        connectTask?.cancel()

        let trimmedIPAddress = ipAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedIPAddress.isEmpty else {
            await MainActor.run {
                withAnimation {
                    let error = AddDeviceError.invalidIPAddress
                    globalError = error.errorDescription
                    connectionStatus = .failure(error)
                }
            }
            return
        }

        do {
            let dataHandler = RoamDataHandler.shared
            let deviceId = try await dataHandler.addDevice(
                location: "http://\(trimmedIPAddress):8060/",
                friendlyDeviceName: "Device \(trimmedIPAddress)",
                udn: UUID().uuidString,
                serial: UUID().uuidString,
                hidden: false
            )

            try await dataHandler.makePrimaryDevice(id: deviceId)

            await MainActor.run {
                withAnimation {
                    globalError = nil
                    connectionStatus = .success
                }
            }
        } catch let error as AddDeviceError {
            await MainActor.run {
                withAnimation {
                    globalError = error.errorDescription
                    connectionStatus = .failure(error)
                }
            }
        } catch let error as DataHandlerError {
            await MainActor.run {
                withAnimation {
                    globalError = error.errorDescription
                    connectionStatus = .failure(.saveDeviceError(error))
                }
            }
        } catch let error as LocalizedError {
            await MainActor.run {
                withAnimation {
                    globalError = error.errorDescription
                    connectionStatus = .failure(.saveDeviceError(error))
                }
            }
        } catch {
            let deviceError = AddDeviceError.unknown(error.localizedDescription)
            await MainActor.run {
                withAnimation {
                    globalError = deviceError.errorDescription
                    connectionStatus = .failure(deviceError)
                }
            }
        }
    }

    func submit() {
        globalError = nil
        ipAddressError = nil

        guard !ipAddress.isEmpty else {
            withAnimation {
                let error = AddDeviceError.invalidIPAddress
                ipAddressError = error.errorDescription
                connectionStatus = .failure(error)
            }
            return
        }

        connectTask?.cancel()
        connectTask = Task {
            await tryConnect()
        }
    }
}

enum AddDeviceError: Error {
    case invalidIPAddress
    case deviceNotFound
    case networkError
    case saveDeviceError(LocalizedError)
    case unknown(String)
}

extension AddDeviceError: LocalizedError {
    var errorDescription: String? {
        switch self {
        case .invalidIPAddress:
            return String(localized: "Invalid IP address format", comment: "Error for invalid IP address format")
        case .deviceNotFound:
            return String(localized: "Device not found at the specified IP address", comment: "Error when device not found")
        case .networkError:
            return String(localized: "No WiFi network connection", comment: "Network error with message")
        case .saveDeviceError(let error):
            return error.errorDescription ?? String(localized: "Failed to save device", comment: "Error when saving device fails")
        case .unknown(let message):
            return String(localized: "An unknown error occurred: \(message)", comment: "Unknown error with message")
        }
    }

    var recoverySuggestion: String? {
        switch self {
        case .invalidIPAddress:
            return String(localized: "Check the IP address you entered and try again", comment: "Recovery suggestion for invalid IP address")
        case .deviceNotFound:
            return String(
                localized: "Check the IP address you entered is correct, and ensure that your Apple device and the Roku device are connected to the same WiFi network",
                comment: "Recovery suggestion for device not found"
            )
        case .networkError:
            return String(localized: "Make sure you are connected to a WiFi network and try again", comment: "Recovery suggestion for network error")
        case .saveDeviceError(let error):
            return error.recoverySuggestion ?? String(localized: "Please try saving the device again", comment: "Recovery suggestion for save device error")
        case .unknown:
            return String(localized: "Try again later or contact support", comment: "Recovery suggestion for unknown error")
        }
    }
}
#Preview("Add Device") {
    Text("Hello world!")
        .sheet(isPresented: Binding(
            get: {true},
            set: { _ in }
        )) {
            AddDeviceFlow()
        }
        .preferredColorScheme(.dark)
}

#if os(watchOS)
private struct KeypadKeyStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(.white)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.white.opacity(configuration.isPressed ? 0.35 : 0.15))
            )
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}
#endif
