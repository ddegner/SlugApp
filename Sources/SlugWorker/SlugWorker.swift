import Foundation
import Dispatch
import Synchronization
import SlugWire
import FrameReviewMetadata

/// One instance per SSH process. The writer lock is held for this session only.
public final class SlugWorker {
    // Keep issued handles with the visit that obtained them. All visits share
    // the same journal, active operation and synchronous command loop.
    private final class Visit {
        var directory: Directory
        var issued = [String: RemotePhoto]()
        var issuedChildren: [String]?
        var issuedFolders = IssuedFolders()
        var destinations = [UUID: (RemoteCopyParent, Directory)]()
        var folderSize: FolderSizeScan?
        var tree: DirectoryTree?
        var scanning: DirectoryTree?

        init(_ directory: Directory) { self.directory = directory }
    }
    private let root: Directory
    private let journal: Journal
    private var visit: Visit
    private var visits = [UUID: Visit]()
    private var writing: Visit?

    private var directory: Directory {
        get { visit.directory }
        set { visit.directory = newValue }
    }
    var listingCount: Int { directory.listingCount }
    private final class MetadataJob {
        enum Replies { case finalOnly, progress, template }
        typealias Plan = (Directory, RemotePhoto, Int) throws -> [Directory.Change]

        let photos: [RemotePhoto]
        let replies: Replies
        let plan: Plan
        let log: MetadataLog?
        var checking = false
        var progress: RemoteMetadataProgress
        var record: Receipt

        init(photos: [RemotePhoto], replies: Replies, plan: @escaping Plan, log: MetadataLog?, record: Receipt) {
            self.photos = photos
            self.replies = replies
            self.plan = plan
            self.log = log
            self.record = record
            progress = RemoteMetadataProgress(job: record.result.job)
        }
    }
    private var activeFolder: ServerFolderJob?
    private var activeCopy: ServerCopyJob?
    private var activeUpload: ServerUploadJob?
    private var activeMetadata: MetadataJob?
    private var ready = false
    private let displayName: String

    public init(root: URL, expected: String, state: URL) throws {
        let folder = try Directory(root: root, expected: expected, path: [])
        self.root = folder
        visit = Visit(folder)
        displayName = root.lastPathComponent
        journal = try Journal(url: state, directory: folder)
    }

    private func photo(_ id: String) throws -> RemotePhoto {
        guard let value = visit.issued[id] else { throw XMPStoreError.sourceChanged }
        return value
    }

    private func owner(_ photo: RemotePhoto) throws -> Directory {
        if let tree = visit.tree { return try tree.owner(of: photo) }
        guard photo.relativeFolder.isEmpty else { throw XMPStoreError.sourceChanged }
        return directory
    }

    /// Resolve IDs and folder ownership on the command thread. Only immutable
    /// rows and pinned handles cross threads. Join before the next command so
    /// a save or folder change can never race these reads.
    private func readBatch<Value: Sendable>(
        _ photos: [RemotePhoto], parallelism: Int,
        read: @Sendable (RemotePhoto, Result<PhotoReader, Error>) -> Value?
    ) -> [String: Value] {
        let work = photos.map { photo in
            (photo, Result { PhotoReader(handle: try owner(photo).handle) })
        }
        let count = min(parallelism, work.count)
        let results = Mutex([String: Value]())
        DispatchQueue.concurrentPerform(iterations: count) { lane in
            for index in stride(from: lane, to: work.count, by: count) {
                let (photo, reader) = work[index]
                if let value = read(photo, reader) {
                    results.withLock { $0[photo.id] = value }
                }
            }
        }
        return results.withLock { $0 }
    }

    public func execute(_ command: RemoteCommand) throws -> RemoteReply {
        switch command {
        case .visit(let id, let request):
            guard ready else { throw RemoteError("Connect before browsing.") }
            let original = visit
            defer { visit = original }
            if let existing = visits[id] {
                visit = existing
            } else {
                switch request {
                case .list, .listTree: break
                default: throw RemoteError("Reopen the original folder.")
                }
                guard visits.count < 16 else { throw RemoteError("Finish an earlier folder before opening another.") }
                visit = Visit(root)
                visits[id] = visit
            }
            return try executeHere(request)
        case .releaseVisit(let id):
            guard ready else { throw RemoteError("Connect before browsing.") }
            if let id {
                guard let old = visits[id], old !== writing else { throw RemoteError("Check the previous job.") }
                visits[id] = nil
            } else {
                guard visit !== writing else { throw RemoteError("Check the previous job.") }
                visit = Visit(root)
            }
            return .ok
        default:
            return try executeHere(command, allowGreeting: true)
        }
    }

    private func executeHere(_ command: RemoteCommand, allowGreeting: Bool = false) throws -> RemoteReply {
        try directory.confirm()
        if case .hello(let version, let build) = command {
            guard allowGreeting else { throw RemoteError("Invalid greeting.") }
            visits.removeAll()
            writing = nil
            ready = false
            guard version == SlugWire.version, build == SlugWire.build else {
                throw RemoteError("This worker is build \(SlugWire.build). Install the matching Slug app and server together.")
            }
            activeMetadata = nil
            activeFolder = nil
            visit.issuedFolders = IssuedFolders()
            activeCopy = nil
            activeUpload = nil
            visit.destinations.removeAll()
            visit.folderSize = nil
            visit.scanning = nil
            ready = true
            return .hello(RemoteHello(root: directory.rootID, name: displayName, writable: journal.writable))
        }
        guard ready else { throw RemoteError("Connect before browsing.") }
        defer {
            if activeMetadata == nil && activeCopy == nil && activeFolder == nil && activeUpload == nil {
                writing = nil
            } else if writing == nil {
                writing = visit
            }
        }
        if let writing {
            switch command {
            case .save, .writeMetadata, .beginTemplate, .beginCopy, .beginUpload, .beginDuplicate, .beginRename, .beginTrash, .restoreTrash,
                 .beginFolder, .undo:
                throw RemoteError("Finish or stop the current job first.")
            case .list, .listTree, .watch:
                if writing === visit { throw RemoteError("Finish or stop the current job first.") }
            case .continueCopy, .uploadChunk, .continueTemplate, .outcome:
                guard writing === visit else { throw RemoteError("Check the original folder.") }
            case .resumeHistory:
                throw RemoteError("Finish or stop the current job first.")
            default: break
            }
        }
        switch command {
        case .hello, .visit, .releaseVisit: throw RemoteError("Invalid greeting.")
        case .ping: return .ok
        case .folderChildren(let path):
            // Disclosure must leave the current photo IDs, watch and copy destination intact.
            let folder = try directory.copyFolder(path)
            let names = try folder.childFolders()
            visit.issuedFolders.remember(folder, refreshing: true)
            return .folderChildren(path: path, names: names)
        case .folderInfo(let path, let next, let stop):
            let scan: FolderSizeScan
            if let next {
                guard let active = visit.folderSize, active.path == path, active.next == next else {
                    throw RemoteError("Reopen Get Info for this folder.")
                }
                scan = active
            } else {
                guard !stop else { throw RemoteError("Invalid folder request.") }
                scan = try FolderSizeScan(root: directory.root, expected: directory.rootID, path: path)
            }
            visit.folderSize = nil
            if stop { return .ok }
            let info = try scan.read()
            if info.next != nil { visit.folderSize = scan }
            return .folderInfo(info)
        case .listTree(let path, let next):
            visit.destinations.removeAll()
            let scan: DirectoryTree
            if let next {
                guard let prior = visit.scanning, prior.next == next, prior.root.path == path else {
                    throw RemoteError("Reopen the folder to include its subfolders.")
                }
                scan = prior
            } else {
                scan = DirectoryTree(root: try Directory(root: directory.root, expected: directory.rootID, path: path))
            }
            visit.scanning = nil
            visit.folderSize = nil
            let page = try scan.page()
            if scan.next == nil {
                try scan.root.confirm()
                directory = scan.root
                visit.issuedFolders.remember(directory)
                visit.issued = scan.takePhotos()
                visit.issuedChildren = scan.children
                visit.tree = scan
            } else {
                visit.scanning = scan
            }
            return .treePage(page, next: scan.next)
        case .list(let path, let known):
            visit.destinations.removeAll()
            visit.folderSize = nil
            visit.scanning = nil
            let folder = try Directory(root: directory.root, expected: directory.rootID, path: path)
            let listing = try folder.listing()
            directory = folder
            visit.tree = nil
            folder.observe(listing)
            visit.issuedFolders.remember(folder)
            visit.issuedChildren = listing.children
            visit.issued = Dictionary(uniqueKeysWithValues: listing.photos.map { ($0.id, $0) })
            return known == listing.revision ? .unchanged : .folder(listing)
        case .watch(let path, let priority, let requestWriteAccess):
            guard let children = visit.issuedChildren, path == directory.path, priority.count <= 16 else {
                throw RemoteError("Check the current folder only.")
            }
            // Only an active review that asked for access understands this reply.
            // Older clients and parked sessions continue to receive ordinary replies.
            let granted = requestWriteAccess == true && journal.tryWriteAccess(directory: directory)
            let unchanged: RemoteReply = granted ? .writeAccess(changes: nil) : .unchanged
            let focus = priority.compactMap { visit.issued[$0] }
            let folder: RemoteFolder
            if let tree = visit.tree {
                guard let changed = try tree.changedFolder(priority: focus) else { return unchanged }
                do { folder = try tree.refresh(changed, issued: visit.issued) }
                catch XMPStoreError.sourceChanged { try directory.confirm(); return unchanged }
                catch let error as POSIXError where error.code == .ENOENT { try directory.confirm(); return unchanged }
            } else {
                guard let changed = try directory.updatedListing(priority: focus) else { return unchanged }
                folder = changed
            }
            visit.issuedFolders.remember(directory, refreshing: true)
            guard let changes = RemoteFolderChanges(from: visit.issued, children: children, to: folder) else { return unchanged }
            visit.issuedChildren = folder.children
            visit.issued = Dictionary(uniqueKeysWithValues: folder.photos.map { ($0.id, $0) })
            return granted ? .writeAccess(changes: changes) : .changes(changes)
        case .camera(let ids, let preferJPEG):
            guard ids.count <= 12 else { throw RemoteError("Request fewer photographs.") }
            var facts = [String: RemoteCameraFacts]()
            for id in ids {
                guard let value = visit.issued[id] else { continue }
                facts[id] = try? owner(value).camera(value, preferJPEG: preferJPEG)
            }
            return .camera(facts)
        case .fields(let ids, let order), .marks(let ids, let order):
            let marksOnly: Bool
            if case .marks = command { marksOnly = true } else { marksOnly = false }
            guard ids.count <= (marksOnly ? SlugWire.markBatch : 32) else { throw RemoteError("Request fewer photographs.") }
            let photos = ids.compactMap { visit.issued[$0] }
            // A fallback parser may need a whole file. Keep oversized
            // originals out of the concurrent working set.
            let large = photos.contains { $0.files.contains { $0.bytes > 128 << 20 } }
            return .fields(readBatch(photos, parallelism: large ? 1 : 3) { photo, reader in
                do {
                    let fields = try reader.get().read(photo, order: order)
                    guard marksOnly else { return fields }
                    var marks = fields
                    marks.values = .init(rating: fields.values.rating, label: fields.values.label)
                    marks.hasCrop = nil
                    marks.creators = nil
                    return marks
                } catch { return RemoteFields(problem: "\(photo.relativeName) — \(error)") }
            })
        case .previews(let ids, let size, let preferPrimary, let revisions):
            guard [384, 512, 1280, 2048].contains(size), ids.count <= (size > 512 ? 1 : 16) else {
                throw RemoteError("Unsupported preview request.")
            }
            let photos = ids.compactMap { visit.issued[$0] }.filter { row in
                guard let revisions, revisions[row.id] != row.revision else { return true }
                // Until the final receipt the Mac still has the original
                // revision. A verified sidecar change leaves pixels intact.
                guard writing === visit, let job = activeMetadata,
                      job.record.result.photos[row.id] == row,
                      let original = job.photos.first(where: { $0.id == row.id }),
                      original.revision == revisions[row.id] else { return false }
                return original.files.filter(\.kind.isImage) == row.files.filter(\.kind.isImage)
            }
            // Decode two ordinary JPEG thumbnails together. Serialize large
            // sources and RAW fallback, which may develop a full sensor plane.
            let heavy = Mutex(())
            return .previews(readBatch(photos, parallelism: 2) { photo, result in
                guard let reader = try? result.get() else { return nil }
                var images = photo.files.filter(\.kind.isImage)
                if preferPrimary != true { images.sort { $0.kind == .raster && $1.kind == .raw } }
                if let first = images.first, first.bytes <= 32 << 20, MediaFileKind.isJPEGExtension(first.suffix) {
                    if let jpeg = reader.preview([first], size: size) { return jpeg }
                    images.removeFirst()
                }
                return heavy.withLock { _ in reader.preview(images, size: size) }
            })
        case .copyParent(let path, let retaining):
            guard journal.writable else { throw RemoteError("This session is read-only.") }
            let folder = try directory.copyFolder(path)
            let value = RemoteCopyParent(path: path, children: try folder.childFolders())
            // Keep only the open handles that accepted commands still own.
            let keep = Set(retaining ?? [])
            visit.destinations = visit.destinations.filter { keep.contains($0.key) }
            visit.destinations[value.token] = (value, folder)
            return .copyParent(value)
        case .beginFolder(let job, let source, let base, let operation):
            return try folderJob(job, kind: operation.kind) { folder in
                let choice: (RemoteCopyParent, Directory)?
                if case .move(let token) = operation { choice = visit.destinations[token] }
                else { choice = nil }
                try folder.prepare(operation, source: source, base: base, issued: visit.issuedFolders, choice: choice)
            }
        case .listTrash, .listTrashWithFolders:
            let folders: Bool
            if case .listTrashWithFolders = command { folders = true } else { folders = false }
            let publishing = activeFolder?.progress.job ?? activeCopy?.progress.job
            return .trashBatches(try journal.trashBatches(in: directory, includeFolders: folders, excluding: publishing))
        case .beginTrash(let job, let targets):
            if let prior = try priorCopy(job) { return prior }
            let removal = ServerCopyJob(job: job, directory: directory, journal: journal,
                                        destination: directory.path, removing: true, kind: .trash)
            let reply = try removal.begin {
                try removal.prepareTrash(targets, rows: editTargets(targets.map(\.id)), owner: owner)
            }
            if case .copyProgress = reply { activeCopy = removal }
            return reply
        case .restoreTrash(let job, let previous):
            if let old = try journal.lookup(previous), old.result.copy?.kind.isFolder == true {
                return try folderJob(job, kind: .folderRestore) { try $0.reverse(old, restoring: true) }
            }
            if let prior = try priorCopy(job) { return prior }
            guard var old = try journal.lookup(previous), old.rootID == directory.rootID, old.trashedAt != nil,
                  old.result.copy?.kind.usesTrash == true, old.result.copy?.removed == true else {
                throw RemoteError("No such Server Trash batch for this folder.")
            }
            let remaining = old.groupsForRestore(in: directory)
            guard !remaining.isEmpty else { throw RemoteError("No such Server Trash batch for this folder.") }
            old.copies = remaining
            let restore = ServerCopyJob(job: job, directory: directory, journal: journal,
                                        destination: directory.path, removing: false, kind: .restore)
            let reply = try restore.begin { try restore.prepare(reversing: old, remainingOnly: true, owner: owner) }
            if case .copyProgress = reply { activeCopy = restore }
            return reply
        case .beginRename(let job, let targets):
            if let prior = try priorCopy(job) { return prior }
            let rename = ServerCopyJob(job: job, directory: directory, journal: journal, destination: directory.path,
                                       removing: false, kind: .rename)
            let reply = try rename.begin {
                try rename.prepareRenames(targets, rows: editTargets(targets.map(\.photo.id)), owner: owner)
            }
            if case .copyProgress = reply { activeCopy = rename }
            return reply
        case .beginDuplicate(let job, let targets):
            if let prior = try priorCopy(job) { return prior }
            let copy = ServerCopyJob(job: job, directory: directory, journal: journal, destination: directory.path,
                                     removing: false, kind: .duplicate)
            let reply = try copy.begin {
                try copy.prepareDuplicates(targets, rows: editTargets(targets.map(\.id)), owner: owner)
            }
            if case .copyProgress = reply { activeCopy = copy }
            return reply
        case .beginUpload(let job, let destination, let groups):
            if let prior = try priorCopy(job) { return prior }
            let upload = ServerUploadJob(job: job, directory: directory, journal: journal, destination: destination)
            let reply = try upload.begin(groups, issued: visit.issuedFolders)
            if case .copyProgress = reply { activeUpload = upload }
            return reply
        case .uploadChunk(let progress, let member, let offset, let data, let checksum):
            guard let upload = activeUpload, upload.progress == progress else {
                throw RemoteError("Check the upload result before continuing.")
            }
            activeUpload = nil
            let reply = try upload.receive(member: member, offset: offset, data: data, checksum: checksum)
            if case .ok = reply { activeUpload = upload }
            return reply
        case .beginCopy(let job, let plan):
            if let prior = try priorCopy(job) { return prior }
            let choice = visit.destinations[plan.parent]
            let destination = (choice?.0.path ?? []) + (plan.subfolder.map { [$0] } ?? [])
            let copy = ServerCopyJob(job: job, directory: directory, journal: journal,
                                     destination: destination, removing: false)
            let reply = try copy.begin {
                try copy.prepare(plan: plan, choice: choice, rows: editTargets(plan.items.map(\.photo.id)), owner: owner)
            }
            if case .copyProgress = reply { activeCopy = copy }
            return reply
        case .continueCopy(let progress, let stop):
            if let upload = activeUpload {
                guard upload.progress == progress else { throw RemoteError("Check the upload result before continuing.") }
                activeUpload = nil
                if !stop { visit.tree?.notePublication(in: upload.path) }
                let reply = try upload.advance(stop: stop)
                if case .copyProgress = reply { activeUpload = upload }
                return reply
            }
            if let job = activeFolder {
                guard job.progress == progress else { throw RemoteError("Check the previous folder change.") }
                activeFolder = nil
                let reply = try job.advance(stop: stop)
                if case .copyProgress = reply { activeFolder = job }
                if let opened = job.opened {
                    directory = opened
                    visit.issued.removeAll()
                    visit.issuedChildren = nil
                    visit.tree = nil
                    visit.scanning = nil
                    visit.destinations.removeAll()
                    visit.folderSize = nil
                }
                return reply
            }
            guard let copy = activeCopy, copy.progress == progress else {
                throw RemoteError("Check the copy result before continuing.")
            }
            activeCopy = nil
            if !stop { visit.tree?.notePublication(in: copy.currentPath) }
            let reply = try copy.advance(stop: stop, owner: owner)
            if case .copyProgress = reply { activeCopy = copy }
            return reply
        case .checkExport(let targets):
            guard !targets.isEmpty, targets.count <= 32 else { throw RemoteError("Check up to 32 export photos.") }
            for target in targets {
                let row = try photo(target.id)
                guard target.revision == row.revision else { throw XMPStoreError.sourceChanged }
                try owner(row).validate(row)
            }
            return .ok
        case .download(let id, let name, let revision, let offset):
            let row = try photo(id)
            let directory = try owner(row)
            guard let item = row.files.first(where: { $0.name == name && $0.revision == revision }),
                  offset >= 0, offset <= item.bytes else { throw XMPStoreError.sourceChanged }
            let input = try directory.openFile(item)
            try input.seek(toOffset: UInt64(offset))
            let n = min(SlugWire.chunk, Int(item.bytes - offset))
            let data = try input.read(upToCount: n) ?? Data()
            guard data.count == n, try directory.info(name)?.revision == item.revision else { throw XMPStoreError.sourceChanged }
            return .chunk(data, end: offset + Int64(data.count) == item.bytes)
        case .templateFacts(let targets, let order, let date, let place, let gps):
            guard targets.count <= 12, !gps || place else { throw RemoteError("Invalid template request.") }
            var facts: [String: RemoteTemplateFacts] = [:]
            for target in targets {
                let value = try photo(target.id)
                guard value.revision == target.revision, facts[target.id] == nil else { throw XMPStoreError.sourceChanged }
                facts[target.id] = try owner(value).templateFacts(value, order: order, captureDate: date, place: place, gps: gps)
            }
            return .templateFacts(facts)
        case .beginTemplate(let job, let template):
            return try apply(job: job, ids: template.entries.map { $0.target.id }, replies: .template) { directory, row, index in
                try directory.templateChanges(row, template: template, at: index)
            }
        case .continueTemplate(let progress, let stop):
            guard let job = activeMetadata, progress == job.progress else {
                throw RemoteError("Check the last metadata save before continuing.")
            }
            activeMetadata = nil
            return try advance(job, stop: stop)
        case .resumeHistory(let jobs):
            // Only the worker's private receipts can establish a revision transition.
            guard jobs.count <= 256 else { throw RemoteError("Request fewer history records.") }
            for id in jobs {
                if let prior = try journal.lookup(id), prior.rootID == directory.rootID {
                    journal.remember(prior)
                }
            }
            return .ok
        case .outcome(let job):
            if activeUpload?.progress.job == job { activeUpload = nil }
            if activeFolder?.progress.job == job { activeFolder = nil }
            if activeCopy?.progress.job == job { activeCopy = nil }
            if activeMetadata?.progress.job == job { activeMetadata = nil }
            guard let receipt = try journal.lookup(job), receipt.rootID == directory.rootID else {
                throw RemoteError("No save record found. Check the photograph before editing again.")
            }
            journal.remember(receipt)
            return .result(receipt.result)
        case .save(let job, let ids, let policy, let patch, let order, let pasteCreators, let progress):
            return try apply(job: job, ids: ids, replies: progress == true ? .progress : .finalOnly) { directory, value, _ in
                try directory.changes(value, policy: policy, patch: patch, order: order, pasteCreators: pasteCreators)
            }
        case .reviewJPEG(let targets, let options):
            guard !targets.isEmpty, targets.count <= 32 else { throw RemoteError("Review up to 32 pairs.") }
            var changes = [String: [PairedJPEGMetadataChange]]()
            for target in targets {
                let row = try photo(target.id)
                guard changes[row.id] == nil, row.revision == target.revision else { throw XMPStoreError.sourceChanged }
                let directory = try owner(row)
                try directory.validate(row)
                changes[row.id] = try directory.pairedJPEGImport(row, options: options).changes
            }
            return .jpegReview(changes)
        case .writeMetadata(let job, let targets, let operation, let progress):
            let versions = Dictionary(targets.map { ($0.id, $0.revision) }, uniquingKeysWith: { first, _ in first })
            return try apply(job: job, ids: targets.map(\.id), preflight: true, replies: progress == true ? .progress : .finalOnly) { directory, row, _ in
                guard row.revision == versions[row.id] else { throw XMPStoreError.sourceChanged }
                switch operation {
                case .embed(let format): return try directory.embedSaved(row, format: format)
                case .importJPEG(let options): return try directory.pairedJPEGImport(row, options: options).edits
                }
            }
        case .undo(let job, let previous, let progress):
            let previousReceipt = try journal.lookup(previous)
            if let old = previousReceipt, let kind = old.result.copy?.kind, kind.isFolder {
                return try folderJob(job, kind: kind) { try $0.reverse(old, restoring: false) }
            }
            guard let old = previousReceipt, old.folderID == directory.dirID,
                  old.rootID == directory.rootID, old.path == directory.path else {
                throw RemoteError("No verified edits for this folder.")
            }
            if let summary = old.result.copy {
                if let prior = try priorCopy(job) { return prior }
                if summary.kind == .upload {
                    let reversal = ServerUploadJob(job: job, directory: directory, journal: journal,
                                                   destination: summary.destination, removing: !summary.removed)
                    let reply = try reversal.reverse(old)
                    if case .copyProgress = reply { activeUpload = reversal }
                    return reply
                }
                let copy = ServerCopyJob(job: job, directory: directory, journal: journal,
                                         destination: summary.destination, removing: !summary.removed, kind: summary.kind)
                let reply = try copy.begin { try copy.prepare(reversing: old, owner: owner) }
                if case .copyProgress = reply { activeCopy = copy }
                return reply
            }
            if let prior = try journal.lookup(job), prior.rootID == directory.rootID,
               prior.folderID == directory.dirID, prior.path == directory.path { return .result(prior.result) }
            guard !old.changes.isEmpty, old.result.uncertain == nil, old.pending == nil else {
                throw RemoteError("No verified edits for this folder.")
            }
            let byPhoto = Dictionary(grouping: old.changes, by: \.photo)
            let currentRows = Dictionary(grouping: visit.issued.values, by: \.relativeName)
            var changes = [String: (RemotePhoto, [Reversal])]()
            for (id, list) in byPhoto {
                guard let saved = old.result.photos[id] else { throw XMPStoreError.sourceChanged }
                guard let rows = currentRows[saved.relativeName], rows.count == 1,
                      let current = rows.first, !saved.ambiguous, !current.ambiguous,
                      saved.relativeFolder.isEmpty || (old.nestedOwners?[id] != nil &&
                          old.nestedOwners?[id] == (try? owner(current).dirID)),
                      changes[current.id] == nil else {
                    // A known refusal also needs a receipt. Otherwise a lost
                    // reply looks like a publication with an unknown outcome.
                    var refused = receipt(job: job, targets: byPhoto.keys.compactMap { old.result.photos[$0] })
                    refused.result.targets?[id]?.state = .failed
                    refused.result.failures = ["\(saved.relativeName) — \(XMPStoreError.sourceChanged)"]
                    refused.result.complete = true
                    try journal.store(refused)
                    return .result(refused.result)
                }
                changes[current.id] = (saved, list)
            }
            // A filename only locates the candidate. Check every member, including
            // the untouched owner of a sidecar, before changing the first photo.
            return try apply(job: job, ids: changes.keys.sorted(), preflight: true, replies: progress == true ? .progress : .finalOnly) { [journal] directory, row, _ in
                guard let (saved, list) = changes[row.id],
                      CaptureGroup.matchesHistory(saved.files, row.files, sameVersion: { previous, current in
                          journal.recognizes(previous.revision, as: current.revision)
                      }) else { throw XMPStoreError.sourceChanged }
                return try list.reversed().map { try $0.reverse(in: directory) }
            }
        }
    }

    private func folderJob(_ job: UUID, kind: RemoteFileJobKind,
                           prepare: (ServerFolderJob) throws -> Void) throws -> RemoteReply {
        guard journal.writable else { throw RemoteError("This session is read-only.") }
        if let old = try journal.lookup(job) {
            guard old.rootID == directory.rootID, old.result.copy?.kind == kind,
                  (old.folderID == directory.dirID && old.path == directory.path) ||
                  (old.folderProof?.viewID == directory.dirID && old.result.folder?.opened == directory.path) else {
                throw RemoteError("This receipt belongs to another folder job.")
            }
            return .result(old.result)
        }
        let folder = ServerFolderJob(job: job, directory: directory, journal: journal)
        let reply = try folder.begin(kind: kind) { try prepare(folder) }
        if case .copyProgress = reply { activeFolder = folder }
        return reply
    }

    private func priorCopy(_ job: UUID) throws -> RemoteReply? {
        guard journal.writable else { throw RemoteError("This session is read-only.") }
        guard let record = try journal.lookup(job) else { return nil }
        guard record.result.copy?.kind.isFolder == false, record.rootID == directory.rootID, record.folderID == directory.dirID,
              record.path == directory.path else { throw RemoteError("This receipt belongs to another job.") }
        return .result(record.result)
    }

    private func editTargets(_ ids: [String]) throws -> [RemotePhoto] {
        guard journal.writable, !ids.isEmpty, ids.count <= 2000, Set(ids).count == ids.count else {
            throw RemoteError("This session cannot accept the edit.")
        }
        return try ids.map(photo)
    }

    private func receipt(job: UUID, targets: [RemotePhoto]) -> Receipt {
        var record = Receipt(rootID: directory.rootID, folderID: directory.dirID, path: directory.path,
                             result: RemoteResult(job: job))
        record.result.targets = Dictionary(uniqueKeysWithValues: targets.map { ($0.id, RemoteTarget($0.relativeName)) })
        return record
    }

    private func checkedReversals(_ edits: [Directory.Change], in directory: Directory,
                                  photo: String) throws -> [Reversal] {
        // Check permissions and the inverse size for every companion before
        // the first publication. Publication still rechecks each file.
        try edits.map { edit in
            if let file = edit.file { try directory.requireWriteAccess(file) }
            return try Reversal(edit, photo: photo)
        }
    }

    private func apply(job: UUID, ids: [String], preflight: Bool = false, replies: MetadataJob.Replies = .finalOnly,
                       plan: @escaping MetadataJob.Plan) throws -> RemoteReply {
        if let recorded = try journal.lookup(job), recorded.rootID == directory.rootID {
            return .result(recorded.result)
        }
        let targets = try editTargets(ids)
        var record = receipt(job: job, targets: targets)
        if replies == .template || preflight {
            // Losing the connection during preflight changes no files.
            record.result.stopped = true
            record.result.complete = true
        }
        let task = MetadataJob(photos: targets, replies: replies, plan: plan,
                               log: try journal.startMetadata(record), record: record)
        task.checking = (preflight && targets.count > 1) || replies == .template
        return try advance(task, stop: false)
    }

    private func advance(_ job: MetadataJob, stop: Bool) throws -> RemoteReply {
        let total = job.photos.count
        let deadline = ContinuousClock.now + .milliseconds(750)
        if !stop && job.checking {
            // Check the whole selection before the first reviewed write or Undo.
            // Templates also allow Stop between checks.
            let end = job.replies == .template ? min(total, job.progress.checked + 8) : total
            for index in job.progress.checked..<end {
                let row = job.photos[index]
                do {
                    let directory = try owner(row)
                    try directory.validate(row)
                    _ = try checkedReversals(job.plan(directory, row, index), in: directory, photo: row.id)
                    job.progress.checked += 1
                    if job.replies == .progress && ContinuousClock.now >= deadline { break }
                } catch {
                    job.record.result.targets?[row.id]?.state = .failed
                    job.record.result.failures.append("\(row.relativeName) — \(error)")
                    job.record.result.stopped = false
                    job.record.result.complete = true
                    try journal.finishMetadata(job.record, log: job.log)
                    return .result(job.record.result)
                }
            }
            job.checking = job.progress.checked < total
            if job.replies == .template || job.checking {
                activeMetadata = job
                return .templateProgress(job.progress)
            }
        }

        // Each progress reply costs a round trip. Yield for previews and Stop
        // between settled photos, roughly once a second or every 32 photos.
        let limit = job.progress.verified + 32
        job.record.result.complete = false
        job.record.result.stopped = stop
        while !stop && job.progress.verified < total {
            let index = job.progress.verified
            let more = index + 1 < total
            let pause = publish(job.photos[index], record: &job.record, log: job.log, checkpoint: {
                more && (job.replies == .template ||
                    (job.replies == .progress && (index + 1 == limit || ContinuousClock.now >= deadline)))
            }) { directory, photo in
                try job.plan(directory, photo, index)
            }
            if !job.record.result.failures.isEmpty { break }
            job.progress.verified += 1
            if pause {
                activeMetadata = job
                return .templateProgress(job.progress)
            }
        }
        job.record.result.complete = job.record.pending == nil
        try journal.finishMetadata(job.record, log: job.log)
        return .result(job.record.result)
    }

    private func publish(_ value: RemotePhoto, record: inout Receipt, log: MetadataLog?, checkpoint: () -> Bool,
                         plan: (Directory, RemotePhoto) throws -> [Directory.Change]) -> Bool {
        let id = value.id
        var current = value
        var pause = false
        do {
            let directory = try owner(value)
            try directory.validate(value)
            let edits = try plan(directory, value)
            let reversals = try checkedReversals(edits, in: directory, photo: id)
            if !value.relativeFolder.isEmpty {
                if record.nestedOwners == nil { record.nestedOwners = [:] }
                record.nestedOwners?[id] = directory.dirID
            }
            for (index, edit) in edits.enumerated() {
                let reverse = reversals[index]
                let path = (value.relativeFolder + [edit.name]).joined(separator: "/")
                try directory.publish(edit.name, replacing: edit.file, with: edit.after,
                    syncBeforeExchange: { staged in
                        record.pending = reverse
                        record.result.uncertain = path
                        record.result.targets?[id]?.state = .uncertain
                        if let log {
                            try log.intent(reverse, path: path, owner: record.nestedOwners?[id], staged: staged)
                        } else {
                            try journal.store(record)
                            try staged?.synchronize()
                        }
                    }, verify: edit.verify)
                current = try directory.published(edit, in: current)
                if let prior = edit.file, prior.kind.isImage,
                   let updated = current.files.first(where: { $0.name == prior.name }) {
                    var revisions = record.result.targets?[id]?.replacedImages ?? [:]
                    revisions[prior.revision] = updated.revision
                    record.result.targets?[id]?.replacedImages = revisions
                }
                if let original = edit.restoresRevision,
                   let restored = current.files.first(where: { $0.name == edit.name }) {
                    record.restored(original, to: restored.revision)
                }
                record.pending = nil
                record.result.uncertain = nil
                record.changes.append(reverse)
                record.result.saved.append(path)
                record.result.photos[id] = current
                let last = index + 1 == edits.count
                record.result.targets?[id]?.state = last ? .saved : .partial
                pause = last && checkpoint()
                if let log, let target = record.result.targets?[id] {
                    try log.verified(current, id: id, target: target, restored: edit.restoresRevision, boundary: pause)
                } else { try journal.store(record) }
            }
            if edits.isEmpty {
                pause = checkpoint()
                record.result.targets?[id]?.state = .unchanged
                record.result.photos[id] = current
                if let target = record.result.targets?[id] {
                    try log?.verified(current, id: id, target: target, restored: nil, boundary: pause)
                }
            }
        } catch {
            record.result.targets?[id]?.state = record.pending != nil ? .uncertain :
                (record.result.photos[id] == nil ? .failed : .partial)
            record.result.failures.append("\(value.relativeName) — \(error)")
        }
        if current != value {
            visit.issued[id] = nil
            visit.issued[current.id] = current
        }
        return pause
    }
}
