import Foundation

struct ConflictFile: Identifiable {
    let url: URL
    let relativeComponents: [String]
    let identity: FileIdentity
    let rootIdentity: FileIdentity
    var id: String { url.path }
}

struct FileIdentity: Equatable {
    let device: dev_t
    let inode: ino_t
    let birthSeconds: Int
    let birthNanoseconds: Int

    init(statInfo info: stat) {
        device = info.st_dev
        inode = info.st_ino
        birthSeconds = info.st_birthtimespec.tv_sec
        birthNanoseconds = info.st_birthtimespec.tv_nsec
    }
}

enum ConflictResolveError: LocalizedError {
    case invalidFolderRoot
    case invalidConflictName
    case notARegularFile
    case identityMismatch
    case noSafeRecoveryLocation
    case restoreFailed(heldPath: String, originalPath: String)

    var errorDescription: String? {
        switch self {
        case .invalidFolderRoot:
            return "The folder path is not an absolute path."
        case .invalidConflictName:
            return "The file is not a Syncthing conflict copy inside this folder."
        case .notARegularFile:
            return "The conflict copy is not a regular file."
        case .identityMismatch:
            return "The conflict copy changed since it was listed; nothing was modified."
        case .noSafeRecoveryLocation:
            return "No safe recovery location exists on the same volume; nothing was modified."
        case .restoreFailed(let heldPath, let originalPath):
            return "The file could not be restored to \(originalPath). Your original bytes are preserved at \(heldPath)."
        }
    }
}

@MainActor
struct ConflictFiles {
    private static let conflictPattern = try! NSRegularExpression(pattern: #"\A(.*?)\.sync-conflict-([0-9]{8}-[0-9]{6})(?:-(?:[A-Z2-7]{7})?)?(\.[^.]*)?\z"#, options: [.dotMatchesLineSeparators])
    private static let conflictTimestamp: DateFormatter = {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.calendar = Calendar(identifier: .gregorian)
        format.timeZone = TimeZone(secondsFromGMT: 0)
        format.dateFormat = "yyyyMMdd-HHmmss"
        format.isLenient = false
        return format
    }()

    private let rootPath: String
    private let protectedComponents: [[String]]
    private let protectedInodes: [FileIdentity]

    init?(folder: SyncthingFolder) {
        guard folder.path.hasPrefix("/"), let canonical = Self.canonicalDirectory(folder.path) else { return nil }
        rootPath = canonical
        let rootComponents = Self.components(of: canonical)
        var protected: [[String]] = []
        var inodes: [FileIdentity] = []
        for name in [".stfolder", ".stversions", ".stignore"] {
            protected.append([name])
            if let identity = Self.identityOfExisting(canonical + "/" + name) {
                inodes.append(identity)
            }
        }
        let marker = folder.markerName
        if !marker.isEmpty, marker != ".stfolder", !marker.hasPrefix("/") {
            let markerComponents = Self.normalizedRelativeComponents(marker)
            if !markerComponents.isEmpty {
                protected.append(markerComponents)
                if let identity = Self.identityOfExisting(canonical + "/" + markerComponents.joined(separator: "/")) {
                    inodes.append(identity)
                }
            }
        }
        let versioning = folder.versioning
        if !versioning.type.isEmpty, versioning.type != "none", versioning.fsType.isEmpty || versioning.fsType == "basic" {
            var archive = versioning.fsPath
            if archive.hasPrefix("~/") {
                archive = NSHomeDirectory() + String(archive.dropFirst())
            }
            let absolute: String
            if archive.isEmpty {
                absolute = canonical + "/.stversions"
            } else if archive.hasPrefix("/") {
                absolute = archive
            } else {
                absolute = canonical + "/" + archive
            }
            if let resolved = Self.canonicalDirectory(absolute) {
                let resolvedComponents = Self.components(of: resolved)
                if resolvedComponents.count > rootComponents.count,
                   zip(resolvedComponents.prefix(rootComponents.count), rootComponents).allSatisfy({ $0.0.utf8.elementsEqual($0.1.utf8) }) {
                    protected.append(Array(resolvedComponents.dropFirst(rootComponents.count)))
                    if let identity = Self.identityOfExisting(resolved) {
                        inodes.append(identity)
                    }
                }
            } else if !archive.isEmpty {
                let standardized = URL(fileURLWithPath: absolute).standardizedFileURL.path
                let standardizedComponents = Self.components(of: standardized)
                if standardizedComponents.count > rootComponents.count,
                   zip(standardizedComponents.prefix(rootComponents.count), rootComponents).allSatisfy({ $0.0.utf8.elementsEqual($0.1.utf8) }) {
                    protected.append(Array(standardizedComponents.dropFirst(rootComponents.count)))
                }
            }
        }
        protectedComponents = protected
        protectedInodes = inodes
    }

    private static func canonicalDirectory(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        let result = String(cString: resolved)
        free(resolved)
        var info = stat()
        guard lstat(result, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else { return nil }
        return result
    }

    private static func identityOfExisting(_ path: String) -> FileIdentity? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        return FileIdentity(statInfo: info)
    }

    private static func normalizedRelativeComponents(_ path: String) -> [String] {
        var out: [String] = []
        for component in path.split(separator: "/") {
            if component == "." { continue }
            if component == ".." {
                if out.isEmpty { return [] }
                out.removeLast()
                continue
            }
            out.append(String(component))
        }
        return out
    }

    private static func components(of path: String) -> [String] {
        path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
    }

    static func conflictNameParts(_ name: String) -> (String, String)? {
        let bytes = name.utf8
        guard !bytes.starts(with: ".syncthing.".utf8), !bytes.starts(with: "~syncthing~".utf8) else { return nil }
        let raw = name as NSString
        let marker = ".sync-conflict-"
        let first = raw.range(of: marker, options: .literal)
        guard first.location != NSNotFound,
              first == raw.range(of: marker, options: [.literal, .backwards]),
              let match = conflictPattern.firstMatch(in: name, range: NSRange(location: 0, length: raw.length)) else { return nil }
        let prefix = raw.substring(with: match.range(at: 1))
        let stamp = raw.substring(with: match.range(at: 2))
        guard let date = conflictTimestamp.date(from: stamp), conflictTimestamp.string(from: date) == stamp else { return nil }
        let extensionRange = match.range(at: 3)
        guard !prefix.isEmpty || extensionRange.location != NSNotFound else { return nil }
        return (prefix, extensionRange.location == NSNotFound ? "" : raw.substring(with: extensionRange))
    }

    private func isProtected(relativeComponents: [String], identity: FileIdentity?) -> Bool {
        for subtree in protectedComponents {
            if relativeComponents.count >= subtree.count, !subtree.isEmpty,
               zip(relativeComponents.prefix(subtree.count), subtree).allSatisfy({ $0.0.utf8.elementsEqual($0.1.utf8) }) {
                return true
            }
        }
        if let identity, protectedInodes.contains(identity) {
            return true
        }
        return false
    }

    func list() -> [ConflictFile] {
        var rootInfo = stat()
        guard lstat(rootPath, &rootInfo) == 0,
              let enumerator = FileManager.default.enumerator(atPath: rootPath) else {
            return []
        }
        let rootIdentity = FileIdentity(statInfo: rootInfo)
        var rows: [ConflictFile] = []
        while let relative = enumerator.nextObject() as? String {
            let components = Self.components(of: relative)
            guard !components.isEmpty else { continue }
            let fullPath = rootPath + "/" + components.joined(separator: "/")
            var info = stat()
            guard lstat(fullPath, &info) == 0 else { continue }
            let identity = FileIdentity(statInfo: info)
            if (info.st_mode & S_IFMT) == S_IFDIR {
                if isProtected(relativeComponents: components, identity: identity) {
                    enumerator.skipDescendents()
                }
                continue
            }
            guard (info.st_mode & S_IFMT) == S_IFREG else { continue }
            guard Self.conflictNameParts(components.last ?? "") != nil else { continue }
            if isProtected(relativeComponents: components, identity: nil) { continue }
            rows.append(ConflictFile(url: URL(fileURLWithPath: fullPath), relativeComponents: components, identity: identity, rootIdentity: rootIdentity))
        }
        return rows.sorted { $0.url.lastPathComponent.localizedCaseInsensitiveCompare($1.url.lastPathComponent) == .orderedAscending }
    }

    private func openDirectory(at path: String, relativeTo base: Int32? = nil, nofollowAny: Bool = true) -> Int32? {
        var flags = O_RDONLY | O_DIRECTORY | O_CLOEXEC
        flags |= nofollowAny ? O_NOFOLLOW_ANY : O_NOFOLLOW
        let fd: Int32
        if let base {
            fd = openat(base, path, flags)
        } else {
            fd = open(path, flags)
        }
        guard fd >= 0 else { return nil }
        return fd
    }

    private struct StageBase {
        let fd: Int32
        let path: String
    }

    private func openExistingDirectory(physicalPath: String) -> Int32? {
        guard let canonical = Self.canonicalDirectory(physicalPath) else { return nil }
        return openDirectory(at: canonical)
    }

    private func selectStageBase(rootFD: Int32, parentFD: Int32) -> StageBase? {
        var parentInfo = stat()
        guard fstat(parentFD, &parentInfo) == 0 else { return nil }
        if let markerFD = openDirectory(at: ".stfolder", relativeTo: rootFD, nofollowAny: false) {
            var markerInfo = stat()
            if fstat(markerFD, &markerInfo) == 0, markerInfo.st_dev == parentInfo.st_dev {
                return StageBase(fd: markerFD, path: rootPath + "/.stfolder")
            }
            close(markerFD)
        }
        let fileManager = FileManager.default
        let rootComponents = Self.components(of: rootPath)
        func outsideRoot(_ path: String) -> Bool {
            let candidate = Self.components(of: path)
            return !(candidate.count >= rootComponents.count
                && zip(candidate.prefix(rootComponents.count), rootComponents).allSatisfy { $0.0.utf8.elementsEqual($0.1.utf8) })
        }
        if let appSupport = try? fileManager.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: false) {
            let recovery = appSupport.appendingPathComponent("RooSync/Conflict Recovery", isDirectory: true)
            if outsideRoot(recovery.path) {
                try? fileManager.createDirectory(at: recovery, withIntermediateDirectories: true)
                if let canonical = Self.canonicalDirectory(recovery.path), outsideRoot(canonical),
                   let fd = openDirectory(at: canonical) {
                    var info = stat()
                    if fstat(fd, &info) == 0, info.st_dev == parentInfo.st_dev {
                        return StageBase(fd: fd, path: canonical)
                    }
                    close(fd)
                }
            }
        }
        let sibling = (rootPath as NSString).deletingLastPathComponent
        if !sibling.isEmpty, sibling != rootPath {
            let recovery = sibling + "/.roosync-conflict-recovery"
            if outsideRoot(recovery) {
                if mkdir(recovery, 0o700) == 0 || errno == EEXIST {
                    if let canonical = Self.canonicalDirectory(recovery), outsideRoot(canonical),
                       let fd = openDirectory(at: canonical) {
                        var info = stat()
                        if fstat(fd, &info) == 0, info.st_dev == parentInfo.st_dev {
                            return StageBase(fd: fd, path: canonical)
                        }
                        close(fd)
                    }
                }
            }
        }
        return nil
    }

    func resolve(_ row: ConflictFile, keep: Bool) throws {
        guard !row.relativeComponents.isEmpty,
              row.relativeComponents.allSatisfy({ $0 != "." && $0 != ".." && !$0.isEmpty && !$0.contains("/") }),
              let leaf = row.relativeComponents.last,
              Self.conflictNameParts(leaf) != nil else {
            throw ConflictResolveError.invalidConflictName
        }
        guard !isProtected(relativeComponents: row.relativeComponents, identity: row.identity) else {
            throw ConflictResolveError.invalidConflictName
        }
        guard let rootFD = openDirectory(at: rootPath) else {
            throw ConflictResolveError.invalidFolderRoot
        }
        defer { close(rootFD) }
        var rootInfo = stat()
        guard fstat(rootFD, &rootInfo) == 0, FileIdentity(statInfo: rootInfo) == row.rootIdentity else {
            throw ConflictResolveError.invalidFolderRoot
        }
        var fd = rootFD
        var walked: [Int32] = []
        var walkFailed = false
        for component in row.relativeComponents.dropLast() {
            if let next = openDirectory(at: component, relativeTo: fd) {
                var dirInfo = stat()
                if fstat(next, &dirInfo) != 0 || protectedInodes.contains(FileIdentity(statInfo: dirInfo)) {
                    close(next)
                    walkFailed = true
                    break
                }
                walked.append(next)
                fd = next
            } else {
                walkFailed = true
                break
            }
        }
        if walkFailed {
            for opened in walked { close(opened) }
            throw ConflictResolveError.invalidConflictName
        }
        let parentFD = fd
        let walkedTail = walked.dropLast()
        defer {
            for opened in walkedTail { close(opened) }
            if let last = walked.last { close(last) }
        }

        var info = stat()
        guard fstatat(parentFD, leaf, &info, AT_SYMLINK_NOFOLLOW) == 0,
              (info.st_mode & S_IFMT) == S_IFREG else {
            throw ConflictResolveError.notARegularFile
        }
        guard FileIdentity(statInfo: info) == row.identity else {
            throw ConflictResolveError.identityMismatch
        }

        guard let stageBase = selectStageBase(rootFD: rootFD, parentFD: parentFD) else {
            throw ConflictResolveError.noSafeRecoveryLocation
        }
        defer { close(stageBase.fd) }

        let stageName = UUID().uuidString
        guard mkdirat(stageBase.fd, stageName, 0o700) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let openedStage = openDirectory(at: stageName, relativeTo: stageBase.fd, nofollowAny: false)
        guard let stageFD = openedStage else {
            let stageError = errno
            unlinkat(stageBase.fd, stageName, AT_REMOVEDIR)
            throw POSIXError(POSIXErrorCode(rawValue: stageError) ?? .EIO)
        }
        defer { close(stageFD) }

        let originalPath = row.url.path
        let heldPath = stageBase.path + "/" + stageName + "/" + leaf

        if renameatx_np(parentFD, leaf, stageFD, leaf, UInt32(RENAME_EXCL)) != 0 {
            let claimError = errno
            unlinkat(stageBase.fd, stageName, AT_REMOVEDIR)
            if claimError == ENOENT {
                throw ConflictResolveError.identityMismatch
            }
            throw POSIXError(POSIXErrorCode(rawValue: claimError) ?? .EIO)
        }

        func rollback() throws {
            if renameatx_np(stageFD, leaf, parentFD, leaf, UInt32(RENAME_EXCL)) != 0 {
                throw ConflictResolveError.restoreFailed(heldPath: heldPath, originalPath: originalPath)
            }
            unlinkat(stageBase.fd, stageName, AT_REMOVEDIR)
        }

        var heldInfo = stat()
        guard fstatat(stageFD, leaf, &heldInfo, AT_SYMLINK_NOFOLLOW) == 0,
              (heldInfo.st_mode & S_IFMT) == S_IFREG,
              FileIdentity(statInfo: heldInfo) == row.identity else {
            try rollback()
            throw ConflictResolveError.identityMismatch
        }

        if !keep {
            guard unlinkat(stageFD, leaf, 0) == 0 else {
                let unlinkError = errno
                try rollback()
                throw POSIXError(POSIXErrorCode(rawValue: unlinkError) ?? .EIO)
            }
            unlinkat(stageBase.fd, stageName, AT_REMOVEDIR)
            return
        }

        guard let (originalName, extensionSuffix) = Self.conflictNameParts(leaf) else {
            try rollback()
            throw ConflictResolveError.invalidConflictName
        }
        var suffix = 0
        var lastError: Int32 = 0
        var moved = false
        while !moved {
            let candidateName: String
            if suffix == 0 {
                candidateName = "\(originalName) (conflict copy)\(extensionSuffix)"
            } else {
                candidateName = "\(originalName) (conflict copy \(suffix + 1))\(extensionSuffix)"
            }
            if renameatx_np(stageFD, leaf, parentFD, candidateName, UInt32(RENAME_EXCL)) == 0 {
                moved = true
            } else {
                lastError = errno
                if lastError != EEXIST { break }
                suffix += 1
            }
        }
        if !moved {
            try rollback()
            throw POSIXError(POSIXErrorCode(rawValue: lastError) ?? .EIO)
        }
        unlinkat(stageBase.fd, stageName, AT_REMOVEDIR)
    }
}
