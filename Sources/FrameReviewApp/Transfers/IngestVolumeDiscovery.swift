import AppKit
import DiskArbitration
import Foundation
import IOKit.storage

struct IngestMountedVolume: Identifiable, Sendable, Equatable {
    let url: URL
    let name: String
    let kind: IngestMountedVolumeKind

    var id: String { url.standardizedFileURL.path }
}

enum IngestMountedVolumeKind: Sendable, Equatable {
    case card, drive

    var symbol: String { self == .card ? "sdcard" : "externaldrive" }
    var label: String { self == .card ? "Memory card" : "Drive" }

    fileprivate init(url: URL, session: DASession?) {
        guard let session, let disk = DADiskCreateFromVolumePath(nil, session, url as CFURL) else {
            self = .drive
            return
        }
        let description = DADiskCopyDescription(disk) as? [String: Any]
        let deviceProtocol = description?[kDADiskDescriptionDeviceProtocolKey as String] as? String
        self = deviceProtocol == kIOPropertyPhysicalInterconnectTypeSecureDigital || Self.hasCardCharacteristics(disk)
            ? .card : .drive
    }

    private static func hasCardCharacteristics(_ disk: DADisk) -> Bool {
        let media = DADiskCopyIOMedia(disk)
        guard media != 0 else { return false }
        defer { IOObjectRelease(media) }
        // Some readers expose card information in their storage driver rather than the volume description.
        let options = IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents)
        let properties = IORegistryEntrySearchCFProperty(
            media, kIOServicePlane, kIOPropertyCardCharacteristicsKey as CFString, nil, options
        ) as? [String: Any]
        return properties?.isEmpty == false
    }
}

protocol IngestVolumeProbing: Sendable {
    func mountedURLs() async -> [URL]
    func volume(at url: URL) async -> IngestMountedVolume?
}

/// Keep device queries and filesystem access off the main actor, using one disk session.
private actor SystemIngestVolumeProbe: IngestVolumeProbing {
    private lazy var session = DASessionCreate(nil)

    func mountedURLs() -> [URL] {
        FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: .skipHiddenVolumes) ?? []
    }

    func volume(at url: URL) -> IngestMountedVolume? {
        let keys: Set<URLResourceKey> = [
            .volumeURLKey, .volumeNameKey, .volumeIsEjectableKey, .volumeIsInternalKey, .volumeIsLocalKey, .volumeIsRemovableKey
        ]
        guard !Task.isCancelled, let values = try? url.resourceValues(forKeys: keys), values.volumeIsLocal == true,
              values.volume?.standardizedFileURL.path == url.standardizedFileURL.path else { return nil }
        var kind = IngestMountedVolumeKind(url: url, session: session)
        // Some USB readers identify a camera card as generic removable storage.
        if kind == .drive, values.volumeIsRemovable == true {
            var directory: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.appending(path: "DCIM").path, isDirectory: &directory),
               directory.boolValue { kind = .card }
        }
        guard kind == .card || values.volumeIsRemovable == true || values.volumeIsInternal == false
                || (values.volumeIsInternal == nil && values.volumeIsEjectable == true) else { return nil }
        return IngestMountedVolume(url: url, name: values.volumeName ?? url.lastPathComponent, kind: kind)
    }
}

/// Mount notifications are ordered. Only an open Ingest needs the full list of volumes.
@MainActor
final class IngestVolumeDiscovery {
    private let probe: any IngestVolumeProbing
    private let editing: @MainActor () -> Bool
    private var seen = Set<String>()
    private var changedDuringListing = Set<String>()
    private var pending: [URL] = []
    private var volumes: [String: IngestMountedVolume] = [:]
    private(set) var listing: Task<Void, Never>?
    private(set) var reading: Task<Void, Never>?

    init(probe: any IngestVolumeProbing = SystemIngestVolumeProbe(), editing: @escaping @MainActor () -> Bool = {
        let window = NSApp?.keyWindow
        return window?.firstResponder is NSTextView || window?.attachedSheet != nil
            || window?.sheetParent != nil || NSApp?.modalWindow != nil
    }) {
        self.probe = probe
        self.editing = editing
    }

    func mounted(_ url: URL, in workspace: Workspace) {
        guard url.isFileURL else { return }
        let url = url.standardizedFileURL
        guard seen.insert(url.path).inserted else { return }
        if listing != nil { changedDuringListing.insert(url.path) }
        guard workspace.ingestDraft != nil || canPrompt(workspace) else { return }
        pending.append(url)
        readNext(in: workspace)
    }

    func unmounted(_ url: URL, in workspace: Workspace) {
        guard url.isFileURL else { return }
        let path = url.standardizedFileURL.path
        seen.remove(path)
        if listing != nil { changedDuringListing.insert(path) }
        let interrupted = pending.first?.path == path
        if interrupted {
            reading?.cancel()
            reading = nil
        }
        pending.removeAll { $0.path == path }
        volumes[path] = nil
        if let draft = workspace.ingestDraft {
            workspace.ingestVolumeDidUnmount(at: url, in: draft)
            if draft.ingestMountedVolumes.contains(where: { $0.id == path }) {
                draft.ingestMountedVolumes.removeAll { $0.id == path }
                workspace.updateIngestCardAccess(draft, suggestSource: false)
            }
        }
        if interrupted { readNext(in: workspace) }
    }

    /// Finder can change just the display name or move the mount point. Neither is a new insertion.
    func renamed(_ event: NSWorkspace.DidRenameVolumeMessage, in workspace: Workspace) {
        let old = event.oldVolumeURL.standardizedFileURL
        let url = event.volumeURL.standardizedFileURL
        guard old.isFileURL, url.isFileURL else { return }
        let previous = volumes[old.path]
        if old.path != url.path {
            unmounted(old, in: workspace)
            guard !seen.contains(url.path) else { return }
            guard let draft = workspace.ingestDraft else {
                seen.insert(url.path)
                return
            }
            if previous?.kind == .card && draft.cardSelection == .soleCard { draft.cardSelection = .manual }
            // Only a rename that overtook the initial read needs a new probe.
            guard previous != nil else {
                mounted(url, in: workspace)
                return
            }
            seen.insert(url.path)
            if listing != nil { changedDuringListing.insert(url.path) }
        }
        guard let previous else { return }
        volumes[url.path] = IngestMountedVolume(url: url, name: event.localizedVolumeName, kind: previous.kind)
        if listing == nil && pending.isEmpty { publish(in: workspace, suggestSource: false) }
    }

    func loadInitialList(in workspace: Workspace) {
        guard listing == nil, let draft = workspace.ingestDraft else { return }
        // A mount can have triggered this list or arrived while the list was being read.
        // Live events take precedence over this one-time snapshot, including disconnections.
        changedDuringListing = Set(pending.map(\.path)).union(volumes.keys)
        listing = Task { [weak self, weak workspace, weak draft, probe] in
            let urls = await probe.mountedURLs()
            guard !Task.isCancelled, let self, let workspace, let draft, workspace.dialog === draft else { return }
            listing = nil
            for url in urls.map(\.standardizedFileURL) where url.isFileURL && changedDuringListing.insert(url.path).inserted {
                seen.insert(url.path)
                pending.append(url)
            }
            changedDuringListing.removeAll()
            readNext(in: workspace)
        }
    }

    func cancel() {
        listing?.cancel()
        reading?.cancel()
        listing = nil
        reading = nil
        pending.removeAll()
        volumes.removeAll()
        changedDuringListing.removeAll()
        // Keep seen paths until unmount so a duplicate notification cannot reopen a dismissed prompt.
    }

    private func canPrompt(_ workspace: Workspace) -> Bool {
        workspace.preferences.opensIngestForMemoryCards && workspace.dialog == nil && workspace.canBeginIngest && !editing()
    }

    private func readNext(in workspace: Workspace) {
        guard reading == nil else { return }
        guard let url = pending.first else {
            if listing == nil { publish(in: workspace) }
            return
        }
        reading = Task { [weak self, weak workspace, probe] in
            let volume = await probe.volume(at: url)
            guard !Task.isCancelled, let self, let workspace else { return }
            reading = nil
            pending.removeFirst()
            if let volume {
                volumes[url.path] = volume
                if volume.kind == .card, canPrompt(workspace) { workspace.beginIngest(card: url) }
            }
            readNext(in: workspace)
        }
    }

    private func publish(in workspace: Workspace, suggestSource: Bool = true) {
        guard let draft = workspace.ingestDraft else {
            volumes.removeAll()
            return
        }
        let rows = volumes.values.sorted {
            if $0.kind != $1.kind { return $0.kind == .card }
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
        guard rows != draft.ingestMountedVolumes else { return }
        draft.ingestMountedVolumes = rows
        workspace.updateIngestCardAccess(draft, suggestSource: suggestSource && !editing())
    }

    isolated deinit {
        listing?.cancel()
        reading?.cancel()
    }
}
