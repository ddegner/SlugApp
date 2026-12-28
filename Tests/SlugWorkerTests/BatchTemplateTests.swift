import Foundation
import FrameReviewMetadata
import SlugWire
import XCTest
@testable import SlugWorker

extension SlugWorkerTests {
    func testBatchTemplateChecksAllTargetsAndRevalidatesBeforeWriting() throws {
        try fixture { folder, _, worker in
            let first = folder.appendingPathComponent("A.jpg")
            let second = folder.appendingPathComponent("B.jpg")
            try jpeg.write(to: first)
            try jpeg.write(to: second)
            let rows = try listing(worker).photos.sorted { $0.name < $1.name }
            func command() throws -> RemoteCommand {
                let plan = try RemoteBatchTemplate(policy: .sidecar, order: order, prepared:
                    rows.map { (.init($0), XMPPatch(caption: .set("Desk"))) })
                return .beginTemplate(job: UUID(), template: plan)
            }
            guard case .templateProgress(let checkpoint) = try worker.execute(command()) else { return XCTFail() }
            XCTAssertEqual(checkpoint.checked, 2)
            XCTAssertEqual(checkpoint.verified, 0)
            XCTAssertThrowsError(try listing(worker))
            try jpeg.write(to: first, options: .atomic)
            let refused = try result(worker, .continueTemplate(progress: checkpoint, stop: false))
            XCTAssertEqual(refused.targets?[rows[0].id]?.state, .failed)
            XCTAssertTrue(refused.saved.isEmpty)
            let current = try listing(worker).photos.sorted { $0.name < $1.name }
            try jpeg.write(to: second, options: .atomic)
            let template = try RemoteBatchTemplate(policy: .sidecar, order: order, prepared:
                current.map { (.init($0), XMPPatch(caption: .set("Desk"))) })
            let failed = try result(worker, .beginTemplate(job: UUID(), template: template))
            XCTAssertEqual(failed.targets?[current[0].id]?.state, .unattempted)
            XCTAssertEqual(failed.targets?[current[1].id]?.state, .failed)
            XCTAssertTrue(failed.saved.isEmpty)
            XCTAssertFalse(FileManager.default.fileExists(atPath: first.appendingPathExtension("xmp").path))
        }
    }

    func testBatchTemplateCanStopOrLoseAReplyAndUndoOnlyVerifiedPhotos() throws {
        for explicitStop in [true, false] {
            try fixture { folder, _, worker in
                for name in ["A.jpg", "B.jpg"] { try jpeg.write(to: folder.appendingPathComponent(name)) }
                let rows = try listing(worker).photos.sorted { $0.name < $1.name }
                let template = try RemoteBatchTemplate(policy: .sidecar, order: order, prepared:
                    rows.map { (.init($0), XMPPatch(caption: .set("Desk"), captionPlacement: .append)) })
                let job = UUID()
                let begin = RemoteCommand.beginTemplate(job: job, template: template)
                let decoded = try JSONDecoder().decode(RemoteCommand.self, from: JSONEncoder().encode(begin))
                guard case .templateProgress(let checked) = try worker.execute(decoded),
                      case .templateProgress(let first) = try worker.execute(.continueTemplate(progress: checked, stop: false))
                else { return XCTFail() }
                XCTAssertEqual(first.verified, 1)
                XCTAssertThrowsError(try worker.execute(.continueTemplate(progress: checked, stop: false)))
                let final = try result(worker, explicitStop ? .continueTemplate(progress: first, stop: true) : .outcome(job: job))
                XCTAssertTrue(final.complete && final.stopped == true)
                XCTAssertEqual(final.saved, ["A.jpg.xmp"])
                XCTAssertEqual(final.targets?[rows[0].id]?.state, .saved)
                XCTAssertEqual(final.targets?[rows[1].id]?.state, .unattempted)
                XCTAssertThrowsError(try worker.execute(.continueTemplate(progress: first, stop: false)))
                XCTAssertEqual(try result(worker, begin).saved, final.saved)
                XCTAssertEqual(try result(worker, .undo(job: UUID(), previous: job)).saved, final.saved)
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted(), ["A.jpg", "B.jpg"])
            }
        }
    }

    func testBatchTemplateCoordinatesAreOptInAndPlaceRemainsReadable() throws {
        try fixture { folder, _, worker in
            try jpeg.write(to: folder.appendingPathComponent("A.jpg"))
            try Data("""
                <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
                <rdf:Description rdf:about="" xmlns:exif="http://ns.adobe.com/exif/1.0/"
                   xmlns:photoshop="http://ns.adobe.com/photoshop/1.0/" photoshop:City="Madrid"
                   exif:GPSLatitude="40,24N" exif:GPSLongitude="3,42W"/>
                </rdf:RDF>
                """.utf8).write(to: folder.appendingPathComponent("A.jpg.xmp"))
            let first = try XCTUnwrap(listing(worker).photos.first)
            for gps in [true, false] {
                let request = RemoteCommand.templateFacts(targets: [.init(first)], order: order, captureDate: false,
                                                           place: true, gps: gps)
                guard case .templateFacts(let reply) = try worker.execute(request) else { return XCTFail() }
                let report = try XCTUnwrap(reply[first.id]?.place)
                XCTAssertEqual(report.savedPlaceValue(for: .city), "Madrid")
                XCTAssertEqual(report.coordinate, gps ? GPSCoordinate(latitude: 40.4, longitude: -3.7) : nil)
                XCTAssertEqual(report.availability, gps ? .sidecarOnly : .missing)
            }
        }
    }

    func testBatchTemplateResolvesAppendsOnceAndPreservesCoauthors() throws {
        try fixture { folder, _, worker in
            let jpg = folder.appendingPathComponent("A.jpg")
            let sidecar = folder.appendingPathComponent("A.jpg.xmp")
            try jpeg.write(to: jpg)
            let source = Data("""
                <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
                  <rdf:Description rdf:about="" xmlns:dc="http://purl.org/dc/elements/1.1/">
                    <dc:creator><rdf:Seq><rdf:li>Original</rdf:li><rdf:li>Coauthor</rdf:li></rdf:Seq></dc:creator>
                    <dc:description><rdf:Alt><rdf:li xml:lang="x-default">Before</rdf:li></rdf:Alt></dc:description>
                    <dc:subject><rdf:Bag><rdf:li>News</rdf:li></rdf:Bag></dc:subject>
                  </rdf:Description>
                </rdf:RDF>
                """.utf8)
            try source.write(to: sidecar)
            let original = try XCTUnwrap(listing(worker).photos.first)
            let patch = XMPPatch(caption: .set(" after"), captionPlacement: .append, keywords: .append(["Desk"]),
                                 creator: .set("New"))
            let template = try RemoteBatchTemplate(policy: .sidecarAndJPEG, order: order, prepared: [(.init(original), patch)])
            let job = UUID()
            let check = try worker.execute(.beginTemplate(job: job, template: template))
            guard case .templateProgress(let progress) = check else { return XCTFail("\(check)") }
            let saved = try result(worker, .continueTemplate(progress: progress, stop: false))
            let updated = try XCTUnwrap(saved.photos[original.id], "\(saved.failures)")
            for priority in [order, [order[1], order[0], order[2]]] {
                guard case .fields(let values) = try worker.execute(.fields(ids: [updated.id], order: priority)) else {
                    return XCTFail()
                }
                XCTAssertEqual(values[updated.id]?.values.caption, "Before after")
                XCTAssertEqual(values[updated.id]?.values.keywords, ["News", "Desk"])
                XCTAssertEqual(values[updated.id]?.creators, ["New", "Coauthor"])
            }
            XCTAssertEqual(try result(worker, .undo(job: UUID(), previous: job)).saved.count, 2)
            XCTAssertEqual(try Data(contentsOf: jpg), jpeg)
            XCTAssertEqual(try Data(contentsOf: sidecar), source)
        }
    }
}
