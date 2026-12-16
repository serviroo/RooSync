import WidgetKit
import SwiftUI

struct RooSyncStatusEntry: TimelineEntry {
    let date: Date
    let pendingCount: Int
    let lastConfirmedAt: Date?
    let snapshotDate: Date?
    let transferStateStale: Bool
}

struct RooSyncStatusProvider: TimelineProvider {
    func placeholder(in context: Context) -> RooSyncStatusEntry {
        RooSyncStatusEntry(date: Date(), pendingCount: 0, lastConfirmedAt: nil, snapshotDate: nil, transferStateStale: true)
    }

    func getSnapshot(in context: Context, completion: @escaping (RooSyncStatusEntry) -> Void) {
        completion(entry(at: Date()))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<RooSyncStatusEntry>) -> Void) {
        let now = Date()
        let current = entry(at: now)
        var entries = [current]
        if !current.transferStateStale,
           let snapshotDate = current.snapshotDate {
            let expiryDate = snapshotDate.addingTimeInterval(31)
            if expiryDate > now {
                entries.append(RooSyncStatusEntry(
                    date: expiryDate,
                    pendingCount: current.pendingCount,
                    lastConfirmedAt: current.lastConfirmedAt,
                    snapshotDate: current.snapshotDate,
                    transferStateStale: true
                ))
            }
        }
        completion(Timeline(entries: entries, policy: .after(now.addingTimeInterval(30 * 60))))
    }

    private func entry(at date: Date) -> RooSyncStatusEntry {
        let snapshot = SharedSnapshotStore.loadWidgetSnapshot()
        return RooSyncStatusEntry(
            date: date,
            pendingCount: snapshot?.pendingCount ?? 0,
            lastConfirmedAt: snapshot?.lastConfirmedAt,
            snapshotDate: snapshot?.generatedAt,
            transferStateStale: snapshot?.transferStateStale ?? true
        )
    }
}

struct RooSyncStatusWidgetView: View {
    let entry: RooSyncStatusEntry

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("RooSync", systemImage: "arrow.triangle.2.circlepath")
                .font(.headline)
                .foregroundStyle(.indigo)
            Text(entry.pendingCount == 1 ? "1 pending change" : "\(entry.pendingCount) pending changes")
                .font(.title2.weight(.semibold))
            if let confirmed = entry.lastConfirmedAt {
                Text("Last confirmed \(confirmed.formatted(date: .abbreviated, time: .shortened))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text("No confirmed sync yet")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let snapshot = entry.snapshotDate {
                Text("Snapshot \(snapshot.formatted(date: .omitted, time: .shortened))")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                if entry.transferStateStale || entry.date.timeIntervalSince(snapshot) > 30 {
                    Text("Snapshot is stale")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }
            } else {
                Text("No snapshot yet")
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .containerBackground(.fill.tertiary, for: .widget)
    }
}

@main
struct RooSyncStatusWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "RooSyncStatusWidget", provider: RooSyncStatusProvider()) { entry in
            RooSyncStatusWidgetView(entry: entry)
        }
        .configurationDisplayName("RooSync Status")
        .description("Shows pending changes and the age of the last saved RooSync snapshot.")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}
