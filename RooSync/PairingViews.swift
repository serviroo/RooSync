import SwiftUI

struct PairingConnectView: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var store = SyncStore.shared
    @State private var connectError: String?
    @State private var isConnecting = false
    let invite: PairingInvite
    var onConnected: (() -> Void)?

    var body: some View {
        NavigationStack {
            Form {
                Section("Device") {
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
                    Text("Only connect if you expected this exact invite. The other device still has to approve this one in Syncthing, and folders are shared explicitly.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                if let connectError {
                    Section {
                        Text(connectError)
                            .foregroundStyle(.red)
                            .accessibilityIdentifier("invite-connect-error")
                    }
                }
            }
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
                        Label(isConnecting ? "Connecting…" : "Connect", systemImage: "link")
                    }
                    .accessibilityIdentifier("invite-connect")
                    .disabled(isConnecting)
                }
            }
        }
    }

    private func connect() {
        isConnecting = true
        connectError = nil
        Task {
            do {
                try await store.connectInvite(invite)
                dismiss()
                onConnected?()
            } catch {
                connectError = error.localizedDescription
                isConnecting = false
            }
        }
    }
}

struct ShareTailscaleInviteButton: View {
    @StateObject private var store = SyncStore.shared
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
