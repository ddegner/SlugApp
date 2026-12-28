import Foundation
import FrameReviewCore
import Testing
@testable import FrameReviewApp

extension ServerSessionTests {
    @Test(arguments: [ReviewMode.grid, .preview, .compare])
    func serverManualEmbeddingFollowsTheEditorAndUndoesJustTheJPEG(mode: ReviewMode) async throws {
        try await fixture(count: 2, seed: .init(caption: .set("For the desk"))) { root, workspace, session, server in
            let tab = server.tab
            let photo = tab.visible[0], other = tab.visible[1]
            let jpg = root.appending(path: photo.filename)
            let xmp = root.appending(path: photo.filename + ".xmp")
            let bytes = try Data(contentsOf: jpg), sidecar = try Data(contentsOf: xmp)
            let otherBytes = try Data(contentsOf: root.appending(path: other.filename))
            tab.mode = mode
            tab.selection = mode == .grid ? [photo.id] : [other.id]
            tab.focus = mode == .grid ? other.id : photo.id
            if mode == .compare { tab.reference = other.id }
            let selected = tab.selection, focus = tab.focus
            let issue = workspace.reviewCommandAction(.embedJPEG, surfaceMode: mode)
            try #require(issue.isEnabled, "\(issue.disabledReason ?? "")")
            #expect(!workspace.reviewCommandAction(.embedNEF, surfaceMode: mode).isEnabled)
            server.writable = false
            #expect(!workspace.reviewCommandAction(.embedJPEG, surfaceMode: mode).isEnabled)
            issue.perform()
            #expect(!server.busy)
            server.writable = true
            issue.perform()
            try await eventually { !server.busy }
            #expect(try Data(contentsOf: jpg) != bytes)
            #expect(try Data(contentsOf: xmp) == sidecar)
            #expect(try Data(contentsOf: root.appending(path: other.filename)) == otherBytes)
            #expect(tab.selection == selected && tab.focus == focus)
            #expect(await session.saveCount == 2)
            #expect(server.undo.count == 1)
            issue.perform()
            #expect(!server.busy)
            let undo = workspace.reviewCommandAction(.undoReview, surfaceMode: mode)
            try #require(undo.isEnabled)
            undo.perform()
            try await eventually { !server.busy }
            #expect(try Data(contentsOf: jpg) == bytes)
            #expect(try Data(contentsOf: xmp) == sidecar)
            #expect(tab.selection == selected && tab.focus == focus)
        }
    }

    @Test func serverEmbeddingRequiresSettledEditsAndChecksLostReceiptBeforeRetry() async throws {
        try await fixture(seed: .init(credit: .set("Newsroom"))) { root, workspace, session, server in
            let photo = server.tab.visible[0]
            let file = root.appending(path: photo.filename)
            let before = try Data(contentsOf: file)
            try await eventually { server.fields[photo.id] != nil }
            server.changeCaption("Draft", keys: [photo.id])
            #expect(!workspace.reviewCommandAction(.embedJPEG, surfaceMode: .grid).isEnabled)
            server.discardDraft()
            await session.dropNextReply()
            workspace.reviewCommandAction(.embedJPEG, surfaceMode: .grid).perform()
            try await eventually { !server.busy }
            try #require(!server.connected && server.pending != nil)
            #expect(try Data(contentsOf: file) != before)
            server.open([])
            try await eventually { server.connected && !server.loading }
            #expect(server.pending == nil && server.undo.count == 1)
            #expect(await session.saveCount == 2)
            server.history(.undo)
            try await eventually { !server.busy }
            #expect(try Data(contentsOf: file) == before)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_SONY_ARW"] != nil),
          arguments: [ReviewMode.grid, .preview, .compare])
    func reviewedRemoteJPEGImportChecksTheOriginalTargetsAndRefreshesFields(mode: ReviewMode) async throws {
        let sample = try #require(ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_SONY_ARW"])
        try await fixture(count: 2) { root, workspace, session, server in
            let row = try #require(server.rows[server.tab.visible[1].id])
            _ = try await session.command(.save(job: UUID(), ids: [row.id], policy: .jpeg,
                patch: .init(headline: .set("Camera headline"), credit: .set("Camera credit")), order: MetadataReadOrder.default.wire))
            let jpeg = root.appending(path: "A1.jpg")
            let sidecar = root.appending(path: "A1.xmp")
            let bytes = try Data(contentsOf: jpeg)
            try FileManager.default.copyItem(at: URL(fileURLWithPath: sample), to: root.appending(path: "A1.ARW"))
            server.open([])
            try await eventually { !server.loading && server.connected }
            let tab = server.tab
            let photo = try #require(tab.captures.first { $0.primary.kind == .raw })
            let other = try #require(tab.captures.first { $0.primary.kind != .raw })
            tab.mode = mode
            if mode == .compare { tab.reference = other.id }
            tab.focus = photo.id
            tab.selection = mode == .grid ? [photo.id, other.id] : [other.id]
            let selection = tab.selection
            server.policy = .jpeg
            #expect(!workspace.reviewCommandAction(.importPairedJPEG, surfaceMode: mode).isEnabled)
            server.policy = .sidecarAndJPEG
            server.writable = false
            #expect(!workspace.reviewCommandAction(.importPairedJPEG, surfaceMode: mode).isEnabled)
            server.writable = true
            let action = workspace.reviewCommandAction(.importPairedJPEG, surfaceMode: mode)
            try #require(action.isEnabled, "\(action.disabledReason ?? "")")
            action.perform()
            let request = try #require(workspace.pairedJPEGImport)
            let review = try await workspace.preparePairedJPEGPreview(.overwritePopulated, request: request)
            #expect(review.selectedCount == (mode == .grid ? 2 : 1))
            #expect(review.pairs.map(\.capture.id) == [photo.id])
            #expect(review.pairs.first?.changes.contains { $0.field == "Headline" && $0.after == "Camera headline" } == true)
            #expect(!FileManager.default.fileExists(atPath: sidecar.path))
            if mode == .grid { tab.selection = [other.id] } else { tab.focus = other.id }
            #expect(throws: BatchTemplateReviewError.self) { try review.apply() }
            tab.selection = selection
            tab.focus = photo.id
            server.policy = .raw
            #expect(throws: BatchTemplateReviewError.self) { try review.apply() }
            server.policy = .sidecarAndJPEG
            try review.apply()
            workspace.pairedJPEGImport = nil
            try await eventually { !server.busy && server.fields[photo.id]?.values.headline == "Camera headline" }
            #expect(await session.saveCount == 2)
            #expect(tab.selection == selection && tab.focus == photo.id)
            #expect(try Data(contentsOf: jpeg) == bytes)
            #expect(try await workspace.metadata.read(sidecar).metadata.headline == "Camera headline")
            #expect(!FileManager.default.fileExists(atPath: root.appending(path: "A0.jpg.xmp").path))
            server.history(.undo)
            try await eventually { !server.busy }
            #expect(!FileManager.default.fileExists(atPath: sidecar.path))
            #expect(try Data(contentsOf: jpeg) == bytes)
            server.history(.redo)
            try await eventually { !server.busy }
            #expect(try await workspace.metadata.read(sidecar).metadata.credit == "Camera credit")
        }
    }
}

extension ServerSessionTests {
    @Test func serverImportChecksAllReviewedBatchesBeforeWritingTheFirstSidecar() async throws {
        try await fixture { root, workspace, session, server in
            let row = try #require(server.rows.values.first)
            _ = try await session.command(.save(job: UUID(), ids: [row.id], policy: .jpeg,
                patch: .init(credit: .set("Newsroom")), order: MetadataReadOrder.default.wire))
            let jpeg = try Data(contentsOf: root.appending(path: "A0.jpg"))
            // A TIFF-based RAW header with a single width field and no XMP.
            // The worker can read this directory but must never embed in CR2.
            let raw = Data([0x49, 0x49, 42, 0, 16, 0, 0, 0, 67, 82, 2, 0, 0, 0, 0, 0,
                            1, 0, 0, 1, 4, 0, 1, 0, 0, 0, 32, 0, 0, 0, 0, 0, 0, 0])
            for i in 0..<33 {
                if i > 0 { try jpeg.write(to: root.appending(path: "A\(i).jpg")) }
                try raw.write(to: root.appending(path: "A\(i).CR2"))
            }
            server.open([])
            try await eventually { !server.loading && server.connected }
            server.policy = .sidecar
            let tab = server.tab
            try #require(tab.visible.count == 33)
            tab.selection = Set(tab.visible.map(\.id))
            workspace.reviewCommandAction(.importPairedJPEG, surfaceMode: .grid).perform()
            let request = try #require(workspace.pairedJPEGImport)
            let preview = try await workspace.preparePairedJPEGPreview(.fillMissing, request: request)
            #expect(await session.jpegReviewCounts == [32, 1])
            #expect(preview.pairs.count == 33)
            #expect(preview.pairs.allSatisfy { $0.changes.contains { $0.field == "Credit" && $0.after == "Newsroom" } })
            let final = try #require(preview.pairs.last?.capture.raster)
            try jpeg.write(to: root.appending(path: final.url.lastPathComponent), options: .atomic)
            try preview.apply()
            workspace.pairedJPEGImport = nil
            try await eventually { !server.busy }
            #expect(server.connected && server.message != nil && server.undo.isEmpty)
            #expect(await session.saveCount == 2)
            let contents = try FileManager.default.contentsOfDirectory(atPath: root.path)
            #expect(!contents.contains { $0.hasSuffix(".xmp") })
        }
    }
}
