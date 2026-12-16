import Foundation

struct TransferPeer: Codable, Equatable, Sendable, Identifiable {
    var id: String { deviceID }
    let deviceID: String
    let state: String
    let needItems: Int
    let needBytes: Int64
    let needDeletes: Int
    let globalBytes: Int64
}

struct TransferFile: Codable, Equatable, Sendable, Identifiable {
    var id: String { (deviceID ?? "local") + ":" + Data(name.utf8).base64EncodedString() }
    let name: String
    let size: Int64
    let state: String
    let deviceID: String?
}

struct FolderTransfers: Codable, Equatable, Sendable {
    let folder: String
    let sequence: Int64
    let order: String
    let dataSaver: Bool
    let metered: Bool
    let peers: [TransferPeer]
    let files: [TransferFile]
    let more: Bool
}

struct TransferSnapshot: Codable, Equatable, Sendable {
    let transfer: FolderTransfers
    let fetchedAt: Date
    let staleReason: String?
    let confirmedAt: Date?

    var isStale: Bool {
        staleReason != nil || Date().timeIntervalSince(fetchedAt) > 30
    }
}

enum ConflictChoice: String, Equatable, Sendable {
    case original
    case copy
    case both
}

enum JSONEventValue: Codable, Equatable, Sendable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case object([String: JSONEventValue])
    case array([JSONEventValue])
    case null

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([String: JSONEventValue].self) {
            self = .object(value)
        } else if let value = try? container.decode([JSONEventValue].self) {
            self = .array(value)
        } else {
            self = .null
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        case .bool(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .null: try container.encodeNil()
        }
    }

    var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    var intValue: Int? {
        if case .number(let value) = self,
           value.isFinite,
           value >= Double(Int.min),
           value < Double(Int.max) {
            return Int(value)
        }
        return nil
    }
}

struct ActivityEntry: Identifiable, Equatable, Sendable {
    let id: String
    let date: Date
    let folderID: String?
    let title: String
    let detail: String
    let action: String?
}
