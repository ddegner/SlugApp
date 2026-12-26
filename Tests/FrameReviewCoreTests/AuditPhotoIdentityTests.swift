import Foundation
import Testing
@testable import FrameReviewCore

struct AuditPhotoIdentityTests {
    @Test func renamedCommonXMPCannotBecomeAnotherImagesDedicatedSidecar() async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let raw = try fixture.makeFile("Frame.NEF", bytes: Data([1]))
        let xmp = try fixture.makeFile("Frame.xmp", bytes: Data([2]))
        let operations = try FileOperations(journalURL: fixture.journal)
        do {
            _ = try await operations.previewRename(groups: [[raw, xmp]], recipe: .init(prefix: "", exactStem: "Proof.jpg"))
            Issue.record("Rename reassigned the RAW sidecar.")
        } catch FileOperationError.invalidRecipe {}
        let copy = PhotoCopyGroup(files: [raw, xmp], outputStem: "Proof.jpg")
        do {
            _ = try await operations.previewPhotoCopy(groups: [copy], destination: fixture.output, conflicts: .fail)
            Issue.record("Copy reassigned the RAW sidecar.")
        } catch FileOperationError.invalidRecipe {}
        #expect(try await operations.jobs().isEmpty)
    }

    @Test func finderDropRedoRestoresTheJPEGAndItsSidecarBesideAnIndependentRAW() async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let stem = UUID().uuidString
        let jpeg = try fixture.makeFile(stem + ".jpg", bytes: Data([1]))
        let xmp = try fixture.makeFile(stem + ".jpg.xmp", bytes: Data([2]))
        let raw = fixture.output.appending(path: stem + ".NEF")
        try Data([3]).write(to: raw)
        let operations = try FileOperations(journalURL: fixture.journal)
        let preview = try await operations.previewPhotoTransfer(groups: [.init(files: [xmp, jpeg])], destination: fixture.output)
        try #require(preview.conflicts.isEmpty)
        let plan = try #require(try await operations.confirmPhotoTransfer(preview, choices: [:], finderOrder: [xmp, jpeg]))
        try #require(try await operations.run(jobID: plan.id).isComplete)
        let undo = try await operations.copyLocations(for: plan.id)
        let redo = try await operations.reverseLocations(undo) { _ in }
        defer { for receipt in redo { if let trash = receipt.trash { try? FileManager.default.removeItem(at: trash) } } }
        _ = try await operations.reverseLocations(redo) { _ in }
        #expect(try Data(contentsOf: raw) == Data([3]))
        #expect(try Data(contentsOf: fixture.output.appending(path: jpeg.lastPathComponent)) == Data([1]))
        #expect(try Data(contentsOf: fixture.output.appending(path: xmp.lastPathComponent)) == Data([2]))
    }

    @Test(arguments: [false, true])
    func auditRenameIndependentJPEGKeepsAdjacentRawUntouched(rawHasCompanions: Bool) async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let raw = try fixture.makeFile("Frame.NEF", bytes: Data([1]))
        let cameraFiles = rawHasCompanions ? try ["Frame.xmp", "Frame.acr"].map {
            try fixture.makeFile($0, bytes: Data($0.utf8))
        } : []
        let jpeg = try fixture.makeFile("Frame.jpg", bytes: Data([2]))
        let xmp = fixture.source.appending(path: "Frame.jpg.xmp")
        _ = try await XMPStore().apply(.init(caption: .set("For JPEG only")), to: xmp, expected: .missing)
        let packet = try Data(contentsOf: xmp)
        let capture = try #require(try PhotoLibrary.currentCapture(containing: jpeg))
        try #require(capture.files.map(\.name) == ["Frame.jpg", "Frame.jpg.xmp"])
        let operations = try FileOperations(journalURL: fixture.journal)
        let preview = try await operations.previewRename(captures: [capture], recipe: .init(prefix: "", exactStem: "Proof"))
        let job = try await operations.confirmRename(preview, captures: [capture])
        let sources = try await operations.fileHistorySources(for: job)
        let renamed = try await operations.run(jobID: job.id)
        try #require(renamed.isComplete)
        #expect(try Data(contentsOf: raw) == Data([1]))
        #expect(try Data(contentsOf: fixture.source.appending(path: "Proof.jpg")) == Data([2]))
        #expect(try Data(contentsOf: fixture.source.appending(path: "Proof.jpg.xmp")) == packet)
        let receipt = try await operations.fileHistoryReceipt(for: renamed, renameSources: sources)
        let (undone, rebound) = try await operations.replayFileHistory(receipt, direction: .undo, jobID: UUID(), progress: { _ in })
        try #require(undone.isComplete)
        #expect(try Data(contentsOf: jpeg) == Data([2]))
        #expect(try Data(contentsOf: xmp) == packet)
        let (redone, _) = try await operations.replayFileHistory(rebound, direction: .redo, jobID: UUID(), progress: { _ in })
        #expect(redone.isComplete)
        #expect(try Data(contentsOf: raw) == Data([1]))
        for file in cameraFiles { #expect(try Data(contentsOf: file) == Data(file.lastPathComponent.utf8)) }
    }

    @Test(arguments: [false, true], [false, true])
    func auditNestedRawStemCannotConsumeOrChangeJPEGSidecar(jpegPresent: Bool, xmpPresent: Bool) async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        if jpegPresent { _ = try fixture.makeFile("Frame.jpg", bytes: Data([1])) }
        let raw = try fixture.makeFile("Frame.jpg.NEF", bytes: Data([2]))
        let xmp = fixture.source.appending(path: "Frame.jpg.xmp")
        let store = XMPStore()
        if xmpPresent {
            _ = try await store.apply(.init(rating: .set(4), caption: .set("For JPEG only")), to: xmp, expected: .missing)
        }
        let before = xmpPresent ? try Data(contentsOf: xmp) : nil
        var photos: [PhotoCapture] = []
        for try await batch in PhotoLibrary.scan(fixture.source) { photos = batch.captures }
        try #require(photos.count == (jpegPresent ? 2 : 1))
        let other = try #require(photos.first { $0.filename == raw.lastPathComponent })
        try #require(other.files.map(\.name) == ["Frame.jpg.NEF"])
        #expect(other.reviewSidecar == nil)
        let displayed = try await store.readReviewMetadata(for: other, readOrder: .sidecarRAWJPEG)
        #expect(displayed.values.caption != "For JPEG only")
        #expect(displayed.values.rating != 4)
        let writer = CaptureMetadataWriter(store: store, images: store, folder: fixture.source)
        await #expect(throws: XMPStoreError.ambiguousSidecar(other.filename)) {
            let plan = try await store.planCaptureWrite(.init(rating: .set(1)), to: other, policy: .sidecar)
            _ = try await writer.commit(plan, for: other, jobID: UUID())
        }
        if jpegPresent {
            let original = try #require(photos.first { $0.filename == "Frame.jpg" })
            #expect(original.id != other.id)
            #expect(original.files.map(\.name) == (xmpPresent ? ["Frame.jpg", "Frame.jpg.xmp"] : ["Frame.jpg"]))
            let owned = try #require(original.reviewSidecar)
            #expect(owned.deletingLastPathComponent().resolvingSymlinksInPath().path == fixture.source.resolvingSymlinksInPath().path)
            #expect(owned.lastPathComponent == xmp.lastPathComponent)
            if xmpPresent { #expect(try await store.readReviewSidecar(for: original).metadata.rating == 4) }
        }
        if let before { #expect(try Data(contentsOf: xmp) == before) }
        else { #expect(!FileManager.default.fileExists(atPath: xmp.path)) }
    }
}
