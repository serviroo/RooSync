import Foundation

struct SharedFolderSnapshot: Codable, Equatable, Sendable {
    let id: String
    let label: String
    let path: String
    let type: String
    let paused: Bool
}

struct RooSyncWidgetSnapshot: Codable, Equatable, Sendable {
    let generatedAt: Date
    let pendingCount: Int
    let lastConfirmedAt: Date?
    let transferStateStale: Bool
    let folders: [SharedFolderSnapshot]
}

enum SharedSnapshotStore {
    static let appGroupID = "group.com.rooindustries.roosync"

    static func groupContainer() -> URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupID)
    }

    static func widgetSnapshotURL() -> URL? {
        groupContainer()?.appendingPathComponent("widget-snapshot.json")
    }

    static func saveWidgetSnapshot(_ snapshot: RooSyncWidgetSnapshot) -> Bool {
        guard let url = widgetSnapshotURL() else { return false }
        guard let data = try? JSONEncoder().encode(snapshot) else { return false }
        do {
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    static func loadWidgetSnapshot() -> RooSyncWidgetSnapshot? {
        guard let url = widgetSnapshotURL(), let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(RooSyncWidgetSnapshot.self, from: data)
    }
}
