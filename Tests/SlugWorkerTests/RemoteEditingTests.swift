import Foundation
import FrameReviewMetadata
import SlugWire
import XCTest

@testable import SlugWorker

#if os(macOS)
    import ImageIO
    import CoreGraphics
#endif

extension SlugWorkerTests {
    func testCameraHeaderSkipsCompressedImageBytesAndEditorialDates() throws {
        final class Header: RandomAccessByteSource {
            let length: UInt64 = 1 << 30
            let data: Data
            var bytesRead = 0

            init(_ prefix: Data) { data = prefix + Data(repeating: 0, count: 4096) }

            func read(_ bounds: Range<UInt64>) throws -> Data {
                guard bounds.upperBound <= data.count else { throw XMPStoreError.tooLarge }
                bytesRead += bounds.count
                return data.subdata(in: Int(bounds.lowerBound)..<Int(bounds.upperBound))
            }
        }

        let packet = Data("http://ns.adobe.com/xap/1.0/\0".utf8) + Data("""
            <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
            <rdf:Description xmlns:photoshop="http://ns.adobe.com/photoshop/1.0/" photoshop:DateCreated="2001-12-24T04:05:06"/>
            </rdf:RDF>
            """.utf8)
        let size = packet.count + 2
        let marker = Data([0xff, 0xe1, UInt8(size >> 8), UInt8(size & 255)])
        let header = Header(jpeg.prefix(2) + marker + packet + jpeg.dropFirst(2))
        let facts = try RemoteCameraFacts.read(header, suffix: "jpg")
        XCTAssertEqual(facts.width, 64)
        XCTAssertEqual(facts.height, 48)
        XCTAssertNil(facts.clock)
        XCTAssertLessThanOrEqual(header.bytesRead, 2048)
    }

    func testCameraReadsRequireIssuedCurrentRowsAndStayBounded() throws {
        try fixture { folder, _, worker in
            let first = folder.appendingPathComponent("A.jpg")
            try jpeg.write(to: first)
            try jpeg.write(to: folder.appendingPathComponent("B.jpg"))
            let ids = try listing(worker).photos.map(\.id)
            try jpeg.write(to: first, options: .atomic)
            XCTAssertThrowsError(try worker.execute(.camera(ids: Array(repeating: ids[1], count: 13), preferJPEG: false)))
            guard case .camera(let result) = try worker.execute(.camera(ids: ids + ["unissued"], preferJPEG: false))
            else { return XCTFail() }
            XCTAssertEqual(Set(result.keys), [ids[1]])
            XCTAssertEqual(result[ids[1]]?.width, 64)
            XCTAssertEqual(result[ids[1]]?.height, 48)
        }
    }

    func testGreetingRequiresAReleaseAndCarriesNoFeatureSwitches() throws {
        let old = Data(#"{"version":2,"build":82,"root":"1:1","name":"photos","writable":false,"renderer":"old"}"#.utf8)
        XCTAssertThrowsError(try JSONDecoder().decode(RemoteHello.self, from: old))
        let hello = RemoteHello(root: "1:1", name: "photos", writable: false)
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(hello))
        let fields = try XCTUnwrap(json as? [String: Any])
        XCTAssertEqual(Set(fields.keys), ["version", "build", "root", "name", "writable", "renderer"])
    }

    func testDelayedThumbnailDoesNotRejectOtherTiles() throws {
        try fixture { folder, _, worker in
            for name in ["A.jpg", "B.jpg"] { try jpeg.write(to: folder.appendingPathComponent(name)) }
            let start = try listing(worker)
            let a = start.photos[0]
            let b = start.photos[1]
            let saved = try result(
                worker, .save(job: UUID(), ids: [a.id], policy: .default, patch: .init(rating: .set(3)), order: order))
            let updated = try XCTUnwrap(saved.photos[a.id]?.id)
            let changed = a.id != updated
            XCTAssertTrue(changed)
            guard case .previews(let delayed) = try worker.execute(.previews(ids: [b.id, a.id], size: 384)) else {
                return XCTFail()
            }
            XCTAssertEqual(Set(delayed.keys), [b.id])
            guard case .ok = try worker.execute(.ping),
                case .previews(let retry) = try worker.execute(.previews(ids: [b.id, updated], size: 384))
            else { return XCTFail() }
            XCTAssertEqual(retry.count, 2)
            XCTAssertEqual(worker.listingCount, 1)
        }
    }

    func testReadOnlySessionCanReconnectAfterWriterExit() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let photos = root.appendingPathComponent("Photos")
        let state = root.appendingPathComponent("State")
        defer { try? FileManager.default.removeItem(at: root) }
        for dir in [photos, state] {
            try FileManager.default.createDirectory(
                at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        func make() throws -> SlugWorker {
            try SlugWorker(root: photos, expected: Directory.identifier(photos), state: state)
        }
        func permit(_ worker: SlugWorker) throws -> Bool {
            guard case .hello(let h) = try worker.execute(.hello(version: SlugWire.version)) else { return false }
            return h.writable
        }
        var first: SlugWorker? = try make()
        let second = try make()
        let a = try permit(first!)
        let b = try permit(second)
        first = nil
        let b2 = try permit(second)
        let c = try permit(make())
        XCTAssertTrue(a && !b && !b2 && c)
    }

    #if os(macOS)
        func testMacRasterFitAndPairedHIFTilesUseTheOrientedPrimary() throws {
            let ctx = try XCTUnwrap(CGContext(
                data: nil, width: 3072, height: 2304, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            ctx.setFillColor(red: 0.25, green: 0.41, blue: 0.58, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: 3072, height: 2304))
            let picture = try XCTUnwrap(ctx.makeImage())
            for (name, type) in [("A.jpg", "public.jpeg"), ("A.HIF", "public.heic")] {
                try fixture { folder, _, worker in
                    let url = folder.appendingPathComponent(name)
                    let out = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, type as CFString, 1, nil))
                    CGImageDestinationAddImage(out, picture, [
                        kCGImageDestinationEmbedThumbnail: true,
                        kCGImagePropertyOrientation: CGImagePropertyOrientation.right.rawValue
                    ] as CFDictionary)
                    XCTAssertTrue(CGImageDestinationFinalize(out))
                    try Data("Unreadable".utf8).write(to: folder.appendingPathComponent("A.ARW"))
                    let photos = try listing(worker).photos
                    XCTAssertEqual(photos.count, 1)
                    let photo = try XCTUnwrap(photos.first)
                    XCTAssertEqual(photo.files.first?.kind, .raw)
                    for size in type == "public.heic" ? [384, 512, 1280, 2048] : [2048] {
                        guard case .previews(let bytes) = try worker.execute(.previews(ids: [photo.id], size: size)),
                              let data = bytes[photo.id] else { return XCTFail("Missing camera rendition") }
                        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
                        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
                        XCTAssertEqual(image.width, size * 3 / 4)
                        XCTAssertEqual(image.height, size)
                    }
                }
            }
        }
    #endif

    func testLargeTIFFUsesSidecar() throws {
        try fixture { root, _, worker in
            let url = root.appendingPathComponent("A.tif")
            try Data().write(to: url)
            let file = try FileHandle(forWritingTo: url)
            try file.truncate(atOffset: UInt64(512 * 1024 * 1024 + 1))
            try file.close()
            let id = try XCTUnwrap(listing(worker).photos.first?.id)
            let outcome = try result(
                worker, .save(job: UUID(), ids: [id], policy: .default, patch: .init(rating: .set(3)), order: order))
            XCTAssertTrue(outcome.failures.isEmpty)
            XCTAssertEqual(outcome.saved, ["A.tif.xmp"])
        }
    }

    func testUnwritableMemberRefusesTheWholePhotoBeforePublication() throws {
        try fixture { root, _, worker in
            let image = root.appendingPathComponent("Frame.jpg")
            let sidecar = root.appendingPathComponent("Frame.jpg.xmp")
            try jpeg.write(to: image)
            try seed.write(to: sidecar)
            try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: image.path)
            let id = try XCTUnwrap(listing(worker).photos.first?.id)
            let denied = try result(worker, .save(job: UUID(), ids: [id], policy: .sidecarAndJPEG,
                patch: .init(rating: .set(4)), order: order))
            XCTAssertEqual(denied.targets?[id]?.state, .failed)
            XCTAssertEqual(denied.failures, ["Frame.jpg — No write access to Frame.jpg."])
            XCTAssertTrue(denied.saved.isEmpty)
            XCTAssertNil(denied.uncertain)
            XCTAssertEqual(try Data(contentsOf: image), jpeg)
            XCTAssertEqual(try Data(contentsOf: sidecar), seed)
            let allowed = try result(worker, .save(job: UUID(), ids: [id], policy: .sidecar,
                patch: .init(rating: .set(4)), order: order))
            XCTAssertEqual(allowed.saved, ["Frame.jpg.xmp"])
            XCTAssertEqual(try Data(contentsOf: image), jpeg)
            let undo = try result(worker, .undo(job: UUID(), previous: allowed.job))
            XCTAssertEqual(undo.saved, allowed.saved)
            XCTAssertEqual(try Data(contentsOf: sidecar), seed)
        }
    }

    func testBatchRecordsFailuresAndUntouchedTargets() throws {
        try fixture { root, _, worker in
            for name in ["A", "B", "C"] { try jpeg.write(to: root.appendingPathComponent(name + ".jpg")) }
            try Data("invalid XMP".utf8).write(to: root.appendingPathComponent("B.jpg.xmp"))
            let ids = try listing(worker).photos.map(\.id)
            let saved = try result(
                worker, .save(job: UUID(), ids: ids, policy: .sidecar, patch: .init(rating: .set(4)), order: order))
            XCTAssertEqual(saved.saved, ["A.jpg.xmp"])
            XCTAssertEqual(saved.failures.count, 1)
            XCTAssertEqual(ids.compactMap { saved.targets?[$0]?.state }, [.saved, .failed, .unattempted])
            XCTAssertEqual(Set(saved.photos.keys), [ids[0]])
            XCTAssertEqual(worker.listingCount, 1)
            let undone = try result(worker, .undo(job: UUID(), previous: saved.job))
            XCTAssertEqual(undone.saved, saved.saved)
            XCTAssertEqual(worker.listingCount, 1)
        }
    }

    func testExportRequiresCurrentIssuedPhotosAndAllCompanions() throws {
        try fixture { root, _, worker in
            let file = root.appendingPathComponent("A.jpg")
            try jpeg.write(to: file)
            let target = RemotePhotoVersion(try XCTUnwrap(listing(worker).photos.first))
            guard case .ok = try worker.execute(.checkExport(targets: [target])) else { return XCTFail() }
            XCTAssertThrowsError(try worker.execute(.checkExport(targets: [])))
            XCTAssertThrowsError(try worker.execute(.checkExport(targets: Array(repeating: target, count: 33))))
            let sidecar = root.appendingPathComponent("A.xmp")
            try Data("new".utf8).write(to: sidecar)
            XCTAssertThrowsError(try worker.execute(.checkExport(targets: [target])))
            let current = RemotePhotoVersion(try XCTUnwrap(listing(worker).photos.first))
            XCTAssertThrowsError(try worker.execute(.checkExport(targets: [target])))
            guard case .ok = try worker.execute(.checkExport(targets: [current])) else { return XCTFail() }
            try jpeg.write(to: file, options: .atomic)
            XCTAssertThrowsError(try worker.execute(.checkExport(targets: [current])))
        }
    }

    func testNewCompanionRevalidatesFolderMembership() throws {
        try fixture { root, _, worker in
            try jpeg.write(to: root.appendingPathComponent("A.jpg"))
            let id = try XCTUnwrap(listing(worker).photos.first?.id)
            try jpeg.write(to: root.appendingPathComponent("A.jpeg"))
            let refused = try result(
                worker, .save(job: UUID(), ids: [id], policy: .sidecar, patch: .init(rating: .set(4)), order: order))
            XCTAssertTrue(refused.saved.isEmpty)
            XCTAssertEqual(refused.targets?[id]?.state, .failed)
            XCTAssertEqual(worker.listingCount, 2)
        }
    }

    func testAllReadOrdersResolveEachField() throws {
        try fixture { root, _, worker in
            try jpeg.write(to: root.appendingPathComponent("A.jpg"))
            let id = try XCTUnwrap(listing(worker).photos.first?.id)
            let embedded = try result(
                worker,
                .save(
                    job: UUID(), ids: [id], policy: .jpeg,
                    patch: .init(rating: .set(2), caption: .set("embedded")), order: order))
            let next = try XCTUnwrap(embedded.photos[id]?.id)
            let overlay = try result(
                worker,
                .save(
                    job: UUID(), ids: [next], policy: .sidecar,
                    patch: .init(rating: .set(5)), order: order))
            XCTAssertTrue(overlay.failures.isEmpty)
            XCTAssertEqual(MetadataReadOrder.allCases.count, 6)
            for priority in MetadataReadOrder.allCases {
                guard case .fields(let values) = try worker.execute(.fields(ids: [next], order: priority.wire)) else {
                    return XCTFail()
                }
                let first = priority.sources.first { $0 != .raw }
                XCTAssertEqual(values[next]?.values.rating, first == .sidecar ? 5 : 2)
                XCTAssertEqual(values[next]?.values.caption, "embedded")
            }
        }
    }
}
