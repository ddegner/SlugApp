import Foundation
import FrameReviewMetadata
import SlugWire
import CSlugPlatform
#if os(Linux)
import Glibc
#else
import Darwin
#endif

extension Directory {
    /// Use no-replace renames throughout, including attempts to put a file
    /// back. A case-only change on a case-insensitive volume needs two moves.
    private func moveMember(_ member: CopiedGroup.Member, job: UUID,
                            publishing: inout Bool) throws -> CopiedGroup.Member {
        let file = member.file, name = member.destinationName
        try confirm()
        guard SlugWire.isLeaf(name), try info(file.name) == file else { throw XMPStoreError.sourceChanged }
        if file.name.utf8.elementsEqual(name.utf8) {
            return .init(file: file, parked: nil, proposedName: file.name, originalRevision: file.revision)
        }
        if let current = try info(name) {
            guard current.revision == file.revision else { throw RemoteError("\(name) already exists.") }
            let temporary = ".slug-rename-" + job.uuidString
            try check(slug_exchange(fd, file.name, temporary, 0))
            publishing = true
            if slug_exchange(fd, temporary, name, 0) < 0 {
                try check(slug_exchange(fd, temporary, file.name, 0))
                try check(fsync(fd))
                publishing = false
                throw XMPStoreError.sourceChanged
            }
        } else {
            try check(slug_exchange(fd, file.name, name, 0))
            publishing = true
        }
        try check(fsync(fd))
        try confirm()
        guard let installed = try info(name), installed.matchesMovedFile(file) else {
            throw XMPStoreError.sourceChanged
        }
        publishing = false
        return .init(file: installed, parked: nil, proposedName: file.name, originalRevision: file.revision)
    }

    /// Stop is between captures. If a later companion fails, try to restore
    /// every already-verified member without overwriting anything new.
    func renamePhoto(_ group: CopiedGroup, source: RemotePhoto, job: UUID,
                     publishing: inout Bool) throws -> (CopiedGroup, RemotePhoto) {
        var saved = CopiedGroup(key: group.key, path: path, directoryID: dirID, members: [])
        do {
            for member in group.members {
                saved.members.append(try moveMember(member, job: job, publishing: &publishing))
            }
            let row = try capture(from: saved.members.map(\.file))
            try noteRename(source, to: row)
            try validate(row)
            return (saved, row)
        } catch {
            for member in saved.members.reversed() {
                var rollingBack = false
                do { _ = try moveMember(member, job: job, publishing: &rollingBack) }
                catch { publishing = true }
            }
            throw error
        }
    }
}

func sameMovedFile(_ current: String, _ original: String) -> Bool {
    current.split(separator: ":").prefix(5) == original.split(separator: ":").prefix(5)
}

extension RemoteFile {
    /// A move can change ctime. Match device, inode, byte count and mtime
    /// with full nanosecond precision before accepting the new revision.
    func matchesMovedFile(_ original: RemoteFile) -> Bool {
        sameMovedFile(revision, original.revision)
    }
}
