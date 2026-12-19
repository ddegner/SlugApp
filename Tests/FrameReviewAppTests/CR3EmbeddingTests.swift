import CoreGraphics
import CryptoKit
import Foundation
import FrameReviewCore
import Testing
@testable import FrameReviewApp

@MainActor
struct CR3EmbeddingTests {
    private static let renditionSizes: [(ReviewImageRepresentation, Int)] = [
        (.thumbnail, 384), (.fit, 1600), (.detail, 3200),
    ]

    @Test(
        arguments: ["FRAME_REVIEW_TEST_CANON_CR3", "FRAME_REVIEW_TEST_CANON_CRAW",
                    "FRAME_REVIEW_TEST_CANON_RAW_EOS_R", "FRAME_REVIEW_TEST_CANON_RAW_R6III"].filter {
            ProcessInfo.processInfo.environment[$0] != nil
        }
    )
    func embedsSavedMetadataThroughReviewAndKeepsCameraPixels(fixtureKey: String) async throws {
        let fixture = try #require(ProcessInfo.processInfo.environment[fixtureKey])
        let originalURL = URL(filePath: fixture)
        let root = URL(filePath: "/private/tmp", directoryHint: .isDirectory)
            .appending(path: "frame-review-cr3-embedding-" + UUID().uuidString, directoryHint: .isDirectory)
        let photos = root.appending(path: "Photos", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let image = photos.appending(path: "Frame.CR3")
        let sidecar = image.deletingPathExtension().appendingPathExtension("xmp")
        try FileManager.default.copyItem(at: originalURL, to: image)
        let original = try Data(contentsOf: image)
        let uuid = Data([0xbe, 0x7a, 0xcf, 0xcb, 0x97, 0xa9, 0x42, 0xe8,
                         0x9c, 0x71, 0x99, 0x94, 0x91, 0xe3, 0xaf, 0xac])
        let packetStart = try #require(original.range(of: uuid)).upperBound
        let packetEnd = packetStart + 65_536
        try #require(packetEnd <= original.count)
        let originalClock = try #require(PhotoLibrary.captureDateCreatedText(for: image))
        let store = XMPStore()
        let authored = try await store.apply(
            XMPPatch(rating: .set(4), label: .set("Yellow"), caption: .set("Verified CR3 caption"),
                     keywords: .replace(["Cambridge", "MA"]), iptc: [.city: .set(.text("Cambridge"))]),
            to: sidecar, expected: try await store.read(sidecar).version
        )
        let originalSidecar = try Data(contentsOf: sidecar)

        let workspace = testWorkspace(supportDirectory: root.appending(path: "Support", directoryHint: .isDirectory))
        workspace.transferWorkflow.reservations = [:]
        let tab = ReviewTab(lease: FolderLease(photos))
        workspace.folderTabs.append(tab)
        workspace.folderTabs.activate(tab.id)
        workspace.scan(tab)
        await tab.scanTask?.value
        defer { workspace.close(tab) }
        let capture = try #require(tab.captures.first)
        workspace.select(capture.id)
        let originalRenditions = try await renditions(for: capture, from: workspace.media)
        workspace.requestMetadataEmbedding(in: .cr3)
        let request = try #require(workspace.metadataEmbeddingRequest)
        #expect(request.format.commandTitle == "Embed Saved Metadata in Canon CR3s…")
        #expect(request.captures == [capture])
        await (try #require(workspace.embedMetadata(request))).value
        while let scan = tab.scanTask { await scan.value }
        #expect(workspace.jobOutcomes.allSatisfy { $0.workflow != .embedMetadata || $0.phase != .done })
        let embeddingLog = await workspace.jobLog.snapshot(matching: .init(workflow: .embedMetadata))
        #expect(embeddingLog.entries.contains { $0.step == "Done" && $0.message == "1 Canon CR3 updated, 0 unchanged, 0 couldn’t be updated." })
        #expect(tab.focus == capture.id)
        #expect(tab.selection == [capture.id])
        #expect(workspace.metadataPending.isEmpty)
        let refreshed = try #require(tab.byID[capture.id])
        #expect(refreshed.primary.revision != capture.primary.revision)
        for ((representation, pixels), previous) in zip(Self.renditionSizes, originalRenditions)
            where representation != .detail {
            let request = reviewRequest(refreshed, representation: representation, pixels: pixels, pairedJPEG: false)
            #expect(workspace.media.peekCachedImage(for: request)?.image === previous.image)
        }
        let embedded = try await store.readEmbedded(image)
        #expect(embedded.caption == authored.metadata.caption)
        #expect(embedded.label == authored.metadata.label)
        #expect(embedded.rating == authored.metadata.rating)
        #expect(embedded.keywords == authored.metadata.keywords)
        #expect(embedded.iptc[.city] == authored.metadata.iptc[.city])
        #expect(PhotoLibrary.captureDateCreatedText(for: image) == originalClock)

        let updated = try Data(contentsOf: image)
        try #require(updated.count == original.count)
        #expect(updated[..<packetStart] == original[..<packetStart])
        #expect(updated[packetEnd...] == original[packetEnd...])
        #expect(updated[packetStart..<packetEnd] != original[packetStart..<packetEnd])
        #expect(try Data(contentsOf: sidecar) == originalSidecar)
        #expect(try Data(contentsOf: originalURL) == original)
        let refreshedRenditions = try await renditions(for: refreshed, from: MediaPipeline())
        #expect(try pixelDigests(refreshedRenditions) == pixelDigests(originalRenditions))
        #expect(try await store.embedSavedMetadata(from: sidecar, in: refreshed.primary) == refreshed.primary)
    }

    private func renditions(for capture: PhotoCapture, from pipeline: MediaPipeline) async throws -> [ReviewImage] {
        var result: [ReviewImage] = []
        for (representation, pixels) in Self.renditionSizes {
            let request = reviewRequest(capture, representation: representation, pixels: pixels, pairedJPEG: false)
            let image = try await pipeline.image(for: request, priority: .preview)
            #expect(image.source == (representation == .detail ? .renderedRAW : .embeddedRAW))
            result.append(image)
        }
        return result
    }

    private func pixelDigests(_ images: [ReviewImage]) throws -> [SHA256.Digest] {
        try images.map { image in
            let data = try #require(image.image.dataProvider?.data)
            return SHA256.hash(data: data as Data)
        }
    }
}
