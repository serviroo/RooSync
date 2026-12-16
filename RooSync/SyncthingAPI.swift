import Foundation
import os

struct SyncthingDevice: Decodable, Identifiable, Equatable, Sendable {
    let deviceID: String
    let name: String
    let addresses: [String]?
    let untrusted: Bool?
    let allowedNetworks: [String]?

    var id: String { deviceID }
    var displayName: String { nonBlank(name, or: String(deviceID.prefix(7))) }
    var isUntrusted: Bool { untrusted ?? false }
}

struct SyncthingFolder: Decodable, Identifiable, Equatable, Sendable {
    let id: String
    let label: String
    let path: String
    let paused: Bool
    let devices: [FolderShare]
    let type: String

    init(id: String, label: String, path: String, paused: Bool, devices: [FolderShare], type: String) {
        self.id = id
        self.label = label
        self.path = path
        self.paused = paused
        self.devices = devices
        self.type = type
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        label = try values.decodeIfPresent(String.self, forKey: .label) ?? id
        path = try values.decodeIfPresent(String.self, forKey: .path) ?? ""
        paused = try values.decodeIfPresent(Bool.self, forKey: .paused) ?? false
        devices = try values.decodeIfPresent([FolderShare].self, forKey: .devices) ?? []
        type = try values.decodeIfPresent(String.self, forKey: .type) ?? "sendreceive"
    }

    var displayName: String { nonBlank(label, or: id) }

    private enum CodingKeys: String, CodingKey {
        case id, label, path, paused, devices, type
    }
}

struct FolderShare: Decodable, Identifiable, Equatable, Sendable {
    let deviceID: String
    let isEncrypted: Bool
    var id: String { deviceID }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        deviceID = try values.decode(String.self, forKey: .deviceID)
        if let encrypted = try values.decodeIfPresent(Bool.self, forKey: .encrypted) {
            isEncrypted = encrypted
        } else {
            let secret = try values.decodeIfPresent(String.self, forKey: .encryptionPassword) ?? ""
            isEncrypted = !secret.isEmpty
        }
    }

    private enum CodingKeys: String, CodingKey {
        case deviceID, encryptionPassword, encrypted
    }
}

struct FolderStatus: Decodable, Equatable, Sendable {
    let state: String
    let error: String
    let globalBytes: Int64
    let inSyncBytes: Int64
    let needBytes: Int64
    let pullErrors: Int
    let needFiles: Int
    let needDirectories: Int
    let needSymlinks: Int
    let needDeletes: Int
    let stateChanged: Date?
    let sequence: Int64

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        state = try values.decode(String.self, forKey: .state)
        error = try values.decodeIfPresent(String.self, forKey: .error) ?? ""
        globalBytes = try values.decodeIfPresent(Int64.self, forKey: .globalBytes) ?? 0
        inSyncBytes = try values.decodeIfPresent(Int64.self, forKey: .inSyncBytes) ?? 0
        needBytes = try values.decodeIfPresent(Int64.self, forKey: .needBytes) ?? 0
        pullErrors = try values.decodeIfPresent(Int.self, forKey: .pullErrors) ?? 0
        needFiles = try values.decodeIfPresent(Int.self, forKey: .needFiles) ?? 0
        needDirectories = try values.decodeIfPresent(Int.self, forKey: .needDirectories) ?? 0
        needSymlinks = try values.decodeIfPresent(Int.self, forKey: .needSymlinks) ?? 0
        needDeletes = try values.decodeIfPresent(Int.self, forKey: .needDeletes) ?? 0
        sequence = try values.decodeIfPresent(Int64.self, forKey: .sequence) ?? 0
        if let raw = try values.decodeIfPresent(String.self, forKey: .stateChanged) {
            stateChanged = parseSyncthingDate(raw)
        } else {
            stateChanged = nil
        }
    }

    private enum CodingKeys: String, CodingKey {
        case state, error, globalBytes, inSyncBytes, needBytes, pullErrors, needFiles, needDirectories, needSymlinks, needDeletes, stateChanged, sequence
    }

    var fractionComplete: Double {
        guard globalBytes > 0 else { return 1 }
        return min(1, max(0, Double(inSyncBytes) / Double(globalBytes)))
    }

    var isScanning: Bool {
        state == "scanning" || state == "scan-waiting"
    }

    var isCleaning: Bool {
        state == "cleaning" || state == "clean-waiting"
    }

    var isTransferring: Bool {
        ["syncing", "sync-preparing", "sync-waiting"].contains(state)
    }

    var summary: String {
        if pullErrors > 0 || state == "error" || !error.isEmpty { return "Error" }
        if state == "stopped" || state == "unavailable" { return "Stopped" }
        if state == "paused" { return "Paused" }
        if isScanning { return "Scanning" }
        if isCleaning { return "Cleaning" }
        if isTransferring || needBytes > 0 { return "Syncing" }
        return state == "idle" ? "Idle" : state.capitalized
    }

    var isSyncing: Bool {
        isTransferring || isScanning || isCleaning
    }

    var percentComplete: Int {
        Int((fractionComplete * 100).rounded())
    }
}

struct PendingDevice: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let address: String

    var displayName: String { nonBlank(name, or: String(id.prefix(7))) }
}

struct PendingFolder: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let deviceID: String

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id.utf8.elementsEqual(rhs.id.utf8) && lhs.deviceID == rhs.deviceID && lhs.name == rhs.name
    }

    var rowID: String { id + "\u{1F}" + deviceID }
    var displayName: String { nonBlank(name, or: id) }
}

struct DeviceConfigurationRecord: Decodable, Equatable, Sendable {
    let deviceID: String
    let name: String
    let addresses: [String]
    let allowedNetworks: [String]
    let autoAcceptFolders: Bool
    let introducer: Bool
    let untrusted: Bool

    init(deviceID: String, name: String, addresses: [String], allowedNetworks: [String], autoAcceptFolders: Bool, introducer: Bool, untrusted: Bool) {
        self.deviceID = deviceID
        self.name = name
        self.addresses = addresses
        self.allowedNetworks = allowedNetworks
        self.autoAcceptFolders = autoAcceptFolders
        self.introducer = introducer
        self.untrusted = untrusted
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        deviceID = try values.decode(String.self, forKey: .deviceID)
        name = try values.decodeIfPresent(String.self, forKey: .name) ?? ""
        addresses = try values.decodeIfPresent([String].self, forKey: .addresses) ?? []
        allowedNetworks = try values.decodeIfPresent([String].self, forKey: .allowedNetworks) ?? []
        autoAcceptFolders = try values.decodeIfPresent(Bool.self, forKey: .autoAcceptFolders) ?? false
        introducer = try values.decodeIfPresent(Bool.self, forKey: .introducer) ?? false
        untrusted = try values.decodeIfPresent(Bool.self, forKey: .untrusted) ?? false
    }

    private enum CodingKeys: String, CodingKey {
        case deviceID, name, addresses, allowedNetworks, autoAcceptFolders, introducer, untrusted
    }
}

struct SystemStatusPayload: Sendable {
    let myID: String
    let rawJSON: String
}

struct SyncthingOptions: Decodable, Equatable, Sendable {
    let localAnnounceEnabled: Bool
    let globalAnnounceEnabled: Bool
    let relaysEnabled: Bool
    let natEnabled: Bool
    let maxSendKbps: Int
    let maxRecvKbps: Int

    init(localAnnounceEnabled: Bool, globalAnnounceEnabled: Bool, relaysEnabled: Bool, natEnabled: Bool, maxSendKbps: Int, maxRecvKbps: Int) {
        self.localAnnounceEnabled = localAnnounceEnabled
        self.globalAnnounceEnabled = globalAnnounceEnabled
        self.relaysEnabled = relaysEnabled
        self.natEnabled = natEnabled
        self.maxSendKbps = maxSendKbps
        self.maxRecvKbps = maxRecvKbps
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        localAnnounceEnabled = try values.decodeIfPresent(Bool.self, forKey: .localAnnounceEnabled) ?? true
        globalAnnounceEnabled = try values.decodeIfPresent(Bool.self, forKey: .globalAnnounceEnabled) ?? true
        relaysEnabled = try values.decodeIfPresent(Bool.self, forKey: .relaysEnabled) ?? true
        natEnabled = try values.decodeIfPresent(Bool.self, forKey: .natEnabled) ?? true
        maxSendKbps = try values.decodeIfPresent(Int.self, forKey: .maxSendKbps) ?? 0
        maxRecvKbps = try values.decodeIfPresent(Int.self, forKey: .maxRecvKbps) ?? 0
    }

    private enum CodingKeys: String, CodingKey {
        case localAnnounceEnabled, globalAnnounceEnabled, relaysEnabled, natEnabled, maxSendKbps, maxRecvKbps
    }
}

struct SyncthingOptionsPatch: Encodable, Sendable {
    let localAnnounceEnabled: Bool
    let globalAnnounceEnabled: Bool
    let relaysEnabled: Bool
    let natEnabled: Bool
    let maxSendKbps: Int
    let maxRecvKbps: Int
}

struct ConnectionEntry: Equatable, Sendable {
    let connected: Bool
    let type: String
    let inBytesTotal: Int64
    let outBytesTotal: Int64
}

struct ConnectionsSnapshot: Equatable, Sendable {
    let devices: [String: ConnectionEntry]
    let totalInBytes: Int64
    let totalOutBytes: Int64
}

struct SyncthingEvent: Decodable, Sendable {
    let id: Int
    let type: String
    let data: [String: JSONEventValue]?

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(Int.self, forKey: .id)
        type = try values.decode(String.self, forKey: .type)
        if let raw = try values.decodeIfPresent(JSONEventValue.self, forKey: .data), case .object(let object) = raw {
            data = object
        } else {
            data = nil
        }
    }

    private enum CodingKeys: String, CodingKey {
        case id, type, data
    }
}

struct RooSyncSnapshotPayload: Sendable {
    let myID: String
    let devices: [SyncthingDevice]
    let folders: [SyncthingFolder]
    let statuses: [String: FolderStatus]
    let transfers: [String: FolderTransfers]
    let connections: ConnectionsSnapshot
    let deviceLastSeen: [String: Date]
    let pendingDevices: [PendingDevice]?
    let pendingFoldersResult: Result<[PendingFolder], Error>?
    let discovery: [String: [String]]
    let options: SyncthingOptions
}

func parseSyncthingDate(_ raw: String) -> Date? {
    let bytes = Array(raw.utf8)
    let count = bytes.count
    guard count >= 20,
          bytes[4] == 0x2D, bytes[7] == 0x2D,
          (bytes[10] == 0x54 || bytes[10] == 0x74 || bytes[10] == 0x20),
          bytes[13] == 0x3A, bytes[16] == 0x3A else {
        return nil
    }
    func digit(_ index: Int) -> Int? {
        let b = bytes[index]
        guard b >= 0x30 && b <= 0x39 else { return nil }
        return Int(b - 0x30)
    }
    func parse2(_ start: Int) -> Int? {
        guard let a = digit(start), let b = digit(start + 1) else { return nil }
        return a * 10 + b
    }
    func parse4(_ start: Int) -> Int? {
        guard let a = parse2(start), let b = parse2(start + 2) else { return nil }
        return a * 100 + b
    }
    guard let year = parse4(0), let month = parse2(5), let day = parse2(8),
          let hour = parse2(11), let minute = parse2(14), let second = parse2(17),
          (1...12).contains(month), (1...31).contains(day),
          (0...23).contains(hour), (0...59).contains(minute), (0...60).contains(second) else {
        return nil
    }
    var index = 19
    var fractionalSeconds: Double = 0
    if index < count && bytes[index] == 0x2E {
        index += 1
        var scale = 0.1
        var digits = 0
        while index < count, let d = digit(index) {
            if digits < 9 {
                fractionalSeconds += Double(d) * scale
                scale *= 0.1
            }
            digits += 1
            index += 1
        }
        guard digits > 0 else { return nil }
    }
    var tzOffsetSeconds = 0
    guard index < count else { return nil }
    if bytes[index] == 0x5A || bytes[index] == 0x7A {
        index += 1
    } else if bytes[index] == 0x2B || bytes[index] == 0x2D {
        let sign = bytes[index] == 0x2B ? 1 : -1
        index += 1
        guard index + 5 <= count, bytes[index + 2] == 0x3A,
              let tzHour = parse2(index), let tzMin = parse2(index + 3),
              (0...23).contains(tzHour), (0...59).contains(tzMin) else {
            return nil
        }
        tzOffsetSeconds = sign * (tzHour * 3600 + tzMin * 60)
        index += 5
    } else {
        return nil
    }
    guard index == count else { return nil }

    let y = month <= 2 ? year - 1 : year
    let era = (y >= 0 ? y : y - 399) / 400
    let yoe = y - era * 400
    let mp = month + (month > 2 ? -3 : 9)
    let doy = (153 * mp + 2) / 5 + day - 1
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
    let daysSinceEpoch = era * 146097 + doe - 719468
    let totalSeconds = Double(daysSinceEpoch * 86400 + hour * 3600 + minute * 60 + second - tzOffsetSeconds) + fractionalSeconds
    return Date(timeIntervalSince1970: totalSeconds)
}

func nonBlank(_ name: String, or fallback: String) -> String {
    name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? fallback : name
}

final class SyncthingAPI: Sendable {
    private struct Endpoint: Sendable {
        var host: String
        var port: Int
    }

    private let apiKey: String
    private let session: URLSession
    private let eventSession: URLSession
    private let endpoint: OSAllocatedUnfairLock<Endpoint>

    private static let pathComponentCharacters = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")

    init(apiKey: String, apiAddress: String = "127.0.0.1:8384") {
        self.apiKey = apiKey
        endpoint = OSAllocatedUnfairLock(initialState: Self.parseAddress(apiAddress))
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 45
        session = URLSession(configuration: configuration)
        let eventConfiguration = URLSessionConfiguration.ephemeral
        eventConfiguration.timeoutIntervalForRequest = 35
        eventConfiguration.timeoutIntervalForResource = 40
        eventSession = URLSession(configuration: eventConfiguration)
    }

    func updateAddress(_ address: String) {
        let parsed = Self.parseAddress(address)
        endpoint.withLock { $0 = parsed }
    }

    private static func parseAddress(_ apiAddress: String) -> Endpoint {
        var parsedHost = apiAddress
        var parsedPort = 8384
        if apiAddress.hasPrefix("["), let closing = apiAddress.firstIndex(of: "]") {
            parsedHost = String(apiAddress[apiAddress.index(after: apiAddress.startIndex)..<closing])
            let remainder = apiAddress[apiAddress.index(after: closing)...]
            if remainder.hasPrefix(":"), let parsed = Int(remainder.dropFirst()) {
                parsedPort = parsed
            }
        } else if let colon = apiAddress.lastIndex(of: ":") {
            parsedHost = String(apiAddress[..<colon])
            if let parsed = Int(apiAddress[apiAddress.index(after: colon)...]) {
                parsedPort = parsed
            }
        }
        return Endpoint(host: parsedHost, port: parsedPort)
    }

    func status() async throws -> String {
        let value = try await json("/rest/system/status") as? [String: Any]
        guard let deviceID = value?["myID"] as? String else { throw APIError.invalidResponse }
        return deviceID
    }

    func systemStatus() async throws -> SystemStatusPayload {
        let data = try await request("/rest/system/status")
        guard let value = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let myID = value["myID"] as? String, !myID.isEmpty else {
            throw APIError.invalidResponse
        }
        return SystemStatusPayload(myID: myID, rawJSON: String(decoding: data, as: UTF8.self))
    }

    func ping() async throws {
        _ = try await request("/rest/roosync/v1/ping", timeout: 3)
    }

    func snapshot(includeDiscovery: Bool = true, includeTransfers: Bool = true) async throws -> RooSyncSnapshotPayload {
        struct SnapshotFolderRow: Decodable {
            let id: String
            let label: String?
            let path: String?
            let paused: Bool?
            let devices: [FolderShare]?
            let type: String?
            let status: FolderStatus?
            let transfer: FolderTransfers?
        }
        struct SnapshotConnectionsTotal: Decodable {
            let inBytesTotal: Int64?
            let outBytesTotal: Int64?
        }
        struct SnapshotConnectionEntry: Decodable {
            let connected: Bool?
            let type: String?
            let inBytesTotal: Int64?
            let outBytesTotal: Int64?
        }
        struct SnapshotConnections: Decodable {
            let connections: [String: SnapshotConnectionEntry]?
            let total: SnapshotConnectionsTotal?
        }
        struct SnapshotDeviceStat: Decodable {
            let lastSeen: String?
        }
        struct SnapshotPendingDevice: Decodable {
            let name: String?
            let deviceName: String?
            let address: String?
        }
        struct SnapshotPendingOffer: Decodable {
            let label: String?
        }
        struct SnapshotPendingFolder: Decodable {
            let offeredBy: [String: SnapshotPendingOffer]?
        }
        struct SnapshotDiscoveryEntry: Decodable {
            let addresses: [String]?
        }
        struct RawSnapshot: Decodable {
            let myID: String
            let devices: [SyncthingDevice]?
            let folders: [SnapshotFolderRow]?
            let connections: SnapshotConnections?
            let deviceStats: [String: SnapshotDeviceStat]?
            let pendingDevices: [String: SnapshotPendingDevice]?
            let pendingFolders: [String: SnapshotPendingFolder]?
            let discovery: [String: SnapshotDiscoveryEntry]?
            let options: SyncthingOptions?
        }

        var query: [URLQueryItem] = []
        if includeDiscovery {
            query.append(URLQueryItem(name: "includeDiscovery", value: "1"))
        }
        if includeTransfers {
            query.append(URLQueryItem(name: "includeTransfers", value: "1"))
        }
        let data = try await request("/rest/roosync/v1/snapshot", query: query)
        let pendingFolderKeys = try objectKeys(in: data, nestedKey: "pendingFolders")
        let raw = try JSONDecoder().decode(RawSnapshot.self, from: data)

        var decodedFolders: [SyncthingFolder] = []
        var decodedStatuses: [String: FolderStatus] = [:]
        var decodedTransfers: [String: FolderTransfers] = [:]
        for row in raw.folders ?? [] {
            decodedFolders.append(SyncthingFolder(
                id: row.id,
                label: row.label ?? row.id,
                path: row.path ?? "",
                paused: row.paused ?? false,
                devices: row.devices ?? [],
                type: row.type ?? "sendreceive"
            ))
            if let st = row.status {
                decodedStatuses[row.id] = st
            }
            if let tr = row.transfer {
                decodedTransfers[row.id] = tr
            }
        }
        let configuredFolderIDs = decodedFolders.map(\.id)
        if hasCanonicalFolderIDCollision(configuredFolderIDs) {
            throw APIError.configuredFolderIDCollision
        }
        let pendingCollision = hasCanonicalFolderIDCollision(pendingFolderKeys)

        var connDevices: [String: ConnectionEntry] = [:]
        for (id, entry) in raw.connections?.connections ?? [:] {
            connDevices[id] = ConnectionEntry(
                connected: entry.connected ?? false,
                type: entry.type ?? "",
                inBytesTotal: entry.inBytesTotal ?? 0,
                outBytesTotal: entry.outBytesTotal ?? 0
            )
        }
        let connSnap = ConnectionsSnapshot(
            devices: connDevices,
            totalInBytes: raw.connections?.total?.inBytesTotal ?? 0,
            totalOutBytes: raw.connections?.total?.outBytesTotal ?? 0
        )

        var seen: [String: Date] = [:]
        for (id, stat) in raw.deviceStats ?? [:] {
            if let ts = stat.lastSeen, let date = parseSyncthingDate(ts), date.timeIntervalSince1970 > 0 {
                seen[id] = date
            }
        }

        let pendingDevs: [PendingDevice]? = raw.pendingDevices.map { rawDevices in
            rawDevices.map { key, info in
                PendingDevice(id: key, name: info.name ?? info.deviceName ?? key, address: info.address ?? "")
            }.sorted {
                let order = $0.displayName.localizedCaseInsensitiveCompare($1.displayName)
                return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
            }
        }

        let pendingFoldersRes: Result<[PendingFolder], Error>?
        if raw.pendingFolders == nil {
            pendingFoldersRes = nil
        } else if pendingCollision {
            pendingFoldersRes = .failure(APIError.canonicalFolderIDCollision)
        } else {
            let offers = (raw.pendingFolders ?? [:]).flatMap { folderID, info in
                (info.offeredBy ?? [:]).map { deviceID, offer in
                    PendingFolder(id: folderID, name: offer.label ?? folderID, deviceID: deviceID)
                }
            }.sorted {
                let nameOrder = $0.displayName.localizedCaseInsensitiveCompare($1.displayName)
                if nameOrder != .orderedSame { return nameOrder == .orderedAscending }
                if $0.id != $1.id { return $0.id < $1.id }
                return $0.deviceID < $1.deviceID
            }
            pendingFoldersRes = .success(offers)
        }

        var disc: [String: [String]] = [:]
        for (key, entry) in raw.discovery ?? [:] {
            if let addrs = entry.addresses {
                disc[key] = addrs
            }
        }

        return RooSyncSnapshotPayload(
            myID: raw.myID,
            devices: raw.devices ?? [],
            folders: decodedFolders,
            statuses: decodedStatuses,
            transfers: decodedTransfers,
            connections: connSnap,
            deviceLastSeen: seen,
            pendingDevices: pendingDevs,
            pendingFoldersResult: pendingFoldersRes,
            discovery: disc,
            options: raw.options ?? SyncthingOptions(
                localAnnounceEnabled: true,
                globalAnnounceEnabled: true,
                relaysEnabled: true,
                natEnabled: true,
                maxSendKbps: 0,
                maxRecvKbps: 0
            )
        )
    }

    func pinDevice(_ deviceID: String, address: String, networks: [String]) async throws {
        try await send(try deviceConfigPath(deviceID), method: "PATCH", json: [
            "addresses": [address],
            "allowedNetworks": networks
        ])
    }

    func addPairedDevice(id: String, address: String, allowedNetworks: [String]) async throws {
        var value = try await json("/rest/config/defaults/device") as? [String: Any] ?? [:]
        value["deviceID"] = id.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        value["name"] = ""
        value["addresses"] = [address]
        value["allowedNetworks"] = allowedNetworks
        value["autoAcceptFolders"] = false
        value["introducer"] = false
        try await send("/rest/config/devices", method: "POST", json: value)
    }

    func devices() async throws -> [SyncthingDevice] {
        try await decoded("/rest/config/devices")
    }

    func connectionsSnapshot() async throws -> ConnectionsSnapshot {
        struct TotalPayload: Decodable {
            let inBytesTotal: Int64?
            let outBytesTotal: Int64?
        }
        struct EntryPayload: Decodable {
            let connected: Bool?
            let type: String?
            let inBytesTotal: Int64?
            let outBytesTotal: Int64?
        }
        struct ResponsePayload: Decodable {
            let connections: [String: EntryPayload]?
            let total: TotalPayload?
        }
        let data = try await request("/rest/system/connections")
        let payload = try JSONDecoder().decode(ResponsePayload.self, from: data)
        var devices: [String: ConnectionEntry] = [:]
        for (id, entry) in payload.connections ?? [:] {
            devices[id] = ConnectionEntry(
                connected: entry.connected ?? false,
                type: entry.type ?? "",
                inBytesTotal: entry.inBytesTotal ?? 0,
                outBytesTotal: entry.outBytesTotal ?? 0
            )
        }
        return ConnectionsSnapshot(
            devices: devices,
            totalInBytes: payload.total?.inBytesTotal ?? 0,
            totalOutBytes: payload.total?.outBytesTotal ?? 0
        )
    }

    func connections() async throws -> Set<String> {
        let snapshot = try await connectionsSnapshot()
        return Set(snapshot.devices.filter { $0.value.connected }.map(\.key))
    }

    func deviceStats() async throws -> [String: Date] {
        let value = try await json("/rest/stats/device") as? [String: Any] ?? [:]
        var seen: [String: Date] = [:]
        for (id, entry) in value {
            guard let record = entry as? [String: Any],
                  let raw = record["lastSeen"] as? String,
                  let date = parseSyncthingDate(raw),
                  date.timeIntervalSince1970 > 0 else { continue }
            seen[id] = date
        }
        return seen
    }

    func renameDevice(_ id: String, name: String) async throws {
        try await send(try deviceConfigPath(id), method: "PATCH", json: ["name": name])
    }

    func folders() async throws -> [SyncthingFolder] {
        try await decoded("/rest/config/folders")
    }

    func folderStatus(_ id: String) async throws -> FolderStatus {
        try await decoded("/rest/db/status", query: [URLQueryItem(name: "folder", value: id)])
    }

    func transfers(_ folderID: String, page: Int = 1) async throws -> FolderTransfers {
        try await decoded("/rest/roosync/v1/transfers", query: [
            URLQueryItem(name: "folder", value: folderID),
            URLQueryItem(name: "page", value: String(page)),
            URLQueryItem(name: "perpage", value: "100")
        ])
    }

    func prioritize(_ file: String, folderID: String) async throws {
        try await send("/rest/db/prio", query: [
            URLQueryItem(name: "folder", value: folderID),
            URLQueryItem(name: "file", value: file),
            URLQueryItem(name: "perpage", value: "100")
        ], method: "POST")
    }

    func setOrder(_ order: String, folderID: String) async throws {
        try await send("/rest/roosync/v1/folder", query: [URLQueryItem(name: "folder", value: folderID)], method: "PATCH", json: ["order": order])
    }

    func setDataSaver(_ enabled: Bool, folderID: String) async throws {
        try await send("/rest/roosync/v1/folder", query: [URLQueryItem(name: "folder", value: folderID)], method: "PATCH", json: ["rooDataSaver": enabled])
    }

    func reportNetwork(metered: Bool, usable: Bool, changed: Bool) async throws {
        try await send("/rest/roosync/v1/network", method: "POST", json: [
            "metered": metered,
            "usable": usable,
            "changed": changed
        ])
    }

    func addDevice(id: String, name: String, address: String? = nil, allowedNetworks: [String]? = nil) async throws {
        var value = try await json("/rest/config/defaults/device") as? [String: Any] ?? [:]
        value["deviceID"] = id.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        value["name"] = nonBlank(name, or: "")
        if let address, !address.isEmpty { value["addresses"] = [address] }
        if let allowedNetworks { value["allowedNetworks"] = allowedNetworks }
        value["autoAcceptFolders"] = false
        value["introducer"] = false
        try await send("/rest/config/devices", method: "POST", json: value)
    }

    func discovery() async throws -> [String: [String]] {
        let value = try await json("/rest/system/discovery") as? [String: Any] ?? [:]
        var out: [String: [String]] = [:]
        for (key, entry) in value {
            guard let record = entry as? [String: Any],
                  let addresses = record["addresses"] as? [String] else { continue }
            out[key] = addresses
        }
        return out
    }

    func deviceDefaultNetworks() async throws -> [String] {
        let value = try await json("/rest/config/defaults/device") as? [String: Any] ?? [:]
        return value["allowedNetworks"] as? [String] ?? []
    }

    func deviceConfigurations() async throws -> [DeviceConfigurationRecord] {
        try await decoded("/rest/config/devices")
    }

    func setAllowedNetworks(_ networks: [String], deviceID: String) async throws {
        try await send(try deviceConfigPath(deviceID), method: "PATCH", json: ["allowedNetworks": networks])
    }

    func addFolder(id: String, name: String, path: String) async throws {
        var value = try await json("/rest/config/defaults/folder") as? [String: Any] ?? [:]
        value["id"] = id
        value["label"] = name
        value["path"] = path
        value["devices"] = [[String: String]]()
        try await send("/rest/config/folders", method: "POST", json: value)
    }

    func acceptNewOffer(_ folder: PendingFolder, base: String) async throws {
        try await send(
            "/rest/roosync/v1/accept-new",
            method: "POST",
            json: ["folderID": folder.id, "deviceID": folder.deviceID, "label": folder.name, "base": base]
        )
    }

    func folderDefaultType() async throws -> String {
        let value = try await json("/rest/config/defaults/folder") as? [String: Any] ?? [:]
        return value["type"] as? String ?? "sendreceive"
    }

    func updateFolderPath(_ folderID: String, path: String) async throws {
        try await send(try folderConfigPath(folderID), method: "PATCH", json: ["path": path])
    }

    func setFolderSharing(_ folderID: String, deviceIDs: [String]) async throws {
        let route = try folderConfigPath(folderID)
        var value = try await json(route) as? [String: Any] ?? [:]
        value["devices"] = deviceIDs.map { ["deviceID": $0] }
        try await send(route, method: "PUT", json: value)
    }

    func setPaused(_ paused: Bool, folderID: String) async throws {
        try await send(try folderConfigPath(folderID), method: "PATCH", json: ["paused": paused])
    }

    func scan(_ folderID: String) async throws {
        try await send("/rest/roosync/v1/scan", query: [URLQueryItem(name: "folder", value: folderID)], method: "POST")
    }

    func scanAll() async throws {
        try await send("/rest/roosync/v1/scan", method: "POST")
    }

    func ignores(_ folderID: String) async throws -> String {
        let data = try await request("/rest/db/ignores", query: [URLQueryItem(name: "folder", value: folderID)])
        if let value = try JSONSerialization.jsonObject(with: data) as? [String: Any],
           let patterns = value["ignore"] as? [String] {
            return patterns.joined(separator: "\n")
        }
        return ""
    }

    func setIgnores(_ content: String, folderID: String) async throws {
        let patterns = content.components(separatedBy: .newlines)
        try await send("/rest/db/ignores", query: [URLQueryItem(name: "folder", value: folderID)], method: "POST", json: ["ignore": patterns])
    }

    func pendingDevices() async throws -> [PendingDevice] {
        let value = try await json("/rest/cluster/pending/devices") as? [String: [String: Any]] ?? [:]
        return value.map { key, info in
            PendingDevice(id: key, name: info["name"] as? String ?? info["deviceName"] as? String ?? key, address: info["address"] as? String ?? "")
        }.sorted {
            let order = $0.displayName.localizedCaseInsensitiveCompare($1.displayName)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }

    func dismissPendingDevice(_ deviceID: String) async throws {
        try await send("/rest/cluster/pending/devices", query: [URLQueryItem(name: "device", value: deviceID)], method: "DELETE")
    }

    func dismissPendingFolder(folderID: String, deviceID: String) async throws {
        try await send("/rest/cluster/pending/folders", query: [
            URLQueryItem(name: "folder", value: folderID),
            URLQueryItem(name: "device", value: deviceID)
        ], method: "DELETE")
    }

    func pendingFolders() async throws -> [PendingFolder] {
        let data = try await request("/rest/cluster/pending/folders")
        let folderIDs = try objectKeys(in: data, nestedKey: nil)
        guard !hasCanonicalFolderIDCollision(folderIDs) else {
            throw APIError.canonicalFolderIDCollision
        }
        let value = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) as? [String: [String: Any]] ?? [:]
        return value.flatMap { folderID, info in
            let offers = info["offeredBy"] as? [String: [String: Any]] ?? [:]
            return offers.map { deviceID, offer in
                PendingFolder(id: folderID, name: offer["label"] as? String ?? folderID, deviceID: deviceID)
            }
        }.sorted {
            let nameOrder = $0.displayName.localizedCaseInsensitiveCompare($1.displayName)
            if nameOrder != .orderedSame { return nameOrder == .orderedAscending }
            if $0.id != $1.id { return $0.id < $1.id }
            return $0.deviceID < $1.deviceID
        }
    }

    func events(since: Int, limit: Int? = nil, timeout: Int = 20) async throws -> [SyncthingEvent] {
        var query = [
            URLQueryItem(name: "since", value: String(since)),
            URLQueryItem(name: "timeout", value: String(timeout)),
            URLQueryItem(name: "events", value: "StateChanged,FolderSummary,DeviceConnected,DeviceDisconnected,ConfigSaved,PendingDevicesChanged,PendingFoldersChanged,ItemFinished,FolderErrors,FolderCompletion,LocalIndexUpdated,RemoteIndexUpdated")
        ]
        if let limit {
            query.append(URLQueryItem(name: "limit", value: String(limit)))
        }
        return try await decoded("/rest/events", query: query, longPoll: true)
    }

    private func objectKeys(in data: Data, nestedKey: String?) throws -> [String] {
        try data.withUnsafeBytes { buffer -> [String] in
            let bytes = buffer.bindMemory(to: UInt8.self)
            var index = 0

            func skipWhitespace() {
                while index < bytes.count {
                    switch bytes[index] {
                    case 0x20, 0x09, 0x0A, 0x0D:
                        index += 1
                    default:
                        return
                    }
                }
            }

            func parseString() throws -> String {
                guard index < bytes.count, bytes[index] == 0x22 else { throw APIError.invalidResponse }
                let start = index + 1
                index += 1
                var escaped = false
                var hasEscape = false
                while index < bytes.count {
                    let byte = bytes[index]
                    if escaped {
                        escaped = false
                    } else if byte == 0x5C {
                        escaped = true
                        hasEscape = true
                    } else if byte == 0x22 {
                        if !hasEscape {
                            let key = String(decoding: bytes[start..<index], as: UTF8.self)
                            index += 1
                            return key
                        }
                        index += 1
                        return try JSONDecoder().decode(String.self, from: Data(bytes[(start - 1)..<index]))
                    }
                    index += 1
                }
                throw APIError.invalidResponse
            }

            func skipValue() throws {
                skipWhitespace()
                guard index < bytes.count else { throw APIError.invalidResponse }
                if bytes[index] == 0x22 {
                    _ = try parseString()
                    return
                }
                var depth = 0
                var insideString = false
                var escaped = false
                while index < bytes.count {
                    let byte = bytes[index]
                    if insideString {
                        if escaped {
                            escaped = false
                        } else if byte == 0x5C {
                            escaped = true
                        } else if byte == 0x22 {
                            insideString = false
                        }
                    } else if byte == 0x22 {
                        insideString = true
                    } else if byte == 0x7B || byte == 0x5B {
                        depth += 1
                    } else if byte == 0x7D || byte == 0x5D {
                        if depth == 0 { return }
                        depth -= 1
                        index += 1
                        if depth == 0 { return }
                        continue
                    } else if byte == 0x2C && depth == 0 {
                        return
                    }
                    index += 1
                }
            }

            func readObjectKeys(requireObject: Bool) throws -> [String] {
                skipWhitespace()
                guard index < bytes.count, bytes[index] == 0x7B else {
                    if requireObject { throw APIError.invalidResponse }
                    return []
                }
                index += 1
                var keys: [String] = []
                while true {
                    skipWhitespace()
                    guard index < bytes.count else { throw APIError.invalidResponse }
                    if bytes[index] == 0x7D {
                        index += 1
                        return keys
                    }
                    keys.append(try parseString())
                    skipWhitespace()
                    guard index < bytes.count, bytes[index] == 0x3A else { throw APIError.invalidResponse }
                    index += 1
                    try skipValue()
                    skipWhitespace()
                    guard index < bytes.count else { throw APIError.invalidResponse }
                    if bytes[index] == 0x2C {
                        index += 1
                    } else if bytes[index] == 0x7D {
                        index += 1
                        return keys
                    } else {
                        throw APIError.invalidResponse
                    }
                }
            }

            guard let targetKey = nestedKey else {
                return try readObjectKeys(requireObject: true)
            }
            skipWhitespace()
            guard index < bytes.count, bytes[index] == 0x7B else { throw APIError.invalidResponse }
            index += 1
            while true {
                skipWhitespace()
                guard index < bytes.count else { throw APIError.invalidResponse }
                if bytes[index] == 0x7D { return [] }
                let key = try parseString()
                skipWhitespace()
                guard index < bytes.count, bytes[index] == 0x3A else { throw APIError.invalidResponse }
                index += 1
                if key == targetKey {
                    return try readObjectKeys(requireObject: false)
                }
                try skipValue()
                skipWhitespace()
                guard index < bytes.count else { throw APIError.invalidResponse }
                if bytes[index] == 0x2C {
                    index += 1
                } else if bytes[index] == 0x7D {
                    return []
                } else {
                    throw APIError.invalidResponse
                }
            }
        }
    }

    private func hasCanonicalFolderIDCollision(_ folderIDs: [String]) -> Bool {
        var normalizedIDs = Set<String>()
        for folderID in folderIDs {
            if !normalizedIDs.insert(folderID.precomposedStringWithCanonicalMapping).inserted {
                return true
            }
        }
        return false
    }

    func options() async throws -> SyncthingOptions {
        try await decoded("/rest/config/options")
    }

    func saveOptions(_ patch: SyncthingOptionsPatch) async throws {
        let body = try JSONEncoder().encode(patch)
        _ = try await request("/rest/config/options", method: "PATCH", body: body)
    }

    func logs() async throws -> String {
        let data = try await request("/rest/system/log.txt")
        return String(decoding: data, as: UTF8.self)
    }

    private func decoded<T: Decodable>(_ path: String, query: [URLQueryItem] = [], longPoll: Bool = false) async throws -> T {
        let data = try await request(path, query: query, longPoll: longPoll)
        return try JSONDecoder().decode(T.self, from: data)
    }

    private func json(_ path: String, query: [URLQueryItem] = []) async throws -> Any? {
        let data = try await request(path, query: query)
        guard !data.isEmpty else { return nil }
        return try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
    }

    private func send(_ path: String, query: [URLQueryItem] = [], method: String, json: Any? = nil) async throws {
        let body = try json.map { try JSONSerialization.data(withJSONObject: $0) }
        _ = try await request(path, query: query, method: method, body: body)
    }

    private func request(_ path: String, query: [URLQueryItem] = [], method: String = "GET", body: Data? = nil, longPoll: Bool = false, timeout: TimeInterval? = nil) async throws -> Data {
        let currentEndpoint = endpoint.withLock { $0 }
        var components = URLComponents()
        components.scheme = "http"
        components.host = currentEndpoint.host
        components.port = currentEndpoint.port
        components.percentEncodedPath = path
        components.queryItems = query.isEmpty ? nil : query
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let url = components.url else { throw APIError.invalidURL }
        var request = URLRequest(url: url)
        request.httpMethod = method
        if let timeout { request.timeoutInterval = timeout }
        request.setValue(apiKey, forHTTPHeaderField: "X-API-Key")
        if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        request.httpBody = body
        let (data, response) = try await (longPoll ? eventSession : session).data(for: request)
        guard let response = response as? HTTPURLResponse else { throw APIError.invalidResponse }
        guard (200..<300).contains(response.statusCode) else {
            throw APIError.server(String(decoding: data, as: UTF8.self))
        }
        return data
    }

    private func folderConfigPath(_ id: String) throws -> String {
        guard let encodedID = id.addingPercentEncoding(withAllowedCharacters: Self.pathComponentCharacters) else {
            throw APIError.invalidURL
        }
        return "/rest/config/folders/\(encodedID)"
    }

    private func deviceConfigPath(_ id: String) throws -> String {
        guard let encodedID = id.addingPercentEncoding(withAllowedCharacters: Self.pathComponentCharacters) else {
            throw APIError.invalidURL
        }
        return "/rest/config/devices/\(encodedID)"
    }
}

enum APIError: LocalizedError {
    case invalidURL
    case invalidResponse
    case canonicalFolderIDCollision
    case configuredFolderIDCollision
    case server(String)
    case folderHasErrors(String)

    var errorDescription: String? {
        switch self {
        case .invalidURL: "The Syncthing API URL is invalid."
        case .invalidResponse: "Syncthing returned an unexpected response."
        case .canonicalFolderIDCollision: "The peer has folder IDs that differ only by Unicode normalization, so RooSync cannot safely display these offers."
        case .configuredFolderIDCollision: "A folder ID differs only by Unicode normalization; RooSync stopped to avoid sharing the wrong folder."
        case let .server(message): message
        case let .folderHasErrors(folderID): "Syncthing reported pull errors for folder \(folderID)."
        }
    }
}
