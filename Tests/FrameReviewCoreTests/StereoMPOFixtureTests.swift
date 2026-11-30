import CoreGraphics
import CryptoKit
import Foundation
import XCTest
@testable import FrameReviewCore

@MainActor
final class StereoMPOFixtureTests: XCTestCase {
    func testFinePixStereoUsesTheFirstViewAndIngestsWithItsSidecar() async throws {
        guard let directory = ProcessInfo.processInfo.environment["FRAME_REVIEW_MPO_QUALIFICATION_FIXTURES"] else {
            throw XCTSkip("The original camera MPO is an optional, separately downloaded fixture.")
        }
        let filename = "FinePix-REAL3D-W3.MPO"
        let fixture = URL(fileURLWithPath: directory, isDirectory: true).appendingPathComponent(filename)
        let original = try Data(contentsOf: fixture, options: .mappedIfSafe)
        XCTAssertEqual(SHA256.hash(data: original).map { String(format: "%02x", $0) }.joined(),
                       "ed7d87c3add130e5015d92e7b3a05cc4a97de4b3cc3631c1a8bb73851397a55f")

        // ExifTool's physical MPImage2 start, checked on the original fixture above.
        let secondViewStart = 4_876_544
        XCTAssertEqual(original[secondViewStart..<(secondViewStart + 2)], Data([0xff, 0xd8]))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let source = root.appendingPathComponent("Source", isDirectory: true)
        let target = root.appendingPathComponent("Ingest", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        let input = source.appendingPathComponent(filename)
        let first = root.appendingPathComponent("Primary.jpg")
        let second = root.appendingPathComponent("Second.jpg")
        try original.write(to: input)
        try original.prefix(secondViewStart).write(to: first)
        try original.dropFirst(secondViewStart).write(to: second)

        let capture = try await onlyCapture(in: source)
        XCTAssertEqual(capture.filename, filename)
        XCTAssertFalse(capture.hasAmbiguousCompanions)
        let media = MediaPipeline()
        for (representation, limit) in [(ReviewImageRepresentation.thumbnail, 384), (.fit, 1_600)] {
            let displayed = try await render(capture.primary, as: representation, limit: limit, using: media)
            let primary = try await render(try XCTUnwrap(PhotoFile(url: first, kind: .raster)), as: representation,
                                           limit: limit, using: media)
            let other = try await render(try XCTUnwrap(PhotoFile(url: second, kind: .raster)), as: representation,
                                         limit: limit, using: media)
            let displayPixels = try pixels(displayed.image)
            let primaryError = try meanColorError(displayPixels, pixels(primary.image))
            let secondaryError = try meanColorError(displayPixels, pixels(other.image))
            // ImageIO can downsample a native MPO thumbnail differently from the extracted JPEG.
            XCTAssertLessThan(primaryError, 2, representation.rawValue)
            XCTAssertLessThan(primaryError * 3, secondaryError, representation.rawValue)
        }

        let store = XMPStore()
        let patch = XMPPatch(caption: .set("FinePix stereo fixture"))
        let plan = try await store.planCaptureWrite(patch, to: capture, policy: .sidecarAndJPEG)
        let sidecar = try await store.applyCaptureSidecar(plan)
        XCTAssertTrue(sidecar.projections.isEmpty)
        XCTAssertEqual(sidecar.snapshot.metadata.caption, "FinePix stereo fixture")
        let reviewed = try await onlyCapture(in: source)
        let group = IngestGroup(files: reviewed.files.map(\.url), sourceRoot: source, reviewedCapture: reviewed)
        let operations = try FileOperations(journalURL: root.appendingPathComponent("Journal.sqlite"))
        let preview = try await operations.previewIngest(groups: [group], primary: target)
        let accepted = try await operations.confirmIngest(preview)
        let completed = try await operations.run(jobID: accepted.id)
        XCTAssertTrue(completed.isComplete)
        XCTAssertEqual(completed.items.count, 2)
        XCTAssertEqual(try Data(contentsOf: input), original)
        XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent(filename)), original)
        XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent(reviewed.sidecar.lastPathComponent)),
                       try Data(contentsOf: reviewed.sidecar))

        let templateTarget = root.appendingPathComponent("Template", isDirectory: true)
        try FileManager.default.createDirectory(at: templateTarget, withIntermediateDirectories: false)
        let templateCaption = "Caption from the transfer template"
        let template = PhotoCopyMetadata(image: input, sidecar: reviewed.sidecar,
                                         patch: XMPPatch(caption: .set(templateCaption)), writePolicy: .sidecarAndJPEG)
        let templateIngest = IngestGroup(files: reviewed.files.map(\.url), metadata: template, sourceRoot: source,
                                         reviewedCapture: reviewed)
        let templatePreview = try await operations.previewIngest(groups: [templateIngest], primary: templateTarget)
        XCTAssertTrue(templatePreview.items.allSatisfy { !$0.embedsMetadata && $0.metadataIssue == nil })
        let templateCopy = try await operations.previewPhotoCopy(groups: [templateIngest.copy], destination: templateTarget,
                                                                conflicts: .fail)
        XCTAssertTrue(templateCopy.items.allSatisfy { !$0.embedsMetadata && $0.metadataIssue == nil })
        let appliedTemplate = try await operations.confirmIngest(templatePreview)
        let templated = try await operations.run(jobID: appliedTemplate.id)
        XCTAssertTrue(templated.isComplete)
        XCTAssertEqual(try Data(contentsOf: templateTarget.appendingPathComponent(filename)), original)
        let templatedSidecar = try await store.read(templateTarget.appendingPathComponent(reviewed.sidecar.lastPathComponent))
        XCTAssertEqual(templatedSidecar.metadata.caption, templateCaption)
    }

    private func onlyCapture(in source: URL) async throws -> PhotoCapture {
        for try await batch in PhotoLibrary.scan(source) where batch.isComplete {
            XCTAssertEqual(batch.captures.count, 1)
            return try XCTUnwrap(batch.captures.first)
        }
        throw CocoaError(.fileReadNoSuchFile)
    }

    private func render(_ photo: PhotoFile, as representation: ReviewImageRepresentation, limit: Int,
                        using media: MediaPipeline) async throws -> ReviewImage {
        let request = ReviewImageRequest(url: photo.url, revision: photo.revision, isRAW: false,
                                         representation: representation, maximumPixelSize: limit)
        return try await media.image(for: request, priority: .visible)
    }

    private func pixels(_ image: CGImage) throws -> Data {
        let width = 64
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: width, bitsPerComponent: 8,
                                              bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: width))
        return try Data(bytes: XCTUnwrap(context.data), count: width * width * 4)
    }

    private func meanColorError(_ first: Data, _ second: Data) -> Double {
        let distance = first.indices.filter { $0 % 4 != 3 }.reduce(0) { sum, index in
            sum + abs(Int(first[index]) - Int(second[index]))
        }
        return Double(distance) / Double(first.count / 4 * 3)
    }
}
