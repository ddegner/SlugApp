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
            #expect(workspace.displayedJobStatus?.id == execution.jobID)
            #expect(workspace.displayedJobStatus?.phase == .checking)
            #expect(workspace.displayedJobStatus?.progressLabel == "0 of 5 frames checked")
            let result = try await waitForResult(execution, in: workspace)

            #expect(execution.total == approvedIDs.count)
            #expect(result.outcomes.map(\.id) == approvedIDs)
            #expect(result.outcomes.map(\.status) == Array(repeating: .saved, count: selected.count))
            #expect(workspace.displayedJobStatus?.id == execution.jobID && workspace.displayedJobStatus?.phase == .done)
            #expect(workspace.displayedJobStatus?.progressLabel == "5 of 5 frames verified")
            #expect(workspace.displayedJobStatus?.canStop == false && workspace.notice == nil)
            await workspace.jobLog.flush()
            let log = await workspace.jobLog.snapshot(matching: .init(jobID: execution.jobID, order: .oldestFirst))
            #expect(log.entries.map(\.step) == ["Started", "Writing sidecars", "Done"])
            #expect(log.entries.allSatisfy { $0.workflow == .batchMetadata && $0.affectedPath == tab.lease.url.path })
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
            #expect(workspace.displayedJobStatus?.phase == .needsAttention)
            #expect(workspace.displayedJobStatus?.progressLabel == "0 of 5 frames verified")
            #expect(workspace.notice == nil)
            await workspace.jobLog.flush()
            let errors = await workspace.jobLog.snapshot(matching: .init(jobID: execution.jobID, errorsOnly: true, order: .oldestFirst))
            #expect(errors.entries.map(\.step) == ["Conflict", "Needs attention"])
            #expect(errors.entries.first?.affectedPath == drifted.sidecar.path)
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
            #expect(workspace.displayedJobStatus?.progressLabel == "4 of 5 frames verified")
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
            #expect(retry.jobID == firstApply.jobID && finished.jobID == firstApply.jobID)
            #expect(workspace.displayedJobStatus?.phase == .done)
            #expect(workspace.displayedJobStatus?.progressLabel == "5 of 5 frames verified")
            await workspace.jobLog.flush()
            let log = await workspace.jobLog.snapshot(matching: .init(jobID: retry.jobID, order: .oldestFirst))
            #expect(log.entries.map(\.step) == ["Started", "Writing sidecars", "Failed", "Needs attention",
                                                 "Retry started", "Writing sidecars", "Done"])
            #expect(log.entries.first { $0.step == "Failed" }?.affectedPath == failed.sidecar.path)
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

    @Test func confirmedUnchangedFramesCountAsVerifiedWithoutRewritingTheirSidecars() async throws {
        try await withFrames { workspace, tab, frames in
            let first = frames[0], second = frames[1]
            tab.selection = [first.id, second.id]
            let original = try await workspace.metadata.read(first.sidecar)
            let execution = try await workspace.startBatchTemplate(CaptionTemplate(caption: caption(for: first.primary.url)))
            let result = try await waitForResult(execution, in: workspace)
            #expect(result.outcomes.map(\.status) == [.unchanged, .saved])
            #expect(workspace.displayedJobStatus?.phase == .done)
            #expect(workspace.displayedJobStatus?.progressLabel == "2 of 2 frames verified")
            #expect(try await workspace.metadata.read(first.sidecar) == original)
        }
    }

    @Test func batchColorClassUpdatesSortAndOtherTabsWithoutOverridingAnXMPLabel() async throws {
        try await withFrames { workspace, tab, frames in
            let (first, explicit, third) = (frames[0], frames[1], frames[2])
            let original = try await workspace.metadata.read(explicit.sidecar)
            _ = try await workspace.metadata.apply(XMPPatch(label: .set("Blue")), to: explicit.sidecar,
                                                   expected: original.version)
            tab.sort = .colorClass
            workspace.changeFilters()
            await tab.allRatingsTask?.value
            try #require(tab.visible.first?.id == explicit.id)

            let mirror = ReviewTab(lease: tab.lease)
            mirror.enabledColors = [.red]
            mirror.isLoading = false
            mirror.replaceCaptures(tab.captures, complete: true, marks: workspace.saved.marks,
                                   ratings: workspace.ratings, labels: workspace.portableLabels,
                                   knownLabelIDs: workspace.knownLabelIDs)
            workspace.tabs.append(mirror)
            defer { workspace.close(mirror) }
            #expect(mirror.visible.isEmpty)
            tab.selection = [first.id, explicit.id, third.id]

            let patch = XMPPatch(iptc: [.photoMechanicColorClass: .set(.text("1"))])
            let execution = try await workspace.startBatchTemplate(CaptionTemplate(importing: patch))
            let result = try await waitForResult(execution, in: workspace)
            #expect(result.outcomes.map(\.status) == [.saved, .saved, .saved])
            #expect(workspace.portableLabels[first.id] == "Red")
            #expect(workspace.portableLabels[explicit.id] == "Blue")
            #expect(workspace.portableLabels[third.id] == "Red")
            #expect(tab.visible.map(\.id) == [first.id, third.id, explicit.id] + frames.dropFirst(3).map(\.id))
            #expect(mirror.visible.map(\.id) == [first.id, third.id])
        }
    }

    @Test func savingColorClassInDetailsUpdatesTheCurrentFilter() async throws {
        try await withFrames { workspace, tab, frames in
            let capture = frames[0]
            tab.enabledColors = [.none]
            workspace.changeFilters()
            await tab.allRatingsTask?.value
            workspace.select(capture.id)
            await workspace.focusedMetadataTask?.value
            try #require(tab.focus == capture.id && tab.visible.count == frames.count)

            workspace.updateMetadata(capture) { $0.iptc[.photoMechanicColorClass] = .text("1") }
            workspace.saveMetadata(capture)
            let task = try #require(workspace.focusedMetadataWrites[capture.id])
            await task.value

            #expect(workspace.portableLabels[capture.id] == "Red")
            #expect(tab.visible.map(\.id) == frames.dropFirst().map(\.id))
            #expect(tab.focus == frames[1].id)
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
