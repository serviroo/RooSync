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

private struct PreparedShare: Sendable {
    let fileURL: URL?
    let directory: URL?
    let errorMessage: String?

    func discard() {
        if let directory {
            try? FileManager.default.removeItem(at: directory)
        }
    }
}

private func prepareSharedFile(at sourceURL: URL, suggestedName: String?) -> PreparedShare {
    let directoryName = "roosync-share-\(UUID().uuidString.lowercased())"
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent(directoryName, isDirectory: true)
    do {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let accessed = sourceURL.startAccessingSecurityScopedResource()
        defer {
            if accessed { sourceURL.stopAccessingSecurityScopedResource() }
        }
        let values = try sourceURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .isDirectoryKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true, values.isDirectory != true else {
            throw ShareInboxError.invalidFile
        }
        let sourceName = sourceURL.lastPathComponent
        let name = sourceName.isEmpty ? suggestedName ?? "Shared file" : sourceName
        guard ShareInbox.validFileName(name) else { throw ShareInboxError.invalidFileName }
        let temporary = directory.appendingPathComponent(name)
        try FileManager.default.copyItem(at: sourceURL, to: temporary)
        return PreparedShare(fileURL: temporary, directory: directory, errorMessage: nil)
    } catch {
        try? FileManager.default.removeItem(at: directory)
        return PreparedShare(fileURL: nil, directory: nil, errorMessage: error.localizedDescription)
    }
}

private func prepareSharedData(_ data: Data, suggestedName: String?) -> PreparedShare {
    let directoryName = "roosync-share-\(UUID().uuidString.lowercased())"
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent(directoryName, isDirectory: true)
    do {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let name = suggestedName ?? "Shared file"
        guard ShareInbox.validFileName(name) else { throw ShareInboxError.invalidFileName }
        let temporary = directory.appendingPathComponent(name)
        try data.write(to: temporary)
        return PreparedShare(fileURL: temporary, directory: directory, errorMessage: nil)
    } catch {
        try? FileManager.default.removeItem(at: directory)
        return PreparedShare(fileURL: nil, directory: nil, errorMessage: error.localizedDescription)
    }
}

private func prepareSharedItem(_ value: Any?, suggestedName: String?) -> PreparedShare {
    if let url = value as? URL {
        return prepareSharedFile(at: url, suggestedName: suggestedName)
    }
    if let data = value as? Data {
        return prepareSharedData(data, suggestedName: suggestedName)
    }
    return PreparedShare(fileURL: nil, directory: nil, errorMessage: "Files did not provide a file RooSync can copy.")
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
    private var activeProvider: NSItemProvider?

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
        let fileType = concreteType ?? UTType.data.identifier
        let fallbackType = provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
            ? UTType.fileURL.identifier
            : concreteType ?? UTType.data.identifier
        activeProvider = provider
        let suggestedName = provider.suggestedName
        provider.loadFileRepresentation(forTypeIdentifier: fileType) { [weak self] url, error in
            if let url, error == nil {
                let prepared = prepareSharedFile(at: url, suggestedName: suggestedName)
                Task { @MainActor [weak self] in
                    self?.apply(prepared)
                }
                return
            }
            Task { @MainActor [weak self] in
                self?.loadItemFallback(type: fallbackType)
            }
        }
    }

    private func loadItemFallback(type: String) {
        guard let provider = activeProvider else {
            errorMessage = "Files did not provide a file RooSync can copy."
            return
        }
        let suggestedName = provider.suggestedName
        provider.loadItem(forTypeIdentifier: type, options: nil) { [weak self] value, error in
            let prepared: PreparedShare
            if let error {
                prepared = PreparedShare(fileURL: nil, directory: nil, errorMessage: error.localizedDescription)
            } else {
                prepared = prepareSharedItem(value, suggestedName: suggestedName)
            }
            Task { @MainActor [weak self] in
                self?.apply(prepared)
            }
        }
    }

    private func apply(_ prepared: PreparedShare) {
        activeProvider = nil
        if let errorMessage = prepared.errorMessage {
            self.errorMessage = errorMessage
            return
        }
        guard let url = prepared.fileURL else {
            prepared.discard()
            errorMessage = "Files did not provide a file RooSync can copy."
            return
        }
        temporaryDirectory = prepared.directory
        fileURL = url
        fileName = url.lastPathComponent
    }

    func finish() {
        guard !working else { return }
        activeProvider = nil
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
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.working = false
                    self.finish()
                    self.queuedOperationID = operationID
                }
            } catch {
                await MainActor.run { [weak self] in
                    guard let self else { return }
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
