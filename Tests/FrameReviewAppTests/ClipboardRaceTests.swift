import CoreGraphics
import Foundation
import FrameReviewCore
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import FrameReviewApp

@MainActor
@Suite(.serialized)
struct ClipboardRaceTests {
    @Test func changingReadOrderCannotCancelAnAcceptedCopy() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        let workspace = fixture.workspace
        let copying = try #require(workspace.copyEditorialMetadata())
        workspace.setMetadataReadOrder(workspace.preferences.metadataReadOrder == .default ? .jpegSidecarRAW : .default)
        await copying.value
        #expect(workspace.editorialClipboard?.snapshot.values.caption == "Original caption")
        #expect(workspace.editorialClipboard?.sourceName == fixture.capture.filename)
        await workspace.focusedMetadataTask?.value
    }

    @Test(arguments: [true, false])
    func marksAndTemplatesRespectAnEarlierCopyOfTheSamePhoto(mark: Bool) async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        let workspace = fixture.workspace
        let photo = fixture.capture
        let before = try Data(contentsOf: photo.sidecar)
        let gate = CopyCompletionGate()
        let copying = Task { await gate.wait() }
        workspace.editorialCopySource = photo
        workspace.editorialCopyTask = copying
        defer { gate.release(); workspace.editorialCopyTask = nil; workspace.editorialCopySource = nil }
        while !gate.isWaiting { await Task.yield() }
        fixture.tab.selection = [photo.id]
        if mark {
            _ = try #require(workspace.registerReviewMark(.rating(5), for: [photo], in: fixture.tab, mode: .grid))
        } else {
            _ = try workspace.startBatchTemplate(CaptionTemplate(caption: "New template"))
        }
        let saving = try #require(workspace.metadataSaves.write(for: photo.id))
        // Yield the writer queue while the source snapshot remains outstanding.
        for _ in 0..<12 { await Task.yield() }
        #expect(try Data(contentsOf: photo.sidecar) == before)
        gate.release()
        await saving.value
        let saved = try await workspace.metadata.read(photo.sidecar)
        #expect(saved.metadata.caption == (mark ? "Original caption" : "New template"))
        #expect(saved.metadata.rating == (mark ? 5 : nil))
    }

    @Test(arguments: [false, true])
    func navigationAdvancesWhileAnAlreadyRequestedCopyWaits(autosave: Bool) async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        let workspace = fixture.workspace
        let capture = fixture.capture
        workspace.updateInspectorMetadata(capture, in: fixture.tab, surfaceMode: .grid) {
            $0.caption = "Copied draft"
        }
        let before = try Data(contentsOf: capture.sidecar)

        // Hold the copy operation at its asynchronous boundary, independently of disk timing.
        let gate = CopyCompletionGate()
        let copying = Task { await gate.wait() }
        workspace.editorialCopySource = capture
        workspace.editorialCopyTask = copying
        defer { gate.release(); workspace.editorialCopyTask = nil; workspace.editorialCopySource = nil }
        while !gate.isWaiting { await Task.yield() }
        var destination: String?
        if autosave { workspace.finishMetadataAutosave(for: capture.id) }
        else { workspace.saveMetadata(capture, advance: true, surfaceMode: .grid) { destination = $0 } }
        let writing = try #require(workspace.metadataSaves.write(for: capture.id))
        for _ in 0..<12 { await Task.yield() }
        #expect(destination == (autosave ? nil : fixture.next.id))
        #expect(fixture.tab.focus == (autosave ? capture.id : fixture.next.id))
        #expect(try Data(contentsOf: capture.sidecar) == before)

        gate.release()
        await copying.value
        await writing.value
        #expect(workspace.metadataErrors[capture.id] == nil)
        #expect(try await workspace.metadata.read(capture.sidecar).metadata.caption == "Copied draft")
        if !autosave { #expect(destination == fixture.next.id) }
    }

    @Test(arguments: [false, true])
    func copyAndImmediateSaveRetainTheEditedSnapshot(autosave: Bool) async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        let workspace = fixture.workspace
        let capture = fixture.capture
        workspace.updateInspectorMetadata(capture, in: fixture.tab, surfaceMode: .grid) {
            $0.caption = "Copied before advancing"
            $0.iptc[.city] = .text("Kyoto")
        }
        let copying = try #require(workspace.copyEditorialMetadata())
        if autosave { workspace.finishMetadataAutosave(for: capture.id) }
        else { workspace.saveMetadata(capture, advance: true, surfaceMode: .grid) }
        let writing = try #require(workspace.metadataSaves.write(for: capture.id))
        await copying.value
        await writing.value
        #expect(workspace.editorialClipboard?.snapshot.values.caption == "Copied before advancing")
        #expect(workspace.editorialClipboard?.snapshot.values.iptc[.city] == .text("Kyoto"))
        #expect(workspace.notice == nil)
        #expect(workspace.metadataErrors[capture.id] == nil)
        #expect(try await workspace.metadata.read(capture.sidecar).metadata.caption == "Copied before advancing")
        #expect(!FileManager.default.fileExists(atPath: fixture.next.sidecar.path))
    }

    @Test func savingAnotherPhotoDoesNotWaitForCopy() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        let workspace = fixture.workspace
        let capture = fixture.capture
        workspace.updateMetadata(capture) { $0.caption = "Independent edit" }
        let gate = CopyCompletionGate()
        workspace.editorialCopySource = fixture.next
        workspace.editorialCopyTask = Task { await gate.wait() }
        defer { gate.release(); workspace.editorialCopyTask = nil; workspace.editorialCopySource = nil }
        while !gate.isWaiting { await Task.yield() }
        workspace.saveMetadata(capture)
        let writing = try #require(workspace.metadataSaves.write(for: capture.id))
        let deadline = ContinuousClock.now + .seconds(5)
        while workspace.metadataSaves.write(for: capture.id) != nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(workspace.metadataSaves.write(for: capture.id) == nil)
        gate.release()
        await writing.value
        #expect(try await workspace.metadata.read(capture.sidecar).metadata.caption == "Independent edit")
    }

    @Test func waitingForCopyDoesNotAuthorizeAnOutsideSidecarChange() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        let workspace = fixture.workspace
        let capture = fixture.capture
        workspace.updateMetadata(capture) { $0.caption = "Unsaved draft" }
        let gate = CopyCompletionGate()
        let copying = Task { await gate.wait() }
        workspace.editorialCopySource = capture
        workspace.editorialCopyTask = copying
        defer { gate.release(); workspace.editorialCopyTask = nil; workspace.editorialCopySource = nil }
        while !gate.isWaiting { await Task.yield() }
        workspace.saveMetadata(capture)
        let writing = try #require(workspace.metadataSaves.write(for: capture.id))
        let outside = XMPStore()
        let version = try await outside.read(capture.sidecar).version
        let changed = try await outside.apply(XMPPatch(caption: .set("External edit")),
                                               to: capture.sidecar, expected: version)
        gate.release()
        await copying.value
        await writing.value
        #expect(try await outside.read(capture.sidecar) == changed)
        #expect(workspace.metadataErrors[capture.id] != nil)
        #expect(workspace.drafts[capture.id]?.value.caption == "Unsaved draft")
        #expect(workspace.drafts[capture.id]?.isDirty == true)
    }

    @MainActor private final class CopyCompletionGate {
        private var continuation: CheckedContinuation<Void, Never>?
        private(set) var isWaiting = false
        private var isReleased = false

        func wait() async {
            guard !isReleased else { return }
            await withCheckedContinuation { continuation in
                self.continuation = continuation
                isWaiting = true
            }
        }

        func release() {
            isReleased = true
            continuation?.resume()
            continuation = nil
        }
    }

    @MainActor private struct Fixture {
        let root: URL
        let workspace: Workspace
        let tab: ReviewTab
        let capture: PhotoCapture
        let next: PhotoCapture

        init() async throws {
            root = FileManager.default.temporaryDirectory.appending(path: "FrameReview-ClipboardOrdering-\(UUID())")
            let photos = root.appending(path: "Photos", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: true)
            for name in ["A.jpg", "B.jpg"] {
                let context = try #require(CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8,
                                                     bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                                     bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
                context.setFillColor(CGColor(gray: 0.5, alpha: 1))
                context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
                let image = try #require(context.makeImage())
                let destination = try #require(CGImageDestinationCreateWithURL(
                    photos.appending(path: name) as CFURL, UTType.jpeg.identifier as CFString, 1, nil
                ))
                CGImageDestinationAddImage(destination, image, nil)
                try #require(CGImageDestinationFinalize(destination))
            }
            workspace = testWorkspace(supportDirectory: root.appending(path: "Support"),
                                      metadataClock: ReviewDebounceClock { _ in
                try await Task.sleep(for: .seconds(60))
            })
            workspace.preferences.metadataWriteMode = .sidecar
            let sourceSidecar = photos.appending(path: "A.xmp")
            let empty = try await workspace.metadata.read(sourceSidecar)
            _ = try await workspace.metadata.apply(XMPPatch(caption: .set("Original caption")),
                                                     to: sourceSidecar, expected: empty.version)
            workspace.refreshHistory()
            await workspace.historyTask?.value
            workspace.addTab(FolderLease(photos))
            tab = try #require(workspace.activeTab)
            await tab.scanTask?.value
            await workspace.focusedMetadataTask?.value
            capture = try #require(tab.focused)
            next = try #require(tab.visible.last)
            try #require(next.id != capture.id)
            try #require(workspace.inspectorDraft(for: capture)?.value.caption == "Original caption")
        }

        func remove() {
            for capture in tab.captures { workspace.cancelMetadataAutosave(for: capture.id) }
            workspace.close(tab)
            try? FileManager.default.removeItem(at: root)
        }
    }
}
