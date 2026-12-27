import Foundation
import Testing
@testable import FrameReviewCore

struct ReviewFolderMoveTests {
    @Test func moveKeepsTheWholeDirectoryAndItsIdentity() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let nested = fixture.source.appending(path: "Nested", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: false)
        try Data([4, 5]).write(to: nested.appending(path: "Notes.txt"))
        let plan = try FileOperations.previewReviewFolderMove(fixture.source, into: fixture.output)
        let operations = try FileOperations(journalURL: fixture.root.appending(path: "Transfers.sqlite"))
        try await operations.moveReviewFolder(plan)
        #expect(!FileManager.default.fileExists(atPath: fixture.source.path))
        #expect(FolderScanRootIdentity.identity(at: plan.destination) == plan.sourceIdentity)
        #expect(try Data(contentsOf: plan.destination.appending(path: "Keep.JPG")) == fixture.bytes)
        #expect(try Data(contentsOf: plan.destination.appending(path: "Nested/Notes.txt")) == Data([4, 5]))
    }

    @Test(arguments: ["source", "parent", "destination"])
    func replacedDirectoryCannotReuseThePlan(_ replaced: String) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let plan = try FileOperations.previewReviewFolderMove(fixture.source, into: fixture.output)
        let original = switch replaced {
        case "source": fixture.source
        case "parent": fixture.source.deletingLastPathComponent()
        default: fixture.output
        }
        let parked = fixture.root.appending(path: "Parked", directoryHint: .isDirectory)
        try FileManager.default.moveItem(at: original, to: parked)
        try FileManager.default.createDirectory(at: original, withIntermediateDirectories: false)
        if replaced == "parent" {
            try FileManager.default.createDirectory(at: fixture.source, withIntermediateDirectories: false)
        }
        let operations = try FileOperations(journalURL: fixture.root.appending(path: "Transfers.sqlite"))
        await #expect(throws: (any Error).self) { try await operations.moveReviewFolder(plan) }
        #expect(!FileManager.default.fileExists(atPath: plan.destination.path))
        let kept = replaced == "source" ? parked : replaced == "parent" ? parked.appending(path: "Source") : fixture.source
        #expect(try Data(contentsOf: kept.appending(path: "Keep.JPG")) == fixture.bytes)
    }

    @Test func aCollisionAppearingAfterPreviewIsNeverMergedOrOverwritten() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let plan = try FileOperations.previewReviewFolderMove(fixture.source, into: fixture.output)
        try FileManager.default.createDirectory(at: plan.destination, withIntermediateDirectories: false)
        try Data([99]).write(to: plan.destination.appending(path: "Keep.JPG"))
        let operations = try FileOperations(journalURL: fixture.root.appending(path: "Transfers.sqlite"))
        await #expect(throws: (any Error).self) { try await operations.moveReviewFolder(plan) }
        #expect(try Data(contentsOf: fixture.source.appending(path: "Keep.JPG")) == fixture.bytes)
        #expect(try Data(contentsOf: plan.destination.appending(path: "Keep.JPG")) == Data([99]))
    }

    @Test func duplicateCopiesTheWholeFolderUnderAnUnusedSiblingName() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let files = FileManager.default
        let nested = fixture.source.appending(path: "Nested", directoryHint: .isDirectory)
        try files.createDirectory(at: nested, withIntermediateDirectories: false)
        try Data([4, 5]).write(to: nested.appending(path: "Notes.txt"))
        try Data([7]).write(to: nested.appending(path: ".notes"))
        try files.createDirectory(at: nested.appending(path: "Empty"), withIntermediateDirectories: false)
        let identity = try #require(FolderScanRootIdentity.identity(at: fixture.source))
        let operations = try FileOperations(journalURL: fixture.root.appending(path: "Transfers.sqlite"))

        let first = try await operations.duplicateReviewFolder(fixture.source, identity: identity)
        let second = try await operations.duplicateReviewFolder(fixture.source, identity: identity)
        #expect(first.lastPathComponent == "Source copy")
        #expect(second.lastPathComponent == "Source copy 2")
        for folder in [first, second] {
            #expect(folder.deletingLastPathComponent().path == fixture.source.deletingLastPathComponent().resolvingSymlinksInPath().path)
            #expect(try Data(contentsOf: folder.appending(path: "Keep.JPG")) == fixture.bytes)
            #expect(try Data(contentsOf: folder.appending(path: "Nested/Notes.txt")) == Data([4, 5]))
            #expect(try Data(contentsOf: folder.appending(path: "Nested/.notes")) == Data([7]))
            #expect(try files.contentsOfDirectory(atPath: folder.appending(path: "Nested/Empty").path).isEmpty)
        }
        #expect(FolderScanRootIdentity.identity(at: fixture.source) == identity)
    }

    private func changeStatusOnly(_ file: URL) throws {
        let before = try FileVersion.read(file)
        let manager = FileManager.default
        let mode = try #require(manager.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber)
        try manager.setAttributes([.posixPermissions: mode.intValue ^ 0o100], ofItemAtPath: file.path)
        try manager.setAttributes([.posixPermissions: mode], ofItemAtPath: file.path)
        let after = try FileVersion.read(file)
        try #require(after.matchesAfterRename(before) && after.changed != before.changed)
    }

    @Test func folderCopyHistoryRejectsChangedBytesEvenWithTheOriginalSizeAndDate() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let nested = fixture.source.appending(path: "Nested")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: false)
        let source = nested.appending(path: "Keep.JPG")
        try fixture.bytes.write(to: source)
        let modified = Date(timeIntervalSince1970: 1_000_000_000)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: source.path)
        let ops = try FileOperations(journalURL: fixture.root.appending(path: "Transfers.sqlite"))
        let plan = try FileOperations.previewReviewFolderTransfer(fixture.source, into: fixture.output, action: .copy)
        let receipt = try await ops.copyReviewFolder(plan)
        let other = try await ops.duplicateFolderReceipt(fixture.source, identity: plan.sourceIdentity)
        let copy = receipt.original.appending(path: "Nested/Keep.JPG")
        let original = try FileVersion.read(copy)
        let writer = try FileHandle(forWritingTo: copy)
        try writer.write(contentsOf: Data([4, 5, 6]))
        try writer.close()
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: copy.path)
        try #require(try FileVersion.read(copy).matchesAfterRename(original))
        // Undo visits the intact duplicate first. A conflict must stop the whole set.
        await #expect(throws: FileOperationError.self) {
            _ = try await ops.reverseFolderLocations([receipt, other]) { _ in Issue.record("Partially undid the folder set") }
        }
        #expect(try Data(contentsOf: other.original.appending(path: "Keep.JPG")) == fixture.bytes)
        #expect(try Data(contentsOf: copy) == Data([4, 5, 6]))
        #expect(try Data(contentsOf: source) == fixture.bytes)
    }

    @Test func copyUndoAndRedoVerifyTheWholeFolderBeforeTouchingIt() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let identity = try #require(FolderScanRootIdentity.identity(at: fixture.source))
        let ops = try FileOperations(journalURL: fixture.root.appending(path: "Transfers.sqlite"))
        let original = try await ops.duplicateFolderReceipt(fixture.source, identity: identity)
        try changeStatusOnly(original.original.appending(path: "Keep.JPG"))
        #expect(throws: FileOperationError.self) { _ = try original.validated(forReversal: false) }
        let trashed = try await ops.reverseFolderLocations([original]) { _ in }
        let trash = try #require(trashed.first?.trash)
        try changeStatusOnly(trash.appending(path: "Keep.JPG"))
        #expect(!FileManager.default.fileExists(atPath: original.original.path))
        let restored = try await ops.reverseFolderLocations(trashed) { _ in }
        let copy = original.original.appending(path: "Keep.JPG")
        #expect(try Data(contentsOf: copy) == fixture.bytes)
        #expect(try restored.first?.snapshot.files["Keep.JPG"] == FileVersion.read(copy))
        #expect(restored.first?.copyDigests == original.copyDigests)
        let later = original.original.appending(path: "Later.txt")
        try Data([22]).write(to: later)
        await #expect(throws: (any Error).self) { try await ops.reverseFolderLocations(restored) { _ in } }
        #expect(try Data(contentsOf: later) == Data([22]))
    }

    @Test(arguments: ["exact item", "link", "occupied"])
    func trashAccessIsLimitedToTheRecordedItem(_ scenario: String) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let files = FileManager.default
        let parent = try JobDirectory(url: fixture.source.deletingLastPathComponent(), writable: true)
        let snapshot = try FolderSnapshot(JobDirectory(url: fixture.source, writable: false))
        let trash = fixture.output.appending(path: "Renamed by Finder", directoryHint: .isDirectory)
        let physical = scenario == "link" ? fixture.output.appending(path: "Other") : trash
        try files.moveItem(at: fixture.source, to: physical)
        if scenario == "link" { try files.createSymbolicLink(at: trash, withDestinationURL: physical) }
        let collision = URL(fileURLWithPath: fixture.source.path, isDirectory: false)
        if scenario == "occupied" { try Data([9]).write(to: collision) }
        let receipt = FolderLocationReceipt(original: fixture.source, trash: trash, parent: parent.identity,
                                            volume: parent.volumeUUID, snapshot: snapshot)
        // Search and rename a known child, but do not list the container.
        try files.setAttributes([.posixPermissions: 0o300], ofItemAtPath: fixture.output.path)
        defer { try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fixture.output.path) }
        let ops = try FileOperations(journalURL: fixture.root.appending(path: "Files.sqlite"))
        let request = FolderRequest.reverse(.location(receipt))
        if scenario == "exact item" {
            try changeStatusOnly(trash.appending(path: "Keep.JPG"))
            let undo = try await ops.performFolderJob(id: UUID(), requests: [request])
            #expect(undo.complete)
            #expect(try Data(contentsOf: fixture.source.appending(path: "Keep.JPG")) == fixture.bytes)
        } else {
            await #expect(throws: (any Error).self) { try await ops.performFolderJob(id: UUID(), requests: [request]) }
            #expect(try Data(contentsOf: physical.appending(path: "Keep.JPG")) == fixture.bytes)
            if scenario == "occupied" { #expect(try Data(contentsOf: collision) == Data([9])) }
        }
    }

    @Test func stagingCleanupNeverDeletesForeignOrReplacedFiles() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let root = try JobDirectory(url: fixture.output, writable: true)
        let stage = try root.createSubfolder("Staged")
        let nested = try stage.createSubfolder("Subfolder")
        let owned = nested.url.appending(path: "Owned.txt")
        let replaced = nested.url.appending(path: "Replaced.txt")
        let extra = stage.url.appending(path: "Extra.txt")
        try Data([1]).write(to: owned)
        try Data([2]).write(to: replaced)
        let snapshot = try FolderSnapshot(stage)
        try Data([3]).write(to: extra)
        try Data([4]).write(to: replaced, options: .atomic)
        snapshot.discardUnpublished(in: root, name: "Staged")
        #expect(!FileManager.default.fileExists(atPath: owned.path))
        #expect(try Data(contentsOf: extra) == Data([3]))
        #expect(try Data(contentsOf: replaced) == Data([4]))
    }

    @Test func duplicateRejectsLinksWithoutPublishingAnyPartOfTheTree() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let files = FileManager.default
        try files.createSymbolicLink(at: fixture.source.appending(path: "Outside"), withDestinationURL: fixture.output)
        let identity = try #require(FolderScanRootIdentity.identity(at: fixture.source))
        let operations = try FileOperations(journalURL: fixture.root.appending(path: "Transfers.sqlite"))
        await #expect(throws: (any Error).self) { try await operations.duplicateReviewFolder(fixture.source, identity: identity) }
        #expect(try files.contentsOfDirectory(atPath: fixture.source.deletingLastPathComponent().path) == ["Source"])
        #expect(try Data(contentsOf: fixture.source.appending(path: "Keep.JPG")) == fixture.bytes)
    }

    @Test func selfDescendantSameParentAndSymlinkSourcesAreRejected() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let nested = fixture.source.appending(path: "Nested", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: false)
        for output in [fixture.source, nested, fixture.source.deletingLastPathComponent()] {
            #expect(throws: (any Error).self) { try FileOperations.previewReviewFolderMove(fixture.source, into: output) }
        }
        let link = fixture.root.appending(path: "Link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: fixture.source)
        #expect(throws: (any Error).self) { try FileOperations.previewReviewFolderMove(link, into: fixture.output) }
        #expect(try Data(contentsOf: fixture.source.appending(path: "Keep.JPG")) == fixture.bytes)
    }

    @Test(arguments: [false, true])
    func captureOneReferencesAndUnavailableProtectionPreventMoves(unavailable: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let plan = try FileOperations.previewReviewFolderMove(fixture.source, into: fixture.output)
        let protected: Set<URL>? = unavailable ? nil : [fixture.source.appending(path: "Keep.JPG")]
        let operations = try FileOperations(journalURL: fixture.root.appending(path: "Transfers.sqlite"),
                                            captureOneProtectedSources: protected)
        await #expect(throws: (any Error).self) { try await operations.moveReviewFolder(plan) }
        await #expect(throws: (any Error).self) {
            try await operations.trashReviewFolder(fixture.source, identity: plan.sourceIdentity)
        }
        #expect(try Data(contentsOf: fixture.source.appending(path: "Keep.JPG")) == fixture.bytes)
        #expect(!FileManager.default.fileExists(atPath: plan.destination.path))
    }

    @Test func anUnopenedFolderWithAnInterruptedTransferCannotMoveOrRename() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let operations = try FileOperations(journalURL: fixture.root.appending(path: "Transfers.sqlite"))
        _ = try await operations.planCopy(groups: [[fixture.source.appending(path: "Keep.JPG")]], primary: fixture.output)
        let plan = try FileOperations.previewReviewFolderMove(fixture.source, into: fixture.output)
        await #expect(throws: (any Error).self) { try await operations.moveReviewFolder(plan) }
        let identity = try #require(FolderScanRootIdentity.identity(at: fixture.source))
        let renamed = fixture.source.deletingLastPathComponent().appending(path: "Renamed", directoryHint: .isDirectory)
        await #expect(throws: (any Error).self) {
            try await operations.renameReviewFolder(fixture.source, to: renamed, identity: identity)
        }
        await #expect(throws: (any Error).self) {
            try await operations.trashReviewFolder(fixture.source, identity: identity)
        }
        #expect(try Data(contentsOf: fixture.source.appending(path: "Keep.JPG")) == fixture.bytes)
        #expect(!FileManager.default.fileExists(atPath: plan.destination.path))
        #expect(!FileManager.default.fileExists(atPath: renamed.path))
    }

    @Test func folderContainmentHandlesAliasesSimilarPrefixesAndCaseSensitivity() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let mixed = fixture.root.appending(path: "Input/Shoot", directoryHint: .isDirectory)
        let sibling = fixture.root.appending(path: "Input/Shoot 2", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: mixed, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: true)
        let alias = fixture.root.appending(path: "InputAlias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: fixture.root.appending(path: "Input"))
        let aliasedMixed = alias.appending(path: "Shoot", directoryHint: .isDirectory)

        let idInMixed = PhotoLibrary.captureID(for: mixed.appending(path: "Frame.JPG"), caseSensitive: false)
        let idInSibling = PhotoLibrary.captureID(for: sibling.appending(path: "Frame.JPG"), caseSensitive: false)
        let ambiguousID = "ambiguous-file:" + mixed.appending(path: "Pair.JPEG").path

        #expect(PhotoLibrary.captureID(idInMixed, isWithin: aliasedMixed))
        #expect(PhotoLibrary.captureID(idInMixed, isWithin: aliasedMixed, caseSensitive: false))
        #expect(PhotoLibrary.fileURL(aliasedMixed.appending(path: "Future.jpg"), isWithin: mixed, caseSensitive: false))
        #expect(!PhotoLibrary.captureID(idInSibling, isWithin: aliasedMixed, caseSensitive: false))
        #expect(PhotoLibrary.captureID(ambiguousID, isWithin: aliasedMixed))
        #expect(!PhotoLibrary.captureID(idInSibling, isWithin: mixed))
        #expect(!PhotoLibrary.captureID(idInMixed, isWithin: sibling))

        let caseSensitiveID = PhotoLibrary.captureID(for: mixed.appending(path: "Frame.JPG"), caseSensitive: true)
        let wrongCaseFolder = fixture.root.appending(path: "Input/shoot", directoryHint: .isDirectory)
        #expect(PhotoLibrary.captureID(caseSensitiveID, isWithin: mixed, caseSensitive: true))
        #expect(!PhotoLibrary.captureID(caseSensitiveID, isWithin: wrongCaseFolder, caseSensitive: true))
    }

    @Test(arguments: [FolderCheckpoint.prepared, .published])
    func copyRecoveryUsesTheLastCommittedProof(at checkpoint: FolderCheckpoint) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let journal = fixture.root.appending(path: "Files.sqlite")
        let interrupted = fixture.root.appending(path: "Interrupted.sqlite")
        let ops = try FileOperations(journalURL: journal)
        let plan = try FileOperations.previewReviewFolderTransfer(fixture.source, into: fixture.output, action: .copy)
        let id = UUID()
        let job = try await ops.performFolderJob(id: id, requests: [.transfer(plan)]) { _, step in
            guard step == checkpoint else { return }
            // Snapshot the committed SQLite state *before* unwinding can record the error.
            try FileManager.default.copyItem(at: journal, to: interrupted)
            throw CocoaError(.fileWriteUnknown)
        }
        #expect(!job.complete)
        let reopened = try FileOperations(journalURL: interrupted)
        let recovered = try #require(try await reopened.recoverFolderJobs().first)
        #expect(recovered.id == id)
        #expect(try Data(contentsOf: fixture.source.appending(path: "Keep.JPG")) == fixture.bytes)
        if checkpoint == .published {
            #expect(job.items.first?.outcome == .uncertain)
            #expect(recovered.complete)
            #expect(recovered.locations.first?.original == plan.destination)
            #expect(try Data(contentsOf: plan.destination.appending(path: "Keep.JPG")) == fixture.bytes)
            let trashed = try await reopened.reverseFolderLocations(recovered.locations) { _ in }
            #expect(!FileManager.default.fileExists(atPath: plan.destination.path))
            _ = try await reopened.reverseFolderLocations(trashed) { _ in }
        } else {
            #expect(job.items.first?.outcome == .failed)
            #expect(recovered.verified.isEmpty)
            #expect(!FileManager.default.fileExists(atPath: plan.destination.path))
        }
        try await reopened.finishFolderJob(id)
        #expect(try await reopened.recoverFolderJobs().isEmpty)
    }

    @Test(arguments: ["member", "root", "symlink", "parent"])
    func recoveryNeverGrantsUndoForAnEditedOrSubstitutedTree(_ replaced: String) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let files = FileManager.default
        let journal = fixture.root.appending(path: "Files.sqlite")
        let ops = try FileOperations(journalURL: journal)
        let identity = try #require(FolderScanRootIdentity.identity(at: fixture.source))
        let job = try await ops.performFolderJob(id: UUID(), requests: [.duplicate(fixture.source, identity)])
        let destination = try #require(job.locations.first?.original)
        let parked = fixture.root.appending(path: "Parked", directoryHint: .isDirectory)
        if replaced == "parent" {
            try files.moveItem(at: destination.deletingLastPathComponent(), to: parked)
            try files.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: false)
            try files.moveItem(at: parked.appending(path: destination.lastPathComponent), to: destination)
        } else if replaced == "member" {
            try Data([8]).write(to: destination.appending(path: "Keep.JPG"))
        } else {
            try files.moveItem(at: destination, to: parked)
            if replaced == "symlink" { try files.createSymbolicLink(at: destination, withDestinationURL: parked) }
            else { try files.copyItem(at: parked, to: destination) }
        }
        let reopened = try FileOperations(journalURL: journal)
        let result = try #require(try await reopened.recoverFolderJobs().first)
        #expect(result.items.first?.outcome == .uncertain)
        #expect(result.locations.isEmpty)
        await #expect(throws: (any Error).self) { try await reopened.reverseFolderLocations(job.locations) { _ in } }
        #expect(try Data(contentsOf: destination.appending(path: "Keep.JPG")) == (replaced == "member" ? Data([8]) : fixture.bytes))
    }

    @Test(arguments: [true, false])
    func stopBeforeFolderPublicationKeepsTheWholeRequestUnattempted(trashing: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let journal = fixture.root.appending(path: "Files.sqlite")
        let ops = try FileOperations(journalURL: journal)
        let identity = try #require(FolderScanRootIdentity.identity(at: fixture.source))
        let first: FolderRequest = trashing ? .trash(fixture.source, identity) : .duplicate(fixture.source, identity)
        let job = try await Task {
            try await ops.performFolderJob(id: UUID(), requests: [first, .duplicate(fixture.source, identity)]) { _, step in
                if step == .prepared { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }.value
        #expect(job.stopped)
        #expect(job.items.map(\.outcome) == [.unattempted, .unattempted])
        #expect(job.receipts.isEmpty)
        let reopened = try FileOperations(journalURL: journal)
        let recovered = try #require(try await reopened.recoverFolderJobs().first)
        #expect(recovered.stopped)
        #expect(recovered.items.map(\.outcome) == job.items.map(\.outcome))
        #expect(try Data(contentsOf: fixture.source.appending(path: "Keep.JPG")) == fixture.bytes)
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.source.deletingLastPathComponent().path) == ["Source"])
    }

    @Test(arguments: [1, 2])
    func stopAfterPublicationVerifiesTheCurrentCopyAndDoesNotStartTheNext(count: Int) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let journal = fixture.root.appending(path: "Files.sqlite")
        let ops = try FileOperations(journalURL: journal)
        let identity = try #require(FolderScanRootIdentity.identity(at: fixture.source))
        let requests = Array(repeating: FolderRequest.duplicate(fixture.source, identity), count: count)
        let job = try await Task {
            try await ops.performFolderJob(id: UUID(), requests: requests) { _, step in
                if step == .published { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }.value
        #expect(job.stopped)
        #expect(!job.complete)
        let expected: [OperationOutcome] = count == 1 ? [.verified] : [.verified, .unattempted]
        #expect(job.items.map(\.outcome) == expected)
        #expect(job.locations.count == 1)
        let reopened = try FileOperations(journalURL: journal)
        let recovered = try #require(try await reopened.recoverFolderJobs().first)
        #expect(recovered.stopped)
        #expect(recovered.items.map(\.outcome) == expected)
        #expect(!FileManager.default.fileExists(atPath: fixture.root.appending(path: "Input/Source copy 2").path))
    }

    @Test(arguments: [false, true])
    func relaunchCleansOnlyAProvenUnpublishedStage(changed: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let url = fixture.root.appending(path: "Files.sqlite")
        let output = try JobDirectory(url: fixture.output, writable: true)
        let stage = try output.createSubfolder(".frame-review-folder-copy-" + UUID().uuidString)
        let tree = try stage.createSubfolder("Source")
        let member = tree.url.appending(path: "Keep.JPG")
        try fixture.bytes.write(to: member)
        let plan = try FileOperations.previewReviewFolderTransfer(fixture.source, into: fixture.output, action: .copy)
        let receipt = FolderLocationReceipt(original: plan.destination, trash: nil, parent: output.identity,
                                            volume: output.volumeUUID, snapshot: try FolderSnapshot(tree))
        var item = FolderRequest.transfer(plan).intent
        item.receipt = .location(receipt)
        item.staging = stage.url
        item.stagingIdentity = stage.identity
        item.outcome = .uncertain
        try OperationJournal(url: url).beginFolderJob(.init(id: UUID(), items: [item]))
        if changed { try Data([17]).write(to: member) }
        let worker = try FileOperations(journalURL: url)
        for _ in 0..<2 {
            let job = try #require(try await worker.recoverFolderJobs().first)
            #expect(job.items.first?.outcome == (changed ? .uncertain : .failed))
            #expect(job.receipts.isEmpty)
            #expect(!FileManager.default.fileExists(atPath: plan.destination.path))
            #expect(FileManager.default.fileExists(atPath: stage.url.path) == changed)
        }
        if changed { #expect(try Data(contentsOf: member) == Data([17])) }
    }

    @Test(arguments: ["empty", "replaced", "new file"])
    func afterPublicationOnlyTheOwnedEmptyStageCanBeRemoved(_ scenario: String) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let database = fixture.root.appending(path: "Files.sqlite")
        let worker = try FileOperations(journalURL: database)
        let plan = try FileOperations.previewReviewFolderTransfer(fixture.source, into: fixture.output, action: .copy)
        let parent = try JobDirectory(url: fixture.output, writable: true)
        let stage = try parent.createSubfolder(".frame-review-folder-copy-" + UUID().uuidString)
        var item = FolderRequest.transfer(plan).intent
        item.staging = stage.url
        item.stagingIdentity = stage.identity
        item.receipt = .location(try await worker.copyReviewFolder(plan))
        item.outcome = .uncertain
        let files = FileManager.default
        try OperationJournal(url: database).beginFolderJob(.init(id: UUID(), items: [item]))
        if scenario == "replaced" {
            try files.moveItem(at: stage.url, to: fixture.root.appending(path: "Parked"))
            try files.createDirectory(at: stage.url, withIntermediateDirectories: false)
        } else if scenario == "new file" {
            try Data([11]).write(to: stage.url.appending(path: "Other"))
        }
        let job = try #require(try await worker.recoverFolderJobs().first)
        #expect(job.complete)
        #expect(files.fileExists(atPath: stage.url.path) == (scenario != "empty"))
        if scenario == "new file" { #expect(try Data(contentsOf: stage.url.appending(path: "Other")) == Data([11])) }
        #expect(try Data(contentsOf: plan.destination.appending(path: "Keep.JPG")) == fixture.bytes)
    }

    @Test(arguments: ["move", "rename", "trash"])
    func interruptedFolderRelocationsUseTheRecordedIdentities(_ action: String) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let journal = fixture.root.appending(path: "Files.sqlite")
        let interrupted = fixture.root.appending(path: "Interrupted.sqlite")
        let ops = try FileOperations(journalURL: journal)
        let identity = try #require(FolderScanRootIdentity.identity(at: fixture.source))
        let request: FolderRequest = switch action {
        case "move": .transfer(try FileOperations.previewReviewFolderMove(fixture.source, into: fixture.output))
        case "rename": .rename(fixture.source, fixture.source.deletingLastPathComponent()
            .appending(path: "Renamed", directoryHint: .isDirectory), identity)
        default: .trash(fixture.source, identity)
        }
        let job = try await ops.performFolderJob(id: UUID(), requests: [request]) { _, step in
            if step == .published { try FileManager.default.copyItem(at: journal, to: interrupted) }
        }
        #expect(job.complete)
        let reopened = try FileOperations(journalURL: interrupted)
        let recovered = try #require(try await reopened.recoverFolderJobs().first)
        #expect(recovered.complete)
        #expect(!FileManager.default.fileExists(atPath: fixture.source.path))
        let reversal = try await reopened.performFolderJob(id: UUID(), requests: recovered.receipts.map(FolderRequest.reverse))
        #expect(reversal.complete)
        #expect(FolderScanRootIdentity.identity(at: fixture.source) == identity)
        #expect(try Data(contentsOf: fixture.source.appending(path: "Keep.JPG")) == fixture.bytes)
    }

    @Test func aSecondWriterCannotPublishWhileTheJournalIsLeased() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let url = fixture.root.appending(path: "Files.sqlite")
        let ops = try FileOperations(journalURL: url)
        let lease = try OperationJournal(url: url).acquireExecutionLease()
        defer { withExtendedLifetime(lease) {} }
        let plan = try FileOperations.previewReviewFolderTransfer(fixture.source, into: fixture.output, action: .copy)
        await #expect(throws: (any Error).self) { try await ops.copyReviewFolder(plan) }
        #expect(!FileManager.default.fileExists(atPath: plan.destination.path))
    }

    private struct Fixture {
        let root: URL
        let source: URL
        let output: URL
        let bytes = Data([1, 2, 3])

        init() throws {
            root = testTemporaryDirectory.appending(path: "FrameReview-FolderMove-\(UUID())", directoryHint: .isDirectory)
            source = root.appending(path: "Input/Source", directoryHint: .isDirectory)
            output = root.appending(path: "Output", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
            try bytes.write(to: source.appending(path: "Keep.JPG"))
        }

        func remove() { try? FileManager.default.removeItem(at: root) }
    }
}
