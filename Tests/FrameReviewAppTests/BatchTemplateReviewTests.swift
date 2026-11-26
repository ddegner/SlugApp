import CoreGraphics
import Foundation
import FrameReviewCore
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import FrameReviewApp

@MainActor
struct BatchTemplateReviewTests {
    @Test func singleApplyWritesOnlySelectedSidecarsAndKeepsCurrentTemplate() async throws {
        try await withFrames { workspace, tab, frames in
            let selected = Array(frames.prefix(5))
            let outside = frames[5]
            let approvedIDs = selected.map(\.id)
            let first = try #require(selected.first)
            let initial = try await workspace.metadata.read(first.sidecar)
            _ = try await workspace.metadata.apply(XMPPatch(keywords: .replace(["Cambridge, MA"])),
                                                   to: first.sidecar, expected: initial.version)
            let current = CaptionTemplate(caption: "Saved Current Template")
            workspace.saved.template = current
            var template = CaptionTemplate(caption: suffix, keywordText: "Cambridge, MA", appendKeywords: false)
            template.setAction(.append, for: .caption)
            let original = try folderBytes(tab)

            let execution = try await workspace.startBatchTemplate(template)
            let result = try await waitForResult(execution, in: workspace)

            #expect(execution.total == approvedIDs.count)
            #expect(result.outcomes.map(\.id) == approvedIDs)
            #expect(result.outcomes.map(\.status) == Array(repeating: .saved, count: selected.count))
            for capture in selected {
                let saved = try await workspace.metadata.read(capture.sidecar)
                #expect(saved.metadata.caption == caption(for: capture.primary.url) + suffix)
                #expect(saved.metadata.keywords == ["Cambridge", "MA"])
                #expect(try Data(contentsOf: capture.primary.url) == original[capture.filename])
            }
            #expect(try Data(contentsOf: outside.sidecar) == original[outside.sidecar.lastPathComponent])
            #expect(workspace.saved.template == current)
        }
    }

    @Test func changedSidecarPreventsEveryWrite() async throws {
        try await withFrames { workspace, tab, frames in
            let selected = Array(frames.prefix(5))
            let drifted = selected[1]
            let originalFolder = try folderBytes(tab)
            let review = try await workspace.prepareBatchTemplate(appendTemplate())
            #expect(review.targets.map(\.capture.id) == selected.map(\.id))
            #expect(workspace.metadataPending.isEmpty)
            #expect(try folderBytes(tab) == originalFolder)
            let external = XMPStore()
            let original = try await external.read(drifted.sidecar)
            let latest = try await external.apply(XMPPatch(caption: .set("External edit")),
                                                  to: drifted.sidecar, expected: original.version)
            let beforeApply = try folderBytes(tab)

            let execution = try workspace.applyBatchTemplate(review)
            let result = try await waitForResult(execution, in: workspace)

            #expect(execution.checked == selected.count)
            #expect(execution.processed == 0)
            #expect(result.outcomes.map(\.id) == selected.map(\.id))
            for outcome in result.outcomes {
                #expect(outcome.status == (outcome.id == drifted.id ? .conflict : .unwritten))
            }
            #expect(try folderBytes(tab) == beforeApply)
            #expect(try await external.read(drifted.sidecar) == latest)
        }
    }

    @Test func retryOnlyRewritesAnUnwrittenTargetFromTheReviewedScope() async throws {
        try await withFrames(corruptSidecarAt: 1) { workspace, tab, frames in
            let selected = Array(frames.prefix(5))
            let failed = selected[1]
            let outside = frames[5]
            let template = try appendTemplate()
            let original = try folderBytes(tab)

            let firstApply = try await workspace.startBatchTemplate(template)
            let mixed = try await waitForResult(firstApply, in: workspace)

            #expect(mixed.outcomes.map(\.status) == [.saved, .failed, .saved, .saved, .saved])
            #expect(mixed.retryableIDs == [failed.id])
            #expect(try Data(contentsOf: failed.sidecar) == original[failed.sidecar.lastPathComponent])
            let afterFirstApply = try folderBytes(tab)
            let repair = selected[0].sidecar
            let repairedSource = try #require(original[repair.lastPathComponent])
            try repairedSource.write(to: failed.sidecar, options: .atomic)

            tab.selection = [selected[0].id, outside.id]
            await #expect(throws: BatchTemplateReviewError.self) {
                try await workspace.startBatchTemplate(template, retrying: mixed)
            }
            tab.selection = Set(selected.map(\.id) + [outside.id])
            let retry = try await workspace.startBatchTemplate(template, retrying: mixed)
            let finished = try await waitForResult(retry, in: workspace)

            #expect(retry.total == 1)
            #expect(finished.outcomes.map(\.id) == selected.map(\.id))
            #expect(finished.outcomes.map(\.status) == Array(repeating: .saved, count: selected.count))
            #expect(finished.retryableIDs.isEmpty)
            let saved = try await workspace.metadata.read(failed.sidecar)
            #expect(saved.metadata.caption == caption(for: selected[0].primary.url) + suffix)
            let afterRetry = try folderBytes(tab)
            #expect(afterRetry.filter { $0.key != failed.sidecar.lastPathComponent }
                == afterFirstApply.filter { $0.key != failed.sidecar.lastPathComponent })
        }
    }

    private let suffix = "\nDesk note."

    private func appendTemplate() throws -> CaptionTemplate {
        try CaptionTemplate(importing: XMPPatch(caption: .set(suffix), captionPlacement: .append))
    }

    private func caption(for image: URL) -> String {
        "Original caption for \(image.lastPathComponent)"
    }

    private func folderBytes(_ tab: ReviewTab) throws -> [String: Data] {
        let files = try FileManager.default.contentsOfDirectory(
            at: tab.lease.url, includingPropertiesForKeys: nil
        )
        return try Dictionary(uniqueKeysWithValues: files.map { ($0.lastPathComponent, try Data(contentsOf: $0)) })
    }

    private func waitForResult(
        _ execution: BatchTemplateExecution, in workspace: Workspace
    ) async throws -> BatchTemplateResult {
        if execution.result == nil {
            try #require(workspace.focusedMetadataWrites.count == 1)
            let task = try #require(workspace.focusedMetadataWrites.values.first)
            await task.value
        }
        await workspace.focusedMetadataTask?.value
        #expect(workspace.metadataPending.isEmpty)
        return try #require(execution.result)
    }

    private func withFrames(
        corruptSidecarAt corruptIndex: Int? = nil,
        _ test: (Workspace, ReviewTab, [PhotoCapture]) async throws -> Void
    ) async throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appending(path: "batch-template-" + UUID().uuidString, directoryHint: .isDirectory)
        let photos = root.appending(path: "Photos", directoryHint: .isDirectory)
        try manager.createDirectory(at: photos, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        let workspace = Workspace(supportDirectory: root.appending(path: "Support", directoryHint: .isDirectory))
        workspace.refreshHistory()
        await workspace.historyTask?.value
        try #require(workspace.transferReservations?.isEmpty == true)
        let jpeg = try testJPEG()
        let names = ["A.jpg", "B.jpg", "C.jpg", "D.jpg", "E.jpg", "Outside.jpg"]
        for (index, name) in names.enumerated() {
            let image = photos.appending(path: name)
            try jpeg.write(to: image)
            let sidecar = image.deletingPathExtension().appendingPathExtension("xmp")
            if corruptIndex == index {
                try Data("<NotXMP/>".utf8).write(to: sidecar)
            } else {
                let initial = try await workspace.metadata.read(sidecar)
                _ = try await workspace.metadata.apply(XMPPatch(caption: .set(caption(for: image))),
                                                       to: sidecar, expected: initial.version)
            }
        }

        let tab = ReviewTab(lease: FolderLease(photos))
        workspace.tabs = [tab]
        workspace.activeID = tab.id
        tab.isLoading = false
        for try await batch in PhotoLibrary.scan(tab.lease.url) where batch.isComplete {
            tab.replaceCaptures(batch.captures, complete: true, marks: [:], ratings: [:])
        }
        let frames = tab.visible
        try #require(frames.map(\.filename) == names)
        try #require(tab.canWrite)
        tab.selection = Set(frames.prefix(5).map(\.id))
        try await test(workspace, tab, frames)
    }

    private func testJPEG() throws -> Data {
        let context = try #require(CGContext(
            data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        context.setFillColor(red: 0.3, green: 0.5, blue: 0.7, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        let image = try #require(context.makeImage())
        let bytes = NSMutableData()
        let encoder = try #require(CGImageDestinationCreateWithData(bytes, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(encoder, image, nil)
        try #require(CGImageDestinationFinalize(encoder))
        return bytes as Data
    }
}
