import UIKit
import SwiftUI
import UniformTypeIdentifiers

@objc(ShareViewController)
final class ShareViewController: UIViewController {
    private let model = ShareExtensionModel()

    override func viewDidLoad() {
        super.viewDidLoad()
        let host = UIHostingController(rootView: ShareExtensionView(model: model) { [weak self] in
            self?.model.finish()
            self?.extensionContext?.completeRequest(returningItems: nil)
        })
        addChild(host)
        host.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
        host.didMove(toParent: self)
        model.load(from: extensionContext)
    }
}

@MainActor
@Observable
final class ShareExtensionModel {
    var folders: [SharedFolderSnapshot] = []
    var fileURL: URL?
    var fileName = ""
    var errorMessage: String?
    var queuedOperationID: String?
    var working = false
    private var temporaryDirectory: URL?

    func load(from context: NSExtensionContext?) {
        folders = (SharedSnapshotStore.loadWidgetSnapshot()?.folders ?? []).filter { !$0.paused && $0.type != "receiveonly" && $0.type != "receiveencrypted" }
        let inputItems = context?.inputItems ?? []
        guard inputItems.count == 1,
              let item = inputItems.first as? NSExtensionItem,
              let attachments = item.attachments, attachments.count == 1,
              let provider = attachments.first else {
            errorMessage = "Share one file at a time into RooSync."
            return
        }
        let abstractTypes: Set<String> = [UTType.fileURL.identifier, UTType.data.identifier, UTType.item.identifier, UTType.content.identifier]
        let concreteType = provider.registeredTypeIdentifiers.first { !abstractTypes.contains($0) }
        let type = provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
            ? UTType.fileURL.identifier
            : concreteType ?? UTType.data.identifier
        provider.loadItem(forTypeIdentifier: type, options: nil) { value, error in
            var preparedURL: URL?
            var preparedDirectory: URL?
            var createdDirectory: URL?
            var preparationError: String?
            if let error {
                preparationError = error.localizedDescription
            } else {
                do {
                    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("roosync-share-\(UUID().uuidString.lowercased())", isDirectory: true)
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                    createdDirectory = directory
                    if let url = value as? URL {
                        let accessed = url.startAccessingSecurityScopedResource()
                        defer {
                            if accessed { url.stopAccessingSecurityScopedResource() }
                        }
                        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .isDirectoryKey])
                        guard values.isRegularFile == true, values.isSymbolicLink != true, values.isDirectory != true else {
                            throw ShareInboxError.invalidFile
                        }
                        let temporary = directory.appendingPathComponent(url.lastPathComponent)
                        try FileManager.default.copyItem(at: url, to: temporary)
                        preparedURL = temporary
                        preparedDirectory = directory
                    } else if let data = value as? Data {
                        let name = provider.suggestedName ?? "Shared file"
                        guard ShareInbox.validFileName(name) else { throw ShareInboxError.invalidFileName }
                        let temporary = directory.appendingPathComponent(name)
                        try data.write(to: temporary, options: .withoutOverwriting)
                        preparedURL = temporary
                        preparedDirectory = directory
                    } else {
                        preparationError = "Files did not provide a file RooSync can copy."
                        try? FileManager.default.removeItem(at: directory)
                    }
                } catch {
                    preparationError = error.localizedDescription
                    if let createdDirectory { try? FileManager.default.removeItem(at: createdDirectory) }
                    preparedURL = nil
                    preparedDirectory = nil
                }
            }
            Task { @MainActor in
                if let preparationError {
                    self.errorMessage = preparationError
                    return
                }
                guard let url = preparedURL else {
                    self.errorMessage = "Files did not provide a file RooSync can copy."
                    return
                }
                self.temporaryDirectory = preparedDirectory
                self.fileURL = url
                self.fileName = url.lastPathComponent
            }
        }
    }

    func finish() {
        guard !working else { return }
        if let temporaryDirectory {
            try? FileManager.default.removeItem(at: temporaryDirectory)
            self.temporaryDirectory = nil
        }
    }

    func queue(to folder: SharedFolderSnapshot) {
        guard let fileURL, queuedOperationID == nil, !working else { return }
        working = true
        errorMessage = nil
        Task.detached {
            let accessed = fileURL.startAccessingSecurityScopedResource()
            defer {
                if accessed { fileURL.stopAccessingSecurityScopedResource() }
            }
            do {
                let operationID = try ShareInbox.queueFile(at: fileURL, folderID: folder.id, folderPath: folder.path)
                await MainActor.run {
                    self.working = false
                    self.finish()
                    self.queuedOperationID = operationID
                }
            } catch {
                await MainActor.run {
                    self.errorMessage = error.localizedDescription
                    self.working = false
                }
            }
        }
    }
}

struct ShareExtensionView: View {
    let model: ShareExtensionModel
    let done: () -> Void

    var body: some View {
        NavigationStack {
            Group {
                if model.queuedOperationID != nil {
                    VStack(spacing: 16) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 48))
                            .foregroundStyle(.green)
                        Text("Queued in RooSync")
                            .font(.title2.weight(.semibold))
                        Text("\(model.fileName) will be copied the next time RooSync opens.")
                            .multilineTextAlignment(.center)
                            .foregroundStyle(.secondary)
                        Button("Done", action: done)
                            .buttonStyle(.borderedProminent)
                            .accessibilityIdentifier("share-extension-done")
                    }
                    .padding()
                } else {
                    List {
                        if let errorMessage = model.errorMessage {
                            Section {
                                Text(errorMessage)
                                    .foregroundStyle(.red)
                                    .accessibilityIdentifier("share-extension-error")
                            }
                        }
                        Section(model.fileName.isEmpty ? "File" : model.fileName) {
                            if model.folders.isEmpty {
                                Text("Open RooSync once so its writable folders are available here.")
                                    .foregroundStyle(.secondary)
                            }
                            ForEach(model.folders, id: \.id) { folder in
                                Button {
                                    model.queue(to: folder)
                                } label: {
                                    HStack {
                                        Label(folder.label, systemImage: "folder")
                                        Spacer()
                                        if model.working { ProgressView() }
                                    }
                                }
                                .disabled(model.fileURL == nil || model.working)
                                .accessibilityIdentifier("share-extension-folder-\(folder.id)")
                            }
                        }
                    }
                }
            }
            .navigationTitle("Add to RooSync")
            .navigationBarTitleDisplayMode(.inline)
            .interactiveDismissDisabled(model.working)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", action: done)
                        .accessibilityIdentifier("share-extension-cancel")
                        .disabled(model.working)
                }
            }
        }
    }
}
