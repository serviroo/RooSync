import SwiftUI

struct PairingConnectView: View {
    @Environment(\.dismiss) private var dismiss
    private var store: SyncStore { SyncStore.shared }
    @State private var connectError: String?
    @State private var isConnecting = false
    @State private var existingDeviceWarning: String?
    @State private var warningPreflightDone = false
    @State private var preflightError: String?
    @State private var isLoadingPreflight = false
    @State private var connected = false
    let invite: PairingInvite
    var showsFolderPicker = true
    var onConnected: (() -> Void)?

    var body: some View {
        NavigationStack {
            if connected {
                DeviceFolderPicker(deviceID: invite.id, name: invite.fingerprint) {
                    dismiss()
                    onConnected?()
                }
            } else {
                reviewForm
            }
        }
    }

    private var reviewForm: some View {
        Form {
                Section("Device") {
                    if let inviteName {
                        LabeledContent("Name", value: inviteName)
                            .accessibilityIdentifier("invite-name")
                    }
                    LabeledContent("Fingerprint", value: invite.fingerprint)
                        .accessibilityIdentifier("invite-fingerprint")
                    Text(invite.id)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    LabeledContent("Tailnet address", value: invite.endpoint)
                        .font(.subheadline.monospaced())
                        .accessibilityIdentifier("invite-endpoint")
                }
                Section {
                    Text("Only connect if you expected this exact invite. Next, approve this iPhone on \(inviteName ?? "the other device"). Folders are shared explicitly after approval.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                if let existingDeviceWarning {
                    Section {
                        Text(existingDeviceWarning)
                            .font(.footnote)
                            .foregroundStyle(.orange)
                            .accessibilityIdentifier("invite-existing-device-warning")
                    }
                }
                if let preflightError {
                    Section {
                        Text(preflightError)
                            .foregroundStyle(.red)
                            .accessibilityIdentifier("invite-preflight-error")
                        Button {
                            Task { await loadExistingDeviceWarning() }
                        } label: {
                            Label("Try again", systemImage: "arrow.clockwise")
                        }
                        .accessibilityIdentifier("invite-preflight-retry")
                        .disabled(isLoadingPreflight)
                    }
                }
                if let connectError {
                    Section {
                        Text(connectError)
                            .foregroundStyle(.red)
                            .accessibilityIdentifier("invite-connect-error")
                    }
                }
            }
            .task { await loadExistingDeviceWarning() }
            .navigationTitle("Connect with this device?")
            .navigationBarTitleDisplayMode(.inline)
            .interactiveDismissDisabled(isConnecting)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button {
                        dismiss()
                    } label: {
                        Label("Cancel", systemImage: "xmark")
                    }
                    .accessibilityIdentifier("invite-cancel")
                    .disabled(isConnecting)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        connect()
                    } label: {
                        Text(isConnecting ? "Connecting…" : "Connect")
                    }
                    .accessibilityIdentifier("invite-connect")
                    .disabled(isConnecting || !warningPreflightDone)
                }
            }
    }

    private var inviteName: String? {
        let canonical = SyncStore.canonicalDeviceID(invite.id)
        if let paired = store.devices.first(where: { SyncStore.canonicalDeviceID($0.deviceID) == canonical }) {
            return paired.displayName
        }
        return store.connectableNames[canonical]
    }

    private func loadExistingDeviceWarning() async {
        guard !isLoadingPreflight else { return }
        isLoadingPreflight = true
        defer { isLoadingPreflight = false }
        warningPreflightDone = false
        preflightError = nil
        existingDeviceWarning = nil
        let canonical = SyncStore.canonicalDeviceID(invite.id)
        let configs: [DeviceConfigurationRecord]
        do {
            configs = try await store.existingDeviceConfigurations()
        } catch {
            let reason = error.localizedDescription
            preflightError = String(localized: "Could not check the existing device entry: \(reason). Try again before connecting.")
            return
        }
        for config in configs {
            guard SyncStore.canonicalDeviceID(config.deviceID) == canonical else { continue }
            var facts: [String] = []
            if config.autoAcceptFolders {
                facts.append("auto-accept folders is ON for this existing device, so folders it offers may be accepted automatically")
            }
            if config.introducer {
                facts.append("introducer is ON for this existing device, so devices it introduces are added automatically")
            }
            if !facts.isEmpty {
                existingDeviceWarning = "This device is already configured: " + facts.joined(separator: "; ") + ". Pairing never shares a folder by itself."
            }
            warningPreflightDone = true
            return
        }
        warningPreflightDone = true
    }

    private func connect() {
        isConnecting = true
        connectError = nil
        Task {
            do {
                try await store.connectInvite(invite)
                isConnecting = false
                if showsFolderPicker {
                    connected = true
                } else {
                    dismiss()
                    onConnected?()
                }
            } catch {
                connectError = error.localizedDescription
                isConnecting = false
            }
        }
    }
}

struct ShareTailscaleInviteButton: View {
    private var store: SyncStore { SyncStore.shared }
    @State private var inviteURL: String?
    @State private var generationError: String?
    @State private var isGenerating = false
    @State private var showingInvite = false

    var body: some View {
        Button {
            generate()
        } label: {
            Label("Share Tailscale invite", systemImage: "link.badge.plus")
                .font(.subheadline)
        }
        .accessibilityIdentifier("share-tailscale-invite")
        .disabled(isGenerating)
        .sheet(isPresented: $showingInvite) {
            NavigationStack {
                Form {
                    if let inviteURL {
                        Section("Your Tailscale invite") {
                            Text(inviteURL)
                                .font(.caption.monospaced())
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityIdentifier("tailscale-invite-link")
                            ShareLink(item: inviteURL) {
                                Label("Share invite link", systemImage: "square.and.arrow.up")
                            }
                        }
                        Section {
                            Text("The invite contains only your Syncthing device ID and tailnet address. The other device still has to approve this one in Syncthing, and folders are shared explicitly.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                    if let generationError {
                        Section {
                            Text(generationError)
                                .foregroundStyle(.red)
                                .accessibilityIdentifier("tailscale-invite-error")
                        }
                    }
                }
                .navigationTitle("Tailscale invite")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { showingInvite = false }
                    }
                }
            }
            .presentationDetents([.medium])
        }
    }

    private func generate() {
        isGenerating = true
        generationError = nil
        inviteURL = nil
        Task {
            do {
                let invite = try await store.tailscaleInvite()
                inviteURL = invite.url
            } catch {
                generationError = error.localizedDescription
            }
            isGenerating = false
            showingInvite = true
        }
    }
}
