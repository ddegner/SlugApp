import Foundation
import SlugWire
import FrameReviewMetadata

final class ServerCopyJob: ServerFileJob {
    private var steps = [CopiedGroup]()
    private var sources = [String: RemotePhoto]()
    private var trashDirectories = [String: String]()
    private var usesTrash: Bool { record.result.copy?.kind.usesTrash == true }
    private var inspected = [String: Directory.Membership]()

    var currentPath: [String] { steps[progress.completed].path }

    func prepare(plan: RemoteCopyPlan, choice: (RemoteCopyParent, Directory)?, rows: [RemotePhoto],
                 owner: (RemotePhoto) throws -> Directory) throws {
        guard let (issued, parent) = choice, issued.token == plan.parent,
              let destination = record.result.copy?.destination, rows.count == plan.items.count,
              plan.subfolder.map(SlugWire.isLeaf) != false else {
            throw RemoteError("Choose the destination again.")
        }
        try parent.confirm()
        var groups = [(RemotePhoto, [String], [CopiedGroup.Member])]()
        for (row, item) in zip(rows, plan.items) {
            let names = Set(item.names)
            let files = row.files.filter { names.contains($0.name) }
            guard RemotePhotoVersion(row) == item.photo, files.contains(where: \.kind.isImage),
                  files.count == item.names.count, files.count == names.count else {
                throw XMPStoreError.sourceChanged
            }
            try owner(row).validate(row)
            let path = destination + (plan.keepSubfolders ? row.relativeFolder : [])
            let members = files.map { CopiedGroup.Member(file: $0, parked: nil) }
            groups.append((row, path, members))
            sources[row.id] = row
            record.result.targets?[row.id] = RemoteTarget(row.relativeName)
        }
        var folders: [[String]: String] = [:]
        for (row, path, members) in groups {
            if folders[path] == nil { folders[path] = try parent.makeFolder(path).dirID }
            guard let id = folders[path] else { throw XMPStoreError.sourceChanged }
            steps.append(CopiedGroup(key: row.id, path: path, directoryID: id, members: members))
        }
    }

    private var renaming: Bool { record.result.copy?.kind == .rename }

    /// All in-place commands operate on the entire capture in its issued
    /// folder. Only Rename may supply a stem. Duplicate reserves its own.
    func prepareInPlace(_ targets: [RemotePhotoVersion], rows: [RemotePhoto], stems: [String] = [],
                        owner: (RemotePhoto) throws -> Directory) throws {
        guard rows.count == targets.count, renaming ? stems.count == rows.count : stems.isEmpty else {
            throw XMPStoreError.sourceChanged
        }
        var reserved = [String: DuplicateNames]()
        for (index, row) in rows.enumerated() {
            guard RemotePhotoVersion(row) == targets[index] else { throw XMPStoreError.sourceChanged }
            let folder = try owner(row)
            try folder.validate(row)
            let members: [CopiedGroup.Member]
            switch record.result.copy?.kind {
            case .duplicate:
                if reserved[folder.dirID] == nil { reserved[folder.dirID] = try DuplicateNames(folder) }
                guard let names = try reserved[folder.dirID]?.reserve(row) else { throw XMPStoreError.sourceChanged }
                members = zip(row.files, names).map { .init(file: $0, parked: nil, proposedName: $1) }
            case .rename:
                members = try renamedMembers(of: row, stem: stems[index])
            case .trash:
                members = row.files.map { .init(file: $0, parked: nil) }
            default: throw XMPStoreError.sourceChanged
            }
            record.result.targets?[row.id] = RemoteTarget(row.relativeName)
            if renaming && members.allSatisfy({ $0.file.name.utf8.elementsEqual($0.destinationName.utf8) }) {
                record.result.targets?[row.id]?.state = .unchanged
                continue
            }
            steps.append(CopiedGroup(key: row.id, path: folder.path, directoryID: folder.dirID, members: members))
            sources[row.id] = row
        }
    }

    private func renamedMembers(of row: RemotePhoto, stem: String) throws -> [CopiedGroup.Member] {
        guard SlugWire.isLeaf(stem), !stem.contains(":"), stem.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw RemoteError("Check the selected photo and its new filename.")
        }
        return try row.files.map { file in
            let suffix = MediaFileKind.companionExtension(file.name as NSString)
            let name = stem + "." + suffix
            guard SlugWire.isLeaf(name), MediaFileKind.companionExtension(name as NSString) == suffix else {
                throw RemoteError("Choose a name that preserves the \(MetadataReadOrder.Source.sidecar.title) files of \(row.name).")
            }
            return .init(file: file, parked: nil, proposedName: name)
        }
    }

    func prepare(reversing old: Receipt, remainingOnly: Bool = false,
                 owner: (RemotePhoto) throws -> Directory) throws {
        guard var groups = old.copies, !groups.isEmpty, old.result.complete,
              old.result.uncertain == nil else { throw RemoteError("No verified photos to undo.") }
        if remainingOnly {
            groups = try journal.remainingTrash(groups, in: directory)
            guard !groups.isEmpty else { throw RemoteError("This batch is no longer in Server Trash.") }
        }
        for group in groups.reversed() {
            guard let target = old.result.targets?[group.key] else { throw XMPStoreError.sourceChanged }
            let folder = try directory.copyFolder(group.path)
            guard folder.dirID == group.directoryID else { throw XMPStoreError.sourceChanged }
            let members = try group.members.map { previous -> CopiedGroup.Member in
                guard let file = try folder.storedMember(previous),
                      journal.recognizes(previous.file.revision, as: file.revision) else {
                    throw RemoteError("\(previous.file.name) changed since the operation.")
                }
                return .init(file: file, parked: previous.parked, proposedName: previous.proposedName,
                             originalRevision: previous.originalRevision, trashDirectoryID: previous.trashDirectoryID)
            }
            var key = group.key
            if renaming {
                guard let moved = old.result.photos[key] else { throw XMPStoreError.sourceChanged }
                let source = try owner(moved)
                guard source.dirID == folder.dirID else { throw XMPStoreError.sourceChanged }
                let row = try source.capture(from: members.map(\.file))
                try source.validate(row)
                key = row.id
                sources[key] = row
                record.result.targets?[key] = RemoteTarget(row.relativeName)
            } else {
                record.result.targets?[key] = RemoteTarget(target.name)
            }
            steps.append(CopiedGroup(key: key, path: group.path, directoryID: group.directoryID, members: members))
        }
    }

    func prepareGroups(_ prepare: () throws -> Void) throws -> RemoteReply {
        try begin {
            try prepare()
            for groups in Dictionary(grouping: steps, by: \.directoryID).values {
                try inspect(groups, in: directory.copyFolder(groups[0].path))
            }
            progress = RemoteCopyProgress(job: progress.job, total: steps.count)
        }
    }

    private func inspect(_ groups: [CopiedGroup], in folder: Directory) throws {
        inspected[folder.dirID] = try folder.checkCopies(groups, removing: removing && !renaming,
                                                       renaming: renaming, trashing: usesTrash && removing)
    }

    private func inspectRemaining(in folder: Directory) throws {
        try inspect(steps[progress.completed...].filter { $0.directoryID == folder.dirID }, in: folder)
    }

    private func publishTrash(_ step: CopiedGroup, in folder: Directory,
                              publishing: inout Bool) throws -> CopiedGroup {
        let trash: UUID
        let id: String
        guard let target = record.result.targets?[step.key] else { throw XMPStoreError.sourceChanged }
        if removing {
            trash = progress.job
            if let existing = trashDirectories[folder.dirID] {
                id = existing
            } else {
                id = try folder.makeTrash(trash)
                trashDirectories[folder.dirID] = id
                try inspectRemaining(in: folder)
            }
        } else {
            guard let previous = step.members.first?.parked, let stored = step.members.first?.trashDirectoryID,
                  step.members.allSatisfy({ $0.parked == previous && $0.trashDirectoryID == stored }) else {
                throw XMPStoreError.sourceChanged
            }
            trash = previous
            id = stored
        }
        try willPublish(target.name, key: step.key, move: step)
        guard try folder.stamp() == inspected[folder.dirID] else { throw XMPStoreError.sourceChanged }
        let moved = try folder.moveToOrFromTrash(step, trash: trash, directoryID: id,
                                                 removing: removing, publishing: &publishing)
        publishing = true
        let relative = Array(step.path.dropFirst(directory.path.count))
        if !removing {
            let source = try Directory(root: directory.root, expected: directory.rootID, path: step.path, relativeFolder: relative)
            guard source.dirID == step.directoryID else { throw XMPStoreError.sourceChanged }
            record.result.photos[step.key] = try source.capture(from: moved.members.map(\.file))
        }
        var replacements = [String: String]()
        for (member, installed) in zip(step.members, moved.members) {
            if let before = member.originalRevision {
                record.restored(before, to: installed.file.revision)
                if member.file.kind.isImage { replacements[before] = installed.file.revision }
            }
            record.result.saved.append((relative + [installed.file.name]).joined(separator: "/"))
        }
        record.result.targets?[step.key]?.replacedImages = replacements
        record.copies?.append(moved)
        record.pendingMove = nil
        record.result.uncertain = nil
        publishing = false
        return moved
    }

    func advance(stop: Bool, owner: (RemotePhoto) throws -> Directory) throws -> RemoteReply {
        if stop { return .result(record.result) }
        let step = steps[progress.completed]
        var saved = CopiedGroup(key: step.key, path: step.path, directoryID: step.directoryID, members: [])
        var publishing = false
        do {
            let source = try sources[step.key].map { row in
                let folder = try owner(row)
                try folder.validate(row)
                return folder
            }
            let folder = try directory.copyFolder(step.path)
            guard folder.dirID == step.directoryID else { throw XMPStoreError.sourceChanged }
            if try folder.stamp() != inspected[folder.dirID] {
                try inspectRemaining(in: folder)
            }
            if usesTrash {
                let before = inspected[folder.dirID]
                saved = try publishTrash(step, in: folder, publishing: &publishing)
                let after = try folder.stamp()
                inspected[folder.dirID] = after
                if removing, let source, let row = sources[step.key], let before {
                    source.noteRemoval(row, from: before, to: after)
                }
            } else if renaming {
                guard let source, let row = sources[step.key] else { throw XMPStoreError.sourceChanged }
                try willPublish(row.relativeName, key: step.key, move: step)
                guard try source.stamp() == inspected[folder.dirID] else { throw XMPStoreError.sourceChanged }
                let (published, updated) = try source.renamePhoto(step, source: row, job: progress.job, publishing: &publishing)
                record.result.photos[step.key] = updated
                var replacements = [String: String]()
                for (original, moved) in zip(step.members, published.members) {
                    if let before = original.originalRevision { record.restored(before, to: moved.file.revision) }
                    if original.file.kind.isImage { replacements[original.file.revision] = moved.file.revision }
                    if !original.file.name.utf8.elementsEqual(moved.file.name.utf8) {
                        record.result.saved.append((updated.relativeFolder + [moved.file.name]).joined(separator: "/"))
                    }
                }
                record.result.targets?[step.key]?.replacedImages = replacements
                record.result.uncertain = nil
                record.pendingMove = nil
                record.copies?.append(published)
                saved = published
                inspected[folder.dirID] = try folder.stamp()
            } else {
                let before = inspected[folder.dirID]
                for member in step.members {
                    let path = (step.path + [member.destinationName]).joined(separator: "/")
                    try willPublish(path, key: step.key)
                    guard try folder.stamp() == inspected[folder.dirID] else { throw XMPStoreError.sourceChanged }
                    let copy: CopiedGroup.Member
                    if let source {
                        copy = try folder.copyFile(member.file, from: source, named: member.destinationName, publishing: &publishing)
                    } else {
                        copy = try folder.reverseCopy(member, removing: removing, publishing: &publishing)
                    }
                    if let before = member.originalRevision { record.restored(before, to: copy.file.revision) }
                    saved.members.append(copy)
                    if saved.members.count == 1 { record.copies?.append(saved) }
                    else { record.copies?[progress.completed] = saved }
                    record.result.saved.append(path)
                    record.result.uncertain = nil
                    publishing = false
                    inspected[folder.dirID] = try folder.stamp()
                }
                if let source, source.dirID == folder.dirID, let before, let after = inspected[folder.dirID] {
                    source.didDuplicate(from: before, to: after)
                }
            }
        } catch {
            let name = record.result.uncertain ?? record.result.targets?[step.key]?.name ?? "Copy"
            return try failure("\(name) — \(error.localizedDescription)", publishing: publishing,
                               key: step.key, partial: !saved.members.isEmpty)
        }
        return try finishedGroup(step.key)
    }
}

/// Reserve a name before publication, including orphan sidecars and files
/// excluded from the Contact Sheet. The final worker check also detects
/// filesystem aliases and arrivals since this scan.
private struct DuplicateNames {
    private var names = Set<String>()
    private var neighbors = [String: [String]]()

    init(_ folder: Directory) throws {
        try folder.forEachEntry { name, _ in remember(name) }
    }

    private mutating func remember(_ name: String) {
        names.insert(name.lowercased())
        let key = MediaFileKind.captureStem(name as NSString).lowercased()
        neighbors[key, default: []].append(name)
    }

    mutating func reserve(_ row: RemotePhoto) throws -> [String] {
        let stem = MediaFileKind.captureStem(row.name as NSString)
        let extensions = row.files.map { MediaFileKind.companionExtension($0.name as NSString) }
        for number in 1...(names.count + 1) {
            let leaves = DuplicatePhotoName.leaves(stem: stem, extensions: extensions, number: number, limit: 255)
            guard let first = leaves.first, leaves.allSatisfy(SlugWire.isLeaf),
                  Set(leaves.map { $0.lowercased() }).count == leaves.count else {
                throw RemoteError("Cannot give every file of \(row.name) a distinct name.")
            }
            let key = MediaFileKind.captureStem(first as NSString).lowercased()
            if leaves.contains(where: { names.contains($0.lowercased()) }) { continue }
            if let existing = neighbors[key], !PlannedPhotoMember.keepsSeparate(leaves, from: existing) { continue }
            for name in leaves { remember(name) }
            return leaves
        }
        throw RemoteError("No safe duplicate name for \(row.name).")
    }
}
