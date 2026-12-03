import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import FrameReviewApp
@testable import FrameReviewCore

@MainActor
struct PairedJPEGImportWorkflowTests {
    nonisolated private static let nikonPath = ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_NIKON_NEF"]

    @Test(.enabled(if: nikonPath != nil))
    func liveNikonGridAndDetailsAgreeBeforeAndAfterReviewedImport() async throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "frame-review-nikon-jpeg-import-" + UUID().uuidString, directoryHint: .isDirectory)
        let folder = root.appending(path: "Photos", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let original = URL(filePath: try #require(Self.nikonPath))
        let raw = folder.appending(path: "Pair.NEF")
        let jpeg = folder.appending(path: "Pair.jpg")
        try FileManager.default.copyItem(at: original, to: raw)
        let workspace = testWorkspace(supportDirectory: root.appending(path: "Support", directoryHint: .isDirectory))
        let rawBytes = try Data(contentsOf: raw)
        let source = try makeJPEG(jpeg)
        let embedded = try await workspace.metadata.readJPEG(source)
        _ = try await workspace.metadata.embedJPEG(
            XMPPatch(rating: .set(5), label: .set("Purple"), caption: .set("JPEG caption")),
            in: source, expected: embedded.version
        )
        let jpegBytes = try Data(contentsOf: jpeg)
        let sidecar = folder.appending(path: "Pair.xmp")
        let missing = try await workspace.metadata.read(sidecar)
        _ = try await workspace.metadata.apply(XMPPatch(rating: .set(0), label: .clear), to: sidecar, expected: missing.version)

        workspace.refreshHistory()
        await workspace.historyTask?.value
        let tab = ReviewTab(lease: FolderLease(folder))
        workspace.folderTabs.append(tab)
        workspace.folderTabs.activate(tab.id)
        tab.isLoading = false
        for try await scan in PhotoLibrary.scan(folder) where scan.isComplete {
            tab.replaceCaptures(scan.captures, complete: true, marks: [:], ratings: [:])
        }
        let capture = try #require(tab.captures.first)
        tab.choose(capture.id, extending: false, toggling: false)
        await workspace.loadViewportReviewMarks([capture], in: tab)
        #expect(workspace.ratings[capture.id] == 0)
        #expect(workspace.portableLabels[capture.id] == "")
        workspace.loadFocusedMetadata()
        await workspace.focusedMetadataTask?.value
        #expect(workspace.drafts[capture.id]?.baseline.rating == 0)
        #expect(workspace.drafts[capture.id]?.baseline.label == nil)

        workspace.beginPairedJPEGMetadataImport(in: .contactSheet)
        let request = try #require(workspace.pairedJPEGImport)
        let reviewed = try await workspace.preparePairedJPEGMetadataImport(.overwritePopulated, request: request)
        let preview = try #require(reviewed.targets.first?.jpegImport)
        #expect(preview.changes.contains { $0.field == "Caption" && $0.after == "JPEG caption" })
        #expect(try await workspace.metadata.read(sidecar).metadata.caption == nil)
        let work = try workspace.applyBatchTemplate(reviewed)
        workspace.pairedJPEGImport = nil
        if let flush = workspace.flushPendingSaves() { #expect(await flush.value) }
        #expect(work.result?.isSuccessful == true)
        let confirmed = try await workspace.metadata.read(sidecar)
        #expect(confirmed.metadata.rating == 5)
        #expect(confirmed.metadata.label == "Purple")
        #expect(confirmed.metadata.caption == "JPEG caption")
        #expect(try Data(contentsOf: raw) == rawBytes)
        #expect(try Data(contentsOf: jpeg) == jpegBytes)
        await workspace.focusedMetadataTask?.value
        workspace.loadFocusedMetadata(force: true)
        await workspace.focusedMetadataTask?.value
        #expect(workspace.ratings[capture.id] == 5)
        #expect(workspace.portableLabels[capture.id] == "Purple")
        #expect(workspace.drafts[capture.id]?.baseline.rating == 5)
        #expect(workspace.drafts[capture.id]?.baseline.caption == "JPEG caption")
        workspace.close(tab)
    }

    private func makeJPEG(_ url: URL) throws -> PhotoFile {
        let imageContext = try #require(CGContext(
            data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        let image = try #require(imageContext.makeImage())
        let destination = try #require(CGImageDestinationCreateWithURL(
            url as CFURL, UTType.jpeg.identifier as CFString, 1, nil
        ))
        CGImageDestinationAddImage(destination, image, nil)
        try #require(CGImageDestinationFinalize(destination))
        return try #require(PhotoFile(url: url, kind: .raster))
    }
}
