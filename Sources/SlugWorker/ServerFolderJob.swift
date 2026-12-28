import Foundation
import SlugWire
import FrameReviewMetadata
import CSlugPlatform
#if os(Linux)
import Glibc
#else
import Darwin
#endif

/// The sidebar keeps visited branches. Remember the identities that issued
/// those rows without retaining an open descriptor for each child.
struct IssuedFolders {
    private var identities = [[String]: String]()

    mutating func remember(_ directory: Directory, refreshing: Bool = false) {
        // Neither a watch nor a sidebar disclosure may retarget an existing row.
        func record(_ path: [String], _ id: String) {
            if !refreshing || identities[path] == nil { identities[path] = id }
        }
        for (level, id) in directory.ancestors.enumerated() {
            record(Array(directory.path.prefix(level)), id)
        }
        record(directory.path, directory.dirID)
        for (name, id) in directory.index.childIDs {
            record(directory.path + [name], id)
        }
    }

    func identity(at path: [String]) -> String? { identities[path] }

    func source(_ path: [String], under base: [String], in directory: Directory) throws -> FolderParent {
        guard path.count > base.count, path.starts(with: base), directory.path.starts(with: base),
              let name = path.last, let id = identities[path], let parentID = identities[Array(path.dropLast())],
              let rootID = identities[base] else {
            throw RemoteError("Choose a listed folder inside this shortcut.")
        }
        let child = try directory.copyFolder(path)
        guard child.dirID == id, child.ancestors.last == parentID, child.ancestors[base.count] == rootID else {
            throw RemoteError("This folder changed. Recheck its parent before trying again.")
        }
        let parent = try directory.copyFolder(Array(path.dropLast()))
        guard parent.dirID == parentID else { throw XMPStoreError.sourceChanged }
        return try FolderParent(parent, at: FolderSlot(parent: parent, name: name))
    }
}

/// Nil reverse means to park a verified duplicate or the result of Restore.
/// Repeating a removal always creates a new private location and receipt.
struct FolderProof: Codable {
    let current: FolderSlot
    let reverse: FolderSlot?
    let id: String
    let inventory: FolderInventory
    let viewID: String
}

final class ServerFolderJob {
    private let directory: Directory
    private let journal: Journal
    private var record: Receipt
    private var from: FolderParent?
    private var to: FolderParent?
    private var original: FolderNode?
    private var snapshot = FolderInventory()
    private var stage: FolderDuplicateStage?
    private var caseOnly = false
    private var reservedTrash: FolderSlot?
    private(set) var opened: Directory?
    private(set) var progress: RemoteCopyProgress

    init(job: UUID, directory: Directory, journal: Journal) {
        self.directory = directory
        self.journal = journal
        record = Receipt(rootID: directory.rootID, folderID: directory.dirID,
                         path: directory.path, result: RemoteResult(job: job))
        progress = RemoteCopyProgress(job: job, total: 0)
    }

    private func parking(_ name: String, under parent: Directory) throws -> FolderSlot {
        let slot = try FolderSlot.parking(name, under: parent, job: progress.job)
        reservedTrash = slot
        return slot
    }

    deinit {
        guard record.result.saved.isEmpty, record.result.uncertain == nil, let slot = reservedTrash,
              let parent = try? slot.resolve(in: directory) else { return }
        unlinkat(parent.directory.fd, ".slug-trash-" + progress.job.uuidString, AT_REMOVEDIR)
    }

    private func uniqueName(in folder: Directory, stem: String) throws -> String {
        for number in 1...100_000 {
            let candidate = DuplicatePhotoName.folder(stem: stem, number: number, limit: 255)
            guard SlugWire.isLeaf(candidate) else {
                throw RemoteError("Choose a shorter folder name.")
            }
            let slot = FolderSlot(parent: folder, name: candidate)
            if try FolderParent(folder, at: slot).identityAtName() == nil { return candidate }
        }
        throw RemoteError("No available name for this duplicate.")
    }

    func prepare(_ operation: RemoteFolderOperation, source path: [String], base: [String],
                 issued: IssuedFolders, choice: (RemoteCopyParent, Directory)?) throws {
        let source = try issued.source(path, under: base, in: directory)
        let parent = source.directory
        let destination: FolderSlot
        switch operation {
        case .rename(let name):
            guard SlugWire.isLeaf(name), !name.utf8.elementsEqual(source.slot.name.utf8),
                  name.rangeOfCharacter(from: .controlCharacters) == nil, !name.contains(":"),
                  name == name.trimmingCharacters(in: .whitespacesAndNewlines) else {
                throw RemoteError("Enter a different, valid folder name.")
            }
            destination = FolderSlot(parent: parent, name: name)
        case .move(let token):
            guard let (selected, target) = choice, selected.token == token, target.path.starts(with: base),
                  target.path.count < 64, target.dirID != parent.dirID, !target.path.starts(with: path) else {
                throw RemoteError("Choose a different parent folder inside this shortcut.")
            }
            try target.confirm()
            destination = FolderSlot(parent: target, name: source.slot.name)
        case .duplicate:
            destination = FolderSlot(parent: parent, name: try uniqueName(in: parent, stem: source.slot.name))
        case .trash:
            destination = try parking(source.slot.name, under: parent)
        }
        try configure(source, destination: destination, kind: operation.kind, expected: issued.identity(at: path),
                      duplicate: operation.kind == .folderDuplicate)
    }

    func reverse(_ receipt: Receipt, restoring: Bool) throws {
        guard receipt.result.complete, receipt.result.uncertain == nil, let proof = receipt.folderProof,
              let kind = receipt.result.copy?.kind, kind.isFolder, let effect = receipt.result.folder,
              receipt.rootID == directory.rootID else { throw RemoteError("No verified folder change.") }
        if restoring {
            guard receipt.trashedAt != nil, proof.current.parked != nil, proof.current.parentID == directory.dirID,
                  proof.reverse?.parentID == directory.dirID else { throw RemoteError("Reopen the original parent folder.") }
        } else {
            guard proof.viewID == directory.dirID, effect.opened == directory.path else {
                throw RemoteError("This change belongs to another folder.")
            }
        }
        let current = try restoring ? proof.current.inSameParent(directory) : proof.current
        let source = try current.resolve(in: directory)
        let reverse = try restoring ? proof.reverse?.inSameParent(directory) : proof.reverse
        let target = try reverse ?? parking(current.name, under: source.directory)
        try configure(source, destination: target, kind: restoring ? .folderRestore : kind,
                      reversing: proof, returnTo: restoring ? nil : receipt.path)
    }

    private func configure(_ source: FolderParent, destination: FolderSlot, kind: RemoteFileJobKind,
                           expected: String? = nil, duplicate: Bool = false, reversing proof: FolderProof? = nil,
                           returnTo prior: [String]? = nil) throws {
        let target = try destination.resolve(in: directory)
        let root = try source.openRoot(expected: proof?.id ?? expected)
        try FolderInventory.checkCatalog(source.slot.name)
        try FolderInventory.checkCatalog(destination.name)
        guard !target.directory.ancestors.contains(root.id), target.directory.dirID != root.id else {
            throw RemoteError("A folder cannot move inside itself.")
        }
        if let existing = try target.identityAtName() {
            guard kind == .folderRename, source.slot.parentID == destination.parentID, existing == root.id,
                  source.slot.name.lowercased() == destination.name.lowercased() else {
                throw RemoteError("\(destination.name) already exists.")
            }
            caseOnly = true
        }
        for folder in [source.directory, target.directory] {
            try folder.forEachEntry { name, _ in try FolderInventory.checkCatalog(name) }
        }
        snapshot = try FolderInventory(root, depth: max(source.slot.parent.count, destination.parent.count) + 1,
                                       duplicating: duplicate)
        if let proof { try snapshot.verify(proof.inventory, journal: journal) }
        from = source
        to = target
        original = root
        let removal = destination.parked != nil
        record.result.copy = RemoteCopySummary(destination: destination.parent, removed: removal, kind: kind)
        if removal && (kind == .folderTrash || kind == .folderRestore) { record.trashedAt = Date() }
        let old = duplicate ? nil : source.slot.visible
        var opened = directory.path
        if let old, opened.starts(with: old) {
            opened = destination.visible.map { $0 + opened.dropFirst(old.count) } ?? source.slot.parent
        } else if let prior, let path = destination.visible, prior.starts(with: path), source.slot.parked != nil {
            opened = prior
        }
        record.result.folder = RemoteFolderEffect(source: old, destination: destination.visible, opened: opened,
                                                  files: snapshot.files.count, subfolders: snapshot.directories.count,
                                                  restoredBatch: source.slot.parked)
        progress = RemoteCopyProgress(job: progress.job, total: duplicate ? snapshot.files.count + 1 : 1)
        if duplicate {
            let copy = try FolderDuplicateStage(in: target.directory, job: progress.job)
            try copy.makeDirectories(snapshot)
            stage = copy
        }
    }

    func begin(kind: RemoteFileJobKind, _ prepare: () throws -> Void) throws -> RemoteReply {
        record.result.copy = RemoteCopySummary(destination: directory.path, removed: false, kind: kind)
        do {
            try prepare()
            record.result.stopped = true
        } catch {
            record.result.failures = [error.localizedDescription]
        }
        record.result.complete = true
        try journal.store(record)
        return record.result.failures.isEmpty ? .copyProgress(progress) : .result(record.result)
    }

    private func relocate(_ source: FolderParent, _ target: FolderParent, expected: String,
                          publishing: inout Bool) throws {
        if caseOnly {
            let temporary = FolderSlot(parent: source.directory, name: ".slug-rename-" + progress.job.uuidString)
            let middle = try FolderParent(source.directory, at: temporary)
            try check(slug_relocate(source.fd, source.slot.name, middle.fd, temporary.name))
            publishing = true
            guard try middle.identityAtName() == expected else { throw XMPStoreError.sourceChanged }
            if slug_relocate(middle.fd, temporary.name, target.fd, target.slot.name) != 0 {
                try check(slug_relocate(middle.fd, temporary.name, source.fd, source.slot.name))
                try check(fsync(source.fd))
                publishing = false
                throw XMPStoreError.sourceChanged
            }
        } else {
            try check(slug_relocate(source.fd, source.slot.name, target.fd, target.slot.name))
            publishing = true
        }
    }

    private func publish(_ source: FolderParent, _ root: FolderNode, _ target: FolderParent,
                         effect: RemoteFolderEffect, publishing: inout Bool) throws {
        let depth = max(source.slot.parent.count, target.slot.parent.count) + 1
        let installed = stage?.root.id ?? root.id
        let contents = stage?.inventory ?? snapshot
        record.result.uncertain = (effect.destination ?? effect.source ?? []).joined(separator: "/")
        record.result.complete = false
        try journal.store(record)
        guard try FolderInventory(root, depth: depth, duplicating: stage != nil) == snapshot else {
            throw XMPStoreError.sourceChanged
        }
        if let stage {
            guard try FolderInventory(stage.root, depth: depth) == stage.inventory else { throw XMPStoreError.sourceChanged }
        }
        try target.confirm()
        guard try source.identityAtName() == root.id else { throw XMPStoreError.sourceChanged }
        if let stage {
            try stage.publish(to: target)
            publishing = true
        } else {
            try relocate(source, target, expected: root.id, publishing: &publishing)
        }
        try check(fsync(source.fd))
        try check(fsync(target.fd))
        try source.confirm()
        let verified = try target.openRoot(expected: installed)
        guard try FolderInventory(verified, depth: depth) == contents,
              try target.identityAtName() == installed else { throw XMPStoreError.sourceChanged }
        let view = try directory.copyFolder(effect.opened)
        if effect.opened == directory.path || (effect.source != nil && effect.destination != nil) {
            guard view.dirID == directory.dirID else { throw XMPStoreError.sourceChanged }
        }
        opened = view
        let reverse = stage == nil && source.slot.parked == nil ? source.slot : nil
        record.folderProof = FolderProof(current: target.slot, reverse: reverse, id: installed,
                                         inventory: contents, viewID: view.dirID)
        record.result.saved = [record.result.uncertain ?? target.slot.name]
        record.result.uncertain = nil
        record.result.complete = true
    }

    func advance(stop: Bool) throws -> RemoteReply {
        guard !stop else { stage = nil; return .result(record.result) }
        guard let source = from, let target = to, let root = original, let effect = record.result.folder else {
            throw RemoteError("Choose the folder again.")
        }
        var publishing = false
        do {
            if let stage, progress.completed < snapshot.files.count {
                guard try source.identityAtName() == root.id, try stage.location.identityAtName() == stage.root.id else {
                    throw XMPStoreError.sourceChanged
                }
                let deadline = ContinuousClock.now + .milliseconds(40)
                let end = min(snapshot.files.count, progress.completed + 32)
                repeat {
                    try stage.copy(snapshot.files[progress.completed], from: root, snapshot: snapshot)
                    progress.completed += 1
                } while progress.completed < end && ContinuousClock.now < deadline
                return .copyProgress(progress)
            }
            record.result.stopped = false
            try publish(source, root, target, effect: effect, publishing: &publishing)
        } catch {
            record.result.stopped = false
            if !publishing {
                record.result.uncertain = nil
                record.result.complete = true
            }
            record.result.failures = [error.localizedDescription]
        }
        stage = nil
        try journal.store(record)
        return .result(record.result)
    }
}
