import CoreGraphics
import Foundation
import FrameReviewCore
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import FrameReviewApp

@MainActor
struct InspectorDraftReadinessTests {
    enum Write: CaseIterable, Equatable {
        case save, saveAndNextOnLastFrame, rating, label
    }

    @Test(arguments: Write.allCases)
    func ownWriteRemainsReadyAcrossTheSidecarRefresh(_ action: Write) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let workspace = testWorkspace(supportDirectory: fixture.support)
        workspace.preferences.metadataWriteMode = .sidecar
        let tab = addTab(fixture.photos, to: workspace)
        defer { workspace.close(tab) }
        workspace.refreshHistory()
        await workspace.historyTask?.value
        workspace.scan(tab)
        await (try #require(tab.scanTask)).value
        await workspace.focusedMetadataTask?.value
        let before = try #require(tab.focused)
        try #require(workspace.inspectorDraft(for: before) != nil)
        try #require(workspace.canWriteMetadata(for: before, in: tab))

        workspace.select(before.id)
        switch action {
        case .save, .saveAndNextOnLastFrame:
            workspace.updateMetadata(before) { $0.keywords = ["Cambridge", "MA"] }
            workspace.saveMetadata(before, advance: action == .saveAndNextOnLastFrame)
        case .rating:
            workspace.rate(3)
        case .label:
            _ = workspace.setLabel(.red)
        }
        await (try #require(workspace.metadataSaves.write(for: before.id))).value
        let saved = try #require(workspace.inspectorDraft(for: before))
        #expect(!saved.isDirty)
        #expect(tab.focused?.id == before.id)
        #expect(try await workspace.metadata.read(before.sidecar) == saved.snapshot)

        // Verify readiness against the new real sidecar revision before the focus reader can settle.
        let after = try #require(try await scans(fixture.photos).last?.captures.first)
        #expect(after.primary == before.primary)
        #expect(after.files != before.files)
        #expect(workspace.inspectorDraft(for: after)?.snapshot == saved.snapshot)
        workspace.scan(tab)
        await (try #require(tab.scanTask)).value
        #expect(workspace.focusedMetadataRequest == nil)
        #expect(workspace.inspectorDraft(for: after)?.snapshot == saved.snapshot)

        // An external revision following this save is never authorized by the app's own receipt.
        let external = try await XMPStore().apply(XMPPatch(caption: .set("External caption")),
                                                  to: after.sidecar, expected: saved.snapshot.version)
        let updated = try #require(try await scans(fixture.photos).last?.captures.first)
        #expect(updated.primary == after.primary)
        #expect(workspace.inspectorDraft(for: updated) == nil)
        workspace.scan(tab)
        await (try #require(tab.scanTask)).value
        await workspace.focusedMetadataTask?.value
        #expect(workspace.inspectorDraft(for: updated)?.snapshot == external)
    }

    @Test func aProgressiveReopenNeverOffersTheOldCleanDraftForEditing() async throws {
        let fixture = try Fixture(count: 65)
        defer { fixture.remove() }
        let store = XMPStore()
        let sidecar = fixture.photos.appendingPathComponent("00.xmp")
        let empty = try await store.read(sidecar)
        let original = try await store.apply(XMPPatch(caption: .set("Earlier caption")), to: sidecar, expected: empty.version)
        let initial = try #require(try await scans(fixture.photos).last)
        let feed = ScanFeed()
        let workspace = testWorkspace(supportDirectory: fixture.support, folderScanner: feed.scan)
        let first = addTab(fixture.photos, to: workspace)
        workspace.scan(first)
        try await waitUntil { feed.continuations.count == 1 }
        feed.continuations[0].yield(initial)
        feed.continuations[0].finish()
        await first.scanTask?.value
        await workspace.focusedMetadataTask?.value
        let focused = try #require(first.focused)
        #expect(workspace.inspectorDraft(for: focused)?.snapshot == original)
        workspace.close(first)

        let external = try await store.apply(XMPPatch(caption: .set("New desk caption")),
                                             to: sidecar, expected: original.version)
        let updated = try await scans(fixture.photos)
        let partial = try #require(updated.first { !$0.isComplete })
        let complete = try #require(updated.last)
        let reopened = addTab(fixture.photos, to: workspace)
        defer { workspace.close(reopened) }
        workspace.scan(reopened)
        try await waitUntil { feed.continuations.count == 2 }
        feed.continuations[1].yield(partial)
        try await waitUntil { reopened.focused?.id == focused.id }
        let changed = try #require(reopened.focused)
        #expect(changed.primary == focused.primary)
        #expect(changed.files != focused.files)
        #expect(workspace.focusedMetadataRequest == nil)
        #expect(workspace.inspectorDraft(for: changed) == nil)
        workspace.updateMetadata(changed) { $0.caption = "Must not edit an old clean draft" }
        #expect(workspace.drafts[changed.id]?.value.caption == "Earlier caption")
        #expect(workspace.drafts[changed.id]?.isDirty == false)

        feed.continuations[1].yield(complete)
        feed.continuations[1].finish()
        await reopened.scanTask?.value
        await workspace.focusedMetadataTask?.value
        #expect(workspace.inspectorDraft(for: changed)?.snapshot == external)
    }

    private func addTab(_ directory: URL, to workspace: Workspace) -> ReviewTab {
        let tab = ReviewTab(lease: FolderLease(directory))
        workspace.folderTabs.append(tab)
        workspace.folderTabs.activate(tab.id)
        return tab
    }

    private func scans(_ directory: URL) async throws -> [FolderScan] {
        var result: [FolderScan] = []
        for try await batch in PhotoLibrary.scan(directory) { result.append(batch) }
        return result
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(condition())
    }

    private final class ScanFeed {
        var continuations: [AsyncThrowingStream<FolderScan, any Error>.Continuation] = []

        func scan(
            _ directory: URL, previous: [PhotoCapture]?, observe: (@Sendable (FolderScanMilestone) -> Void)?
        ) -> AsyncThrowingStream<FolderScan, any Error> {
            let (stream, continuation) = AsyncThrowingStream<FolderScan, any Error>.makeStream()
            continuations.append(continuation)
            return stream
        }
    }

    private struct Fixture {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("FrameReviewInspectorReadiness-" + UUID().uuidString, isDirectory: true)
        var photos: URL { root.appendingPathComponent("Photos", isDirectory: true) }
        var support: URL { root.appendingPathComponent("Support", isDirectory: true) }

        init(count: Int = 1) throws {
            try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: true)
            let context = try #require(CGContext(
                data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            ))
            let image = try #require(context.makeImage())
            let first = photos.appendingPathComponent("00.JPG")
            let destination = try #require(CGImageDestinationCreateWithURL(first as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(destination, image, nil)
            try #require(CGImageDestinationFinalize(destination))
            for index in 1..<count {
                try FileManager.default.copyItem(at: first,
                    to: photos.appendingPathComponent(String(format: "%02d.JPG", index)))
            }
        }

        func remove() { try? FileManager.default.removeItem(at: root) }
    }
}
