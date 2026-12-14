import SwiftUI
import RooSyncCore
import UniformTypeIdentifiers

struct ConnectableDevice: Identifiable, Equatable, Sendable {
    let id: String
    let endpoint: String
    let invite: PairingInvite
}

struct DeviceFolderPicker: View {
    let deviceID: String
    let name: String
    var onFinished: (() -> Void)?

    @Environment(\.dismiss) private var dismiss
    private var store: SyncStore { SyncStore.shared }
    @State private var staged: [String: String] = [:]
    @State private var passwords: [String: String] = [:]
    @State private var defaultsType: String?
    @State private var pickedURLs: [URL] = []
    @State private var showingFolderPicker = false
    @State private var isSharing = false
    @State private var shareError: String?

    private var canonicalID: String { SyncStore.canonicalDeviceID(deviceID) }

    private var targetUntrusted: Bool {
        store.devices.first { SyncStore.canonicalDeviceID($0.deviceID) == canonicalID }?.isUntrusted ?? false
    }

    private func needsPassword(type: String) -> Bool {
        targetUntrusted && type != "receiveencrypted"
    }

    private func pickedType(for url: URL) -> String {
        if let configured = store.folders.first(where: { $0.path == url.path }) {
            return configured.type
        }
        return defaultsType ?? "sendreceive"
    }

    private var missingPasswords: Bool {
        guard targetUntrusted else { return false }
        for row in sharingState where !row.shared {
            if staged[row.folder.id] != nil && needsPassword(type: row.folder.type) && (passwords[row.folder.id] ?? "").isEmpty {
                return true
            }
        }
        for url in pickedURLs where needsPassword(type: pickedType(for: url)) && (passwords["ext:" + url.path] ?? "").isEmpty {
            return true
        }
        return false
    }

    private var sharingState: [(folder: SyncthingFolder, shared: Bool)] {
        store.folders.map { folder in
            (folder, folder.devices.contains { SyncStore.canonicalDeviceID($0.deviceID) == canonicalID })
        }
    }

    var body: some View {
        Form {
            Section {
                Text("Choose which folders \(name) gets. Nothing is shared until you confirm.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            let rows = sharingState
            let already = rows.filter(\.shared)
            if !already.isEmpty {
                Section("Already shared") {
                    ForEach(already, id: \.folder.id) { row in
                        Label(row.folder.displayName, systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                }
            }
            let available = rows.filter { !$0.shared }
            if !available.isEmpty {
                Section("Folders on this device") {
                    ForEach(available, id: \.folder.id) { row in
                        Button {
                            if staged[row.folder.id] != nil {
                                staged.removeValue(forKey: row.folder.id)
                                passwords.removeValue(forKey: row.folder.id)
                            } else {
                                staged[row.folder.id] = row.folder.path
                            }
                        } label: {
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(row.folder.displayName)
                                        .foregroundStyle(.primary)
                                    if row.folder.displayName != row.folder.id {
                                        Text(row.folder.id)
                                            .font(.caption.monospaced())
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                Spacer()
                                Image(systemName: staged[row.folder.id] != nil ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(staged[row.folder.id] != nil ? Color.accentColor : Color.secondary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("pick-folder-\(row.folder.id)")
                        .accessibilityValue(staged[row.folder.id] != nil ? "Selected" : "Not selected")
                        .disabled(isSharing)
                        if staged[row.folder.id] != nil && needsPassword(type: row.folder.type) {
                            SecureField("Folder password", text: passwordBinding(for: row.folder.id))
                                .textContentType(.password)
                                .submitLabel(.done)
                                .accessibilityIdentifier("pick-password-\(row.folder.id)")
                                .disabled(isSharing)
                        }
                    }
                }
            }
            if !pickedURLs.isEmpty {
                Section("Picked folders") {
                    ForEach(pickedURLs, id: \.path) { url in
                        HStack {
                            Text(url.lastPathComponent)
                            Spacer()
                            Button {
                                pickedURLs.removeAll { $0 == url }
                                passwords.removeValue(forKey: "ext:" + url.path)
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("remove-picked-\(url.lastPathComponent)")
                            .disabled(isSharing)
                        }
                        if needsPassword(type: pickedType(for: url)) {
                            SecureField("Folder password", text: passwordBinding(for: "ext:" + url.path))
                                .textContentType(.password)
                                .submitLabel(.done)
                                .accessibilityIdentifier("pick-password-ext-\(url.lastPathComponent)")
                                .disabled(isSharing)
                        }
                    }
                }
            }
            Section {
                Button {
                    showingFolderPicker = true
                } label: {
                    Label("Choose another folder", systemImage: "folder.badge.plus")
                }
                .accessibilityIdentifier("pick-external-folder")
                .disabled(isSharing)
            }
            if let shareError {
                Section {
                    Text(shareError)
                        .foregroundStyle(.red)
                        .accessibilityIdentifier("folder-pick-error")
                }
            }
            Section {
                Button {
                    Task { await share() }
                } label: {
                    Text(isSharing ? "Sharing…" : "Share")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("folder-pick-share")
                .disabled(isSharing || missingPasswords || (staged.isEmpty && pickedURLs.isEmpty))
                Button("Not now") {
                    finish()
                }
                .accessibilityIdentifier("folder-pick-not-now")
                .disabled(isSharing)
            }
        }
        .scrollDismissesKeyboard(.immediately)
        .task {
            if defaultsType == nil {
                defaultsType = try? await store.folderDefaultType()
            }
        }
        .navigationTitle("Folders for \(name)")
        .navigationBarTitleDisplayMode(.inline)
        .interactiveDismissDisabled(isSharing)
        .fileImporter(isPresented: $showingFolderPicker, allowedContentTypes: [.folder], allowsMultipleSelection: false) { result in
            guard case let .success(urls) = result, let url = urls.first, !pickedURLs.contains(url) else { return }
            pickedURLs.append(url)
        }
    }

    private func passwordBinding(for key: String) -> Binding<String> {
        Binding(
            get: { passwords[key] ?? "" },
            set: { passwords[key] = $0 }
        )
    }

    private func share() async {
        isSharing = true
        shareError = nil
        var expected: [String: String] = [:]
        var passwordRequiredIDs = Set<String>()
        var failures: [String] = []
        var primaryError: String?
        let snapshotFolders = store.folders
        var batchItems: [(folderID: String, path: String, password: String)] = []
        for (folderID, path) in staged {
            guard snapshotFolders.contains(where: { $0.id == folderID }) else {
                failures.append(folderID)
                continue
            }
            batchItems.append((folderID: folderID, path: path, password: passwords[folderID] ?? ""))
        }
        if !batchItems.isEmpty {
            do {
                let batchFailures = try await store.shareConfiguredFolders(batchItems, deviceID: canonicalID)
                for item in batchItems {
                    if let message = batchFailures[item.folderID] {
                        let display = snapshotFolders.first(where: { $0.id == item.folderID })?.displayName ?? item.folderID
                        failures.append(display)
                        if primaryError == nil { primaryError = message }
                    } else {
                        expected[item.folderID] = item.path
                        if !item.password.isEmpty { passwordRequiredIDs.insert(item.folderID) }
                    }
                }
            } catch {
                for item in batchItems {
                    failures.append(snapshotFolders.first(where: { $0.id == item.folderID })?.displayName ?? item.folderID)
                }
                if primaryError == nil { primaryError = error.localizedDescription }
            }
        }
        for url in pickedURLs {
            let password = passwords["ext:" + url.path] ?? ""
            do {
                let created = try await store.shareExternalFolder(url: url, name: url.lastPathComponent, deviceID: canonicalID, password: password)
                expected[created.id] = created.path
                if !password.isEmpty { passwordRequiredIDs.insert(created.id) }
            } catch {
                failures.append(url.lastPathComponent)
                if primaryError == nil { primaryError = error.localizedDescription }
            }
        }
        await store.refresh()
        if !expected.isEmpty {
            do {
                let missing = try await store.verifySharedFolders(deviceID: canonicalID, expected: expected, passwordRequiredIDs: passwordRequiredIDs)
                failures.append(contentsOf: missing)
            } catch {
                failures.append("verification")
            }
        }
        isSharing = false
        if failures.isEmpty {
            finish()
        } else {
            var detail = "Could not share: \(failures.joined(separator: ", "))."
            if let primaryError {
                var sanitized = primaryError
                for secret in passwords.values where !secret.isEmpty {
                    sanitized = sanitized.replacingOccurrences(of: secret, with: "<redacted>")
                }
                detail += " \(sanitized)"
            }
            detail += " Review the remaining folders before trying again."
            shareError = detail
        }
    }

    private func finish() {
        if let onFinished {
            onFinished()
        } else {
            dismiss()
        }
    }
}

struct PendingDeviceReview: View {
    let device: PendingDevice
    @Environment(\.dismiss) private var dismiss
    @State private var port = "22000"
    @State private var isResolving = false
    @State private var resolveError: String?
    @State private var resolvedInvite: PairingInvite?

    private var host: String { RoosyncmobilePairingRequestHost(device.address) }

    var body: some View {
        NavigationStack {
            if let resolvedInvite {
                PairingConnectView(invite: resolvedInvite) {
                    dismiss()
                }
            } else {
                Form {
                    Section("Pending Syncthing request") {
                        Text(device.displayName)
                        Text(device.id)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                        Text("Tailnet host: \(host)")
                            .font(.caption.monospaced())
                            .accessibilityIdentifier("pending-request-host")
                    }
                    Section {
                        TextField("Sync port", text: $port)
                            .keyboardType(.numberPad)
                            .accessibilityIdentifier("pending-port-entry")
                        Button {
                            resolve()
                        } label: {
                            Text(isResolving ? "Reviewing…" : "Review device")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("pending-review-device")
                        .disabled(isResolving || host.isEmpty)
                    } footer: {
                        Text("The identity is verified over the real Syncthing handshake before anything is written. Correct the port if the device uses a nonstandard one.")
                            .font(.footnote)
                    }
                    if let resolveError {
                        Section {
                            Text(resolveError)
                                .foregroundStyle(.red)
                                .accessibilityIdentifier("pending-resolve-error")
                        }
                    }
                }
                .navigationTitle("Review request")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button { dismiss() } label: {
                            Label("Cancel", systemImage: "xmark")
                        }
                        .accessibilityIdentifier("pending-review-cancel")
                    }
                }
            }
        }
    }

    private func resolve() {
        guard let portNum = Int(port.trimmingCharacters(in: .whitespaces)) else {
            resolveError = "The port must be a number."
            return
        }
        isResolving = true
        resolveError = nil
        let deviceID = device.id
        let address = device.address
        Task.detached {
            var error: NSError?
            let raw = RoosyncmobilePairingResolvePending(deviceID, address, portNum, &error)
            await MainActor.run {
                isResolving = false
                if let error {
                    resolveError = error.localizedDescription
                    return
                }
                guard !raw.isEmpty else {
                    resolveError = error?.localizedDescription ?? "The device could not be verified at that address."
                    return
                }
                do {
                    resolvedInvite = try PairingInvite.parse(raw)
                } catch {
                    resolveError = "The verified endpoint did not produce a valid invite."
                }
            }
        }
    }
}

struct ConnectDevicesSection: View {
    private var store: SyncStore { SyncStore.shared }
    var onSelectInvite: (PairingInvite) -> Void
    var onAddDevice: () -> Void

    private var visibleConnectable: [ConnectableDevice] {
        store.connectableDevices.filter { candidate in
            !store.pendingDevices.contains { SyncStore.canonicalDeviceID($0.id) == candidate.id }
        }
    }

    var body: some View {
        Section {
            Text("Which devices do you want to connect?")
                .font(.subheadline.weight(.semibold))
            ForEach(visibleConnectable) { device in
                Button {
                    onSelectInvite(device.invite)
                } label: {
                    VStack(alignment: .leading) {
                        Text("Connect \(store.connectableNames[device.id] ?? "\(device.id.prefix(7))…")")
                        if store.connectableNames[device.id] != nil {
                            Text("\(device.id.prefix(7))…")
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .accessibilityIdentifier("connect-discovered-\(device.id)")
            }
            if visibleConnectable.isEmpty && store.pendingDevices.isEmpty {
                Text("No devices are offering to connect yet. Enter an invite or device ID you received.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Button {
                    onAddDevice()
                } label: {
                    Label("Enter an invite or device ID", systemImage: "plus.viewfinder")
                }
                .accessibilityIdentifier("enter-invite-or-id")
            }
        } header: {
            Text("Connect devices")
        }
    }
}
