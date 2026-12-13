import Foundation
import OSLog
import SwiftUI

// MARK: - File-Based Data Structures
struct DeviceListData: Codable {
    var devices: [String]  // Array of device UDNs in order

    init(devices: [String] = []) {
        self.devices = devices
    }
}

// MARK: - Registration System
typealias RegistrationToken = UUID

enum ChangeOperation: Hashable {
    case updateAppIcon(deviceId: String, appId: String)
    case updateDeviceList
    case updateHiddenDeviceList
    case updatePrimaryDevice
    case updatePrimaryApps
    case updateDevice(deviceId: String)
    case updateDeviceApps(deviceId: String)
    case updateMessages
}

struct RegistrationListenerRef {
    weak var listener: (any RegistrationListener)?
}

@MainActor
protocol RegistrationListener: AnyObject, Sendable {
    func appIconUpdated(for deviceId: String, appId: String, iconDataHash: String)
    func deviceDetailUpdated(for deviceId: String, device: Device?)
    func deviceListUpdated(devices: [String])
    func hiddenDeviceListUpdated(devices: [String])
    func primaryDeviceUpdated(device: Device?)
    func primaryAppsUpdated(apps: [AppLink]?)
    func deviceAppsUpdated(for deviceId: String, apps: [AppLink])
    func messagesUpdated(messages: [Message], unreadCount: Int)
}

@MainActor
extension RegistrationListener {
    func messagesUpdated(messages: [Message], unreadCount: Int) {}
}

// MARK: - Main Data Handler
actor RoamDataHandler {
    private static let pendingMessageRetryDelay: TimeInterval = 30
    /// Ceiling for the exponential backoff on a message that keeps failing.
    private static let pendingMessageMaxRetryDelay: TimeInterval = 30 * 60
    private static let discordNonceMaxLength = 25
    private static let persistentDatabaseRetryDelay: UInt64 = 30_000_000_000

    #if DEBUG
        private static let debugDatabaseStartupOpenCountKey = "debugDatabaseStartupOpenCount"

        private struct DebugStartupDatabaseFault {
            enum Stage {
                case persistent
                case volatile

                var logName: String {
                    switch self {
                    case .persistent:
                        return "persistent"
                    case .volatile:
                        return "volatile"
                    }
                }
            }

            let stage: Stage
            let error: DataHandlerError
        }
    #endif

    private var database: RoamDatabase
    private let persistentDatabaseURL: URL?
    private let persistentLockURL: URL?
    private let legacyRootPath: String?
    private var shouldRetryPersistentOpen: Bool
    private var persistentRetryTask: Task<Void, Never>?
    private var initializationTask: Task<Void, Never>?
    private var updateListeners: [RegistrationToken: RegistrationListenerRef] = [:]
    private var updateRegistrations: [ChangeOperation: Set<RegistrationToken>] = [:]

    // Cache storage
    private var cachedDeviceData: [String: Device] = [:]
    private var cachedDeviceApps: [String: [AppLink]] = [:]
    // A refresh works on copies of the device and its apps across many awaits
    // and writes them back whole, so two overlapping refreshes of one device
    // overwrite each other's results.
    private var refreshingDeviceIds: Set<String> = []
    private var cachedDeviceList: [String]?
    private var cachedHiddenDeviceList: [String]?
    private var cachedPrimaryDevice: Device?
    private var cachedPrimaryApps: [AppLink]?
    private var cachedMessages: [Message]?
    private var cachedUnreadMessageCount: Int?
    private var cachedHasMoreHistory: Bool = false
    private var downloadedScrollbackAttachments: [String: Message.SentAttachment] = [:]
    private var activeAttachmentDownloads: [String: Task<Message.SentAttachment, Error>] = [:]
    /// Nonces whose send is currently on the wire.
    ///
    /// This replaced a single process-wide "a send is running" flag. That flag
    /// made the whole outbox serial, so one message holding the socket - a
    /// megabyte of diagnostics on a bad link takes minutes - stopped every
    /// other message from even being handed to URLSession. Claiming individual
    /// nonces keeps the guarantee that actually matters, which is that a
    /// message is posted at most once, and drops the one that did the damage.
    private var sendingNonces: Set<String> = []

    @MainActor
    private static let _shared: RoamDataHandler = getForShared()

    @MainActor
    static func sharedChecked() throws -> RoamDataHandler {
        return _shared
    }

    @MainActor
    static var shared: RoamDataHandler {
        return _shared
    }

    private init(
        database: RoamDatabase,
        persistentDatabaseURL: URL?,
        persistentLockURL: URL?,
        legacyRootPath: String?,
        shouldRetryPersistentOpen: Bool = false
    ) {
        self.database = database
        self.persistentDatabaseURL = persistentDatabaseURL
        self.persistentLockURL = persistentLockURL
        self.legacyRootPath = legacyRootPath
        self.shouldRetryPersistentOpen = shouldRetryPersistentOpen
        self.database.onExternalChange = { [weak self] in
            Task {
                await self?.handleExternalDatabaseChange()
            }
        }
    }

    deinit {
        persistentRetryTask?.cancel()
    }

    @MainActor
    private static func getForShared() -> Self {
        #if DEBUG
            if runningInPreview {
                guard let database = try? RoamDatabase.openVolatile() else {
                    fatalError("Cannot open isolated preview database")
                }
                return self.init(database: database, persistentDatabaseURL: nil,
                                 persistentLockURL: nil, legacyRootPath: nil)
            }
        #endif
        #if DEBUG && os(macOS)
            // A Debug build on a developer Mac can reach the real app group
            // database, and loading test data clears it first.
            if usingTestingData() || loadTestingData(), let database = try? RoamDatabase.openVolatile() {
                return self.init(
                    database: database,
                    persistentDatabaseURL: nil,
                    persistentLockURL: nil,
                    legacyRootPath: nil)
            }
        #endif
        let containerURL = roamAppGroupContainerURL()
        guard let containerURL else {
            Log.backend.error("Failed to get app group container URL")
            return makeVolatileShared(
                persistentDatabaseURL: nil,
                persistentLockURL: nil,
                legacyRootPath: nil,
                error: .noContainerURL)
        }
        print("Getting container url \(containerURL)")
        let rootPath = containerURL.appendingPathComponent("rootData").path(percentEncoded: false)
        let databaseURL = containerURL.appendingPathComponent("Roam.sqlite")
        let lockURL = containerURL.appendingPathComponent(".Roam.sqlite.lock")
        #if DEBUG
            let debugStartupFault = debugStartupDatabaseFaultIfNeeded()
        #endif
        do {
            #if DEBUG
                if let debugStartupFault {
                    Log.backend.warning(
                        "DEBUG injecting \(debugStartupFault.stage.logName, privacy: .public) database startup fault: \(debugStartupFault.error.localizedDescription, privacy: .public)"
                    )
                    throw debugStartupFault.error
                }
            #endif
            let database = try RoamDatabase(
                databaseURL: databaseURL, lockURL: lockURL, legacyRootPath: rootPath)
            return self.init(
                database: database,
                persistentDatabaseURL: databaseURL,
                persistentLockURL: lockURL,
                legacyRootPath: rootPath)
        } catch {
            let dataError = DataHandlerError.from(error: error)
            Log.backend.error("Failed to open Roam database: \(dataError, privacy: .public)")
            #if DEBUG
                if debugStartupFault?.stage == .volatile {
                    return makeVolatileShared(
                        persistentDatabaseURL: databaseURL,
                        persistentLockURL: lockURL,
                        legacyRootPath: rootPath,
                        error: dataError,
                        debugVolatileStartupError: debugStartupFault?.error)
                }
            #endif
            return makeVolatileShared(
                persistentDatabaseURL: databaseURL,
                persistentLockURL: lockURL,
                legacyRootPath: rootPath,
                error: dataError)
        }
    }

    @MainActor
    private static func makeVolatileShared(
        persistentDatabaseURL: URL?,
        persistentLockURL: URL?,
        legacyRootPath: String?,
        error: DataHandlerError,
        debugVolatileStartupError: DataHandlerError? = nil
    ) -> Self {
        do {
            #if DEBUG
                if let debugVolatileStartupError {
                    Log.backend.warning(
                        "DEBUG injecting volatile database startup fault: \(debugVolatileStartupError.localizedDescription, privacy: .public)"
                    )
                    throw debugVolatileStartupError
                }
            #endif
            let database = try RoamDatabase.openVolatile()
            let issue = DatabaseStatusIssue(error: error, isVolatile: true, operation: .open)
            DatabaseStatusMonitor.shared.setIssue(issue)
            return self.init(
                database: database,
                persistentDatabaseURL: persistentDatabaseURL,
                persistentLockURL: persistentLockURL,
                legacyRootPath: legacyRootPath,
                shouldRetryPersistentOpen: issue.isRetryable)
        } catch {
            let dataError = DataHandlerError.from(error: error)
            Log.backend.error(
                "Failed to open volatile Roam database; falling back to bare in-memory store: \(dataError, privacy: .public)"
            )
            DatabaseStatusMonitor.shared.setIssue(
                DatabaseStatusIssue(
                    error: dataError,
                    isVolatile: false,
                    operation: .open))
            do {
                let database = try RoamDatabase.openVolatile()
                return self.init(
                    database: database,
                    persistentDatabaseURL: persistentDatabaseURL,
                    persistentLockURL: persistentLockURL,
                    legacyRootPath: legacyRootPath,
                    shouldRetryPersistentOpen: false)
            } catch {
                loggedFatalError("Failed to open even a fallback in-memory Roam database: \(error)")
            }
        }
    }

    #if DEBUG
        private static func debugStartupDatabaseFaultIfNeeded() -> DebugStartupDatabaseFault? {
            // Don't inject random startup faults under UI/screenshot tests - they
            // launch the app multiple times per run and depend on a healthy DB to
            // load test data and render the screens being captured.
            let testFlags: Set<String> = [
                "-ScreenshotTesting",
                "-DataLoadTestingData",
                "-DataTesting",
            ]
            if ProcessInfo.processInfo.arguments.contains(where: { testFlags.contains($0) }) {
                return nil
            }

            let defaults = UserDefaults.standard
            let openCount = defaults.integer(forKey: debugDatabaseStartupOpenCountKey) + 1
            defaults.set(openCount, forKey: debugDatabaseStartupOpenCountKey)

            guard openCount % 20 == 0 else {
                return nil
            }

            let errors: [DataHandlerError] = [
                .noSpaceOnDisk,
                .databaseLocked,
                .databaseReadOnly,
                .databasePermissionDenied,
                .databaseCorrupt,
                .unknown,
            ]
            return DebugStartupDatabaseFault(
                stage: Bool.random() ? .persistent : .volatile,
                error: errors.randomElement() ?? .unknown
            )
        }
    #endif

    private func configureDatabaseCallbacks() {
        database.onExternalChange = { [weak self] in
            Task {
                await self?.handleExternalDatabaseChange()
            }
        }
    }

    private func startPersistentRetryLoopIfNeeded() {
        guard !database.isPersistent,
            persistentDatabaseURL != nil,
            persistentRetryTask == nil,
            shouldRetryPersistentOpen
        else {
            return
        }

        persistentRetryTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(nanoseconds: Self.persistentDatabaseRetryDelay)
                } catch {
                    return
                }
                await self?.retryOpeningPersistentDatabase()
            }
        }
    }

    func retryOpeningPersistentDatabase() async {
        guard shouldRetryPersistentOpen else {
            persistentRetryTask?.cancel()
            persistentRetryTask = nil
            return
        }

        guard !database.isPersistent,
            let persistentDatabaseURL,
            let persistentLockURL
        else {
            persistentRetryTask?.cancel()
            persistentRetryTask = nil
            return
        }

        let volatileSnapshot = database.exportSnapshot()
        // Hoisted out of the closure below so it captures only local values
        // rather than this actor's isolated state.
        let rootPath = legacyRootPath

        do {
            // Opening runs the migrations and the merge writes every table, all
            // under the shared container's file lock. Being suspended underneath
            // that gets the app killed with 0xdead10cc, same as a normal write.
            let persistentDatabase = try await DatabaseWriteSuspensionGuard.protectingFromSuspension {
                let opened = try RoamDatabase(
                    databaseURL: persistentDatabaseURL,
                    lockURL: persistentLockURL,
                    legacyRootPath: rootPath)
                try opened.mergeVolatileSnapshot(volatileSnapshot)
                return opened
            }

            // This method is now re-entrant across the await above (the retry
            // timer and the connectivity banner can both call it). If another
            // call already installed a persistent database, drop ours - the
            // merge landed in the same file either way.
            guard !database.isPersistent else {
                Log.backend.notice("Discarding duplicate persistent database open")
                return
            }

            database = persistentDatabase
            configureDatabaseCallbacks()
            handleExternalDatabaseChange()
            persistentRetryTask?.cancel()
            persistentRetryTask = nil
            shouldRetryPersistentOpen = false
            Task { @MainActor in
                DatabaseStatusMonitor.shared.clearIssue()
            }
            Log.backend.notice("Reopened persistent Roam database")
        } catch {
            let dataError = DataHandlerError.from(error: error)
            Task { @MainActor in
                DatabaseStatusMonitor.shared.setIssue(
                    DatabaseStatusIssue(
                        error: dataError,
                        isVolatile: true,
                        operation: .open))
            }
            shouldRetryPersistentOpen =
                DatabaseStatusIssue(
                    error: dataError,
                    isVolatile: true,
                    operation: .open
                ).isRetryable
            Log.backend.warning(
                "Persistent Roam database retry failed: \(dataError, privacy: .public)")
        }
    }

    // MARK: - Sorting
    //
    // `cachedDeviceList` (and the list on disk) is always the user's own
    // arrangement. The chosen sort is applied on the way out - in
    // `requestDeviceList` and in `notifyDeviceListUpdated` - so every surface
    // gets the same order without each one having to load device records and
    // sort them itself, and so switching sorts never rewrites stored state.

    private func deviceRecord(id: String) -> Device? {
        cachedDeviceData[id] ?? database.device(id: id)
    }

    private func displayOrdered(_ ids: [String]) -> [String] {
        let order = DeviceSortOrder.current
        guard order != .manual else { return ids }

        // Collected up front: the comparator runs O(n log n) times and
        // `deviceRecord` can reach past the cache into the database.
        var records: [String: Device] = [:]
        for id in ids {
            records[id] = deviceRecord(id: id)
        }
        return order.apply(to: ids) { records[$0] }
    }

    /// Persists a new sort order and republishes the device list under it.
    func setDeviceSortOrder(_ order: DeviceSortOrder) {
        DeviceSortOrder.store(order)
        notifyDeviceListUpdated(devices: cachedDeviceList ?? (try? loadDeviceListFromDisk()) ?? [])
    }

    // MARK: - Request Functions
    func requestDeviceList() -> [String] {
        if let cachedDeviceList { return displayOrdered(cachedDeviceList) }

        do {
            let devices = try loadDeviceListFromDisk()
            cachedDeviceList = devices
            notifyDeviceListUpdated(devices: devices)
            return displayOrdered(devices)
        } catch {
            Log.data.error("Error loading device list: \(error, privacy: .public)")
            cachedDeviceList = []
            notifyDeviceListUpdated(devices: [])
            return []
        }
    }

    func requestHiddenDeviceList() -> [String] {
        if let cachedHiddenDeviceList { return cachedHiddenDeviceList }

        do {
            let devices = try loadHiddenDeviceListFromDisk()
            cachedHiddenDeviceList = devices
            notifyHiddenDeviceListUpdated(devices: devices)
            return devices
        } catch {
            Log.data.error("Error loading hidden device list: \(error, privacy: .public)")
            cachedHiddenDeviceList = []
            notifyHiddenDeviceListUpdated(devices: [])
            return []
        }
    }

    func requestDevice(id: String) -> Device? {
        if let d = cachedDeviceData[id] { return d }

        do {
            let device = try loadDeviceFromDisk(id: id)
            cachedDeviceData[id] = device
            notifyDeviceUpdated(deviceId: id, device: device)
            return device
        } catch {
            Log.data.error(
                "Error loading device \(id, privacy: .public): \(error, privacy: .public)")
            notifyDeviceUpdated(deviceId: id, device: nil)
            return nil
        }
    }

    func requestDeviceApps(deviceId: String) -> [AppLink] {
        if let a = cachedDeviceApps[deviceId] { return a }

        do {
            let apps = try loadDeviceAppsFromDisk(deviceId: deviceId)
            cachedDeviceApps[deviceId] = apps
            notifyDeviceAppsUpdated(deviceId: deviceId, apps: apps)
            return apps
        } catch {
            Log.data.error(
                "Error loading device apps \(deviceId, privacy: .public): \(error, privacy: .public)"
            )
            cachedDeviceApps[deviceId] = []
            notifyDeviceAppsUpdated(deviceId: deviceId, apps: [])
            return []
        }
    }

    private func requestDeviceAppIcon(deviceId: String, appId: String) {
        let apps = requestDeviceApps(deviceId: deviceId)
        guard let iconHash = apps.first(where: { $0.id == appId })?.iconHash else {
            return
        }
        notifyAppIconUpdated(deviceId: deviceId, appId: appId, iconDataHash: iconHash)
    }

    func requestPrimaryDevice() -> Device? {
        if let cachedPrimaryDevice { return cachedPrimaryDevice }

        do {
            let device = try loadPrimaryDeviceFromDisk()
            cachedPrimaryDevice = device
            if let device = device {
                cachedDeviceData[device.id] = device
            }
            notifyPrimaryDeviceUpdated(device: device)
            return device
        } catch {
            Log.data.error("Error loading primary device: \(error, privacy: .public)")
            notifyPrimaryDeviceUpdated(device: nil)
            return nil
        }
    }

    /// The primary device when this process can control it, else the most
    /// recently used one it can. Widgets and the watch skip Apple TVs.
    func requestControllablePrimaryDevice() -> Device? {
        if let primary = requestPrimaryDevice(), Device.controllableInThisProcess(primary) {
            return primary
        }
        let candidates = requestDeviceList().filter { id in
            deviceRecord(id: id).map(Device.controllableInThisProcess) ?? false
        }
        guard let id = mostRecentlySelected(among: candidates) ?? candidates.first else { return nil }
        return deviceRecord(id: id)
    }

    private func requestPrimaryApps() -> [AppLink] {
        if let cachedPrimaryApps { return cachedPrimaryApps }

        do {
            let apps = try loadPrimaryAppsFromDisk()
            cachedPrimaryApps = apps
            notifyPrimaryAppsUpdated(apps: apps)
            return apps ?? []
        } catch {
            Log.data.error("Error loading primary apps: \(error, privacy: .public)")
            cachedPrimaryApps = []
            notifyPrimaryAppsUpdated(apps: [])
            return []
        }
    }

    func requestMessages() -> [Message] {
        if let cachedMessages { return cachedMessages }

        let messages = database.messages()
        cachedMessages = messages
        cachedUnreadMessageCount = database.unreadMessageCount()
        notifyMessagesUpdated(messages: messages, unreadCount: cachedUnreadMessageCount ?? 0)
        return messages
    }

    func requestUnreadMessageCount() -> Int {
        if let cachedUnreadMessageCount { return cachedUnreadMessageCount }

        let unreadCount = database.unreadMessageCount()
        cachedUnreadMessageCount = unreadCount
        return unreadCount
    }

    func requestAllDevices(_ deviceIds: [String]) async -> [Device] {
        var devices: [Device] = []

        for deviceId in deviceIds {
            // Check cache first
            if let cachedDevice = cachedDeviceData[deviceId] {
                devices.append(cachedDevice)
                continue
            }

            do {
                if let device = try loadDeviceFromDisk(id: deviceId) {
                    cachedDeviceData[deviceId] = device

                    self.notifyDeviceUpdated(deviceId: deviceId, device: device)

                    devices.append(device)
                }
            } catch {
                Log.data.error(
                    "Failed to load device \(deviceId, privacy: .public): \(error, privacy: .public)"
                )
            }
        }

        return devices
    }

    // MARK: - Public Data Loader Factory Functions
    @MainActor
    func deviceListLoader() -> DeviceListLoader {
        let loader = DeviceListLoader(dataHandler: self)
        Task {
            await self.requestDeviceList()
        }
        return loader
    }

    @MainActor
    func hiddenDeviceListLoader() -> HiddenDeviceListLoader {
        let loader = HiddenDeviceListLoader(dataHandler: self)
        Task {
            await self.requestHiddenDeviceList()
        }
        return loader
    }

    @MainActor
    func deviceLoader(id: String) -> DeviceLoader {
        let loader = DeviceLoader(deviceId: id, dataHandler: self)
        Task {
            await self.requestDevice(id: id)
        }
        return loader
    }

    @MainActor
    func deviceAppsLoader(deviceId: String) -> DeviceAppsLoader {
        let loader = DeviceAppsLoader(deviceId: deviceId, dataHandler: self)
        Task {
            await self.requestDeviceApps(deviceId: deviceId)
        }
        return loader
    }

    @MainActor
    func deviceAppIconLoader(deviceId: String, appId: String) -> DeviceAppIconLoader {
        let loader = DeviceAppIconLoader(deviceId: deviceId, appId: appId, dataHandler: self)
        Task {
            await self.requestDeviceAppIcon(deviceId: deviceId, appId: appId)
        }
        return loader
    }

    @MainActor
    func primaryDeviceLoader() -> PrimaryDeviceLoader {
        let loader = PrimaryDeviceLoader(dataHandler: self)
        Task {
            await self.requestPrimaryDevice()
        }
        return loader
    }

    // MARK: - Public Update Functions
    func addDevice(
        location: String, friendlyDeviceName: String, udn: String, serial: String?,
        hidden: Bool = false
    ) async throws -> String {
        let device = Device(
            name: friendlyDeviceName,
            location: location,
            udn: udn,
            serial: serial,
            hiddenAt: hidden ? Date.now : nil,
        )

        try await saveDeviceToDisk(device)
        cachedDeviceData[device.id] = device

        // Update lists
        try await updateDeviceListsAfterSave(device)

        self.notifyDeviceUpdated(deviceId: device.id, device: device)

        return device.id
    }

    func setDeviceHidden(id: String, hidden: Bool) async throws {
        guard var device = try cachedDeviceData[id] ?? loadDeviceFromDisk(id: id) else {
            throw DataHandlerError.deviceNotFound
        }

        device.hiddenAt = hidden ? Date.now : nil

        try await saveDeviceToDisk(device)
        cachedDeviceData[id] = device

        try await updateDeviceListsAfterSave(device)

        self.notifyDeviceUpdated(deviceId: id, device: device)
    }

    func updateDeviceLocation(id: String, location: String) async throws {
        guard var device = try cachedDeviceData[id] ?? loadDeviceFromDisk(id: id) else {
            throw DataHandlerError.deviceNotFound
        }

        device.location = location

        try await saveDeviceToDisk(device)
        cachedDeviceData[id] = device

        self.notifyDeviceUpdated(deviceId: id, device: device)
    }

    /// Writes only when `name` is not already the device's newest network.
    func recordSeenNetwork(id: String, name: String) async throws {
        guard var device = try cachedDeviceData[id] ?? loadDeviceFromDisk(id: id) else {
            throw DataHandlerError.deviceNotFound
        }
        guard device.recordSeenNetwork(name) else { return }

        try await saveDeviceToDisk(device)
        cachedDeviceData[id] = device

        self.notifyDeviceUpdated(deviceId: id, device: device)
    }

    func updateDeviceName(id: String, name: String) async throws {
        guard var device = try cachedDeviceData[id] ?? loadDeviceFromDisk(id: id) else {
            throw DataHandlerError.deviceNotFound
        }

        device.name = name

        try await saveDeviceToDisk(device)
        cachedDeviceData[id] = device

        self.notifyDeviceUpdated(deviceId: id, device: device)
    }

    func setSelectedApp(deviceId: String, appId: String) throws {
        Log.data.info(
            "App selected \(appId, privacy: .public) for device \(deviceId, privacy: .public)")
    }

    func deleteDevice(id: String) async throws {
        guard let device = try cachedDeviceData[id] ?? loadDeviceFromDisk(id: id) else {
            throw DataHandlerError.deviceNotFound
        }

        if device.id == self.requestPrimaryDevice()?.id {
            // The device is still in the list at this point, so it has to be
            // excluded explicitly or deleting the primary device just reselects it.
            let remaining = self.requestDeviceList().filter { $0 != id }
            if let newDeviceId = self.mostRecentlySelected(among: remaining) ?? remaining.first {
                try await self.makePrimaryDevice(id: newDeviceId)
            }
        }

        try await deleteDeviceOnDisk(id)
        cachedDeviceData[id] = nil  // Remove from cache since it's deleted
        #if !WIDGET && !os(watchOS)
            if device.isAppleTV {
                AppleTVCredentialStore.delete(deviceID: id)
            }
        #endif

        // Deleting the primary device with nothing left to promote clears the
        // stored primary, which no other path republishes.
        if cachedPrimaryDevice?.id == id {
            cachedPrimaryDevice = database.primaryDevice()
            cachedPrimaryApps = database.primaryApps()
            notifyPrimaryDeviceUpdated(device: cachedPrimaryDevice)
            notifyPrimaryAppsUpdated(apps: cachedPrimaryApps)
        }

        try await updateDeviceListsAfterDelete(udn: id)

        #if os(watchOS)
        WatchDeletedDevices.remember(id)
        #endif
        self.notifyDeviceUpdated(deviceId: id, device: nil)
    }

    func setDeviceApps(deviceId: String, apps: [AppLink]) async throws {
        try await saveDeviceAppsToDisk(deviceId: deviceId, apps: apps)
        publishDeviceApps(deviceId: deviceId, apps: apps)
    }

    /// Points apps at icons another device sent, for each icon whose file is
    /// already on disk. `icons` maps app id to icon hash.
    func adoptAppIcons(deviceId: String, icons: [String: String]) async {
        var apps = requestDeviceApps(deviceId: deviceId)
        var adopted: [(appId: String, hash: String)] = []
        for index in apps.indices {
            guard let hash = icons[apps[index].id], apps[index].iconHash != hash,
                iconFileExists(hash: hash)
            else { continue }
            apps[index].iconHash = hash
            apps[index].iconFetchFailed = false
            apps[index].lastSyncAt = .now
            adopted.append((apps[index].id, hash))
        }
        guard !adopted.isEmpty else { return }
        do {
            try await setDeviceApps(deviceId: deviceId, apps: apps)
        } catch {
            Log.data.error("Failed to save adopted icons for \(deviceId, privacy: .public): \(error, privacy: .public)")
            publishDeviceApps(deviceId: deviceId, apps: apps)
        }
        for (appId, hash) in adopted {
            notifyAppIconUpdated(deviceId: deviceId, appId: appId, iconDataHash: hash)
        }
        Log.data.notice("Adopted \(adopted.count, privacy: .public) app icons for \(deviceId, privacy: .public)")
    }

    private func publishDeviceApps(deviceId: String, apps: [AppLink]) {
        cachedDeviceApps[deviceId] = apps

        // Update primary apps cache if this is primary device
        if cachedPrimaryDevice?.id == deviceId {
            cachedPrimaryApps = apps
            self.notifyPrimaryAppsUpdated(apps: apps)
        }

        self.notifyDeviceAppsUpdated(deviceId: deviceId, apps: apps)
    }

    func setDeviceDetails(device: Device) async throws {
        try await saveDeviceToDisk(device)
        cachedDeviceData[device.id] = device

        try await updateDeviceListsAfterSave(device)

        // Update primary device cache if this is primary device
        if cachedPrimaryDevice?.id == device.id {
            cachedPrimaryDevice = device
            self.notifyPrimaryDeviceUpdated(device: device)
        }

        self.notifyDeviceUpdated(deviceId: device.id, device: device)
    }

    func markMessagesViewed() async throws {
        try await database.markMessagesViewed()
        refreshMessageCache()
    }

    func hasMoreMessageHistory() -> Bool {
        if cachedHasMoreHistory {
            return true
        }
        return database.messages().count(where: { $0.fetchedBackend })
            >= RoamDatabase.recentMessageCacheLimit
    }

    func cachedDownloadedAttachment(messageId: String, attachmentId: String) -> Message.SentAttachment? {
        let key = "\(messageId)/\(attachmentId)"
        if let cached = downloadedScrollbackAttachments[key], cached.isDownloadedLocally {
            return cached
        }
        if let stored = database.messages().first(where: { $0.id == messageId })?
            .sentAttachments.first(where: { $0.id == attachmentId }),
            stored.isDownloadedLocally
        {
            return stored
        }
        return nil
    }

    private func pruneCachedMessagesIfNeeded() async throws -> Bool {
        let result = try await database.pruneOldFetchedMessages(
            keepLatest: RoamDatabase.recentMessageCacheLimit)
        guard !result.prunedMessageIDs.isEmpty else {
            return false
        }
        cachedHasMoreHistory = true
        let activeScrollbackHashes = Set(downloadedScrollbackAttachments.values.map(\.dataHash))
        deleteAttachmentDirectories(
            forHashes: result.unreferencedAttachmentHashes.subtracting(activeScrollbackHashes)
        )
        return true
    }

    #if !WIDGET
        @discardableResult
        func refreshMessages(viewed: Bool) async -> Int {
            let existingMessages = requestMessages()
            let existingById = Dictionary(uniqueKeysWithValues: existingMessages.map { ($0.id, $0) })
            let latestMessageId = existingMessages.last { $0.fetchedBackend }?.id

            do {
                let updates = try await getMessagingUpdates(
                    after: latestMessageId,
                    before: nil,
                    limit: nil,
                    includeAttachmentData: false
                )
                if let lastSupportTyping = updates.presence.lastSupportTyping {
                    UserDefaults.standard.set(
                        lastSupportTyping.timeIntervalSince1970,
                        forKey: UserDefaultKeys.lastSupportTypingTime)
                }
                if updates.developerUnlocked == true {
                    await MainActor.run {
                        _ = TipStore.shared.redeemDeveloperUnlock()
                    }
                }
                await AutomatedLogUploader.shared.apply(
                    enabled: updates.logCollectionEnabled == true)
                if latestMessageId == nil {
                    if let hasMore = updates.hasMore {
                        cachedHasMoreHistory = hasMore
                    }
                } else if updates.hasMore == true {
                    cachedHasMoreHistory = true
                }

                var messagesToSave: [Message] = []
                var pendingMessagesToDelete: [String] = []
                for response in updates.messages {
                    var message = Message(response)
                    if viewed {
                        message.viewed = true
                    }
                    if let existing = existingById[message.id] {
                        message.sentAttachments = mergeDownloadedAttachments(
                            incoming: message.sentAttachments,
                            existing: existing.sentAttachments
                        )
                    }
                    messagesToSave.append(message)

                    if let nonce = message.nonce,
                        let pendingMessage = database.pendingMessage(nonce: nonce)
                    {
                        pendingMessagesToDelete.append(pendingMessage.id)
                    }
                }

                if !messagesToSave.isEmpty {
                    try await database.saveMessages(messagesToSave)
                }
                for messageId in pendingMessagesToDelete {
                    try await database.deleteMessage(id: messageId)
                }
                let didPrune = try await pruneCachedMessagesIfNeeded()
                if !messagesToSave.isEmpty || !pendingMessagesToDelete.isEmpty || didPrune {
                    refreshMessageCache()
                }

                let sentPendingCount = await sendPendingMessages(reason: "refreshMessages")
                return messagesToSave.count + sentPendingCount
            } catch {
                Log.backend.warning("Error refreshing messages: \(error, privacy: .public)")
                await sendPendingMessages(reason: "refreshMessages after refresh failure")
                return 0
            }
        }

        /// Fetches older messages strictly before `before` for in-memory
        /// scrollback without persisting them into SQLite.
        func loadOlderMessages(
            before: String,
            limit: Int = 30
        ) async throws -> (messages: [Message], hasMore: Bool, oldestId: String?) {
            let response = try await getMessageHistory(before: before, limit: limit)
            if response.developerUnlocked == true {
                await MainActor.run {
                    _ = TipStore.shared.redeemDeveloperUnlock()
                }
            }
            await AutomatedLogUploader.shared.apply(
                enabled: response.logCollectionEnabled == true)

            let existingById = Dictionary(
                uniqueKeysWithValues: database.messages().map { ($0.id, $0) })

            let converted: [Message] = response.messages.map { item in
                var message = Message(item)
                message.viewed = true
                message.fetchedBackend = true
                if let existing = existingById[message.id] {
                    message.sentAttachments = mergeDownloadedAttachments(
                        incoming: message.sentAttachments,
                        existing: existing.sentAttachments
                    )
                }
                message.sentAttachments = message.sentAttachments.map { attachment in
                    if attachment.isDownloadedLocally {
                        return attachment
                    }
                    let key = "\(message.id)/\(attachment.id)"
                    if let cached = downloadedScrollbackAttachments[key], cached.isDownloadedLocally {
                        return cached
                    }
                    return attachment
                }
                return message
            }

            let hasMore: Bool
            if let serverHasMore = response.hasMore {
                hasMore = serverHasMore && !converted.isEmpty
            } else if let beforeSnowflake = UInt64(before) {
                let anyOlder = converted.contains { message in
                    guard let snowflake = UInt64(message.id) else { return false }
                    return snowflake < beforeSnowflake
                }
                hasMore = anyOlder && converted.count >= limit
            } else {
                hasMore = converted.count >= limit
            }

            let oldestId =
                response.oldestId
                ?? converted.compactMap { UInt64($0.id) }.min().map(String.init)
                ?? converted.first?.id

            return (messages: converted, hasMore: hasMore, oldestId: oldestId)
        }

        func ensureAttachmentDownloaded(
            messageId: String,
            attachment: Message.SentAttachment
        ) async throws -> Message.SentAttachment {
            if attachment.isDownloadedLocally {
                return attachment
            }
            if let cached = cachedDownloadedAttachment(
                messageId: messageId, attachmentId: attachment.id)
            {
                return cached
            }

            let key = "\(messageId)/\(attachment.id)"
            if let inFlight = activeAttachmentDownloads[key] {
                return try await inFlight.value
            }

            let task = Task<Message.SentAttachment, Error> {
                let data = try await downloadMessageAttachment(
                    messageId: messageId,
                    attachmentId: attachment.id
                )
                let hash = fastHashData(data: data)
                try storeAttachmentToDisk(
                    attachmentData: data,
                    hash: hash,
                    filename: attachment.filename
                )
                return Message.SentAttachment(
                    id: attachment.id,
                    dataHash: hash,
                    dataSize: Int64(data.count),
                    filename: attachment.filename,
                    mimetype: attachment.mimetype
                )
            }
            activeAttachmentDownloads[key] = task
            defer { activeAttachmentDownloads.removeValue(forKey: key) }

            let downloaded = try await task.value
            downloadedScrollbackAttachments[key] = downloaded

            if var storedMessage = database.messages().first(where: { $0.id == messageId }) {
                var updatedAttachments = storedMessage.sentAttachments
                if let index = updatedAttachments.firstIndex(where: { $0.id == attachment.id }) {
                    updatedAttachments[index] = downloaded
                    storedMessage.sentAttachments = updatedAttachments
                    try await database.saveMessage(storedMessage)
                    refreshMessageCache()
                }
            }

            return downloaded
        }

        private func mergeDownloadedAttachments(
            incoming: [Message.SentAttachment],
            existing: [Message.SentAttachment]
        ) -> [Message.SentAttachment] {
            let existingById = Dictionary(uniqueKeysWithValues: existing.map { ($0.id, $0) })
            return incoming.map { attachment in
                if !attachment.dataHash.isEmpty {
                    return attachment
                }
                if let local = existingById[attachment.id], local.isDownloadedLocally {
                    return local
                }
                return attachment
            }
        }

        @discardableResult
        func refreshMessagesIfExpectingNewMessages() async -> Int {
            guard
                UserDefaults.standard.bool(forKey: UserDefaultKeys.hasSentFirstMessage)
                    || hasPendingMessagesToSend()
            else {
                return 0
            }
            return await refreshMessages(viewed: false)
        }

        /// Sends a message the app had given up on, because the user asked.
        ///
        /// Clearing the attempt count rather than nudging it past the ceiling
        /// is the point: the user is asserting the reason it kept failing is
        /// gone - they moved off the plane's wifi, or support fixed something -
        /// so it gets a fresh run of automatic retries rather than one grudging
        /// attempt before giving up again.
        func retrySendingMessage(id: String) async {
            guard var message = database.messages().first(where: { $0.id == id }),
                message.author == .me, !message.fetchedBackend
            else {
                Log.backend.notice(
                    "Ignoring retry for a message that is not a failed send id=\(id, privacy: .public)")
                return
            }

            Log.backend.notice(
                "Retrying a failed message at the user's request id=\(id, privacy: .public) previousAttempts=\(message.sendAttemptCount, privacy: .public)"
            )
            message.sendAttemptCount = 0
            message.lastSendAttempt = nil
            do {
                try await database.saveMessage(message)
                refreshMessageCache()
            } catch {
                Log.backend.error(
                    "Error clearing the send failure before a retry id=\(id, privacy: .public): \(error, privacy: .public)"
                )
                return
            }
            await sendPendingMessage(message, reason: "userRetry")
        }

        func sendChatMessage(message: String, attachment: AttachmentUpload?) async throws {
            let nonce = Self.makeDiscordNonce()
            Log.backend.notice(
                "sendChatMessage started nonce=\(nonce, privacy: .public) contentBytes=\(message.utf8.count, privacy: .public) attachment=\(attachment?.filename ?? "--", privacy: .public)"
            )
            var pendingMessage = Message(
                id: "pending-\(nonce)",
                message: message,
                author: .me,
                fetchedBackend: false,
                viewed: true,
                unsentAttachment: attachment,
                nonce: nonce
            )
            pendingMessage.lastSendAttempt = Date.now
            pendingMessage.sendAttemptCount += 1

            Log.backend.notice(
                "Saving pending message nonce=\(nonce, privacy: .public) pendingId=\(pendingMessage.id, privacy: .public)"
            )
            try await database.saveMessage(pendingMessage)
            Log.backend.notice(
                "Saved pending message nonce=\(nonce, privacy: .public) pendingId=\(pendingMessage.id, privacy: .public)"
            )
            refreshMessageCache()

            // Post this message directly instead of draining the whole outbox.
            // What the user just typed should reach the network now, not after
            // whatever else is queued has finished uploading, and not behind a
            // message the backend has already refused several times. Anything
            // else still pending is the retry sweep's problem.
            Log.backend.notice(
                "Attempting send after enqueue nonce=\(nonce, privacy: .public)")
            await sendPendingMessage(pendingMessage, reason: "sendChatMessage")
            Log.backend.notice("sendChatMessage queued nonce=\(nonce, privacy: .public)")
        }

        private func hasPendingMessagesToSend() -> Bool {
            database.messages().contains { message in
                message.author == .me && !message.fetchedBackend && message.nonce != nil
            }
        }

        /// How long to wait before retrying a message that has failed `failures`
        /// times in a row. Doubles from the base delay, capped so a message that
        /// will never send still gets an occasional attempt without costing
        /// battery or data in between.
        private func retryDelay(afterFailures failures: Int) -> TimeInterval {
            guard failures > 0 else { return Self.pendingMessageRetryDelay }
            let doublings = min(failures - 1, 6)
            return min(
                Self.pendingMessageRetryDelay * pow(2, Double(doublings)),
                Self.pendingMessageMaxRetryDelay)
        }

        private func pendingMessagesToSend() -> [Message] {
            let now = Date.now
            return database.messages()
                .filter { message in
                    guard message.author == .me, !message.fetchedBackend, message.nonce != nil else {
                        return false
                    }
                    // Given up on. It stays in the outbox and stays visible,
                    // but only an explicit tap sends it again.
                    guard !message.sendFailed else {
                        return false
                    }
                    guard let lastSendAttempt = message.lastSendAttempt else {
                        return true
                    }
                    let delay = retryDelay(afterFailures: message.sendAttemptCount)
                    return lastSendAttempt <= now.addingTimeInterval(-delay)
                }
                .sorted { lhs, rhs in
                    switch (lhs.lastSendAttempt, rhs.lastSendAttempt) {
                    case (let left?, let right?):
                        if left == right {
                            return lhs.id < rhs.id
                        }
                        return left < right
                    case (_?, nil):
                        return false
                    case (nil, _?):
                        return true
                    case (nil, nil):
                        return lhs.id < rhs.id
                    }
                }
        }

        private static func makeDiscordNonce() -> String {
            normalizeDiscordNonce(UUID().uuidString)
        }

        private static func normalizeDiscordNonce(_ nonce: String) -> String {
            if nonce.count <= discordNonceMaxLength {
                return nonce
            }

            let compact = nonce.replacingOccurrences(of: "-", with: "")
            let source = compact.isEmpty ? nonce : compact
            return String(source.prefix(discordNonceMaxLength))
        }

        /// Posts one pending message, reporting whether the backend took it.
        ///
        /// The nonce is claimed for the duration of the call. That claim is the
        /// only mutual exclusion left in the send path, and it is deliberately
        /// per-message: two callers must never post the same message twice, but
        /// they are free to post *different* messages at the same time. The
        /// network call below is an `await` inside an actor, so a second caller
        /// arriving while this one is on the wire simply interleaves and gets
        /// its own request out rather than waiting for this one to land.
        @discardableResult
        private func sendPendingMessage(_ message: Message, reason: String) async -> Bool {
            guard let rawNonce = message.nonce else {
                Log.backend.error(
                    "Skipping pending message without nonce pendingId=\(message.id, privacy: .public)"
                )
                return false
            }

            var pendingMessage = message
            let nonce = Self.normalizeDiscordNonce(rawNonce)
            if nonce != rawNonce {
                Log.backend.notice(
                    "Normalizing pending message nonce pendingId=\(pendingMessage.id, privacy: .public) oldNonce=\(rawNonce, privacy: .public) newNonce=\(nonce, privacy: .public)"
                )
                pendingMessage.nonce = nonce
            }

            guard sendingNonces.insert(nonce).inserted else {
                Log.backend.notice(
                    "Skipping pending message already in flight nonce=\(nonce, privacy: .public) reason=\(reason, privacy: .public)"
                )
                return false
            }
            defer { sendingNonces.remove(nonce) }

            Log.backend.notice(
                "Sending pending message reason=\(reason, privacy: .public) pendingId=\(pendingMessage.id, privacy: .public) nonce=\(nonce, privacy: .public) contentBytes=\(pendingMessage.message.utf8.count, privacy: .public) attachment=\(pendingMessage.unsentAttachment?.filename ?? "--", privacy: .public)"
            )
            pendingMessage.lastSendAttempt = Date.now
            pendingMessage.sendAttemptCount += 1
            do {
                try await database.saveMessage(pendingMessage)
                refreshMessageCache()
            } catch {
                Log.backend.error(
                    "Error updating pending message send attempt pendingId=\(pendingMessage.id, privacy: .public) nonce=\(nonce, privacy: .public): \(error, privacy: .public)"
                )
                return false
            }

            let result = await sendMessageDirect(
                message: pendingMessage.message, attachment: pendingMessage.unsentAttachment,
                nonce: nonce)
            switch result {
            case .success(let response):
                Log.backend.notice(
                    "Pending message send succeeded pendingId=\(pendingMessage.id, privacy: .public) nonce=\(nonce, privacy: .public) backendMessageId=\(response.id, privacy: .public)"
                )
                var savedMessage = Message(
                    response, localAttachment: pendingMessage.unsentAttachment)
                savedMessage.viewed = pendingMessage.viewed
                do {
                    try await database.saveMessage(savedMessage)
                    try await database.deleteMessage(id: pendingMessage.id)
                    _ = try? await pruneCachedMessagesIfNeeded()
                    refreshMessageCache()
                    UserDefaults.standard.set(true, forKey: UserDefaultKeys.hasSentFirstMessage)
                    return true
                } catch {
                    Log.backend.error(
                        "Error saving sent pending message pendingId=\(pendingMessage.id, privacy: .public) nonce=\(nonce, privacy: .public): \(error, privacy: .public)"
                    )
                    return false
                }
            case .failure(let error):
                let failures = pendingMessage.sendAttemptCount
                if pendingMessage.sendFailed {
                    Log.backend.error(
                        "Giving up on pending message after \(failures, privacy: .public) attempts pendingId=\(pendingMessage.id, privacy: .public) nonce=\(nonce, privacy: .public); waiting for the user to retry: \(error, privacy: .public)"
                    )
                } else {
                    Log.backend.error(
                        "Pending message send failed pendingId=\(pendingMessage.id, privacy: .public) nonce=\(nonce, privacy: .public) consecutiveFailures=\(failures, privacy: .public) nextRetryIn=\(self.retryDelay(afterFailures: failures), privacy: .public)s: \(error, privacy: .public)"
                    )
                }
                return false
            }
        }

        /// Retries every message that is still waiting to reach the backend.
        ///
        /// This runs off the message poll, so it is a background sweep and not
        /// the path a freshly typed message takes. One failure no longer ends
        /// the sweep: a message that the backend will never accept - an
        /// attachment it rejects, say - used to sit at the head of the queue
        /// with the oldest send attempt and abort the drain on every pass, so
        /// nothing queued behind it was ever posted again until the app was
        /// reinstalled. Each message now gets its own attempt regardless of how
        /// its neighbours fared.
        @discardableResult
        private func sendPendingMessages(reason: String) async -> Int {
            var sentCount = 0
            var attempted: Set<String> = []

            while true {
                let next = pendingMessagesToSend().first { message in
                    guard let nonce = message.nonce.map(Self.normalizeDiscordNonce) else {
                        return false
                    }
                    return !attempted.contains(nonce) && !sendingNonces.contains(nonce)
                }
                guard let next, let nonce = next.nonce.map(Self.normalizeDiscordNonce) else {
                    break
                }
                attempted.insert(nonce)
                if await sendPendingMessage(next, reason: reason) {
                    sentCount += 1
                }
            }

            if sentCount > 0 {
                Log.backend.notice(
                    "Finished pending message send reason=\(reason, privacy: .public) sentCount=\(sentCount, privacy: .public)"
                )
            }
            return sentCount
        }
    #endif

    func makePrimaryDevice(id: String) async throws {
        guard let device = try cachedDeviceData[id] ?? loadDeviceFromDisk(id: id) else {
            throw DataHandlerError.deviceNotFound
        }

        // Update device's lastSelectedAt
        var updatedDevice = device
        updatedDevice.lastSelectedAt = Date.now
        try await saveDeviceToDisk(updatedDevice)
        cachedDeviceData[id] = updatedDevice

        try await database.setPrimaryDevice(id: id)

        // Update caches
        cachedPrimaryDevice = updatedDevice
        cachedPrimaryApps = cachedDeviceApps[id] ?? (try? loadDeviceAppsFromDisk(deviceId: id))

        self.notifyPrimaryDeviceUpdated(device: updatedDevice)
        if let apps = self.cachedPrimaryApps {
            self.notifyPrimaryAppsUpdated(apps: apps)
        }

        // Selecting a device is what "recently used" sorts on, so the list has
        // to be republished or the order stays stale until something else
        // happens to touch it.
        if DeviceSortOrder.current == .recentlyUsed, let cachedDeviceList {
            self.notifyDeviceListUpdated(devices: cachedDeviceList)
        }
    }

    /// Applies a drag from a device list.
    ///
    /// The offsets come from what the user is looking at, which is the sorted
    /// list. Dragging inside a computed sort is itself a statement that the
    /// user wants their own order, so the displayed order is written back as
    /// the stored one and the sort switches to `.manual` - otherwise the row
    /// would snap straight back to where the sort put it.
    func reorderDevices(fromOffsets: IndexSet, toOffset: Int) async throws {
        let stored = try cachedDeviceList ?? loadDeviceListFromDisk()
        var devices = displayOrdered(stored)
        devices.move(fromOffsets: fromOffsets, toOffset: toOffset)

        if DeviceSortOrder.current != .manual {
            DeviceSortOrder.store(.manual)
        }

        try await saveDeviceListToDisk(devices)
        cachedDeviceList = devices

        self.notifyDeviceListUpdated(devices: devices)
    }

    /// The device the user opened most recently, out of `ids`.
    private func mostRecentlySelected(among ids: [String]) -> String? {
        ids
            .compactMap { id -> (String, Date)? in
                guard let lastSelectedAt = deviceRecord(id: id)?.lastSelectedAt else { return nil }
                return (id, lastSelectedAt)
            }
            .max { $0.1 < $1.1 }?
            .0
    }

    /// Makes sure the primary device is one that still exists, and otherwise
    /// falls back to the device the user opened most recently.
    ///
    /// Views used to do this themselves off a `PrimaryDeviceLoader`, which
    /// publishes asynchronously - so a view that ran the check before its
    /// loader had caught up saw "no primary device" and helpfully overwrote the
    /// user's last-viewed remote with whatever was at the top of the list.
    /// Deciding it here means the check reads the already-loaded state.
    @discardableResult
    func ensureValidPrimaryDevice() async throws -> String? {
        let devices = requestDeviceList()
        guard !devices.isEmpty else { return nil }

        if let current = requestPrimaryDevice(), devices.contains(current.id) {
            return current.id
        }

        guard let fallback = mostRecentlySelected(among: devices) ?? devices.first else {
            return nil
        }
        Log.data.notice(
            "Selecting device \(fallback, privacy: .public) because the primary device is missing")
        try await makePrimaryDevice(id: fallback)
        return fallback
    }

    // MARK: - Preload Functions
    func preloadDeviceList() {
        _ = requestDeviceList()
    }

    func preloadHiddenDeviceList() {
        _ = requestHiddenDeviceList()
    }

    func preloadDevice(id: String) {
        _ = requestDevice(id: id)
    }

    func preloadDeviceApps(deviceId: String) {
        _ = requestDeviceApps(deviceId: deviceId)
    }

    func preloadDeviceAppIcon(deviceId: String, appId: String) {
        requestDeviceAppIcon(deviceId: deviceId, appId: appId)
    }

    func preloadPrimaryDevice() {
        _ = requestPrimaryDevice()
    }

    func preloadPrimaryApps() {
        _ = requestPrimaryApps()
    }

    func preloadMessages() {
        _ = requestMessages()
    }

    // MARK: - Private Disk Operations
    private func loadDeviceListFromDisk() throws -> [String] {
        database.deviceList()
    }

    private func loadHiddenDeviceListFromDisk() throws -> [String] {
        database.hiddenDeviceList()
    }

    private func loadDeviceFromDisk(id: String) throws -> Device? {
        database.device(id: id)
    }

    private func loadDeviceAppsFromDisk(deviceId: String) throws -> [AppLink] {
        database.deviceApps(deviceId: deviceId)
    }

    private func loadPrimaryDeviceFromDisk() throws -> Device? {
        database.primaryDevice()
    }

    private func loadPrimaryAppsFromDisk() throws -> [AppLink]? {
        database.primaryApps()
    }

    private func saveDeviceToDisk(_ device: Device) async throws {
        try await database.saveDevice(device)
    }

    private func deleteDeviceOnDisk(_ deviceId: String) async throws {
        try await database.deleteDevice(id: deviceId)
    }

    private func saveDeviceAppsToDisk(deviceId: String, apps: [AppLink]) async throws {
        try await database.saveDeviceApps(deviceId: deviceId, apps: apps)
    }

    private func saveDeviceListToDisk(_ devices: [String]) async throws {
        try await database.saveDeviceList(devices, kind: .visible)
    }

    private func saveHiddenDeviceListToDisk(_ devices: [String]) async throws {
        try await database.saveDeviceList(devices, kind: .hidden)
    }

    // MARK: - Private Helper Methods
    private func updateDeviceListsAfterSave(_ device: Device) async throws {
        let isHidden = device.hiddenAt != nil

        var devices = try cachedDeviceList ?? loadDeviceListFromDisk()
        var hiddenDevices = try cachedHiddenDeviceList ?? loadHiddenDeviceListFromDisk()

        let hasNewPrimary = devices.isEmpty

        let existingVisibleIndex = devices.firstIndex(of: device.id)
        let existingHiddenIndex = hiddenDevices.firstIndex(of: device.id)

        devices.removeAll { $0 == device.id }
        hiddenDevices.removeAll { $0 == device.id }

        // Add to appropriate list
        if isHidden {
            if let existingHiddenIndex {
                hiddenDevices.insert(device.id, at: min(existingHiddenIndex, hiddenDevices.count))
            } else {
                hiddenDevices.append(device.id)
            }
        } else {
            if let existingVisibleIndex {
                devices.insert(device.id, at: min(existingVisibleIndex, devices.count))
            } else {
                devices.insert(device.id, at: 0)
            }
        }

        // Save and update cache
        try await saveDeviceListToDisk(devices)
        try await saveHiddenDeviceListToDisk(hiddenDevices)

        cachedDeviceList = devices
        cachedHiddenDeviceList = hiddenDevices

        if hasNewPrimary {
            try await self.makePrimaryDevice(id: device.id)
        }

        self.notifyDeviceListUpdated(devices: devices)
        self.notifyHiddenDeviceListUpdated(devices: hiddenDevices)
    }

    private func updateDeviceListsAfterDelete(udn: String) async throws {
        var devices = try cachedDeviceList ?? loadDeviceListFromDisk()
        var hiddenDevices = try cachedHiddenDeviceList ?? loadHiddenDeviceListFromDisk()

        devices.removeAll { $0 == udn }
        hiddenDevices.removeAll { $0 == udn }

        try await saveDeviceListToDisk(devices)
        try await saveHiddenDeviceListToDisk(hiddenDevices)

        cachedDeviceList = devices
        cachedHiddenDeviceList = hiddenDevices

        self.notifyDeviceListUpdated(devices: devices)
        self.notifyHiddenDeviceListUpdated(devices: hiddenDevices)
    }

    private func refreshMessageCache() {
        let messages = database.messages()
        let unreadCount = database.unreadMessageCount()
        cachedMessages = messages
        cachedUnreadMessageCount = unreadCount
        notifyMessagesUpdated(messages: messages, unreadCount: unreadCount)
    }

    private func handleExternalDatabaseChange() {
        Log.data.notice("Reloading in-memory data after external database change")
        reloadCachesFromDatabase()
    }

    /// Replaces every cache with the database's current state and republishes
    /// all of it, so listeners end up on what is stored whatever they read
    /// while a write was suspended.
    private func reloadCachesFromDatabase() {
        let oldDeviceIDs = Set(cachedDeviceData.keys)
        let oldAppDeviceIDs = Set(cachedDeviceApps.keys)

        let visibleIDs = database.deviceList()
        let hiddenIDs = database.hiddenDeviceList()
        let allDeviceIDs = Set(visibleIDs + hiddenIDs)

        cachedDeviceList = visibleIDs
        cachedHiddenDeviceList = hiddenIDs
        cachedDeviceData = [:]
        cachedDeviceApps = [:]

        for deviceID in allDeviceIDs {
            if let device = database.device(id: deviceID) {
                cachedDeviceData[deviceID] = device
            }
            cachedDeviceApps[deviceID] = database.deviceApps(deviceId: deviceID)
        }

        cachedPrimaryDevice = database.primaryDevice()
        cachedPrimaryApps = database.primaryApps()
        let messages = database.messages()
        let unreadCount = database.unreadMessageCount()
        cachedMessages = messages
        cachedUnreadMessageCount = unreadCount

        notifyDeviceListUpdated(devices: visibleIDs)
        notifyHiddenDeviceListUpdated(devices: hiddenIDs)
        notifyPrimaryDeviceUpdated(device: cachedPrimaryDevice)
        notifyPrimaryAppsUpdated(apps: cachedPrimaryApps)
        notifyMessagesUpdated(messages: messages, unreadCount: unreadCount)

        for deviceID in oldDeviceIDs.union(allDeviceIDs) {
            notifyDeviceUpdated(deviceId: deviceID, device: cachedDeviceData[deviceID])
        }

        for deviceID in oldAppDeviceIDs.union(allDeviceIDs) {
            notifyDeviceAppsUpdated(deviceId: deviceID, apps: cachedDeviceApps[deviceID] ?? [])
        }
    }
}

// MARK: - Registration System Implementation
extension RoamDataHandler {
    nonisolated func token() -> RegistrationToken {
        return UUID()
    }

    func register(_ token: RegistrationToken, _ listener: RegistrationListener) {
        self.updateListeners[token] = RegistrationListenerRef(listener: listener)
    }

    func unregister(_ token: RegistrationToken) {
        self.updateListeners.removeValue(forKey: token)

        for change in self.updateRegistrations.keys {
            if var listeners = self.updateRegistrations[change] {
                if listeners.remove(token) != nil {
                    self.updateRegistrations[change] = listeners
                }
            }
            if self.updateRegistrations[change]?.isEmpty ?? true {
                self.updateRegistrations.removeValue(forKey: change)
            }
        }
    }

    func registerForChange(_ token: RegistrationToken, change: ChangeOperation) {
        var listeners = self.updateRegistrations[change] ?? []
        listeners.insert(token)
        self.updateRegistrations[change] = listeners
    }

    // MARK: - Notification Methods
    private func notifyDeviceListUpdated(devices: [String]) {
        // Listeners drive the UI, so they always see the list in the order the
        // user asked for rather than the stored arrangement.
        let ordered = displayOrdered(devices)
        let change = ChangeOperation.updateDeviceList
        self.updateRegistrations[change]?.forEach { token in
            guard let listener = self.updateListeners[token]?.listener else {
                self.unregister(token)
                return
            }

            DispatchQueue.main.async {
                listener.deviceListUpdated(devices: ordered)
            }
        }
    }

    private func notifyHiddenDeviceListUpdated(devices: [String]) {
        let change = ChangeOperation.updateHiddenDeviceList
        self.updateRegistrations[change]?.forEach { token in
            guard let listener = self.updateListeners[token]?.listener else {
                self.unregister(token)
                return
            }

            DispatchQueue.main.async {
                listener.hiddenDeviceListUpdated(devices: devices)
            }
        }
    }

    private func notifyDeviceUpdated(deviceId: String, device: Device?) {
        let change = ChangeOperation.updateDevice(deviceId: deviceId)
        self.updateRegistrations[change]?.forEach { token in
            guard let listener = self.updateListeners[token]?.listener else {
                self.unregister(token)
                return
            }

            DispatchQueue.main.async {
                listener.deviceDetailUpdated(for: deviceId, device: device)
            }
        }
    }

    private func notifyDeviceAppsUpdated(deviceId: String, apps: [AppLink]) {
        let change = ChangeOperation.updateDeviceApps(deviceId: deviceId)
        self.updateRegistrations[change]?.forEach { token in
            guard let listener = self.updateListeners[token]?.listener else {
                self.unregister(token)
                return
            }

            DispatchQueue.main.async {
                listener.deviceAppsUpdated(for: deviceId, apps: apps)
            }
        }
    }

    private func notifyAppIconUpdated(deviceId: String, appId: String, iconDataHash: String) {
        let change = ChangeOperation.updateAppIcon(deviceId: deviceId, appId: appId)
        self.updateRegistrations[change]?.forEach { token in
            guard let listener = self.updateListeners[token]?.listener else {
                self.unregister(token)
                return
            }

            DispatchQueue.main.async {
                listener.appIconUpdated(for: deviceId, appId: appId, iconDataHash: iconDataHash)
            }
        }
    }

    private func notifyPrimaryDeviceUpdated(device: Device?) {
        let change = ChangeOperation.updatePrimaryDevice
        self.updateRegistrations[change]?.forEach { token in
            guard let listener = self.updateListeners[token]?.listener else {
                self.unregister(token)
                return
            }

            DispatchQueue.main.async {
                listener.primaryDeviceUpdated(device: device)
            }
        }
    }

    private func notifyPrimaryAppsUpdated(apps: [AppLink]?) {
        let change = ChangeOperation.updatePrimaryApps
        self.updateRegistrations[change]?.forEach { token in
            guard let listener = self.updateListeners[token]?.listener else {
                self.unregister(token)
                return
            }

            DispatchQueue.main.async {
                listener.primaryAppsUpdated(apps: apps)
            }
        }
    }

    private func notifyMessagesUpdated(messages: [Message], unreadCount: Int) {
        let change = ChangeOperation.updateMessages
        self.updateRegistrations[change]?.forEach { token in
            guard let listener = self.updateListeners[token]?.listener else {
                self.unregister(token)
                return
            }

            DispatchQueue.main.async {
                listener.messagesUpdated(messages: messages, unreadCount: unreadCount)
            }
        }
    }

    // MARK: - Device Management Extension
    #if !WIDGET
        func requestDeviceForSerial(serial: String) async -> Device? {
            // First check all cached devices for matching serial
            for cachedDevice in cachedDeviceData.values where cachedDevice.serial == serial {
                return cachedDevice
            }

            if let device = database.device(serial: serial) {
                cachedDeviceData[device.id] = device
                return device
            }

            return nil
        }

        @discardableResult
        func addOrReplaceDevice(location: String, id: String? = nil, serial: String? = nil)
            async throws -> String
        {
            // Check if device exists by UDN
            if let id, let device = self.requestDevice(id: id) {
                var updatedDevice = device
                updatedDevice.location = location
                do {
                    try await self.setDeviceDetails(device: updatedDevice)
                    return updatedDevice.id
                } catch {
                    Log.data.warning("Error updating device fields: \(error, privacy: .public)")
                    throw error
                }
            }

            // Check if device exists by serial
            if let serial, let device = await self.requestDeviceForSerial(serial: serial) {
                var updatedDevice = device
                updatedDevice.location = location
                do {
                    try await self.setDeviceDetails(device: updatedDevice)
                    return updatedDevice.id
                } catch {
                    Log.data.warning("Error updating device fields: \(error, privacy: .public)")
                    throw error
                }
            }

            // Fetch preconnection info to get device details
            let info: PreconnectionDeviceInfo
            var foundDevice: Device?
            do {
                info = try await fetchPreconnectionInfo(location: location)

                // Check again with the UDN from preconnection info
                if let device = requestDevice(id: info.udn) {
                    Log.data.info("Found device for udn \(info.udn, privacy: .public), updating")
                    var updatedDevice = device
                    updatedDevice.serial = info.serial
                    updatedDevice.location = location
                    foundDevice = updatedDevice
                } else if let device = await requestDeviceForSerial(serial: info.serial) {
                    Log.data.info(
                        "Found device for serial \(info.serial, privacy: .public), updating")
                    var updatedDevice = device
                    updatedDevice.udn = info.udn
                    updatedDevice.location = location
                    foundDevice = updatedDevice
                }
            } catch {
                Log.data.warning(
                    "Trying to add device but no preconnection info available \(location, privacy: .public). Error: \(error, privacy: .public)"
                )
                throw error
            }

            let device: Device

            if let foundDevice = foundDevice {
                device = foundDevice
            } else {
                Log.data.notice("Adding device at \(location, privacy: .public)")
                device = Device(
                    name: info.friendlyName,
                    location: location,
                    udn: info.udn,
                    serial: info.serial
                )
            }

            do {
                try await self.setDeviceDetails(device: device)
                Log.data.notice("Added device \(device.id, privacy: .public)")

                // Trigger device refresh in background
                Task {
                    #if os(watchOS)
                        let refreshClient = WatchOSRefreshClient(id: device.id, location: location)
                    #else
                        let ecpClient: ECPWebsocketClient
                        do {
                            guard let locationURL = URL(string: location) else {
                                throw APIError.badURLError(location)
                            }
                            ecpClient = ECPWebsocketClient(
                                location: locationURL, firmware: device.softwareVersion)
                            await ecpClient.start()
                        } catch {
                            Log.data.warning(
                                "Error refreshing device b/c no ECP Session: \(error, privacy: .public)"
                            )
                            return
                        }
                        defer {
                            Task {
                                await ecpClient.cancel()
                            }
                        }
                        let refreshClient = ECPWebsocketRefreshClient(
                            id: device.id, client: ecpClient, location: device.location)
                    #endif
                    await self.refreshDevice(client: refreshClient)
                }

                return device.id
            } catch {
                Log.data.warning(
                    "Error adding device at \(location, privacy: .public), \(error, privacy: .public)"
                )
                throw error
            }
        }

        func sentToWatch(deviceId: String) async {
            do {
                if var device = self.requestDevice(id: deviceId) {
                    device.lastSentToWatch = Date.now
                    try await self.setDeviceDetails(device: device)
                }
            } catch {
                Log.data.warning(
                    "Error marking device \(deviceId, privacy: .public) as sent to watch: \(error, privacy: .public)"
                )
            }
        }

        func resetWatchData() async {
            do {
                let allDeviceIds = self.requestDeviceList()

                for deviceId in allDeviceIds {
                    if var device = self.requestDevice(id: deviceId) {
                        device.lastSentToWatch = nil
                        try await self.setDeviceDetails(device: device)
                    }
                }
            } catch {
                Log.data.warning(
                    "Error marking devices as not sent to watch: \(error, privacy: .public)")
            }
        }
    #endif
}

// MARK: - Refreshing
protocol RefreshClient: Sendable {
    func getId() async throws -> String
    func getDeviceInfo() async throws -> DeviceInfo
    func getDeviceCapabilities() async throws -> DeviceCapabilities
    func getDeviceApps() async throws -> [AppLink]
    func getDeviceAppIcon(_ appId: String) async throws -> Data
    func getDeviceIcon() async throws -> Data
}

#if !WIDGET
    extension RoamDataHandler {
        private static let minRescanInterval: TimeInterval = 30

        // App icons are queried in parallel, but `sendCommand` fails any request
        // the device hasn't answered inside its 5s timeout - point enough
        // simultaneous queries at a slow device and its latency turns into
        // outright failures. Keep enough in flight to hide per-request latency
        // without getting there.
        private static let maxConcurrentIconFetches = 5

        private nonisolated func fetchDeviceIcon(client: any RefreshClient, needed: Bool) async
            -> Data?
        {
            guard needed else { return nil }
            Log.data.notice("Getting icon for device")
            do {
                return try await client.getDeviceIcon()
            } catch {
                Log.data.warning("Error getting device icon: \(error, privacy: .public)")
                return nil
            }
        }

        private nonisolated func fetchCapabilities(client: any RefreshClient) async
            -> DeviceCapabilities?
        {
            do {
                let capabilities = try await client.getDeviceCapabilities()
                Log.data.notice("Successfully refreshed capabilities")
                return capabilities
            } catch {
                Log.data.error("Error getting capabilities: \(error, privacy: .public)")
                return nil
            }
        }

        private static func hasIconOnDisk(_ app: AppLink) -> Bool {
            guard let iconHash = app.iconHash else { return false }
            return iconFileExists(hash: iconHash)
        }

        private nonisolated func fetchApps(client: any RefreshClient, deviceId: String) async
            -> [AppLink]?
        {
            do {
                let apps = try await client.getDeviceApps().map { app in
                    var app = app
                    app.deviceId = deviceId
                    return app
                }
                Log.data.notice("Successfully refreshed device apps")
                return apps
            } catch {
                Log.data.error("Error getting device apps: \(error, privacy: .public)")
                return nil
            }
        }

        // A failed write still reaches the cache and the listeners, so an
        // `iconFetchFailed` flag always makes it to the UI.
        private func saveRefreshedApps(deviceId: String, apps: [AppLink]) async {
            do {
                try await self.setDeviceApps(deviceId: deviceId, apps: apps)
            } catch {
                Log.data.error(
                    "Failed to save apps for \(deviceId, privacy: .public): \(error, privacy: .public)"
                )
                self.publishDeviceApps(deviceId: deviceId, apps: apps)
            }
        }

        func refreshDevice(client: any RefreshClient) async {
            let deviceId: String
            do {
                deviceId = try await client.getId()
                Log.data.notice("Refreshing device with id \(deviceId, privacy: .public)")
            } catch {
                Log.data.error(
                    "Failed to refresh device because couldn't get id: \(error, privacy: .public)")
                return
            }

            guard refreshingDeviceIds.insert(deviceId).inserted else {
                Log.data.notice(
                    "Device refresh skipped for id \(deviceId, privacy: .public) b/c one is already running"
                )
                return
            }
            defer { refreshingDeviceIds.remove(deviceId) }

            // Check if device was recently refreshed
            let existingDevice = self.requestDevice(id: deviceId)
            let lastRefreshed = existingDevice?.lastSyncAt ?? .distantPast

            if lastRefreshed.advanced(by: RoamDataHandler.minRescanInterval) > .now {
                Log.data.notice(
                    "Device refresh skipped for id \(deviceId, privacy: .public) b/c last refreshed \(lastRefreshed, privacy: .public)"
                )
                return
            } else {
                Log.data.notice(
                    "Refreshing device with id \(deviceId, privacy: .public) lastRefreshed \(lastRefreshed, privacy: .public)"
                )
            }

            // Get device info from client
            let deviceInfo: DeviceInfo
            do {
                deviceInfo = try await client.getDeviceInfo()
                Log.data.notice("Successfully refreshed device info")
            } catch {
                Log.data.error(
                    "Failed to get device info \(deviceId, privacy: .public), \(error, privacy: .public)"
                )
                return
            }

            // Update or create device with basic info
            var device: Device
            if let existingDevice = existingDevice {
                if deviceInfo.udn != existingDevice.udn {
                    Log.data.warning(
                        "Error: trying to refresh device with udn \(deviceInfo.udn, privacy: .public), but device already has udn \(existingDevice.udn, privacy: .public)"
                    )
                    return
                }
                device = existingDevice
            } else {
                // Create new device
                device = Device(
                    name: deviceInfo.friendlyDeviceName ?? getGlobalNewDeviceName(),
                    location: "",  // Will be set by caller
                    udn: deviceInfo.udn,
                    serial: nil
                )
            }

            // Update device timestamps and basic info
            device.lastOnlineAt = Date.now
            device.lastSyncAt = Date.now
            device.ethernetMAC = deviceInfo.ethernetMac
            device.wifiMAC = deviceInfo.wifiMac
            device.networkType = deviceInfo.networkType
            device.recordSeenNetwork(deviceInfo.networkName)
            device.powerMode = deviceInfo.powerMode

            device.vendorName = deviceInfo.vendorName
            device.modelName = deviceInfo.modelName
            device.modelNumber = deviceInfo.modelNumber
            device.modelRegion = deviceInfo.modelRegion
            device.friendlyModelName = deviceInfo.friendlyModelName
            device.isTV = deviceInfo.isTv
            device.isStick = deviceInfo.isStick
            device.isPoweredByTV = deviceInfo.isPoweredByTv
            device.uiResolution = deviceInfo.uiResolution
            device.softwareVersion = deviceInfo.softwareVersion
            device.buildNumber = deviceInfo.buildNumber
            device.supportsAudioSettings = deviceInfo.supportsAudioSettings
            device.supportsPrivateListening = deviceInfo.supportsPrivateListening
            device.supportsFindRemote = deviceInfo.supportsFindRemote
            device.supportsSuspend = deviceInfo.supportsSuspend
            device.supportsAirplay = deviceInfo.supportsAirplay
            device.supportsEthernet = deviceInfo.supportsEthernet
            device.supportsWakeOnWlan = deviceInfo.supportsWakeOnWlan
            device.headphonesConnected = deviceInfo.headphonesConnected
            device.country = deviceInfo.country
            device.timeZone = deviceInfo.timeZone

            // Update device name if it's still the default
            if device.name == getGlobalNewDeviceName(), let newName = deviceInfo.friendlyDeviceName
            {
                device.name = newName
            }

            // Check if we need to do full scan
            let appsBeforeScan = self.requestDeviceApps(deviceId: deviceId)
            let shouldSkipFullScan =
                (device.lastScannedAt?.timeIntervalSinceNow ?? -10000.0) > -RoamDataHandler
                .minRescanInterval && appsBeforeScan.allSatisfy(Self.hasIconOnDisk)
                && appsBeforeScan.count > 0

            do {
                try await self.setDeviceDetails(device: device)
            } catch {
                Log.data.error("Failed to save device details: \(error, privacy: .public)")
            }

            if shouldSkipFullScan {
                Log.data.notice("Returning early from refresh - recent scan with all icons")
                return
            }

            device.lastScannedAt = Date.now

            Log.data.notice("Refreshing capabilities and apps")

            // Capabilities and the app list are independent queries - running
            // them together stops the app list (and every icon query behind it)
            // from waiting on a round trip it doesn't depend on.
            async let fetchedCapabilities = self.fetchCapabilities(client: client)
            async let fetchedAppList = self.fetchApps(client: client, deviceId: deviceId)

            let capabilities = await fetchedCapabilities
            let fetchedApps = await fetchedAppList

            // Read after the queries return: icon hashes stored while they were
            // in flight must carry over into the list saved below. A hash whose
            // file is gone is dropped so the app loads and fetches it again.
            var existingApps = self.requestDeviceApps(deviceId: deviceId)
            var droppedMissingIcons = false
            for index in existingApps.indices
            where existingApps[index].iconHash != nil && !Self.hasIconOnDisk(existingApps[index]) {
                existingApps[index].iconHash = nil
                droppedMissingIcons = true
            }

            // Update device with capabilities
            if let capabilities = capabilities {
                device.rtcpPort = capabilities.rtcpPort
                device.supportsDatagram = capabilities.supportsDatagram
            }

            // Process apps if we got them
            var appsNeedingIcons: [String] = []
            var appListChanged = droppedMissingIcons
            var afterUpdateApps = existingApps

            if let fetchedApps = fetchedApps {
                var shouldUpdate: Bool = false

                if fetchedApps.count != existingApps.count {
                    shouldUpdate = true
                } else {
                    for i in 0..<fetchedApps.count {
                        let fa = fetchedApps[i]
                        let ca = existingApps[i]

                        if fa.id != ca.id || fa.name != ca.name || fa.type != ca.type {
                            shouldUpdate = true
                            break
                        }
                    }
                }

                if shouldUpdate {
                    appListChanged = true
                    afterUpdateApps = fetchedApps.map { fa in
                        var fa = fa
                        fa.iconHash = existingApps.first(where: { $0.id == fa.id })?.iconHash
                        return fa
                    }
                }

                // Find apps that need icons
                for app in afterUpdateApps
                where
                    (app.iconHash == nil
                    || (app.lastSyncAt ?? .distantPast).advanced(by: 3600 * 24) < .now)
                {
                    appsNeedingIcons.append(app.id)
                }
            }

            // An app about to be queried loads again. Without an app list no
            // query runs, so its iconless apps settle on the fallback.
            var pendingFlagsChanged = false
            for index in afterUpdateApps.indices where afterUpdateApps[index].iconHash == nil {
                let failed = fetchedApps == nil
                if afterUpdateApps[index].iconFetchFailed != failed {
                    afterUpdateApps[index].iconFetchFailed = failed
                    pendingFlagsChanged = true
                }
            }

            // Save updated device and apps
            do {
                try await self.setDeviceDetails(device: device)
            } catch {
                Log.data.error("Failed to save device: \(error, privacy: .public)")
            }
            if appListChanged {
                await self.saveRefreshedApps(deviceId: deviceId, apps: afterUpdateApps)
            } else if pendingFlagsChanged {
                self.publishDeviceApps(deviceId: deviceId, apps: afterUpdateApps)
            }

            // The device icon is an independent request (and costs two HTTP
            // round trips of its own), so let it run alongside the app icons
            // rather than making every app icon queue behind it.
            let deviceNeedsIcon = device.iconHash == nil
            async let fetchedDeviceIcon = self.fetchDeviceIcon(
                client: client, needed: deviceNeedsIcon)

            // Query app icons concurrently and publish each one the moment it
            // lands. Fetching serially and saving the batch in a single write at
            // the end meant the apps row showed the fallback icon for every app
            // until the slowest query returned, then flipped them all at once;
            // committing per icon lets each button render as soon as its own
            // query comes back.
            if !appsNeedingIcons.isEmpty {
                Log.data.notice(
                    "Getting \(appsNeedingIcons.count, privacy: .public) device app icons")

                await withTaskGroup(of: (String, Data?).self) { group in
                    var nextIndex = 0

                    func addNextFetch() {
                        guard nextIndex < appsNeedingIcons.count else { return }
                        let appId = appsNeedingIcons[nextIndex]
                        nextIndex += 1
                        group.addTask {
                            do {
                                return (appId, try await client.getDeviceAppIcon(appId))
                            } catch {
                                Log.data.error(
                                    "Error getting device app icon for \(appId, privacy: .public): \(error, privacy: .public)"
                                )
                                return (appId, nil)
                            }
                        }
                    }

                    for _ in 0..<min(
                        RoamDataHandler.maxConcurrentIconFetches, appsNeedingIcons.count)
                    {
                        addNextFetch()
                    }

                    while let (appId, iconData) = await group.next() {
                        // Backfill the slot this result just freed, keeping the
                        // window full until the queue drains.
                        addNextFetch()

                        guard let appIndex = afterUpdateApps.firstIndex(where: { $0.id == appId })
                        else { continue }

                        // Publish every result, failures included, so an app
                        // with no icon settles on the fallback as soon as its own
                        // query ends. A nil `iconHash` still forces a retry on the
                        // next refresh.
                        afterUpdateApps[appIndex].lastSyncAt = .now

                        var storedHash: String?
                        if let iconData {
                            let iconHash = fastHashData(data: iconData)
                            do {
                                try storeIconToDisk(iconData: iconData, hash: iconHash)
                                afterUpdateApps[appIndex].iconHash = iconHash
                                storedHash = iconHash
                            } catch {
                                Log.data.error(
                                    "Error storing app icon for \(appId, privacy: .public): \(error, privacy: .public)"
                                )
                            }
                        }
                        afterUpdateApps[appIndex].iconFetchFailed =
                            afterUpdateApps[appIndex].iconHash == nil

                        await self.saveRefreshedApps(deviceId: deviceId, apps: afterUpdateApps)

                        if let storedHash {
                            notifyAppIconUpdated(
                                deviceId: deviceId, appId: appId, iconDataHash: storedHash)
                            Log.data.notice("Stored app icon for \(appId, privacy: .public)")
                        }
                    }
                }
            }

            // Store the device icon once its parallel fetch lands.
            if let deviceIconData = await fetchedDeviceIcon {
                let iconHash = fastHashData(data: deviceIconData)
                do {
                    try storeIconToDisk(iconData: deviceIconData, hash: iconHash)
                    device.iconHash = iconHash
                    try await self.setDeviceDetails(device: device)
                    Log.data.notice("Stored device icon")
                } catch {
                    Log.data.error("Error storing device icon: \(error, privacy: .public)")
                }
            }

            Log.data.notice("Device refresh completed for \(deviceId)")
        }

        /// Saves an app list that did not come from ECP, keeping known icons,
        /// and fills in missing icons with `icon`. A missing or provisional icon
        /// is asked for again on the next refresh, and any icon stored before
        /// `iconsCurrentSince` is replaced.
        func refreshApps(
            deviceId: String, fetched: [AppLink], iconsCurrentSince: Date = .distantPast,
            icon: @escaping @Sendable (AppLink) async -> (data: Data, provisional: Bool)?
        ) async {
            let existing = Dictionary(
                requestDeviceApps(deviceId: deviceId).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            var apps = fetched.map { fetchedApp -> AppLink in
                var app = fetchedApp
                app.deviceId = deviceId
                if let known = existing[app.id] {
                    app.lastSyncAt = known.lastSyncAt
                    app.iconHash = Self.hasIconOnDisk(known) ? known.iconHash : nil
                }
                return app
            }
            let now = Date.now
            let needingIcons = apps.filter { app in
                guard app.iconHash != nil, let lastSyncAt = app.lastSyncAt, lastSyncAt >= iconsCurrentSince else {
                    return true
                }
                return lastSyncAt.addingTimeInterval(7 * 24 * 3600) < now
            }
            let pending = Set(needingIcons.map(\.id))
            for index in apps.indices {
                apps[index].iconFetchFailed = apps[index].iconHash == nil && !pending.contains(apps[index].id)
            }
            await saveRefreshedApps(deviceId: deviceId, apps: apps)
            guard !needingIcons.isEmpty else { return }

            await withTaskGroup(of: (String, (data: Data, provisional: Bool)?).self) { group in
                var queue = needingIcons[...]
                func addNext() {
                    guard let app = queue.popFirst() else { return }
                    group.addTask { (app.id, await icon(app)) }
                }
                for _ in 0..<min(Self.maxConcurrentIconFetches, needingIcons.count) {
                    addNext()
                }
                while let (appId, fetchedIcon) = await group.next() {
                    addNext()
                    guard let index = apps.firstIndex(where: { $0.id == appId }) else { continue }
                    if fetchedIcon?.provisional == false {
                        apps[index].lastSyncAt = .now
                    }
                    var storedHash: String?
                    if let data = fetchedIcon?.data {
                        let hash = fastHashData(data: data)
                        do {
                            try storeIconToDisk(iconData: data, hash: hash)
                            apps[index].iconHash = hash
                            storedHash = hash
                        } catch {
                            Log.data.error("Error storing app icon for \(appId, privacy: .public): \(error, privacy: .public)")
                        }
                    }
                    apps[index].iconFetchFailed = apps[index].iconHash == nil
                    await saveRefreshedApps(deviceId: deviceId, apps: apps)
                    if let storedHash {
                        notifyAppIconUpdated(deviceId: deviceId, appId: appId, iconDataHash: storedHash)
                    }
                }
            }
        }
    }
#endif

#if os(watchOS) && !WIDGET
    actor WatchOSRefreshClient: RefreshClient {
        let id: String
        let location: String

        init(id: String, location: String) {
            self.id = id
            self.location = location
        }

        func getId() throws -> String {
            return self.id
        }

        func getDeviceInfo() async throws -> DeviceInfo {
            do {
                return try await fetchDeviceInfo(location: location)
            } catch let error as APIError where error.isControlBlockedByDevice {
                throw error
            } catch {
                WatchECPRelay.noteOffline(deviceId: id)
                throw error
            }
        }

        func getDeviceCapabilities() async throws -> DeviceCapabilities {
            return try await fetchDeviceCapabilities(location: location)
        }

        func getDeviceApps() async throws -> [AppLink] {
            do {
                let apps = try await fetchDeviceApps(location: location)
                WatchECPRelay.noteAccepted(deviceId: id)
                return apps
            } catch let error as APIError where error.isControlBlockedByDevice {
                // Limited mode refuses `query/apps`; remember it so remote
                // actions go straight to the phone relay.
                WatchECPRelay.noteRefused(deviceId: id)
                throw error
            }
        }

        func getDeviceAppIcon(_ appId: String) async throws -> Data {
            return try await fetchAppIcon(location: location, appId: appId)
        }

        func getDeviceIcon() async throws -> Data {
            let info = try await fetchPreconnectionInfo(location: location)
            return try await fetchDeviceIcon(info: info)
        }
    }
#elseif !WIDGET
    actor ECPWebsocketRefreshClient: RefreshClient {
        let id: String
        let client: ECPWebsocketClient
        let location: String

        init(id: String, client: ECPWebsocketClient, location: String) {
            self.id = id
            self.client = client
            self.location = location
        }

        func getId() throws -> String {
            return self.id
        }

        func getDeviceInfo() async throws -> DeviceInfo {
            return try await client.getDeviceInfo()
        }

        func getDeviceCapabilities() async throws -> DeviceCapabilities {
            return try await client.getDeviceCapabilities()
        }

        func getDeviceApps() async throws -> [AppLink] {
            return try await client.getDeviceApps()
        }

        func getDeviceAppIcon(_ appId: String) async throws -> Data {
            return try await client.getDeviceAppIcon(appId)
        }

        func getDeviceIcon() async throws -> Data {
            let info = try await fetchPreconnectionInfo(location: location)
            return try await fetchDeviceIcon(info: info)
        }
    }
#endif

// MARK: - Constants
public let mainAppGroup = roamAppGroup

// MARK: - Testing Support
extension RoamDataHandler {
    func initialize() async {
        if let task = initializationTask {
            await task.value
            return
        }

        let task = Task { [weak self] in
            guard let self else { return }
            await self.performInitialization()
        }
        initializationTask = task
        await task.value
    }

    /// Opens the shared database synchronously, so its migrations run under
    /// the caller's launch assertion, and starts the rest of initialization
    /// without waiting for it. Every database write awaits a main-actor
    /// background assertion, so blocking the main thread on that work
    /// deadlocks the first time initialization writes (the test-data seed).
    /// Callers that need initialization finished await `initialize()`, which
    /// joins the task started here.
    @MainActor
    static func initializeSharedAtLaunch() {
        let handler = _shared
        Task.detached(priority: .userInitiated) {
            await handler.initialize()
        }
    }

    private func performInitialization() async {
        if loadTestingData() {
            // swiftlint:disable:next force_try
            try! await self.loadTestData()
        } else if usingTestingData() {
            // swiftlint:disable:next force_try
            try! await self.clearData()
        }

        _ = self.requestDeviceList()
        _ = self.requestPrimaryDevice()
        _ = self.requestPrimaryApps()
        _ = self.requestMessages()
        self.startPersistentRetryLoopIfNeeded()
    }

    #if DEBUG
        func loadTestDataForPreview(_ devices: [Device] = getTestingDevices()) async throws -> PreviewSnapshot {
            precondition(runningInPreview && persistentDatabaseURL == nil)
            try await loadTestData(devices: devices)
            return PreviewSnapshot(
                devices: devices,
                apps: Dictionary(uniqueKeysWithValues: devices.map { ($0.id, requestDeviceApps(deviceId: $0.id)) }),
                messages: requestMessages()
            )
        }
    #endif

    private func loadTestData(devices: [Device]? = nil) async throws {
        // Clear existing data first
        try await clearData()

        #if DEBUG
            // Load test devices
            let testDevices = devices ?? getTestingDevices()
            var deviceIds: [String] = []

            for device in testDevices {
                try await saveDeviceToDisk(device)
                deviceIds.append(device.id)

                // Load apps for this device
                let testApps = getTestingAppLinks(deviceId: device.udn)
                try await saveDeviceAppsToDisk(deviceId: device.id, apps: testApps)
            }

            // Save device lists
            try await saveDeviceListToDisk(deviceIds)

            // Initialize empty hidden device list
            try await saveHiddenDeviceListToDisk([])

            // Set first device as primary if available
            if let firstDevice = testDevices.first {
                try await self.makePrimaryDevice(id: firstDevice.id)
            }

            // Load test messages
            let testMessages = getTestingMessages()
            for message in testMessages {
                try await database.saveMessage(message)
            }

            reloadCachesFromDatabase()

            let totalApps = testDevices.reduce(0) { $0 + (cachedDeviceApps[$1.id]?.count ?? 0) }
            let deviceCount = testDevices.count
            let messageCount = testMessages.count
            Log.data.info(
                "Loaded test data: \(deviceCount) devices, \(totalApps) total apps, \(messageCount) messages"
            )
        #endif
    }

    private func clearData() async throws {
        // Requests served while `clearAll` is suspended read and cache the old
        // rows, so the caches are rebuilt only once the write has landed.
        try await database.clearAll()
        reloadCachesFromDatabase()

        Log.data.info("Cleared all data and caches")
    }
}

public func inScreenshotTestingContext() -> Bool {
    #if DEBUG
        return runningInPreview || CommandLine.arguments.contains("-ScreenshotTesting")
    #else
        return false
    #endif
}

/// Returns true when the app is running under any UI-test invocation -
/// either explicitly capturing screenshots, or using the test data store.
/// Suitable for hiding runtime warnings (network / permission banners) that
/// otherwise clutter captures, including the empty-state "ScreenScanning"
/// shot which only carries `-DataTesting`.
public func inUITestingContext() -> Bool {
    #if DEBUG
        return CommandLine.arguments.contains("-ScreenshotTesting")
            || CommandLine.arguments.contains("-DataTesting")
            || CommandLine.arguments.contains("-DataLoadTestingData")
    #else
        return false
    #endif
}

private func usingTestingData() -> Bool {
    #if DEBUG
        return CommandLine.arguments.contains("-DataTesting")
    #else
        return false
    #endif
}

private func loadTestingData() -> Bool {
    #if DEBUG
        return CommandLine.arguments.contains("-DataLoadTestingData")
    #else
        return false
    #endif
}
