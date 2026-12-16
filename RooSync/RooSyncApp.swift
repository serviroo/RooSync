import BackgroundTasks
import Foundation
import SwiftUI

@main
struct RooSyncApp: App {
    @UIApplicationDelegateAdaptor(RooSyncAppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}

enum LifecycleLog {
    private static let queue = DispatchQueue(label: "com.rooindustries.roosync.lifecycle-log")
    private static let maximumBytes = 64 * 1024
    private static let launchedKey = "lifecyclePreviouslyLaunched"
    private static let cleanShutdownKey = "lifecycleCleanShutdown"
    nonisolated(unsafe) private static let timestampFormatter = ISO8601DateFormatter()
    nonisolated(unsafe) private static var cachedURL: URL?

    static func noteLaunch() {
        let defaults = UserDefaults.standard
        let launchedBefore = defaults.bool(forKey: launchedKey)
        let cleanShutdown = defaults.bool(forKey: cleanShutdownKey)
        write("App launch")
        if launchedBefore && !cleanShutdown {
            write("Previous session ended unexpectedly (possible iOS Jetsam or system termination)")
        }
        defaults.set(true, forKey: launchedKey)
        defaults.set(false, forKey: cleanShutdownKey)
    }

    static func markCleanShutdown() {
        UserDefaults.standard.set(true, forKey: cleanShutdownKey)
    }

    static func markSessionActive() {
        UserDefaults.standard.set(false, forKey: cleanShutdownKey)
    }

    static func write(_ message: String) {
        let now = Date()
        queue.async {
            let timestamp = timestampFormatter.string(from: now)
            let data = Data("\(timestamp) \(message)\n".utf8)
            append(data)
        }
    }

    static func contents() -> String {
        queue.sync {
            guard let url = preparedFileURL(),
                  let data = try? Data(contentsOf: url) else { return "" }
            return String(decoding: data, as: UTF8.self)
        }
    }

    private static func append(_ data: Data) {
        guard let url = preparedFileURL() else { return }
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            if let size = try? handle.seekToEnd(), size + UInt64(data.count) <= UInt64(maximumBytes) {
                try? handle.write(contentsOf: data)
                return
            }
        }
        let existing = (try? Data(contentsOf: url)) ?? Data()
        var bytes = [UInt8](existing) + [UInt8](data)
        if bytes.count > maximumBytes {
            bytes = Array(bytes.suffix(maximumBytes))
        }
        if let newline = bytes.firstIndex(of: 0x0A), newline + 1 < bytes.count {
            bytes = Array(bytes[(newline + 1)...])
        }
        try? Data(bytes).write(to: url, options: .atomic)
        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: url.path
        )
    }

    private static func preparedFileURL() -> URL? {
        if let cachedURL, FileManager.default.fileExists(atPath: cachedURL.path) {
            return cachedURL
        }
        let fileManager = FileManager.default
        guard let applicationSupport = fileManager.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first else {
            return nil
        }
        let root = applicationSupport.appendingPathComponent("RooSync", isDirectory: true)
        let file = root.appendingPathComponent("lifecycle.log")
        do {
            try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
            try? fileManager.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                ofItemAtPath: root.path
            )
            if !fileManager.fileExists(atPath: file.path) {
                _ = fileManager.createFile(atPath: file.path, contents: nil)
            }
            try? fileManager.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                ofItemAtPath: file.path
            )
            cachedURL = file
            return file
        } catch {
            return nil
        }
    }
}

private final class BackgroundTaskCompletion: @unchecked Sendable {
    private let lock = NSLock()
    private let task: BGTask
    private var finished = false
    private var expired = false
    private var work: Task<Void, Never>?

    init(task: BGTask) {
        self.task = task
    }

    func setWork(_ value: Task<Void, Never>) {
        lock.lock()
        work = value
        lock.unlock()
    }

    func markExpired() {
        lock.lock()
        expired = true
        let current = work
        lock.unlock()
        current?.cancel()
    }

    func finishAfterExpiration() {
        lock.lock()
        let current = work
        lock.unlock()
        guard let current else {
            finish(success: false)
            return
        }
        let timeout = Task {
            try? await Task.sleep(for: .seconds(3))
            self.finish(success: false)
        }
        Task {
            await current.value
            timeout.cancel()
            self.finish(success: false)
        }
    }

    func finish(success: Bool) {
        lock.lock()
        if finished {
            lock.unlock()
            return
        }
        finished = true
        work = nil
        let completedSuccessfully = expired ? false : success
        lock.unlock()
        task.setTaskCompleted(success: completedSuccessfully)
    }
}

private let rooSyncRefreshIdentifier = "com.rooindustries.roosync.refresh"
private let rooSyncProcessingIdentifier = "com.rooindustries.roosync.processing"

@MainActor
final class RooSyncAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        LifecycleLog.noteLaunch()
        Self.registerBackgroundTasks()
        Self.observeMemoryWarnings()
        Self.scheduleRefresh()
        Self.scheduleProcessing()
        return true
    }

    func applicationDidEnterBackground(_ application: UIApplication) {
        Self.scheduleRefresh()
        Self.scheduleProcessing()
        SyncStore.shared.enterBackgroundWithAssertion()
    }

    func applicationWillEnterForeground(_ application: UIApplication) {
        SyncStore.shared.enterForeground()
    }

    nonisolated private static func registerBackgroundTasks() {
        registerBackgroundTask(identifier: rooSyncRefreshIdentifier)
        registerBackgroundTask(identifier: rooSyncProcessingIdentifier)
    }

    nonisolated private static func registerBackgroundTask(identifier: String) {
        BGTaskScheduler.shared.register(
            forTaskWithIdentifier: identifier,
            using: .main,
            launchHandler: backgroundTaskTrampoline
        )
    }

    nonisolated private static func observeMemoryWarnings() {
        NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in
                SyncStore.shared.handleMemoryWarning()
            }
        }
    }

    nonisolated private static func backgroundTaskTrampoline(_ task: BGTask) {
        LifecycleLog.markSessionActive()
        LifecycleLog.write("Background task started")
        let completion = BackgroundTaskCompletion(task: task)
        let work = Task { @MainActor in
            let completed = await SyncStore.shared.runBackgroundSync(window: .seconds(15))
            LifecycleLog.write("Background task finished success=\(completed)")
            completion.finish(success: completed)
            scheduleRefresh()
            scheduleProcessing()
        }
        completion.setWork(work)
        task.expirationHandler = {
            LifecycleLog.write("Background task expired")
            completion.markExpired()
            scheduleRefresh()
            scheduleProcessing()
            completion.finishAfterExpiration()
        }
    }

    nonisolated private static func scheduleRefresh() {
        let request = BGAppRefreshTaskRequest(identifier: rooSyncRefreshIdentifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        try? BGTaskScheduler.shared.submit(request)
    }

    nonisolated private static func scheduleProcessing() {
        let request = BGProcessingTaskRequest(identifier: rooSyncProcessingIdentifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 6 * 60 * 60)
        request.requiresNetworkConnectivity = true
        request.requiresExternalPower = true
        try? BGTaskScheduler.shared.submit(request)
    }
}
