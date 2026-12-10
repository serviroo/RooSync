import SwiftUI
import RooSyncCore
import UniformTypeIdentifiers
import VisionKit
import CoreImage
import UIKit


@MainActor
enum HumanStatus {
    private static let relativeFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return formatter
    }()

    static func formatRate(_ bytesPerSecond: Double) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytesPerSecond), countStyle: .file) + "/s"
    }

    static func folderDetail(folder: SyncthingFolder, status: FolderStatus?, devices: [SyncthingDevice], connected: Set<String>, pauseReason: String?, now: Date = Date()) -> String? {
        if let status, status.isSyncing {
            if status.state == "scanning" { return "Checking for changes" }
            if status.needFiles > 0 {
                return status.needFiles == 1 ? "1 file left" : "\(status.needFiles) files left"
            }
        }
        if let status, status.pullErrors > 0 {
            return status.pullErrors == 1 ? "Couldn't sync 1 file" : "Couldn't sync \(status.pullErrors) files"
        }
        if folder.paused, let pauseReason { return pauseReason }
        if let status, status.state == "idle" {
            let remoteIDs = Set(devices.map { $0.deviceID.uppercased() })
            let shared = folder.devices.map { $0.deviceID.uppercased() }.filter { remoteIDs.contains($0) }
            if !shared.isEmpty && shared.allSatisfy({ !connected.contains($0) }) {
                if shared.count == 1, let device = devices.first(where: { $0.deviceID.uppercased() == shared[0] }) {
                    return "Waiting for \(device.displayName) to come online"
                }
                return "Waiting for \(shared.count) devices to come online"
            }
            if let changed = status.stateChanged {
                if now.timeIntervalSince(changed) < 60 { return "Synced just now" }
                return "Synced \(relativeFormatter.localizedString(for: changed, relativeTo: now))"
            }
        }
        return nil
    }

    static func devicePresence(deviceID: String, connected: Set<String>, lastSeen: [String: Date], connectionTypes: [String: String] = [:], now: Date = Date()) -> String {
        let key = deviceID.uppercased()
        if connected.contains(key) {
            guard let type = connectionTypes[key] ?? connectionTypes.first(where: { $0.key.uppercased() == key })?.value else {
                return "Connected"
            }
            if type.contains("relay") { return "Connected · Relay" }
            if type.contains("tcp") || type.contains("quic") { return "Connected · Direct" }
            return "Connected"
        }
        if let seen = lastSeen[key] ?? lastSeen[deviceID] {
            return "Last seen \(relativeFormatter.localizedString(for: seen, relativeTo: now))"
        }
        if let entry = lastSeen.first(where: { $0.key.uppercased() == key }) {
            return "Last seen \(relativeFormatter.localizedString(for: entry.value, relativeTo: now))"
        }
        return "Never connected"
    }
}

struct ContentView: View {
    @Environment(\.scenePhase) private var scenePhase
    private var store: SyncStore { SyncStore.shared }
    @State private var incomingInvite: PairingInvite?

    var body: some View {
        TabView {
            FolderListView()
                .tabItem { Label("Folders", systemImage: "folder") }
            NetworkSettingsView()
                .tabItem { Label("Settings", systemImage: "slider.horizontal.3") }
        }
        .tint(.indigo)
        .safeAreaInset(edge: .top, spacing: 0) {
            if let warning = store.passiveRefreshWarning {
                Text(warning)
                    .font(.callout)
                    .foregroundStyle(.primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal)
                    .padding(.vertical, 8)
                    .background(.thinMaterial)
                    .accessibilityIdentifier("passive-refresh-warning")
            }
        }
        .task { store.start() }
        .onOpenURL { url in
            do {
                incomingInvite = try PairingInvite.parse(url.absoluteString)
            } catch {
                store.report(error)
            }
        }
        .sheet(item: $incomingInvite) { invite in
            PairingConnectView(invite: invite)
        }
        .onAppear { store.updateSceneActivity(scenePhase == .active) }
        .onChange(of: scenePhase) { _, phase in
            store.updateSceneActivity(phase == .active)
        }
        .alert("RooSync", isPresented: Binding(
            get: { store.errorMessage != nil },
            set: { if !$0 { store.clearError() } }
        )) {
            Button("OK", role: .cancel) { store.clearError() }
        } message: {
            Text(store.errorMessage ?? "")
        }
    }
}

private struct FolderSelection: Hashable {
    let folderID: String
}

struct FolderTarget: Identifiable {
    let deviceID: String
    let name: String
    var id: String { deviceID + "\u{1F}" + name }
}

private struct FolderListView: View {
    private var store: SyncStore { SyncStore.shared }
    @State private var showingAddDevice = false
    @State private var showingAddFolder = false
    @State private var selectedFolder: FolderSelection?
    @State private var reviewInvite: PairingInvite?
    @State private var pendingReview: PendingDevice?
    @State private var folderTarget: FolderTarget?
    @State private var renamingDevice: SyncthingDevice?
    @State private var renameDraft = ""

    var body: some View {
        NavigationSplitView {
            List(selection: $selectedFolder) {
                Section("This device") {
                    DeviceIdentityView(deviceID: store.deviceID)
                }
                if store.pendingFolderWarning != nil || !store.pendingDevices.isEmpty || !store.pendingFolders.isEmpty {
                    Section("Pending shares") {
                        if let warning = store.pendingFolderWarning {
                            Text(warning)
                                .font(.footnote)
                                .foregroundStyle(.orange)
                                .accessibilityIdentifier("pending-folder-warning")
                        }
                        ForEach(store.pendingDevices) { device in
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(device.displayName)
                                    Text(device.id)
                                        .font(.caption.monospaced())
                                        .textSelection(.enabled)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                Spacer()
                                Button("Accept") {
                                    let canonical = SyncStore.canonicalDeviceID(device.id)
                                    let host = RoosyncmobilePairingRequestHost(device.address)
                                    let cached = store.connectableDevices.first(where: { $0.id == canonical })?.invite
                                    if !host.isEmpty {
                                        if let invite = cached, invite.endpointHost == host {
                                            reviewInvite = invite
                                        } else {
                                            pendingReview = device
                                        }
                                    } else if let invite = cached {
                                        reviewInvite = invite
                                    } else {
                                        Task {
                                            do {
                                                try await store.addDevice(id: device.id, name: device.name)
                                                folderTarget = FolderTarget(deviceID: device.id, name: device.displayName)
                                            } catch {
                                                store.report(error)
                                            }
                                        }
                                    }
                                }
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.small)
                                    .accessibilityIdentifier("accept-device-\(device.id)")
                            }
                            .swipeActions {
                                Button("Dismiss", role: .destructive) {
                                    Task { await store.dismissPendingDevice(device) }
                                }
                            }
                        }
                        ForEach(store.pendingFolders, id: \.rowID) { folder in
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(folder.displayName)
                                    Text("Shared by \(store.sharerName(for: folder.deviceID))")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button("Accept") { Task { await store.accept(folder) } }
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.small)
                                    .accessibilityIdentifier("accept-folder-\(folder.id)-\(folder.deviceID)")
                            }
                            .swipeActions {
                                Button("Dismiss", role: .destructive) {
                                    Task { await store.dismissPendingFolder(folder) }
                                }
                            }
                        }
                    }
                }
                ConnectDevicesSection(
                    onSelectInvite: { invite in reviewInvite = invite },
                    onAddDevice: { showingAddDevice = true }
                )
                Section {
                    if store.folders.isEmpty {
                        ContentUnavailableView("No folders yet", systemImage: "folder.badge.plus", description: Text("Add a folder to start syncing."))
                    }
                    ForEach(store.folders) { folder in
                        NavigationLink(value: FolderSelection(folderID: folder.id)) {
                            FolderRow(
                                folder: folder,
                                status: store.statuses[folder.id],
                                conflicts: store.conflictCounts[folder.id] ?? 0,
                                detail: HumanStatus.folderDetail(
                                    folder: folder,
                                    status: store.statuses[folder.id],
                                    devices: store.devices,
                                    connected: store.connectedDeviceIDs,
                                    pauseReason: store.isPausedByPolicy(folder.id) ? store.pauseReason : nil
                                )
                            )
                        }
                        .accessibilityIdentifier("folder-row-\(folder.id)")
                    }
                } header: {
                    Text("Folders")
                } footer: {
                    if store.uploadBytesPerSecond >= 1024 || store.downloadBytesPerSecond >= 1024 {
                        Text("Transferring: ↑ \(HumanStatus.formatRate(store.uploadBytesPerSecond)) · ↓ \(HumanStatus.formatRate(store.downloadBytesPerSecond))")
                            .font(.caption.monospacedDigit())
                    }
                }
                Section("Devices") {
                    if store.devices.isEmpty {
                        Text("Add a trusted Syncthing device to share folders.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(store.devices) { device in
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(device.displayName)
                                    .accessibilityIdentifier("paired-device-name-\(device.displayName)")
                                Text(device.deviceID)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                                Text(HumanStatus.devicePresence(deviceID: device.deviceID, connected: store.connectedDeviceIDs, lastSeen: store.deviceLastSeen, connectionTypes: store.deviceConnectionTypes))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .accessibilityIdentifier("device-presence-\(device.deviceID)")
                            }
                            Spacer()
                            Button {
                                folderTarget = FolderTarget(deviceID: device.deviceID, name: device.displayName)
                            } label: {
                                Label("Choose folders", systemImage: "folder")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .accessibilityIdentifier("choose-folders-\(device.deviceID)")
                        }
                        .contextMenu {
                            Button("Rename") {
                                renameDraft = device.name
                                renamingDevice = device
                            }
                            .accessibilityIdentifier("rename-device-\(device.deviceID)")
                        }
                        .swipeActions {
                            Button("Rename") {
                                renameDraft = device.name
                                renamingDevice = device
                            }
                            .tint(.indigo)
                        }
                    }
                }
            }
            .navigationTitle("RooSync")
            .refreshable {
                await store.refresh()
            }
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    Button { Task { await store.syncNow() } } label: {
                        Label("Sync now", systemImage: "arrow.triangle.2.circlepath")
                    }
                    Menu {
                        Button("Add app folder", systemImage: "folder.badge.plus") { showingAddFolder = true }
                        Button("Add device", systemImage: "plus.viewfinder") { showingAddDevice = true }
                        if !store.folders.isEmpty {
                            let allPaused = store.folders.allSatisfy(\.paused)
                            Button(allPaused ? "Resume all" : "Pause all", systemImage: allPaused ? "play.fill" : "pause.fill") {
                                Task { await store.pauseAllFolders(!allPaused) }
                            }
                        }
                    } label: {
                        Label("Add", systemImage: "plus")
                    }
                }
            }
        } detail: {
            NavigationStack {
                if let selectedFolder {
                    FolderDetailView(folderID: selectedFolder.folderID)
                } else {
                    ContentUnavailableView(
                        "Select a folder",
                        systemImage: "folder",
                        description: Text("Choose a folder to view its status and settings.")
                    )
                }
            }
            .id(selectedFolder)
        }
        .sheet(isPresented: $showingAddDevice) {
            AddDeviceView()
        }
        .sheet(isPresented: $showingAddFolder) { AddFolderView() }
        .sheet(item: $reviewInvite) { invite in
            PairingConnectView(invite: invite)
        }
        .sheet(item: $pendingReview) { device in
            PendingDeviceReview(device: device)
        }
        .alert("Rename device", isPresented: Binding(
            get: { renamingDevice != nil },
            set: { if !$0 { renamingDevice = nil } }
        )) {
            TextField("Device name", text: $renameDraft)
                .accessibilityIdentifier("rename-device-field")
            Button("Cancel", role: .cancel) { renamingDevice = nil }
            Button("Save") {
                guard let device = renamingDevice else { return }
                let name = renameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                renamingDevice = nil
                Task {
                    do {
                        try await store.renameDevice(device.deviceID, name: name)
                    } catch {
                        store.report(error)
                    }
                }
            }
            .disabled(renameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || renameDraft.trimmingCharacters(in: .whitespacesAndNewlines) == (renamingDevice?.name ?? ""))
            .accessibilityIdentifier("rename-device-save")
        }
        .sheet(item: $folderTarget) { target in
            NavigationStack {
                DeviceFolderPicker(deviceID: target.deviceID, name: target.name)
            }
        }
    }
}

private struct DeviceIdentityView: View {
    let deviceID: String

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 16) {
                qrCode
                identityDetails
            }
            .fixedSize(horizontal: true, vertical: false)

            VStack(alignment: .leading, spacing: 12) {
                qrCode
                identityDetails
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 6)
    }

    private var qrCode: some View {
        Group {
            if let image = makeQRCode(deviceID) {
                Image(uiImage: image)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 88, height: 88)
                    .padding(8)
                    .background(Color.white)
                    .accessibilityLabel("QR code for this device")
                    .accessibilityIdentifier("device-qr-code")
            } else {
                Image(systemName: "qrcode")
                    .font(.system(size: 60))
                    .frame(width: 88, height: 88)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var identityDetails: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Device ID").font(.headline)
            if deviceID.isEmpty {
                ProgressView()
            } else {
                Text(deviceID)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                    .lineLimit(nil)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("device-id")
                HStack(spacing: 12) {
                    ShareLink(item: deviceID) {
                        Label("Share ID", systemImage: "square.and.arrow.up")
                            .font(.subheadline)
                    }
                    CopyDeviceIDButton(deviceID: deviceID)
                }
                ShareTailscaleInviteButton()
            }
        }
    }

    @MainActor private static let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    @MainActor
    private static var qrCache: [String: UIImage] = [:]

    private func makeQRCode(_ value: String) -> UIImage? {
        guard !value.isEmpty else { return nil }
        if let cached = Self.qrCache[value] { return cached }
        guard let data = value.data(using: .utf8),
              let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(data, forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        guard let cgImage = Self.ciContext.createCGImage(scaled, from: scaled.extent) else { return nil }
        let image = UIImage(cgImage: cgImage)
        Self.qrCache[value] = image
        return image
    }
}

private struct FolderRow: View {
    let folder: SyncthingFolder
    let status: FolderStatus?
    let conflicts: Int
    let detail: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label(folder.displayName, systemImage: folder.paused ? "pause.circle" : "folder")
                    .font(.headline)
                Spacer()
                if conflicts > 0 {
                    Label("\(conflicts)", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .accessibilityLabel("\(conflicts) conflicts")
                }
            }
            Text(folder.paused ? "Paused" : status?.summary ?? "Starting")
                .font(.subheadline)
                .foregroundStyle(!folder.paused && (status?.pullErrors ?? 0) > 0 ? .red : .secondary)
            if let detail {
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("folder-detail-\(folder.id)")
            }
            if let status, !folder.paused, status.isSyncing {
                ProgressView(value: status.fractionComplete)
                    .accessibilityLabel("Sync progress")
                Text("\(status.percentComplete)%")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 3)
    }
}

private struct AddDeviceView: View {
    @Environment(\.dismiss) private var dismiss
    private var store: SyncStore { SyncStore.shared }
    @State private var deviceID = ""
    @State private var name = ""
    @State private var address = ""
    @State private var showingScanner = false
    @State private var scannedInvite: PairingInvite?
    @State private var added: FolderTarget?

    var body: some View {
        NavigationStack {
            Group {
            if let added {
                DeviceFolderPicker(deviceID: added.deviceID, name: added.name, onFinished: { dismiss() })
            } else {
            Form {
                Section("Device") {
                    TextField("Device ID or QR code", text: $deviceID, axis: .vertical)
                        .accessibilityIdentifier("device-id-entry")
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                    if store.isLocalDeviceID(deviceID) {
                        Text("This is this device’s own ID.")
                            .foregroundStyle(.red)
                    }
                    TextField("Name", text: $name)
                    TextField("Address (optional)", text: $address)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button { showingScanner = true } label: {
                        Label("Scan device QR code", systemImage: "qrcode.viewfinder")
                    }
                }
                Section {
                    Text("Only add devices you trust. Device IDs are public identifiers, not passwords.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            }
            }
            .navigationTitle(added == nil ? "Add device" : "")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: {
                        Label("Cancel", systemImage: "xmark")
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        if deviceID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("roosync://") {
                            do {
                                scannedInvite = try PairingInvite.parse(deviceID)
                            } catch {
                                store.report(error)
                            }
                            return
                        }
                        Task {
                            do {
                                try await store.addDevice(id: deviceID, name: name, address: address.isEmpty ? nil : address)
                                added = FolderTarget(deviceID: deviceID, name: nonBlank(name, or: String(deviceID.prefix(7))))
                            } catch {
                                store.report(error)
                            }
                        }
                    } label: {
                        Label("Add", systemImage: "plus")
                    }
                    .accessibilityIdentifier("add-device-confirmation")
                    .disabled(deviceID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || store.isLocalDeviceID(deviceID))
                }
            }
            .sheet(isPresented: $showingScanner) {
                QRScannerView { value in
                    deviceID = value
                    showingScanner = false
                    if let invite = try? PairingInvite.parse(value) {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                            scannedInvite = invite
                        }
                    }
                }
            }
            .sheet(item: $scannedInvite) { invite in
                PairingConnectView(invite: invite) {
                    dismiss()
                }
            }
        }
    }
}

private struct AddFolderView: View {
    @Environment(\.dismiss) private var dismiss
    private var store: SyncStore { SyncStore.shared }
    @State private var name = ""
    @State private var folderID = ""
    @State private var showingPicker = false
    @State private var working = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                if let warning = store.passiveRefreshWarning {
                    Section {
                        Text(warning)
                            .font(.callout)
                            .foregroundStyle(.primary)
                            .accessibilityIdentifier("passive-refresh-warning-form")
                    }
                }
                Section("Folder details") {
                    TextField("Name", text: $name)
                        .onChange(of: name) { oldValue, newValue in
                            if folderID.isEmpty || folderID == slug(oldValue) { folderID = slug(newValue) }
                        }
                    TextField("Syncthing folder ID", text: $folderID)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                Section("Location") {
                    Button { createInDocuments() } label: {
                        Label("Create in RooSync Documents", systemImage: "folder.badge.plus")
                    }
                    .disabled(working || !validInputs)
                    Button { showingPicker = true } label: {
                        Label("Choose an existing folder…", systemImage: "folder")
                    }
                    .disabled(working || !validExternalInputs)
                    Text("RooSync can access locations granted by Files. Whether another app, including Obsidian, can open a selected folder depends on that app and the file provider.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Add folder")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: {
                        Label("Cancel", systemImage: "xmark")
                    }
                }
#if DEBUG
                if store.e2eCoreControlsEnabled {
                    ToolbarItem(placement: .primaryAction) {
                        Button(store.isE2ECoreStopped ? "Restart embedded core" : "Stop embedded core") {
                            Task {
                                if store.isE2ECoreStopped {
                                    await store.restartCoreForE2ETest()
                                } else {
                                    await store.stopCoreForE2ETest()
                                }
                            }
                        }
                        .accessibilityIdentifier("e2e-core-control")
                    }
                }
#endif
            }
            .fileImporter(isPresented: $showingPicker, allowedContentTypes: [.folder], allowsMultipleSelection: false) { result in
                guard case let .success(urls) = result, let url = urls.first else { return }
                Task {
                    try? await Task.sleep(for: .milliseconds(400))
                    await addExternal(url)
                }
            }
            .overlay {
                if working { ProgressView().padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12)) }
            }
            .alert("RooSync", isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )) {
                Button("OK", role: .cancel) { errorMessage = nil }
            } message: {
                Text(errorMessage ?? "")
            }
        }
    }

    private func createInDocuments() {
        Task {
            working = true
            defer { working = false }
            do {
                try await store.addFolder(id: normalizedID, name: name)
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func addExternal(_ url: URL) async {
        working = true
        defer { working = false }
        do {
            let label = name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? url.lastPathComponent : name
            try await store.addFolder(id: normalizedID, name: label, externalURL: url)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private var normalizedID: String {
        let value = folderID.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? slug(name) : value
    }

    private var validInputs: Bool {
        Self.isValidFolderName(name) && Self.isValidFolderID(normalizedID)
    }

    private var validExternalInputs: Bool {
        (name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || Self.isValidFolderName(name))
            && Self.isValidFolderID(normalizedID)
    }

    private static func isValidFolderName(_ value: String) -> Bool {
        let name = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains("\\")
            && !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }

    private static func isValidFolderID(_ value: String) -> Bool {
        let id = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return !id.isEmpty && !id.contains("/") && !id.contains("\\")
            && !id.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }

    private func slug(_ value: String) -> String {
        let normalized = value.lowercased().map { $0.isLetter || $0.isNumber ? $0 : "-" }
        return String(normalized).split(separator: "-").joined(separator: "-")
    }
}

private struct FolderDetailView: View {
    private var store: SyncStore { SyncStore.shared }
    @State private var showingFolderPicker = false
    let folderID: String

    private var folder: SyncthingFolder? { store.folders.first { $0.id == folderID } }

    var body: some View {
        Group {
            if let folder {
                List {
                    Section("Status") {
                        LabeledContent("State", value: folder.paused ? "Paused" : store.statuses[folder.id]?.summary ?? "Starting")
                        if let status = store.statuses[folder.id], !folder.paused, status.isSyncing {
                            ProgressView(value: status.fractionComplete)
                            LabeledContent("Progress", value: "\(status.percentComplete)%")
                            LabeledContent("Remaining", value: ByteCountFormatter.string(fromByteCount: status.needBytes, countStyle: .file))
                        }
                        if let status = store.statuses[folder.id], status.pullErrors > 0 {
                            LabeledContent("Errors", value: "\(status.pullErrors)")
                                .foregroundStyle(.red)
                        }
                        LabeledContent("Path", value: folder.path)
                            .font(.footnote)
                            .textSelection(.enabled)
                    }
                    Section("Actions") {
                        Button(folder.paused ? "Resume syncing" : "Pause syncing", systemImage: folder.paused ? "play.fill" : "pause.fill") {
                            Task { await store.togglePause(folder) }
                        }
                        .disabled(store.isPolicyRestricted && folder.paused)
                        Button("Rescan now", systemImage: "arrow.clockwise") {
                            Task { await store.rescan(folder) }
                        }
                    }
                    Section("Manage") {
                        if store.foldersNeedingReauthorization.contains(folder.id) {
                            Button("Choose folder location again") { showingFolderPicker = true }
                        }
                        NavigationLink("Share with devices") { FolderSharingView(folderID: folder.id) }
                            .accessibilityIdentifier("folder-share-devices-link")
                        NavigationLink("Ignore patterns") { IgnorePatternsView(folder: folder) }
                        NavigationLink {
                            ConflictListView(folder: folder)
                        } label: {
                            HStack {
                                Text("Conflicts")
                                Spacer()
                                Text("\(store.conflictCounts[folder.id] ?? 0)").foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .navigationTitle(folder.displayName)
                .navigationBarTitleDisplayMode(.inline)
                .fileImporter(isPresented: $showingFolderPicker, allowedContentTypes: [.folder], allowsMultipleSelection: false) { result in
                    guard case let .success(urls) = result, let url = urls.first else { return }
                    Task {
                        do {
                            try await store.relinkFolder(folder, to: url)
                        } catch {
                            store.report(error)
                        }
                    }
                }
            } else {
                ContentUnavailableView("Folder unavailable", systemImage: "folder.badge.questionmark")
            }
        }
    }
}

private struct FolderSharingView: View {
    private var store: SyncStore { SyncStore.shared }
    let folderID: String

    private var folder: SyncthingFolder? { store.folders.first { $0.id == folderID } }

    var body: some View {
        List {
            if store.devices.isEmpty {
                ContentUnavailableView("No devices", systemImage: "desktopcomputer", description: Text("Add a device before sharing this folder."))
            }
            ForEach(store.devices) { device in
                Toggle(device.displayName, isOn: Binding(
                    get: { folder?.devices.contains { $0.deviceID == device.deviceID } ?? false },
                    set: { shared in
                        guard let folder else { return }
                        Task { await store.setSharing(folder, deviceID: device.deviceID, shared: shared) }
                    }
                ))
                .accessibilityIdentifier("share-device-\(device.deviceID)")
            }
        }
        .navigationTitle("Share folder")
    }
}

private struct IgnorePatternsView: View {
    enum LoadState {
        case loading
        case loaded
        case failed(String)
    }
    private var store: SyncStore { SyncStore.shared }
    @State private var patterns = ""
    @State private var isSaving = false
    @State private var loadState: LoadState = .loading
    let folder: SyncthingFolder
    private var isLoaded: Bool {
        if case .loaded = loadState { return true }
        return false
    }
    var body: some View {
        Form {
            if case let .failed(message) = loadState {
                Section {
                    Text(message)
                        .foregroundStyle(.red)
                    Button("Try again") { load() }
                        .accessibilityIdentifier("ignore-patterns-retry")
                }
            }
            Section("Presets") {
                Button("Obsidian workspace files") { addPreset(".obsidian/workspace*.json") }
                    .disabled(!isLoaded)
                Button("Trash folder") { addPreset(".trash") }
                    .disabled(!isLoaded)
                Button("macOS metadata") { addPreset(".DS_Store") }
                    .disabled(!isLoaded)
                Button("Node modules") { addPreset("node_modules") }
                    .disabled(!isLoaded)
                Button("Git metadata") { addPreset(".git") }
                    .disabled(!isLoaded)
            }
            Section("One pattern per line") {
                TextEditor(text: $patterns)
                    .font(.body.monospaced())
                    .frame(minHeight: 240)
                    .accessibilityLabel("Ignore patterns")
                    .disabled(!isLoaded)
            }
            Section {
                Button(isSaving ? "Saving\u{2026}" : "Save patterns") { save() }
                    .disabled(isSaving || !isLoaded)
            }
        }
        .navigationTitle("Ignore patterns")
        .task { load() }
    }
    private func load() {
        Task {
            loadState = .loading
            do {
                patterns = try await store.ignorePatterns(for: folder.id)
                loadState = .loaded
            } catch {
                loadState = .failed(error.localizedDescription)
            }
        }
    }
    private func addPreset(_ value: String) {
        var lines = patterns.components(separatedBy: .newlines).filter { !$0.isEmpty }
        if !lines.contains(value) { lines.append(value) }
        patterns = lines.joined(separator: "\n")
    }

    private func save() {
        Task {
            isSaving = true
            defer { isSaving = false }
            do {
                try await store.saveIgnorePatterns(patterns, folderID: folder.id)
            } catch {
                store.report(error)
            }
        }
    }
}

private struct ConflictListView: View {
    private var store: SyncStore { SyncStore.shared }
    @State private var conflicts: [ConflictFile] = []
    @State private var scanning = true
    let folder: SyncthingFolder
    var body: some View {
        List {
            if scanning {
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 24)
            } else if conflicts.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "checkmark.circle")
                        .font(.largeTitle)
                        .foregroundStyle(.secondary)
                    Text("No conflicts")
                        .font(.title2.weight(.semibold))
                        .multilineTextAlignment(.center)
                        .lineLimit(nil)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("Syncthing conflict copies will appear here.")
                        .multilineTextAlignment(.center)
                        .lineLimit(nil)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 24)
            }
            ForEach(conflicts) { conflict in
                VStack(alignment: .leading, spacing: 8) {
                    Text(conflict.url.lastPathComponent).font(.subheadline).textSelection(.enabled)
                    HStack {
                        Button("Keep copy") { resolve(conflict, keep: true) }
                            .buttonStyle(.borderedProminent)
                        Button("Delete", role: .destructive) { resolve(conflict, keep: false) }
                            .buttonStyle(.bordered)
                    }
                }
                .padding(.vertical, 4)
            }
        }
        .navigationTitle("Conflicts")
        .onAppear(perform: reload)
    }
    private func reload() {
        Task {
            if let cached = store.cachedConflicts[folder.id] {
                conflicts = cached
                scanning = false
            } else {
                scanning = true
            }
            conflicts = await store.scanConflicts(in: folder)
            scanning = false
        }
    }
    private func resolve(_ conflict: ConflictFile, keep: Bool) {
        Task {
            do {
                try await store.resolve(conflict, keep: keep, folderID: folder.id)
            } catch {
                store.report(error)
            }
            reload()
        }
    }
}

private struct NetworkSettingsView: View {
    private var store: SyncStore { SyncStore.shared }
    @State private var draft = NetworkPreferences()
    @State private var isSaving = false
    @State private var deviceName = ""
    @State private var originalDeviceName = ""
    @State private var uploadCustom = false
    @State private var downloadCustom = false
    private static let speedPresets: [(String, Int)] = [
        ("No limit", 0),
        ("Gentle, 1 MB/s", 1024),
        ("Balanced, 5 MB/s", 5120)
    ]
    private func speedSelection(_ value: Int, custom: Bool) -> String {
        if custom { return "Custom" }
        if let preset = Self.speedPresets.first(where: { $0.1 == value }) { return preset.0 }
        return "Custom"
    }
    private func speedBinding(_ keyPath: WritableKeyPath<NetworkPreferences, Int>, custom: Binding<Bool>) -> Binding<String> {
        Binding(
            get: { speedSelection(draft[keyPath: keyPath], custom: custom.wrappedValue) },
            set: { choice in
                if choice == "Custom" {
                    custom.wrappedValue = true
                } else if let preset = Self.speedPresets.first(where: { $0.0 == choice }) {
                    custom.wrappedValue = false
                    draft[keyPath: keyPath] = preset.1
                }
            }
        )
    }
    private func minuteBinding(_ keyPath: WritableKeyPath<NetworkPreferences, Int>) -> Binding<Date> {
        Binding(
            get: {
                let minutes = draft[keyPath: keyPath]
                var components = Calendar.current.dateComponents([.year, .month, .day], from: Date())
                components.hour = minutes / 60
                components.minute = minutes % 60
                return Calendar.current.date(from: components) ?? Date()
            },
            set: { date in
                let components = Calendar.current.dateComponents([.hour, .minute], from: date)
                draft[keyPath: keyPath] = (components.hour ?? 0) * 60 + (components.minute ?? 0)
            }
        )
    }
    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Sync", selection: $draft.syncHours) {
                        Text("Anytime").tag(SyncHours.anytime)
                        Text("During set hours").tag(SyncHours.scheduled)
                    }
                    .accessibilityIdentifier("settings-sync-hours")
                    if draft.syncHours == .scheduled {
                        DatePicker("From", selection: minuteBinding(\.windowStartMinutes), displayedComponents: .hourAndMinute)
                            .accessibilityIdentifier("settings-window-start")
                        DatePicker("Until", selection: minuteBinding(\.windowEndMinutes), displayedComponents: .hourAndMinute)
                            .accessibilityIdentifier("settings-window-end")
                    }
                    Toggle("Wait for Wi-Fi", isOn: $draft.pauseOnCellular)
                    Toggle("Wait until plugged in", isOn: $draft.pauseOnBattery)
                    Toggle("Keep screen on while charging", isOn: $draft.keepAliveWhileCharging)
                } header: {
                    Text("When to sync")
                } footer: {
                    if draft.syncHours == .scheduled {
                        Text("RooSync pauses your folders outside these times and picks up where it left off.")
                    }
                }
                Section {
                    Toggle("Find devices on this Wi-Fi", isOn: $draft.discoveryEnabled)
                    Toggle("Use relays when a direct link fails", isOn: $draft.relaysEnabled)
                    Toggle("Only sync on this network", isOn: $draft.lanOnly)
                        .accessibilityIdentifier("settings-lan-only")
                } header: {
                    Text("Finding your devices")
                } footer: {
                    Text("When Only sync on this network is on, devices outside your local network can't sync, even over Tailscale.")
                }
                Section("Speed") {
                    Picker("Upload", selection: speedBinding(\.maxSendKbps, custom: $uploadCustom)) {
                        ForEach(Self.speedPresets.map(\.0) + ["Custom"], id: \.self) { Text($0).tag($0) }
                    }
                    .accessibilityIdentifier("settings-upload-speed")
                    if uploadCustom {
                        Stepper("\(draft.maxSendKbps) KB/s", value: $draft.maxSendKbps, in: 0...100_000, step: 64)
                    }
                    Picker("Download", selection: speedBinding(\.maxReceiveKbps, custom: $downloadCustom)) {
                        ForEach(Self.speedPresets.map(\.0) + ["Custom"], id: \.self) { Text($0).tag($0) }
                    }
                    .accessibilityIdentifier("settings-download-speed")
                    if downloadCustom {
                        Stepper("\(draft.maxReceiveKbps) KB/s", value: $draft.maxReceiveKbps, in: 0...100_000, step: 64)
                    }
                }
                Section("This device") {
                    TextField("Device name", text: $deviceName)
                        .accessibilityIdentifier("settings-device-name")
                }
                Section("Diagnostics") {
                    NavigationLink("Syncthing logs") { LogsView() }
                        .accessibilityIdentifier("settings-syncthing-logs-link")
                    LabeledContent("Current network", value: store.isCellular ? "Cellular" : "Wi-Fi or other")
                    LabeledContent("Power", value: store.isOnBattery ? "On battery" : "Plugged in")
                }
                Section {
                    Button(isSaving ? "Saving\u{2026}" : "Save settings") { save() }
                        .disabled(isSaving)
                        .accessibilityIdentifier("settings-save")
                }
            }
            .navigationTitle("Settings")
            .onAppear {
                draft = store.preferences
                uploadCustom = !Self.speedPresets.contains { $0.1 == store.preferences.maxSendKbps }
                downloadCustom = !Self.speedPresets.contains { $0.1 == store.preferences.maxReceiveKbps }
            }
            .task {
                if let configurations = try? await store.existingDeviceConfigurations() {
                    let mine = configurations.first { configuration in
                        !store.deviceID.isEmpty && configuration.deviceID.uppercased() == store.deviceID.uppercased()
                    }
                    let name = mine?.name ?? ""
                    deviceName = name
                    originalDeviceName = name
                }
            }
        }
    }
    private func save() {
        Task {
            isSaving = true
            defer { isSaving = false }
            await store.savePreferences(draft)
            let trimmed = deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty && trimmed != originalDeviceName {
                do {
                    try await store.renameDevice(store.deviceID, name: trimmed)
                    originalDeviceName = trimmed
                } catch {
                    store.report(error)
                }
            }
        }
    }
}

private struct LogsView: View {
    private var store: SyncStore { SyncStore.shared }
    @State private var rawLogs = "Loading logs…"
    @State private var lines: [String] = []
    @State private var searchText = ""
    @State private var showErrorsOnly = false

    private var visibleLines: [String] {
        var result = lines
        if showErrorsOnly {
            result = result.filter { line in
                let lowered = line.lowercased()
                return lowered.contains("error") || lowered.contains("warning") || lowered.contains(" err]") || lowered.contains("fatal")
            }
        }
        if !searchText.isEmpty {
            result = result.filter { $0.localizedCaseInsensitiveContains(searchText) }
        }
        return result
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 2) {
                ForEach(Array(visibleLines.enumerated()), id: \.offset) { _, line in
                    Text(line)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding()
        }
        .safeAreaInset(edge: .top) {
            Picker("Log filter", selection: $showErrorsOnly) {
                Text("All").tag(false)
                Text("Errors").tag(true)
            }
            .pickerStyle(.segmented)
            .padding(.horizontal)
            .padding(.vertical, 6)
            .background(.bar)
        }
        .navigationTitle("Syncthing logs")
        .searchable(text: $searchText, prompt: "Filter logs")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                ShareLink(item: rawLogs) {
                    Label("Export logs", systemImage: "square.and.arrow.up")
                }
            }
        }
        .task {
            let loaded = (try? await store.logs()) ?? "Unable to load logs."
            let split = await Task.detached {
                loaded.components(separatedBy: .newlines).filter { !$0.isEmpty }
            }.value
            rawLogs = loaded
            lines = split
        }
    }
}

private struct QRScannerView: View {
    @Environment(\.dismiss) private var dismiss
    let onScan: (String) -> Void

    var body: some View {
        NavigationStack {
            Group {
                if DataScannerViewController.isSupported && DataScannerViewController.isAvailable {
                    QRScannerController(onScan: onScan)
                        .ignoresSafeArea(edges: .bottom)
                } else {
                    ContentUnavailableView("Camera unavailable", systemImage: "camera", description: Text("Paste the device ID instead."))
                }
            }
            .navigationTitle("Scan device QR")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: {
                        Label("Cancel", systemImage: "xmark")
                    }
                }
            }
        }
    }
}

private struct QRScannerController: UIViewControllerRepresentable {
    let onScan: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onScan: onScan) }

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(
            recognizedDataTypes: [.barcode(symbologies: [.qr])],
            qualityLevel: .accurate,
            isHighlightingEnabled: true
        )
        scanner.delegate = context.coordinator
        try? scanner.startScanning()
        return scanner
    }

    func updateUIViewController(_ uiViewController: DataScannerViewController, context: Context) {}

    @MainActor
    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        private let onScan: (String) -> Void
        private var didScan = false

        init(onScan: @escaping (String) -> Void) { self.onScan = onScan }

        func dataScanner(_ dataScanner: DataScannerViewController, didAdd addedItems: [RecognizedItem], allItems: [RecognizedItem]) {
            guard !didScan else { return }
            for item in addedItems {
                if case let .barcode(code) = item, let value = code.payloadStringValue {
                    didScan = true
                    dataScanner.stopScanning()
                    onScan(value)
                    return
                }
            }
        }
    }
}


private struct CopyDeviceIDButton: View {
    let deviceID: String
    @State private var copied = false

    var body: some View {
        Button {
            UIPasteboard.general.string = deviceID
            copied = true
            Task {
                try? await Task.sleep(for: .seconds(2))
                copied = false
            }
        } label: {
            Label(copied ? "Copied ID" : "Copy ID", systemImage: copied ? "checkmark" : "doc.on.doc")
                .font(.subheadline)
        }
        .accessibilityIdentifier("copy-device-id")
    }
}
