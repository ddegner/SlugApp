import Foundation
import XCTest
import SlugWire
import FrameReviewMetadata
@testable import SlugWorker

final class SlugWorkerTests: XCTestCase {
    let order = ["XMP Sidecar", "Developed Image", "RAW"]
    let jpeg = Data(base64Encoded: "/9j/4AAQSkZJRgABAQAASABIAAD/4QBARXhpZgAATU0AKgAAAAgAAYdpAAQAAAABAAAAGgAAAAAAAqACAAQAAAABAAAAQKADAAQAAAABAAAAMAAAAAD/wAARCAAwAEADASIAAhEBAxEB/8QAHwAAAQUBAQEBAQEAAAAAAAAAAAECAwQFBgcICQoL/8QAtRAAAgEDAwIEAwUFBAQAAAF9AQIDAAQRBRIhMUEGE1FhByJxFDKBkaEII0KxwRVS0fAkM2JyggkKFhcYGRolJicoKSo0NTY3ODk6Q0RFRkdISUpTVFVWV1hZWmNkZWZnaGlqc3R1dnd4eXqDhIWGh4iJipKTlJWWl5iZmqKjpKWmp6ipqrKztLW2t7i5usLDxMXGx8jJytLT1NXW19jZ2uHi4+Tl5ufo6erx8vP09fb3+Pn6/8QAHwEAAwEBAQEBAQEBAQAAAAAAAAECAwQFBgcICQoL/8QAtREAAgECBAQDBAcFBAQAAQJ3AAECAxEEBSExBhJBUQdhcRMiMoEIFEKRobHBCSMzUvAVYnLRChYkNOEl8RcYGRomJygpKjU2Nzg5OkNERUZHSElKU1RVVldYWVpjZGVmZ2hpanN0dXZ3eHl6goOEhYaHiImKkpOUlZaXmJmaoqOkpaanqKmqsrO0tba3uLm6wsPExcbHyMnK0tPU1dbX2Nna4uPk5ebn6Onq8vP09fb3+Pn6/9sAQwACAgICAgIDAgIDBQMDAwUGBQUFBQYIBgYGBgYICggICAgICAoKCgoKCgoKDAwMDAwMDg4ODg4PDw8PDw8PDw8P/9sAQwECAgIEBAQHBAQHEAsJCxAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQ/90ABAAE/9oADAMBAAIRAxEAPwDn6KKKACiiigAooooAKKKKAP/Q5+iiigAooooAKKKKACiiigD/0efooooAKKKKACiiigAooooA/9k=")!
    let seed = Data("""
        <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
        <rdf:Description rdf:about="" xmlns:photoshop="http://ns.adobe.com/photoshop/1.0/" photoshop:Credit="Untouched"/>
        </rdf:RDF>
        """.utf8)

    func fixture(_ test: (URL, URL, SlugWorker) throws -> Void) throws {
        let fm = FileManager.default
        let stage = ProcessInfo.processInfo.environment["SLUG_TEST_ROOT"].map { URL(fileURLWithPath: $0) } ?? fm.temporaryDirectory
        let run = stage.appendingPathComponent("run-" + UUID().uuidString)
        try fm.createDirectory(at: run, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: run) }
        let photos = run.appendingPathComponent("Photos")
        let state = run.appendingPathComponent("State")
        for dir in [photos, state] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        let worker = try SlugWorker(root: photos, expected: Directory.identifier(photos), state: state)
        guard case .hello(let hello) = try worker.execute(.hello(version: SlugWire.version)), hello.writable else {
            return XCTFail("Fixture must run on a supported volume")
        }
        try test(photos, state, worker)
    }

    func listing(_ worker: SlugWorker) throws -> RemoteFolder {
        guard case .folder(let folder) = try worker.execute(.list(path: [], known: nil)) else {
            throw RemoteError("Missing listing")
        }
        return folder
    }

    func result(_ worker: SlugWorker, _ request: RemoteCommand) throws -> RemoteResult {
        guard case .result(let value) = try worker.execute(request) else { throw RemoteError("Missing receipt") }
        return value
    }

    func testFolderIsolationAndCache() throws {
        try fixture { folder, state, worker in
            let fm = FileManager.default
            try jpeg.write(to: folder.appendingPathComponent("A.jpg"))
            try jpeg.write(to: state.appendingPathComponent("Private.jpg"))
            try fm.createSymbolicLink(at: folder.appendingPathComponent("Link"), withDestinationURL: state)
            try fm.createSymbolicLink(at: folder.appendingPathComponent("B.jpg"), withDestinationURL: state.appendingPathComponent("Private.jpg"))
            try fm.linkItem(at: state.appendingPathComponent("Private.jpg"), to: folder.appendingPathComponent("C.jpg"))
            let first = try listing(worker)
            XCTAssertEqual(first.photos.map(\.name), ["A.jpg"])
            guard case .unchanged = try worker.execute(.list(path: [], known: first.revision)) else { return XCTFail() }
            for path in [[".."],["/"],["Link"],["a/b"]] {
                XCTAssertThrowsError(try worker.execute(.list(path: path, known: nil)))
            }
            let photo = try XCTUnwrap(first.photos.first)
            XCTAssertThrowsError(try worker.execute(.download(id: photo.id, name: "../Private.jpg", revision: "", offset: 0)))
            guard case .previews(let previews) = try worker.execute(.previews(ids: [photo.id], size: 384)) else { return XCTFail() }
            XCTAssertNotNil(previews[photo.id])
            try jpeg.write(to: folder.appendingPathComponent("A.jpg"), options: .atomic)
            let changed = try listing(worker)
            XCTAssertNotEqual(changed.photos.first?.id, photo.id)
            XCTAssertThrowsError(try worker.execute(.save(job: UUID(), ids: [photo.id], policy: .sidecar, patch: .init(rating: .set(4)), order: order)))
            XCTAssertThrowsError(try SlugWorker(root: folder, expected: "wrong", state: state))
        }
    }

    func testPreviewSizesAndBatchLimits() throws {
        try fixture { _, _, worker in
            XCTAssertEqual(ServerPreviewSize.allCases.map(\.rawValue), [384, 512, 1280, 2048])
            for size in [384, 512, 1280, 2048] {
                let count = size <= 512 ? 16 : 1
                let ids = (0..<count).map { String($0) }
                XCTAssertNoThrow(try worker.execute(.previews(ids: ids, size: size)))
                XCTAssertThrowsError(try worker.execute(.previews(ids: ids + ["extra"], size: size)))
            }
            for size in [383, 385, 513, 1279, 1281, 2049] {
                XCTAssertThrowsError(try worker.execute(.previews(ids: ["one"], size: size)))
            }
        }
    }

    func testBatchedReadsKeepStalePreviewsAndBrokenSidecarsIsolated() throws {
        try fixture { folder, _, worker in
            for index in 0..<32 {
                let image = folder.appendingPathComponent("Frame-\(index).jpg")
                try jpeg.write(to: image)
                let sidecar = image.appendingPathExtension("xmp")
                let data = index == 9 ? Data("broken".utf8) : Data("""
                    <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
                    <rdf:Description rdf:about="" xmlns:photoshop="http://ns.adobe.com/photoshop/1.0/" photoshop:Credit="\(index)"/>
                    </rdf:RDF>
                    """.utf8)
                try data.write(to: sidecar)
            }
            let rows = try listing(worker).photos
            let ids = rows.map(\.id)
            guard case .fields(let fields) = try worker.execute(.fields(ids: ids, order: order)) else { return XCTFail() }
            XCTAssertEqual(fields.count, 32)
            for row in rows {
                let field = try XCTUnwrap(fields[row.id])
                if row.name == "Frame-9.jpg" { XCTAssertNotNil(field.problem) }
                else {
                    XCTAssertNil(field.problem)
                    XCTAssertEqual(row.name, "Frame-\(field.values.credit ?? "missing").jpg")
                }
            }
            let tiles = Array(rows.prefix(12))
            try jpeg.write(to: folder.appendingPathComponent(tiles[1].name), options: .atomic)
            var revisions = Dictionary(uniqueKeysWithValues: tiles.map { ($0.id, $0.revision) })
            revisions[tiles[2].id] = "superseded"
            guard case .previews(let result) = try worker.execute(
                .previews(ids: tiles.map(\.id), size: 512, revisions: revisions)
            ) else { return XCTFail() }
            XCTAssertEqual(Set(result.keys), Set(tiles.map(\.id)).subtracting([tiles[1].id, tiles[2].id]))
            XCTAssertThrowsError(try worker.execute(.fields(ids: ids + ["extra"], order: order)))
        }
    }

    /// A TIFF directory with an XMP slot, outside the Sony writer's qualified layouts.
    private func cameraHeader(_ packet: Data) -> Data {
        // IFD0 follows the image data rather than immediately following the header.
        var bytes = Data([0x49, 0x49, 42, 0, 0, 0, 1, 0])
        bytes.append(Data(count: 65_536 - bytes.count))
        bytes.append(contentsOf: [1, 0, 0xbc, 2, 1, 0])
        withUnsafeBytes(of: UInt32(packet.count).littleEndian) { bytes.append(contentsOf: $0) }
        bytes.append(contentsOf: [18, 0, 1, 0, 0, 0, 0, 0])
        bytes.append(packet)
        return bytes
    }

    private func jpegWithXMP(_ packet: Data) -> Data {
        let payload = Data("http://ns.adobe.com/xap/1.0/\0".utf8) + packet
        let length = UInt16(payload.count + 2)
        let header: [UInt8] = [0xFF, 0xE1, UInt8(length >> 8), UInt8(truncatingIfNeeded: length)]
        return Data(jpeg.prefix(2)) + Data(header) + payload + jpeg.dropFirst(2)
    }

    func testLegacyJPEGReviewReadsOneSubjectAcrossDescriptions() throws {
        let uuid = "uuid:8a412e0d-8812-4f58-b232-23048d4cd4b1"
        func packet(about: String, secondSubject: String, secondRating: String = "") -> Data {
            Data("""
                <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"
                         xmlns:x="http://ns.adobe.com/xap/1.0/" xmlns:p="http://ns.adobe.com/photoshop/1.0/"
                         xmlns:dc="http://purl.org/dc/elements/1.1/">
                  <rdf:Description \(about)="\(uuid)" x:Rating="4"/>
                  <rdf:Description \(about)="\(secondSubject)" p:Credit="Photo desk" \(secondRating)>
                    <dc:description><rdf:Alt><rdf:li xml:lang="x-default">Portfolio caption</rdf:li></rdf:Alt></dc:description>
                    <dc:creator><rdf:Seq><rdf:li>First</rdf:li><rdf:li>Second</rdf:li></rdf:Seq></dc:creator>
                  </rdf:Description>
                </rdf:RDF>
                """.utf8)
        }
        try fixture { folder, _, worker in
            let inputs = [
                "Legacy.jpg": jpegWithXMP(packet(about: "about", secondSubject: uuid)),
                "Qualified.jpg": jpegWithXMP(packet(about: "rdf:about", secondSubject: uuid)),
                "Ambiguous.jpg": jpegWithXMP(packet(about: "rdf:about", secondSubject: "urn:\(uuid)")),
                "CompetingRating.jpg": jpegWithXMP(packet(about: "rdf:about", secondSubject: uuid, secondRating: "x:Rating='2'")),
                "Ordinary.jpg": jpegWithXMP(seed),
            ]
            for (name, data) in inputs { try data.write(to: folder.appendingPathComponent(name)) }
            let photos = try listing(worker).photos
            let ids = photos.map(\.id)
            guard case .previews(let images) = try worker.execute(.previews(ids: ids, size: 384)),
                  case .fields(let fields) = try worker.execute(.fields(ids: ids, order: order)),
                  case .fields(let marks) = try worker.execute(.marks(ids: ids, order: order)) else {
                return XCTFail("Expected previews and metadata from the same session")
            }
            XCTAssertEqual(Set(images.keys), Set(ids))
            for name in ["Legacy.jpg", "Qualified.jpg"] {
                let id = try XCTUnwrap(photos.first { $0.name == name }?.id)
                XCTAssertNil(fields[id]?.problem)
                XCTAssertEqual(fields[id]?.values.caption, "Portfolio caption")
                XCTAssertEqual(fields[id]?.values.credit, "Photo desk")
                XCTAssertEqual(fields[id]?.creators, ["First", "Second"])
                XCTAssertEqual(marks[id]?.values.rating, 4)
                let original = try XCTUnwrap(inputs[name])
                XCTAssertThrowsError(try MetadataRenderer.parse(original, fileExtension: "jpg", kind: .jpeg,
                    readerVersion: .current, checksManifestReferences: true))
                XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent(name)), original)
            }
            let ambiguous = try XCTUnwrap(photos.first { $0.name == "Ambiguous.jpg" }?.id)
            XCTAssertNotNil(fields[ambiguous]?.problem)
            XCTAssertNil(fields[ambiguous]?.values.credit)
            XCTAssertTrue(marks[ambiguous]?.unreadable?.contains(.rating) == true)
            let competingRating = try XCTUnwrap(photos.first { $0.name == "CompetingRating.jpg" }?.id)
            XCTAssertNotNil(fields[competingRating]?.problem)
            XCTAssertEqual(fields[competingRating]?.values.credit, "Photo desk")
            XCTAssertNil(marks[competingRating]?.values.rating)
            XCTAssertTrue(marks[competingRating]?.unreadable?.contains(.rating) == true)
            let ordinary = try XCTUnwrap(photos.first { $0.name == "Ordinary.jpg" }?.id)
            XCTAssertEqual(fields[ordinary]?.values.credit, "Untouched")
        }
    }

    func testJPEGReviewKeepsXMPWhenLegacyIPTCFails() throws {
        let xmp = Data("""
            <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"
                     xmlns:x="http://ns.adobe.com/xap/1.0/" xmlns:p="http://ns.adobe.com/photoshop/1.0/">
              <rdf:Description rdf:about="" x:Rating="4" p:Credit="XMP credit"/>
            </rdf:RDF>
            """.utf8)
        let date = Data([0x1C, 2, 55, 0, 8]) + Data("20010203".utf8)
        let credit = Data([0x1C, 2, 110, 0, 11]) + Data("Legacy desk".utf8)
        let records = date + credit

        func resource(_ id: UInt16, _ bytes: Data) -> Data {
            var length = UInt32(bytes.count).bigEndian
            let size = withUnsafeBytes(of: &length) { Data($0) }
            let signature = Data("8BIM".utf8) + Data([UInt8(id >> 8), UInt8(truncatingIfNeeded: id), 0, 0])
            return signature + size + bytes + Data(repeating: 0, count: bytes.count % 2)
        }

        func image(_ resources: Data) -> Data {
            let payload = Data(JPEGIPTC.photoshopIdentifier) + resources
            let length = UInt16(payload.count + 2)
            let marker = Data([0xFF, 0xED, UInt8(length >> 8), UInt8(truncatingIfNeeded: length)])
            let standard = jpegWithXMP(xmp)
            return Data(standard.prefix(2)) + marker + payload + standard.dropFirst(2)
        }

        let padded = resource(0x0404, records + Data([0]))
        let good = image(padded)
        let damaged = [
            "Nonzero.jpg": image(resource(0x0404, records + Data([1]))),
            "TooMuchPadding.jpg": image(resource(0x0404, records + Data([0, 0, 0]))),
            "Truncated.jpg": image(resource(0x0404, records + Data([0x1C, 2, 105, 0, 3, 0]))),
            "BrokenResource.jpg": image(padded + Data([1, 2, 3])),
        ]
        let competing = image(padded + resource(0x0424, seed) + Data([1, 2, 3]))
        try fixture { folder, _, worker in
            let inputs = damaged.merging(["Padded.jpg": good, "Competing.jpg": competing]) { _, other in other }
            for (name, bytes) in inputs { try bytes.write(to: folder.appendingPathComponent(name)) }
            let photos = try listing(worker).photos
            let ids = photos.map(\.id)
            guard case .previews(let images) = try worker.execute(.previews(ids: ids, size: 384)),
                  case .fields(let fields) = try worker.execute(.fields(ids: ids, order: order)),
                  case .fields(let marks) = try worker.execute(.marks(ids: ids, order: order)),
                  case .ok = try worker.execute(.ping) else {
                return XCTFail("Expected previews and metadata from one healthy session")
            }
            XCTAssertEqual(Set(images.keys), Set(ids))
            for photo in photos {
                let values = try XCTUnwrap(fields[photo.id])
                let readMarks = try XCTUnwrap(marks[photo.id])
                if photo.name == "Competing.jpg" {
                    XCTAssertNotNil(values.problem)
                    XCTAssertNil(values.values.credit)
                    XCTAssertTrue(readMarks.unreadable?.contains(.rating) == true)
                } else {
                    XCTAssertEqual(values.values.credit, "XMP credit")
                    XCTAssertEqual(readMarks.values.rating, 4)
                    XCTAssertFalse(readMarks.unreadable?.contains(.rating) == true)
                    if photo.name == "Padded.jpg" {
                        XCTAssertNil(values.problem)
                        XCTAssertEqual(values.values.iptc[.dateCreated], .text("2001-02-03"))
                    } else {
                        XCTAssertEqual(values.problem, "Could not read legacy IPTC in \(photo.name).")
                        XCTAssertNil(values.values.iptc[.dateCreated])
                    }
                }
                XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent(photo.name)), inputs[photo.name])
            }
            let paddedPhoto = try FileHandle(forReadingFrom: folder.appendingPathComponent("Padded.jpg"))
            defer { try? paddedPhoto.close() }
            let input = HeaderInput(file: paddedPhoto, length: UInt64(good.count))
            XCTAssertThrowsError(try JPEGXMPLayout.readHeaderMetadata(
                input, includesAllLegacyFields: true, preservesSupplementalCategoryPositions: true,
                requiresUnambiguousMetadata: true
            ))
        }
    }

    func testSharedXMPNamespacesInTIFFRAWAndSidecarReview() throws {
        let packet = Data("""
            <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"
                     xmlns:desk="http://ns.adobe.com/photoshop/1.0/" xmlns:x="http://ns.adobe.com/xap/1.0/"
                     xmlns:dc="http://purl.org/dc/elements/1.1/">
              <rdf:Description rdf:about="" xmlns="http://ns.adobe.com/photoshop/1.0/"
                               Credit="Unqualified credit" desk:Credit="Archive desk" Rating="1" x:Rating="4">
                <dc:description><rdf:Alt><rdf:li xml:lang="x-default">Known caption</rdf:li></rdf:Alt></dc:description>
              </rdf:Description>
            </rdf:RDF>
            """.utf8)
        try fixture { folder, _, worker in
            let inputs = ["Frame.tif": cameraHeader(packet), "Camera.ARW": cameraHeader(packet),
                          "Sidecar.jpg": jpeg, "Sidecar.jpg.xmp": packet]
            for (name, data) in inputs { try data.write(to: folder.appendingPathComponent(name)) }
            let photos = try listing(worker).photos
            XCTAssertEqual(Set(photos.map(\.name)), Set(["Frame.tif", "Camera.ARW", "Sidecar.jpg"]))
            let ids = photos.map(\.id)
            guard case .fields(let fields) = try worker.execute(.fields(ids: ids, order: order)),
                  case .fields(let marks) = try worker.execute(.marks(ids: ids, order: order)) else {
                return XCTFail("Expected readable XMP from each format")
            }
            for photo in photos {
                XCTAssertNil(fields[photo.id]?.problem, photo.name)
                XCTAssertEqual(fields[photo.id]?.values.credit, "Archive desk", photo.name)
                XCTAssertEqual(fields[photo.id]?.values.caption, "Known caption", photo.name)
                XCTAssertEqual(marks[photo.id]?.values.rating, 4, photo.name)
            }
            for (name, data) in inputs { XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent(name)), data) }
        }
    }

    func testCropUsesTheImageSubjectAcrossXMPSpellings() throws {
        func crop(_ attributes: String, _ children: String = "") throws -> Bool? {
            try XMPPacket(Data("""
                <x:xmpmeta xmlns:x="adobe:ns:meta/">
                <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"
                         xmlns:a="http://ns.adobe.com/camera-raw-settings/1.0/">
                  <rdf:Description rdf:about="" \(attributes)>\(children)</rdf:Description>
                  <rdf:Description rdf:about="another" a:HasCrop="False"/>
                </rdf:RDF></x:xmpmeta>
                """.utf8)).cropState()
        }
        let bounds = #"a:CropLeft=".1" a:CropTop=".125" a:CropRight=".9" a:CropBottom=".875""#
        XCTAssertEqual(try crop("a:HasCrop='True' " + bounds), true)
        XCTAssertEqual(try crop("", """
            <a:HasCrop>1</a:HasCrop><a:CropLeft>.1</a:CropLeft><a:CropRight>.9</a:CropRight>
            <a:CropTop>.125</a:CropTop><a:CropBottom>.875</a:CropBottom>
            """), true)
        XCTAssertEqual(try crop("a:HasCrop='0'"), false)
        XCTAssertNil(try crop(""))
        XCTAssertThrowsError(try crop("a:HasCrop='true'"))
        XCTAssertThrowsError(try crop("a:HasCrop='true' " + bounds, "<a:CropTop>2</a:CropTop>"))
        XCTAssertThrowsError(try crop("a:HasCrop='true' " + bounds.replacingOccurrences(of: ".125", with: "NaN")))
    }

    func testDJISubjectIsOnlyReadableInsideAnUnambiguousCameraDNG() throws {
        func packet(make: String = "DJI", extra: String = "") -> Data {
            Data("""
                <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
                <rdf:Description rdf:about="DJI Meta Data" xmlns:t="http://ns.adobe.com/tiff/1.0/"
                    xmlns:d="http://www.dji.com/drone-dji/1.0/" t:Make="\(make)" d:Version="1.6"
                    xmlns:x="http://ns.adobe.com/xap/1.0/" x:Rating="3"/>
                \(extra)</rdf:RDF>
                """.utf8)
        }
        XCTAssertThrowsError(try XMPPacket(packet()))
        XCTAssertThrowsError(try XMPPacket(packet(make: "Unknown"), readingDNG: true))
        XCTAssertThrowsError(try XMPPacket(packet(extra: "<rdf:Description rdf:about=''/>"), readingDNG: true))
        try fixture { folder, _, worker in
            let raw = folder.appendingPathComponent("Flight.DNG")
            let original = cameraHeader(packet())
            try original.write(to: raw)
            let id = try XCTUnwrap(listing(worker).photos.first?.id)
            guard case .fields(let fields) = try worker.execute(.fields(ids: [id], order: order)) else { return XCTFail() }
            XCTAssertNil(fields[id]?.problem)
            XCTAssertEqual(fields[id]?.values.rating, 3)
            let edit = try result(worker, .save(job: UUID(), ids: [id], policy: .sidecar,
                                                patch: .init(caption: .set("Cliffs")), order: order))
            XCTAssertEqual(edit.saved, ["Flight.xmp"], "\(edit.failures)")
            XCTAssertEqual(try Data(contentsOf: raw), original)
            let revised = try XCTUnwrap(edit.photos[id]?.id)
            guard case .fields(let after) = try worker.execute(.fields(ids: [revised], order: order)) else { return XCTFail() }
            XCTAssertEqual(after[revised]?.values.caption, "Cliffs")
            XCTAssertEqual(after[revised]?.values.rating, 3)
        }
    }

    func testBulkMarksKeepReadOrderWithoutSendingCaptions() throws {
        try fixture { folder, _, worker in
            try jpeg.write(to: folder.appendingPathComponent("A.jpg"))
            try seed.write(to: folder.appendingPathComponent("A.jpg.xmp"))
            let id = try XCTUnwrap(listing(worker).photos.first?.id)
            let edit = try result(worker, .save(job: UUID(), ids: [id], policy: .sidecar,
                patch: .init(rating: .set(4), caption: .set("Private text")), order: order))
            let revised = try XCTUnwrap(edit.photos[id]?.id)
            guard case .fields(let marks) = try worker.execute(.marks(ids: [revised], order: order)),
                  case .fields(let full) = try worker.execute(.fields(ids: [revised], order: order)) else { return XCTFail() }
            XCTAssertEqual(marks[revised]?.values.rating, 4)
            XCTAssertNil(marks[revised]?.values.caption)
            XCTAssertEqual(full[revised]?.values.caption, "Private text")
            XCTAssertThrowsError(try worker.execute(.marks(ids: Array(repeating: id, count: SlugWire.markBatch + 1), order: order)))
        }
    }

    func testARWReadAndTagDoNotRequireAnEmbeddingProfile() throws {
        try fixture { folder, _, worker in
            let original = cameraHeader(seed)
            XCTAssertThrowsError(try SonyARWXMPLayout(original))
            let raw = folder.appendingPathComponent("Frame.arw")
            let sidecar = folder.appendingPathComponent("Frame.xmp")
            try original.write(to: raw)
            try jpeg.write(to: folder.appendingPathComponent("Frame.jpg"))
            let id = try XCTUnwrap(listing(worker).photos.first?.id)
            guard case .fields(let fields) = try worker.execute(.fields(ids: [id], order: order)) else { return XCTFail() }
            XCTAssertNil(fields[id]?.problem)
            XCTAssertEqual(fields[id]?.values.credit, "Untouched")
            let tag = XMPPatch(iptc: [.photoMechanicTag: .set(.text("True"))])
            let edit = try result(worker, .save(job: UUID(), ids: [id], policy: .sidecar, patch: tag, order: order))
            XCTAssertEqual(edit.saved, ["Frame.xmp"], "\(edit.failures)")
            let updated = try XCTUnwrap(edit.photos[id]?.id)
            guard case .fields(let after) = try worker.execute(.fields(ids: [updated], order: order)) else { return XCTFail() }
            XCTAssertNil(after[updated]?.problem)
            XCTAssertEqual(after[updated]?.tagged, true)
            XCTAssertEqual(after[updated]?.values.credit, "Untouched")
            let saved = try Data(contentsOf: sidecar)
            let rejected = try result(worker, .save(job: UUID(), ids: [updated], policy: .sidecarAndRAW,
                                                    patch: .init(rating: .set(4)), order: order))
            XCTAssertEqual(rejected.failures.count, 1)
            XCTAssertTrue(rejected.saved.isEmpty)
            XCTAssertEqual(try Data(contentsOf: raw), original)
            XCTAssertEqual(try Data(contentsOf: sidecar), saved)
        }
    }

    func testDevelopedOnlyTagWithExistingSidecarRespectsAllReadOrders() throws {
        for priority in MetadataReadOrder.allCases {
            try fixture { folder, _, worker in
                let raw = folder.appendingPathComponent("Frame.arw")
                let original = cameraHeader(seed)
                let xmp = folder.appendingPathComponent("Frame.xmp")
                let sidecar = Data("""
                    <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
                    <rdf:Description rdf:about="" xmlns:pm="http://ns.camerabits.com/photomechanic/1.0/" pm:Tagged="False"/>
                    </rdf:RDF>
                    """.utf8)
                try original.write(to: raw)
                try sidecar.write(to: xmp)
                try jpeg.write(to: folder.appendingPathComponent("Frame.jpg"))
                let id = try XCTUnwrap(listing(worker).photos.first?.id)
                let patch = XMPPatch(iptc: [.photoMechanicTag: .set(.text("True"))])
                let edit = try result(worker, .save(job: UUID(), ids: [id], policy: .jpeg, patch: patch, order: priority.wire))
                XCTAssertEqual(edit.saved, ["Frame.jpg"], "\(edit.failures)")
                let current = try XCTUnwrap(listing(worker).photos.first?.id)
                for read in [priority, .default, .jpegSidecarRAW] {
                    guard case .fields(let values) = try worker.execute(.fields(ids: [current], order: read.wire)) else { return XCTFail() }
                    XCTAssertEqual(values[current]?.tagged, read.sources.first { $0 != .raw } == .developedImage)
                }
                XCTAssertEqual(try Data(contentsOf: raw), original)
                XCTAssertEqual(try Data(contentsOf: xmp), sidecar)
            }
        }
    }

    func testARWEmptySlotAndBrokenPacketAreDifferent() throws {
        try fixture { folder, _, worker in
            for (name, packet) in [("Empty", Data(count: 4096)), ("Bad", Data("not XML".utf8))] {
                try cameraHeader(packet).write(to: folder.appendingPathComponent(name + ".arw"))
                try seed.write(to: folder.appendingPathComponent(name + ".xmp"))
            }
            let rows = try listing(worker).photos
            XCTAssertEqual(rows.count, 2)
            guard case .fields(let fields) = try worker.execute(.fields(ids: rows.map(\.id), order: order)) else { return XCTFail() }
            for row in rows {
                let field = try XCTUnwrap(fields[row.id])
                XCTAssertEqual(field.values.credit, "Untouched")
                XCTAssertEqual(field.problem != nil, row.name == "Bad.arw")
            }
        }
    }

    func testReceiptAndUndo() throws {
        try fixture { root, state, worker in
            try jpeg.write(to: root.appendingPathComponent("A.jpg"))
            let second = try SlugWorker(root: root, expected: Directory.identifier(root), state: state)
            guard case .hello(let hello) = try second.execute(.hello(version: SlugWire.version)) else { return XCTFail() }
            XCTAssertFalse(hello.writable)
            let id = try XCTUnwrap(listing(worker).photos.first?.id)
            let job = UUID()
            let command = RemoteCommand.save(job: job, ids: [id], policy: .sidecar, patch: .init(rating: .set(4)), order: order)
            _ = try listing(second)
            XCTAssertThrowsError(try second.execute(command))
            _ = try worker.execute(command) // Drop the acknowledgement.
            let accepted = try result(second, .outcome(job: job))
            XCTAssertEqual(accepted.saved, ["A.jpg.xmp"])
            XCTAssertEqual(try result(worker, command).photos, accepted.photos)
            let id2 = try XCTUnwrap(accepted.photos[id]?.id)
            let next = try result(worker, .save(job: UUID(), ids: [id2], policy: .sidecar, patch: .init(rating: .set(5)), order: order))
            let latest = try XCTUnwrap(next.photos[id2]?.id)
            guard case .fields(let values) = try worker.execute(.fields(ids: [latest], order: order)) else { return XCTFail() }
            XCTAssertEqual(values[latest]?.values.rating, 5)
            let reversal = try result(worker, .undo(job: UUID(), previous: next.job))
            XCTAssertTrue(reversal.failures.isEmpty)
            let removed = try result(worker, .undo(job: UUID(), previous: accepted.job))
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("A.jpg.xmp").path))
            let redone = try result(worker, .undo(job: UUID(), previous: removed.job))
            XCTAssertEqual(redone.saved, ["A.jpg.xmp"])
        }
    }

    func testFailedStageAndUnsupportedWritesLeavePhotoUntouched() throws {
        try fixture { folder, _, worker in
            let jpg = folder.appendingPathComponent("A.jpg")
            try jpeg.write(to: jpg)
            let directory = try Directory(root: folder, expected: Directory.identifier(folder), path: [])
            let item = try XCTUnwrap(directory.info("A.jpg"))
            XCTAssertThrowsError(try directory.publish("A.jpg", replacing: item, with: Data([1]),
                                                       syncBeforeExchange: { try $0?.synchronize() }) { _ in
                throw POSIXError(.ENOSPC)
            })
            XCTAssertEqual(try Data(contentsOf: jpg), jpeg)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["A.jpg"])
            let id = try XCTUnwrap(listing(worker).photos.first?.id)
            let failed = try result(worker, .save(job: UUID(), ids: [id], policy: .raw,
                                                  patch: .init(rating: .set(5)), order: order))
            XCTAssertEqual(failed.failures.count, 1)
            XCTAssertTrue(failed.saved.isEmpty)
            XCTAssertEqual(try Data(contentsOf: jpg), jpeg)
        }
    }

    func testStaleCaptionCannotReplaceNewFile() throws {
        try fixture { folder, _, worker in
            let jpg = folder.appendingPathComponent("A.jpg")
            try jpeg.write(to: jpg)
            let photo = try XCTUnwrap(listing(worker).photos.first)
            try jpeg.write(to: jpg, options: .atomic)
            let result = try result(worker, .save(job: UUID(), ids: [photo.id], policy: .sidecar,
                                                  patch: .init(caption: .set("old")), order: order))
            XCTAssertTrue(result.saved.isEmpty)
            XCTAssertEqual(result.failures.count, 1)
            XCTAssertNil(result.photos[photo.id], "A refusal must not bind a draft to the replacement.")
            XCTAssertEqual(result.targets?[photo.id]?.state, .failed)
            XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("A.jpg.xmp").path))
        }
    }

    func testCameraModes() throws {
        let env = ProcessInfo.processInfo.environment
        for key in ["SONY_ARW","DNG","CANON_RAW_EOS_R","NIKON_NEF"] {
            guard let path = env["FRAME_REVIEW_TEST_" + key] else { throw XCTSkip("Requires camera fixtures") }
            let raw = URL(fileURLWithPath: path)
            for policy in MetadataWritePolicy.allCases {
                try fixture { folder, _, worker in
                    let source = folder.appendingPathComponent("Frame." + raw.pathExtension)
                    let jpg = folder.appendingPathComponent("Frame.jpg")
                    let xmp = folder.appendingPathComponent("Frame.xmp")
                    try FileManager.default.copyItem(at: raw, to: source)
                    try jpeg.write(to: jpg)
                    try seed.write(to: xmp)
                    let listing = try listing(worker)
                    XCTAssertEqual(listing.photos.count, 1)
                    let photo = try XCTUnwrap(listing.photos.first)
                    if policy == .sidecar {
                        guard case .camera(let primary) = try worker.execute(.camera(ids: [photo.id], preferJPEG: false)),
                              case .camera(let pair) = try worker.execute(.camera(ids: [photo.id], preferJPEG: true))
                        else { return XCTFail() }
                        let facts = try XCTUnwrap(primary[photo.id], key)
                        XCTAssertNotNil(facts.clock, key)
                        XCTAssertNotNil(facts.make, key)
                        XCTAssertNotNil(facts.model, key)
                        XCTAssertNotNil(facts.exposureTime, key)
                        XCTAssertNotNil(facts.aperture, key)
                        XCTAssertNotNil(facts.iso, key)
                        XCTAssertGreaterThan(facts.width ?? 0, 1000, key)
                        XCTAssertGreaterThan(facts.height ?? 0, 1000, key)
                        XCTAssertEqual(pair[photo.id]?.width, 64)
                        XCTAssertEqual(pair[photo.id]?.height, 48)
                        XCTAssertNil(pair[photo.id]?.clock)
                    }
                    let command = RemoteCommand.save(job: UUID(), ids: [photo.id], policy: policy,
                        patch: .init(caption: .set("Café by the sea"), headline: .set("Projection check")), order: order)
                    let outcome = try result(worker, command)
                    let expected = [policy.writesSidecar ? xmp : nil, policy.embedsRAW ? source : nil,
                                    policy.embedsDevelopedImage ? jpg : nil].compactMap { $0?.lastPathComponent }
                    XCTAssertEqual(Set(outcome.saved), Set(expected), "\(key) \(policy) \(outcome.failures)")
                    guard !outcome.saved.isEmpty else { return }
                    let after = try XCTUnwrap(outcome.photos[photo.id])
                    for f in after.files where f.kind.isImage {
                        XCTAssertEqual(f.modified, photo.files.first(where: { $0.name == f.name })?.modified)
                    }
                    for priority in MetadataReadOrder.allCases {
                        guard case .fields(let fields) = try worker.execute(.fields(ids: [after.id], order: priority.wire))
                        else { return XCTFail() }
                        XCTAssertEqual(fields[after.id]?.values.caption, "Café by the sea", priority.rawValue)
                        XCTAssertEqual(fields[after.id]?.values.headline, "Projection check", priority.rawValue)
                        XCTAssertEqual(fields[after.id]?.values.credit, "Untouched", priority.rawValue)
                    }
                    if policy.embedsDevelopedImage {
                        let text = Data("Café by the sea".utf8)
                        let iim = Data([0x1c, 2, 120, 0, UInt8(text.count)]) + text
                        XCTAssertNotNil(try Data(contentsOf: jpg).range(of: iim), "JPEG IPTC caption")
                    }
                    let undo = try result(worker, .undo(job: UUID(), previous: outcome.job))
                    XCTAssertTrue(undo.failures.isEmpty)
                    XCTAssertEqual(try digest(Data(contentsOf: source)), try digest(Data(contentsOf: raw)))
                    XCTAssertEqual(try Data(contentsOf: jpg), jpeg)
                    XCTAssertEqual(try Data(contentsOf: xmp), seed)
                }
            }
        }
    }
}
