import Foundation
import Combine
import RoamGRDB
import OSLog

// MARK: - File Data Handler
class FileDataHandler {
    private let rootPath: String
    private let fileManager = FileManager.default

    init(rootPath: String) {
        self.rootPath = rootPath
        createDirectoryIfNeeded()
    }

    private func createDirectoryIfNeeded() {
        guard !fileManager.fileExists(atPath: rootPath) else { return }

        do {
            try fileManager.createDirectory(atPath: rootPath, withIntermediateDirectories: true, attributes: nil)
        } catch {
            Log.data.error("Failed to create root directory: \(error)")
        }
    }

    // MARK: - File Operations
    func path(for filename: String) -> String {
        return "\(rootPath)/\(filename.stripPrefix("/"))"
    }

    func fileExists(_ filename: String) -> Bool {
        return fileManager.fileExists(atPath: path(for: filename))
    }

    func loadJSON<T: Codable>(_ filename: String, as type: T.Type) throws -> T {
        let filePath = path(for: filename)
        let data = try Data(contentsOf: URL(fileURLWithPath: filePath))
        return try JSONDecoder().decode(type, from: data)
    }

    func saveJSON<T: Codable>(_ object: T, to filename: String) throws {
        let filePath = path(for: filename)
        Log.data.notice("Saving JSON to \(filePath, privacy: .public)")
        let encoder = JSONEncoder()
        encoder.outputFormatting = .prettyPrinted // Optional: for readable files
        let data = try encoder.encode(object)
        try data.write(to: URL(fileURLWithPath: filePath), options: .atomic)
    }

    func createSymlink(from: String, to: String) throws {
        let fromPath = path(for: from)
        let toPath = path(for: to)

        // Remove existing symlink if it exists
        if fileManager.fileExists(atPath: fromPath) {
            Log.data.notice("Removing symlink for \(fromPath, privacy: .public)")
            try fileManager.removeItem(atPath: fromPath)
        }

        Log.data.notice("Creating symlink for \(fromPath, privacy: .public)")
        try fileManager.createSymbolicLink(atPath: fromPath, withDestinationPath: toPath)
    }

    func deleteFile(_ filename: String) throws {
        let filePath = path(for: filename)
        if fileManager.fileExists(atPath: filePath) {
            try fileManager.removeItem(atPath: filePath)
        }
    }

    func clearAllFiles() throws {
        guard fileManager.fileExists(atPath: rootPath) else { return }

        let contents = try fileManager.contentsOfDirectory(atPath: rootPath)
        for filename in contents {
            let filePath = path(for: filename)
            try fileManager.removeItem(atPath: filePath)
        }
    }
}

// MARK: - Error Handling
enum DataHandlerError: Error, LocalizedError {
    case suspending
    case noSpaceOnDisk
    case noContainerURL
    case deviceNotFound
    case databaseLocked
    case databaseReadOnly
    case databasePermissionDenied
    case databaseCorrupt
    case rootError(LocalizedError)
    case unknown

    var errorDescription: String? {
        switch self {
        case .noContainerURL:
            return String(localized: "No valid container found")
        case .noSpaceOnDisk:
            return String(localized: "No disk storage left")
        case .suspending:
            return String(localized: "App currently shutting down.")
        case .deviceNotFound:
            return String(localized: "Cannot update device that is deleted.")
        case .databaseLocked:
            return String(localized: "The database is busy.")
        case .databaseReadOnly:
            return String(localized: "The database cannot be written right now.")
        case .databasePermissionDenied:
            return String(localized: "The database file cannot be accessed.")
        case .databaseCorrupt:
            return String(localized: "The database appears to be damaged.")
        case .unknown:
            return String(localized: "Operation failed.")
        case .rootError(let error):
            return error.errorDescription ?? String(localized: "Operation failed.")
        }
    }

    var recoverySuggestion: String? {
        switch self {
        case .noContainerURL:
            return String(localized: "This is a bug. Please reach out to roam@scottdriggers.com for help")
        case .noSpaceOnDisk:
            return String(localized: "Please delete some files to clear up some space and try again")
        case .suspending:
            return String(localized: "Please re-open the app and try again.")
        case .deviceNotFound:
            return String(localized: "Please make sure the device you are updating has been added.")
        case .databaseLocked:
            return String(localized: "Please try again in a moment.")
        case .databaseReadOnly:
            return String(localized: "Please close and re-open the app, then try again.")
        case .databasePermissionDenied:
            return String(localized: "Please check that Roam has access to its app group storage, then try again.")
        case .databaseCorrupt:
            return String(localized: "Please contact roam@scottdriggers.com so we can help recover your saved devices.")
        case .unknown:
            return String(localized: "Please close and re-open the app and then try again.")
        case .rootError(let error):
            return error.recoverySuggestion ?? String(localized: "Please close and re-open the app and then try again.")
        }
    }

    static func from(error: Error) -> Self {
        if let error = error as? DataHandlerError {
            return error
        }
        if let error = error as? DatabaseError {
            switch error.resultCode {
            case .SQLITE_FULL:
                return .noSpaceOnDisk
            case .SQLITE_READONLY:
                return .databaseReadOnly
            case .SQLITE_BUSY, .SQLITE_LOCKED:
                return .databaseLocked
            case .SQLITE_PERM, .SQLITE_AUTH:
                return .databasePermissionDenied
            case .SQLITE_CORRUPT, .SQLITE_NOTADB:
                return .databaseCorrupt
            default:
                break
            }
        }
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain && nsError.code == NSFileWriteOutOfSpaceError {
            return .noSpaceOnDisk
        }
        if nsError.domain == "GRDB.DatabaseError" || String(describing: type(of: error)).contains("DatabaseError") {
            let description = error.localizedDescription.lowercased()
            if description.contains("database or disk is full") || description.contains("sqlite_full") {
                return .noSpaceOnDisk
            }
            if description.contains("readonly") || description.contains("read-only") || description.contains("sqlite_readonly") {
                return .databaseReadOnly
            }
            if description.contains("busy") || description.contains("locked") || description.contains("sqlite_busy") || description.contains("sqlite_locked") {
                return .databaseLocked
            }
            if description.contains("permission") || description.contains("not authorized") || description.contains("sqlite_perm") {
                return .databasePermissionDenied
            }
            if description.contains("corrupt") || description.contains("not a database") || description.contains("sqlite_corrupt") || description.contains("sqlite_notadb") {
                return .databaseCorrupt
            }
        }
        if let error = error as? LocalizedError {
            return .rootError(error)
        }
        return .unknown
    }

    static func fromPOSIX(errno: Int32, fallback: Self) -> Self {
        switch errno {
        case ENOSPC:
            return .noSpaceOnDisk
        case EACCES, EPERM:
            return .databasePermissionDenied
        case EBUSY, EWOULDBLOCK, EAGAIN:
            return .databaseLocked
        default:
            return fallback
        }
    }
}

enum DatabaseStatusOperation: Equatable, Sendable {
    case open
    case migration
    case write
}

struct DatabaseStatusIssue: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case noSpaceOnDisk
        case locked
        case readOnly
        case permissionDenied
        case corrupt
        case unavailable
        case unknown
    }

    let kind: Kind
    let operation: DatabaseStatusOperation
    let isVolatile: Bool

    init(error: DataHandlerError, isVolatile: Bool, operation: DatabaseStatusOperation) {
        self.operation = operation
        self.isVolatile = isVolatile
        switch error {
        case .noSpaceOnDisk:
            kind = .noSpaceOnDisk
        case .databaseLocked:
            kind = .locked
        case .databaseReadOnly:
            kind = .readOnly
        case .databasePermissionDenied, .noContainerURL:
            kind = .permissionDenied
        case .databaseCorrupt:
            kind = .corrupt
        case .suspending, .deviceNotFound:
            kind = .unavailable
        case .rootError, .unknown:
            kind = .unknown
        }
    }

    var isRetryable: Bool {
        switch kind {
        case .noSpaceOnDisk, .locked:
            return true
        case .readOnly, .permissionDenied, .corrupt, .unavailable, .unknown:
            return false
        }
    }

    var message: String {
        switch kind {
        case .noSpaceOnDisk:
            if isVolatile {
                return String(localized: "Storage is full. Roam can control devices for now, but changes to devices and messages may not be saved until you free up space.")
            }
            return String(localized: "Storage is full. Roam cannot save changes to devices or messages until you free up space.")
        case .locked:
            if isVolatile {
                return String(localized: "Roam's saved data is busy. Roam is using temporary data and will retry automatically.")
            }
            return String(localized: "Roam's saved data is busy. Changes may not be saved until Roam can access it again.")
        case .readOnly:
            return String(localized: "Roam's saved data cannot be written right now. Device control still works, but changes may not be saved.")
        case .permissionDenied:
            return String(localized: "Roam cannot access its saved data. Device control may still work, but saved devices and messages are unavailable.")
        case .corrupt:
            return String(localized: "Roam's saved data appears damaged. Device control may still work, but saved devices and messages are unavailable.")
        case .unavailable, .unknown:
            // swiftlint:disable:next line_length
            return String(localized: "Roam could not open its saved device list. Device control may still work, but changes may not be saved. Please try quitting and re-opening Roam if you are unable to use the app.")
        }
    }
}

@MainActor
final class DatabaseStatusMonitor: ObservableObject {
    static let shared = DatabaseStatusMonitor()

    @Published private(set) var issue: DatabaseStatusIssue?

    private init() {}

    func setIssue(_ issue: DatabaseStatusIssue) {
        self.issue = issue
    }

    func clearIssue() {
        issue = nil
    }
}

// MARK: - File Storage Utilities
@discardableResult
func storeUserFileToDisk(data: Data, filename: String, path: [String]) throws -> URL {
    guard let containerURL = roamAppGroupContainerURL() else {
        throw DataHandlerError.noContainerURL
    }

    var targetDirectoryURL = containerURL
    for pathComponent in path {
        targetDirectoryURL = targetDirectoryURL.appendingPathComponent(pathComponent, isDirectory: true)
    }

    if !FileManager.default.fileExists(atPath: targetDirectoryURL.path) {
        try FileManager.default.createDirectory(at: targetDirectoryURL, withIntermediateDirectories: true)
    }

    let fileURL = targetDirectoryURL.appendingPathComponent(filename)

    do {
        try data.write(to: fileURL, options: .atomic)
    } catch let error as NSError {
        if error.domain == NSCocoaErrorDomain && error.code == NSFileWriteOutOfSpaceError {
            throw DataHandlerError.noSpaceOnDisk
        }
        throw error
    } catch {
        throw error
    }
    return fileURL
}

@discardableResult
func storeIconToDisk(iconData: Data, hash: String) throws -> URL {
    return try storeUserFileToDisk(data: iconData, filename: hash, path: ["roku-icons"])
}

func iconFileURL(hash: String) -> URL? {
    roamAppGroupContainerURL()?
        .appendingPathComponent("roku-icons", isDirectory: true)
        .appendingPathComponent(hash)
}

func iconFileExists(hash: String) -> Bool {
    guard let url = iconFileURL(hash: hash) else { return false }
    return FileManager.default.fileExists(atPath: url.path)
}

@discardableResult
func storeAttachmentToDisk(attachmentData: Data, hash: String, filename: String) throws -> URL {
    return try storeUserFileToDisk(data: attachmentData, filename: filename, path: ["message-attachments", hash])
}

func attachmentFileURL(
    hash: String,
    filename: String,
    containerURL: URL? = roamAppGroupContainerURL()
) -> URL? {
    guard !hash.isEmpty, let containerURL else {
        return nil
    }
    return containerURL
        .appendingPathComponent("message-attachments", isDirectory: true)
        .appendingPathComponent(hash, isDirectory: true)
        .appendingPathComponent(filename)
}

func loadAttachmentFromDisk(hash: String, filename: String) throws -> Data {
    guard let fileURL = attachmentFileURL(hash: hash, filename: filename) else {
        throw DataHandlerError.noContainerURL
    }
    return try Data(contentsOf: fileURL)
}

func deleteAttachmentDirectories(
    forHashes hashes: Set<String>,
    containerURL: URL? = roamAppGroupContainerURL()
) {
    guard !hashes.isEmpty, let containerURL else { return }
    let attachmentsRoot = containerURL.appendingPathComponent("message-attachments", isDirectory: true)
    let fileManager = FileManager.default
    for hash in hashes where !hash.isEmpty {
        let dirURL = attachmentsRoot.appendingPathComponent(hash, isDirectory: true)
        if fileManager.fileExists(atPath: dirURL.path) {
            try? fileManager.removeItem(at: dirURL)
        }
    }
}
