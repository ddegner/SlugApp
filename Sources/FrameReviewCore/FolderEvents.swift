import CoreServices
import Foundation

/// Watches a directory only while the caller holds its security scope.
public final class FolderEvents {
    public enum Change: Equatable, Sendable {
        case fullScan
        case files(Set<String>)

        public func including(_ other: Self) -> Self {
            guard case let .files(current) = self, case let .files(additional) = other else { return .fullScan }
            let names = current.union(additional)
            return names.count <= 256 ? .files(names) : .fullScan
        }
    }

    struct Event {
        let path: String
        let flags: FSEventStreamEventFlags
        let fileID: UInt64?
    }

    private final class Handler: @unchecked Sendable {
        let roots: Set<String>
        let includingSubfolders: Bool
        let notify: @Sendable (Change) -> Void

        init(folder: URL, includingSubfolders: Bool, notify: @escaping @Sendable (Change) -> Void) {
            roots = [folder.path, folder.resolvingSymlinksInPath().path]
            self.includingSubfolders = includingSubfolders
            self.notify = notify
        }

        func receive(count: Int, paths: UnsafeMutableRawPointer, flags: UnsafePointer<FSEventStreamEventFlags>) {
            guard count <= 1024 else { notify(.fullScan); return }
            let entries = Unmanaged<NSArray>.fromOpaque(paths).takeUnretainedValue()
            guard entries.count == count else { notify(.fullScan); return }
            var events: [Event] = []
            events.reserveCapacity(count)
            for index in 0..<count {
                guard let entry = entries[index] as? [String: Any], let path = entry["path"] as? String else {
                    notify(.fullScan)
                    return
                }
                events.append(Event(path: path, flags: flags[index], fileID: (entry["fileID"] as? NSNumber)?.uint64Value))
            }
            if let change = FolderEvents.classify(events, roots: roots, includingSubfolders: includingSubfolders) {
                notify(change)
            }
        }
    }

    private var stream: FSEventStreamRef?

    public convenience init?(folder: URL, notify: @escaping @Sendable () -> Void) {
        self.init(folder: folder) { _ in notify() }
    }

    public init?(folder: URL, includingSubfolders: Bool = false,
                 since eventID: FSEventStreamEventId = FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
                 notify: @escaping @Sendable (Change) -> Void) {
        let handler = Handler(folder: folder, includingSubfolders: includingSubfolders, notify: notify)
        let paths = includingSubfolders ? handler.roots.sorted() : [folder.path]
        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passUnretained(handler).toOpaque(),
            retain: { pointer in
                guard let pointer else { return nil }
                _ = Unmanaged<Handler>.fromOpaque(pointer).retain()
                return pointer
            },
            release: { pointer in
                if let pointer { Unmanaged<Handler>.fromOpaque(pointer).release() }
            },
            copyDescription: nil
        )
        let flags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagWatchRoot
                | kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagUseExtendedData
        )
        let stream = withExtendedLifetime(handler) {
            FSEventStreamCreate(
                kCFAllocatorDefault,
                { _, info, count, paths, flags, _ in
                    guard let info else { return }
                    Unmanaged<Handler>.fromOpaque(info).takeUnretainedValue().receive(count: count, paths: paths, flags: flags)
                },
                &context, paths as CFArray, eventID, 0.3, flags
            )
        }
        guard let stream else { return nil }
        FSEventStreamSetDispatchQueue(stream, DispatchQueue(label: "com.degner.framereview.folder-events"))
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            return nil
        }
        self.stream = stream
    }

    static func classify(_ events: [Event], roots: Set<String>, includingSubfolders: Bool = false) -> Change? {
        let fullScanFlags = FSEventStreamEventFlags(
            kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped
                | kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagEventIdsWrapped
                | kFSEventStreamEventFlagRootChanged | kFSEventStreamEventFlagMount | kFSEventStreamEventFlagUnmount
        )
        let rename = FSEventStreamEventFlags(kFSEventStreamEventFlagItemRenamed)
        let hardlink = FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsHardlink | kFSEventStreamEventFlagItemIsLastHardlink)
        let prefixes = roots.map { $0.hasSuffix("/") ? $0 : $0 + "/" }.sorted { $0.count > $1.count }
        var names = Set<String>()
        var renamePaths: [UInt64: Set<String>] = [:]
        for event in events {
            // Finishing a replay can name the watched root without changing the directory.
            if event.flags == FSEventStreamEventFlags(kFSEventStreamEventFlagHistoryDone) { continue }
            if event.flags & fullScanFlags != 0 || roots.contains(event.path) { return .fullScan }
            // A path spelling outside the watched root may indicate a changed directory or mount.
            guard let prefix = prefixes.first(where: { event.path.hasPrefix($0) }) else {
                return .fullScan
            }
            if event.flags & hardlink != 0 { return .fullScan }
            let leaf = event.path.dropFirst(prefix.count)
            guard !leaf.isEmpty else { return .fullScan }
            if includingSubfolders {
                // A one-sided rename can move a whole directory out of an excluded path.
                if event.flags & rename != 0 || event.flags == 0 { return .fullScan }
                let components = leaf.split(separator: "/")
                guard let last = components.last, !last.hasPrefix("."),
                      !components.dropLast().contains(where: { PhotoLibrary.excludesReviewSubdirectory(String($0)) }) else {
                    continue
                }
                if event.flags & FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsDir) != 0 {
                    if !PhotoLibrary.excludesReviewSubdirectory(String(last)) { return .fullScan }
                } else if PhotoFile.Kind.from(extension: (String(last) as NSString).pathExtension) != nil {
                    return .fullScan
                }
                continue
            }
            let isRelevant = !leaf.contains("/") && !leaf.hasPrefix(".")
                && PhotoFile.Kind.from(extension: (String(leaf) as NSString).pathExtension) != nil
            if event.flags & rename != 0 {
                guard let fileID = event.fileID, fileID != 0 else { return .fullScan }
                renamePaths[fileID, default: []].insert(String(leaf))
            }
            if isRelevant { names.insert(String(leaf)) }
        }
        // File IDs let paired renames refresh both stems. A one-sided rename may hide another name.
        guard renamePaths.values.allSatisfy({ $0.count == 2 }), names.count <= 256 else {
            return .fullScan
        }
        return names.isEmpty ? nil : .files(names)
    }

    deinit {
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
    }
}
