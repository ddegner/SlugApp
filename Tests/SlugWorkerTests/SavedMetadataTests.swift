import Foundation
import FrameReviewMetadata
import SlugWire
import XCTest
#if os(macOS)
import ImageIO
#endif

@testable import SlugWorker

extension SlugWorkerTests {
    private var savedFields: Data {
        Data("""
            <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
              <rdf:Description rdf:about="" xmlns:dc="http://purl.org/dc/elements/1.1/"
                xmlns:xmp="http://ns.adobe.com/xap/1.0/" xmlns:photoshop="http://ns.adobe.com/photoshop/1.0/"
                photoshop:Credit="Desk" xmp:Rating="3.5">
                <dc:creator><rdf:Seq><rdf:li>One</rdf:li><rdf:li>Two</rdf:li></rdf:Seq></dc:creator>
                <dc:description><rdf:Alt><rdf:li xml:lang="x-default">At work</rdf:li><rdf:li xml:lang="fr">Au travail</rdf:li></rdf:Alt></dc:description>
              </rdf:Description>
            </rdf:RDF>
            """.utf8)
    }

    func testManualEmbeddingChecksEveryFileBeforeWritingAndUndoesOnlyTheImage() throws {
        try fixture { folder, _, worker in
            let a = folder.appendingPathComponent("A.jpg")
            let b = folder.appendingPathComponent("B.jpg")
            let xmp = folder.appendingPathComponent("A.jpg.xmp")
            try jpeg.write(to: a)
            try savedFields.write(to: xmp)
            try Data("not a JPEG".utf8).write(to: b)
            try seed.write(to: folder.appendingPathComponent("B.jpg.xmp"))
            let rows = try listing(worker).photos
            let first = try XCTUnwrap(rows.first { $0.name == "A.jpg" })
            let second = try XCTUnwrap(rows.first { $0.name == "B.jpg" })
            let failure = try result(worker, .writeMetadata(job: UUID(), targets: [.init(first), .init(second)],
                                                            operation: .embed(.jpeg)))
            XCTAssertEqual(failure.targets?[second.id]?.state, .failed)
            XCTAssertEqual(failure.targets?[first.id]?.state, .unattempted)
            XCTAssertTrue(failure.complete && failure.saved.isEmpty)
            XCTAssertEqual(try Data(contentsOf: a), jpeg)
            let job = UUID()
            let command = RemoteCommand.writeMetadata(job: job, targets: [.init(first)], operation: .embed(.jpeg))
            let saved = try result(worker, command)
            XCTAssertEqual(saved.saved, ["A.jpg"], "\(saved.failures)")
            XCTAssertEqual(try Data(contentsOf: xmp), savedFields)
            let updated = try XCTUnwrap(saved.photos[first.id])
            XCTAssertNotEqual(updated.id, first.id)
            let output = try Data(contentsOf: a)
            let (_, packet, _) = try MetadataRenderer.parse(output, fileExtension: "jpg", kind: .jpeg,
                readerVersion: .current, checksManifestReferences: true)
            XCTAssertEqual(try packet.metadata().fractionalRating, "3.5")
            XCTAssertEqual(try packet.editorialCreators(), ["One", "Two"])
            XCTAssertEqual(try packet.languagesForEmbedding().first?.entries.map(\.value), ["At work", "Au travail"])
            XCTAssertEqual(try result(worker, command).photos[first.id], updated)
            let unchanged = try result(worker, .writeMetadata(job: UUID(), targets: [.init(updated)], operation: .embed(.jpeg)))
            XCTAssertEqual(unchanged.targets?[updated.id]?.state, .unchanged)
            XCTAssertEqual(try result(worker, .undo(job: UUID(), previous: job)).saved, ["A.jpg"])
            XCTAssertEqual(try Data(contentsOf: a), jpeg)
            XCTAssertEqual(try Data(contentsOf: xmp), savedFields)
        }
    }

    func testManualEmbeddingRespectsManifestAndMissingSidecar() throws {
        try fixture { folder, _, worker in
            let image = folder.appendingPathComponent("A.jpg")
            try jpeg.write(to: image)
            let original = try XCTUnwrap(listing(worker).photos.first)
            let command = RemoteCommand.writeMetadata(job: UUID(), targets: [.init(original)], operation: .embed(.jpeg))
            XCTAssertEqual(try result(worker, command).targets?[original.id]?.state, .unchanged)
            try seed.write(to: folder.appendingPathComponent("A.jpg.xmp"))
            try seed.write(to: folder.appendingPathComponent("A.c2pa"))
            let protected = try XCTUnwrap(listing(worker).photos.first)
            let refused = try result(worker, .writeMetadata(job: UUID(), targets: [.init(protected)], operation: .embed(.jpeg)))
            XCTAssertEqual(refused.targets?[protected.id]?.state, .failed)
            XCTAssertEqual(try Data(contentsOf: image), jpeg)
        }
    }

    func testReviewedJPEGImportHonorsBothModesAndNeverWritesItsSource() throws {
        guard let path = ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_SONY_ARW"] else {
            throw XCTSkip("Requires camera fixture")
        }
        try fixture { folder, _, worker in
            let primary = folder.appendingPathComponent("Frame.ARW")
            let source = folder.appendingPathComponent("Frame.jpg")
            let sidecar = folder.appendingPathComponent("Frame.xmp")
            try jpeg.write(to: source)
            try savedFields.write(to: folder.appendingPathComponent("Frame.jpg.xmp"))
            let jpg = try XCTUnwrap(listing(worker).photos.first)
            let embedded = try result(worker, .writeMetadata(job: UUID(), targets: [.init(jpg)], operation: .embed(.jpeg)))
            XCTAssertEqual(embedded.saved, ["Frame.jpg"])
            try FileManager.default.removeItem(at: folder.appendingPathComponent("Frame.jpg.xmp"))
            try FileManager.default.copyItem(at: URL(fileURLWithPath: path), to: primary)
            try seed.write(to: sidecar)
            let original = try Data(contentsOf: primary)
            let cameraJPEG = try Data(contentsOf: source)
            let pair = try XCTUnwrap(listing(worker).photos.first)
            let fill = RemoteJPEGImport(mode: .fillMissing, policy: .sidecarAndJPEG, order: order)
            let overwrite = RemoteJPEGImport(mode: .overwritePopulated, policy: .sidecarRAWAndJPEG, order: order)
            guard case .jpegReview(let missing) = try worker.execute(.reviewJPEG(targets: [.init(pair)], options: fill)),
                  case .jpegReview(let all) = try worker.execute(.reviewJPEG(targets: [.init(pair)], options: overwrite))
            else { return XCTFail() }
            XCTAssertNil(missing[pair.id]?.first { $0.field == "Credit" })
            XCTAssertEqual(all[pair.id]?.first { $0.field == "Credit" }?.before, "Untouched")
            XCTAssertEqual(all[pair.id]?.first { $0.field == "Credit" }?.after, "Desk")
            XCTAssertEqual(all[pair.id]?.first { $0.field == "Byline" }?.after, "One, Two")
            XCTAssertEqual(all[pair.id]?.first { $0.field == "Rating" }?.after, "3.5")
            XCTAssertEqual(try Data(contentsOf: sidecar), seed)
            XCTAssertEqual(try Data(contentsOf: primary), original)
            let filled = try result(worker, .writeMetadata(job: UUID(), targets: [.init(pair)], operation: .importJPEG(fill)))
            XCTAssertEqual(filled.saved, ["Frame.xmp"], "\(filled.failures)")
            let packet = try XMPPacket(Data(contentsOf: sidecar))
            XCTAssertEqual(try packet.metadata().credit, "Untouched")
            XCTAssertEqual(try packet.editorialCreators(), ["One", "Two"])
            XCTAssertEqual(try packet.languagesForEmbedding().first?.entries.last?.value, "Au travail")
            let current = try XCTUnwrap(filled.photos[pair.id])
            let stale = try result(worker, .writeMetadata(job: UUID(), targets: [.init(pair)], operation: .importJPEG(overwrite)))
            XCTAssertTrue(stale.saved.isEmpty && !stale.failures.isEmpty)
            let before = try Data(contentsOf: sidecar)
            let job = UUID()
            let edited = try result(worker, .writeMetadata(job: job, targets: [.init(current)], operation: .importJPEG(overwrite)))
            XCTAssertEqual(edited.saved, ["Frame.xmp", "Frame.ARW"], "\(edited.failures)")
            XCTAssertEqual(try XMPPacket(Data(contentsOf: sidecar)).metadata().credit, "Desk")
            XCTAssertNotEqual(try Data(contentsOf: primary), original)
            XCTAssertEqual(try Data(contentsOf: source), cameraJPEG)
            let undo = try result(worker, .undo(job: UUID(), previous: job))
            XCTAssertTrue(undo.failures.isEmpty)
            XCTAssertEqual(try Data(contentsOf: primary), original)
            XCTAssertEqual(try Data(contentsOf: sidecar), before)
            XCTAssertEqual(try Data(contentsOf: source), cameraJPEG)
        }
    }
}

extension SlugWorkerTests {
    private func verifySavedCredit(in file: URL, sidecar: URL, format: MetadataEmbeddingFormat,
                                   worker: SlugWorker) throws {
        let before = try Data(contentsOf: file)
        try seed.write(to: sidecar)
        let row = try XCTUnwrap(listing(worker).photos.first)
        let job = UUID()
        let reply = try result(worker, .writeMetadata(job: job, targets: [.init(row)], operation: .embed(format)))
        XCTAssertEqual(reply.saved, [file.lastPathComponent], "\(format) \(reply.failures)")
        let after = try Data(contentsOf: file)
        XCTAssertTrue(after != before)
        let (_, packet, _) = try MetadataRenderer.parse(after, fileExtension: file.pathExtension.lowercased(),
            kind: MetadataImageKind(format), readerVersion: .current, checksManifestReferences: true)
        XCTAssertEqual(try packet.metadata().credit, "Untouched", "\(format)")
        XCTAssertEqual(try Data(contentsOf: sidecar), seed)
        XCTAssertEqual(try result(worker, .undo(job: UUID(), previous: job)).saved, [file.lastPathComponent])
        XCTAssertTrue(try Data(contentsOf: file) == before)
    }

    func testSavedMetadataEmbeddingOnAllFourCameraFilesLeavesThePairedJPEGAlone() throws {
        for key in ["SONY_ARW", "DNG", "CANON_RAW_EOS_R", "NIKON_NEF"] {
            guard let path = ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_" + key] else {
                throw XCTSkip("Requires camera fixtures")
            }
            try fixture { folder, _, worker in
                let original = URL(fileURLWithPath: path)
                let file = folder.appendingPathComponent("Frame." + original.pathExtension)
                try FileManager.default.copyItem(at: original, to: file)
                let pair = folder.appendingPathComponent("Frame.jpg")
                try jpeg.write(to: pair)
                let format = try XCTUnwrap(MetadataEmbeddingFormat(fileExtension: file.pathExtension.lowercased(), kind: .raw))
                try verifySavedCredit(in: file, sidecar: folder.appendingPathComponent("Frame.xmp"),
                                      format: format, worker: worker)
                XCTAssertEqual(try Data(contentsOf: pair), jpeg)
            }
        }
    }

    #if os(macOS)
    func testSavedMetadataEmbeddingOnTIFF() throws {
        try fixture { folder, _, worker in
            let file = folder.appendingPathComponent("Frame.tiff")
            let source = try XCTUnwrap(CGImageSourceCreateWithData(jpeg as CFData, nil))
            let frame = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
            let output = try XCTUnwrap(CGImageDestinationCreateWithURL(file as CFURL, "public.tiff" as CFString, 1, nil))
            CGImageDestinationAddImage(output, frame, nil)
            XCTAssertTrue(CGImageDestinationFinalize(output))
            try verifySavedCredit(in: file, sidecar: folder.appendingPathComponent("Frame.tiff.xmp"),
                                  format: .tiff, worker: worker)
        }
    }
    #endif
}
