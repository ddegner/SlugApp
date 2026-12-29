import Foundation
import Dispatch
import Synchronization
import SlugWire
import FrameReviewMetadata

/// One instance per SSH process. The writer lock is held for this session only.
public final class SlugWorker {
    private var directory: Directory
    private let journal: Journal
    private var issued = [String: RemotePhoto]()
    private var issuedChildren: [String]?
    var listingCount: Int { directory.listingCount }
    private final class TemplateJob {
        let photos: [RemotePhoto]
        let template: RemoteBatchTemplate
        var progress: RemoteTemplateProgress
        var record: Receipt

        init(photos: [RemotePhoto], template: RemoteBatchTemplate, record: Receipt) {
            self.photos = photos
            self.template = template
            progress = RemoteTemplateProgress(job: record.result.job)
            self.record = record
        }
    }
    private var issuedFolders = IssuedFolders()
    private var activeFolder: ServerFolderJob?
    private var activeCopy: ServerCopyJob?
    private var activeUpload: ServerUploadJob?
    private var copyParent: (RemoteCopyParent, Directory)?
    private var activeTemplate: TemplateJob?
    private var folderSize: FolderSizeScan?
    private var tree: DirectoryTree?
    private var scanning: DirectoryTree?
    private var ready = false
    private let displayName: String

    public init(root: URL, expected: String, state: URL) throws {
        let folder = try Directory(root: root, expected: expected, path: [])
        directory = folder
        displayName = root.lastPathComponent
        journal = try Journal(url: state, directory: folder)
    }

    private func photo(_ id: String) throws -> RemotePhoto {
        guard let value = issued[id] else { throw XMPStoreError.sourceChanged }
        return value
    }

    private func owner(_ photo: RemotePhoto) throws -> Directory {
        if let tree { return try tree.owner(of: photo) }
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
        try directory.confirm()
        if case .hello(let version) = command {
            guard version == SlugWire.version else { throw RemoteError("Unsupported protocol.") }
            activeTemplate = nil
            activeFolder = nil
            issuedFolders = IssuedFolders()
            activeCopy = nil
            activeUpload = nil
            copyParent = nil
            folderSize = nil
            scanning = nil
            ready = true
            return .hello(RemoteHello(root: directory.rootID, name: displayName, writable: journal.writable))
        }
        guard ready else { throw RemoteError("Connect before browsing.") }
        if activeTemplate != nil || activeCopy != nil || activeFolder != nil || activeUpload != nil {
            switch command {
            case .save, .writeMetadata, .beginTemplate, .beginCopy, .beginUpload, .beginDuplicate, .beginRename, .beginTrash, .restoreTrash, .listTrash,
                 .beginFolder, .listTrashWithFolders, .undo, .list, .listTree, .watch:
                throw RemoteError("Finish or stop the current job first.")
            default: break
            }
        }
        switch command {
        case .hello: throw RemoteError("Invalid greeting.")
        case .ping: return .ok
        case .folderChildren(let path):
            // Disclosure must leave the current photo IDs, watch and copy destination intact.
            let folder = try directory.copyFolder(path)
            let names = try folder.childFolders()
            issuedFolders.remember(folder, refreshing: true)
            return .folderChildren(path: path, names: names)
        case .folderInfo(let path, let next, let stop):
            let scan: FolderSizeScan
            if let next {
                guard let active = folderSize, active.path == path, active.next == next else {
                    throw RemoteError("Reopen Get Info for this folder.")
                }
                scan = active
            } else {
                guard !stop else { throw RemoteError("Invalid folder request.") }
                scan = try FolderSizeScan(root: directory.root, expected: directory.rootID, path: path)
            }
            folderSize = nil
            if stop { return .ok }
            let info = try scan.read()
            if info.next != nil { folderSize = scan }
            return .folderInfo(info)
        case .listTree(let path, let next):
            copyParent = nil
            let scan: DirectoryTree
            if let next {
                guard let prior = scanning, prior.next == next, prior.root.path == path else {
                    throw RemoteError("Reopen the folder to include its subfolders.")
                }
                scan = prior
            } else {
                scan = DirectoryTree(root: try Directory(root: directory.root, expected: directory.rootID, path: path))
            }
            scanning = nil
            folderSize = nil
            let page = try scan.page()
            if scan.next == nil {
                try scan.root.confirm()
                directory = scan.root
                issuedFolders.remember(directory)
                issued = scan.takePhotos()
                issuedChildren = scan.children
                tree = scan
            } else {
                scanning = scan
            }
            return .treePage(page, next: scan.next)
        case .list(let path, let known):
            copyParent = nil
            folderSize = nil
            scanning = nil
            let folder = try Directory(root: directory.root, expected: directory.rootID, path: path)
            let listing = try folder.listing()
            directory = folder
            tree = nil
            folder.observe(listing)
            issuedFolders.remember(folder)
            issuedChildren = listing.children
            issued = Dictionary(uniqueKeysWithValues: listing.photos.map { ($0.id, $0) })
            return known == listing.revision ? .unchanged : .folder(listing)
        case .watch(let path, let priority, let requestWriteAccess):
            guard let children = issuedChildren, path == directory.path, priority.count <= 16 else {
                throw RemoteError("Check the current folder only.")
            }
            // Only an active review that asked for access understands this reply.
            // Older clients and parked sessions continue to receive ordinary replies.
            let granted = requestWriteAccess == true && journal.tryWriteAccess(directory: directory)
            let unchanged: RemoteReply = granted ? .writeAccess(changes: nil) : .unchanged
            let focus = priority.compactMap { issued[$0] }
            let folder: RemoteFolder
            if let tree {
                guard let changed = try tree.changedFolder(priority: focus) else { return unchanged }
                do { folder = try tree.refresh(changed, issued: issued) }
                catch XMPStoreError.sourceChanged { try directory.confirm(); return unchanged }
                catch let error as POSIXError where error.code == .ENOENT { try directory.confirm(); return unchanged }
            } else {
                guard let changed = try directory.updatedListing(priority: focus) else { return unchanged }
                folder = changed
            }
            issuedFolders.remember(directory, refreshing: true)
            guard let changes = RemoteFolderChanges(from: issued, children: children, to: folder) else { return unchanged }
            issuedChildren = folder.children
            issued = Dictionary(uniqueKeysWithValues: folder.photos.map { ($0.id, $0) })
            return granted ? .writeAccess(changes: changes) : .changes(changes)
        case .camera(let ids, let preferJPEG):
            guard ids.count <= 12 else { throw RemoteError("Request fewer photographs.") }
            var facts = [String: RemoteCameraFacts]()
            for id in ids {
                guard let value = issued[id] else { continue }
                facts[id] = try? owner(value).camera(value, preferJPEG: preferJPEG)
            }
            return .camera(facts)
        case .fields(let ids, let order), .marks(let ids, let order):
            let marksOnly: Bool
            if case .marks = command { marksOnly = true } else { marksOnly = false }
            guard ids.count <= (marksOnly ? SlugWire.markBatch : 32) else { throw RemoteError("Request fewer photographs.") }
            let photos = ids.compactMap { issued[$0] }
            // A fallback parser may need a whole file. Keep oversized
            // originals out of the concurrent working set.
            let large = photos.contains { $0.files.contains { $0.bytes > 128 << 20 } }
            return .fields(readBatch(photos, parallelism: large ? 1 : 3) { photo, reader in
                do {
                    let fields = try reader.get().read(photo, order: order)
                    guard marksOnly else { return fields }
                    return RemoteFields(values: .init(rating: fields.values.rating, label: fields.values.label),
                                        tagged: fields.tagged, problem: fields.problem)
                } catch { return RemoteFields(problem: "\(photo.relativeName) — \(error)") }
            })
        case .previews(let ids, let size, let preferPrimary, let revisions):
            guard [384, 512, 1280, 2048].contains(size), ids.count <= (size > 512 ? 1 : 16) else {
                throw RemoteError("Unsupported preview request.")
            }
            let photos = ids.compactMap { issued[$0] }.filter { revisions == nil || revisions?[$0.id] == $0.revision }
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
        case .copyParent(let path):
            guard journal.writable else { throw RemoteError("This session is read-only.") }
            let folder = try directory.copyFolder(path)
            let value = RemoteCopyParent(path: path, children: try folder.childFolders())
            copyParent = (value, folder)
            return .copyParent(value)
        case .beginFolder(let job, let source, let base, let operation):
            return try folderJob(job, kind: operation.kind) { folder in
                try folder.prepare(operation, source: source, base: base, issued: issuedFolders, choice: copyParent)
            }
        case .listTrash:
            return .trashBatches(try journal.trashBatches(in: directory, includeFolders: false))
        case .listTrashWithFolders:
            return .trashBatches(try journal.trashBatches(in: directory, includeFolders: true))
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
            let reply = try upload.begin(groups, issued: issuedFolders)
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
            let destination = (copyParent?.0.path ?? []) + (plan.subfolder.map { [$0] } ?? [])
            let copy = ServerCopyJob(job: job, directory: directory, journal: journal,
                                     destination: destination, removing: false)
            let reply = try copy.begin {
                try copy.prepare(plan: plan, choice: copyParent, rows: editTargets(plan.items.map(\.photo.id)), owner: owner)
            }
            if case .copyProgress = reply { activeCopy = copy }
            return reply
        case .continueCopy(let progress, let stop):
            if let upload = activeUpload {
                guard upload.progress == progress else { throw RemoteError("Check the upload result before continuing.") }
                activeUpload = nil
                if !stop { tree?.notePublication(in: upload.path) }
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
                    issued.removeAll()
                    issuedChildren = nil
                    tree = nil
                    scanning = nil
                    copyParent = nil
                    folderSize = nil
                }
                return reply
            }
            guard let copy = activeCopy, copy.progress == progress else {
                throw RemoteError("Check the copy result before continuing.")
            }
            activeCopy = nil
            if !stop { tree?.notePublication(in: copy.currentPath) }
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
            if let recorded = try journal.lookup(job), recorded.rootID == directory.rootID {
                return .result(recorded.result)
            }
            let photos = try editTargets(template.entries.map { $0.target.id })
            var record = receipt(job: job, targets: photos)
            // If the connection drops between requests, no more writes happen.
            // Recovery sees the last settled boundary and never resumes it.
            record.result.stopped = true
            record.result.complete = true
            try journal.store(record)
            return try advance(TemplateJob(photos: photos, template: template, record: record), stop: false)
        case .continueTemplate(let progress, let stop):
            guard let job = activeTemplate, progress == job.progress else {
                throw RemoteError("Check the last Batch Template result before continuing.")
            }
            activeTemplate = nil
            return try advance(job, stop: stop)
        case .outcome(let job):
            if activeUpload?.progress.job == job { activeUpload = nil }
            if activeFolder?.progress.job == job { activeFolder = nil }
            if activeCopy?.progress.job == job { activeCopy = nil }
            if activeTemplate?.progress.job == job { activeTemplate = nil }
            guard let receipt = try journal.lookup(job), receipt.rootID == directory.rootID else {
                throw RemoteError("No save record found. Check the photograph before editing again.")
            }
            return .result(receipt.result)
        case .save(let job, let ids, let policy, let patch, let order, let pasteCreators):
            return try apply(job: job, ids: ids) { directory, value in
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
        case .writeMetadata(let job, let targets, let operation):
            let versions = Dictionary(targets.map { ($0.id, $0.revision) }, uniquingKeysWith: { first, _ in first })
            return try apply(job: job, ids: targets.map(\.id), preflight: true) { directory, row in
                guard row.revision == versions[row.id] else { throw XMPStoreError.sourceChanged }
                switch operation {
                case .embed(let format): return try directory.embedSaved(row, format: format)
                case .importJPEG(let options): return try directory.pairedJPEGImport(row, options: options).edits
                }
            }
        case .undo(let job, let previous):
            let receipt = try journal.lookup(previous)
            if let old = receipt, let kind = old.result.copy?.kind, kind.isFolder {
                return try folderJob(job, kind: kind) { try $0.reverse(old, restoring: false) }
            }
            guard let old = receipt, old.folderID == directory.dirID,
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
            guard !old.changes.isEmpty else { throw RemoteError("No verified edits for this folder.") }
            let byPhoto = Dictionary(grouping: old.changes, by: \.photo)
            let currentRows = Dictionary(issued.values.map { ($0.relativeName, $0) }, uniquingKeysWith: { first, _ in first })
            var changes = [String: [Reversal]]()
            for (id, list) in byPhoto {
                guard let saved = old.result.photos[id], let current = currentRows[saved.relativeName],
                      try saved.relativeFolder.isEmpty || old.nestedOwners?[id] == owner(current).dirID,
                      current.files.map(\.name) == saved.files.map(\.name) else { throw XMPStoreError.sourceChanged }
                changes[current.id] = list
            }
            let reply = try apply(job: job, ids: changes.keys.sorted()) { directory, row in
                try (changes[row.id] ?? []).reversed().map { try $0.reverse(in: directory) }
            }
            if case .result(let result) = reply {
                for (id, row) in result.photos where result.targets?[id]?.state == .saved {
                    for edit in changes[id] ?? [] {
                        if let original = edit.originalRevision, let restored = row.files.first(where: { $0.name == edit.name }) {
                            journal.restored(original, to: restored.revision)
                        }
                    }
                }
            }
            return reply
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

    private func advance(_ job: TemplateJob, stop: Bool) throws -> RemoteReply {
        let total = job.photos.count
        if !stop && job.progress.checked < total {
            // Bound both the memory held and the time before the next Stop.
            let end = min(total, job.progress.checked + 8)
            for index in job.progress.checked..<end {
                let row = job.photos[index]
                do {
                    let directory = try owner(row)
                    try directory.validate(row)
                    let edits = try directory.templateChanges(row, template: job.template, at: index)
                    for edit in edits { _ = try Reversal(edit, photo: row.id) }
                    job.progress.checked += 1
                } catch {
                    job.record.result.targets?[row.id]?.state = .failed
                    job.record.result.failures.append("\(row.relativeName) — \(error)")
                    job.record.result.stopped = false
                    try journal.store(job.record)
                    return .result(job.record.result)
                }
            }
            activeTemplate = job
            return .templateProgress(job.progress)
        }
        if !stop {
            let index = job.progress.verified
            job.record.result.complete = false
            job.record.result.stopped = false
            publish(job.photos[index], record: &job.record) { directory, photo in
                try directory.templateChanges(photo, template: job.template, at: index)
            }
            if job.record.result.failures.isEmpty {
                job.progress.verified += 1
                job.record.result.stopped = job.progress.verified < total
            }
        }
        job.record.result.complete = job.record.pending == nil
        try journal.store(job.record)
        if !stop && job.record.result.stopped == true {
            activeTemplate = job
            return .templateProgress(job.progress)
        }
        return .result(job.record.result)
    }

    private func publish(_ value: RemotePhoto, record: inout Receipt,
                         plan: (Directory, RemotePhoto) throws -> [Directory.Change]) {
        let id = value.id
        var current = value
        do {
            let directory = try owner(value)
            try directory.validate(value)
            let edits = try plan(directory, value)
            // Refuse a known permission failure before publishing a companion
            // or recording an uncertain write. Each publication checks again.
            for edit in edits {
                if let file = edit.file { try directory.requireWriteAccess(file) }
            }
            if !value.relativeFolder.isEmpty {
                if record.nestedOwners == nil { record.nestedOwners = [:] }
                record.nestedOwners?[id] = directory.dirID
            }
            for edit in edits {
                let reverse = try Reversal(edit, photo: id)
                record.pending = reverse
                record.result.uncertain = (value.relativeFolder + [edit.name]).joined(separator: "/")
                record.result.targets?[id]?.state = .uncertain
                try journal.store(record)
                try directory.publish(edit.name, replacing: edit.file, with: edit.after, verify: edit.verify)
                current = try directory.published(edit, in: current)
                if let prior = edit.file, prior.kind.isImage,
                   let updated = current.files.first(where: { $0.name == prior.name }) {
                    var revisions = record.result.targets?[id]?.replacedImages ?? [:]
                    revisions[prior.revision] = updated.revision
                    record.result.targets?[id]?.replacedImages = revisions
                }
                record.pending = nil
                record.result.uncertain = nil
                record.changes.append(reverse)
                record.result.saved.append((value.relativeFolder + [edit.name]).joined(separator: "/"))
                record.result.photos[id] = current
                record.result.targets?[id]?.state = .partial
                try journal.store(record)
            }
            record.result.targets?[id]?.state = edits.isEmpty ? .unchanged : .saved
            record.result.photos[id] = current
        } catch {
            record.result.targets?[id]?.state = record.pending != nil ? .uncertain :
                (record.result.photos[id] == nil ? .failed : .partial)
            record.result.failures.append("\(value.relativeName) — \(error)")
        }
        if current != value {
            issued[id] = nil
            issued[current.id] = current
        }
    }

    private func apply(job: UUID, ids: [String], preflight: Bool = false,
                       plan: (Directory, RemotePhoto) throws -> [Directory.Change]) throws -> RemoteReply {
        if let recorded = try journal.lookup(job), recorded.rootID == directory.rootID {
            return .result(recorded.result)
        }
        let targets = try editTargets(ids)
        var record = receipt(job: job, targets: targets)
        try journal.store(record)
        if preflight && targets.count > 1 {
            // Check every selected image before replacing the first. Discard
            // rendered bytes between photos to bound the cost of a large job.
            for row in targets {
                do {
                    let directory = try owner(row)
                    try directory.validate(row)
                    _ = try plan(directory, row)
                } catch {
                    record.result.targets?[row.id]?.state = .failed
                    record.result.failures.append("\(row.relativeName) — \(error)")
                    record.result.complete = true
                    try journal.store(record)
                    return .result(record.result)
                }
            }
        }
        for value in targets {
            publish(value, record: &record, plan: plan)
            if !record.result.failures.isEmpty { break }
        }
        record.result.complete = record.pending == nil
        try journal.store(record)
        return .result(record.result)
    }
}
