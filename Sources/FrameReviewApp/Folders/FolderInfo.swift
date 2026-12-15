import AppKit
import SwiftUI

extension Workspace {
    func showFolderInfo(_ location: FolderBrowserLocation, in window: ReviewWindow) {
        guard !hasReviewModal, !isQuitting else { return }
        Task {
            do {
                let reference = location.reference
                let lease = try await access.openBrowseFolder(reference, within: location.authorization ?? reference)
                let values = try await Task.detached(priority: .userInitiated) {
                    try FolderInfoSnapshot(lease.url)
                }.value
                guard !hasReviewModal, !isQuitting, reviewWindow(for: window)?.isVisible == true else { return }
                folderActionPrompt = FolderActionPrompt(window: window, source: lease, kind: .info(values))
            } catch {
                if !isQuitting { notice = "Couldn’t get info for “\(location.reference.name)”. \(error.localizedDescription)" }
            }
        }
    }
}

struct FolderInfoSnapshot: Sendable {
    let created: Date?
    let modified: Date?
    let isVolume: Bool
    let capacity: Int?
    let available: Int?

    init(_ url: URL) throws {
        let values = try url.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey,
            .isVolumeKey, .volumeTotalCapacityKey, .volumeAvailableCapacityKey])
        created = values.creationDate
        modified = values.contentModificationDate
        isVolume = values.isVolume == true
        capacity = values.volumeTotalCapacity
        available = values.volumeAvailableCapacity
    }
}

struct FolderInfoSheet: View {
    let lease: FolderLease
    let values: FolderInfoSnapshot
    @Environment(\.dismiss) private var dismiss
    @State private var size = "Calculating…"

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(nsImage: NSWorkspace.shared.icon(forFile: lease.url.path))
                    .resizable().aspectRatio(contentMode: .fit)
                    .frame(width: 40, height: 40).accessibilityHidden(true)
                Text(verbatim: lease.url.lastPathComponent.isEmpty ? "/" : lease.url.lastPathComponent).font(.headline)
            }
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 7) {
                row("Kind", values.isVolume ? "Volume" : "Folder")
                if !values.isVolume { row("Size", size) }
                row("Where", lease.url.path)
                if let created = values.created { row("Created", created.formatted(date: .abbreviated, time: .shortened)) }
                if let modified = values.modified { row("Modified", modified.formatted(date: .abbreviated, time: .shortened)) }
                if values.isVolume {
                    if let capacity = values.capacity { row("Capacity", capacity.formatted(.byteCount(style: .file))) }
                    if let available = values.available { row("Available", available.formatted(.byteCount(style: .file))) }
                }
            }
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 370)
        .task {
            guard !values.isVolume else { return }
            let worker = Task.detached(priority: .utility) { Self.folderSize(lease) }
            let bytes = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
            if !Task.isCancelled { size = bytes?.formatted(.byteCount(style: .file)) ?? "Unavailable" }
        }
    }

    private func row(_ label: String, _ value: String) -> some View {
        GridRow(alignment: .firstTextBaseline) {
            Text(label).foregroundStyle(.secondary)
            Text(verbatim: value).textSelection(.enabled).lineLimit(2).truncationMode(.middle)
        }
    }

    private nonisolated static func folderSize(_ lease: FolderLease) -> Int64? {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .isVolumeKey, .fileSizeKey]
        var complete = true
        guard let entries = FileManager.default.enumerator(at: lease.url, includingPropertiesForKeys: Array(keys),
                errorHandler: { _, _ in complete = false; return false }) else { return nil }
        var bytes: Int64 = 0
        for case let url as URL in entries {
            guard !Task.isCancelled, let values = try? url.resourceValues(forKeys: keys) else { return nil }
            if values.isVolume == true { entries.skipDescendants() }
            if values.isRegularFile == true, values.isSymbolicLink != true { bytes += Int64(values.fileSize ?? 0) }
        }
        return complete ? bytes : nil
    }
}
