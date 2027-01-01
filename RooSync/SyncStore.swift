import Foundation
import Observation
import Network
import Security
import UIKit
import CryptoKit
import WidgetKit
import RooSyncCore

enum SyncHours: String, Equatable {
    case anytime
    case scheduled
}

struct NetworkPreferences: Equatable {
    var discoveryEnabled = true
    var relaysEnabled = true
    var lanOnly = false
    var maxSendKbps = 0
    var maxReceiveKbps = 0
    var pauseOnCellular = false
    var pauseOnBattery = false
    var keepAliveWhileCharging = false
    var syncHours: SyncHours = .anytime
    var windowStartMinutes = 23 * 60
    var windowEndMinutes = 7 * 60
}

private enum CoreLifecycleState {
    case stopped
    case starting(Task<Void, Error>)
    case running
    case stopping(Task<Void, Never>)
}

private final class UIBackgroundTaskOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var identifier: UIBackgroundTaskIdentifier?
    private var finishPending = false
    private var ended = false

    func setIdentifier(_ value: UIBackgroundTaskIdentifier, application: UIApplication) {
        lock.lock()
        identifier = value
        let shouldFinish = finishPending && !ended
        if shouldFinish { ended = true }
        lock.unlock()
        if shouldFinish {
            application.endBackgroundTask(value)
        }
    }

    func finish(_ application: UIApplication) {
        lock.lock()
        guard !ended else {
            lock.unlock()
            return
        }
        guard let identifier else {
            finishPending = true
            lock.unlock()
            return
        }
        ended = true
        lock.unlock()
        application.endBackgroundTask(identifier)
    }
}

@MainActor
@Observable
final class SyncStore {
    private static let sharedFolderGate = NetworkConfigGate()

    static let shared = SyncStore()

    private(set) var deviceID = ""
    private(set) var folders: [SyncthingFolder] = []
    private(set) var devices: [SyncthingDevice] = []
    private(set) var statuses: [String: FolderStatus] = [:]
    private(set) var pendingDevices: [PendingDevice] = []
    private(set) var pendingFolders: [PendingFolder] = []
    private(set) var connectableDevices: [ConnectableDevice] = []
    private(set) var connectableNames: [String: String] = [:]
    private(set) var pendingFolderWarning: String?
    var needsFirstRun: Bool { folders.isEmpty && devices.isEmpty && pendingDevices.isEmpty && pendingFolders.isEmpty && pendingFolderWarning == nil }
    private(set) var foldersNeedingReauthorization = Set<String>()
    private(set) var errorMessage: String?
    private(set) var passiveRefreshWarning: String?
#if DEBUG
    private(set) var isE2ECoreStopped = false
#endif
    private(set) var isCellular = false
    private(set) var isOnBattery = false
    private(set) var thermalState: ProcessInfo.ThermalState = ProcessInfo.processInfo.thermalState
    private(set) var isLowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
    private(set) var conflictCounts: [String: Int] = [:]
    private(set) var connectedDeviceIDs = Set<String>()
    private(set) var deviceLastSeen: [String: Date] = [:]
    private(set) var deviceConnectionTypes: [String: String] = [:]
    private(set) var uploadBytesPerSecond: Double = 0
    private(set) var downloadBytesPerSecond: Double = 0
    private(set) var cachedConflicts: [String: [ConflictFile]] = [:]
    @ObservationIgnored private var resolvingConflicts: Set<URL> = []
    private(set) var transferSnapshots: [String: TransferSnapshot] = [:]
    private(set) var activities: [ActivityEntry] = []
    private(set) var shareInboxPendingCount = 0
    private(set) var shareInboxFailedCount = 0
    var preferences = NetworkPreferences()
    var sceneIsActive = false

    @ObservationIgnored let api: SyncthingAPI
    @ObservationIgnored private let apiKey: String
    @ObservationIgnored private let coreConfigDirectory: URL
    @ObservationIgnored private let coreDataDirectory: URL
    @ObservationIgnored private let coreDefaultFolder: URL
#if DEBUG
    @ObservationIgnored let e2eCoreControlsEnabled: Bool
#endif
    @ObservationIgnored private var coreLifecycleState: CoreLifecycleState = .stopped
    @ObservationIgnored private var isBackgrounded = false
    @ObservationIgnored private var activeBackgroundSyncCount = 0
    @ObservationIgnored private var foregroundRecoveryTask: Task<Void, Never>?
    @ObservationIgnored private var foregroundRecoveryGeneration = 0
    @ObservationIgnored private var backgroundTransitionTask: Task<Void, Never>?
    @ObservationIgnored private let pathMonitor = NWPathMonitor()
    @ObservationIgnored private let pathQueue = DispatchQueue(label: "com.rooindustries.roosync.network")
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var activeScopes: [String: URL] = [:]
    private var policyPausedFolders = Set<String>()
    @ObservationIgnored private var bookmarksRestored = false
    @ObservationIgnored private var foldersLoaded = false
    @ObservationIgnored private var lastConflictScanAt: [String: Date] = [:]
    @ObservationIgnored private var lastConflictScanSequences: [String: Int64] = [:]
    @ObservationIgnored private var conflictScanning = false
    @ObservationIgnored private var conflictScanFolderIDs = Set<String>()
    @ObservationIgnored private var pendingForcedConflictScan = false
    @ObservationIgnored private var activeDetailFolderID: String?
    @ObservationIgnored private var detailTransferTask: Task<Void, Never>?
    @ObservationIgnored private var shareInboxDrainedOnce = false
    @ObservationIgnored private var lastReconciledFolderSignature = ""
    @ObservationIgnored private var wasPolicyRestricted = false
    @ObservationIgnored private var lastTrafficSample: (date: Date, incoming: Int64, outgoing: Int64)?
    @ObservationIgnored private var lastEventID = 0
    @ObservationIgnored private var passiveRefreshToken: Int?
    @ObservationIgnored private var nextPassiveRefreshToken = 0
    @ObservationIgnored private var refreshEpoch = 0
    @ObservationIgnored private var lastNetworkState: (metered: Bool, usable: Bool)?
    @ObservationIgnored private var connectableNameLookups = Set<String>()
    @ObservationIgnored private var transferGenerations: [String: Int] = [:]
    @ObservationIgnored private var lastNetworkSignature = ""
    @ObservationIgnored private var lastReportedNetworkSignature = ""
    @ObservationIgnored private var recordedActivityIDs = Set<String>()
    @ObservationIgnored private var lastWidgetSnapshot: RooSyncWidgetSnapshot?

    nonisolated static func resolvedGUIAddress() -> String {
        debugGUIAddressOverride() ?? "127.0.0.1:0"
    }

    nonisolated private static func transferSnapshotProfile() -> String {
        debugGUIAddressOverride() ?? "default"
    }

    nonisolated private static func debugGUIAddressOverride() -> String? {
#if DEBUG
        if let override = ProcessInfo.processInfo.environment["STGUIADDRESS"], !override.isEmpty {
            if guiAddressIsNumericLoopback(override) {
                return override
            }
        }
#endif
        return nil
    }

    nonisolated private static func guiAddressIsNumericLoopback(_ value: String) -> Bool {
        guard let colon = value.lastIndex(of: ":") else { return false }
        var host = String(value[..<colon])
        let port = String(value[value.index(after: colon)...])
        guard Int(port) != nil else { return false }
        if host.hasPrefix("[") && host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }
        if let v4 = IPv4Address(host) {
            return v4.rawValue[0] == 127
        }
        if let v6 = IPv6Address(host) {
            return v6.rawValue == IPv6Address("::1")?.rawValue
        }
        return false
    }

    private init() {
        apiKey = APIKeyStore.loadOrCreate()
        api = SyncthingAPI(apiKey: apiKey, apiAddress: Self.resolvedGUIAddress())
        let fileManager = FileManager.default
        let support = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("RooSync", isDirectory: true)
        let documents = fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let defaultFolder = documents.appendingPathComponent("RooSync", isDirectory: true)
        let configDirectory = support.appendingPathComponent("config", isDirectory: true)
        let dataDirectory = support.appendingPathComponent("data", isDirectory: true)
        coreDefaultFolder = defaultFolder
        coreConfigDirectory = configDirectory
        coreDataDirectory = dataDirectory
        isBackgrounded = UIApplication.shared.applicationState == .background
        for directory in [support, configDirectory, dataDirectory] {
            try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            try? fileManager.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                ofItemAtPath: directory.path
            )
        }
#if DEBUG
        e2eCoreControlsEnabled = ProcessInfo.processInfo.arguments.contains("--roosync-e2e-core-controls")
#endif

        preferences.pauseOnCellular = UserDefaults.standard.bool(forKey: "pauseOnCellular")
        preferences.pauseOnBattery = UserDefaults.standard.bool(forKey: "pauseOnBattery")
        preferences.keepAliveWhileCharging = UserDefaults.standard.bool(forKey: "keepAliveWhileCharging")
        if let raw = UserDefaults.standard.string(forKey: "syncHours"), let hours = SyncHours(rawValue: raw) {
            preferences.syncHours = hours
        }
        if UserDefaults.standard.object(forKey: "windowStartMinutes") != nil {
            preferences.windowStartMinutes = UserDefaults.standard.integer(forKey: "windowStartMinutes")
        }
        if UserDefaults.standard.object(forKey: "windowEndMinutes") != nil {
            preferences.windowEndMinutes = UserDefaults.standard.integer(forKey: "windowEndMinutes")
        }
        policyPausedFolders = Set(UserDefaults.standard.stringArray(forKey: "policyPausedFolders") ?? [])
        UIDevice.current.isBatteryMonitoringEnabled = true
        isOnBattery = UIDevice.current.batteryState == .unplugged

        pathMonitor.pathUpdateHandler = { [weak self] path in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let cellular = path.usesInterfaceType(.cellular)
                self.isCellular = cellular
                let metered = cellular || path.isExpensive || path.isConstrained
                let usable = path.status == .satisfied
                if !usable {
                    self.markAllTransfersStale("The network is unavailable")
                }
                self.lastNetworkState = (metered, usable)
                let signature = "\(usable)-\(metered)-\(path.isExpensive)-\(path.isConstrained)-\(cellular)"
                let changed = signature != self.lastNetworkSignature
                self.lastNetworkSignature = signature
                if self.isBackgrounded && self.activeBackgroundSyncCount == 0 { return }
                await self.applyPowerPolicy(isPassive: true)
                await self.reportNetworkState(metered: metered, usable: usable, changed: changed)
            }
        }
        pathMonitor.start(queue: pathQueue)
        NotificationCenter.default.addObserver(
            forName: UIDevice.batteryStateDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isOnBattery = UIDevice.current.batteryState == .unplugged
                if !(self.isBackgrounded && self.activeBackgroundSyncCount == 0) {
                    await self.applyPowerPolicy(isPassive: true)
                }
                self.updateKeepAwake()
            }
        }
        NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.thermalState = ProcessInfo.processInfo.thermalState
                self.applyThermalProfile()
                if !(self.isBackgrounded && self.activeBackgroundSyncCount == 0) {
                    await self.applyPowerPolicy(isPassive: true)
                }
            }
        }
        NotificationCenter.default.addObserver(
            forName: Notification.Name.NSProcessInfoPowerStateDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isLowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
                self.applyThermalProfile()
            }
        }
        applyThermalProfile()
        updateKeepAwake()
        let snapshotProfile = Self.transferSnapshotProfile()
        var cachedSnapshots = TransferSnapshotCache.load(profile: snapshotProfile)
        if cachedSnapshots.isEmpty && snapshotProfile == "default" {
            cachedSnapshots = TransferSnapshotCache.load(profile: "127.0.0.1:8384")
        }
        transferSnapshots = cachedSnapshots.mapValues { old in
            TransferSnapshot(transfer: old.transfer, fetchedAt: old.fetchedAt, staleReason: "RooSync restarted; refreshing", confirmedAt: old.confirmedAt)
        }
        scheduleShareInboxCountUpdate()
    }

    func start() {
        guard refreshTask == nil else { return }
        refreshTask = Task { [weak self] in
            await self?.refresh(isPassive: true)
            guard let self else { return }
            let clock = ContinuousClock()
            if coreIsRunning,
               !Task.isCancelled,
               let seeded = try? await self.api.events(since: 0, timeout: 0),
               let last = seeded.max(by: { $0.id < $1.id }) {
                self.lastEventID = last.id
            }
            var lastRefresh = clock.now
            var backoffMilliseconds: UInt64 = 500
            while !Task.isCancelled {
                if !self.sceneIsActive {
                    try? await Task.sleep(for: .milliseconds(500))
                    continue
                }
                guard self.coreIsRunning else {
                    await self.refresh(isPassive: true)
                    try? await Task.sleep(for: .milliseconds(backoffMilliseconds))
                    backoffMilliseconds = min(backoffMilliseconds * 2, 10_000)
                    continue
                }
                do {
                    let events = try await self.api.events(since: self.lastEventID, timeout: 15)
                    backoffMilliseconds = 500
                    if Task.isCancelled { break }
                    if let newest = events.map(\.id).max() {
                        self.lastEventID = max(self.lastEventID, newest)
                    }
                    if !events.isEmpty {
                        self.recordEvents(events)
                        let minimumNextRefresh = lastRefresh.advanced(by: self.eventRefreshDebounceInterval)
                        if clock.now < minimumNextRefresh {
                            try? await Task.sleep(until: minimumNextRefresh, clock: .continuous)
                            if Task.isCancelled { break }
                            if let extra = try? await self.api.events(since: self.lastEventID, timeout: 0) {
                                if let newest = extra.map(\.id).max() {
                                    self.lastEventID = max(self.lastEventID, newest)
                                }
                                self.recordEvents(extra)
                            }
                            if Task.isCancelled { break }
                        }
                        await self.refresh(isPassive: true)
                        lastRefresh = clock.now
                    } else {
                        let policyChanged = self.isPolicyRestricted != self.wasPolicyRestricted
                        let transfersActive = self.uploadBytesPerSecond > 1
                            || self.downloadBytesPerSecond > 1
                            || self.statuses.values.contains { $0.isSyncing || $0.needBytes > 0 }
                        let sinceLastRefresh = lastRefresh.duration(to: clock.now)
                        let transferRefreshDue = transfersActive && sinceLastRefresh >= self.activeTransferRefreshInterval
                        let widgetRefreshDue = self.lastWidgetSnapshot.map {
                            !$0.transferStateStale && Date().timeIntervalSince($0.generatedAt) >= 12
                        } ?? false
                        if policyChanged || transferRefreshDue || widgetRefreshDue || self.passiveRefreshWarning != nil
                            || sinceLastRefresh >= .seconds(25) {
                            await self.refresh(isPassive: true)
                            lastRefresh = clock.now
                        }
                    }
                } catch {
                    if Task.isCancelled { break }
                    self.lastEventID = 0
                    await self.refresh(isPassive: true)
                    try? await Task.sleep(for: .milliseconds(backoffMilliseconds))
                    backoffMilliseconds = min(backoffMilliseconds * 2, 10_000)
                }
            }
        }
    }

    private func invalidateInFlightRefreshes() {
        refreshEpoch += 1
        passiveRefreshToken = nil
    }

    private func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let urlError = error as? URLError, urlError.code == .cancelled { return true }
        return false
    }

    func refresh(isPassive: Bool = false, force: Bool = false) async {
        var passiveToken: Int?
        if isPassive {
            if !force && passiveRefreshToken != nil { return }
            nextPassiveRefreshToken += 1
            let token = nextPassiveRefreshToken
            passiveRefreshToken = token
            passiveToken = token
        }
        defer {
            if let passiveToken, passiveRefreshToken == passiveToken {
                passiveRefreshToken = nil
            }
        }
        let wasSceneActive = sceneIsActive
        if isBackgrounded && activeBackgroundSyncCount == 0 { return }
        if Task.isCancelled { return }
        let startEpoch = refreshEpoch
        do {
            try await ensureCoreRunning()
        } catch {
            if !Task.isCancelled && !isCancellation(error) && refreshEpoch == startEpoch && !(isBackgrounded && activeBackgroundSyncCount == 0) {
                reportRefreshError(error, isPassive: isPassive)
            }
            return
        }
        if isBackgrounded && activeBackgroundSyncCount == 0 { return }
        if Task.isCancelled { return }
        refreshEpoch += 1
        let epoch = refreshEpoch
        do {
            if let lastNetworkState {
                await reportNetworkState(metered: lastNetworkState.metered, usable: lastNetworkState.usable, changed: false)
            }
            var snap: RooSyncSnapshotPayload
            do {
                snap = try await api.snapshot(includeDiscovery: true, includeTransfers: true)
            } catch APIError.configuredFolderIDCollision {
                guard !Task.isCancelled, epoch == refreshEpoch else { return }
                folders = []
                statuses = [:]
                pendingFolders = []
                foldersLoaded = false
                throw SyncStoreError.canonicalFolderIDCollision
            }
            let refreshedDeviceID = snap.myID.isEmpty ? deviceID : snap.myID
            let bookmarksUpdated = await restoreBookmarksIfNeeded(for: snap.folders)
            let folderPathSig = snap.folders.map { "\($0.id)=\($0.path)" }.joined(separator: "\n")
            var pathsReconciled = false
            if folderPathSig != lastReconciledFolderSignature {
                pathsReconciled = try await reconcileAppDocumentsFolderPaths(for: snap.folders)
                lastReconciledFolderSignature = folderPathSig
            }
            if bookmarksUpdated || pathsReconciled {
                do {
                    snap = try await api.snapshot(includeDiscovery: true, includeTransfers: true)
                } catch APIError.configuredFolderIDCollision {
                    guard !Task.isCancelled, epoch == refreshEpoch else { return }
                    folders = []
                    statuses = [:]
                    pendingFolders = []
                    foldersLoaded = false
                    throw SyncStoreError.canonicalFolderIDCollision
                }
                lastReconciledFolderSignature = snap.folders.map { "\($0.id)=\($0.path)" }.joined(separator: "\n")
            }
            var shouldDrainInbox = !isPassive || !shareInboxDrainedOnce || shareInboxPendingCount > 0
            if !shouldDrainInbox {
                shouldDrainInbox = await Task.detached { ShareInbox.pendingCount() }.value > 0
            }
            if shouldDrainInbox {
                await drainShareInbox(for: snap.folders)
                shareInboxDrainedOnce = (shareInboxPendingCount == 0)
            }
            let refreshedFolders = snap.folders
            let selfCanonical = Self.canonicalDeviceID(refreshedDeviceID)
            let refreshedDevices = snap.devices
                .filter {
                    Self.canonicalDeviceID(normalizeDeviceID($0.deviceID)) != selfCanonical
                }
                .sorted {
                    let order = $0.displayName.localizedCaseInsensitiveCompare($1.displayName)
                    return order == .orderedSame ? $0.deviceID < $1.deviceID : order == .orderedAscending
                }
            let refreshedStatuses = snap.statuses
            let statusWarning: String? = refreshedFolders.contains { refreshedStatuses[$0.id] == nil }
                ? "Some folder statuses were unavailable"
                : nil

            guard !Task.isCancelled, epoch == refreshEpoch else { return }
            var reservedGenerations: [String: Int] = [:]
            reservedGenerations.reserveCapacity(refreshedFolders.count)
            for folder in refreshedFolders {
                transferGenerations[folder.id, default: 0] += 1
                reservedGenerations[folder.id] = transferGenerations[folder.id] ?? 0
            }

            var transferOutcomes: [TransferFetchOutcome] = []
            let detailTargetID = activeDetailFolderID
            let detailFolder = detailTargetID.flatMap { id in refreshedFolders.first { $0.id == id } }
            var detailOutcome: TransferFetchOutcome?
            if let detailFolder {
                let st = refreshedStatuses[detailFolder.id]
                let tr = snap.transfers[detailFolder.id]
                let needsQueueFetch = st == nil
                    || detailFolder.paused
                    || (st?.error.isEmpty == false)
                    || (st?.needFiles ?? 0) > 0
                    || (st?.needBytes ?? 0) > 0
                    || (tr?.dataSaver == true && tr?.metered == true)
                    || (transferSnapshots[detailFolder.id]?.transfer.files.isEmpty == false)
                if needsQueueFetch {
                    let fetched = await fetchTransferSnapshots(
                        for: [detailFolder],
                        reservedGenerations: [detailFolder.id: reservedGenerations[detailFolder.id] ?? 0]
                    ).first
                    if activeDetailFolderID == detailFolder.id,
                       transferGenerations[detailFolder.id] == reservedGenerations[detailFolder.id] {
                        detailOutcome = fetched
                    }
                }
            }
            let fetchTime = Date()
            for folder in refreshedFolders {
                if let detailOutcome, detailOutcome.folderID == folder.id {
                    transferOutcomes.append(detailOutcome)
                    continue
                }
                let generation = reservedGenerations[folder.id] ?? 0
                if activeDetailFolderID == folder.id && transferGenerations[folder.id] != generation {
                    continue
                }
                if let embedded = snap.transfers[folder.id],
                   embedded.folder.utf8.elementsEqual(folder.id.utf8) {
                    let statusSeq = refreshedStatuses[folder.id]?.sequence
                    let staleReason = (statusSeq != nil && statusSeq != embedded.sequence) ? "Changed while reading" : nil
                    transferOutcomes.append(TransferFetchOutcome(
                        folderID: folder.id,
                        generation: generation,
                        snapshot: TransferSnapshot(transfer: embedded, fetchedAt: fetchTime, staleReason: staleReason, confirmedAt: nil),
                        statusAfter: nil,
                        error: nil
                    ))
                } else {
                    transferOutcomes.append(TransferFetchOutcome(
                        folderID: folder.id,
                        generation: generation,
                        snapshot: nil,
                        statusAfter: nil,
                        error: "Transfer state is unavailable"
                    ))
                }
            }

            let refreshedPendingDevices = snap.pendingDevices
            let pendingFoldersResult = snap.pendingFoldersResult
            let refreshedConnectable = Self.connectableFromDiscovery(
                snap.discovery,
                selfID: refreshedDeviceID,
                paired: refreshedDevices
            )
            let connSnapshot = snap.connections
            let refreshedConnected = Set(connSnapshot.devices.filter { $0.value.connected }.map(\.key))
            let refreshedLastSeen = snap.deviceLastSeen
            let optionValues = snap.options
            try await applyLANRestrictionIfNeeded(devices: snap.devices)
            let reauthorizationWarning = foldersNeedingReauthorization.isEmpty
                ? nil
                : "RooSync needs folder access again. Open each affected folder and choose its location."
            let refreshWarning = reauthorizationWarning ?? statusWarning

            guard !Task.isCancelled, epoch == refreshEpoch else { return }
            if isPassive && wasSceneActive && !sceneIsActive {
                markAllTransfersStale("RooSync moved to the background while refreshing")
                return
            }
            let refreshedFolderIDs = Set(refreshedFolders.map(\.id))
            let removedFolderIDs = Set(transferSnapshots.keys)
                .union(folders.map(\.id))
                .subtracting(refreshedFolderIDs)
            if !removedFolderIDs.isEmpty {
                var removedTransferSnapshot = false
                for folderID in removedFolderIDs {
                    transferGenerations[folderID, default: 0] += 1
                    if activeDetailFolderID == folderID {
                        activeDetailFolderID = nil
                        detailTransferTask?.cancel()
                        detailTransferTask = nil
                    }
                    if transferSnapshots.removeValue(forKey: folderID) != nil {
                        removedTransferSnapshot = true
                    }
                    cachedConflicts.removeValue(forKey: folderID)
                    conflictCounts.removeValue(forKey: folderID)
                }
                if removedTransferSnapshot {
                    persistTransferSnapshots()
                }
            }

            if deviceID != refreshedDeviceID { deviceID = refreshedDeviceID }
            if folders != refreshedFolders { folders = refreshedFolders }
            foldersLoaded = true
            if devices != refreshedDevices { devices = refreshedDevices }
            if let refreshedPendingDevices, pendingDevices != refreshedPendingDevices {
                pendingDevices = refreshedPendingDevices
            }
            if let pendingFoldersResult {
                switch pendingFoldersResult {
                case .success(let value):
                    if pendingFolders != value { pendingFolders = value }
                    if pendingFolderWarning != nil { pendingFolderWarning = nil }
                case .failure(let error):
                    if let apiError = error as? APIError, case .canonicalFolderIDCollision = apiError {
                        pendingFolders = []
                    }
                    let warning = error.localizedDescription
                    if pendingFolderWarning != warning { pendingFolderWarning = warning }
                }
            } else {
                let warning = "Pending folder offers were temporarily unavailable"
                if pendingFolderWarning != warning { pendingFolderWarning = warning }
            }
            if connectableDevices != refreshedConnectable { connectableDevices = refreshedConnectable }
            lookUpConnectableNames(refreshedConnectable)
            if statuses != refreshedStatuses { statuses = refreshedStatuses }
            if connectedDeviceIDs != refreshedConnected { connectedDeviceIDs = refreshedConnected }
            publishTransferOutcomes(transferOutcomes)
            updateSharedSnapshot()
            let now = Date()
            if let last = lastTrafficSample {
                let elapsed = now.timeIntervalSince(last.date)
                if elapsed > 0 {
                    let up = max(0, Double(connSnapshot.totalOutBytes - last.outgoing) / elapsed)
                    let down = max(0, Double(connSnapshot.totalInBytes - last.incoming) / elapsed)
                    if uploadBytesPerSecond != up { uploadBytesPerSecond = up }
                    if downloadBytesPerSecond != down { downloadBytesPerSecond = down }
                }
            }
            lastTrafficSample = (now, connSnapshot.totalInBytes, connSnapshot.totalOutBytes)
            var types: [String: String] = [:]
            for (id, entry) in connSnapshot.devices where entry.connected && !entry.type.isEmpty {
                types[id] = entry.type
            }
            if deviceConnectionTypes != types { deviceConnectionTypes = types }
            let offlineLastSeen = refreshedLastSeen.filter { !refreshedConnected.contains($0.key) }
            if deviceLastSeen != offlineLastSeen { deviceLastSeen = offlineLastSeen }
            scheduleConflictScanIfNeeded(force: false)
            let refreshedPreferences = mergeNetworkPreferences(from: optionValues)
            if preferences != refreshedPreferences { preferences = refreshedPreferences }
            if isPassive {
                if passiveRefreshWarning != refreshWarning { passiveRefreshWarning = refreshWarning }
            } else {
                if passiveRefreshWarning != nil { passiveRefreshWarning = nil }
                if errorMessage != refreshWarning { errorMessage = refreshWarning }
            }
            await applyPowerPolicy(isPassive: isPassive, epoch: epoch)
        } catch {
            if !Task.isCancelled && !isCancellation(error) && epoch == refreshEpoch && !(isBackgrounded && activeBackgroundSyncCount == 0) {
                reportRefreshError(error, isPassive: isPassive)
            }
        }
    }

    private var coreIsRunning: Bool {
        if case .running = coreLifecycleState { return true }
        return false
    }

    func ensureCoreRunning() async throws {
        while true {
#if DEBUG
            if isE2ECoreStopped { throw SyncStoreError.coreStoppedForE2E }
#endif
            try Task.checkCancellation()
            switch coreLifecycleState {
            case .running:
                return
            case .starting(let startTask):
                try await startTask.value
            case .stopping(let stopTask):
                await stopTask.value
            case .stopped:
                if isBackgrounded && activeBackgroundSyncCount == 0 {
                    throw SyncStoreError.coreUnavailableInBackground
                }
                let startTask = makeCoreStartTask()
                coreLifecycleState = .starting(startTask)
            }
        }
    }

    private func makeCoreStartTask() -> Task<Void, Error> {
        let configDirectory = coreConfigDirectory
        let dataDirectory = coreDataDirectory
        let defaultFolder = coreDefaultFolder
        let apiKey = self.apiKey
        let apiAddress = Self.resolvedGUIAddress()
        return Task { [weak self] in
            guard let self else { throw CancellationError() }
            do {
                await self.preactivateStoredBookmarks()
                if self.isBackgrounded && self.activeBackgroundSyncCount == 0 {
                    throw SyncStoreError.coreUnavailableInBackground
                }
                let boundAddress = try await Task.detached(priority: .userInitiated) { () throws -> String in
                    try GoCoreBridge.start(
                        apiAddress: apiAddress,
                        configDirectory: configDirectory,
                        dataDirectory: dataDirectory,
                        defaultFolder: defaultFolder,
                        apiKey: apiKey
                    )
                }.value
                self.api.updateAddress(boundAddress)
                if case .starting = self.coreLifecycleState {
                    self.coreLifecycleState = .running
                }
                self.lastEventID = 0
                self.lastReportedNetworkSignature = ""
                LifecycleLog.markSessionActive()
                LifecycleLog.write("Core started")
            } catch {
                if case .starting = self.coreLifecycleState {
                    self.coreLifecycleState = .stopped
                }
                LifecycleLog.write("Core start failed")
                throw error
            }
        }
    }

    private func stopCoreIfBackgrounded() async {
        await stopCore(requireBackgroundedIdle: true, markCleanShutdown: true)
    }

    private func stopCore(requireBackgroundedIdle: Bool, markCleanShutdown: Bool) async {
        while true {
            switch coreLifecycleState {
            case .starting(let startTask):
                _ = await startTask.result
            case .stopping(let stopTask):
                await stopTask.value
            case .stopped:
                return
            case .running:
                if requireBackgroundedIdle && (!isBackgrounded || activeBackgroundSyncCount != 0) {
                    return
                }
                LifecycleLog.write("Core stop requested")
                let stopTask = Task {
                    let stopSucceeded = await Task.detached(priority: .userInitiated) { () -> Bool in
                        var succeeded = false
                        do {
                            try GoCoreBridge.stop()
                            LifecycleLog.write("Core stopped")
                            succeeded = true
                        } catch {
                            LifecycleLog.write("Core stop failed")
                        }
                        RoosyncmobileFreeMemory()
                        return succeeded
                    }.value
                    if case .stopping = self.coreLifecycleState {
                        self.coreLifecycleState = .stopped
                    }
                    if stopSucceeded && markCleanShutdown { LifecycleLog.markCleanShutdown() }
                }
                coreLifecycleState = .stopping(stopTask)
                await stopTask.value
                return
            }
        }
    }

#if DEBUG
    func stopCoreForE2ETest() async {
        guard e2eCoreControlsEnabled, !isE2ECoreStopped else { return }
        isE2ECoreStopped = true
        await stopCore(requireBackgroundedIdle: false, markCleanShutdown: false)
        await refresh(isPassive: true)
        if passiveRefreshWarning == nil {
            reportRefreshError(SyncStoreError.coreStoppedForE2E, isPassive: true)
        }
    }

    func restartCoreForE2ETest() async {
        guard e2eCoreControlsEnabled, isE2ECoreStopped else { return }
        isE2ECoreStopped = false
        do {
            try await ensureCoreRunning()
            deviceID = ""
            await refresh(isPassive: true)
        } catch {
            isE2ECoreStopped = true
            errorMessage = error.localizedDescription
        }
    }
#endif

    func enterBackgroundWithAssertion() {
        guard !isBackgrounded else { return }
        isBackgrounded = true
        invalidateInFlightRefreshes()
        LifecycleLog.write("App entered background")
        let application = UIApplication.shared
        let ending = UIBackgroundTaskOnce()
        let identifier = application.beginBackgroundTask(withName: "RooSyncCoreSuspend") {
            LifecycleLog.write("Core suspend background task expired")
            ending.finish(application)
        }
        let hasAssertion = identifier != .invalid
        if hasAssertion {
            ending.setIdentifier(identifier, application: application)
        }
        backgroundTransitionTask = Task {
            await enterBackground()
            if hasAssertion {
                ending.finish(application)
            }
        }
    }

    private func enterBackground() async {
        guard isBackgrounded else { return }
        foregroundRecoveryTask?.cancel()
        foregroundRecoveryTask = nil
        detailTransferTask?.cancel()
        detailTransferTask = nil
        sceneIsActive = false
        updateKeepAwake()
        markAllTransfersStale("RooSync is in the background")
        refreshTask?.cancel()
        refreshTask = nil
        guard isBackgrounded, !Task.isCancelled else { return }
        if activeBackgroundSyncCount == 0 {
            await stopCoreIfBackgrounded()
        }
    }

    func enterForeground() {
        let wasBackgrounded = isBackgrounded
        isBackgrounded = false
        if wasBackgrounded {
            LifecycleLog.write("App will enter foreground")
            shareInboxDrainedOnce = false
        }
        backgroundTransitionTask?.cancel()
        backgroundTransitionTask = nil
        LifecycleLog.markSessionActive()
        if let recovery = foregroundRecoveryTask, !recovery.isCancelled { return }
        foregroundRecoveryGeneration += 1
        let recoveryGeneration = foregroundRecoveryGeneration
        foregroundRecoveryTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.foregroundRecoveryGeneration == recoveryGeneration {
                    self.foregroundRecoveryTask = nil
                }
            }
            do {
                self.setGoMemoryLimit(160)
                self.applyThermalProfile()
                try await self.ensureCoreRunning()
                let path = self.pathMonitor.currentPath
                let cellular = path.usesInterfaceType(.cellular)
                await self.reportNetworkState(
                    metered: cellular || path.isExpensive || path.isConstrained,
                    usable: path.status == .satisfied,
                    changed: true
                )
                if wasBackgrounded {
                    try? await self.api.scanAll()
                }
                await self.refresh(isPassive: true, force: true)
            } catch {
                if !Task.isCancelled && !self.isCancellation(error) && !(self.isBackgrounded && self.activeBackgroundSyncCount == 0) {
                    self.reportRefreshError(error, isPassive: true)
                }
            }
        }
    }

    func setActiveDetailFolder(_ folderID: String) {
        if let previous = activeDetailFolderID, previous != folderID {
            transferGenerations[previous, default: 0] += 1
        }
        detailTransferTask?.cancel()
        detailTransferTask = nil
        activeDetailFolderID = folderID
        guard coreIsRunning,
              !(isBackgrounded && activeBackgroundSyncCount == 0),
              let folder = folders.first(where: { $0.id == folderID }) else { return }
        transferGenerations[folderID, default: 0] += 1
        let reservedGeneration = transferGenerations[folderID] ?? 0
        detailTransferTask = Task { [weak self] in
            guard let self else { return }
            let outcomes = await self.fetchTransferSnapshots(
                for: [folder],
                reservedGenerations: [folderID: reservedGeneration]
            )
            guard !Task.isCancelled,
                  self.activeDetailFolderID == folderID,
                  !(self.isBackgrounded && self.activeBackgroundSyncCount == 0),
                  self.folders.contains(where: { $0.id == folderID }) else {
                return
            }
            self.publishTransferOutcomes(outcomes)
        }
    }

    func clearActiveDetailFolder(_ folderID: String) {
        if activeDetailFolderID == folderID {
            activeDetailFolderID = nil
            detailTransferTask?.cancel()
            detailTransferTask = nil
            transferGenerations[folderID, default: 0] += 1
        }
    }

    private func applyThermalProfile() {
        let level: Int
        switch thermalState {
        case .critical: level = 3
        case .serious: level = 2
        case .fair: level = 1
        default: level = isLowPowerMode ? 1 : 0
        }
        _ = RoosyncmobileSetThermalProfile(level)
    }

    private var eventRefreshDebounceInterval: Duration {
        switch thermalState {
        case .serious, .critical: return .milliseconds(5000)
        case .fair: return .milliseconds(3000)
        default: return isLowPowerMode ? .milliseconds(3000) : .milliseconds(1500)
        }
    }

    private var activeTransferRefreshInterval: Duration {
        switch thermalState {
        case .serious, .critical: return .seconds(8)
        case .fair: return .seconds(5)
        default: return isLowPowerMode ? .seconds(5) : .seconds(3)
        }
    }

    func runBackgroundSync(window: Duration) async -> Bool {
        activeBackgroundSyncCount += 1
        var completed = false
        do {
            defer { activeBackgroundSyncCount -= 1 }
            if isBackgrounded {
                setGoMemoryLimit(48)
            }
            completed = await syncNow(window: window, isBackground: true)
            if !isBackgrounded {
                setGoMemoryLimit(160)
            }
        }
        if isBackgrounded && activeBackgroundSyncCount == 0 {
            let stopTask = Task { @MainActor in
                await self.stopCoreIfBackgrounded()
            }
            await stopTask.value
        }
        return completed
    }

    func handleMemoryWarning() {
        DeviceIdentityView.clearQRCache()
        cachedConflicts.removeAll()
        LifecycleLog.write("Memory warning")
        Task.detached {
            RoosyncmobileFreeMemory()
        }
    }

    private func setGoMemoryLimit(_ megabytes: Int) {
        RoosyncmobileSetMemoryLimitMB(megabytes)
    }

    func syncNow(window: Duration = .seconds(20), isBackground: Bool = false) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: window)
        do {
            defer { Task.detached { RoosyncmobileFreeMemory() } }
            try await ensureCoreRunning()
            try await waitForCore(until: min(deadline, clock.now.advanced(by: .seconds(5))))
            let path = pathMonitor.currentPath
            let cellular = path.usesInterfaceType(.cellular)
            let usable = path.status == .satisfied
            await reportNetworkState(
                metered: cellular || path.isExpensive || path.isConstrained,
                usable: usable,
                changed: usable
            )
            var syncedFolders = try await loadConfiguredFolders()
            let bookmarksUpdated = await restoreBookmarksIfNeeded(for: syncedFolders)
            let pathsReconciled = try await reconcileAppDocumentsFolderPaths(for: syncedFolders)
            if bookmarksUpdated || pathsReconciled {
                syncedFolders = try await loadConfiguredFolders()
            }
            if folders != syncedFolders { folders = syncedFolders }
            foldersLoaded = true
            let optionValues = try await api.options()
            let loadedPreferences = mergeNetworkPreferences(from: optionValues)
            if preferences != loadedPreferences { preferences = loadedPreferences }
            try await applyLANRestriction()
            await applyPowerPolicy()
            let activeFolders = folders.filter { !$0.paused }
            try await withThrowingTaskGroup(of: Void.self) { group in
                for folder in activeFolders {
                    group.addTask { [api] in
                        try await api.scan(folder.id)
                    }
                }
                try await group.waitForAll()
            }

            guard !activeFolders.isEmpty else {
                if !isBackground && !isBackgrounded && !Task.isCancelled {
                    await refresh(isPassive: true)
                }
                return folders.isEmpty || isPolicyRestricted
            }
            let minimumWindowEnd = clock.now.advanced(by: .milliseconds(500))
            while true {
                try Task.checkCancellation()
                let polled: [(String, FolderStatus)] = try await withThrowingTaskGroup(of: (String, FolderStatus).self) { group in
                    for folder in activeFolders {
                        group.addTask { [api] in
                            (folder.id, try await api.folderStatus(folder.id))
                        }
                    }
                    var collected: [(String, FolderStatus)] = []
                    for try await entry in group {
                        collected.append(entry)
                    }
                    return collected
                }
                var complete = true
                for (id, status) in polled {
                    statuses[id] = status
                    if status.pullErrors > 0 {
                        throw APIError.folderHasErrors(id)
                    }
                    if status.needBytes > 0 || status.state != "idle" {
                        complete = false
                    }
                }
                if complete && clock.now >= minimumWindowEnd {
                    if !isBackground { errorMessage = nil }
                    if !isBackground && !isBackgrounded && !Task.isCancelled {
                        await refresh(isPassive: true)
                    }
                    return true
                }
                guard clock.now < deadline else {
                    if !isBackground && !isBackgrounded && !Task.isCancelled {
                        await refresh(isPassive: true)
                    }
                    return false
                }
                try await Task.sleep(for: .milliseconds(500))
            }
        } catch is CancellationError {
            return false
        } catch {
            if isBackground {
                LifecycleLog.write("Background sync failed: \(error.localizedDescription)")
            } else {
                errorMessage = error.localizedDescription
            }
            return false
        }
    }

    private func waitForCore(until deadline: ContinuousClock.Instant) async throws {
        let clock = ContinuousClock()
        var lastError: Error?
        var backoff: UInt64 = 50
        while clock.now < deadline {
            try Task.checkCancellation()
            do {
                try await api.ping()
                if deviceID.isEmpty {
                    deviceID = try await api.status()
                }
                return
            } catch {
                lastError = error
                try await Task.sleep(for: .milliseconds(backoff))
                backoff = min(backoff * 2, 200)
            }
        }
        if let lastError {
            throw lastError
        }
        throw APIError.invalidResponse
    }

    func addDevice(id: String, name: String, address: String? = nil) async throws {
        let normalizedID = Self.canonicalDeviceID(normalizeDeviceID(id))
        guard !normalizedID.hasPrefix("\u{0}") else {
            throw SyncStoreError.invalidDeviceID
        }
        try await ensureCoreRunning()
        guard !isLocalDeviceID(normalizedID) else {
            throw SyncStoreError.localDeviceCannotBeAdded
        }
        await networkGate.acquire()
        do {
            defer { networkGate.release() }
            let configurations = try await api.deviceConfigurations()
            let duplicate = configurations.contains { configuration in
                Self.canonicalDeviceID(normalizeDeviceID(configuration.deviceID)) == Self.canonicalDeviceID(normalizedID)
            }
            guard !duplicate else {
                throw SyncStoreError.deviceAlreadyExists
            }
            let lanOnly = UserDefaults.standard.bool(forKey: "lanOnly")
            var allowedNetworks: [String]?
            var originalNetworks: [String] = []
            if lanOnly {
                originalNetworks = try await api.deviceDefaultNetworks()
                allowedNetworks = try intersectNetworksForLANOnly(originalNetworks)
            }
            try await api.addDevice(id: normalizedID, name: name, address: address, allowedNetworks: allowedNetworks)
            if lanOnly {
                setOriginalAllowedNetworks(originalNetworks, deviceID: normalizedID)
            }
        }
        await refresh()
    }

    func addFolder(id: String, name: String) async throws {
        try await ensureCoreRunning()
        await Self.sharedFolderGate.acquire()
        defer { Self.sharedFolderGate.release() }
        try await addDocumentsFolder(id: id, name: name)
    }

    func addFolder(id: String, name: String, externalURL: URL) async throws {
        await Self.sharedFolderGate.acquire()
        defer { Self.sharedFolderGate.release() }
        let folderID = try normalizedFolderID(id)
        let label = try normalizedFolderName(name)
        try await ensureFolderIDAvailable(folderID)
        guard externalURL.startAccessingSecurityScopedResource() else {
            throw SyncStoreError.folderAccessDenied
        }
        let previousScope = activeScopes[folderID]
        let previousBookmarks = UserDefaults.standard.dictionary(forKey: "folderBookmarks") as? [String: Data] ?? [:]
        var bookmarks = previousBookmarks
        do {
            let bookmark = try await Task.detached {
                try externalURL.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
            }.value
            bookmarks[folderID] = bookmark
            UserDefaults.standard.set(bookmarks, forKey: "folderBookmarks")
            try await api.addFolder(id: folderID, name: label, path: externalURL.path)
            activeScopes[folderID] = externalURL
            previousScope?.stopAccessingSecurityScopedResource()
            foldersNeedingReauthorization.remove(folderID)
            await refresh()
        } catch {
            externalURL.stopAccessingSecurityScopedResource()
            UserDefaults.standard.set(previousBookmarks, forKey: "folderBookmarks")
            activeScopes[folderID] = previousScope
            throw error
        }
    }

    func addLocalExternalFolder(url: URL, name: String) async throws -> (id: String, path: String) {
        await Self.sharedFolderGate.acquire()
        defer { Self.sharedFolderGate.release() }
        try await ensureCoreRunning()
        let label = try normalizedFolderName(name)
        let folderID = UUID().uuidString.lowercased()
        try await ensureFolderIDAvailable(folderID)
        guard url.startAccessingSecurityScopedResource() else {
            throw SyncStoreError.folderAccessDenied
        }
        let previousBookmarks = UserDefaults.standard.dictionary(forKey: "folderBookmarks") as? [String: Data] ?? [:]
        var bookmarks = previousBookmarks
        do {
            let bookmark = try await Task.detached {
                try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
            }.value
            bookmarks[folderID] = bookmark
            UserDefaults.standard.set(bookmarks, forKey: "folderBookmarks")
            try await api.addFolder(id: folderID, name: label, path: url.path)
            activeScopes[folderID] = url
            foldersNeedingReauthorization.remove(folderID)
            await refresh()
            return (folderID, url.path)
        } catch {
            url.stopAccessingSecurityScopedResource()
            UserDefaults.standard.set(previousBookmarks, forKey: "folderBookmarks")
            throw error
        }
    }

    func relinkFolder(_ folder: SyncthingFolder, to url: URL) async throws {
        try await ensureCoreRunning()
        guard url.startAccessingSecurityScopedResource() else {
            throw SyncStoreError.folderAccessDenied
        }
        let bookmarks = UserDefaults.standard.dictionary(forKey: "folderBookmarks") as? [String: Data] ?? [:]
        var updatedBookmarks = bookmarks
        let previousScope = activeScopes[folder.id]
        do {
            updatedBookmarks[folder.id] = try await Task.detached {
                try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
            }.value
            try await api.updateFolderPath(folder.id, path: url.path)
            UserDefaults.standard.set(updatedBookmarks, forKey: "folderBookmarks")
            activeScopes[folder.id] = url
            previousScope?.stopAccessingSecurityScopedResource()
            foldersNeedingReauthorization.remove(folder.id)
            await refresh()
        } catch {
            url.stopAccessingSecurityScopedResource()
            UserDefaults.standard.set(bookmarks, forKey: "folderBookmarks")
            activeScopes[folder.id] = previousScope
            throw error
        }
    }

    func togglePause(_ folder: SyncthingFolder) async {
        if isPolicyRestricted && folder.paused {
            return
        }
        do {
            try await ensureCoreRunning()
            let pausing = !folder.paused
            try await api.setPaused(pausing, folderID: folder.id)
            policyPausedFolders.remove(folder.id)
            savePolicyPausedFolders()
            recordActivity(
                id: "folder-pause-\(folder.id)-\(UUID().uuidString)",
                date: Date(),
                folderID: folder.id,
                title: "\(pausing ? "Paused" : "Resumed") \(folder.displayName)",
                detail: pausing ? "Syncing is paused for this folder." : "Syncing was resumed for this folder.",
                action: "Open folder"
            )
            await refresh()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func rescan(_ folder: SyncthingFolder) async {
        do {
            try await ensureCoreRunning()
            try await api.scan(folder.id)
            await refresh()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func setSharing(_ folder: SyncthingFolder, deviceID: String, shared: Bool) async {
        do {
            try await updateSharing(folder, deviceID: deviceID, shared: shared)
            await refresh()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func lookUpConnectableNames(_ candidates: [ConnectableDevice]) {
        for device in candidates where !connectableNameLookups.contains(device.endpoint) {
            connectableNameLookups.insert(device.endpoint)
            let host = device.invite.endpointHost
            let id = device.id
            Task {
                let name = await Task.detached { Self.tailnetMachineName(forNumericHost: host) }.value
                if let name { connectableNames[id] = name }
            }
        }
    }

    nonisolated static func tailnetMachineName(forNumericHost host: String) -> String? {
        var hints = addrinfo()
        hints.ai_flags = AI_NUMERICHOST
        var info: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &info) == 0, let address = info else { return nil }
        defer { freeaddrinfo(info) }
        var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        guard getnameinfo(address.pointee.ai_addr, address.pointee.ai_addrlen, &buffer, socklen_t(buffer.count), nil, 0, NI_NAMEREQD) == 0 else {
            return nil
        }
        let bytes = buffer.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }
        let name = String(decoding: bytes, as: UTF8.self).split(separator: ".").first.map(String.init) ?? ""
        return name.isEmpty ? nil : name
    }

    static func connectableFromDiscovery(_ discovery: [String: [String]], selfID: String, paired: [SyncthingDevice]) -> [ConnectableDevice] {
        let pairedIDs = Set(paired.map { canonicalDeviceID($0.deviceID) })
        let selfCanonical = canonicalDeviceID(selfID)
        var byID: [String: ConnectableDevice] = [:]
        for (rawID, addresses) in discovery {
            let canonical = canonicalDeviceID(rawID)
            guard !canonical.hasPrefix("\u{0}"), canonical != selfCanonical, !pairedIDs.contains(canonical) else { continue }
            var v4: String?
            var v6: String?
            for address in addresses {
                guard address.hasPrefix("tcp://") else { continue }
                let hostport = String(address.dropFirst("tcp://".count))
                guard let invite = try? PairingInvite.parse("roosync://pair/v1?id=\(canonical)&endpoint=\(hostport)") else { continue }
                if invite.endpointHost.hasPrefix("100.") {
                    if v4 == nil { v4 = hostport }
                } else if v6 == nil {
                    v6 = hostport
                }
            }
            guard let chosen = v4 ?? v6,
                  let invite = try? PairingInvite.parse("roosync://pair/v1?id=\(canonical)&endpoint=\(chosen)") else { continue }
            if byID[canonical] == nil {
                byID[canonical] = ConnectableDevice(id: canonical, endpoint: chosen, invite: invite)
            }
        }
        return byID.values.sorted { $0.id < $1.id }
    }

    func updateSharing(_ folder: SyncthingFolder, deviceID: String, shared: Bool, expectedPath: String? = nil, password: String = "") async throws {
        await Self.sharedFolderGate.acquire()
        defer { Self.sharedFolderGate.release() }
        try await ensureCoreRunning()
        guard !isLocalDeviceID(deviceID) else {
            throw SyncStoreError.localDeviceCannotBeShared
        }
        let folderID = folder.id
        let path = expectedPath ?? (shared ? folder.path : "")
        try await Task.detached {
            var error: NSError?
            if !RoosyncmobileShareFolderWithPeer(folderID, deviceID, shared, path, password, &error) {
                throw error ?? SyncStoreError.sharingUpdateFailed
            }
        }.value
    }

    func shareConfiguredFolders(_ items: [(folderID: String, path: String, password: String)], deviceID: String) async throws -> [String: String] {
        await Self.sharedFolderGate.acquire()
        defer { Self.sharedFolderGate.release() }
        try await ensureCoreRunning()
        let canonical = Self.canonicalDeviceID(deviceID)
        let payload: [[String: String]] = items.map {
            ["folderID": $0.folderID, "expectedPath": $0.path, "password": $0.password]
        }
        let data = try JSONSerialization.data(withJSONObject: payload)
        let requestsJSON = String(decoding: data, as: UTF8.self)
        let resultJSON = try await Task.detached { () throws -> String in
            var error: NSError?
            let result = RoosyncmobileShareFoldersBatch(canonical, requestsJSON, &error)
            if let error { throw error }
            return result
        }.value
        guard let resultData = resultJSON.data(using: .utf8),
              let entries = try JSONSerialization.jsonObject(with: resultData) as? [[String: Any]] else {
            throw APIError.invalidResponse
        }
        var failures: [String: String] = [:]
        for entry in entries {
            guard let folderID = entry["folderID"] as? String else { continue }
            if entry["ok"] as? Bool != true {
                failures[folderID] = entry["error"] as? String ?? "unknown error"
            }
        }
        return failures
    }

    func shareExternalFolder(url: URL, name: String, deviceID: String, password: String = "") async throws -> (id: String, path: String) {
        await Self.sharedFolderGate.acquire()
        defer { Self.sharedFolderGate.release() }
        try await ensureCoreRunning()
        let canonical = Self.canonicalDeviceID(deviceID)
        let configured = try await loadConfiguredFolders()
        if let existing = configured.first(where: { $0.path == url.path }) {
            let folderID = existing.id
            let livePath = existing.path
            try await Task.detached {
                var error: NSError?
                if !RoosyncmobileShareFolderWithPeer(folderID, canonical, true, livePath, password, &error) {
                    throw error ?? SyncStoreError.sharingUpdateFailed
                }
            }.value
            return (folderID, livePath)
        }
        let label = try normalizedFolderName(name)
        let folderID = UUID().uuidString.lowercased()
        try await ensureFolderIDAvailable(folderID)
        guard url.startAccessingSecurityScopedResource() else {
            throw SyncStoreError.folderAccessDenied
        }
        let previousBookmarks = UserDefaults.standard.dictionary(forKey: "folderBookmarks") as? [String: Data] ?? [:]
        var bookmarks = previousBookmarks
        do {
            let bookmark = try await Task.detached {
                try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
            }.value
            bookmarks[folderID] = bookmark
            UserDefaults.standard.set(bookmarks, forKey: "folderBookmarks")
            try await Task.detached {
                var error: NSError?
                if !RoosyncmobileCreateFolderForPeer(folderID, label, url.path, canonical, password, &error) {
                    throw error ?? SyncStoreError.sharingUpdateFailed
                }
            }.value
            activeScopes[folderID] = url
            foldersNeedingReauthorization.remove(folderID)
            return (folderID, url.path)
        } catch {
            url.stopAccessingSecurityScopedResource()
            UserDefaults.standard.set(previousBookmarks, forKey: "folderBookmarks")
            throw error
        }
    }

    func folderDefaultType() async throws -> String {
        try await ensureCoreRunning()
        return try await api.folderDefaultType()
    }

    func verifySharedFolders(deviceID: String, expected: [String: String], passwordRequiredIDs: Set<String> = []) async throws -> [String] {
        try await ensureCoreRunning()
        let canonical = Self.canonicalDeviceID(deviceID)
        let folders = try await loadConfiguredFolders()
        var missing: [String] = []
        for (folderID, path) in expected {
            guard let folder = folders.first(where: { $0.id == folderID }) else {
                missing.append(folderID)
                continue
            }
            if folder.path != path {
                missing.append(folderID)
                continue
            }
            let matches = folder.devices.filter { Self.canonicalDeviceID($0.deviceID) == canonical }
            if matches.count != 1 {
                missing.append(folderID)
                continue
            }
            if passwordRequiredIDs.contains(folderID) && !matches[0].isEncrypted {
                missing.append(folderID)
            }
        }
        return missing
    }

    func sharerName(for deviceID: String) -> String {
        nonBlank(devices.first { $0.deviceID == deviceID }?.name ?? "", or: "\(deviceID.prefix(7))…")
    }


    private func requirePendingOffer(_ folder: PendingFolder) async throws {
        guard try await api.pendingFolders().contains(folder) else {
            throw SyncStoreError.offerChanged
        }
    }

    func accept(_ folder: PendingFolder, expectedPath: String?) async {
        await Self.sharedFolderGate.acquire()
        var gateHeld = true
        func releaseGate() {
            if gateHeld {
                gateHeld = false
                Self.sharedFolderGate.release()
            }
        }
        do {
            try await ensureCoreRunning()
            guard !isLocalDeviceID(folder.deviceID) else {
                throw SyncStoreError.localDeviceCannotBeShared
            }
            let configuredFolders = try await loadConfiguredFolders()
            try await requirePendingOffer(folder)
            if let existing = configuredFolders.first(where: { folderIDsMatchExactly($0.id, folder.id) }) {
                guard let expectedPath, existing.path.utf8.elementsEqual(expectedPath.utf8) else { throw SyncStoreError.offerChanged }
                let folderID = existing.id
                let livePath = existing.path
                let offeringDevice = folder.deviceID
                try await Task.detached {
                    var error: NSError?
                    if !RoosyncmobileShareFolderWithPeer(folderID, offeringDevice, true, livePath, "", &error) {
                        throw error ?? SyncStoreError.sharingUpdateFailed
                    }
                }.value
                releaseGate()
                await refresh()
            } else if configuredFolders.contains(where: { $0.id == folder.id }) {
                throw SyncStoreError.canonicalFolderIDCollision
            } else {
                guard expectedPath == nil else { throw SyncStoreError.offerChanged }
                let vaults = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                    .appendingPathComponent("Vaults", isDirectory: true)
                try await api.acceptNewOffer(folder, base: vaults.path)
                releaseGate()
                await refresh()
            }
        } catch {
            releaseGate()
            await refresh()
            errorMessage = error.localizedDescription
        }
    }

    func dismissPendingDevice(_ device: PendingDevice) async {
        do {
            try await ensureCoreRunning()
            try await api.dismissPendingDevice(device.id)
            await refresh()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func dismissPendingFolder(_ folder: PendingFolder) async {
        do {
            try await ensureCoreRunning()
            try await requirePendingOffer(folder)
            try await api.dismissPendingFolder(folderID: folder.id, deviceID: folder.deviceID)
            await refresh()
        } catch {
            await refresh()
            errorMessage = error.localizedDescription
        }
    }

    func pauseAllFolders(_ paused: Bool) async {
        if !paused && isPolicyRestricted { return }
        let targets = folders.filter { paused ? !$0.paused : $0.paused }
        guard !targets.isEmpty else { return }
        do {
            try await ensureCoreRunning()
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        let outcomes = await withTaskGroup(of: (String, Bool, String?).self) { group in
            for folder in targets {
                group.addTask { [api] in
                    do {
                        try await api.setPaused(paused, folderID: folder.id)
                        return (folder.id, true, nil)
                    } catch {
                        return (folder.id, false, error.localizedDescription)
                    }
                }
            }
            var collected: [(String, Bool, String?)] = []
            for await outcome in group {
                collected.append(outcome)
            }
            return collected
        }
        var firstError: String?
        for (id, success, message) in outcomes {
            if success {
                if !paused {
                    policyPausedFolders.remove(id)
                }
            } else if firstError == nil {
                firstError = message
            }
        }
        savePolicyPausedFolders()
        if let firstError {
            errorMessage = firstError
        }
        await refresh()
    }

    func ignorePatterns(for folderID: String) async throws -> String {
        try await ensureCoreRunning()
        return try await api.ignores(folderID)
    }

    func saveIgnorePatterns(_ patterns: String, folderID: String) async throws {
        try await ensureCoreRunning()
        try await api.setIgnores(patterns, folderID: folderID)
    }

    nonisolated static func conflictFiles(in folderPath: String) -> [ConflictFile] {
        var result: [ConflictFile] = []
        var stack: [(path: String, depth: Int)] = [(folderPath, 1)]
        while let current = stack.popLast() {
            guard let dir = Darwin.opendir(current.path) else { continue }
            defer { Darwin.closedir(dir) }
            while let entry = Darwin.readdir(dir) {
                var rawName = entry.pointee.d_name
                let dType = Int32(entry.pointee.d_type)
                let action: Int32 = withUnsafePointer(to: &rawName) { ptr in
                    ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { cStr in
                        if cStr[0] == 0x2E && (cStr[1] == 0 || (cStr[1] == 0x2E && cStr[2] == 0)) {
                            return 0
                        }
                        if current.depth == 1 && cStr[0] == 0x2E {
                            if Darwin.strcasecmp(cStr, ".stfolder") == 0
                                || Darwin.strcasecmp(cStr, ".stversions") == 0
                                || Darwin.strcasecmp(cStr, ".stignore") == 0 {
                                return 0
                            }
                        }
                        if dType == DT_LNK { return 0 }
                        if dType == DT_DIR { return 1 }
                        if dType == DT_REG {
                            return Darwin.strstr(cStr, ".sync-conflict-") != nil ? 2 : 0
                        }
                        if dType == DT_UNKNOWN {
                            return Darwin.strstr(cStr, ".sync-conflict-") != nil ? 3 : 4
                        }
                        return 0
                    }
                }
                if action == 0 { continue }
                guard let name = withUnsafePointer(to: &rawName, { ptr in
                    ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(validatingCString: $0) }
                }) else { continue }
                let childPath = current.path.hasSuffix("/") ? current.path + name : current.path + "/" + name
                if action == 1 {
                    stack.append((childPath, current.depth + 1))
                } else if action == 2 {
                    if conflictNameParts(name) != nil {
                        result.append(ConflictFile(url: URL(fileURLWithPath: childPath)))
                    }
                } else {
                    var st = Darwin.stat()
                    guard Darwin.lstat(childPath, &st) == 0 else { continue }
                    let mode = st.st_mode & S_IFMT
                    if mode == S_IFDIR {
                        stack.append((childPath, current.depth + 1))
                    } else if mode == S_IFREG && action == 3 && conflictNameParts(name) != nil {
                        result.append(ConflictFile(url: URL(fileURLWithPath: childPath)))
                    }
                }
            }
        }
        return result.sorted { $0.url.lastPathComponent.localizedCaseInsensitiveCompare($1.url.lastPathComponent) == .orderedAscending }
    }

    nonisolated private static let syncthingInternalNames: Set<String> = [".stfolder", ".stversions", ".stignore"]

    func scanConflicts(in folder: SyncthingFolder) async -> [ConflictFile] {
        let sequence = statuses[folder.id]?.sequence ?? -1
        if let cached = cachedConflicts[folder.id], lastConflictScanSequences[folder.id] == sequence {
            return cached
        }
        let path = folder.path
        let folderID = folder.id
        let files = await Task.detached { Self.conflictFiles(in: path) }.value
        recordNewConflicts(files, previous: cachedConflicts[folderID] ?? [], folderID: folderID, sequence: sequence)
        cachedConflicts[folderID] = files
        conflictCounts[folderID] = files.count
        lastConflictScanSequences[folderID] = sequence
        return files
    }

    func reviewConflicts(_ conflicts: [ConflictFile]) async -> [ConflictFile] {
        await Task.detached {
            conflicts.map { ConflictFile(url: $0.url, includeDigests: true) }
        }.value
    }

    private func recordNewConflicts(_ files: [ConflictFile], previous: [ConflictFile], folderID: String, sequence: Int64) {
        let previousPaths = Set(previous.map(\.url.path))
        for file in files where !previousPaths.contains(file.url.path) {
            recordActivity(
                id: "conflict-found-\(folderID)-\(sequence)-\(Data(file.url.path.utf8).base64EncodedString())",
                date: Date(),
                folderID: folderID,
                title: "Conflict in \(folderDisplayName(folderID))",
                detail: "\(file.url.lastPathComponent) needs a choice.",
                action: "Open folder"
            )
        }
    }

    private func scheduleConflictScanIfNeeded(force: Bool) {
        guard foldersLoaded else { return }
        if conflictScanning {
            if force { pendingForcedConflictScan = true }
            return
        }
        let currentIDs = Set(folders.map(\.id))
        let folderSetChanged = currentIDs != conflictScanFolderIDs
        let scanTargets: [SyncthingFolder]
        let now = Date()
        if force || folderSetChanged {
            scanTargets = folders
        } else {
            let targets = folders.filter { folder in
                if statuses[folder.id]?.isSyncing == true { return false }
                let seq = statuses[folder.id]?.sequence ?? -1
                guard lastConflictScanSequences[folder.id] != seq else { return false }
                if let prev = lastConflictScanAt[folder.id], now.timeIntervalSince(prev) < 10 {
                    return false
                }
                return true
            }
            guard !targets.isEmpty else { return }
            scanTargets = targets
        }
        guard !scanTargets.isEmpty else {
            conflictScanFolderIDs = currentIDs
            return
        }
        conflictScanning = true
        conflictScanFolderIDs = currentIDs
        let scanPlan: [(id: String, path: String, sequence: Int64)] = scanTargets.map {
            ($0.id, $0.path, statuses[$0.id]?.sequence ?? -1)
        }
        Task { [weak self] in
            let scanned = await Task.detached { () -> [(id: String, sequence: Int64, files: [ConflictFile])] in
                scanPlan.map { entry in
                    (entry.id, entry.sequence, SyncStore.conflictFiles(in: entry.path))
                }
            }.value
            guard let self else { return }
            self.conflictScanning = false
            var counts = self.conflictCounts
            var conflicts = self.cachedConflicts
            for entry in scanned {
                self.recordNewConflicts(entry.files, previous: conflicts[entry.id] ?? [], folderID: entry.id, sequence: entry.sequence)
                counts[entry.id] = entry.files.count
                conflicts[entry.id] = entry.files
                self.lastConflictScanSequences[entry.id] = entry.sequence
                self.lastConflictScanAt[entry.id] = Date()
            }
            if self.conflictCounts != counts { self.conflictCounts = counts }
            if self.cachedConflicts != conflicts { self.cachedConflicts = conflicts }
            if self.pendingForcedConflictScan {
                self.pendingForcedConflictScan = false
                self.scheduleConflictScanIfNeeded(force: true)
            }
        }
    }

    nonisolated private static func validateConflict(_ url: URL, folderID: String, folders: [SyncthingFolder]) throws {
        guard conflictNameParts(url.lastPathComponent) != nil else {
            throw SyncStoreError.invalidConflictName
        }
        guard let folder = folders.first(where: { $0.id == folderID }) else {
            throw SyncStoreError.invalidConflictName
        }
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey]
        guard let values = try? url.resourceValues(forKeys: keys),
              values.isRegularFile == true, values.isSymbolicLink != true else {
            throw SyncStoreError.invalidConflictName
        }
        let rootURL = URL(fileURLWithPath: folder.path)
        let rootValues = try? rootURL.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
        guard rootValues?.isSymbolicLink != true, rootValues?.isDirectory == true else {
            throw SyncStoreError.invalidConflictName
        }
        let root = rootURL.standardizedFileURL.path
        let candidate = url.resolvingSymlinksInPath().standardizedFileURL.path
        guard candidate.hasPrefix(root + "/"),
              let topLevel = candidate.dropFirst(root.count + 1).split(separator: "/").first,
              !syncthingInternalNames.contains(String(topLevel).lowercased()) else {
            throw SyncStoreError.invalidConflictName
        }
    }

    func conflictCopyIsMine(_ conflict: ConflictFile, in folder: SyncthingFolder) -> Bool? {
        guard folder.type == "sendreceive", conflict.originalExists, let winner = conflict.modifierID?.uppercased(), winner.count == 7 else { return nil }
        let local = Self.canonicalDeviceID(deviceID)
        let others = folder.devices.map { Self.canonicalDeviceID($0.deviceID) }.filter { $0 != local }
        guard others.count == 1, local.count >= 7, others[0].count >= 7 else { return nil }
        let mine = String(local.prefix(7)).uppercased()
        let theirs = String(others[0].prefix(7)).uppercased()
        guard mine != theirs else { return nil }
        if winner == mine { return false }
        if winner == theirs { return true }
        return nil
    }

    func resolve(_ conflict: ConflictFile, choice: ConflictChoice, folderID: String) async throws {
        let paths: Set<URL> = [conflict.url, conflict.originalURL]
        guard resolvingConflicts.isDisjoint(with: paths) else { throw SyncStoreError.conflictChanged }
        resolvingConflicts.formUnion(paths)
        defer { resolvingConflicts.subtract(paths) }
        try await ensureCoreRunning()
        let snapshotFolders = folders
        let url = conflict.url
        let checkCandidate = api.checkConflictCandidate
        let resolution = Task.detached {
            func validate() throws {
                try Self.validateConflict(url, folderID: folderID, folders: snapshotFolders)
                let current = ConflictFile(url: url, includeDigests: true)
                guard current.conflictSignature != nil,
                      current.conflictSignature == conflict.conflictSignature,
                      current.originalExists == conflict.originalExists,
                      (!current.originalExists || current.originalSignature != nil),
                      current.originalSignature == conflict.originalSignature else {
                    throw SyncStoreError.conflictChanged
                }
                try Self.validateOriginal(current.originalURL, folderID: folderID, folders: snapshotFolders)
                try Task.checkCancellation()
            }
            try validate()
            let fileManager = FileManager.default
            switch choice {
            case .both:
                guard let folder = snapshotFolders.first(where: { $0.id == folderID }) else { throw SyncStoreError.invalidConflictName }
                let root = URL(fileURLWithPath: folder.path).standardizedFileURL.path
                let parent = url.standardizedFileURL.deletingLastPathComponent()
                let directory = parent.path
                guard directory == root || directory.hasPrefix(root + "/") else { throw SyncStoreError.invalidConflictName }
                let prefix = directory == root ? "" : String(directory.dropFirst(root.count + 1)) + "/"
                func reservedNames() throws -> Set<String> {
                    Set(try fileManager.contentsOfDirectory(atPath: parent.path).compactMap { sibling in
                        guard let parts = parseConflictNameDetails(sibling) else { return nil }
                        return (parts.originalName + parts.extensionSuffix).lowercased()
                    })
                }
                var reserved = try reservedNames()
                for index in 1..<100 {
                    let number = index == 1 ? "" : " \(index)"
                    let leaf = "\(conflict.originalName) (conflict copy\(number))\(conflict.extensionSuffix)"
                        .replacingOccurrences(of: ".sync-conflict-", with: ".sync-copy-", options: .literal)
                    let candidate = parent.appendingPathComponent(leaf)
                    var stat = Darwin.stat()
                    if Darwin.lstat(candidate.path, &stat) == 0 { continue }
                    guard errno == ENOENT else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                    if reserved.contains(leaf.lowercased()) { continue }
                    try await checkCandidate(folder, prefix + leaf)
                    reserved = try reservedNames()
                    try validate()
                    if reserved.contains(leaf.lowercased()) { continue }
                    if renamex_np(url.path, candidate.path, UInt32(RENAME_EXCL)) == 0 { return }
                    guard errno == EEXIST else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                }
                throw POSIXError(.EEXIST)
            case .copy:
                if conflict.originalExists {
                    _ = try fileManager.replaceItemAt(conflict.originalURL, withItemAt: url)
                } else if renamex_np(url.path, conflict.originalURL.path, UInt32(RENAME_EXCL)) != 0 {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            case .original:
                guard conflict.originalExists else { throw SyncStoreError.conflictChanged }
                try fileManager.removeItem(at: url)
            }
        }
        try await withTaskCancellationHandler {
            try await resolution.value
        } onCancel: {
            resolution.cancel()
        }
        cachedConflicts[folderID]?.removeAll { $0.url == url }
        lastConflictScanSequences.removeValue(forKey: folderID)
        conflictCounts[folderID] = cachedConflicts[folderID]?.count ?? 0
        recordActivity(
            id: "conflict-\(UUID().uuidString)",
            date: Date(),
            folderID: folderID,
            title: "Resolved \(conflict.originalFileName)",
            detail: "Chose \(choice == .both ? "both versions" : choice == .copy ? "the conflict copy" : "the original").",
            action: "Open folder"
        )
        defer { scheduleConflictScanIfNeeded(force: true) }
        do {
            try await api.scan(folderID)
        } catch {
            throw SyncStoreError.conflictRescan(error.localizedDescription)
        }
    }

    nonisolated private static func validateOriginal(_ url: URL, folderID: String, folders: [SyncthingFolder]) throws {
        guard let folder = folders.first(where: { $0.id == folderID }) else {
            throw SyncStoreError.invalidConflictName
        }
        let rootURL = URL(fileURLWithPath: folder.path)
        let rootValues = try? rootURL.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
        guard rootValues?.isSymbolicLink != true, rootValues?.isDirectory == true else {
            throw SyncStoreError.invalidConflictName
        }
        let root = rootURL.standardizedFileURL.path
        let candidate = url.standardizedFileURL.path
        guard candidate.hasPrefix(root + "/") else { throw SyncStoreError.invalidConflictName }
        let relative = String(candidate.dropFirst(root.count + 1))
        guard !relative.isEmpty, !relative.split(separator: "/").contains("..") else {
            throw SyncStoreError.invalidConflictName
        }
        var ancestor = URL(fileURLWithPath: root, isDirectory: true)
        for component in relative.split(separator: "/").dropLast() {
            ancestor.appendPathComponent(String(component), isDirectory: true)
            let values = try? ancestor.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
            guard values?.isSymbolicLink != true, values?.isDirectory == true else {
                throw SyncStoreError.invalidConflictName
            }
        }
        if FileManager.default.fileExists(atPath: candidate) {
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values?.isRegularFile == true, values?.isSymbolicLink != true else {
                throw SyncStoreError.invalidConflictName
            }
        }
    }

    nonisolated private static func conflictNameParts(_ name: String) -> (String, String)? {
        guard let details = parseConflictNameDetails(name) else { return nil }
        return (details.originalName, details.extensionSuffix)
    }

    private func reportNetworkState(metered: Bool, usable: Bool, changed: Bool) async {
        let signature = "\(metered)-\(usable)"
        guard changed || signature != lastReportedNetworkSignature else { return }
        await networkGate.acquire()
        defer { networkGate.release() }
        guard changed || signature != lastReportedNetworkSignature else { return }
        do {
            try await ensureCoreRunning()
            try await api.reportNetwork(metered: metered, usable: usable, changed: changed)
            lastReportedNetworkSignature = signature
        } catch {
            lastReportedNetworkSignature = ""
        }
    }

    private func fetchTransferSnapshots(for folders: [SyncthingFolder], reservedGenerations: [String: Int]? = nil) async -> [TransferFetchOutcome] {
        var generations: [String: Int] = [:]
        for folder in folders {
            if let reserved = reservedGenerations?[folder.id] {
                generations[folder.id] = reserved
            } else {
                transferGenerations[folder.id, default: 0] += 1
                generations[folder.id] = transferGenerations[folder.id] ?? 0
            }
        }
        return await withTaskGroup(of: TransferFetchOutcome.self) { group in
            for folder in folders {
                let generation = generations[folder.id] ?? 0
                group.addTask { [api] in
                    do {
                        var first = try await api.transfers(folder.id, page: 1)
                        guard first.folder.utf8.elementsEqual(folder.id.utf8) else { throw APIError.invalidResponse }
                        var files = first.files
                        var more = first.more
                        var page = 2
                        var sequenceMismatch = false
                        while more && page <= 3 {
                            let next = try await api.transfers(folder.id, page: page)
                            guard next.folder.utf8.elementsEqual(folder.id.utf8) else { throw APIError.invalidResponse }
                            if next.sequence != first.sequence {
                                sequenceMismatch = true
                                break
                            }
                            files.append(contentsOf: next.files)
                            more = next.more
                            page += 1
                        }
                        first = FolderTransfers(
                            folder: first.folder,
                            sequence: first.sequence,
                            order: first.order,
                            dataSaver: first.dataSaver,
                            metered: first.metered,
                            peers: first.peers,
                            files: files,
                            more: more
                        )
                        var staleReason: String? = sequenceMismatch ? "Changed while reading" : nil
                        var statusAfter: FolderStatus?
                        if staleReason == nil {
                            do {
                                let fetchedStatus = try await api.folderStatus(folder.id)
                                statusAfter = fetchedStatus
                                if fetchedStatus.sequence != first.sequence {
                                    staleReason = "Changed while reading"
                                }
                            } catch {
                                staleReason = "Final folder status was unavailable"
                            }
                        }
                        return TransferFetchOutcome(
                            folderID: folder.id,
                            generation: generation,
                            snapshot: TransferSnapshot(transfer: first, fetchedAt: Date(), staleReason: staleReason, confirmedAt: nil),
                            statusAfter: statusAfter,
                            error: nil
                        )
                    } catch {
                        return TransferFetchOutcome(folderID: folder.id, generation: generation, snapshot: nil, statusAfter: nil, error: error.localizedDescription)
                    }
                }
            }
            var outcomes: [TransferFetchOutcome] = []
            for await outcome in group {
                outcomes.append(outcome)
            }
            return outcomes
        }
    }

    private func publishTransferOutcomes(_ outcomes: [TransferFetchOutcome]) {
        guard !(isBackgrounded && activeBackgroundSyncCount == 0) else { return }
        let activeFolderIDs = Set(folders.map(\.id))
        var shouldPersist = false
        for outcome in outcomes {
            guard activeFolderIDs.contains(outcome.folderID),
                  transferGenerations[outcome.folderID] == outcome.generation else {
                continue
            }
            if let statusAfter = outcome.statusAfter,
               statusAfter.sequence >= (statuses[outcome.folderID]?.sequence ?? -1),
               statuses[outcome.folderID] != statusAfter {
                statuses[outcome.folderID] = statusAfter
            }
            if var snapshot = outcome.snapshot {
                let folder = folders.first { $0.id == outcome.folderID }
                let freshConfirmed = snapshot.staleReason == nil
                    && folder?.paused == false
                    && !snapshot.transfer.peers.isEmpty
                    && snapshot.transfer.peers.allSatisfy {
                        peer in peer.state == "confirmed" && connectedDeviceIDs.contains { connected in connected.caseInsensitiveCompare(peer.deviceID) == .orderedSame }
                    }
                let old = transferSnapshots[outcome.folderID]
                if freshConfirmed {
                    let wasConfirmed = old?.staleReason == nil && old?.transfer.peers.isEmpty == false && old?.transfer.peers.allSatisfy({ $0.state == "confirmed" }) == true
                    if old?.confirmedAt == nil || old?.transfer.sequence != snapshot.transfer.sequence || !wasConfirmed {
                        snapshot = TransferSnapshot(transfer: snapshot.transfer, fetchedAt: snapshot.fetchedAt, staleReason: snapshot.staleReason, confirmedAt: Date())
                    } else {
                        snapshot = TransferSnapshot(transfer: snapshot.transfer, fetchedAt: snapshot.fetchedAt, staleReason: snapshot.staleReason, confirmedAt: old?.confirmedAt)
                    }
                } else if old?.confirmedAt != nil {
                    snapshot = TransferSnapshot(transfer: snapshot.transfer, fetchedAt: snapshot.fetchedAt, staleReason: snapshot.staleReason, confirmedAt: old?.confirmedAt)
                }
                let contentChanged = old == nil
                    || old?.transfer != snapshot.transfer
                    || old?.staleReason != snapshot.staleReason
                    || old?.confirmedAt != snapshot.confirmedAt
                let freshnessRefreshDue = old.map { snapshot.fetchedAt.timeIntervalSince($0.fetchedAt) >= 12 } ?? true
                if contentChanged || freshnessRefreshDue {
                    transferSnapshots[outcome.folderID] = snapshot
                }
                if contentChanged {
                    shouldPersist = true
                }
            } else if let old = transferSnapshots[outcome.folderID] {
                let stale = TransferSnapshot(
                    transfer: old.transfer,
                    fetchedAt: old.fetchedAt,
                    staleReason: outcome.error ?? "Transfer state is unavailable",
                    confirmedAt: old.confirmedAt
                )
                if transferSnapshots[outcome.folderID] != stale {
                    transferSnapshots[outcome.folderID] = stale
                    shouldPersist = true
                }
            }
        }
        if shouldPersist {
            persistTransferSnapshots()
        }
    }

    func transferIsCurrent(_ folderID: String) -> Bool {
        guard let folder = folders.first(where: { $0.id == folderID }),
              let snapshot = transferSnapshots[folderID],
              !snapshot.isStale,
              !folder.paused,
              statuses[folderID]?.sequence == snapshot.transfer.sequence else {
            return false
        }
        return true
    }

    func peerIsFreshlyConfirmed(_ peer: TransferPeer, folderID: String) -> Bool {
        guard transferIsCurrent(folderID), peer.state == "confirmed" else { return false }
        return connectedDeviceIDs.contains { $0.caseInsensitiveCompare(peer.deviceID) == .orderedSame }
    }

    func confirmedDate(for folderID: String) -> Date? {
        guard transferIsCurrent(folderID), let snapshot = transferSnapshots[folderID],
              !snapshot.transfer.peers.isEmpty,
              snapshot.transfer.peers.allSatisfy({ peerIsFreshlyConfirmed($0, folderID: folderID) }) else {
            return nil
        }
        return snapshot.confirmedAt
    }

    private func markAllTransfersStale(_ reason: String) {
        detailTransferTask?.cancel()
        detailTransferTask = nil
        let allFolderIDs = Set(transferSnapshots.keys)
            .union(folders.map(\.id))
            .union(transferGenerations.keys)
        for folderID in allFolderIDs {
            transferGenerations[folderID, default: 0] += 1
        }
        guard !transferSnapshots.isEmpty else { return }
        var updated = transferSnapshots
        for (folderID, old) in updated {
            updated[folderID] = TransferSnapshot(transfer: old.transfer, fetchedAt: old.fetchedAt, staleReason: reason, confirmedAt: old.confirmedAt)
        }
        transferSnapshots = updated
        persistTransferSnapshots()
        updateSharedSnapshot()
    }

    private func persistTransferSnapshots() {
        var display: [String: TransferSnapshot] = [:]
        for (folderID, snapshot) in transferSnapshots {
            let transfer = snapshot.transfer
            let trimmed = FolderTransfers(
                folder: transfer.folder,
                sequence: transfer.sequence,
                order: transfer.order,
                dataSaver: transfer.dataSaver,
                metered: transfer.metered,
                peers: transfer.peers,
                files: Array(transfer.files.prefix(30)),
                more: transfer.more
            )
            display[folderID] = TransferSnapshot(transfer: trimmed, fetchedAt: snapshot.fetchedAt, staleReason: snapshot.staleReason, confirmedAt: snapshot.confirmedAt)
        }
        TransferSnapshotCache.save(display, profile: Self.transferSnapshotProfile())
    }

    private func updateSharedSnapshot() {
        guard foldersLoaded else { return }
        let outgoingPending = transferSnapshots.values.reduce(0) { count, snapshot in
            count + snapshot.transfer.peers.reduce(0) { $0 + max(0, $1.needItems) + max(0, $1.needDeletes) }
        }
        let incomingPending = statuses.values.reduce(0) {
            $0 + max(0, $1.needFiles) + max(0, $1.needDirectories) + max(0, $1.needSymlinks) + max(0, $1.needDeletes)
        }
        let confirmed = folders.compactMap { transferSnapshots[$0.id]?.confirmedAt }.max()
        let snapshot = RooSyncWidgetSnapshot(
            generatedAt: Date(),
            pendingCount: incomingPending + outgoingPending + shareInboxPendingCount,
            lastConfirmedAt: confirmed,
            transferStateStale: folders.contains { transferSnapshots[$0.id]?.isStale ?? true },
            folders: folders.map { SharedFolderSnapshot(id: $0.id, label: $0.displayName, path: $0.path, type: $0.type, paused: $0.paused) }
        )
        let now = Date()
        let meaningfulChange = lastWidgetSnapshot?.pendingCount != snapshot.pendingCount
            || lastWidgetSnapshot?.lastConfirmedAt != snapshot.lastConfirmedAt
            || lastWidgetSnapshot?.transferStateStale != snapshot.transferStateStale
            || lastWidgetSnapshot?.folders != snapshot.folders
        let freshnessRenewalDue = !snapshot.transferStateStale
            && (lastWidgetSnapshot.map { now.timeIntervalSince($0.generatedAt) >= 12 } ?? true)
        if lastWidgetSnapshot == nil || meaningfulChange || freshnessRenewalDue {
            if SharedSnapshotStore.saveWidgetSnapshot(snapshot) {
                lastWidgetSnapshot = snapshot
                WidgetCenter.shared.reloadTimelines(ofKind: "RooSyncStatusWidget")
            }
        }
    }

    private func updateShareInboxCounts() {
        shareInboxPendingCount = ShareInbox.pendingCount()
        shareInboxFailedCount = ShareInbox.failedCount()
        updateSharedSnapshot()
    }

    private func scheduleShareInboxCountUpdate() {
        Task { [weak self] in
            let counts = await Task.detached {
                (ShareInbox.pendingCount(), ShareInbox.failedCount())
            }.value
            guard let self else { return }
            self.shareInboxPendingCount = counts.0
            self.shareInboxFailedCount = counts.1
            self.updateSharedSnapshot()
        }
    }

    private func drainShareInbox(for folders: [SyncthingFolder]) async {
        let inputs = folders.map { (id: $0.id, path: $0.path, type: $0.type, paused: $0.paused) }
        let results = await Task.detached { ShareInbox.drain(folders: inputs) }.value
        guard !results.isEmpty else {
            updateShareInboxCounts()
            return
        }
        var scanned = Set<String>()
        for result in results {
            switch result {
            case .success(let success):
                recordActivity(
                    id: "share-inbox-\(success.operationID)",
                    date: Date(),
                    folderID: success.folderID,
                    title: "Added \(success.fileName)",
                    detail: "A file shared from another app was added to \(folderDisplayName(success.folderID)).",
                    action: "Open folder"
                )
                if !scanned.contains(success.folderID) {
                    scanned.insert(success.folderID)
                    try? await api.scan(success.folderID)
                }
            case .failure(let failure):
                recordActivity(
                    id: "share-inbox-\(failure.operationID)",
                    date: Date(),
                    folderID: failure.folderID.isEmpty ? nil : failure.folderID,
                    title: "Could not add \(failure.fileName.isEmpty ? "shared file" : failure.fileName)",
                    detail: failure.message,
                    action: failure.folderID.isEmpty ? nil : "Open folder"
                )
            }
        }
        updateShareInboxCounts()
    }

    func retrySharedFiles() async {
        do {
            _ = try ShareInbox.retryFailed()
            updateShareInboxCounts()
            await refresh()
        } catch {
            report(error)
        }
    }

    func setTransferOrder(_ order: String, folderID: String) async {
        do {
            try await ensureCoreRunning()
            try await api.setOrder(order, folderID: folderID)
            await refresh()
        } catch {
            report(error)
        }
    }

    func setDataSaver(_ enabled: Bool, folderID: String) async {
        do {
            try await ensureCoreRunning()
            try await api.setDataSaver(enabled, folderID: folderID)
            await refresh()
        } catch {
            report(error)
        }
    }

    func prioritize(_ file: TransferFile, folderID: String) async {
        do {
            try await ensureCoreRunning()
            if transferSnapshots[folderID]?.isStale == true {
                throw SyncStoreError.staleTransferState
            }
            try await api.prioritize(file.name, folderID: folderID)
            await refresh()
        } catch {
            report(error)
        }
    }

    private func folderDisplayName(_ folderID: String) -> String {
        folders.first(where: { $0.id == folderID })?.displayName ?? folderID
    }

    private func recordEvents(_ events: [SyncthingEvent]) {
        for event in events {
            let data = event.data ?? [:]
            let folderID = data["folder"]?.stringValue
            var title: String?
            var detail = ""
            var action: String?
            switch event.type {
            case "ItemFinished":
                let item = data["item"]?.stringValue ?? "file"
                let error = data["error"]?.stringValue ?? ""
                if !error.isEmpty {
                    title = "Could not sync \(item)"
                    detail = error
                } else if data["action"]?.stringValue == "delete" {
                    title = "Removed \(item) from this iPhone"
                    detail = folderID.map { "Finished in \(folderDisplayName($0))." } ?? "Finished removing."
                } else if data["type"]?.stringValue == "file" {
                    title = "Copied \(item) to this iPhone"
                    detail = folderID.map { "Finished in \(folderDisplayName($0))." } ?? "Finished copying."
                } else {
                    title = "Updated \(item) on this iPhone"
                    detail = folderID.map { "Finished in \(folderDisplayName($0))." } ?? "Finished updating."
                }
                action = folderID == nil ? nil : "Open folder"
            case "FolderErrors":
                title = "Folder needs attention"
                detail = folderID.map { "Review errors in \(folderDisplayName($0))." } ?? "Review folder errors."
                action = folderID == nil ? nil : "Open folder"
            case "FolderCompletion":
                let needItems = data["needItems"]?.intValue ?? 0
                let needDeletes = data["needDeletes"]?.intValue ?? 0
                guard needItems > 0 || needDeletes > 0 else { continue }
                let device = data["device"]?.stringValue ?? ""
                let name = devices.first { $0.deviceID.caseInsensitiveCompare(device) == .orderedSame }?.displayName ?? String(device.prefix(7))
                title = "\(name) is receiving"
                var pieces: [String] = []
                if needItems > 0 { pieces.append(needItems == 1 ? "1 item" : "\(needItems) items") }
                if needDeletes > 0 { pieces.append(needDeletes == 1 ? "1 deletion" : "\(needDeletes) deletions") }
                detail = "\(pieces.joined(separator: " and ")) pending\(folderID.map { " in \(folderDisplayName($0))" } ?? "")."
                action = folderID == nil ? nil : "Open folder"
            case "LocalIndexUpdated":
                let files = data["files"]?.intValue ?? data["items"]?.intValue ?? 0
                if files > 0 {
                    title = "This iPhone indexed \(files == 1 ? "1 change" : "\(files) changes")"
                    detail = folderID.map { "Changes in \(folderDisplayName($0)) were indexed." } ?? "Local changes were indexed."
                }
            case "RemoteIndexUpdated":
                let files = data["files"]?.intValue ?? data["items"]?.intValue ?? 0
                if files > 0 {
                    title = "A device sent \(files == 1 ? "1 change" : "\(files) changes")"
                    detail = folderID.map { "Incoming changes for \(folderDisplayName($0))." } ?? "Incoming changes were announced."
                }
            default:
                break
            }
            guard let title else { continue }
            recordActivity(id: "event-\(event.id)", date: Date(), folderID: folderID, title: title, detail: detail, action: action)
        }
    }

    private func recordActivity(id: String, date: Date, folderID: String?, title: String, detail: String, action: String?) {
        guard !recordedActivityIDs.contains(id) else { return }
        recordedActivityIDs.insert(id)
        activities.insert(ActivityEntry(id: id, date: date, folderID: folderID, title: title, detail: detail, action: action), at: 0)
        if activities.count > 100 {
            activities = Array(activities.prefix(100))
            recordedActivityIDs = Set(activities.map(\.id))
        }
    }

    func logs() async throws -> String {
        let lifecycle = await Task.detached { LifecycleLog.contents() }.value
        do {
            let coreLog = try await api.logs()
            if lifecycle.isEmpty { return coreLog }
            if coreLog.isEmpty { return lifecycle }
            return lifecycle + "\n\n" + coreLog
        } catch {
            guard !lifecycle.isEmpty else { throw error }
            return lifecycle
        }
    }

    func savePreferences(_ value: NetworkPreferences) async {
        await networkGate.acquire()
        do {
            defer { networkGate.release() }
            try await ensureCoreRunning()
            let patch = SyncthingOptionsPatch(
                localAnnounceEnabled: value.discoveryEnabled,
                globalAnnounceEnabled: value.discoveryEnabled && !value.lanOnly,
                relaysEnabled: value.relaysEnabled && !value.lanOnly,
                natEnabled: !value.lanOnly,
                maxSendKbps: value.maxSendKbps,
                maxRecvKbps: value.maxReceiveKbps
            )
            try await api.saveOptions(patch)
            try await applyLANRestrictionCore(value.lanOnly)
            preferences = value
            UserDefaults.standard.set(value.discoveryEnabled, forKey: "discoveryEnabled")
            UserDefaults.standard.set(value.relaysEnabled, forKey: "relaysEnabled")
            UserDefaults.standard.set(value.lanOnly, forKey: "lanOnly")
            UserDefaults.standard.set(value.maxSendKbps, forKey: "maxSendKbps")
            UserDefaults.standard.set(value.maxReceiveKbps, forKey: "maxReceiveKbps")
            UserDefaults.standard.set(true, forKey: "networkPreferencesSaved")
            UserDefaults.standard.set(value.pauseOnCellular, forKey: "pauseOnCellular")
            UserDefaults.standard.set(value.pauseOnBattery, forKey: "pauseOnBattery")
            UserDefaults.standard.set(value.keepAliveWhileCharging, forKey: "keepAliveWhileCharging")
            UserDefaults.standard.set(value.syncHours.rawValue, forKey: "syncHours")
            UserDefaults.standard.set(value.windowStartMinutes, forKey: "windowStartMinutes")
            UserDefaults.standard.set(value.windowEndMinutes, forKey: "windowEndMinutes")
            if !foldersLoaded {
                folders = try await loadConfiguredFolders()
                foldersLoaded = true
            }
            await applyPowerPolicy()
            updateKeepAwake()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func updateSceneActivity(_ active: Bool) {
        let wasActive = sceneIsActive
        sceneIsActive = active
        updateKeepAwake()
        if active {
            if isBackgrounded {
                enterForeground()
            }
            guard !wasActive else { return }
            start()
            Task { [weak self] in
                await self?.refresh(isPassive: true)
            }
        } else {
            refreshTask?.cancel()
            refreshTask = nil
            enterBackgroundWithAssertion()
        }
    }

    var isPolicyRestricted: Bool {
        if thermalState == .critical { return true }
        if preferences.pauseOnCellular && isCellular { return true }
        if preferences.pauseOnBattery && isOnBattery { return true }
        return isOutsideSyncWindow
    }

    var isOutsideSyncWindow: Bool {
        guard preferences.syncHours == .scheduled else { return false }
        let start = preferences.windowStartMinutes
        let end = preferences.windowEndMinutes
        if start == end { return false }
        let now = Calendar.current.dateComponents([.hour, .minute], from: Date())
        let minutes = (now.hour ?? 0) * 60 + (now.minute ?? 0)
        if start < end {
            return minutes < start || minutes >= end
        }
        return minutes >= end && minutes < start
    }

    var pauseReason: String? {
        if thermalState == .critical { return "Cooling down iPhone" }
        if isOutsideSyncWindow {
            return "Paused until \(Self.windowStartFormatter.string(from: nextWindowStart()))"
        }
        if preferences.pauseOnCellular && isCellular { return "Waiting for Wi-Fi" }
        if preferences.pauseOnBattery && isOnBattery { return "Waiting to be plugged in" }
        return nil
    }

    func isPausedByPolicy(_ folderID: String) -> Bool {
        policyPausedFolders.contains(folderID)
    }

    private static let windowStartFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.timeStyle = .short
        formatter.dateStyle = .none
        return formatter
    }()

    private func nextWindowStart() -> Date {
        let calendar = Calendar.current
        let now = Date()
        let start = preferences.windowStartMinutes
        var components = calendar.dateComponents([.year, .month, .day], from: now)
        components.hour = start / 60
        components.minute = start % 60
        components.second = 0
        let todayStart = calendar.date(from: components) ?? now
        if todayStart > now { return todayStart }
        return calendar.date(byAdding: .day, value: 1, to: todayStart) ?? todayStart
    }

    func clearError() {
        errorMessage = nil
    }

    func report(_ error: Error) {
        errorMessage = error.localizedDescription
    }

    func renameDevice(_ id: String, name: String) async throws {
        try await ensureCoreRunning()
        try await api.renameDevice(id, name: name)
        await refresh()
    }

    private func reportRefreshError(_ error: Error, isPassive: Bool) {
        markAllTransfersStale("Refresh failed")
        if isPassive {
            passiveRefreshWarning = error.localizedDescription
        } else {
            errorMessage = error.localizedDescription
        }
    }

    private func applyPowerPolicy(isPassive: Bool = false, epoch: Int? = nil) async {
        guard foldersLoaded, coreIsRunning else { return }
        let effectiveEpoch = epoch ?? refreshEpoch
        let isStillCurrent = {
            !Task.isCancelled
                && self.refreshEpoch == effectiveEpoch
                && !(self.isBackgrounded && self.activeBackgroundSyncCount == 0)
        }
        guard isStillCurrent() else { return }
        wasPolicyRestricted = isPolicyRestricted
        var changed = false
        if isPolicyRestricted {
            for folder in folders where !folder.paused {
                guard isStillCurrent() else { break }
                do {
                    try await api.setPaused(true, folderID: folder.id)
                    policyPausedFolders.insert(folder.id)
                    savePolicyPausedFolders()
                    changed = true
                } catch {
                    if !isCancellation(error) && isStillCurrent() {
                        reportRefreshError(error, isPassive: isPassive)
                    }
                }
            }
        } else {
            for folder in folders where policyPausedFolders.contains(folder.id) {
                guard isStillCurrent() else { break }
                do {
                    try await api.setPaused(false, folderID: folder.id)
                    policyPausedFolders.remove(folder.id)
                    savePolicyPausedFolders()
                    changed = true
                } catch {
                    if !isCancellation(error) && isStillCurrent() {
                        reportRefreshError(error, isPassive: isPassive)
                    }
                }
            }
        }
        guard isStillCurrent() else { return }
        let currentFolderIDs = Set(folders.map(\.id))
        let pruned = policyPausedFolders.intersection(currentFolderIDs)
        if pruned != policyPausedFolders {
            policyPausedFolders = pruned
            savePolicyPausedFolders()
        }
        if changed {
            do {
                let reloaded = try await loadConfiguredFolders(expectedEpoch: effectiveEpoch)
                guard isStillCurrent() else { return }
                folders = reloaded
            } catch {
                if !isCancellation(error) && isStillCurrent() {
                    reportRefreshError(error, isPassive: isPassive)
                }
            }
        }
    }

    private func updateKeepAwake() {
        let charging = UIDevice.current.batteryState == .charging || UIDevice.current.batteryState == .full
        UIApplication.shared.isIdleTimerDisabled = sceneIsActive && preferences.keepAliveWhileCharging && charging
    }

    private func mergeNetworkPreferences(from values: SyncthingOptions) -> NetworkPreferences {
        let defaults = UserDefaults.standard
        var loaded = preferences
        if defaults.bool(forKey: "networkPreferencesSaved") {
            loaded.discoveryEnabled = defaults.object(forKey: "discoveryEnabled") as? Bool ?? true
            loaded.relaysEnabled = defaults.object(forKey: "relaysEnabled") as? Bool ?? true
            loaded.lanOnly = defaults.object(forKey: "lanOnly") as? Bool ?? false
            loaded.maxSendKbps = defaults.object(forKey: "maxSendKbps") as? Int ?? 0
            loaded.maxReceiveKbps = defaults.object(forKey: "maxReceiveKbps") as? Int ?? 0
        } else {
            loaded.discoveryEnabled = values.localAnnounceEnabled
            loaded.relaysEnabled = values.relaysEnabled
            loaded.lanOnly = false
            loaded.maxSendKbps = values.maxSendKbps
            loaded.maxReceiveKbps = values.maxRecvKbps
        }
        return loaded
    }

    func applyLANRestriction() async throws {
        await networkGate.acquire()
        defer { networkGate.release() }
        let enabled = UserDefaults.standard.object(forKey: "lanOnly") as? Bool ?? false
        try await applyLANRestrictionCore(enabled)
    }

    private func applyLANRestrictionIfNeeded(devices: [SyncthingDevice]) async throws {
        let enabled = UserDefaults.standard.object(forKey: "lanOnly") as? Bool ?? false
        if !enabled {
            let stored = UserDefaults.standard.dictionary(forKey: "originalAllowedNetworks") as? [String: [String]]
            if stored == nil || stored?.isEmpty == true {
                return
            }
        }
        let records = devices.map {
            DeviceConfigurationRecord(
                deviceID: $0.deviceID,
                name: $0.name,
                addresses: $0.addresses ?? [],
                allowedNetworks: $0.allowedNetworks ?? [],
                autoAcceptFolders: false,
                introducer: false,
                untrusted: $0.isUntrusted
            )
        }
        try await applyLANRestriction(configurations: records)
    }

    func applyLANRestriction(configurations: [DeviceConfigurationRecord]) async throws {
        await networkGate.acquire()
        defer { networkGate.release() }
        let enabled = UserDefaults.standard.object(forKey: "lanOnly") as? Bool ?? false
        try await applyLANRestrictionCore(enabled, configurations: configurations)
    }

    func applyLANRestrictionCore(_ enabled: Bool, configurations: [DeviceConfigurationRecord]? = nil) async throws {
        let records: [DeviceConfigurationRecord]
        if let configurations {
            records = configurations
        } else {
            records = try await api.deviceConfigurations()
        }
        var originalNetworks = UserDefaults.standard.dictionary(forKey: "originalAllowedNetworks") as? [String: [String]] ?? [:]
        let persisted = originalNetworks
        var networksDirty = false
        let deviceIDs = Set(records.map { Self.canonicalDeviceID($0.deviceID) })
        for configuration in records {
            let deviceID = configuration.deviceID
            let key = Self.canonicalDeviceID(deviceID)
            let configuredNetworks = configuration.allowedNetworks
            if enabled {
                if originalNetworks[key] == nil {
                    originalNetworks[key] = configuredNetworks
                    networksDirty = true
                }
                let intended = originalNetworks[key] ?? configuredNetworks
                let restricted = try intersectNetworksForLANOnly(intended)
                if configuredNetworks != restricted {
                    try await api.setAllowedNetworks(restricted, deviceID: deviceID)
                }
            } else if let previousNetworks = originalNetworks.removeValue(forKey: key),
                      configuredNetworks != previousNetworks {
                networksDirty = true
                try await api.setAllowedNetworks(previousNetworks, deviceID: deviceID)
            }
        }
        let filtered = originalNetworks.filter { deviceIDs.contains($0.key) }
        if filtered.count != originalNetworks.count {
            originalNetworks = filtered
            networksDirty = true
        }
        if networksDirty || persisted != originalNetworks {
            UserDefaults.standard.set(originalNetworks, forKey: "originalAllowedNetworks")
        }
    }

    func setOriginalAllowedNetworks(_ networks: [String], deviceID: String) {
        var originalNetworks = UserDefaults.standard.dictionary(forKey: "originalAllowedNetworks") as? [String: [String]] ?? [:]
        originalNetworks[Self.canonicalDeviceID(deviceID)] = networks
        UserDefaults.standard.set(originalNetworks, forKey: "originalAllowedNetworks")
    }

    func originalAllowedNetworks(deviceID: String) -> [String]? {
        let originalNetworks = UserDefaults.standard.dictionary(forKey: "originalAllowedNetworks") as? [String: [String]] ?? [:]
        return originalNetworks[Self.canonicalDeviceID(deviceID)]
    }

    private func savePolicyPausedFolders() {
        let sorted = policyPausedFolders.sorted()
        if (UserDefaults.standard.stringArray(forKey: "policyPausedFolders") ?? []) != sorted {
            UserDefaults.standard.set(sorted, forKey: "policyPausedFolders")
        }
    }

    private func resolveAndActivateBookmarks(for targetIDs: Set<String>?) async -> (newlyActivated: Set<String>, storedSnapshot: [String: Data]) {
        let storedBookmarks = UserDefaults.standard.dictionary(forKey: "folderBookmarks") as? [String: Data] ?? [:]
        let pendingInputs = storedBookmarks.filter { key, _ in
            (targetIDs?.contains(key) ?? true) && activeScopes[key] == nil
        }
        guard !pendingInputs.isEmpty else { return ([], storedBookmarks) }
        let resolution: (resolved: [String: URL], staleIDs: Set<String>) = await Task.detached {
            var urls: [String: URL] = [:]
            var staleIDs = Set<String>()
            for (folderID, bookmark) in pendingInputs {
                var stale = false
                guard let url = try? URL(resolvingBookmarkData: bookmark, options: [], relativeTo: nil, bookmarkDataIsStale: &stale) else { continue }
                urls[folderID] = url
                if stale { staleIDs.insert(folderID) }
            }
            return (urls, staleIDs)
        }.value
        var staleURLs: [String: URL] = [:]
        var newlyActivated = Set<String>()
        for (folderID, url) in resolution.resolved where activeScopes[folderID] == nil {
            if url.startAccessingSecurityScopedResource() {
                activeScopes[folderID] = url
                foldersNeedingReauthorization.remove(folderID)
                newlyActivated.insert(folderID)
                if resolution.staleIDs.contains(folderID) {
                    staleURLs[folderID] = url
                }
            }
        }
        if !staleURLs.isEmpty {
            let refreshed = await Task.detached { () -> [String: Data] in
                var dataByID: [String: Data] = [:]
                for (folderID, url) in staleURLs {
                    if let data = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) {
                        dataByID[folderID] = data
                    }
                }
                return dataByID
            }.value
            var latest = UserDefaults.standard.dictionary(forKey: "folderBookmarks") as? [String: Data] ?? [:]
            var dirty = false
            for (folderID, data) in refreshed where latest[folderID] == storedBookmarks[folderID] {
                latest[folderID] = data
                dirty = true
            }
            if dirty {
                UserDefaults.standard.set(latest, forKey: "folderBookmarks")
            }
        }
        return (newlyActivated, storedBookmarks)
    }

    private func preactivateStoredBookmarks() async {
        _ = await resolveAndActivateBookmarks(for: nil)
    }

    private func restoreBookmarksIfNeeded(for configuredFolders: [SyncthingFolder]) async -> Bool {
        guard !bookmarksRestored else { return false }
        bookmarksRestored = true
        let folderIDs = Set(configuredFolders.map(\.id))
        for removedID in Set(activeScopes.keys).subtracting(folderIDs) {
            activeScopes.removeValue(forKey: removedID)?.stopAccessingSecurityScopedResource()
        }
        let (newlyActivated, storedBookmarks) = await resolveAndActivateBookmarks(for: folderIDs)
        var updatedPath = false
        for (folderID, _) in storedBookmarks where folderIDs.contains(folderID) {
            guard let url = activeScopes[folderID] else {
                foldersNeedingReauthorization.insert(folderID)
                continue
            }
            if let folder = configuredFolders.first(where: { $0.id == folderID }), folder.path != url.path {
                do {
                    try await api.updateFolderPath(folderID, path: url.path)
                    updatedPath = true
                } catch {
                    foldersNeedingReauthorization.insert(folderID)
                }
            }
        }
        var latestBookmarks = UserDefaults.standard.dictionary(forKey: "folderBookmarks") as? [String: Data] ?? [:]
        var pruned = false
        for removedID in Set(storedBookmarks.keys).subtracting(folderIDs) where latestBookmarks[removedID] == storedBookmarks[removedID] {
            latestBookmarks.removeValue(forKey: removedID)
            pruned = true
        }
        if pruned {
            UserDefaults.standard.set(latestBookmarks, forKey: "folderBookmarks")
        }
        for folderID in newlyActivated {
            try? await api.scan(folderID)
        }
        return updatedPath
    }

    private func reconcileAppDocumentsFolderPaths(for configuredFolders: [SyncthingFolder]) async throws -> Bool {
        let documentsDirectory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .standardizedFileURL
        let bookmarks = UserDefaults.standard.dictionary(forKey: "folderBookmarks") as? [String: Data] ?? [:]
        let bookmarkedFolderIDs = Set(bookmarks.keys)
        var updatedPath = false
        for folder in configuredFolders where !bookmarkedFolderIDs.contains(folder.id) {
            guard let path = rebasedAppDocumentsPath(folder.path, to: documentsDirectory), path != folder.path else {
                continue
            }
            try await Task.detached {
                try FileManager.default.createDirectory(
                    at: URL(fileURLWithPath: path, isDirectory: true),
                    withIntermediateDirectories: true
                )
            }.value
            try await api.updateFolderPath(folder.id, path: path)
            updatedPath = true
        }
        return updatedPath
    }

    private func rebasedAppDocumentsPath(_ path: String, to documentsDirectory: URL) -> String? {
        guard let containerRange = path.range(of: "/Containers/Data/Application/"),
              let documentsRange = path.range(of: "/Documents/", range: containerRange.upperBound..<path.endIndex) else {
            return nil
        }
        let containerID = String(path[containerRange.upperBound..<documentsRange.lowerBound])
        guard UUID(uuidString: containerID) != nil else { return nil }
        let relativePath = String(path[documentsRange.upperBound...])
        let components = relativePath.split(separator: "/")
        guard relativePath == "RooSync" || relativePath.hasPrefix("RooSync/") || relativePath.hasPrefix("Vaults/"),
              !components.contains("..") else {
            return nil
        }
        let documentsPath = documentsDirectory.standardizedFileURL.path
        let rebasedPath = URL(
            fileURLWithPath: (documentsPath as NSString).appendingPathComponent(relativePath),
            isDirectory: true
        ).standardizedFileURL.path
        guard rebasedPath.hasPrefix(documentsPath + "/") else { return nil }
        return rebasedPath
    }

    private func addDocumentsFolder(id: String, name: String) async throws {
        let folderID = try normalizedFolderID(id)
        let label = try normalizedFolderName(name)
        try await ensureFolderIDAvailable(folderID)
        let path = try await Task.detached { () throws -> URL in
            let fileManager = FileManager.default
            let vaults = fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Vaults", isDirectory: true).standardizedFileURL
            try fileManager.createDirectory(at: vaults, withIntermediateDirectories: true)
            let idSuffix = folderID.unicodeScalars
                .filter { CharacterSet.alphanumerics.contains($0) }
                .map { String($0) }
                .joined()
            var mutableComponent = label
            var path = vaults.appendingPathComponent(mutableComponent, isDirectory: true)
            if fileManager.fileExists(atPath: path.path) {
                mutableComponent += " (\(idSuffix.prefix(8).isEmpty ? "folder" : String(idSuffix.prefix(8))))"
                path = vaults.appendingPathComponent(mutableComponent, isDirectory: true)
                var collision = 2
                while fileManager.fileExists(atPath: path.path) {
                    path = vaults.appendingPathComponent("\(mutableComponent) \(collision)", isDirectory: true)
                    collision += 1
                }
            }
            let resolvedVaults = vaults.resolvingSymlinksInPath().standardizedFileURL.path
            let resolvedPath = path.resolvingSymlinksInPath().standardizedFileURL.path
            guard resolvedPath.hasPrefix(resolvedVaults + "/") else {
                throw SyncStoreError.invalidFolderName
            }
            try fileManager.createDirectory(at: path, withIntermediateDirectories: false)
            return path
        }.value
        do {
            try await api.addFolder(id: folderID, name: label, path: path.path)
            await refresh()
        } catch {
            _ = Darwin.rmdir(path.path)
            throw error
        }
    }

    private func ensureFolderIDAvailable(_ folderID: String) async throws {
        try await ensureCoreRunning()
        let existingFolders = try await loadConfiguredFolders()
        guard !existingFolders.contains(where: { folderIDsMatchExactly($0.id, folderID) }) else {
            throw SyncStoreError.folderAlreadyExists
        }
        guard !existingFolders.contains(where: { $0.id == folderID }) else {
            throw SyncStoreError.canonicalFolderIDCollision
        }
    }

    private func loadConfiguredFolders(expectedEpoch: Int? = nil) async throws -> [SyncthingFolder] {
        let loadedFolders = try await api.folders()
        if let expectedEpoch, Task.isCancelled || refreshEpoch != expectedEpoch || (isBackgrounded && activeBackgroundSyncCount == 0) {
            throw CancellationError()
        }
        guard !hasCanonicalFolderIDCollision(loadedFolders.map(\.id)) else {
            folders = []
            statuses = [:]
            pendingFolders = []
            foldersLoaded = false
            let error = SyncStoreError.canonicalFolderIDCollision
            throw error
        }
        return loadedFolders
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

    private func folderIDsMatchExactly(_ lhs: String, _ rhs: String) -> Bool {
        lhs.utf8.elementsEqual(rhs.utf8)
    }

    private func normalizedFolderID(_ value: String) throws -> String {
        let id = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty, !id.contains("/"), !id.contains("\\"),
              !id.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw SyncStoreError.invalidFolderID
        }
        return id
    }

    private func normalizedFolderName(_ value: String) throws -> String {
        let name = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains("\\"),
              !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw SyncStoreError.invalidFolderName
        }
        return name
    }

    private func normalizeDeviceID(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if let components = URLComponents(string: trimmed),
           let id = components.queryItems?.first(where: { $0.name == "id" })?.value {
            return id
        }
        return trimmed
    }

    func isLocalDeviceID(_ candidate: String) -> Bool {
        guard !deviceID.isEmpty else { return false }
        return Self.canonicalDeviceID(normalizeDeviceID(candidate)) == Self.canonicalDeviceID(deviceID)
    }

    func existingDeviceConfigurations() async throws -> [DeviceConfigurationRecord] {
        try await ensureCoreRunning()
        return try await api.deviceConfigurations()
    }

    nonisolated private static let base32Alphabet: [UInt8] = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567".utf8)
    nonisolated private static let base32Index: [Int8] = {
        var table = [Int8](repeating: -1, count: 128)
        for (idx, b) in Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567".utf8).enumerated() {
            table[Int(b)] = Int8(idx)
        }
        return table
    }()

    nonisolated static func canonicalDeviceID(_ value: String) -> String {
        let alphabet = base32Alphabet
        let lookup = base32Index
        @inline(__always) func alphabetIndex(of byte: UInt8) -> Int? {
            guard byte < 128 else { return nil }
            let idx = lookup[Int(byte)]
            return idx >= 0 ? Int(idx) : nil
        }
        func luhn32(_ input: UnsafeBufferPointer<UInt8>, offset: Int, count: Int) -> UInt8? {
            var factor = 1
            var sum = 0
            for i in 0..<count {
                guard let codepoint = alphabetIndex(of: input[offset + i]) else { return nil }
                var addend = factor * codepoint
                factor = factor == 2 ? 1 : 2
                addend = (addend >> 5) + (addend & 31)
                sum += addend
            }
            let check = (32 - (sum & 31)) & 31
            return alphabet[check]
        }

        var cleaned: [UInt8] = []
        cleaned.reserveCapacity(56)
        for rawByte in value.utf8 {
            let byte = (rawByte >= 0x61 && rawByte <= 0x7A) ? rawByte - 32 : rawByte
            switch byte {
            case 0x30: cleaned.append(0x4F)
            case 0x31: cleaned.append(0x49)
            case 0x38: cleaned.append(0x42)
            case 0x2D, 0x20, 0x3D, 0x09, 0x0A, 0x0D: continue
            default: cleaned.append(byte)
            }
        }

        var base52: [UInt8] = []
        base52.reserveCapacity(52)
        if cleaned.count == 56 {
            let valid = cleaned.withUnsafeBufferPointer { buf -> Bool in
                for group in stride(from: 0, to: 56, by: 14) {
                    guard let expected = luhn32(buf, offset: group, count: 13), expected == buf[group + 13] else {
                        return false
                    }
                    base52.append(contentsOf: buf[group..<(group + 13)])
                }
                return true
            }
            guard valid else { return "\u{0}invalid:\(value)" }
        } else if cleaned.count == 52 {
            base52 = cleaned
        } else {
            return "\u{0}invalid:\(value)"
        }

        var bytes = [UInt8](repeating: 0, count: 32)
        var bitPosition = 0
        for byte in base52 {
            guard let value5 = alphabetIndex(of: byte) else {
                return "\u{0}invalid:\(value)"
            }
            for bit in stride(from: 4, through: 0, by: -1) {
                let absoluteBit = bitPosition + (4 - bit)
                if absoluteBit < 256, (value5 & (1 << bit)) != 0 {
                    bytes[absoluteBit >> 3] |= UInt8(1 << (7 - (absoluteBit & 7)))
                }
            }
            bitPosition += 5
        }
        guard bytes.contains(where: { $0 != 0 }) else {
            return "\u{0}invalid:\(value)"
        }

        var encoded = [UInt8](repeating: 0, count: 52)
        var bitIndex = 0
        for i in 0..<52 {
            var value5 = 0
            for offset in 0..<5 {
                let absoluteBit = bitIndex + offset
                value5 <<= 1
                if absoluteBit < 256, (bytes[absoluteBit >> 3] & UInt8(1 << (7 - (absoluteBit & 7)))) != 0 {
                    value5 |= 1
                }
            }
            encoded[i] = alphabet[value5]
            bitIndex += 5
        }

        var out: [UInt8] = []
        out.reserveCapacity(63)
        encoded.withUnsafeBufferPointer { buf in
            var emitted = 0
            for group in stride(from: 0, to: 52, by: 13) {
                for j in 0..<13 {
                    if emitted > 0 && emitted % 7 == 0 { out.append(0x2D) }
                    out.append(buf[group + j])
                    emitted += 1
                }
                if let check = luhn32(buf, offset: group, count: 13) {
                    if emitted > 0 && emitted % 7 == 0 { out.append(0x2D) }
                    out.append(check)
                    emitted += 1
                }
            }
        }
        return String(decoding: out, as: UTF8.self)
    }
}

private struct TransferFetchOutcome: Sendable {
    let folderID: String
    let generation: Int
    let snapshot: TransferSnapshot?
    let statusAfter: FolderStatus?
    let error: String?
}

struct ConflictNameDetails: Equatable, Sendable {
    let originalName: String
    let extensionSuffix: String
    let modifierID: String?
}

func parseConflictNameDetails(_ name: String) -> ConflictNameDetails? {
    guard !name.hasPrefix(".syncthing."), !name.hasPrefix("~syncthing~"),
          !name.utf8.contains(47), !name.utf8.contains(92),
          !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
          let marker = name.range(of: ".sync-conflict-", options: [.backwards, .literal]) else { return nil }
    let suffix = name[marker.upperBound...]
    let extensionStart = suffix.utf8.firstIndex(of: 0x2E)
    let metadata = extensionStart.map { suffix[..<$0] } ?? suffix
    let metaBytes = Array(metadata.utf8)
    guard metaBytes.count >= 15, metaBytes[8] == 0x2D else { return nil }
    for i in 0..<8 where metaBytes[i] < 0x30 || metaBytes[i] > 0x39 { return nil }
    for i in 9..<15 where metaBytes[i] < 0x30 || metaBytes[i] > 0x39 { return nil }
    let modifier: String?
    if metaBytes.count == 15 {
        modifier = nil
    } else if metaBytes.count > 16 && metaBytes[15] == 0x2D && !metaBytes[16...].contains(0x0A) && !metaBytes[16...].contains(0x0D) {
        let hasDigest = metaBytes.count == 40 && metaBytes[23] == 0x2D && metaBytes[24...].allSatisfy {
            (48...57).contains($0) || (97...102).contains($0)
        }
        modifier = String(decoding: metaBytes[16..<(hasDigest ? 23 : metaBytes.count)], as: UTF8.self)
    } else {
        return nil
    }
    let fileExtension = extensionStart.map { String(suffix[$0...]) } ?? ""
    let originalName = String(name[..<marker.lowerBound])
    let internalNames: Set<String> = [".stfolder", ".stversions", ".stignore"]
    if originalName.isEmpty && fileExtension == ".syncthing" {
        return ConflictNameDetails(originalName: fileExtension, extensionSuffix: "", modifierID: modifier)
    }
    let leaf = originalName + fileExtension
    guard !originalName.isEmpty, originalName != ".", originalName != "..",
          !internalNames.contains(leaf.lowercased()), !leaf.hasPrefix(".syncthing."), !leaf.hasPrefix("~syncthing~") else { return nil }
    return ConflictNameDetails(originalName: originalName, extensionSuffix: fileExtension, modifierID: modifier)
}

struct ConflictFile: Identifiable, Equatable, Sendable {
    let url: URL
    let originalName: String
    let extensionSuffix: String
    let modifierID: String?
    let originalURL: URL
    let originalExists: Bool
    let conflictSize: Int64
    let originalSize: Int64
    let conflictModifiedAt: Date?
    let originalModifiedAt: Date?
    let conflictSignature: String?
    let originalSignature: String?

    var id: String { url.path }
    var originalFileName: String { originalName + extensionSuffix }

    init(url: URL, includeDigests: Bool = false) {
        self.url = url
        let details = parseConflictNameDetails(url.lastPathComponent)
        originalName = details?.originalName ?? url.lastPathComponent
        extensionSuffix = details?.extensionSuffix ?? ""
        modifierID = details?.modifierID
        originalURL = url.deletingLastPathComponent().appendingPathComponent(originalName + extensionSuffix)
        let conflictValues = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        conflictSize = Int64(conflictValues?.fileSize ?? 0)
        conflictModifiedAt = conflictValues?.contentModificationDate
        conflictSignature = includeDigests ? Self.digest(url) : nil
        if FileManager.default.fileExists(atPath: originalURL.path) {
            let originalValues = try? originalURL.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey, .isSymbolicLinkKey])
            originalExists = originalValues?.isRegularFile == true && originalValues?.isSymbolicLink != true
            originalSize = Int64(originalValues?.fileSize ?? 0)
            originalModifiedAt = originalValues?.contentModificationDate
            originalSignature = includeDigests && originalExists ? Self.digest(originalURL) : nil
        } else {
            originalExists = false
            originalSize = 0
            originalModifiedAt = nil
            originalSignature = nil
        }
    }

    func previewText(original: Bool) -> String? {
        let source = original ? originalURL : url
        guard let values = try? source.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              values.isRegularFile == true, values.isSymbolicLink != true,
              let handle = try? FileHandle(forReadingFrom: source) else { return nil }
        defer { try? handle.close() }
        let data = handle.readData(ofLength: 16 * 1024)
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func digest(_ url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        while autoreleasepool(invoking: {
            let data = handle.readData(ofLength: 1024 * 1024)
            hasher.update(data: data)
            return !data.isEmpty
        }) {}
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

private enum TransferSnapshotCache {
    private static let persistQueue = DispatchQueue(label: "com.rooindustries.roosync.snapshot-cache", qos: .utility)

    private static func key(for profile: String) -> String {
        let safe = String(profile.map { $0.isLetter || $0.isNumber ? $0 : "-" })
        return "transferSnapshots.\(safe)"
    }

    static func load(profile: String) -> [String: TransferSnapshot] {
        guard let data = UserDefaults.standard.data(forKey: key(for: profile)) else { return [:] }
        return (try? JSONDecoder().decode([String: TransferSnapshot].self, from: data)) ?? [:]
    }

    static func save(_ snapshots: [String: TransferSnapshot], profile: String) {
        let storageKey = key(for: profile)
        persistQueue.async {
            guard let data = try? JSONEncoder().encode(snapshots) else { return }
            UserDefaults.standard.set(data, forKey: storageKey)
        }
    }
}

private enum GoCoreBridge {
    static func start(
        apiAddress: String,
        configDirectory: URL,
        dataDirectory: URL,
        defaultFolder: URL,
        apiKey: String
    ) throws -> String {
        var error: NSError?
        let started = RoosyncmobileStartCore(
            configDirectory.path,
            dataDirectory.path,
            defaultFolder.path,
            apiAddress,
            apiKey,
            &error
        )
        guard started else {
            throw error ?? SyncStoreError.coreStartFailed
        }
        return RoosyncmobileActiveAPIAddress()
    }

    static func stop() throws {
        var error: NSError?
        let stopped = RoosyncmobileStopCore(&error)
        guard stopped else {
            throw error ?? SyncStoreError.coreStartFailed
        }
    }
}

private enum APIKeyStore {
    static func loadOrCreate() -> String {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.rooindustries.roosync",
            kSecAttrAccount as String: "apiKey",
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: CFTypeRef?
        if SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
           let data = result as? Data,
           let key = String(data: data, encoding: .utf8) {
            return key
        }

        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let key = status == errSecSuccess
            ? bytes.map { String(format: "%02x", $0) }.joined()
            : UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let item: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.rooindustries.roosync",
            kSecAttrAccount as String: "apiKey",
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecValueData as String: Data(key.utf8)
        ]
        SecItemAdd(item as CFDictionary, nil)
        return key
    }
}

private enum SyncStoreError: LocalizedError {
    case coreStartFailed
    case coreStoppedForE2E
    case coreUnavailableInBackground
    case localDeviceCannotBeShared
    case localDeviceCannotBeAdded
    case canonicalFolderIDCollision
    case folderAccessDenied
    case invalidFolderID
    case invalidFolderName
    case invalidConflictName
    case folderAlreadyExists
    case deviceAlreadyExists
    case sharingUpdateFailed
    case invalidDeviceID
    case staleTransferState
    case conflictChanged
    case conflictRescan(String)
    case offerChanged

    var errorDescription: String? {
        switch self {
        case .coreStartFailed: "The Syncthing core could not be started."
        case .coreStoppedForE2E: "The embedded core is stopped."
        case .coreUnavailableInBackground: "The embedded core is unavailable in the background."
        case .localDeviceCannotBeShared: "The local RooSync device cannot be selected as a remote peer."
        case .localDeviceCannotBeAdded: "This is this device’s own ID; it cannot be added as a peer."
        case .canonicalFolderIDCollision: "A folder ID differs only by Unicode normalization; RooSync stopped to avoid sharing the wrong folder."
        case .folderAccessDenied: "RooSync could not access the selected folder."
        case .invalidFolderID: "Enter a valid folder ID without path separators."
        case .invalidFolderName: "Choose a folder name without path separators."
        case .invalidConflictName: "The conflict file name is not a valid Syncthing conflict copy."
        case .folderAlreadyExists: "A folder with this Syncthing ID already exists."
        case .deviceAlreadyExists: "This device is already added."
        case .sharingUpdateFailed: "The sharing change could not be applied."
        case .invalidDeviceID: "This is not a valid Syncthing device ID."
        case .staleTransferState: "Transfer state is stale. Wait for a fresh update before changing priority."
        case .conflictChanged: "One of these versions changed after the preview. RooSync did not replace it."
        case .conflictRescan(let reason): "Conflict resolved. Rescan the folder: \(reason)"
        case .offerChanged: "This folder offer changed. Review the pending shares again."
        }
    }
}
