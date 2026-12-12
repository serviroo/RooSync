import Foundation

struct SharedInboxMetadata: Codable, Equatable, Sendable {
    let operationID: String
    let folderID: String
    let folderPath: String
    let fileName: String
    let createdAt: Date
}

struct ShareInboxFailure: Equatable, Sendable {
    let operationID: String
    let folderID: String
    let fileName: String
    let message: String
}

struct ShareInboxSuccess: Equatable, Sendable {
    let operationID: String
    let folderID: String
    let fileName: String
}

enum ShareInboxDrainResult: Equatable, Sendable {
    case success(ShareInboxSuccess)
    case failure(ShareInboxFailure)
}

enum ShareInboxError: LocalizedError {
    case appGroupUnavailable
    case invalidFileName
    case invalidFile
    case destinationUnavailable
    case destinationChanged
    case destinationExists
    case unsafeDestination

    var errorDescription: String? {
        switch self {
        case .appGroupUnavailable: "The shared app group is unavailable."
        case .invalidFileName: "That file name cannot be synced safely."
        case .invalidFile: "Only regular files can be shared into RooSync."
        case .destinationUnavailable: "The destination folder is unavailable."
        case .destinationChanged: "The destination folder changed since the file was queued."
        case .destinationExists: "A file with that name already exists in the destination."
        case .unsafeDestination: "The destination is outside the synced folder."
        }
    }
}

enum ShareInbox {
    private static let internalNames: Set<String> = [".stfolder", ".stignore", ".stversions"]

    static func inboxRoot() throws -> URL {
        guard let root = SharedSnapshotStore.groupContainer()?.appendingPathComponent("ShareInbox", isDirectory: true) else {
            throw ShareInboxError.appGroupUnavailable
        }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("pending", isDirectory: true), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("failed", isDirectory: true), withIntermediateDirectories: true)
        return root
    }

    static func validFileName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains("\\")
            && !internalNames.contains(name.lowercased())
            && !name.hasPrefix(".syncthing.") && !name.hasPrefix("~syncthing~")
            && !name.contains(".sync-conflict-")
            && !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }

    static func queueFile(at sourceURL: URL, folderID: String, folderPath: String) throws -> String {
        let root = try inboxRoot()
        let fileName = sourceURL.lastPathComponent
        guard validFileName(fileName) else { throw ShareInboxError.invalidFileName }
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey]
        guard let values = try? sourceURL.resourceValues(forKeys: keys), values.isRegularFile == true, values.isSymbolicLink != true else {
            throw ShareInboxError.invalidFile
        }
        let operationID = UUID().uuidString.lowercased()
        let staging = root.appendingPathComponent(".incoming-\(operationID)", isDirectory: true)
        let pending = root.appendingPathComponent("pending/\(operationID)", isDirectory: true)
        let metadata = SharedInboxMetadata(operationID: operationID, folderID: folderID, folderPath: folderPath, fileName: fileName, createdAt: Date())
        do {
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false)
            try FileManager.default.copyItem(at: sourceURL, to: staging.appendingPathComponent("payload"))
            let data = try JSONEncoder().encode(metadata)
            try data.write(to: staging.appendingPathComponent("metadata.json"), options: .atomic)
            try FileManager.default.moveItem(at: staging, to: pending)
            return operationID
        } catch {
            try? FileManager.default.removeItem(at: staging)
            throw error
        }
    }

    static func pendingCount() -> Int {
        guard let root = try? inboxRoot() else { return 0 }
        return ((try? FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("pending").path)) ?? [])
            .filter { !$0.hasPrefix(".") }.count
    }

    static func failedCount() -> Int {
        guard let root = try? inboxRoot() else { return 0 }
        return ((try? FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("failed").path)) ?? [])
            .filter { !$0.hasPrefix(".") }.count
    }

    static func retryFailed() throws -> Int {
        let root = try inboxRoot()
        let failed = root.appendingPathComponent("failed", isDirectory: true)
        let pending = root.appendingPathComponent("pending", isDirectory: true)
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: failed.path)) ?? []).filter { !$0.hasPrefix(".") }
        var moved = 0
        for name in names {
            let failureFile = failed.appendingPathComponent(name).appendingPathComponent("failure.json")
            try? FileManager.default.removeItem(at: failureFile)
            do {
                try FileManager.default.moveItem(at: failed.appendingPathComponent(name), to: pending.appendingPathComponent(name))
                moved += 1
            } catch {
                throw error
            }
        }
        return moved
    }

    private static let drainQueue = DispatchQueue(label: "com.rooindustries.roosync.share-inbox-drain")

    static func drain(folders: [(id: String, path: String, type: String, paused: Bool)]) -> [ShareInboxDrainResult] {
        drainQueue.sync { drainSerialized(folders: folders) }
    }

    private static func drainSerialized(folders: [(id: String, path: String, type: String, paused: Bool)]) -> [ShareInboxDrainResult] {
        guard let root = try? inboxRoot() else { return [] }
        let pending = root.appendingPathComponent("pending", isDirectory: true)
        let failed = root.appendingPathComponent("failed", isDirectory: true)
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: pending.path)) ?? []).filter { !$0.hasPrefix(".") }.sorted()
        var results: [ShareInboxDrainResult] = []
        for name in names {
            let operation = pending.appendingPathComponent(name, isDirectory: true)
            let result = drainOne(operation, folders: folders)
            results.append(result)
            switch result {
            case .success:
                try? FileManager.default.removeItem(at: operation)
            case .failure(let failure):
                do {
                    let target = failed.appendingPathComponent(name, isDirectory: true)
                    if FileManager.default.fileExists(atPath: target.path) {
                        try FileManager.default.removeItem(at: target)
                    }
                    try FileManager.default.moveItem(at: operation, to: target)
                    let payload = try JSONSerialization.data(withJSONObject: ["message": failure.message, "date": ISO8601DateFormatter().string(from: Date())])
                    try payload.write(to: target.appendingPathComponent("failure.json"), options: .atomic)
                } catch {
                    results.append(.failure(ShareInboxFailure(operationID: name, folderID: "", fileName: "", message: "The failed share could not be recorded: \(error.localizedDescription)")))
                }
            }
        }
        return results
    }

    private static func drainOne(_ operation: URL, folders: [(id: String, path: String, type: String, paused: Bool)]) -> ShareInboxDrainResult {
        let metadataURL = operation.appendingPathComponent("metadata.json")
        let payloadURL = operation.appendingPathComponent("payload")
        guard let data = try? Data(contentsOf: metadataURL),
              let metadata = try? JSONDecoder().decode(SharedInboxMetadata.self, from: data) else {
            return .failure(ShareInboxFailure(operationID: operation.lastPathComponent, folderID: "", fileName: "", message: "The queued share metadata is unreadable."))
        }
        func fail(_ error: ShareInboxError) -> ShareInboxDrainResult {
            .failure(ShareInboxFailure(operationID: metadata.operationID, folderID: metadata.folderID, fileName: metadata.fileName, message: error.localizedDescription))
        }
        guard ShareInbox.validFileName(metadata.fileName) else { return fail(.invalidFileName) }
        guard let folder = folders.first(where: { $0.id.utf8.elementsEqual(metadata.folderID.utf8) }) else { return fail(.destinationUnavailable) }
        guard folder.path.utf8.elementsEqual(metadata.folderPath.utf8) else { return fail(.destinationChanged) }
        guard !folder.paused, folder.type != "receiveonly", folder.type != "receiveencrypted" else { return fail(.destinationUnavailable) }
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey]
        guard let values = try? payloadURL.resourceValues(forKeys: keys), values.isRegularFile == true, values.isSymbolicLink != true else {
            return fail(.invalidFile)
        }
        let inputRoot = URL(fileURLWithPath: folder.path)
        guard let rootValues = try? inputRoot.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey]),
              rootValues.isSymbolicLink != true, rootValues.isDirectory == true else {
            return fail(.unsafeDestination)
        }
        let root = inputRoot.standardizedFileURL
        let destination = root.appendingPathComponent(metadata.fileName)
        guard destination.path.utf8.elementsEqual(root.path.utf8) == false,
              destination.path.hasPrefix(root.path + "/") else { return fail(.unsafeDestination) }
        if FileManager.default.fileExists(atPath: destination.path) { return fail(.destinationExists) }
        let temporary = root.appendingPathComponent(".syncthing.\(UUID().uuidString.lowercased()).tmp")
        var temporaryCreated = false
        do {
            try FileManager.default.copyItem(at: payloadURL, to: temporary)
            temporaryCreated = true
            do {
                try FileManager.default.moveItem(at: temporary, to: destination)
            } catch {
                try? FileManager.default.removeItem(at: temporary)
                if FileManager.default.fileExists(atPath: destination.path) {
                    return fail(.destinationExists)
                }
                throw error
            }
            return .success(ShareInboxSuccess(operationID: metadata.operationID, folderID: metadata.folderID, fileName: metadata.fileName))
        } catch {
            if temporaryCreated {
                try? FileManager.default.removeItem(at: temporary)
            }
            return .failure(ShareInboxFailure(operationID: metadata.operationID, folderID: metadata.folderID, fileName: metadata.fileName, message: error.localizedDescription))
        }
    }
}
