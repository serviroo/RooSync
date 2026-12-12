import SwiftUI
import UniformTypeIdentifiers

struct FirstRunHome: View {
    private var store: SyncStore { SyncStore.shared }
    @State private var showingOtherDevice = false
    @State private var showingMyQR = false
    @State private var showingFilesPicker = false
    @State private var pickedFolder: PickedFolder?

    var body: some View {
        Group {
            if store.folders.isEmpty && store.devices.isEmpty && store.pendingDevices.isEmpty && store.pendingFolders.isEmpty {
        Section {
            VStack(alignment: .leading, spacing: 18) {
                Image(systemName: "folder.badge.questionmark")
                    .font(.system(size: 44))
                    .foregroundStyle(.indigo)
                    .accessibilityHidden(true)
                Text("Where are your files?")
                    .font(.largeTitle.weight(.bold))
                    .accessibilityIdentifier("first-run-title")
                Text("Start with the place that already has them. RooSync will show exactly what is shared before anything syncs.")
                    .foregroundStyle(.secondary)
                Button {
                    showingOtherDevice = true
                } label: {
                    Label("On another device", systemImage: "desktopcomputer")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .accessibilityIdentifier("first-run-on-another-device")
                Button {
                    showingFilesPicker = true
                } label: {
                    Label("On this iPhone", systemImage: "iphone")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
                .accessibilityIdentifier("first-run-on-this-iphone")
                Button {
                    showingMyQR = true
                } label: {
                    Label("Show my QR code", systemImage: "qrcode")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
                .accessibilityIdentifier("first-run-show-my-qr")
            }
            .padding(.vertical, 18)
        }
            }
        }
        .sheet(isPresented: $showingOtherDevice) {
            FirstRunOtherDeviceView()
        }
        .sheet(isPresented: $showingMyQR) {
            NavigationStack {
                List {
                    Section {
                        DeviceIdentityView(deviceID: SyncStore.shared.deviceID)
                    } footer: {
                        Text("Let the other device scan this exact QR code. Pairing never shares a folder by itself.")
                    }
                }
                .navigationTitle("Show my QR code")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { showingMyQR = false }
                            .accessibilityIdentifier("first-run-qr-cancel")
                    }
                }
            }
        }
        .fileImporter(isPresented: $showingFilesPicker, allowedContentTypes: [.folder], allowsMultipleSelection: false) { result in
            guard case let .success(urls) = result, let url = urls.first else { return }
            pickedFolder = PickedFolder(url: url)
        }
        .sheet(item: $pickedFolder) { picked in
            FilesFirstShareView(url: picked.url) {
                pickedFolder = nil
            }
        }
    }
}

private struct PickedFolder: Identifiable {
    let url: URL
    var id: String { url.path }
}

struct FirstRunOtherDeviceView: View {
    @Environment(\.dismiss) private var dismiss
    private var store: SyncStore { SyncStore.shared }
    @State private var showingScanner = false
    @State private var showingManual = false
    @State private var manualInitialID = ""
    @State private var scannedInvite: PairingInvite?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    DeviceIdentityView(deviceID: store.deviceID)
                } header: {
                    Text("This iPhone")
                } footer: {
                    Text("Tap the QR code or Copy ID to copy the full device ID. Pairing never shares a folder by itself.")
                }
                Section("Connect") {
                    Button {
                        showingScanner = true
                    } label: {
                        Label("Scan a QR code", systemImage: "qrcode.viewfinder")
                    }
                    .accessibilityIdentifier("first-run-scan-qr")
                    ShareTailscaleInviteButton()
                }
                Section {
                    DisclosureGroup("Advanced") {
                        Button {
                            showingManual = true
                        } label: {
                            Label("Enter a device ID manually", systemImage: "keyboard")
                        }
                        .accessibilityIdentifier("first-run-enter-manually")
                    }
                    .accessibilityIdentifier("first-run-advanced")
                }
            }
            .navigationTitle("Files on another device")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button {
                        dismiss()
                    } label: {
                        Label("Cancel", systemImage: "xmark")
                    }
                    .accessibilityIdentifier("first-run-other-cancel")
                }
            }
            .sheet(isPresented: $showingScanner) {
                QRScannerView { value in
                    showingScanner = false
                    if let invite = try? PairingInvite.parse(value) {
                        Task { @MainActor in
                            scannedInvite = invite
                        }
                    } else {
                        manualInitialID = value
                        Task { @MainActor in
                            showingManual = true
                        }
                    }
                }
            }
            .sheet(isPresented: $showingManual) {
                AddDeviceView(initialID: manualInitialID, onAdded: {
                    showingManual = false
                    dismiss()
                })
            }
            .sheet(item: $scannedInvite) { invite in
                PairingConnectView(invite: invite) {
                    dismiss()
                }
            }
        }
    }
}

struct FilesFirstShareView: View {
    @Environment(\.dismiss) private var dismiss
    private var store: SyncStore { SyncStore.shared }
    let url: URL
    let onFinished: () -> Void
    @State private var name: String
    @State private var selectedDeviceID: String?
    @State private var showingAddDevice = false
    @State private var working = false
    @State private var errorMessage: String?
    @State private var encryptionPassword = ""
    @State private var defaultsType: String?

    init(url: URL, onFinished: @escaping () -> Void) {
        self.url = url
        self.onFinished = onFinished
        _name = State(initialValue: url.lastPathComponent)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Folder") {
                    TextField("Name", text: $name)
                        .accessibilityIdentifier("files-first-name")
                    LabeledContent("Destination", value: url.path)
                        .font(.caption)
                        .textSelection(.enabled)
                        .accessibilityIdentifier("files-first-destination")
                }
                Section("Sync direction") {
                    Text(syncDirectionExplanation)
                        .foregroundStyle(.secondary)
                }
                Section("Recipient") {
                    ForEach(store.devices) { device in
                        Button {
                            if selectedDeviceID == device.deviceID {
                                selectedDeviceID = nil
                                encryptionPassword = ""
                            } else {
                                selectedDeviceID = device.deviceID
                                encryptionPassword = ""
                            }
                        } label: {
                            HStack {
                                Text(device.displayName)
                                    .foregroundStyle(.primary)
                                Spacer()
                                Image(systemName: selectedDeviceID == device.deviceID ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(selectedDeviceID == device.deviceID ? .indigo : .secondary)
                            }
                        }
                        .accessibilityIdentifier("files-first-device-\(device.deviceID)")
                    }
                    Button {
                        showingAddDevice = true
                    } label: {
                        Label("Add device", systemImage: "plus.viewfinder")
                    }
                    .accessibilityIdentifier("files-first-add-device")
                }
                if let selectedDeviceID, store.devices.first(where: { $0.deviceID == selectedDeviceID })?.isUntrusted == true {
                    Section("Encryption") {
                        SecureField("Password for this untrusted device", text: $encryptionPassword)
                            .accessibilityIdentifier("files-first-untrusted-password")
                        Text("The password is sent only into the encrypted folder configuration for that device.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle("Share this folder?")
            .navigationBarTitleDisplayMode(.inline)
            .interactiveDismissDisabled(working)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button {
                        dismiss()
                        onFinished()
                    } label: {
                        Label("Cancel", systemImage: "xmark")
                    }
                    .accessibilityIdentifier("files-first-cancel")
                    .disabled(working)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        share()
                    } label: {
                        Text(selectedDeviceID == nil ? "Keep local" : "Share")
                    }
                    .accessibilityIdentifier(selectedDeviceID == nil ? "files-first-keep-local" : "files-first-share")
                    .disabled(working || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .sheet(isPresented: $showingAddDevice) {
                AddDeviceView(onAdded: {
                    showingAddDevice = false
                })
            }
            .task {
                if defaultsType == nil {
                    defaultsType = try? await store.folderDefaultType()
                }
            }
        }
    }

    private var syncDirectionExplanation: String {
        guard let type = store.folders.first(where: { $0.path == url.path })?.type ?? defaultsType else {
            return "Folder direction follows this device's current default. You choose recipients explicitly."
        }
        switch type {
        case "sendonly":
            return "New edits and deletions in this folder are sent to devices you choose. Their changes are not pulled back."
        case "receiveonly", "receiveencrypted":
            return "This folder receives changes from devices you choose. Local changes here are not sent back."
        default:
            return "New edits and deletions in this folder sync both ways with devices you choose."
        }
    }

    private func share() {
        working = true
        errorMessage = nil
        Task {
            do {
                if let deviceID = selectedDeviceID {
                    _ = try await store.shareExternalFolder(url: url, name: name, deviceID: deviceID, password: encryptionPassword)
                } else {
                    _ = try await store.addLocalExternalFolder(url: url, name: name)
                }
                working = false
                dismiss()
                onFinished()
            } catch {
                working = false
                errorMessage = error.localizedDescription
            }
        }
    }
}
