import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import FrameReviewCore
@testable import FrameReviewMetadata

@MainActor
final class JPEGXMPStoreTests: XCTestCase {
    func testEmbedsAndClearsMetadataWithoutChangingOtherJPEGBytes() async throws {
        try await withJPEG(progressive: true) { image in
            let store = XMPStore()
            let original = try Data(contentsOf: image.url)
            let originalAttributes = try FileManager.default.attributesOfItem(atPath: image.url.path)
            let originalCreationDate = try XCTUnwrap(originalAttributes[.creationDate] as? Date)
            let originalModificationDate = try XCTUnwrap(originalAttributes[.modificationDate] as? Date)
            let before = try await store.readJPEG(image)
            XCTAssertNil(before.metadata.label)
            XCTAssertFalse(before.hasExplicitLabel)
            XCTAssertTrue(before.version.exists)
            let legacy = try await store.readEmbedded(image.url)
            XCTAssertEqual(legacy.keywords, ["music"])
            let patch = XMPPatch(
                rating: .set(4), label: .set("Blue"), caption: .set("Rehearsal in Zürich & backstage"),
                headline: .set("Opening night"), keywords: .replace(["portrait", "concert"]),
                creator: .set("Photographer"), credit: .set("News desk"), copyright: .set("© 2026")
            )
            let saved = try await store.embedJPEG(patch, in: image, expected: before.version)
            XCTAssertTrue(saved.image.isCurrent())
            XCTAssertNotEqual(saved.image.revision, image.revision)
            XCTAssertEqual(saved.snapshot.metadata, XMPMetadata(
                rating: 4, label: "Blue", caption: "Rehearsal in Zürich & backstage", headline: "Opening night",
                keywords: ["portrait", "concert"], creator: "Photographer", credit: "News desk", copyright: "© 2026"
            ))
            let savedBytes = try Data(contentsOf: image.url)
            let originalWithoutLegacy = try splitLegacy(from: original).remainder
            let savedXMP = try splitXMP(from: savedBytes)
            XCTAssertEqual(try splitLegacy(from: savedXMP.remainder).remainder, originalWithoutLegacy)
            let charset = dataset(90, "\u{1b}%G", record: 1)
            let byline = dataset(80, "Photographer") + dataset(105, "Opening night") + dataset(110, "News desk")
            let otherFields = byline + dataset(116, "© 2026") + dataset(120, "Rehearsal in Zürich & backstage")
            let allFields = charset + dataset(25, "portrait") + dataset(25, "concert") + otherFields
            XCTAssertEqual(try splitLegacy(from: savedBytes).payload, Self.photoshopIdentifier + resource(0x0404, data: allFields))
            let readback = try await XMPStore().readJPEG(saved.image)
            XCTAssertEqual(readback, saved.snapshot)
            let renderedMetadata = try await store.readEmbedded(image.url)
            XCTAssertEqual(renderedMetadata, saved.snapshot.metadata)

            let cleared = try await store.embedJPEG(
                XMPPatch(label: .clear, keywords: .replace([])), in: saved.image, expected: readback.version
            )
            let persisted = try await XMPStore().readJPEG(cleared.image)
            XCTAssertEqual(persisted, cleared.snapshot)
            XCTAssertNil(persisted.metadata.label)
            XCTAssertTrue(persisted.hasExplicitLabel)
            XCTAssertTrue(persisted.metadata.keywords.isEmpty)
            XCTAssertTrue(persisted.hasExplicitKeywords)
            XCTAssertEqual(persisted.metadata.caption, saved.snapshot.metadata.caption)
            let clearedBytes = try Data(contentsOf: image.url)
            XCTAssertEqual(try splitLegacy(from: splitXMP(from: clearedBytes).remainder).remainder, originalWithoutLegacy)
            XCTAssertEqual(try splitLegacy(from: clearedBytes).payload,
                           Self.photoshopIdentifier + resource(0x0404, data: charset + otherFields))
            let renderedClear = try await store.readEmbeddedLabel(image.url)
            XCTAssertEqual(renderedClear, "")
            let persistedKeywords = try await store.readEmbedded(image.url).keywords
            XCTAssertTrue(persistedKeywords.isEmpty)

            let repeated = try await store.embedJPEG(
                XMPPatch(label: .clear), in: cleared.image, expected: persisted.version
            )
            XCTAssertEqual(repeated.image, cleared.image)
            XCTAssertEqual(repeated.snapshot, persisted)
            XCTAssertEqual(try Data(contentsOf: image.url), clearedBytes)
            let finalAttributes = try FileManager.default.attributesOfItem(atPath: image.url.path)
            XCTAssertEqual(finalAttributes[.posixPermissions] as? Int, 0o640)
            XCTAssertEqual(finalAttributes[.creationDate] as? Date, originalCreationDate)
            XCTAssertEqual(finalAttributes[.modificationDate] as? Date, originalModificationDate)
            try assertDirectoryContainsOnlyJPEG(image.url)
        }
    }

    func testCleanJPEGCreatesLegacyEditorialMetadataAlongsideXMP() async throws {
        try await withJPEG(includeLegacy: false) { image in
            let original = try Data(contentsOf: image.url)
            let store = XMPStore()
            let saved = try await store.embedJPEG(
                XMPPatch(caption: .set("Élodie visits a café in Montréal."), keywords: .replace(["Culture", "Montréal"]),
                         creator: .set("Alex Rivera"), credit: .set("Getty Images"), iptc: [
                            .source: .set(.text("Getty Images Europe")), .jobIdentifier: .set(.text("008001234")),
                            .dateCreated: .set(.text("2024-11-20T14:31:19-05:00")),
                            .instructions: .set(.text("Embargo until release.\nEditorial use only.")),
                            .personsShown: .set(.list(["Élodie Example"])),
                            .rightsUsageTerms: .set(.text("For the commissioned article."))
                         ]),
                in: image, expected: store.readJPEG(image).version
            )
            let legacy = try XCTUnwrap(JPEGXMPLayout.readHeaderMetadata(image.url, includesAllLegacyFields: true))
            XCTAssertEqual(legacy.legacy.caption, saved.snapshot.metadata.caption)
            XCTAssertEqual(legacy.legacy.keywords, saved.snapshot.metadata.keywords)
            XCTAssertEqual(legacy.legacy.creator, saved.snapshot.metadata.creator)
            XCTAssertEqual(legacy.legacy.credit, saved.snapshot.metadata.credit)
            for field in [IPTCField.source, .jobIdentifier, .dateCreated, .instructions] {
                XCTAssertEqual(legacy.legacy.iptc[field], saved.snapshot.metadata.iptc[field])
            }
            XCTAssertEqual(saved.snapshot.metadata.iptc[.jobIdentifier], .text("008001234"))
            XCTAssertEqual(saved.snapshot.metadata.iptc[.personsShown], .list(["Élodie Example"]))
            XCTAssertEqual(saved.snapshot.metadata.iptc[.rightsUsageTerms], .text("For the commissioned article."))
            XCTAssertNil(legacy.legacy.iptc[.personsShown])
            XCTAssertNil(legacy.legacy.iptc[.rightsUsageTerms])
            let written = try splitLegacy(from: splitXMP(from: Data(contentsOf: image.url)).remainder)
            XCTAssertEqual(written.remainder, original)
            XCTAssertNotNil(written.payload.range(of: dataset(90, "\u{1b}%G", record: 1)))
            XCTAssertNotNil(written.payload.range(of: dataset(0, "\u{0}\u{4}")))
        }
    }

    func testRatingPreservesIndependentIPTCAndOnlyEmbedSynchronizesSavedFields() async throws {
        let packet = Data("""
        <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
          <rdf:Description rdf:about="" xmlns:photoshop="http://ns.adobe.com/photoshop/1.0/"
            xmlns:dc="http://purl.org/dc/elements/1.1/" photoshop:Source="NYT-004821"
            photoshop:TransmissionReference="0000412" photoshop:DateCreated="2024-11-20T14:31:19-05:00"
            photoshop:Instructions="File for the picture desk." xmlns:xmp="http://ns.adobe.com/xap/1.0/" xmp:Label="Blue">
            <dc:description><rdf:Alt><rdf:li xml:lang="x-default">Current caption.</rdf:li></rdf:Alt></dc:description>
            <dc:creator><rdf:Seq><rdf:li>Alex Rivera</rdf:li><rdf:li>Morgan Chen</rdf:li></rdf:Seq></dc:creator>
          </rdf:Description>
        </rdf:RDF>
        """.utf8)
        let keep = dataset(200, "Unrelated data", record: 5)
        let stale = dataset(103, "9999999") + dataset(120, "Stale caption.") + keep
        let photoshopOnly = resource(0x0f01, data: Data([1, 0xf1, 3]))
        let placeholder = resource(0x0404, data: Data())
            + resource(0x0425, data: Data(Insecure.MD5.hash(data: Data())))
        let inputs: [Data?] = [nil, photoshopOnly, placeholder, resource(0x0404, data: stale)]
        for resources in inputs {
            var segments = [try JPEGTestFixture.xmpSegment(packet)]
            if let resources { segments.append(try JPEGTestFixture.segment(0xed, payload: Self.photoshopIdentifier + resources)) }
            try await withJPEG(segments: segments, includeLegacy: false) { image in
                let original = try splitXMP(from: Data(contentsOf: image.url)).remainder
                let store = XMPStore()
                let patch = XMPPatch(rating: .set(4))
                let saved = try await store.embedJPEG(patch, in: image, expected: store.readJPEG(image).version)
                let rated = try await store.readJPEG(saved.image)
                XCTAssertEqual(rated.metadata.rating, 4)
                XCTAssertEqual(rated.metadata.label, "Blue")
                XCTAssertEqual(rated.metadata.caption, "Current caption.")
                XCTAssertEqual(try splitXMP(from: Data(contentsOf: image.url)).remainder, original)

                let sidecar = image.url.deletingPathExtension().appendingPathExtension("xmp")
                try packet.write(to: sidecar)
                let embedded = try await store.embedSavedMetadata(from: sidecar, in: saved.image)
                let legacy = try XCTUnwrap(JPEGXMPLayout.readHeaderMetadata(image.url, includesAllLegacyFields: true))
                XCTAssertEqual(legacy.legacy.caption, "Current caption.")
                XCTAssertEqual(legacy.legacyCreators, ["Alex Rivera", "Morgan Chen"])
                XCTAssertEqual(legacy.legacy.iptc[.source], .text("NYT-004821"))
                XCTAssertEqual(legacy.legacy.iptc[.jobIdentifier], .text("0000412"))
                XCTAssertEqual(legacy.legacy.iptc[.dateCreated], .text("2024-11-20T14:31:19-05:00"))
                XCTAssertEqual(legacy.legacy.iptc[.instructions], .text("File for the picture desk."))
                let written = try Data(contentsOf: image.url)
                let payload = try splitLegacy(from: written).payload
                if resources == photoshopOnly { XCTAssertNotNil(payload.range(of: photoshopOnly)) }
                if resources == placeholder { XCTAssertNil(payload.range(of: Data(Insecure.MD5.hash(data: Data())))) }
                if resources == resource(0x0404, data: stale) {
                    let lastApplicationField = try XCTUnwrap(payload.range(of: dataset(115, "NYT-004821")))
                    let otherRecord = try XCTUnwrap(payload.range(of: keep))
                    XCTAssertLessThan(lastApplicationField.lowerBound, otherRecord.lowerBound)
                }
                let originalWithoutIPTC = resources == nil ? original : try splitLegacy(from: original).remainder
                XCTAssertEqual(try splitLegacy(from: splitXMP(from: written).remainder).remainder, originalWithoutIPTC)
                let repeated = try await store.embedSavedMetadata(from: sidecar, in: embedded)
                XCTAssertEqual(repeated, embedded)
            }
        }
    }

    func testRoutingIdentifiersPreserveExactUnicodeAndRejectOverlengthWithoutPublishing() async throws {
        try await withJPEG(includeLegacy: false) { image in
            let store = XMPStore()
            let prefix = String(repeating: "0", count: 29)
            let composed = prefix + "é"
            let decomposed = prefix + "e\u{0301}"
            let first = try await store.embedJPEG(
                XMPPatch(iptc: [.source: .set(.text(composed))]), in: image, expected: store.readJPEG(image).version
            )
            let edited = try await store.embedJPEG(
                XMPPatch(iptc: [.source: .set(.text(decomposed))]), in: first.image, expected: first.snapshot.version
            )
            let legacy = try XCTUnwrap(JPEGXMPLayout.readHeaderMetadata(image.url, includesAllLegacyFields: true))
            for value in [edited.snapshot.metadata.iptc[.source], legacy.legacy.iptc[.source]] {
                guard case .text(let actual) = value else { return XCTFail("Missing Source") }
                XCTAssertEqual(Data(actual.utf8), Data(decomposed.utf8))
            }
            let written = try Data(contentsOf: image.url)
            let sidecar = image.url.deletingPathExtension().appendingPathExtension("xmp")
            let overlength = decomposed + "1"
            let saved = try await store.apply(XMPPatch(iptc: [.jobIdentifier: .set(.text(overlength))]),
                                              to: sidecar, expected: store.read(sidecar).version)
            XCTAssertEqual(saved.metadata.iptc[.jobIdentifier], .text(overlength))
            XCTAssertThrowsError(try XMPStore.renderSavedJPEGMetadata(from: sidecar, in: edited.image)) {
                XCTAssertEqual($0 as? XMPStoreError, .legacyIPTCRoutingFieldTooLong("Job Identifier", limit: 32))
            }
            XCTAssertEqual(try Data(contentsOf: image.url), written)
        }
    }

    func testReconcilesConflictingLegacyFieldsEvenWhenXMPCannotChange() async throws {
        let xmp = Data("""
        <x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
          <rdf:Description rdf:about="" xmlns:dc="http://purl.org/dc/elements/1.1/">
            <dc:description><rdf:Alt><rdf:li xml:lang="x-default">A new caption</rdf:li></rdf:Alt></dc:description>
            <dc:subject><rdf:Bag><rdf:li>new keyword</rdf:li></rdf:Bag></dc:subject>
          </rdf:Description>
        </rdf:RDF></x:xmpmeta>
        """.utf8)
        let urgency = dataset(10, "2")
        let unrelated = dataset(200, "opaque", record: 5)
        let originalIIM = urgency + dataset(25, "Old IPTC") + unrelated + dataset(120, "Original IPTC caption")
        let newIIM = urgency + dataset(25, "new keyword") + unrelated + dataset(120, "A new caption")
        let extraIRB = resource(0x0f01, data: Data([1, 0xf1, 3]), name: Data("Vendor".utf8))
        let originalResources = extraIRB + resource(0x0404, data: originalIIM)
            + resource(0x0425, data: Data(Insecure.MD5.hash(data: originalIIM)))
        let newResources = extraIRB + resource(0x0404, data: newIIM)
            + resource(0x0425, data: Data(Insecure.MD5.hash(data: newIIM)))
        let marker = try JPEGTestFixture.segment(0xEF, payload: Data("Other application marker".utf8))
        try await withJPEG(segments: [JPEGTestFixture.xmpSegment(xmp), marker], resources: originalResources) { image in
            let store = XMPStore()
            let before = try await store.readJPEG(image)
            let original = try Data(contentsOf: image.url)
            let patch = XMPPatch(caption: .set("A new caption"), keywords: .replace(["new keyword"]))
            let first = try await store.embedJPEG(patch, in: image, expected: before.version)
            let new = try Data(contentsOf: image.url)
            XCTAssertEqual(first.snapshot.metadata, before.metadata)
            XCTAssertNotEqual(first.image.revision, image.revision)
            XCTAssertEqual(try splitLegacy(from: new).remainder, try splitLegacy(from: original).remainder)
            XCTAssertEqual(try splitLegacy(from: new).payload, Self.photoshopIdentifier + newResources)
            let repeated = try await store.embedJPEG(patch, in: first.image, expected: first.snapshot.version)
            XCTAssertEqual(repeated.image.revision, first.image.revision)
            XCTAssertEqual(try Data(contentsOf: image.url), new)
        }
    }

    func testRewritesUnicodeAndClearsLegacyDatasetsWithoutDisturbingOtherValues() async throws {
        let retained = dataset(80, "Second photographer") + dataset(200, "Other value", record: 5)
        let originalIIM = dataset(120, "Old caption") + dataset(80, "Original photographer") + retained + dataset(90, "Old City")
        let resources = resource(0x0404, data: originalIIM)
        try await withJPEG(resources: resources) { image in
            let store = XMPStore()
            let before = try await store.readJPEG(image)
            let patch = XMPPatch(caption: .set("Caption in Zürich\nSecond line"), creator: .set("João"),
                                 iptc: [.city: .set(.text("Zürich"))])
            let first = try await store.embedJPEG(patch, in: image, expected: before.version)
            XCTAssertEqual(first.snapshot.metadata.iptc[.city], .text("Zürich"))
            let utf8 = dataset(90, "\u{1b}%G", record: 1)
            let creatorAndCity = dataset(80, "João") + retained + dataset(90, "Zürich")
            let withNewCaption = utf8 + dataset(120, "Caption in Zürich\nSecond line") + creatorAndCity
            XCTAssertEqual(try splitLegacy(from: Data(contentsOf: image.url)).payload,
                           Self.photoshopIdentifier + resource(0x0404, data: withNewCaption))
            let cleared = try await store.embedJPEG(XMPPatch(caption: .clear), in: first.image, expected: first.snapshot.version)
            XCTAssertNil(cleared.snapshot.metadata.caption)
            XCTAssertEqual(try splitLegacy(from: Data(contentsOf: image.url)).payload,
                           Self.photoshopIdentifier + resource(0x0404, data: utf8 + creatorAndCity))
        }
    }

    func testClearingARepeatedLegacyBylineOrTitleLeavesTheJPEGUnchanged() async throws {
        let fields: [(UInt8, String, XMPPatch)] = [
            (80, "creator", XMPPatch(rating: .set(5), creator: .clear)),
            (85, "Creator Job Title", XMPPatch(rating: .set(5), iptc: [.creatorJobTitle: .clear]))
        ]
        for (id, title, patch) in fields {
            let related = dataset(id, "First value") + extendedDataset(id, "Second value")
            let originalIIM = related + dataset(120, "Separate caption")
            try await withJPEG(resources: resource(0x0404, data: originalIIM)) { image in
                let original = try Data(contentsOf: image.url)
                let store = XMPStore()
                let before = try await store.readJPEG(image)
                do {
                    _ = try await store.embedJPEG(patch, in: image, expected: before.version)
                    XCTFail("Expected the multi-value legacy field to prevent the clear")
                } catch let error as XMPStoreError {
                    XCTAssertEqual(error, .unsupportedLegacyIPTC(title))
                }
                XCTAssertEqual(try Data(contentsOf: image.url), original)
                XCTAssertTrue(image.isCurrent())
                try assertDirectoryContainsOnlyJPEG(image.url)
            }
        }
    }

    func testASingleLegacyBylineAndTitleCanStillBeCleared() async throws {
        let caption = dataset(120, "Separate caption")
        let originalIIM = dataset(80, "Photographer") + dataset(85, "Correspondent") + caption
        try await withJPEG(resources: resource(0x0404, data: originalIIM)) { image in
            let store = XMPStore()
            let before = try await store.readJPEG(image)
            let patch = XMPPatch(creator: .clear, iptc: [.creatorJobTitle: .clear])
            let result = try await store.embedJPEG(patch, in: image, expected: before.version)
            XCTAssertNotEqual(result.image.revision, image.revision)
            XCTAssertEqual(try splitLegacy(from: Data(contentsOf: image.url)).payload,
                           Self.photoshopIdentifier + resource(0x0404, data: caption))
        }
    }

    func testEmbedsMultipleCaptionWritersWithoutFlatteningExistingLegacyRecords() async throws {
        let first = "Photographer, Alexandra"
        let second = "Editorial Writer, Morgan"
        let unrelated = dataset(120, "Separate caption") + extendedDataset(200, "Other record")
        let extra = resource(0x0fa1, data: Data([1, 3, 5]))
        let legacy = extendedDataset(122, first) + dataset(122, second) + unrelated
        try await withJPEG(progressive: true, resources: resource(0x0404, data: legacy) + extra) { image in
            let store = XMPStore()
            let original = try Data(contentsOf: image.url)
            let inherited = try await store.readEmbedded(image.url)
            XCTAssertEqual(inherited.iptc[.captionWriter], .text("\(first); \(second)"))
            let before = try await store.readJPEG(image)

            let oldLiteral = "\(first), \(second)"
            let oldPatch = XMPPatch(iptc: [.captionWriter: .set(.text(oldLiteral))])
            let kept = try await store.embedJPEG(oldPatch, in: image, expected: before.version)
            XCTAssertEqual(kept.snapshot.metadata.iptc[.captionWriter], .text(oldLiteral))
            XCTAssertEqual(try splitXMP(from: Data(contentsOf: image.url)).remainder, original)

            let third = "Reporter, Jamila"
            let newLiteral = "\(first);   \(third)"
            let patch = XMPPatch(iptc: [.captionWriter: .set(.text(newLiteral))])
            let edited = try await store.embedJPEG(patch, in: kept.image, expected: kept.snapshot.version)
            let editedBytes = try Data(contentsOf: image.url)
            let editedXMP = try splitXMP(from: editedBytes)
            let document = try XMLDocument(data: editedXMP.packet, options: [.nodeLoadExternalEntitiesNever])
            XCTAssertEqual(try document.nodes(forXPath: "//*[local-name()='CaptionWriter']").first?.stringValue, newLiteral)
            let updatedLegacy = dataset(122, first) + dataset(122, third) + unrelated
            XCTAssertEqual(try splitLegacy(from: editedXMP.remainder).payload,
                           Self.photoshopIdentifier + resource(0x0404, data: updatedLegacy) + extra)
            XCTAssertEqual(try splitLegacy(from: editedXMP.remainder).remainder, try splitLegacy(from: original).remainder)
            let repeated = try await store.embedJPEG(patch, in: edited.image, expected: edited.snapshot.version)
            XCTAssertEqual(repeated.image, edited.image)
            XCTAssertEqual(try Data(contentsOf: image.url), editedBytes)

            let singleWriter = XMPPatch(iptc: [.captionWriter: .set(.text("Ng, Kai"))])
            let single = try await store.embedJPEG(singleWriter, in: repeated.image, expected: repeated.snapshot.version)
            XCTAssertEqual(try splitLegacy(from: Data(contentsOf: image.url)).payload,
                           Self.photoshopIdentifier + resource(0x0404, data: dataset(122, "Ng, Kai") + unrelated) + extra)
            _ = try await store.embedJPEG(
                XMPPatch(iptc: [.captionWriter: .clear]), in: single.image, expected: single.snapshot.version
            )
            XCTAssertEqual(try splitLegacy(from: Data(contentsOf: image.url)).payload,
                           Self.photoshopIdentifier + resource(0x0404, data: unrelated) + extra)
        }
    }

    func testLegacyTaxonomyRetainsUnrelatedReferencesAndRicherMatchingRecords() async throws {
        let officialSubject = extendedDataset(12, "IPTC:01002003:Buildings:Architecture:Detail")
        let foreignSubject = extendedDataset(12, "Desk:01002003:Agency assignment")
        let independentAttribute = extendedDataset(4, "002:News analysis")
        let genre = extendedDataset(4, "000:Actuality")
        let urgency = dataset(10, "7")
        let originalIIM = foreignSubject + independentAttribute + genre + officialSubject + urgency
        try await withJPEG(resources: resource(0x0404, data: originalIIM)) { image in
            let store = XMPStore()
            let before = try await store.readJPEG(image)
            let original = try Data(contentsOf: image.url)
            let patch = XMPPatch(iptc: [.subjectCodes: .set(.list(["15000000", "01002003"])),
                                        .intellectualGenre: .set(.text("Actuality"))])
            let first = try await store.embedJPEG(patch, in: image, expected: before.version)
            let written = try Data(contentsOf: image.url)
            let withSubject = foreignSubject + independentAttribute + genre + officialSubject + dataset(12, "IPTC:15000000") + urgency
            XCTAssertEqual(try splitLegacy(from: written).payload,
                           Self.photoshopIdentifier + resource(0x0404, data: withSubject))
            XCTAssertEqual(try splitXMP(from: splitLegacy(from: written).remainder).remainder,
                           try splitLegacy(from: original).remainder)
            let repeated = try await store.embedJPEG(patch, in: first.image, expected: first.snapshot.version)
            XCTAssertEqual(repeated.image, first.image)
            XCTAssertEqual(try Data(contentsOf: image.url), written)

            let revised = try await store.embedJPEG(
                XMPPatch(iptc: [.subjectCodes: .set(.list(["17000000", "15000000"])),
                                .intellectualGenre: .set(.text("Fixture feature"))]),
                in: first.image, expected: first.snapshot.version
            )
            let replaced = foreignSubject + independentAttribute + dataset(4, "000:Fixture feature")
                + dataset(12, "IPTC:17000000") + dataset(12, "IPTC:15000000") + urgency
            XCTAssertEqual(try splitLegacy(from: Data(contentsOf: image.url)).payload,
                           Self.photoshopIdentifier + resource(0x0404, data: replaced))

            let cleared = try await store.embedJPEG(XMPPatch(iptc: [.subjectCodes: .clear, .intellectualGenre: .clear]),
                                                     in: revised.image, expected: revised.snapshot.version)
            XCTAssertEqual(cleared.snapshot.metadata.iptc[.subjectCodes], .list([]))
            XCTAssertEqual(cleared.snapshot.metadata.iptc[.intellectualGenre], .text(""))
            XCTAssertEqual(try splitLegacy(from: Data(contentsOf: image.url)).payload,
                           Self.photoshopIdentifier + resource(0x0404, data: foreignSubject + independentAttribute + urgency))
        }
    }

    func testLegacyTaxonomyAddsManagedValuesWhilePreservingOtherVocabularies() async throws {
        let foreign = extendedDataset(12, "ıptc:15000000:Agency's own vocabulary") + extendedDataset(4, "004:Foreign kind")
        try await withJPEG(resources: resource(0x0404, data: foreign)) { image in
            let store = XMPStore()
            let before = try await store.readJPEG(image)
            let patch = XMPPatch(iptc: [.subjectCodes: .set(.list(["15000000"])),
                                        .intellectualGenre: .set(.text("Fixture genre"))])
            let result = try await store.embedJPEG(patch, in: image, expected: before.version)
            XCTAssertEqual(result.snapshot.metadata.iptc[.subjectCodes], .list(["15000000"]))
            XCTAssertEqual(result.snapshot.metadata.iptc[.intellectualGenre], .text("Fixture genre"))
            let own = dataset(4, "000:Fixture genre") + dataset(12, "IPTC:15000000")
            XCTAssertEqual(try splitLegacy(from: Data(contentsOf: image.url)).payload,
                           Self.photoshopIdentifier + resource(0x0404, data: foreign + own))
        }
    }

    func testRatingPreservesUneditedSubjectCodesOutsideTheLegacyWriterRange() async throws {
        let packet = languagePacket("""
            <Iptc4xmpCore:SubjectCode><rdf:Bag><rdf:li>20000000</rdf:li></rdf:Bag></Iptc4xmpCore:SubjectCode>
            """)
        let legacy = extendedDataset(12, "IPTC:20000000:Original subject")
        try await withJPEG(segments: [JPEGTestFixture.xmpSegment(packet)], resources: resource(0x0404, data: legacy)) { image in
            let store = XMPStore()
            let before = try await store.readJPEG(image)
            let original = try splitXMP(from: Data(contentsOf: image.url))
            let result = try await store.embedJPEG(XMPPatch(rating: .set(4)), in: image, expected: before.version)
            XCTAssertEqual(result.snapshot.metadata.rating, 4)
            XCTAssertEqual(result.snapshot.metadata.iptc[.subjectCodes], .list(["20000000"]))
            XCTAssertEqual(try splitXMP(from: Data(contentsOf: image.url)).remainder, original.remainder)
        }
    }

    func testLegacyTaxonomyRefusesAmbiguousOrUnrepresentableChangesAtomically() async throws {
        let cases: [(legacy: Data, field: IPTCField, value: IPTCValue, title: String)] = [
            (dataset(12, "IPTC:unknown code"), .subjectCodes, .list(["15000000"]), "IPTC Subject Codes"),
            (dataset(12, "IPTC:01002003"), .subjectCodes, .list(["18000000"]), "IPTC Subject Codes"),
            (dataset(4, "000 missing the divider"), .intellectualGenre, .text("Valid"), "Intellectual Genre"),
            (dataset(4, "000:Example"), .intellectualGenre, .text(String(repeating: "é", count: 33)), "Intellectual Genre"),
            (dataset(4, "000:First") + dataset(4, "000:Second"), .intellectualGenre, .text("Valid"), "Intellectual Genre")
        ]
        for failure in cases {
            try await withJPEG(resources: resource(0x0404, data: failure.legacy + dataset(120, "Original caption"))) { image in
                let original = try Data(contentsOf: image.url)
                let store = XMPStore()
                let before = try await store.readJPEG(image)
                do {
                    let patch = XMPPatch(caption: .set("Entire edit rolls back"), iptc: [failure.field: .set(failure.value)])
                    _ = try await store.embedJPEG(patch, in: image, expected: before.version)
                    XCTFail("Expected \(failure.field) to fail before publication")
                } catch let error as XMPStoreError {
                    XCTAssertEqual(error, .unsupportedLegacyIPTC(failure.title))
                }
                XCTAssertTrue(image.isCurrent())
                XCTAssertEqual(try Data(contentsOf: image.url), original)
                try assertDirectoryContainsOnlyJPEG(image.url)
            }
        }
    }

    func testAChangedLegacyDateFillsItsMissingCompanionOnlyWhenRepresentable() async throws {
        let originalDate = dataset(55, "20200125")
        let untouched = extendedDataset(25, "One keyword")
        try await withJPEG(resources: resource(0x0404, data: originalDate + untouched)) { image in
            let store = XMPStore()
            let before = try await store.readJPEG(image)
            let timeWithoutZone = "2026-10-07T10:53:29"
            let first = try await store.embedJPEG(XMPPatch(iptc: [.dateCreated: .set(.text(timeWithoutZone))]),
                                                  in: image, expected: before.version)
            XCTAssertEqual(try splitLegacy(from: Data(contentsOf: image.url)).payload,
                           Self.photoshopIdentifier + resource(0x0404, data: dataset(55, "20261007") + untouched))

            let timeWithZone = "2026-11-08T13:54:30-03:30"
            let second = try await store.embedJPEG(XMPPatch(iptc: [.dateCreated: .set(.text(timeWithZone))]),
                                                   in: first.image, expected: first.snapshot.version)
            let withTime = dataset(55, "20261108") + dataset(60, "135430-0330") + untouched
            XCTAssertEqual(try splitLegacy(from: Data(contentsOf: image.url)).payload,
                           Self.photoshopIdentifier + resource(0x0404, data: withTime))

            let clear = try await store.embedJPEG(XMPPatch(iptc: [.dateCreated: .set(.text("2027-01-01"))]),
                                                  in: second.image, expected: second.snapshot.version)
            XCTAssertEqual(clear.snapshot.metadata.iptc[.dateCreated], .text("2027-01-01"))
            XCTAssertEqual(try splitLegacy(from: Data(contentsOf: image.url)).payload,
                           Self.photoshopIdentifier + resource(0x0404, data: dataset(55, "20270101") + untouched))
        }
    }

    func testPhysicalLegacyReadUsesActualDateAndOnlyTheManagedTaxonomy() throws {
        let legacy = dataset(12, "Desk:15000000:Agency assignment") + dataset(12, "IPTC:01002003:Buildings:Architecture:Detail")
            + dataset(12, "IPTC:01002003") + dataset(12, "IPTC:17000000") + dataset(4, "002:News analysis")
            + dataset(4, "000:Actuality") + dataset(55, "20201125") + dataset(60, "123055-0330")
        let segment = Self.photoshopIdentifier + resource(0x0404, data: legacy) + resource(0x0425, data: Data([0x00]))
        XCTAssertEqual(try JPEGIPTC.editorialFields(in: [segment]), [
            .dateCreated: .text("2020-11-25T12:30:55-03:30"),
            .intellectualGenre: .text("Actuality"),
            .subjectCodes: .list(["01002003", "17000000"])
        ])
        let other = Self.photoshopIdentifier + resource(0x0404, data: dataset(12, "Other:15000000"))
        XCTAssertThrowsError(try JPEGIPTC.editorialFields(in: [segment, other])) {
            XCTAssertEqual($0 as? XMPStoreError, .unsupportedJPEG)
        }
    }

    func testReadsExtendedIIMAndVersionsTemplateInheritance() async throws {
        var legacy = dataset(0, "\u{0}\u{4}") + dataset(90, "\u{1b}%G", record: 1)
        let fields: [(UInt8, String)] = [
            (5, "Old title"), (7, "Filed"), (10, "4"), (20, "Desk"), (20, "Feature"),
            (25, "First keyword"), (25, "Second keyword"), (40, "Leave room\nFor crop"),
            (80, "First Author"), (85, "Staff"), (80, "Second Author"), (85, "Contributor"),
            (90, "Zürich"), (105, "Old headline"), (110, "Old credit"), (116, "Old rights"), (120, "Old caption")
        ]
        for (id, value) in fields { legacy.append(extendedDataset(id, value)) }
        try await withJPEG(resources: resource(0x0404, data: legacy)) { image in
            let store = XMPStore()
            let original = try Data(contentsOf: image.url)
            let metadata = try await store.readEmbedded(image.url)
            XCTAssertEqual(metadata.caption, "Old caption")
            XCTAssertEqual(metadata.headline, "Old headline")
            XCTAssertEqual(metadata.keywords, ["First keyword", "Second keyword"])
            XCTAssertEqual(metadata.creator, "First Author")
            XCTAssertEqual(metadata.credit, "Old credit")
            XCTAssertEqual(metadata.copyright, "Old rights")
            XCTAssertEqual(metadata.iptc[.objectTitle], .text("Old title"))
            XCTAssertEqual(metadata.iptc[.editStatus], .text("Filed"))
            XCTAssertEqual(metadata.iptc[.urgency], .text("4"))
            XCTAssertEqual(metadata.iptc[.creatorJobTitle], .text("Staff"))
            XCTAssertEqual(metadata.iptc[.city], .text("Zürich"))
            XCTAssertEqual(metadata.iptc[.instructions], .text("Leave room\nFor crop"))
            XCTAssertEqual(metadata.iptc[.supplementalCategories], .list(["Desk", "Feature"]))

            let sidecar = image.url.deletingPathExtension().appendingPathExtension("xmp")
            let patch = XMPPatch(
                caption: .set(" updated"), captionPlacement: .append, keywords: .append(["New keyword"]),
                iptcAppends: [.supplementalCategories: .list(["Archive"])]
            )
            let older = try XCTUnwrap(XMPStore.renderCopySidecar(patch, sourceSidecar: sidecar, sourceImage: image.url,
                                                                metadataReaderVersion: .expandedTemplateVariables))
            let olderMetadata = try XMPPacket(older).metadata()
            XCTAssertEqual(olderMetadata.caption, " updated")
            XCTAssertEqual(olderMetadata.keywords, ["New keyword"])
            XCTAssertEqual(olderMetadata.iptc[.supplementalCategories], .list(["Archive"]))

            let updated = try XCTUnwrap(XMPStore.renderCopySidecar(patch, sourceSidecar: sidecar, sourceImage: image.url))
            let updatedMetadata = try XMPPacket(updated).metadata()
            XCTAssertEqual(updatedMetadata.caption, "Old caption updated")
            XCTAssertEqual(updatedMetadata.keywords, ["First keyword", "Second keyword", "New keyword"])
            XCTAssertEqual(updatedMetadata.iptc[.supplementalCategories], .list(["Desk", "Feature", "Archive"]))
            XCTAssertEqual(try Data(contentsOf: image.url), original)
            try assertDirectoryContainsOnlyJPEG(image.url)
        }
    }

    func testStoredJPEGXMPFieldsAndExplicitClearsTakePrecedenceOverExtendedIIM() async throws {
        let xmp = """
        <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
          <rdf:Description rdf:about="" xmlns:dc="http://purl.org/dc/elements/1.1/"
            xmlns:photoshop="http://ns.adobe.com/photoshop/1.0/" photoshop:Headline="New headline"%RATING%>
            <dc:description><rdf:Alt><rdf:li xml:lang="x-default"></rdf:li></rdf:Alt></dc:description>
            <dc:title><rdf:Alt><rdf:li xml:lang="x-default"></rdf:li></rdf:Alt></dc:title>
            <dc:subject><rdf:Bag/></dc:subject>
            <dc:creator><rdf:Seq/></dc:creator>
            <photoshop:SupplementalCategories><rdf:Bag/></photoshop:SupplementalCategories>
          </rdf:Description>
        </rdf:RDF>
        """
        let legacy = extendedDataset(5, "Old title") + extendedDataset(20, "Desk")
            + extendedDataset(25, "Old keyword") + extendedDataset(80, "Old author")
            + extendedDataset(90, "Cambridge") + extendedDataset(105, "Old headline")
            + extendedDataset(120, "Old caption")
        let invalidRating = #" xmlns:xmp="http://ns.adobe.com/xap/1.0/" xmp:Rating="not a rating""#
        for rating in ["", invalidRating] {
            let packet = Data(xmp.replacingOccurrences(of: "%RATING%", with: rating).utf8)
            try await withJPEG(segments: [JPEGTestFixture.xmpSegment(packet)], resources: resource(0x0404, data: legacy)) { image in
                let metadata = try await XMPStore().readEmbedded(image.url)
                XCTAssertEqual(metadata.caption, "")
                XCTAssertEqual(metadata.headline, "New headline")
                XCTAssertTrue(metadata.keywords.isEmpty)
                XCTAssertNil(metadata.creator)
                XCTAssertEqual(metadata.iptc[.objectTitle], .text(""))
                XCTAssertEqual(metadata.iptc[.supplementalCategories], .list([]))
                XCTAssertEqual(metadata.iptc[.city], .text("Cambridge"))
            }
        }
    }

    func testStoredLanguageAlternativesBlockStaleLegacyValuesAndAppendKeepsFrench() async throws {
        let legacy = extendedDataset(5, "Old title") + extendedDataset(116, "Old rights")
            + extendedDataset(120, "Old caption")
        let french = "Légende française"
        for hasFrench in [true, false] {
            let caption = hasFrench ? "<rdf:li xml:lang=\"fr\">\(french)</rdf:li>" : ""
            let packet = Data("""
            <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
              <rdf:Description rdf:about="" xmlns:dc="http://purl.org/dc/elements/1.1/">
                <dc:description><rdf:Alt>\(caption)</rdf:Alt></dc:description>
                <dc:rights><rdf:Alt/></dc:rights>
                <dc:title><rdf:Alt/></dc:title>
              </rdf:Description>
            </rdf:RDF>
            """.utf8)
            try await withJPEG(
                segments: [JPEGTestFixture.xmpSegment(packet)], resources: resource(0x0404, data: legacy)
            ) { image in
                let store = XMPStore()
                let metadata = try await store.readEmbedded(image.url)
                XCTAssertNil(metadata.caption)
                XCTAssertNil(metadata.copyright)
                XCTAssertNil(metadata.iptc[.objectTitle])

                let sidecar = image.url.deletingPathExtension().appendingPathExtension("xmp")
                let append = XMPPatch(caption: .set(" updated"), captionPlacement: .append)
                let oldCopy = try XCTUnwrap(XMPStore.renderCopySidecar(
                    append, sourceSidecar: sidecar, sourceImage: image.url,
                    metadataReaderVersion: .physicalJPEGLegacyFields
                ))
                XCTAssertEqual(try XMPPacket(oldCopy).metadata().caption, "Old caption updated")
                let newCopy = try XCTUnwrap(XMPStore.renderCopySidecar(
                    append, sourceSidecar: sidecar, sourceImage: image.url
                ))
                XCTAssertEqual(try XMPPacket(newCopy).metadata().caption, " updated")

                let original = try Data(contentsOf: image.url)
                let before = try await store.readJPEG(image)
                let after = try await store.embedJPEG(append, in: image, expected: before.version)
                XCTAssertEqual(after.snapshot.metadata.caption, " updated")
                let written = try splitXMP(from: Data(contentsOf: image.url))
                let document = try XMLDocument(data: written.packet, options: [.nodeLoadExternalEntitiesNever])
                let frenchXPath = "//*[local-name()='description']/*[local-name()='Alt']/*[@xml:lang='fr']"
                XCTAssertEqual(try document.nodes(forXPath: frenchXPath).compactMap(\.stringValue), hasFrench ? [french] : [])
                let expectedIIM = extendedDataset(5, "Old title") + extendedDataset(116, "Old rights")
                    + dataset(120, " updated")
                let writtenIIM = try splitLegacy(from: written.remainder)
                XCTAssertEqual(writtenIIM.payload, Self.photoshopIdentifier + resource(0x0404, data: expectedIIM))
                XCTAssertEqual(writtenIIM.remainder, try splitLegacy(from: splitXMP(from: original).remainder).remainder)
            }
        }
    }

    func testFrenchOnlySidecarCaptionBlocksEmbeddedCaptionInheritance() async throws {
        let frenchSidecar = Data("""
        <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
          <rdf:Description rdf:about="" xmlns:dc="http://purl.org/dc/elements/1.1/">
            <dc:description><rdf:Alt><rdf:li xml:lang="fr">Légende</rdf:li></rdf:Alt></dc:description>
          </rdf:Description>
        </rdf:RDF>
        """.utf8)
        let legacy = dataset(120, "Embedded caption") + dataset(25, "Embedded keyword")
        try await withJPEG(resources: resource(0x0404, data: legacy)) { image in
            let sidecar = image.url.deletingPathExtension().appendingPathExtension("xmp")
            try frenchSidecar.write(to: sidecar)
            let append = XMPPatch(
                caption: .set(" updated"), captionPlacement: .append, keywords: .append(["New keyword"])
            )
            let oldCopy = try XCTUnwrap(XMPStore.renderCopySidecar(
                append, sourceSidecar: sidecar, sourceImage: image.url,
                metadataReaderVersion: .physicalJPEGLegacyFields
            ))
            let oldMetadata = try XMPPacket(oldCopy).metadata()
            XCTAssertEqual(oldMetadata.caption, "Embedded caption updated")
            XCTAssertEqual(oldMetadata.keywords, ["Embedded keyword", "New keyword"])
            let newCopy = try XCTUnwrap(XMPStore.renderCopySidecar(
                append, sourceSidecar: sidecar, sourceImage: image.url
            ))
            let newMetadata = try XMPPacket(newCopy).metadata()
            XCTAssertEqual(newMetadata.caption, " updated")
            XCTAssertEqual(newMetadata.keywords, ["Embedded keyword", "New keyword"])
            let document = try XMLDocument(data: newCopy, options: [.nodeLoadExternalEntitiesNever])
            let frenchXPath = "//*[local-name()='description']/*[local-name()='Alt']/*[@xml:lang='fr']"
            XCTAssertEqual(try document.nodes(forXPath: frenchXPath).compactMap(\.stringValue), ["Légende"])
            XCTAssertEqual(try Data(contentsOf: sidecar), frenchSidecar)
        }
    }

    func testAuthoritativeLegacyReadStripsTrailingNULWhileKeepingPreviousCopyVersion() async throws {
        let utf8 = dataset(90, "\u{1b}%G", record: 1)
        for charset in [Data(), utf8] {
            let legacy = dataset(0, "\u{0}\u{4}") + charset + dataset(120, "Old caption\u{0}")
            try await withJPEG(resources: resource(0x0404, data: legacy)) { image in
                let metadata = try await XMPStore().readEmbedded(image.url)
                XCTAssertEqual(metadata.caption, "Old caption")

                let sidecar = image.url.deletingPathExtension().appendingPathExtension("xmp")
                let append = XMPPatch(caption: .set(" updated"), captionPlacement: .append)
                XCTAssertThrowsError(try XMPStore.renderCopySidecar(
                    append, sourceSidecar: sidecar, sourceImage: image.url,
                    metadataReaderVersion: .physicalJPEGLegacyFields
                )) { error in
                    XCTAssertEqual(error as? XMPStoreError, .invalidText)
                }
                let oldCopy = try XCTUnwrap(XMPStore.renderCopySidecar(
                    append, sourceSidecar: sidecar, sourceImage: image.url,
                    metadataReaderVersion: .expandedTemplateVariables
                ))
                XCTAssertEqual(try XMPPacket(oldCopy).metadata().caption, "Old caption updated")
                let newCopy = try XCTUnwrap(XMPStore.renderCopySidecar(
                    append, sourceSidecar: sidecar, sourceImage: image.url
                ))
                XCTAssertEqual(try XMPPacket(newCopy).metadata().caption, "Old caption updated")
            }
        }
    }

    func testAuthoritativeLegacyReadIgnoresEmptyEntriesAndAcceptsMatchingCharsets() async throws {
        let utf8 = dataset(90, "\u{1b}%G", record: 1)
        let fields = extendedDataset(120, "Report from Zürich")
            + dataset(20, "") + extendedDataset(20, "Desk") + dataset(10, "high")
            + dataset(5, "") + extendedDataset(5, "Report title")
        for charsets in [utf8, utf8 + utf8] {
            let legacy = dataset(0, "\u{0}\u{4}") + charsets + fields
            try await withJPEG(resources: resource(0x0404, data: legacy)) { image in
                let metadata = try await XMPStore().readEmbedded(image.url)
                XCTAssertEqual(metadata.caption, "Report from Zürich")
                XCTAssertEqual(metadata.iptc[.objectTitle], .text("Report title"))
                XCTAssertEqual(metadata.iptc[.supplementalCategories], .list(["Desk"]))
                XCTAssertNil(metadata.iptc[.urgency])
            }
        }
    }

    func testReadsDeclaredLatin1AndPreservesItWhenAReplacementRequiresASidecar() async throws {
        let designation = dataset(90, "\u{1b}-A", record: 1)
        let caption = "Café près de Noël"
        let creator = "André Faure"
        let keyword = "Québec"
        let legacy = designation + dataset(120, bytes: try XCTUnwrap(caption.data(using: .isoLatin1)))
            + dataset(80, bytes: try XCTUnwrap(creator.data(using: .isoLatin1)))
            + dataset(25, bytes: try XCTUnwrap(keyword.data(using: .isoLatin1)))
        try await withJPEG(resources: resource(0x0404, data: legacy)) { image in
            let store = XMPStore()
            let original = try Data(contentsOf: image.url)
            let metadata = try await store.readEmbedded(image.url)
            XCTAssertEqual(metadata.caption, caption)
            XCTAssertEqual(metadata.creator, creator)
            XCTAssertEqual(metadata.keywords, [keyword])

            let sidecar = image.url.deletingPathExtension().appendingPathExtension("xmp")
            let append = XMPPatch(caption: .set(" updated"), captionPlacement: .append, keywords: .append(["News"]))
            let delivery = try XCTUnwrap(XMPStore.renderCopySidecar(append, sourceSidecar: sidecar, sourceImage: image.url))
            let delivered = try XMPPacket(delivery).metadata()
            XCTAssertEqual(delivered.caption, caption + " updated")
            XCTAssertEqual(delivered.keywords, [keyword, "News"])

            let before = try await store.readJPEG(image)
            do {
                _ = try await store.embedJPEG(XMPPatch(caption: .set("Replacement")), in: image, expected: before.version)
                XCTFail("Expected a replacement in the legacy APP13 to be refused")
            } catch let error as XMPStoreError {
                XCTAssertEqual(error, .unsupportedLegacyIPTC("the JPEG character encoding"))
            }
            XCTAssertEqual(try Data(contentsOf: image.url), original)
        }
    }

    func testDeclaredLatin1DoesNotDecodeShiftsOrPartiallyReadBadLists() throws {
        let designation = dataset(90, "\u{1b}-A", record: 1)
        let legacy = dataset(120, bytes: Data([0x41, 0xe9])) + dataset(25, "First")
            + dataset(25, bytes: Data([0x1b, 0x4e, 0x65])) + dataset(80, bytes: Data([0x41, 0x85, 0x42]))
        let metadata = try JPEGIPTC.metadata(inIIM: designation + legacy, includesAllMappedFields: true,
                                             usesAuthoritativeLegacyFields: true)
        XCTAssertEqual(metadata.fields.caption, "Aé")
        XCTAssertNil(metadata.fields.creator)
        XCTAssertEqual(metadata.fields.keywords, [])
        XCTAssertEqual(metadata.unreadableDatasets, [25, 80])

        let conflicting = designation + dataset(90, "\u{1b}%G", record: 1) + legacy
        let ambiguous = try JPEGIPTC.metadata(inIIM: conflicting, includesAllMappedFields: true,
                                              usesAuthoritativeLegacyFields: true)
        XCTAssertNil(ambiguous.fields.caption)
        XCTAssertTrue(ambiguous.unreadableDatasets.contains(120))
    }

    func testUpdatesJPEGXMPWithMultipleTrailingNULsWithoutChangingThePadding() async throws {
        let packet = Data("""
        <x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
          <rdf:Description rdf:about="" xmlns:xmp="http://ns.adobe.com/xap/1.0/" xmp:Rating="2"/>
        </rdf:RDF></x:xmpmeta>
        """.utf8)
        let padding = Data([0, 0])
        try await withJPEG(segments: [JPEGTestFixture.xmpSegment(packet + padding)]) { image in
            let original = try Data(contentsOf: image.url)
            XCTAssertEqual(try JPEGXMPLayout.readHeaderPacket(image.url), packet)
            XCTAssertEqual(try JPEGXMPLayout.readHeaderPacket(image.url, version: .original), packet + Data([0]))
            XCTAssertTrue(try JPEGXMPLayout(original).requiresStagedVerification(replacingWith: packet))

            let store = XMPStore()
            let before = try await store.readJPEG(image)
            XCTAssertEqual(before.metadata.rating, 2)
            let saved = try await store.embedJPEG(XMPPatch(rating: .set(4)), in: image, expected: before.version)
            XCTAssertEqual(saved.snapshot.metadata.rating, 4)
            let after = try splitXMP(from: Data(contentsOf: image.url))
            XCTAssertEqual(after.packet.reversed().prefix(while: { $0 == 0 }).count, padding.count)
            XCTAssertEqual(after.remainder, try splitXMP(from: original).remainder)
            let embedded = try await store.readEmbedded(saved.image.url)
            XCTAssertEqual(embedded.rating, 4)
        }

        var malformed = packet
        malformed.insert(0, at: 4)
        try await withJPEG(segments: [JPEGTestFixture.xmpSegment(malformed + padding)]) { image in
            let original = try Data(contentsOf: image.url)
            let store = XMPStore()
            let version = try await store.publishedImageVersion(for: image)
            do {
                _ = try await store.embedJPEG(XMPPatch(rating: .set(4)), in: image, expected: version)
                XCTFail("An interior NUL must keep the original on the sidecar path")
            } catch let error as XMPStoreError {
                XCTAssertEqual(error, .invalidStandardJPEGXMP)
            }
            XCTAssertEqual(try Data(contentsOf: image.url), original)
        }
    }

    func testAuthoritativeLegacyReaderKeepsEmptyAuthorAndTitlePositions() async throws {
        let legacy = dataset(0, "\u{0}\u{4}") + dataset(90, "\u{1b}%G", record: 1)
            + dataset(80, "") + dataset(85, "") + extendedDataset(80, "Second author") + extendedDataset(85, "Staff")
        try await withJPEG(resources: resource(0x0404, data: legacy)) { image in
            let header = try XCTUnwrap(JPEGXMPLayout.readHeaderMetadata(image.url, usesAuthoritativeLegacyFields: true))
            XCTAssertEqual(header.legacyCreators, ["", "Second author"])
            let metadata = try await XMPStore().readEmbedded(image.url)
            XCTAssertEqual(metadata.creator, "")
            XCTAssertEqual(metadata.iptc[.creatorJobTitle], .text(""))
        }
    }

    func testAuthoritativeLegacyReadWithholdsUndecodableFieldsFromImageIODerivatives() async throws {
        let legacy = dataset(0, "\u{0}\u{4}") + dataset(90, "\u{1b}%G", record: 1)
            + dataset(120, "Old\u{0}caption") + dataset(25, "First") + extendedDataset(25, bytes: Data([0xff]))
            + dataset(105, "Valid headline")
        try await withJPEG(resources: resource(0x0404, data: legacy)) { image in
            let metadata = try await XMPStore().readEmbedded(image.url)
            XCTAssertNil(metadata.caption)
            XCTAssertTrue(metadata.keywords.isEmpty)
            XCTAssertEqual(metadata.headline, "Valid headline")

            let sidecar = image.url.deletingPathExtension().appendingPathExtension("xmp")
            let caption = XMPPatch(caption: .set(" updated"), captionPlacement: .append)
            XCTAssertThrowsError(try XMPStore.renderCopySidecar(
                caption, sourceSidecar: sidecar, sourceImage: image.url
            ))
            let keywords = XMPPatch(keywords: .append(["Second"]))
            XCTAssertThrowsError(try XMPStore.renderCopySidecar(
                keywords, sourceSidecar: sidecar, sourceImage: image.url
            ))
            let replacement = try XCTUnwrap(XMPStore.renderCopySidecar(
                XMPPatch(caption: .set("Replacement"), keywords: .replace(["Second"])),
                sourceSidecar: sidecar, sourceImage: image.url
            ))
            let copy = try XMPPacket(replacement).metadata()
            XCTAssertEqual(copy.caption, "Replacement")
            XCTAssertEqual(copy.keywords, ["Second"])
            try assertDirectoryContainsOnlyJPEG(image.url)
        }
    }

    func testMalformedStoredMarksDoNotDeriveValuesFromImageIO() async throws {
        let caption = Data("Camera Description\0".utf8)
        let creator = Data("Camera Owner\0".utf8)
        let attributes = Data([
            0x4d, 0x4d, 0, 42, 0, 0, 0, 8, // Big-endian TIFF, IFD0 at byte 8.
            0, 3,
            1, 0x0e, 0, 2, 0, 0, 0, UInt8(caption.count), 0, 0, 0, 50, // ImageDescription.
            1, 0x3b, 0, 2, 0, 0, 0, UInt8(creator.count), 0, 0, 0, UInt8(50 + caption.count), // Artist.
            0x87, 0x69, 0, 4, 0, 0, 0, 1, 0, 0, 0, UInt8(50 + caption.count + creator.count), // ExifIFD.
            0, 0, 0, 0
        ]) + caption + creator + Data([
            0, 2, 0xa0, 2, 0, 4, 0, 0, 0, 1, 0, 0, 0, 16, // PixelXDimension.
            0xa0, 3, 0, 4, 0, 0, 0, 1, 0, 0, 0, 8, // PixelYDimension.
            0, 0, 0, 0
        ])
        let exif = try JPEGTestFixture.segment(0xE1, payload: Data("Exif\0\0".utf8) + attributes)
        let labels: [(xml: String, expected: String?)] = [
            ("Editorial", "Editorial"),
            ("<rdf:Bag><rdf:li>Malformed label</rdf:li></rdf:Bag>", nil)
        ]
        for label in labels {
            let packet = Data("""
            <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
              <rdf:Description rdf:about="" xmlns:photoshop="http://ns.adobe.com/photoshop/1.0/"
                xmlns:xmp="http://ns.adobe.com/xap/1.0/" photoshop:Headline="Report headline" xmp:Rating="2e0">
                <xmp:Label>\(label.xml)</xmp:Label>
              </rdf:Description>
            </rdf:RDF>
            """.utf8)
            try await withJPEG(segments: [JPEGTestFixture.xmpSegment(packet)], resources: Data(), exif: exif) { image in
                let tiff = try XCTUnwrap(JPEGXMPLayout.readHeaderExifTIFF(image.url))
                let attribution = TIFFCaptureMetadata.attribution(inTIFF: tiff)
                XCTAssertEqual(attribution.creator, "Camera Owner")
                XCTAssertEqual(attribution.caption, "Camera Description")

                let store = XMPStore()
                let metadata = try await store.readEmbedded(image.url)
                XCTAssertNil(metadata.rating)
                XCTAssertEqual(metadata.label, label.expected)
                XCTAssertNil(metadata.caption)
                XCTAssertNil(metadata.creator)
                XCTAssertEqual(metadata.headline, "Report headline")
                let sidecar = image.url.deletingPathExtension().appendingPathExtension("xmp")
                let marks = try await store.readReviewMarks(sidecar: sidecar, embedded: image.url)
                XCTAssertEqual(marks.rating, metadata.rating)
                XCTAssertEqual(marks.label, metadata.label)
            }
        }
    }

    func testMalformedStoredEditorialDateDoesNotBorrowLegacyClock() async throws {
        let packet = Data("""
        <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
          <rdf:Description rdf:about="" xmlns:photoshop="http://ns.adobe.com/photoshop/1.0/">
            <photoshop:DateCreated><rdf:Seq><rdf:li>2024-01-02T03:04:05</rdf:li></rdf:Seq></photoshop:DateCreated>
          </rdf:Description>
        </rdf:RDF>
        """.utf8)
        let legacy = dataset(55, "20201125") + dataset(60, "123055-0330")
        try await withJPEG(
            segments: [JPEGTestFixture.xmpSegment(packet)], resources: resource(0x0404, data: legacy)
        ) { image in
            let metadata = try await XMPStore().readEmbedded(image.url)
            XCTAssertNil(metadata.iptc[.dateCreated])

            let sidecar = image.url.deletingPathExtension().appendingPathExtension("xmp")
            let fixedDay = XMPPatch(dateCreatedSource: .fixedDay("2027-12-31"))
            let oldCopy = try XCTUnwrap(XMPStore.renderCopySidecar(
                fixedDay, sourceSidecar: sidecar, sourceImage: image.url,
                metadataReaderVersion: .physicalJPEGLegacyFields
            ))
            XCTAssertEqual(try XMPPacket(oldCopy).metadata().iptc[.dateCreated], .text("2027-12-31T12:30:55-03:30"))
            let freshCopy = try XCTUnwrap(XMPStore.renderCopySidecar(
                fixedDay, sourceSidecar: sidecar, sourceImage: image.url
            ))
            XCTAssertEqual(try XMPPacket(freshCopy).metadata().iptc[.dateCreated], .text("2027-12-31T06:28:17"))
        }
    }

    func testMalformedStoredCreatorAndKeywordsDoNotReinstateStaleLegacyValues() async throws {
        let legacy = extendedDataset(25, "Old keyword") + extendedDataset(80, "Old author")
            + extendedDataset(120, "Valid legacy caption")
        let packet = Data("""
        <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
          <rdf:Description rdf:about="" xmlns:dc="http://purl.org/dc/elements/1.1/">
            <dc:creator><rdf:Bag><rdf:li>Malformed creator</rdf:li></rdf:Bag></dc:creator>
            <dc:subject><rdf:Seq><rdf:li>Malformed keyword</rdf:li></rdf:Seq></dc:subject>
          </rdf:Description>
        </rdf:RDF>
        """.utf8)
        try await withJPEG(
            segments: [JPEGTestFixture.xmpSegment(packet)], resources: resource(0x0404, data: legacy)
        ) { image in
            let metadata = try await XMPStore().readEmbedded(image.url)
            XCTAssertNil(metadata.creator)
            XCTAssertTrue(metadata.keywords.isEmpty)
            XCTAssertEqual(metadata.caption, "Valid legacy caption")

            let sidecar = image.url.deletingPathExtension().appendingPathExtension("xmp")
            XCTAssertThrowsError(try XMPStore.renderCopySidecar(
                XMPPatch(keywords: .append(["New keyword"])), sourceSidecar: sidecar, sourceImage: image.url
            ))
            try assertDirectoryContainsOnlyJPEG(image.url)
        }
    }

    func testMixedIIMUsesCompletePhysicalFieldsBeforeImageIODerivatives() async throws {
        var legacy = dataset(0, "\u{0}\u{4}") + dataset(90, "\u{1b}%G", record: 1)
        let shortRecords: [(UInt8, String)] = [(20, "Desk"), (25, "First"), (80, "First Author"), (85, "Staff")]
        for (id, value) in shortRecords { legacy.append(dataset(id, value)) }
        let extendedRecords: [(UInt8, String)] = [
            (20, "Archives"), (25, "Second"), (80, "Second Author"), (85, "Contributor"), (120, "Press caption")
        ]
        for (id, value) in extendedRecords { legacy.append(extendedDataset(id, value)) }
        try await withJPEG(resources: resource(0x0404, data: legacy)) { image in
            let store = XMPStore()
            let embedded = try await store.readEmbedded(image.url)
            XCTAssertEqual(embedded.keywords, ["First", "Second"])
            XCTAssertEqual(embedded.creator, "First Author")
            XCTAssertEqual(embedded.iptc[.creatorJobTitle], .text("Staff"))
            XCTAssertEqual(embedded.iptc[.supplementalCategories], .list(["Desk", "Archives"]))
            XCTAssertEqual(embedded.caption, "Press caption")

            let sidecar = image.url.deletingPathExtension().appendingPathExtension("xmp")
            let patch = XMPPatch(keywords: .append(["New"]), iptcAppends: [.supplementalCategories: .list(["Edited"])])
            let updated = try XCTUnwrap(XMPStore.renderCopySidecar(patch, sourceSidecar: sidecar, sourceImage: image.url))
            let metadata = try XMPPacket(updated).metadata()
            XCTAssertEqual(metadata.keywords, ["First", "Second", "New"])
            XCTAssertEqual(metadata.iptc[.supplementalCategories], .list(["Desk", "Archives", "Edited"]))

            let before = try await store.readJPEG(image)
            let saved = try await store.embedJPEG(XMPPatch(iptc: [.creatorJobTitle: .set(.text("Lead"))]),
                                                  in: image, expected: before.version)
            XCTAssertEqual(saved.snapshot.metadata.iptc[.creatorJobTitle], .text("Lead"))
            var expected = legacy
            let firstTitle = try XCTUnwrap(expected.range(of: dataset(85, "Staff")))
            expected.replaceSubrange(firstTitle, with: dataset(85, "Lead"))
            let savedBytes = try Data(contentsOf: image.url)
            let savedLegacy = try splitLegacy(from: savedBytes)
            XCTAssertEqual(savedLegacy.payload, Self.photoshopIdentifier + resource(0x0404, data: expected))
        }
    }

    func testSupplementalSlotClearKeepsLegacyNeighborsAndEmbedsOneSpace() async throws {
        let preamble = dataset(0, "\u{0}\u{4}") + dataset(90, "\u{1b}%G", record: 1)
        let baseline = ["One", "Two", "Three", "Fourth", "Fifth"]
        let sentinel = dataset(105, "Keep the legacy headline")
        let legacy = preamble + baseline.reduce(into: Data()) { $0.append(dataset(20, $1)) } + sentinel
        try await withJPEG(resources: resource(0x0404, data: legacy)) { image in
            let store = XMPStore()
            let sidecar = image.url.deletingPathExtension().appendingPathExtension("xmp")
            let before = try await store.read(sidecar)
            let original = try Data(contentsOf: image.url)
            let patch = XMPPatch(supplementalCategoryEdits: [.first: .clear, .second: .unchanged])
            XCTAssertEqual(patch.supplementalCategoryEdits, [.first: .clear])
            XCTAssertEqual(try JSONDecoder().decode(XMPPatch.self, from: JSONEncoder().encode(patch)), patch)
            let expected = [" "] + baseline.dropFirst()
            let copy = try XCTUnwrap(XMPStore.renderCopySidecar(patch, sourceSidecar: sidecar, sourceImage: image.url))
            let written = try await store.apply(patch, to: sidecar, expected: before.version, inheritingKeywordsFrom: image)
            XCTAssertEqual(written.metadata.iptc[.supplementalCategories], .list(expected))
            XCTAssertEqual(try XMPPacket(copy).metadata().iptc[.supplementalCategories], .list(expected))
            XCTAssertEqual(try Data(contentsOf: image.url), original)
            let revised = try await store.apply(XMPPatch(credit: .set("New credit")), to: sidecar, expected: written.version)
            XCTAssertEqual(revised.metadata.iptc[.supplementalCategories], .list(expected))
            let sidecarBytes = try Data(contentsOf: sidecar)
            XCTAssertNotNil(String(decoding: sidecarBytes, as: UTF8.self).range(
                of: #"<rdf:li(?:\s[^>]*)?> </rdf:li>"#, options: .regularExpression
            ))
            let embedded = try await store.embedSavedMetadata(from: sidecar, in: image)
            let readback = try await store.readEmbedded(embedded.url)
            XCTAssertEqual(readback.iptc[.supplementalCategories], .list(expected))
            XCTAssertEqual(readback.headline, "Keep the legacy headline")

            let stored = try XCTUnwrap(JPEGXMPLayout.readHeaderMetadata(
                embedded.url, usesAuthoritativeLegacyFields: true
            ))
            XCTAssertEqual(stored.legacy.iptc[.supplementalCategories], .list(expected))
            let packet = try XCTUnwrap(stored.packet)
            XCTAssertEqual(try XMPPacket(packet).metadata().iptc[.supplementalCategories], .list(expected))
            XCTAssertNotNil(String(decoding: packet, as: UTF8.self).range(
                of: #"<rdf:li(?:\s[^>]*)?> </rdf:li>"#, options: .regularExpression
            ))
            let actualBytes = try Data(contentsOf: embedded.url)
            let expectedIIM = preamble + expected.reduce(into: Data()) { $0.append(dataset(20, $1)) }
                + sentinel + dataset(110, "New credit")
            XCTAssertEqual(try splitLegacy(from: actualBytes).payload,
                           Self.photoshopIdentifier + resource(0x0404, data: expectedIIM))
            XCTAssertEqual(try splitXMP(from: splitLegacy(from: actualBytes).remainder).remainder,
                           try splitLegacy(from: original).remainder)
            XCTAssertEqual(try Data(contentsOf: sidecar), sidecarBytes)
            let repeated = try await store.embedSavedMetadata(from: sidecar, in: embedded)
            XCTAssertEqual(repeated, embedded)
            XCTAssertEqual(try Data(contentsOf: embedded.url), actualBytes)
        }
    }

    func testSupplementalSlotSetUsesSidecarOwnershipAndKeepsEarlierReplayBytes() async throws {
        let embedded = dataset(20, "Embedded first") + dataset(20, "Embedded second")
        try await withJPEG(resources: resource(0x0404, data: embedded)) { image in
            let store = XMPStore()
            let sidecar = image.url.deletingPathExtension().appendingPathExtension("xmp")
            let initial = try await store.read(sidecar)
            let clear = try await store.apply(
                XMPPatch(iptc: [.supplementalCategories: .clear]), to: sidecar, expected: initial.version
            )
            XCTAssertEqual(clear.metadata.iptc[.supplementalCategories], .list([]))
            let slot = XMPPatch(supplementalCategoryEdits: [.first: .set("New first")])
            let changed = try await store.apply(slot, to: sidecar, expected: clear.version, inheritingKeywordsFrom: image)
            XCTAssertEqual(changed.metadata.iptc[.supplementalCategories], .list(["New first"]))
            let unchanged = try await store.apply(slot, to: sidecar, expected: changed.version, inheritingKeywordsFrom: image)
            XCTAssertEqual(unchanged, changed)
            let earlierWholeList = XMPPatch(iptc: [.supplementalCategories: .set(.list([" ", "Old second"]))])
            let replay = try XCTUnwrap(XMPStore.renderCopySidecar(
                earlierWholeList, sourceSidecar: sidecar, sourceImage: image.url, metadataReaderVersion: .creatorIdentityTemplateAppend
            ))
            XCTAssertEqual(try XMPPacket(replay).metadata().iptc[.supplementalCategories], .list(["Old second"]))
            let current = try XCTUnwrap(XMPStore.renderCopySidecar(
                earlierWholeList, sourceSidecar: sidecar, sourceImage: image.url
            ))
            XCTAssertEqual(try XMPPacket(current).metadata().iptc[.supplementalCategories], .list([" ", "Old second"]))

            try current.write(to: sidecar)
            let unrelated = XMPPatch(headline: .set("New headline"))
            let legacyRead = try XCTUnwrap(XMPStore.renderCopySidecar(
                unrelated, sourceSidecar: sidecar, sourceImage: image.url, metadataReaderVersion: .creatorIdentityTemplateAppend
            ))
            XCTAssertEqual(try XMPPacket(legacyRead).metadata().iptc[.supplementalCategories], .list(["", "Old second"]))
            let currentRead = try XCTUnwrap(XMPStore.renderCopySidecar(unrelated, sourceSidecar: sidecar, sourceImage: image.url))
            XCTAssertEqual(try XMPPacket(currentRead).metadata().iptc[.supplementalCategories], .list([" ", "Old second"]))
        }
    }

    func testSupplementalSlotsPadOnlySetsAndTrimOnlyNewlyClearedTrailingSlots() async throws {
        let cases: [([String], [SupplementalCategorySlot: XMPChange<String>], [String]?)] = [
            (["One"], [.second: .clear], nil),
            (["One"], [.third: .clear], nil),
            (["One"], [.second: .set("Two")], ["One", "Two"]),
            (["One"], [.third: .set("Three")], ["One", " ", "Three"]),
            (["One", "Two", "Three"], [.third: .clear], ["One", "Two"]),
            (["One", "Two", "Three", "Fourth"], [.third: .clear], ["One", "Two", " ", "Fourth"]),
            (["One", "Two", "Three", " "], [.third: .clear], ["One", "Two", " ", " "]),
            (["One", "Two", " "], [.third: .clear], nil),
            (["One", "Two", "Three"], [.second: .clear, .third: .clear], ["One"])
        ]
        for (baseline, edits, expected) in cases {
            let legacy = baseline.reduce(into: Data()) { $0.append(dataset(20, $1)) }
            try await withJPEG(resources: resource(0x0404, data: legacy)) { image in
                let sidecar = image.url.deletingPathExtension().appendingPathExtension("xmp")
                let patch = XMPPatch(supplementalCategoryEdits: edits)
                let output = try XMPStore.renderCopySidecar(patch, sourceSidecar: sidecar, sourceImage: image.url)
                if let expected {
                    let data = try XCTUnwrap(output)
                    XCTAssertEqual(try XMPPacket(data).metadata().iptc[.supplementalCategories], .list(expected))
                } else {
                    XCTAssertNil(output)
                }
                XCTAssertFalse(FileManager.default.fileExists(atPath: sidecar.path))
            }
        }
    }

    func testSupplementalSlotKeepsPhysicalEmptyLegacyPositions() async throws {
        let records = ["First", "", "Third", "Extra"]
        let legacy = records.reduce(into: Data()) { $0.append(dataset(20, $1)) }
        try await withJPEG(resources: resource(0x0404, data: legacy)) { image in
            let sidecar = image.url.deletingPathExtension().appendingPathExtension("xmp")
            let patch = XMPPatch(supplementalCategoryEdits: [.first: .set("New first")])
            let output = try XCTUnwrap(XMPStore.renderCopySidecar(patch, sourceSidecar: sidecar, sourceImage: image.url))
            XCTAssertEqual(try XMPPacket(output).metadata().iptc[.supplementalCategories],
                           .list(["New first", " ", "Third", "Extra"]))
            XCTAssertFalse(FileManager.default.fileExists(atPath: sidecar.path))
        }
    }

    func testSupplementalSlotSetKeepsWhitespaceOnlyPhysicalLegacyPositions() async throws {
        for blank in ["  ", "\t"] {
            let records = ["One", blank, "Three", "Fourth", "Fifth"]
            let charset = dataset(90, "\u{1b}%G", record: 1)
            let legacy = records.reduce(into: charset) { $0.append(dataset(20, $1)) }
            try await withJPEG(resources: resource(0x0404, data: legacy)) { image in
                let store = XMPStore()
                let sidecar = image.url.deletingPathExtension().appendingPathExtension("xmp")
                let original = try Data(contentsOf: image.url)
                let earlierRead = try XCTUnwrap(JPEGXMPLayout.readHeaderMetadata(
                    image.url, usesAuthoritativeLegacyFields: true, preservesSupplementalCategoryPositions: false
                ))
                XCTAssertEqual(earlierRead.legacy.iptc[.supplementalCategories], .list(records))

                let clearBlank = XMPPatch(supplementalCategoryEdits: [.second: .clear])
                XCTAssertNil(try XMPStore.renderCopySidecar(clearBlank, sourceSidecar: sidecar, sourceImage: image.url))
                let patch = XMPPatch(supplementalCategoryEdits: [.third: .set("New Three")])
                let expected: IPTCValue = .list(["One", " ", "New Three", "Fourth", "Fifth"])
                let output = try XCTUnwrap(XMPStore.renderCopySidecar(patch, sourceSidecar: sidecar, sourceImage: image.url))
                XCTAssertEqual(try XMPPacket(output).metadata().iptc[.supplementalCategories], expected)
                XCTAssertFalse(FileManager.default.fileExists(atPath: sidecar.path))

                let before = try await store.read(sidecar)
                let applied = try await store.apply(patch, to: sidecar, expected: before.version, inheritingKeywordsFrom: image)
                XCTAssertEqual(applied.metadata.iptc[.supplementalCategories], expected)
                XCTAssertEqual(try Data(contentsOf: image.url), original)
            }
        }
    }

    func testSupplementalSlotsRefuseAmbiguousLegacyAndQualifiedXMP() async throws {
        let legacy = resource(0x0404, data: dataset(20, "First")) + resource(0x0404, data: dataset(20, "Second"))
        let qualified = Data("""
        <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"
                 xmlns:photoshop="http://ns.adobe.com/photoshop/1.0/" xmlns:local="https://example.test/data/">
          <rdf:Description rdf:about="">
            <photoshop:SupplementalCategories><rdf:Bag><rdf:li local:qualifier="keep">First</rdf:li>
              <rdf:li>Second</rdf:li></rdf:Bag></photoshop:SupplementalCategories>
          </rdf:Description>
        </rdf:RDF>
        """.utf8)
        let xmpPayload = Data("http://ns.adobe.com/xap/1.0/\0".utf8) + qualified
        let xmpSegment = try JPEGTestFixture.segment(0xE1, payload: xmpPayload)
        for (resources, segments, expected): (Data?, [Data], XMPStoreError) in [
            (legacy, [], .unsupportedJPEG),
            (nil, [xmpSegment], .unsupportedProperty("photoshop:SupplementalCategories"))
        ] {
            try await withJPEG(segments: segments, resources: resources) { image in
                let original = try Data(contentsOf: image.url)
                let sidecar = image.url.deletingPathExtension().appendingPathExtension("xmp")
                let patch = XMPPatch(supplementalCategoryEdits: [.first: .set("New")])
                XCTAssertThrowsError(try XMPStore.renderCopySidecar(patch, sourceSidecar: sidecar, sourceImage: image.url)) {
                    XCTAssertEqual($0 as? XMPStoreError, expected)
                }
                XCTAssertEqual(try Data(contentsOf: image.url), original)
                XCTAssertFalse(FileManager.default.fileExists(atPath: sidecar.path))
            }
        }
    }

    func testSupplementalSlotsRefuseCompetingWholeListEdits() async throws {
        try await withJPEG { image in
            let store = XMPStore()
            let sidecar = image.url.deletingPathExtension().appendingPathExtension("xmp")
            let before = try await store.read(sidecar)
            let patch = XMPPatch(iptc: [.supplementalCategories: .clear], supplementalCategoryEdits: [.first: .set("New")])
            do {
                _ = try await store.apply(patch, to: sidecar, expected: before.version, inheritingKeywordsFrom: image)
                XCTFail("A slot edit cannot compete with a full category replacement")
            } catch let error as XMPStoreError {
                XCTAssertEqual(error, .unsupportedProperty("photoshop:SupplementalCategories"))
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: sidecar.path))
        }
    }

    func testRefusesLegacyTruncationAndUnmarkedNonASCIIWithoutPublishing() async throws {
        let unknown = Data([0x1c, 5, 200, 0, 1, 0xf1])
        let caption = dataset(120, "Old caption")
        for (iptc, replacement, reason) in [
            (caption, String(repeating: "a", count: 2_001), "caption"),
            (caption + unknown, "Zürich", "the JPEG character encoding")
        ] {
            try await withJPEG(resources: resource(0x0404, data: iptc)) { image in
                let original = try Data(contentsOf: image.url)
                let store = XMPStore()
                let before = try await store.readJPEG(image)
                do {
                    _ = try await store.embedJPEG(XMPPatch(caption: .set(replacement)), in: image, expected: before.version)
                    XCTFail("Expected an invalid legacy replacement to fail before publication")
                } catch let error as XMPStoreError {
                    XCTAssertEqual(error, .unsupportedLegacyIPTC(reason))
                }
                XCTAssertTrue(image.isCurrent())
                XCTAssertEqual(try Data(contentsOf: image.url), original)
                try assertDirectoryContainsOnlyJPEG(image.url)
            }
        }
    }

    func testDeclaresUTF8EvenWhenTheExistingLegacyCaptionHasMatchingBytes() async throws {
        let legacy = dataset(120, "Zürich") + dataset(10, "2")
        try await withJPEG(resources: resource(0x0404, data: legacy)) { image in
            let store = XMPStore()
            let before = try await store.readJPEG(image)
            let patch = XMPPatch(caption: .set("Zürich"))
            let first = try await store.embedJPEG(patch, in: image, expected: before.version)
            let expectedIIM = dataset(90, "\u{1b}%G", record: 1) + legacy
            let updated = try Data(contentsOf: image.url)
            XCTAssertEqual(try splitLegacy(from: updated).payload, Self.photoshopIdentifier + resource(0x0404, data: expectedIIM))

            let repeated = try await store.embedJPEG(patch, in: first.image, expected: first.snapshot.version)
            XCTAssertEqual(repeated.image, first.image)
            XCTAssertEqual(try Data(contentsOf: image.url), updated)
        }
    }

    func testRefusesAnAmbiguousLegacyContainerBeforeAnEditorialWrite() async throws {
        let duplicateSegment = try JPEGTestFixture.segment(
            0xED, payload: Self.photoshopIdentifier + resource(0x0404, data: dataset(120, "Other caption"))
        )
        try await withJPEG(segments: [duplicateSegment], resources: resource(0x0404, data: dataset(120, "One caption"))) { image in
            let original = try Data(contentsOf: image.url)
            let store = XMPStore()
            let before = try await store.readJPEG(image)
            do {
                _ = try await store.embedJPEG(XMPPatch(caption: .set("Safe caption")), in: image, expected: before.version)
                XCTFail("Expected a duplicate legacy container to block the editorial edit")
            } catch let error as XMPStoreError {
                XCTAssertEqual(error, .unsupportedJPEG)
            }
            XCTAssertEqual(try Data(contentsOf: image.url), original)
            try assertDirectoryContainsOnlyJPEG(image.url)
        }
    }

    func testPhotoshopXMPBlocksChangedRatingAndLabelWithoutBlockingAnExactNoOp() async throws {
        func packet(rating: Int, label: String) -> Data {
            Data("""
            <x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
              <rdf:Description rdf:about="" xmlns:xmp="http://ns.adobe.com/xap/1.0/" xmp:Rating="\(rating)" xmp:Label="\(label)"/>
            </rdf:RDF></x:xmpmeta>
            """.utf8)
        }
        let standardPacket = try JPEGTestFixture.xmpSegment(packet(rating: 2, label: "Blue"))
        let competingXMP = resource(0x0424, data: packet(rating: 3, label: "Yellow"))
        let otherResource = resource(0x0404, data: dataset(120, "Legacy caption"))
        try await withJPEG(segments: [standardPacket], resources: otherResource + competingXMP) { image in
            let original = try Data(contentsOf: image.url)
            let store = XMPStore()
            let before = try await store.readJPEG(image)
            XCTAssertEqual(before.metadata.rating, 2)
            XCTAssertEqual(before.metadata.label, "Blue")
            let noOp = try await store.embedJPEG(XMPPatch(rating: .set(2), label: .set("Blue")),
                                                in: image, expected: before.version)
            XCTAssertEqual(noOp.image, image)
            for patch in [XMPPatch(rating: .set(5)), XMPPatch(label: .set("Red"))] {
                do {
                    _ = try await store.embedJPEG(patch, in: image, expected: before.version)
                    XCTFail("Expected the competing Photoshop XMP packet to block the change")
                } catch let error as XMPStoreError {
                    XCTAssertEqual(error, .unsupportedJPEG)
                }
            }
            XCTAssertEqual(try Data(contentsOf: image.url), original)
            XCTAssertTrue(image.isCurrent())
            try assertDirectoryContainsOnlyJPEG(image.url)
        }

        try await withJPEG(resources: competingXMP) { image in
            let original = try Data(contentsOf: image.url)
            let store = XMPStore()
            let before = try await store.readJPEG(image)
            XCTAssertNil(before.metadata.rating)
            do {
                _ = try await store.embedJPEG(XMPPatch(rating: .set(5)), in: image, expected: before.version)
                XCTFail("Expected the Photoshop XMP packet to prevent creation of a competing APP1 packet")
            } catch let error as XMPStoreError {
                XCTAssertEqual(error, .unsupportedJPEG)
            }
            XCTAssertEqual(try Data(contentsOf: image.url), original)
            XCTAssertTrue(image.isCurrent())
        }
    }

    func testPatchesExistingPacketWhilePreservingUnknownFieldsAndQualifiers() async throws {
        let packet = Data("""
            <x:xmpmeta xmlns:x="adobe:ns:meta/">
              <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
                <rdf:Description rdf:about="" xmlns:desk="urn:frame-review:test:desk" xmlns:dc="http://purl.org/dc/elements/1.1/"
                  xmlns:xmp="http://ns.adobe.com/xap/1.0/" xmp:Rating="2" xmp:Label="Desk &amp; café" desk:Opaque="Preserve">
                  <dc:description><rdf:Alt><rdf:li xml:lang="x-default">Draft</rdf:li><rdf:li xml:lang="fr">garder</rdf:li></rdf:Alt></dc:description>
                  <desk:Property rdf:parseType="Resource"><desk:Code>Opaque field</desk:Code></desk:Property>
                </rdf:Description>
              </rdf:RDF>
            </x:xmpmeta>
            """.utf8)
        try await withJPEG(segments: [JPEGTestFixture.xmpSegment(packet + Data([0]))]) { image in
            let original = try splitXMP(from: Data(contentsOf: image.url))
            let store = XMPStore()
            let baseline = try await store.readJPEG(image)
            XCTAssertEqual(baseline.metadata.label, "Desk & café")
            XCTAssertEqual(baseline.metadata.caption, "Draft")
            let result = try await store.embedJPEG(
                XMPPatch(rating: .set(5), caption: .set("Final")), in: image, expected: baseline.version
            )
            XCTAssertEqual(result.snapshot.metadata.label, "Desk & café")
            XCTAssertEqual(result.snapshot.metadata.rating, 5)
            XCTAssertEqual(result.snapshot.metadata.caption, "Final")
            let rewritten = try splitXMP(from: Data(contentsOf: image.url))
            XCTAssertEqual(try splitLegacy(from: rewritten.remainder).remainder, try splitLegacy(from: original.remainder).remainder)
            XCTAssertEqual(rewritten.packet.last, 0)
            let document = try XMLDocument(data: rewritten.packet.dropLast(), options: [.nodeLoadExternalEntitiesNever])
            XCTAssertEqual(try document.nodes(forXPath: "//@*[local-name() = 'Opaque']").first?.stringValue, "Preserve")
            XCTAssertEqual(try document.nodes(forXPath: "//*[local-name() = 'Code']").first?.stringValue, "Opaque field")
            XCTAssertEqual(try document.nodes(forXPath: "//*[@xml:lang = 'fr']").first?.stringValue, "garder")
            try assertDirectoryContainsOnlyJPEG(image.url)
        }
    }

    func testStaleJPEGVersionCannotOverwriteExternalLabel() async throws {
        try await withJPEG { image in
            let writer = XMPStore()
            let original = try await writer.readJPEG(image)
            let external = try await XMPStore().embedJPEG(
                XMPPatch(label: .set("External")), in: image, expected: original.version
            )
            let externalBytes = try Data(contentsOf: image.url)
            do {
                _ = try await writer.embedJPEG(XMPPatch(label: .clear), in: external.image, expected: original.version)
                XCTFail("Expected a conflict for the stale XMP version")
            } catch let error as XMPStoreError {
                XCTAssertEqual(error, .conflict)
            }
            let persisted = try await writer.readJPEG(external.image)
            XCTAssertEqual(persisted, external.snapshot)
            XCTAssertEqual(persisted.metadata.label, "External")
            XCTAssertEqual(try Data(contentsOf: image.url), externalBytes)
            try assertDirectoryContainsOnlyJPEG(image.url)
        }
    }

    func testEmbedsSavedSidecarWithoutAnExplicitOriginalReadAndKeepsExactNoOps() async throws {
        try await withJPEG { image in
            let sidecar = image.url.deletingPathExtension().appendingPathExtension("xmp")
            let store = XMPStore()
            let refusingPublication = XMPStore(beforePublish: { throw XMPStoreError.conflict })
            let bytes = try Data(contentsOf: image.url)
            let missing = try await store.read(sidecar)
            let untouched = try await refusingPublication.embedSavedMetadata(from: sidecar, in: image)
            XCTAssertEqual(untouched, image)
            XCTAssertEqual(try Data(contentsOf: image.url), bytes)

            let saved = try await store.apply(
                XMPPatch(rating: .set(4), label: .clear, caption: .set("Saved caption"),
                         keywords: .replace(["assignment"]), iptc: [.contactEmail: .set(.text("desk@example.test"))]),
                to: sidecar, expected: missing.version
            )
            let sidecarBytes = try Data(contentsOf: sidecar)
            let updated = try await store.embedSavedMetadata(from: sidecar, in: image)
            XCTAssertNotEqual(updated, image)
            let embedded = try await store.readJPEG(updated)
            XCTAssertEqual(embedded.metadata, saved.metadata)
            XCTAssertTrue(embedded.hasExplicitLabel)
            XCTAssertTrue(embedded.hasExplicitKeywords)
            let rewritten = try Data(contentsOf: image.url)
            let unchanged = try await refusingPublication.embedSavedMetadata(from: sidecar, in: updated)
            XCTAssertEqual(unchanged, updated)
            XCTAssertEqual(try Data(contentsOf: image.url), rewritten)
            XCTAssertEqual(try Data(contentsOf: sidecar), sidecarBytes)
        }
    }

    func testSavedMetadataEmbeddingRefusesMalformedEditorialFieldsWithoutWriting() async throws {
        let fixtures: [(property: String, shorthand: String, xml: String, xpath: String, values: [String])] = [
            ("dc:title", "", "<dc:title><rdf:Seq><rdf:li>Wrong title container</rdf:li></rdf:Seq></dc:title>",
             "//*[local-name()='title']/*[local-name()='Seq']/*[local-name()='li']", ["Wrong title container"]),
            ("photoshop:City", "photoshop:City=\"Shorthand city\"", "<photoshop:City>Element city</photoshop:City>",
             "//@*[local-name()='City'] | //*[local-name()='City']", ["Element city", "Shorthand city"]),
            ("Iptc4xmpExt:LocationShown", "",
             "<Iptc4xmpExt:LocationShown><rdf:Alt><rdf:li>Wrong location container</rdf:li></rdf:Alt></Iptc4xmpExt:LocationShown>",
             "//*[local-name()='LocationShown']/*[local-name()='Alt']/*[local-name()='li']", ["Wrong location container"])
        ]
        for fixture in fixtures {
            try await withJPEG { image in
                let sidecar = image.url.deletingPathExtension().appendingPathExtension("xmp")
                let saved = Data("""
                <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
                  <rdf:Description rdf:about="" xmlns:dc="http://purl.org/dc/elements/1.1/"
                    xmlns:photoshop="http://ns.adobe.com/photoshop/1.0/"
                    xmlns:Iptc4xmpExt="http://iptc.org/std/Iptc4xmpExt/2008-02-29/"
                    photoshop:Headline="Do not embed a partial result" \(fixture.shorthand)>
                    \(fixture.xml)
                  </rdf:Description>
                </rdf:RDF>
                """.utf8)
                try saved.write(to: sidecar)
                let original = try Data(contentsOf: image.url)
                let store = XMPStore()
                let before = try await store.read(sidecar)
                XCTAssertEqual(before.metadata.headline, "Do not embed a partial result")

                do {
                    _ = try await store.embedSavedMetadata(from: sidecar, in: image)
                    XCTFail("Expected Embed Saved Metadata to refuse \(fixture.property)")
                } catch let error as XMPStoreError {
                    XCTAssertEqual(error, .unsupportedProperty(fixture.property))
                }
                XCTAssertTrue(image.isCurrent())
                XCTAssertEqual(try Data(contentsOf: image.url), original)
                XCTAssertEqual(try Data(contentsOf: sidecar), saved)
                let names = try FileManager.default.contentsOfDirectory(atPath: image.url.deletingLastPathComponent().path)
                XCTAssertEqual(Set(names), [image.url.lastPathComponent, sidecar.lastPathComponent])

                let edited = try await store.apply(
                    XMPPatch(credit: .set("Independent credit")), to: sidecar, expected: before.version
                )
                XCTAssertEqual(edited.metadata.headline, before.metadata.headline)
                XCTAssertEqual(edited.metadata.credit, "Independent credit")
                let document = try XMLDocument(contentsOf: sidecar, options: [.nodeLoadExternalEntitiesNever])
                let values = try document.nodes(forXPath: fixture.xpath).compactMap(\.stringValue).sorted()
                XCTAssertEqual(values, fixture.values)
                XCTAssertEqual(try Data(contentsOf: image.url), original)
            }
        }
    }

    func testSavedMetadataEmbeddingRefusesToFlattenUnrepresentableLocationMembers() async throws {
        let members = [
            ("<qa:AssignmentCode>EXT-410</qa:AssignmentCode>", "Iptc4xmpExt:LocationShown"),
            ("<Iptc4xmpExt:LocationName><rdf:Alt/></Iptc4xmpExt:LocationName>", "Iptc4xmpExt:LocationName")
        ]
        for (member, field) in members {
            try await withJPEG { image in
                let sidecar = image.url.deletingPathExtension().appendingPathExtension("xmp")
                let original = try Data(contentsOf: image.url)
                let saved = Data("""
                <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
                  <rdf:Description rdf:about="" xmlns:Iptc4xmpExt="http://iptc.org/std/Iptc4xmpExt/2008-02-29/"
                    xmlns:qa="urn:frame-review:fixture">
                    <Iptc4xmpExt:LocationShown><rdf:Bag><rdf:li rdf:parseType="Resource">
                      <Iptc4xmpExt:City>Cambridge</Iptc4xmpExt:City>
                      \(member)
                    </rdf:li></rdf:Bag></Iptc4xmpExt:LocationShown>
                  </rdf:Description>
                </rdf:RDF>
                """.utf8)
                try saved.write(to: sidecar)
                let store = XMPStore()
                let before = try await store.read(sidecar)
                XCTAssertEqual(before.metadata.iptc[.locationsShown], .records([
                    IPTCRecord(fields: [.locationCity: .text("Cambridge")])
                ]))

                do {
                    _ = try await store.embedSavedMetadata(from: sidecar, in: image)
                    XCTFail("Expected Embed Saved Metadata to refuse a partial location row")
                } catch let error as XMPStoreError {
                    XCTAssertEqual(error, .unsupportedProperty(field))
                }
                XCTAssertTrue(image.isCurrent())
                XCTAssertEqual(try Data(contentsOf: image.url), original)
                XCTAssertEqual(try Data(contentsOf: sidecar), saved)
            }
        }
    }

    func testSavedLanguageAlternativesReplaceMatchingLanguagesAndKeepOtherImageLanguages() async throws {
        let previous = languagePacket("""
            <dc:description><rdf:Alt>
              <rdf:li xml:lang="x-default">Old caption</rdf:li><rdf:li xml:lang="fr-CA">Old French</rdf:li>
              <rdf:li xml:lang="es" qa:credit="Image desk">Image Spanish</rdf:li>
            </rdf:Alt></dc:description>
            <dc:title><rdf:Alt><rdf:li xml:lang="x-default">Old title</rdf:li></rdf:Alt></dc:title>
            """)
        let saved = languagePacket("""
            <dc:description><rdf:Alt>
              <rdf:li xml:lang="x-default">New caption</rdf:li><rdf:li xml:lang="FR-ca">New French</rdf:li>
              <rdf:li xml:lang="de">New German</rdf:li>
            </rdf:Alt></dc:description>
            <dc:title><rdf:Alt>
              <rdf:li xml:lang="fr">French title</rdf:li><rdf:li xml:lang="X-DEFAULT">New title</rdf:li>
            </rdf:Alt></dc:title>
            """)
        let oldIIM = resource(0x0404, data: dataset(5, "Old title") + dataset(120, "Old caption"))
        try await withJPEG(segments: [JPEGTestFixture.xmpSegment(previous)], resources: oldIIM) { image in
            let source = image.url.deletingPathExtension().appendingPathExtension("xmp")
            try saved.write(to: source)
            let originalImage = try Data(contentsOf: image.url)
            let store = XMPStore()
            let updated = try await store.embedSavedMetadata(from: source, in: image)
            XCTAssertNotEqual(updated, image)
            let updatedBytes = try Data(contentsOf: image.url)
            let updatedXMP = try splitXMP(from: updatedBytes)
            XCTAssertEqual(try languageValues("description", packet: updatedXMP.packet), [
                "x-default": "New caption", "fr-ca": "New French", "es": "Image Spanish", "de": "New German"
            ])
            XCTAssertEqual(try languageValues("title", packet: updatedXMP.packet), [
                "x-default": "New title", "fr": "French title"
            ])
            let document = try XMLDocument(data: updatedXMP.packet)
            let firstTitleLanguage = try document.nodes(forXPath: "//*[local-name()='title']/*[local-name()='Alt']/*[1]/@xml:lang")
            XCTAssertEqual(firstTitleLanguage.first?.stringValue, "x-default")
            let credit = try document.nodes(forXPath: "//*[@xml:lang='es']/@*[local-name()='credit']")
            XCTAssertEqual(credit.compactMap(\.stringValue), ["Image desk"])
            let originalXMP = try splitXMP(from: originalImage)
            XCTAssertEqual(try splitLegacy(from: updatedXMP.remainder).remainder,
                           try splitLegacy(from: originalXMP.remainder).remainder)
            XCTAssertEqual(try splitLegacy(from: updatedXMP.remainder).payload,
                           Self.photoshopIdentifier + resource(0x0404, data: dataset(5, "New title") + dataset(120, "New caption")))
            let refusingPublication = XMPStore(beforePublish: { throw XMPStoreError.conflict })
            let repeated = try await refusingPublication.embedSavedMetadata(from: source, in: updated)
            XCTAssertEqual(repeated, updated)
            XCTAssertEqual(try Data(contentsOf: image.url), updatedBytes)
            XCTAssertEqual(try Data(contentsOf: source), saved)
        }
    }

    func testSavedDefaultlessAndEmptyLanguagesSuppressOldDefaultAndLegacyValues() async throws {
        let previous = languagePacket("""
            <dc:description><rdf:Alt>
              <rdf:li xml:lang="x-default">Old caption</rdf:li><rdf:li xml:lang="es">Image Spanish</rdf:li>
            </rdf:Alt></dc:description>
            <dc:title><rdf:Alt><rdf:li xml:lang="x-default">Old title</rdf:li></rdf:Alt></dc:title>
            """)
        let saved = languagePacket("""
            <dc:description><rdf:Alt><rdf:li xml:lang="fr">French only</rdf:li></rdf:Alt></dc:description>
            <dc:title><rdf:Alt/></dc:title>
            """)
        let previousIIM = dataset(5, "Old title") + dataset(25, "Keep keyword") + dataset(120, "Old caption")
        try await withJPEG(segments: [JPEGTestFixture.xmpSegment(previous)], resources: resource(0x0404, data: previousIIM)) { image in
            let source = image.url.deletingPathExtension().appendingPathExtension("xmp")
            try saved.write(to: source)
            let store = XMPStore()
            let updated = try await store.embedSavedMetadata(from: source, in: image)
            let bytes = try Data(contentsOf: updated.url)
            let split = try splitXMP(from: bytes)
            XCTAssertEqual(try languageValues("description", packet: split.packet), ["es": "Image Spanish", "fr": "French only"])
            XCTAssertEqual(try languageValues("title", packet: split.packet), [:])
            let document = try XMLDocument(data: split.packet)
            XCTAssertEqual(try document.nodes(forXPath: "//*[local-name()='title']/*[local-name()='Alt']").count, 1)
            XCTAssertEqual(try splitLegacy(from: split.remainder).payload,
                           Self.photoshopIdentifier + resource(0x0404, data: dataset(25, "Keep keyword")))
            let reviewed = try await store.readEmbedded(updated.url)
            XCTAssertNil(reviewed.caption)
            XCTAssertNil(reviewed.iptc[.objectTitle])
            let refusingPublication = XMPStore(beforePublish: { throw XMPStoreError.conflict })
            let repeated = try await refusingPublication.embedSavedMetadata(from: source, in: updated)
            XCTAssertEqual(repeated, updated)
            XCTAssertEqual(try Data(contentsOf: updated.url), bytes)
            XCTAssertEqual(try Data(contentsOf: source), saved)
        }
    }

    func testSavedDuplicateOrQualifiedLanguageAlternativesRefuseLossyProjection() async throws {
        for entries in [
            #"<rdf:li xml:lang="fr">First</rdf:li><rdf:li xml:lang="FR">Second</rdf:li>"#,
            #"<rdf:li xml:lang="fr" qa:credit="Author">French</rdf:li>"#
        ] {
            try await withJPEG { image in
                let source = image.url.deletingPathExtension().appendingPathExtension("xmp")
                let saved = languagePacket("<dc:description><rdf:Alt>\(entries)</rdf:Alt></dc:description>")
                try saved.write(to: source)
                let original = try Data(contentsOf: image.url)
                do {
                    _ = try await XMPStore().embedSavedMetadata(from: source, in: image)
                    XCTFail("Expected lossless embedding to reject unsupported alternatives")
                } catch let error as XMPStoreError {
                    XCTAssertEqual(error, .unsupportedProperty("dc:description"))
                }
                XCTAssertEqual(try Data(contentsOf: image.url), original)
                XCTAssertEqual(try Data(contentsOf: source), saved)
            }
        }
    }

    func testSavedEmbeddingRefusesToDiscardQualifiersOnModeledSourceFields() async throws {
        let fields = [
            (#"<photoshop:Headline qa:agency="Desk">News</photoshop:Headline>"#, "photoshop:Headline"),
            (#"<photoshop:City qa:agency="Desk">Cambridge</photoshop:City>"#, "photoshop:City"),
            (#"<dc:subject><rdf:Bag><rdf:li qa:agency="Desk">Assignment</rdf:li></rdf:Bag></dc:subject>"#, "dc:subject"),
            ("""
                <Iptc4xmpCore:CreatorContactInfo rdf:parseType="Resource">
                  <Iptc4xmpCore:CiAdrCity>Cambridge</Iptc4xmpCore:CiAdrCity><qa:StudioID>Desk 42</qa:StudioID>
                </Iptc4xmpCore:CreatorContactInfo>
                """, "Iptc4xmpCore:CreatorContactInfo")
        ]
        for (property, field) in fields {
            try await withJPEG { image in
                let sidecar = image.url.deletingPathExtension().appendingPathExtension("xmp")
                let source = languagePacket(property)
                try source.write(to: sidecar)
                let original = try Data(contentsOf: image.url)
                do {
                    _ = try await XMPStore().embedSavedMetadata(from: sidecar, in: image)
                    XCTFail("Expected an unsupported field before publication")
                } catch let error as XMPStoreError {
                    XCTAssertEqual(error, .unsupportedProperty(field))
                }
                XCTAssertEqual(try Data(contentsOf: image.url), original)
                XCTAssertEqual(try Data(contentsOf: sidecar), source)
            }
        }
    }

    func testSavedEmbeddingRefusesCommentsAndEntriesTheWriterWouldDiscard() async throws {
        let fields: [(property: String, field: String)] = [
            ("""
                <Iptc4xmpExt:LocationShown><rdf:Bag><rdf:li rdf:parseType="Resource">
                  <Iptc4xmpExt:City>Cambridge<!-- Desk comment --></Iptc4xmpExt:City>
                </rdf:li></rdf:Bag></Iptc4xmpExt:LocationShown>
                """, "Iptc4xmpExt:City"),
            ("""
                <Iptc4xmpExt:LocationShown><rdf:Bag><rdf:li rdf:parseType="Resource">
                  <Iptc4xmpExt:LocationName><rdf:Alt><rdf:li xml:lang="x-default">Bridge<!-- Desk comment --></rdf:li></rdf:Alt></Iptc4xmpExt:LocationName>
                </rdf:li></rdf:Bag></Iptc4xmpExt:LocationShown>
                """, "Iptc4xmpExt:LocationName"),
            ("""
                <Iptc4xmpCore:CreatorContactInfo><rdf:Description rdf:parseType="Literal">
                  <Iptc4xmpCore:CiAdrCity>Cambridge</Iptc4xmpCore:CiAdrCity>
                </rdf:Description></Iptc4xmpCore:CreatorContactInfo>
                """, "Iptc4xmpCore:CreatorContactInfo"),
            ("""
                <Iptc4xmpExt:LocationShown><rdf:Bag>
                  <rdf:li rdf:parseType="Resource"><Iptc4xmpExt:City>Cambridge</Iptc4xmpExt:City></rdf:li>
                  <rdf:li rdf:parseType="Resource"/>
                </rdf:Bag></Iptc4xmpExt:LocationShown>
                """, "Iptc4xmpExt:LocationShown"),
            (#"<dc:subject><rdf:Bag><rdf:li>Assignment</rdf:li><rdf:li/></rdf:Bag></dc:subject>"#, "dc:subject"),
            ("""
                <photoshop:SupplementalCategories><rdf:Bag><rdf:li>Sports</rdf:li><rdf:li>   </rdf:li></rdf:Bag></photoshop:SupplementalCategories>
                """, "photoshop:SupplementalCategories")
        ]
        for (property, field) in fields {
            let existing = languagePacket(property)
            try await withJPEG(segments: [JPEGTestFixture.xmpSegment(existing)]) { image in
                let sidecar = image.url.deletingPathExtension().appendingPathExtension("xmp")
                let source = languagePacket(property + "<photoshop:Headline>Updated headline</photoshop:Headline>")
                try source.write(to: sidecar)
                let original = try Data(contentsOf: image.url)
                let store = XMPStore()
                let saved = try await store.read(sidecar)
                XCTAssertEqual(saved.metadata.headline, "Updated headline")
                do {
                    _ = try await store.embedSavedMetadata(from: sidecar, in: image)
                    XCTFail("Expected Embed Saved Metadata to refuse \(field)")
                } catch let error as XMPStoreError {
                    XCTAssertEqual(error, .unsupportedProperty(field))
                }
                XCTAssertTrue(image.isCurrent())
                XCTAssertEqual(try Data(contentsOf: image.url), original)
                XCTAssertEqual(try Data(contentsOf: sidecar), source)
            }
        }
    }

    func testSavedEmbeddingAcceptsAnExplicitlyEmptyStructuredList() async throws {
        let previous = languagePacket("""
            <Iptc4xmpExt:LocationShown><rdf:Bag>
              <rdf:li rdf:parseType="Resource"><Iptc4xmpExt:City>Cambridge</Iptc4xmpExt:City></rdf:li>
            </rdf:Bag></Iptc4xmpExt:LocationShown>
            """)
        try await withJPEG(segments: [JPEGTestFixture.xmpSegment(previous)]) { image in
            let sidecar = image.url.deletingPathExtension().appendingPathExtension("xmp")
            let cleared = languagePacket("<Iptc4xmpExt:LocationShown><rdf:Bag/></Iptc4xmpExt:LocationShown>")
            try cleared.write(to: sidecar)
            let store = XMPStore()
            let updated = try await store.embedSavedMetadata(from: sidecar, in: image)
            let readback = try await store.readJPEG(updated)
            XCTAssertEqual(readback.metadata.iptc[.locationsShown], .records([]))
            let denyingPublication = XMPStore(beforePublish: { throw XMPStoreError.conflict })
            let repeated = try await denyingPublication.embedSavedMetadata(from: sidecar, in: updated)
            XCTAssertEqual(repeated, updated)
            XCTAssertEqual(try Data(contentsOf: sidecar), cleared)
        }
    }

    private func languagePacket(_ properties: String) -> Data {
        Data("""
            <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
              <rdf:Description rdf:about="" xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:qa="https://example.test/qa"
                xmlns:photoshop="http://ns.adobe.com/photoshop/1.0/" xmlns:Iptc4xmpCore="http://iptc.org/std/Iptc4xmpCore/1.0/xmlns/"
                xmlns:Iptc4xmpExt="http://iptc.org/std/Iptc4xmpExt/2008-02-29/">
                \(properties)
              </rdf:Description>
            </rdf:RDF>
            """.utf8)
    }

    private func languageValues(_ field: String, packet: Data) throws -> [String: String] {
        let document = try XMLDocument(data: packet)
        let items = try document.nodes(forXPath: "//*[local-name()='\(field)']/*[local-name()='Alt']/*[local-name()='li']")
        var result: [String: String] = [:]
        for item in items {
            let language = try XCTUnwrap((item as? XMLElement)?.attribute(forName: "xml:lang")?.stringValue)
            XCTAssertNil(result.updateValue(item.stringValue ?? "", forKey: language.lowercased()))
        }
        return result
    }

    func testCaptureBylinePreservesJPEGAuthorsWithDedicatedAndLegacySidecars() async throws {
        let byline = try JPEGTestFixture.xmpSegment(bylinePacket(["Ada", "Bea"]))
        for legacy in [false, true] {
            try await withJPEG(segments: [byline]) { image in
                let store = XMPStore()
                let original = try Data(contentsOf: image.url)
                let sidecar = (legacy ? image.url.deletingPathExtension() : image.url).appendingPathExtension("xmp")
                if legacy {
                    _ = try await store.apply(XMPPatch(rating: .set(3)), to: sidecar, expected: .missing)
                }
                var photos: [PhotoCapture] = []
                for try await scan in PhotoLibrary.scan(image.url.deletingLastPathComponent()) where scan.isComplete {
                    photos = scan.captures
                }
                let capture = try XCTUnwrap(photos.first)
                let selected = try XCTUnwrap(capture.reviewSidecar)
                XCTAssertEqual(PhotoLibrary.canonicalPath(for: selected), PhotoLibrary.canonicalPath(for: sidecar))
                // Use both deferred and prepared sidecar writes.
                let order: MetadataReadOrder = legacy ? .rawSidecarJPEG : .default
                do {
                    let clear = try await store.planCaptureWrite(XMPPatch(creator: .clear), to: capture,
                                                                 policy: .sidecar, readOrder: order)
                    _ = try await store.applyCaptureSidecar(clear)
                    XCTFail("A primary byline clear must protect the second author.")
                } catch {
                    let cause = (error as? XMPSidecarWriteFailure)?.underlyingError ?? error
                    XCTAssertEqual(cause as? XMPStoreError, .unsupportedLegacyIPTC("creator"))
                }
                let edit = try await store.planCaptureWrite(XMPPatch(creator: .set("Edited")), to: capture,
                                                            policy: .sidecar, readOrder: order)
                _ = try await store.applyCaptureSidecar(edit)
                XCTAssertEqual(try authorNames(in: Data(contentsOf: sidecar)), ["Edited", "Bea"])
                XCTAssertEqual(try Data(contentsOf: image.url), original)
            }
        }
    }

    func testInspectorAndEmbedKeepLegacyJPEGCoauthorAndTitles() async throws {
        let newFirst = "Edited First Author"
        let authors = [newFirst, "Second Author"]
        let retained = dataset(85, "Staff") + extendedDataset(80, authors[1])
            + extendedDataset(85, "Contributor") + dataset(90, "Independent City")
        let originalResources = resource(0x0404, data: dataset(80, "First Author") + retained)
        try await withJPEG(resources: originalResources) { image in
            let store = XMPStore()
            let sidecar = image.url.deletingPathExtension().appendingPathExtension("xmp")
            let original = try Data(contentsOf: image.url)
            let before = try await store.read(sidecar)
            _ = try await store.apply(XMPPatch(creator: .set(newFirst)), to: sidecar,
                                      expected: before.version, sourceFiles: [image])
            let sidecarBytes = try Data(contentsOf: sidecar)
            XCTAssertEqual(try authorNames(in: sidecarBytes), authors)
            XCTAssertEqual(try Data(contentsOf: image.url), original)

            let updated = try await store.embedSavedMetadata(from: sidecar, in: image, sourceFiles: [image])
            let edited = try Data(contentsOf: image.url)
            let xmp = try splitXMP(from: edited)
            XCTAssertEqual(try authorNames(in: xmp.packet), authors)
            XCTAssertEqual(try splitLegacy(from: edited).payload,
                           Self.photoshopIdentifier + resource(0x0404, data: dataset(80, newFirst) + retained))
            XCTAssertEqual(try splitLegacy(from: xmp.remainder).remainder,
                           try splitLegacy(from: original).remainder)
            XCTAssertEqual(try Data(contentsOf: sidecar), sidecarBytes)
            let repeated = try await store.embedSavedMetadata(from: sidecar, in: updated, sourceFiles: [updated])
            XCTAssertEqual(repeated.revision, updated.revision)
        }
    }

    func testEmbedSingleNameSidecarKeepsLegacyJPEGCoauthorAndTitles() async throws {
        let newFirst = "Edited First Author"
        let authors = [newFirst, "Second Author"]
        let retained = dataset(85, "Staff") + extendedDataset(80, authors[1]) + extendedDataset(85, "Contributor")
        let resources = resource(0x0404, data: dataset(80, "First Author") + retained)
        try await withJPEG(resources: resources) { image in
            let sidecar = image.url.deletingPathExtension().appendingPathExtension("xmp")
            let sidecarBytes = bylinePacket([newFirst])
            try sidecarBytes.write(to: sidecar)

            _ = try await XMPStore().embedSavedMetadata(from: sidecar, in: image)
            let data = try Data(contentsOf: image.url)
            XCTAssertEqual(try authorNames(in: splitXMP(from: data).packet), authors)
            XCTAssertEqual(try splitLegacy(from: data).payload,
                           Self.photoshopIdentifier + resource(0x0404, data: dataset(80, newFirst) + retained))
            XCTAssertEqual(try Data(contentsOf: sidecar), sidecarBytes)
        }
    }

    func testInspectorAndEmbedKeepTheStoredXMPCoauthorAndSeparateLegacyTitles() async throws {
        let newFirst = "Edited First Author"
        let storedAuthors = ["Stored First Author", "Stored Second Author"]
        let retained = dataset(85, "Staff") + extendedDataset(80, "Legacy Second Author")
            + extendedDataset(85, "Contributor")
        let resources = resource(0x0404, data: dataset(80, "Legacy First Author") + retained)
        try await withJPEG(segments: [JPEGTestFixture.xmpSegment(bylinePacket(storedAuthors))], resources: resources) { image in
            let sidecar = image.url.deletingPathExtension().appendingPathExtension("xmp")
            let store = XMPStore()
            let before = try await store.read(sidecar)
            _ = try await store.apply(XMPPatch(creator: .set(newFirst)), to: sidecar,
                                      expected: before.version, sourceFiles: [image])
            let sidecarBytes = try Data(contentsOf: sidecar)
            let expected = [newFirst, storedAuthors[1]]
            XCTAssertEqual(try authorNames(in: sidecarBytes), expected)

            let updated = try await store.embedSavedMetadata(from: sidecar, in: image)
            let data = try Data(contentsOf: image.url)
            XCTAssertEqual(try authorNames(in: splitXMP(from: data).packet), expected)
            XCTAssertEqual(try splitLegacy(from: data).payload,
                           Self.photoshopIdentifier + resource(0x0404, data: dataset(80, newFirst) + retained))
            XCTAssertEqual(try Data(contentsOf: sidecar), sidecarBytes)
            let repeated = try await store.embedSavedMetadata(from: sidecar, in: updated)
            XCTAssertEqual(repeated.revision, updated.revision)
        }
    }

    func testExplicitEmptyEmbeddedCreatorDoesNotInheritLegacyCoauthors() async throws {
        let newFirst = "Edited First Author"
        let retained = extendedDataset(80, "Legacy Second Author") + extendedDataset(85, "Contributor")
        let resources = resource(0x0404, data: dataset(80, "Legacy First Author") + retained)
        try await withJPEG(segments: [JPEGTestFixture.xmpSegment(bylinePacket([]))], resources: resources) { image in
            let sidecar = image.url.deletingPathExtension().appendingPathExtension("xmp")
            let store = XMPStore()
            let before = try await store.read(sidecar)
            _ = try await store.apply(XMPPatch(creator: .set(newFirst)), to: sidecar,
                                      expected: before.version, sourceFiles: [image])
            XCTAssertEqual(try authorNames(in: Data(contentsOf: sidecar)), [newFirst])
            _ = try await store.embedSavedMetadata(from: sidecar, in: image)
            let data = try Data(contentsOf: image.url)
            XCTAssertEqual(try authorNames(in: splitXMP(from: data).packet), [newFirst])
            XCTAssertEqual(try splitLegacy(from: data).payload,
                           Self.photoshopIdentifier + resource(0x0404, data: dataset(80, newFirst) + retained))
        }
    }

    func testInspectorRefusesToFlattenQualifiedOrCompetingBylines() async throws {
        let legacy = resource(0x0404, data: dataset(80, "Legacy First") + extendedDataset(80, "Legacy Second"))
        let authors = ["Stored First Author", "Stored Second Author"]
        let layouts: [([Data], Data)] = [
            ([try JPEGTestFixture.xmpSegment(bylinePacket(authors, qualifiesSecond: true))], legacy),
            ([], legacy + resource(0x0424, data: bylinePacket(authors)))
        ]
        for (segments, resources) in layouts {
            try await withJPEG(segments: segments, resources: resources) { image in
                let sidecar = image.url.deletingPathExtension().appendingPathExtension("xmp")
                let store = XMPStore()
                let original = try Data(contentsOf: image.url)
                let before = try await store.read(sidecar)
                do {
                    _ = try await store.apply(XMPPatch(creator: .set("Edited First Author")), to: sidecar,
                                              expected: before.version, sourceFiles: [image])
                    XCTFail("Expected a qualified or competing byline to prevent the sidecar write")
                } catch let error as XMPStoreError {
                    XCTAssertEqual(error, .unsupportedProperty("dc:creator"))
                }
                XCTAssertEqual(try Data(contentsOf: image.url), original)
                try assertDirectoryContainsOnlyJPEG(image.url)
            }
        }
    }

    func testInspectorProtectsLegacyCoauthorsWithoutUsingAPairedJPEGTail() async throws {
        let resources = resource(0x0404, data: dataset(80, "First Author") + extendedDataset(80, "Second Author"))
        try await withJPEG(resources: resources) { image in
            let sidecar = image.url.deletingPathExtension().appendingPathExtension("xmp")
            let store = XMPStore()
            let before = try await store.read(sidecar)
            do {
                _ = try await store.apply(XMPPatch(creator: .set("")), to: sidecar,
                                          expected: before.version, sourceFiles: [image])
                XCTFail("Expected the legacy coauthor to prevent a byline clear")
            } catch let error as XMPStoreError {
                XCTAssertEqual(error, .unsupportedLegacyIPTC("creator"))
            }
            try assertDirectoryContainsOnlyJPEG(image.url)

            let rawURL = image.url.deletingPathExtension().appendingPathExtension("nef")
            try Data([1, 2, 3]).write(to: rawURL)
            let raw = try XCTUnwrap(PhotoFile(url: rawURL, kind: .raw))
            _ = try await store.apply(XMPPatch(creator: .set("RAW Author")), to: sidecar,
                                      expected: before.version, sourceFiles: [raw, image])
            XCTAssertEqual(try authorNames(in: Data(contentsOf: sidecar)), ["RAW Author"])
        }
    }

    func testSavedOrderedBylineEmbedsBothAuthorsIntoBlankJPEGXMP() async throws {
        try await withJPEG { image in
            let authors = ["Ada, Field", "Béla Reporter"]
            let sidecar = image.url.deletingPathExtension().appendingPathExtension("xmp")
            let sidecarBytes = bylinePacket(authors)
            try sidecarBytes.write(to: sidecar)
            let original = try Data(contentsOf: image.url)

            let store = XMPStore()
            let updated = try await store.embedSavedMetadata(from: sidecar, in: image)
            XCTAssertNotEqual(updated.revision, image.revision)
            let split = try splitXMP(from: Data(contentsOf: image.url))
            XCTAssertEqual(try authorNames(in: split.packet), authors)
            let legacy = try XCTUnwrap(JPEGXMPLayout.readHeaderMetadata(image.url, includesAllLegacyFields: true))
            XCTAssertEqual(legacy.legacyCreators, authors)
            XCTAssertEqual(try splitLegacy(from: split.remainder).remainder, try splitLegacy(from: original).remainder)
            XCTAssertEqual(try Data(contentsOf: sidecar), sidecarBytes)
        }
    }

    func testSavedEmptyBylineIsExplicitAndClearsExistingCreators() async throws {
        let unrelatedLegacy = dataset(90, "Independent City") + extendedDataset(200, "Unknown dataset")
        let saved = bylinePacket([])
        let oldAuthors = ["Old Author", "Coauthor"]
        let targets: [(embedded: Data?, legacyAuthors: [String])] =
            [(nil, []), (nil, oldAuthors), (bylinePacket(oldAuthors), oldAuthors)]
        for target in targets {
            let segments = try target.embedded.map { [try JPEGTestFixture.xmpSegment($0)] } ?? []
            let byline = target.legacyAuthors.map { dataset(80, $0) }.reduce(into: Data()) { $0.append($1) }
            let resources = resource(0x0404, data: byline + unrelatedLegacy)
            try await withJPEG(segments: segments, resources: resources) { image in
                let sidecar = image.url.deletingPathExtension().appendingPathExtension("xmp")
                try saved.write(to: sidecar)
                let original = try Data(contentsOf: image.url)
                let originalWithoutXMP = target.embedded == nil ? original : try splitXMP(from: original).remainder

                let store = XMPStore()
                let updated = try await store.embedSavedMetadata(from: sidecar, in: image)
                XCTAssertNotEqual(updated, image)
                let written = try Data(contentsOf: image.url)
                let output = try splitXMP(from: written)
                let document = try XMLDocument(data: output.packet, options: [.nodeLoadExternalEntitiesNever])
                let path = "//*[local-name()='creator']/*[local-name()='Seq']"
                XCTAssertEqual(try document.nodes(forXPath: path).count, 1)
                XCTAssertEqual(try authorNames(in: output.packet), [])
                XCTAssertEqual(try splitLegacy(from: written).payload,
                               Self.photoshopIdentifier + resource(0x0404, data: unrelatedLegacy))
                XCTAssertEqual(try splitLegacy(from: output.remainder).remainder,
                               try splitLegacy(from: originalWithoutXMP).remainder)

                let refusingPublication = XMPStore(beforePublish: { throw XMPStoreError.conflict })
                let repeated = try await refusingPublication.embedSavedMetadata(from: sidecar, in: updated)
                XCTAssertEqual(repeated, updated)
                XCTAssertEqual(try Data(contentsOf: image.url), written)
                XCTAssertEqual(try Data(contentsOf: sidecar), saved)
            }
        }
    }

    func testSavedOrderedBylineUpdatesStaleTailAndLegacyBylineExactlyOnce() async throws {
        let authors = ["First Author", "New Second Author"]
        let oldXMP = bylinePacket([authors[0], "Stale XMP Author"])
        let unrelatedLegacy = dataset(90, "Independent City") + extendedDataset(200, "Unknown dataset")
        let legacy = dataset(80, authors[0]) + extendedDataset(80, "Stale IIM Author")
            + dataset(80, "Unwanted Third Author") + unrelatedLegacy
        let extraResource = resource(0x0fa1, data: Data([1, 3, 5]))
        let originalResources = resource(0x0404, data: legacy) + extraResource
        try await withJPEG(segments: [JPEGTestFixture.xmpSegment(oldXMP)], resources: originalResources) { image in
            let store = XMPStore()
            let sidecar = image.url.deletingPathExtension().appendingPathExtension("xmp")
            let savedPacket = bylinePacket(authors)
            try savedPacket.write(to: sidecar)
            let original = try Data(contentsOf: image.url)

            let updated = try await store.embedSavedMetadata(from: sidecar, in: image)
            XCTAssertNotEqual(updated.revision, image.revision)
            let written = try Data(contentsOf: image.url)
            let output = try splitXMP(from: written)
            XCTAssertEqual(try authorNames(in: output.packet), authors)
            let updatedLegacy = dataset(80, authors[0]) + dataset(80, authors[1]) + unrelatedLegacy
            XCTAssertEqual(try splitLegacy(from: written).payload,
                           Self.photoshopIdentifier + resource(0x0404, data: updatedLegacy) + extraResource)
            XCTAssertEqual(try splitLegacy(from: output.remainder).remainder,
                           try splitLegacy(from: splitXMP(from: original).remainder).remainder)

            let refusingPublication = XMPStore(beforePublish: { throw XMPStoreError.conflict })
            let repeated = try await refusingPublication.embedSavedMetadata(from: sidecar, in: updated)
            XCTAssertEqual(repeated, updated)
            XCTAssertEqual(try Data(contentsOf: image.url), written)
            XCTAssertEqual(try Data(contentsOf: sidecar), savedPacket)
        }
    }

    func testSavedSingleBylinePreservesLaterAuthorsAndTheirQualifiers() async throws {
        let originalAuthors = ["Old First Author", "Retained Second Author"]
        let originalXMP = bylinePacket(originalAuthors, qualifiesSecond: true)
        let retainedLegacy = extendedDataset(80, originalAuthors[1]) + dataset(90, "Independent City")
        let resources = resource(0x0404, data: dataset(80, originalAuthors[0]) + retainedLegacy)
        try await withJPEG(segments: [JPEGTestFixture.xmpSegment(originalXMP)], resources: resources) { image in
            let newFirst = "New First Author"
            let sidecar = image.url.deletingPathExtension().appendingPathExtension("xmp")
            try bylinePacket([newFirst]).write(to: sidecar)

            let updated = try await XMPStore().embedSavedMetadata(from: sidecar, in: image)
            XCTAssertNotEqual(updated.revision, image.revision)
            let bytes = try Data(contentsOf: image.url)
            let xmp = try splitXMP(from: bytes)
            XCTAssertEqual(try authorNames(in: xmp.packet), [newFirst, originalAuthors[1]])
            let document = try XMLDocument(data: xmp.packet, options: [.nodeLoadExternalEntitiesNever])
            let credited = try document.nodes(forXPath: "//*[local-name()='li'][@*[local-name()='creditedRole']]")
            XCTAssertEqual(credited.map(\.stringValue), [originalAuthors[1]])
            XCTAssertEqual(try splitLegacy(from: bytes).payload,
                           Self.photoshopIdentifier + resource(0x0404, data: dataset(80, newFirst) + retainedLegacy))
        }
    }

    func testSavedOrderedBylineAppendsAfterExistingLegacyTitles() async throws {
        let originalAuthors = ["Ada", "Bela"]
        let originalXMP = bylinePacket(originalAuthors)
        let titledByline = dataset(80, "Ada") + dataset(85, "Staff")
            + extendedDataset(80, "Bela") + extendedDataset(85, "Freelancer")
        let city = dataset(90, "Independent City")
        let resources = resource(0x0404, data: titledByline + city)
        try await withJPEG(segments: [JPEGTestFixture.xmpSegment(originalXMP)], resources: resources) { image in
            let authors = originalAuthors + ["Cleo"]
            let sidecar = image.url.deletingPathExtension().appendingPathExtension("xmp")
            let saved = bylinePacket(authors)
            try saved.write(to: sidecar)

            let updated = try await XMPStore().embedSavedMetadata(from: sidecar, in: image)
            XCTAssertNotEqual(updated.revision, image.revision)
            let bytes = try Data(contentsOf: image.url)
            XCTAssertEqual(try authorNames(in: splitXMP(from: bytes).packet), authors)
            let expectedLegacy = titledByline + dataset(80, "Cleo") + city
            XCTAssertEqual(try splitLegacy(from: bytes).payload,
                           Self.photoshopIdentifier + resource(0x0404, data: expectedLegacy))

            let refusingPublication = XMPStore(beforePublish: { throw XMPStoreError.conflict })
            let repeated = try await refusingPublication.embedSavedMetadata(from: sidecar, in: updated)
            XCTAssertEqual(repeated, updated)
            XCTAssertEqual(try Data(contentsOf: image.url), bytes)
            XCTAssertEqual(try Data(contentsOf: sidecar), saved)
        }
    }

    func testSavedOrderedBylineRefusesAmbiguousLegacyTitleReassociation() async throws {
        let oldCaption = "Old caption"
        let originalXMP = bylinePacket(["Ada", "Bela"], caption: oldCaption)
        let legacy = dataset(80, "Ada") + dataset(85, "Staff") + dataset(80, "Bela")
            + dataset(85, "Freelancer") + dataset(120, oldCaption)
        let resources = resource(0x0404, data: legacy)
        for authors in [["Bela", "Ada"], ["Ada", "Cleo"], []] {
            try await withJPEG(segments: [JPEGTestFixture.xmpSegment(originalXMP)], resources: resources) { image in
                let sidecar = image.url.deletingPathExtension().appendingPathExtension("xmp")
                let saved = bylinePacket(authors, caption: "Do not publish")
                try saved.write(to: sidecar)
                let original = try Data(contentsOf: image.url)

                do {
                    _ = try await XMPStore().embedSavedMetadata(from: sidecar, in: image)
                    XCTFail("Expected the existing titles to prevent byline replacement or reordering")
                } catch let error as XMPStoreError {
                    XCTAssertEqual(error, .unsupportedLegacyIPTC("creator and by-line titles"))
                }
                XCTAssertTrue(image.isCurrent())
                XCTAssertEqual(try Data(contentsOf: image.url), original)
                XCTAssertEqual(try Data(contentsOf: sidecar), saved)
                let names = try FileManager.default.contentsOfDirectory(atPath: image.url.deletingLastPathComponent().path)
                XCTAssertEqual(Set(names), [image.url.lastPathComponent, sidecar.lastPathComponent])
            }
        }
    }

    func testSavedOrderedBylineRefusesQualifiedSourceOrDestinationWithoutWriting() async throws {
        let sourceAuthors = ["New First Author", "New Second Author"]
        let destinationAuthors = ["Old First Author", "Old Second Author"]
        let legacy = dataset(80, destinationAuthors[0]) + dataset(80, destinationAuthors[1]) + dataset(120, "Old caption")
        for qualifiesSource in [false, true] {
            let target = bylinePacket(destinationAuthors, qualifiesSecond: !qualifiesSource)
            let resources = resource(0x0404, data: legacy)
            try await withJPEG(segments: [JPEGTestFixture.xmpSegment(target)], resources: resources) { image in
                let sidecar = image.url.deletingPathExtension().appendingPathExtension("xmp")
                let saved = bylinePacket(sourceAuthors, qualifiesSecond: qualifiesSource, caption: "Do not publish")
                try saved.write(to: sidecar)
                let original = try Data(contentsOf: image.url)

                do {
                    _ = try await XMPStore().embedSavedMetadata(from: sidecar, in: image)
                    XCTFail("Expected a qualified byline to prevent embedding")
                } catch let error as XMPStoreError {
                    XCTAssertEqual(error, .unsupportedProperty("dc:creator"))
                }
                XCTAssertTrue(image.isCurrent())
                XCTAssertEqual(try Data(contentsOf: image.url), original)
                XCTAssertEqual(try Data(contentsOf: sidecar), saved)
                let names = try FileManager.default.contentsOfDirectory(atPath: image.url.deletingLastPathComponent().path)
                XCTAssertEqual(Set(names), [image.url.lastPathComponent, sidecar.lastPathComponent])
            }
        }
    }

    func testSavedMetadataEmbeddingRejectsStaleOriginalBeforeReadingItsBody() async throws {
        try await withJPEG { image in
            let sidecar = image.url.deletingPathExtension().appendingPathExtension("xmp")
            let store = XMPStore()
            let missing = try await store.read(sidecar)
            _ = try await store.apply(XMPPatch(rating: .set(3)), to: sidecar, expected: missing.version)
            let original = try FileHandle(forWritingTo: image.url)
            // An attempted full read would fail with jpegTooLarge rather than a stale selection.
            let replacementSize = UInt64(JPEGXMPLayout.fileLimit + 1)
            try original.truncate(atOffset: replacementSize)
            try original.close()

            do {
                _ = try await store.embedSavedMetadata(from: sidecar, in: image)
                XCTFail("Expected changed original outside the selected revision")
            } catch let error as XMPStoreError {
                XCTAssertEqual(error, .sourceChanged)
            }
            let attributes = try FileManager.default.attributesOfItem(atPath: image.url.path)
            XCTAssertEqual((attributes[.size] as? NSNumber)?.uint64Value, replacementSize)
            let names = try FileManager.default.contentsOfDirectory(atPath: image.url.deletingLastPathComponent().path)
            XCTAssertEqual(Set(names), [image.url.lastPathComponent, sidecar.lastPathComponent])
        }
    }

    func testStaleCompanionPreventsEmbedding() async throws {
        try await withJPEG { image in
            let companionURL = image.url.deletingPathExtension().appendingPathExtension("arw")
            try Data("original pair member".utf8).write(to: companionURL)
            let companion = try XCTUnwrap(PhotoFile(url: companionURL, kind: .raw))
            let store = XMPStore()
            let original = try await store.readJPEG(image)
            let bytes = try Data(contentsOf: image.url)
            try Data("new pair member".utf8).write(to: companionURL, options: [.atomic])

            do {
                _ = try await store.embedJPEG(
                    XMPPatch(label: .set("Red")), in: image, expected: original.version, sourceFiles: [companion]
                )
                XCTFail("Expected the source revision guard to catch a changed companion")
            } catch let error as XMPStoreError {
                XCTAssertEqual(error, .sourceChanged)
            }
            XCTAssertEqual(try Data(contentsOf: image.url), bytes)
            let filenames = try FileManager.default.contentsOfDirectory(atPath: image.url.deletingLastPathComponent().path)
            XCTAssertEqual(Set(filenames), [image.url.lastPathComponent, companionURL.lastPathComponent])
        }
    }

    func testRejectsAValidJPEGReplacedExternallyJustBeforePublication() async throws {
        try await withJPEG { image in
            let original = try await XMPStore().readJPEG(image)
            let marker = try JPEGTestFixture.segment(0xFE, payload: Data("External editor".utf8))
            let rival = try JPEGTestFixture.inserting([marker], in: Data(contentsOf: image.url))
            let writer = XMPStore(beforePublish: { try rival.write(to: image.url, options: [.atomic]) })
            do {
                _ = try await writer.embedJPEG(XMPPatch(label: .set("Red")), in: image, expected: original.version)
                XCTFail("Expected the source revision guard to catch the concurrent replacement")
            } catch let error as XMPStoreError {
                XCTAssertEqual(error, .sourceChanged)
            }
            XCTAssertEqual(try Data(contentsOf: image.url), rival)
            try assertDirectoryContainsOnlyJPEG(image.url)
        }
    }

    func testAnExternalSidecarAppearingAtPublicationPreventsEmbedding() async throws {
        try await withJPEG { image in
            let setup = XMPStore()
            let sidecar = image.url.deletingPathExtension().appendingPathExtension("xmp")
            let original = try await setup.readJPEG(image)
            let missing = try await setup.read(sidecar)
            let originalJPEG = try Data(contentsOf: image.url)
            let external = Data("""
                <x:xmpmeta xmlns:x="adobe:ns:meta/">
                  <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
                    <rdf:Description rdf:about="" xmlns:xmp="http://ns.adobe.com/xap/1.0/" xmp:Label="External"/>
                  </rdf:RDF>
                </x:xmpmeta>
                """.utf8)
            let writer = XMPStore(beforePublish: { try external.write(to: sidecar, options: [.atomic]) })

            do {
                _ = try await writer.embedJPEG(
                    XMPPatch(label: .set("Red")), in: image, expected: original.version,
                    expectedSidecar: (sidecar, missing.version)
                )
                XCTFail("Expected a conflict after an external sidecar appeared")
            } catch let error as XMPStoreError {
                XCTAssertEqual(error, .conflict)
            }
            XCTAssertEqual(try Data(contentsOf: image.url), originalJPEG)
            XCTAssertEqual(try Data(contentsOf: sidecar), external)
            let names = try FileManager.default.contentsOfDirectory(atPath: image.url.deletingLastPathComponent().path)
            XCTAssertEqual(Set(names), [image.url.lastPathComponent, sidecar.lastPathComponent])
        }
    }

    func testScansAndReviewsJPEAndStereoMPOAndSavesMPOSidecar() async throws {
        try await withJPEG(exif: Data()) { image in
            let source = image.url.deletingLastPathComponent()
            let jpe = source.appendingPathComponent("Single.JPE")
            let mpo = source.appendingPathComponent("Stereo.MPO")
            let original = try Data(contentsOf: image.url)
            try original.write(to: jpe)
            let jpegBytes = NSMutableData()
            let encoder = try XCTUnwrap(CGImageDestinationCreateWithData(
                jpegBytes, UTType.jpeg.identifier as CFString, 1, nil
            ))
            let second = try XCTUnwrap(CGContext(
                data: nil, width: 8, height: 16, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            ))
            let secondImage = try XCTUnwrap(second.makeImage())
            CGImageDestinationAddImage(encoder, secondImage, nil)
            XCTAssertTrue(CGImageDestinationFinalize(encoder))
            let stereo = try multiPictureJPEG(from: original, byteOrder: .little, secondView: jpegBytes as Data)
            try stereo.write(to: mpo)

            var captures: [PhotoCapture] = []
            for try await batch in PhotoLibrary.scan(source, recursive: false) where batch.isComplete {
                captures = batch.captures
            }
            let single = try XCTUnwrap(captures.first { $0.filename == "Single.JPE" })
            let pair = try XCTUnwrap(captures.first { $0.filename == "Stereo.MPO" })
            let media = MediaPipeline()
            for capture in [single, pair] {
                XCTAssertEqual(capture.primary.kind, .raster)
                for representation in [ReviewImageRepresentation.thumbnail, .fit, .detail] {
                    let request = await ReviewImageRequest(
                        url: capture.primary.url, revision: capture.primary.revision, isRAW: false,
                        representation: representation, maximumPixelSize: 32
                    ).inspectionRequest()
                    let displayed = try await media.image(for: request, priority: .visible)
                    XCTAssertEqual(displayed.pixelWidth, 16)
                    XCTAssertEqual(displayed.pixelHeight, 8)
                }
            }

            let store = XMPStore()
            let before = try await store.read(pair.sidecar)
            let sidecar = try await store.apply(XMPPatch(caption: .set("Stereo caption")), to: pair.sidecar,
                                               expected: before.version, sourceFiles: [pair.primary])
            XCTAssertEqual(sidecar.metadata.caption, "Stereo caption")
            XCTAssertNil(MetadataEmbeddingFormat(fileExtension: mpo.pathExtension, kind: .raster))
            XCTAssertEqual(try Data(contentsOf: mpo), stereo)

            let destination = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: destination) }
            let operations = try FileOperations(journalURL: destination.appendingPathComponent("Journal.sqlite"))
            let ingest = try await operations.previewIngest(groups: [
                IngestGroup(files: [single.primary.url]), IngestGroup(files: [pair.primary.url, pair.sidecar])
            ], primary: destination)
            XCTAssertEqual(Set(ingest.items.map(\.destination.lastPathComponent)), ["Single.JPE", "Stereo.MPO", "Stereo.MPO.xmp"])
        }
    }

    func testRelocatesGaplessMultiPictureJPEGWithoutChangingItsImageData() async throws {
        for byteOrder in [TIFFByteOrder.big, .little] {
            try await withJPEG(exif: Data()) { image in
                let fixture = try multiPictureJPEG(from: Data(contentsOf: image.url), byteOrder: byteOrder)
                try fixture.write(to: image.url, options: .atomic)
                let source = try XCTUnwrap(PhotoFile(url: image.url, kind: .raster))
                let before = try multiPictureIndex(in: fixture, byteOrder: byteOrder)
                let store = XMPStore()
                let baseline = try await store.readJPEG(source)
                let caption = "A longer caption for a JPEG containing two thumbnails"
                if !JPEGXMPLayout.QualifiedWrites.enabled.contains(.relocatedMPF) {
                    do {
                        _ = try await store.embedJPEG(XMPPatch(caption: .set(caption)), in: source, expected: baseline.version)
                        XCTFail("Expected the release gate to refuse an MPF relocation")
                    } catch let error as XMPStoreError {
                        XCTAssertEqual(error, .unqualifiedJPEGLayout("resizing an MPF thumbnail index"))
                    }
                    XCTAssertEqual(try Data(contentsOf: image.url), fixture)
                    return
                }
                let saved = try await store.embedJPEG(XMPPatch(caption: .set(caption)), in: source,
                                                      expected: baseline.version)
                let result = try Data(contentsOf: image.url)
                let after = try multiPictureIndex(in: result, byteOrder: byteOrder)

                XCTAssertEqual(saved.snapshot.metadata.caption, caption)
                XCTAssertEqual(result.count - fixture.count, after.primarySize - before.primarySize)
                XCTAssertGreaterThan(after.primarySize, before.primarySize)
                XCTAssertEqual(after.tiffStart, before.tiffStart)
                XCTAssertEqual(after.auxiliaryOffsets, before.auxiliaryOffsets.map { $0 + result.count - fixture.count })
                XCTAssertEqual(after.auxiliarySizes, before.auxiliarySizes)
                XCTAssertEqual(after.auxiliaryOffsets.first, after.primarySize)
                XCTAssertEqual(result.suffix(result.count - after.primarySize), fixture.suffix(fixture.count - before.primarySize))
                let originalScan = try XCTUnwrap(fixture.range(of: Data([0xff, 0xda]))).lowerBound
                let resultScan = try XCTUnwrap(result.range(of: Data([0xff, 0xda]))).lowerBound
                XCTAssertEqual(result[resultScan...], fixture[originalScan...])
                let readback = try await store.readJPEG(saved.image)
                XCTAssertEqual(readback.metadata.caption, caption)
                try assertDirectoryContainsOnlyJPEG(image.url)
            }
        }
    }

    func testPreservesOpaqueMultiPictureIndexAndImageBoundaries() async throws {
        let gap = Data([0xf1, 0, 0x97, 0xc9, 0x26])
        let trailer = Data([0x32, 0x18, 0xff, 0, 0x69])
        let resources = resource(0x0404, data: dataset(120, "Old caption"))
        for byteOrder in [TIFFByteOrder.big, .little] {
            try await withJPEG(progressive: true, resources: resources) { image in
                let fixture = try multiPictureJPEG(from: Data(contentsOf: image.url), byteOrder: byteOrder,
                                                   gap: gap, trailer: trailer)
                try fixture.write(to: image.url, options: .atomic)
                let source = try XCTUnwrap(PhotoFile(url: image.url, kind: .raster))
                let before = try multiPictureIndex(in: fixture, byteOrder: byteOrder)
                let firstAuxiliary = try XCTUnwrap(before.auxiliaryOffsets.first)
                let primaryEnd = firstAuxiliary - gap.count
                let exifBefore = try XCTUnwrap(JPEGXMPLayout.readHeaderExifTIFF(image.url))
                XCTAssertLessThan(before.primarySize, primaryEnd)
                XCTAssertEqual(fixture[(primaryEnd - 2)..<primaryEnd], Data([0xff, 0xd9]))
                XCTAssertEqual(fixture[primaryEnd..<firstAuxiliary], gap)

                let store = XMPStore()
                let baseline = try await store.readJPEG(source)
                let caption = "A longer caption also written into the adjacent Photoshop IPTC segment"
                let saved = try await store.embedJPEG(XMPPatch(caption: .set(caption)), in: source,
                                                      expected: baseline.version)
                let result = try Data(contentsOf: image.url)
                let after = try multiPictureIndex(in: result, byteOrder: byteOrder)

                XCTAssertEqual(saved.snapshot.metadata.caption, caption)
                XCTAssertEqual(after.primarySize, before.primarySize)
                XCTAssertEqual(after.tiffStart, before.tiffStart)
                XCTAssertEqual(after.auxiliaryOffsets, before.auxiliaryOffsets)
                XCTAssertEqual(after.auxiliarySizes, before.auxiliarySizes)
                XCTAssertEqual(try JPEGXMPLayout.readHeaderExifTIFF(image.url), exifBefore)
                XCTAssertEqual(result.range(of: exifBefore), fixture.range(of: exifBefore))
                let scan = try XCTUnwrap(fixture.range(of: Data([0xff, 0xda]))).lowerBound
                XCTAssertEqual(result[scan...], fixture[scan...])
                XCTAssertEqual(result.suffix(trailer.count), trailer)
                XCTAssertEqual(try splitLegacy(from: result).payload,
                               Self.photoshopIdentifier + resource(0x0404, data: dataset(120, caption)))
                let readback = try await store.readJPEG(saved.image)
                XCTAssertEqual(readback.metadata.caption, caption)
                try assertDirectoryContainsOnlyJPEG(image.url)
            }
        }
    }

    func testRefusesMultiPictureJPEGWithMalformedAuxiliaryBoundaries() async throws {
        for combinesAuxiliaryImages in [false, true] {
            try await withJPEG(exif: Data()) { image in
                var fixture = try multiPictureJPEG(from: Data(contentsOf: image.url), byteOrder: .little,
                                                   combineAuxiliaryImages: combinesAuxiliaryImages)
                if !combinesAuxiliaryImages {
                    XCTAssertEqual(fixture.suffix(2), Data([0xff, 0xd9]))
                    fixture[fixture.count - 1] = 0
                }
                let store = XMPStore()
                let baseline = try await store.readJPEG(image)
                try fixture.write(to: image.url, options: .atomic)
                let source = try XCTUnwrap(PhotoFile(url: image.url, kind: .raster))

                do {
                    _ = try await store.embedJPEG(XMPPatch(rating: .set(3)), in: source, expected: baseline.version)
                    XCTFail("Expected the writer to reject a JPEG whose preview does not end at its indexed boundary")
                } catch let error as XMPStoreError {
                    XCTAssertEqual(error, .multiPictureJPEG)
                }
                XCTAssertEqual(try Data(contentsOf: image.url), fixture)
                try assertDirectoryContainsOnlyJPEG(image.url)
            }
        }
    }

    func testRefusesMultiPictureJPEGWhenMetadataCannotFitWithoutMovingTheTrailer() async throws {
        try await withJPEG { image in
            let fixture = try multiPictureJPEG(from: Data(contentsOf: image.url), byteOrder: .little,
                                               gap: Data([0x12, 0xff, 0x25]))
            let store = XMPStore()
            try fixture.write(to: image.url, options: .atomic)
            let source = try XCTUnwrap(PhotoFile(url: image.url, kind: .raster))
            let baseline = try await store.readJPEG(source)

            do {
                let patch = XMPPatch(caption: .set(String(repeating: "a", count: 3000)))
                _ = try await store.embedJPEG(patch, in: source, expected: baseline.version)
                XCTFail("Expected the writer to keep the original layout when metadata exceeds the available XMP space")
            } catch let error as XMPStoreError {
                XCTAssertEqual(error, .multiPictureJPEGFixedOffsets)
            }
            XCTAssertEqual(try Data(contentsOf: image.url), fixture)
            try assertDirectoryContainsOnlyJPEG(image.url)
        }
    }

    func testRefusesExtendedXMPMultiPictureAndProvenanceContainers() async throws {
        let extensionIdentifier = Data("http://ns.adobe.com/xmp/extension/\0".utf8)
        let extendedXMP = try JPEGTestFixture.segment(0xE1, payload: extensionIdentifier
            + Data("012345678901234567890123456789AB".utf8)
            + Data([0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x20]))
        let danglingExtension = try JPEGTestFixture.xmpSegment(Data("""
            <x:xmpmeta xmlns:x="adobe:ns:meta/">
              <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
                <rdf:Description rdf:about="" xmlns:note="http://ns.adobe.com/xmp/note/"
                  note:HasExtendedXMP="012345678901234567890123456789AB"/>
              </rdf:RDF>
            </x:xmpmeta>
            """.utf8))
        let multiPicture = try JPEGTestFixture.segment(0xE2, payload: Data("MPF\0".utf8)
            + Data([0x4D, 0x4D, 0x00, 0x2A, 0x00, 0x00, 0x00, 0x08, 0x00, 0x00]))
        let provenance = try JPEGTestFixture.segment(0xEB, payload: Data([0x4A, 0x50, 0, 1, 0, 0, 0, 1, 0, 0, 0, 8])
            + Data("jumb".utf8))
        let formats: [(String, Data, XMPStoreError)] = [
            ("extended XMP", extendedXMP, .invalidExtendedJPEGXMP),
            ("missing extended XMP", danglingExtension, .invalidExtendedJPEGXMP),
            ("multi-picture", multiPicture, .multiPictureJPEG),
            ("APP11 provenance", provenance, .protectedJPEG)
        ]
        for (format, segment, expectedError) in formats {
            try await withJPEG { ordinary in
                let store = XMPStore()
                let baseline = try await store.readJPEG(ordinary)
                let edited = try JPEGTestFixture.inserting([segment], in: Data(contentsOf: ordinary.url))
                try edited.write(to: ordinary.url, options: [.atomic])
                let unsupported = try XCTUnwrap(PhotoFile(url: ordinary.url, kind: .raster))

                do {
                    _ = try await store.readJPEG(unsupported)
                    XCTFail("Expected the reader to reject a \(format) JPEG")
                } catch let error as XMPStoreError {
                    XCTAssertEqual(error, expectedError, format)
                }
                do {
                    _ = try await store.embedJPEG(XMPPatch(rating: .set(3)), in: unsupported, expected: baseline.version)
                    XCTFail("Expected the writer to refuse a \(format) JPEG")
                } catch let error as XMPStoreError {
                    XCTAssertEqual(error, expectedError, format)
                    XCTAssertTrue(error.isUnsupportedMetadataEmbedding, format)
                }
                XCTAssertEqual(try Data(contentsOf: unsupported.url), edited)
                try assertDirectoryContainsOnlyJPEG(unsupported.url)
            }
        }
    }

    func testCreatesUpdatesAndCollapsesExtendedXMPInJPEGAndCleanMPF() async throws {
        for hasMPF in [false, true] {
            try await withJPEG(exif: Data()) { image in
                var original = try Data(contentsOf: image.url)
                if hasMPF {
                    original = try multiPictureJPEG(from: original, byteOrder: .little)
                    try original.write(to: image.url, options: .atomic)
                }
                let source = try XCTUnwrap(PhotoFile(url: image.url, kind: .raster))
                let store = XMPStore()
                let baseline = try await store.readJPEG(source)
                let caption = String(repeating: "é", count: 70_000)
                if !JPEGXMPLayout.QualifiedWrites.enabled.contains(.extendedXMP) {
                    do {
                        _ = try await store.embedJPEG(XMPPatch(caption: .set(caption)), in: source, expected: baseline.version)
                        XCTFail("Expected the release gate to refuse Extended XMP")
                    } catch let error as XMPStoreError {
                        XCTAssertEqual(error, .unqualifiedJPEGLayout("Extended XMP"))
                    }
                    XCTAssertEqual(try Data(contentsOf: image.url), original)
                    return
                }
                if hasMPF, !JPEGXMPLayout.QualifiedWrites.enabled.contains(.relocatedMPF) { return }
                let write = try await store.embedJPEG(XMPPatch(caption: .set(caption)), in: source, expected: baseline.version)
                let extended = try Data(contentsOf: image.url)
                XCTAssertNotNil(extended.range(of: JPEGExtendedXMP.identifier))
                let firstReadback = try await store.readJPEG(write.image)
                XCTAssertEqual(firstReadback.metadata.caption, caption)
                let headerReadback = try await store.readEmbedded(image.url)
                XCTAssertEqual(headerReadback.caption, caption)

                let updated = try await store.embedJPEG(XMPPatch(rating: .set(4)), in: write.image,
                                                        expected: firstReadback.version)
                let update = try await store.readJPEG(updated.image)
                XCTAssertEqual(update.metadata.caption, caption)
                XCTAssertEqual(update.metadata.rating, 4)

                let collapsed = try await store.embedJPEG(XMPPatch(caption: .clear), in: updated.image,
                                                          expected: update.version)
                let collapsedBytes = try Data(contentsOf: image.url)
                XCTAssertNil(collapsedBytes.range(of: JPEGExtendedXMP.identifier))
                let final = try await store.readJPEG(collapsed.image)
                XCTAssertNil(final.metadata.caption)
                XCTAssertEqual(final.metadata.rating, 4)
                let originalScan = try XCTUnwrap(original.range(of: Data([0xff, 0xda]))).lowerBound
                let collapsedScan = try XCTUnwrap(collapsedBytes.range(of: Data([0xff, 0xda]))).lowerBound
                XCTAssertEqual(original[originalScan...], collapsedBytes[collapsedScan...])
                try assertDirectoryContainsOnlyJPEG(image.url)
            }
        }
    }

    func testRefusesExternalProvenanceManifestBeforePublication() async throws {
        try await withJPEG { image in
            let store = XMPStore()
            let baseline = try await store.readJPEG(image)
            let original = try Data(contentsOf: image.url)
            let manifest = image.url.deletingPathExtension().appendingPathExtension("c2pa")
            try Data("manifest".utf8).write(to: manifest)
            do {
                _ = try await store.embedJPEG(XMPPatch(rating: .set(3)), in: image, expected: baseline.version)
                XCTFail("Expected the writer to refuse a JPEG associated with an external provenance manifest")
            } catch let error as XMPStoreError {
                XCTAssertEqual(error, .protectedJPEG)
            }
            XCTAssertEqual(try Data(contentsOf: image.url), original)
        }
    }

    func testExtendedXMPValidatesCompleteCoverageAndPreservesQualifiedValues() throws {
        let extensionPacket = Data("""
        <x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
         <rdf:Description rdf:about="" xmlns:custom="https://example.test/xmp/custom/" xmlns:dc="http://purl.org/dc/elements/1.1/">
          <custom:record rdf:parseType="Resource"><custom:role>Interviewer</custom:role></custom:record>
          <dc:description><rdf:Alt><rdf:li xml:lang="x-default">Default</rdf:li><rdf:li xml:lang="fr-FR">Français</rdf:li></rdf:Alt></dc:description>
          <custom:text>\(String(repeating: "large field ", count: 9000))</custom:text>
         </rdf:Description>
        </rdf:RDF></x:xmpmeta>
        """.utf8)
        let digest = Insecure.MD5.hash(data: extensionPacket).map { String(format: "%02X", $0) }.joined()
        func standard(_ link: String) -> Data {
            Data("""
            <x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
             <rdf:Description rdf:about="" xmlns:xmpNote="http://ns.adobe.com/xmp/note/" xmpNote:HasExtendedXMP="\(link)"/>
            </rdf:RDF></x:xmpmeta>
            """.utf8)
        }
        let chunks = try JPEGExtendedXMP.payloads(extended: extensionPacket, linkDigest: digest)
        XCTAssertEqual(chunks.count, 2)
        let recovered = try XCTUnwrap(JPEGExtendedXMP.merge(standard: standard(digest), payloads: chunks.reversed()))
        XCTAssertTrue(try JPEGExtendedXMP.equivalent(extensionPacket, recovered))

        var overlap = chunks[1]
        let offset = JPEGExtendedXMP.identifier.count + 36
        overlap.replaceSubrange(offset..<(offset + 4), with: [0, 0, 0, 1])
        var corrupted = chunks[1]
        corrupted[corrupted.count - 1] ^= 1
        for candidate in [[chunks[0]], [chunks[0], overlap], [chunks[0], corrupted], chunks + chunks] {
            XCTAssertThrowsError(try JPEGExtendedXMP.merge(standard: standard(digest), payloads: candidate)) {
                XCTAssertEqual($0 as? XMPStoreError, .invalidExtendedJPEGXMP)
            }
        }
        let wrongDigest = String(repeating: "0", count: 32)
        XCTAssertThrowsError(try JPEGExtendedXMP.merge(standard: standard(wrongDigest), payloads: chunks)) {
            XCTAssertEqual($0 as? XMPStoreError, .invalidExtendedJPEGXMP)
        }
    }

    func testJPEGRepackagingKeepsLanguageAlternativesOrUsesTheSidecar() async throws {
        let thumbnails = """
        <xmp:Thumbnails xmlns:xmp="http://ns.adobe.com/xap/1.0/" xmlns:img="http://ns.adobe.com/xap/1.0/g/img/">
          <rdf:Alt><rdf:li rdf:parseType="Resource"><img:format>JPEG</img:format><img:image>AA==</img:image></rdf:li></rdf:Alt>
        </xmp:Thumbnails>
        """
        func packet(with extra: String = "") -> Data {
            Data("""
            <x:xmpmeta xmlns:x="adobe:ns:meta/" xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
              <rdf:RDF><rdf:Description rdf:about="" xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:qt="https://example.test/xmp/">
                <dc:description><rdf:Alt><rdf:li xml:lang="fr-fr">Français</rdf:li><rdf:li xml:lang="en-us">English</rdf:li><rdf:li xml:lang="x-default">Caption</rdf:li></rdf:Alt></dc:description>
                <qt:large>\(String(repeating: "long field ", count: 9000))</qt:large>
                \(extra)
              </rdf:Description></rdf:RDF>
            </x:xmpmeta>
            """.utf8)
        }
        try await withJPEG { image in
            let original = try Data(contentsOf: image.url)
            let layout = try JPEGXMPLayout(original, qualifiedWrites: [.extendedXMP])
            let edited = packet()
            let repackaged = try XCTUnwrap(layout.replacingMetadata(edited, legacyFields: [:], in: original))
            let reopened = try XCTUnwrap(JPEGXMPLayout(repackaged).packet(in: repackaged))
            XCTAssertTrue(try JPEGExtendedXMP.equivalent(edited, reopened))
            let xml = try XMPPacket(reopened)
            XCTAssertEqual(try xml.metadata().caption, "Caption")
            let alternateLanguages = try xml.document.nodes(forXPath: "//*[local-name()='description']/*[local-name()='Alt']/*/@xml:lang")
            XCTAssertEqual(Set(alternateLanguages.compactMap { $0.stringValue?.lowercased() }), ["fr-fr", "en-us", "x-default"])

            XCTAssertThrowsError(try layout.replacingMetadata(packet(with: thumbnails), legacyFields: [:], in: original)) { error in
                XCTAssertEqual(error as? XMPStoreError, .jpegXMPRepackagingChangesMetadata)
                XCTAssertTrue((error as? XMPStoreError)?.usesJPEGSidecarFallback == true)
            }
            XCTAssertEqual(try Data(contentsOf: image.url), original)
        }
    }

    func testOrdinaryJPEGWithGainMapURLsInItsCaptionRemainsWritable() async throws {
        let caption = "See http://ns.adobe.com/hdr-gain-map/1.0/ and urn:com:apple:photo:2020:aux:hdrgainmap."
        let packet = Data("""
        <x:xmpmeta xmlns:x="adobe:ns:meta/" xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
          <rdf:RDF><rdf:Description rdf:about="" xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:AppleHDR="http://ns.apple.com/HDRGainMap/1.0/">
            <dc:description><rdf:Alt><rdf:li xml:lang="x-default">\(caption)</rdf:li></rdf:Alt></dc:description>
          </rdf:Description></rdf:RDF>
        </x:xmpmeta>
        """.utf8)
        try await withJPEG(segments: [JPEGTestFixture.xmpSegment(packet)]) { image in
            let store = XMPStore()
            let before = try await store.readJPEG(image)
            let edited = try await store.embedJPEG(XMPPatch(rating: .set(4)), in: image, expected: before.version)
            XCTAssertEqual(edited.snapshot.metadata.rating, 4)
            XCTAssertEqual(edited.snapshot.metadata.caption, caption)
        }
    }

    func testReadOnlyOriginalCannotBeReplacedThroughWritableFolder() async throws {
        try await withJPEG { image in
            let original = try Data(contentsOf: image.url)
            try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: image.url.path)
            let locked = try XCTUnwrap(PhotoFile(url: image.url, kind: .raster))
            let store = XMPStore()
            let baseline = try await store.readJPEG(locked)
            do {
                _ = try await store.embedJPEG(XMPPatch(rating: .set(3)), in: locked, expected: baseline.version)
                XCTFail("Expected the read-only JPEG to remain untouched")
            } catch let error as XMPStoreError {
                guard case .io(_, EACCES) = error else { throw error }
            }
            XCTAssertEqual(try Data(contentsOf: image.url), original)
            XCTAssertTrue(locked.isCurrent())
            try assertDirectoryContainsOnlyJPEG(locked.url)
        }
    }

    private func withJPEG(
        segments: [Data] = [], progressive: Bool = false, resources: Data? = nil, exif: Data? = nil,
        includeLegacy: Bool = true,
        _ body: (PhotoFile) async throws -> Void
    ) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("FrameReview-JPEG-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("Fixture.jpg")
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 16, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
            space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 16, height: 8))
        let image = try XCTUnwrap(context.makeImage())
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        let properties = [
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: "2026:11:25 06:28:17"],
            kCGImagePropertyJFIFDictionary: [kCGImagePropertyJFIFIsProgressive: progressive]
        ] as CFDictionary
        CGImageDestinationAddImage(destination, image, properties)
        XCTAssertTrue(CGImageDestinationFinalize(destination))

        var base = try Data(contentsOf: url)
        let exifIdentifier = try XCTUnwrap(base.range(of: Data("Exif\0\0".utf8)))
        if let exif {
            let start = exifIdentifier.lowerBound - 4
            XCTAssertEqual(base[start..<(start + 2)], Data([0xFF, 0xE1]))
            let length = Int(base[start + 2]) << 8 | Int(base[start + 3])
            base.replaceSubrange(start..<(start + 2 + length), with: exif)
        }
        let frameMarker: UInt8 = progressive ? 0xC2 : 0xC0
        XCTAssertNotNil(base.range(of: Data([0xFF, frameMarker])))
        XCTAssertNotNil(base.range(of: Data([0xFF, 0xDA])))
        var metadataSegments = segments
        if includeLegacy {
            let photoshopResource = Self.photoshopIdentifier + (resources ?? resource(0x0404, data: dataset(25, "music")))
            metadataSegments.append(try JPEGTestFixture.segment(0xED, payload: photoshopResource))
        } else {
            while base.range(of: Self.photoshopIdentifier) != nil { base = try splitLegacy(from: base).remainder }
        }
        try JPEGTestFixture.inserting(metadataSegments, in: base).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: url.path)
        try await body(XCTUnwrap(PhotoFile(url: url, kind: .raster)))
    }

    private static let photoshopIdentifier = Data("Photoshop 3.0\0".utf8)
    private static let multiPictureIdentifier = Data("MPF\0".utf8)
    private static let mpEntrySize = 16
    private static let mpEntryTableOffset = 8 + 2 + 3 * 12 + 4

    private func multiPictureJPEG(from jpeg: Data, byteOrder: TIFFByteOrder,
                                  gap: Data = Data(), trailer: Data = Data(),
                                  combineAuxiliaryImages: Bool = false, secondView: Data? = nil) throws -> Data {
        let isFixedPosition = !gap.isEmpty || !trailer.isEmpty
        let legacy = try splitLegacy(from: jpeg)
        let legacySegment = try JPEGTestFixture.segment(0xed, payload: legacy.payload)
        var packet = Data("""
        <?xpacket begin="\u{FEFF}" id="W5M0MpCehiHzreSzNTczkc9d"?>
        <x:xmpmeta xmlns:x="adobe:ns:meta/">
          <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
            <rdf:Description rdf:about=""/>
          </rdf:RDF>
        </x:xmpmeta>
        """.utf8)
        if isFixedPosition { packet.append(Data(repeating: 0x20, count: 2048)) }
        packet.append(Data("<?xpacket end=\"w\"?>".utf8))
        let xmpSegment = try JPEGTestFixture.xmpSegment(packet)
        let comment = try JPEGTestFixture.segment(0xfe, payload: Data("Distinguish the second thumbnail".utf8))
        var firstThumbnail = legacy.remainder
        if !isFixedPosition {
            // Use a preview without app metadata for the case where it can be relocated.
            var offset = 2
            while offset + 4 <= firstThumbnail.count, firstThumbnail[offset] == 0xff,
                  (0xe0...0xef).contains(firstThumbnail[offset + 1]) {
                let length = Int(firstThumbnail[offset + 2]) << 8 | Int(firstThumbnail[offset + 3])
                guard length >= 2, length <= firstThumbnail.count - offset - 2 else { throw JPEGFixtureError.invalidSegment }
                offset += 2 + length
            }
            firstThumbnail.removeSubrange(2..<offset)
        }
        let secondThumbnail = JPEGTestFixture.inserting([comment], in: firstThumbnail)
        let auxiliary = if let secondView { [secondView] }
            else if combineAuxiliaryImages { [firstThumbnail + secondThumbnail] }
            else { [firstThumbnail, secondThumbnail] }
        let imageCount = 1 + auxiliary.count

        let byteOrderMarker = byteOrder == .big ? "MM" : "II"
        var tiff = Data(byteOrderMarker.utf8)
        tiff.append(contentsOf: byteOrder.bytes(UInt16(42)))
        tiff.append(contentsOf: byteOrder.bytes(UInt32(8)))
        tiff.append(contentsOf: byteOrder.bytes(UInt16(3)))
        func appendIFDTag(_ tag: UInt16, type: UInt16, count: UInt32, value: Data) {
            tiff.append(contentsOf: byteOrder.bytes(tag))
            tiff.append(contentsOf: byteOrder.bytes(type))
            tiff.append(contentsOf: byteOrder.bytes(count))
            tiff.append(value)
        }
        appendIFDTag(0xb000, type: 7, count: 4, value: Data("0100".utf8))
        appendIFDTag(0xb001, type: 4, count: 1, value: Data(byteOrder.bytes(UInt32(imageCount))))
        appendIFDTag(0xb002, type: 7, count: UInt32(Self.mpEntrySize * imageCount),
                     value: Data(byteOrder.bytes(UInt32(Self.mpEntryTableOffset))))
        tiff.append(contentsOf: byteOrder.bytes(UInt32(0)))
        XCTAssertEqual(tiff.count, Self.mpEntryTableOffset)
        func appendMPEntry(attributes: UInt32, size: Int, offset: Int) {
            tiff.append(contentsOf: byteOrder.bytes(attributes))
            tiff.append(contentsOf: byteOrder.bytes(UInt32(size)))
            tiff.append(contentsOf: byteOrder.bytes(UInt32(offset)))
            tiff.append(contentsOf: byteOrder.bytes(UInt32(0)))
        }
        let mpfOverhead = 4 + Self.multiPictureIdentifier.count
        let mpfSize = mpfOverhead + Self.mpEntryTableOffset + Self.mpEntrySize * imageCount
        let primarySize = jpeg.count + xmpSegment.count + mpfSize
        let tiffStart = 2 + mpfOverhead + (isFixedPosition ? legacySegment.count + xmpSegment.count : 0)
        appendMPEntry(attributes: 0x20030000, size: primarySize - (isFixedPosition ? 27 : 0), offset: 0)
        var auxiliaryStart = primarySize + gap.count
        for (index, photo) in auxiliary.enumerated() {
            let attributes: UInt32 = secondView == nil ? 0x00010001 + UInt32(index) : 0x00020002
            appendMPEntry(attributes: attributes, size: photo.count, offset: auxiliaryStart - tiffStart)
            auxiliaryStart += photo.count
        }

        let mpfSegment = try JPEGTestFixture.segment(0xe2, payload: Self.multiPictureIdentifier + tiff)
        let headers = isFixedPosition ? [legacySegment, xmpSegment, mpfSegment] : [mpfSegment, legacySegment, xmpSegment]
        var image = JPEGTestFixture.inserting(headers, in: legacy.remainder)
        XCTAssertEqual(image.count, primarySize)
        image.append(gap)
        for photo in auxiliary { image.append(photo) }
        image.append(trailer)
        return image
    }

    private func multiPictureIndex(in jpeg: Data, byteOrder: TIFFByteOrder) throws
        -> (tiffStart: Int, primarySize: Int, auxiliaryOffsets: [Int], auxiliarySizes: [Int]) {
        let tiffStart = try XCTUnwrap(jpeg.range(of: Self.multiPictureIdentifier)).upperBound
        let table = tiffStart + Self.mpEntryTableOffset
        guard table + 3 * Self.mpEntrySize <= jpeg.count else { throw JPEGFixtureError.invalidSegment }
        return try jpeg.withUnsafeBytes { bytes in
            let imageCount = Int(byteOrder.uint32(bytes, at: tiffStart + 30))
            guard imageCount == 3 else { throw JPEGFixtureError.invalidSegment }
            XCTAssertEqual(byteOrder.uint32(bytes, at: table + 8), 0)
            let sizes = (0..<imageCount).map { Int(byteOrder.uint32(bytes, at: table + $0 * Self.mpEntrySize + 4)) }
            let offsets = (1..<imageCount).map { tiffStart + Int(byteOrder.uint32(bytes, at: table + $0 * Self.mpEntrySize + 8)) }
            return (tiffStart, sizes[0], offsets, Array(sizes.dropFirst()))
        }
    }

    private func bylinePacket(_ authors: [String], qualifiesSecond: Bool = false, caption: String? = nil) -> Data {
        let entries = authors.enumerated().map { index, author in
            let qualifier = qualifiesSecond && index == 1 ? " opaque:creditedRole=\"Correspondent\"" : ""
            return "<rdf:li\(qualifier)>\(author)</rdf:li>"
        }.joined()
        let description = caption.map {
            "<dc:description><rdf:Alt><rdf:li xml:lang=\"x-default\">\($0)</rdf:li></rdf:Alt></dc:description>"
        } ?? ""
        return Data("""
            <x:xmpmeta xmlns:x="adobe:ns:meta/">
              <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
                <rdf:Description rdf:about="" xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:opaque="https://example.test/opaque/">
                  <dc:creator><rdf:Seq>\(entries)</rdf:Seq></dc:creator>
                  \(description)
                </rdf:Description>
              </rdf:RDF>
            </x:xmpmeta>
            """.utf8)
    }

    private func authorNames(in packet: Data) throws -> [String] {
        let document = try XMLDocument(data: packet, options: [.nodeLoadExternalEntitiesNever])
        return try document.nodes(forXPath: "//*[local-name()='creator']/*[local-name()='Seq']/*[local-name()='li']")
            .compactMap(\.stringValue)
    }

    private func dataset(_ id: UInt8, _ value: String, record: UInt8 = 2) -> Data {
        dataset(id, bytes: Data(value.utf8), record: record)
    }

    private func dataset(_ id: UInt8, bytes: Data, record: UInt8 = 2) -> Data {
        Data([0x1C, record, id, UInt8(bytes.count >> 8), UInt8(truncatingIfNeeded: bytes.count)]) + bytes
    }

    private func extendedDataset(_ id: UInt8, _ value: String) -> Data {
        extendedDataset(id, bytes: Data(value.utf8))
    }

    private func extendedDataset(_ id: UInt8, bytes: Data) -> Data {
        Data([0x1C, 2, id, 0x80, 1, UInt8(bytes.count)]) + bytes
    }

    private func resource(_ id: UInt16, data: Data, name: Data = Data()) -> Data {
        var result = Data("8BIM".utf8)
        result.append(contentsOf: [UInt8(id >> 8), UInt8(truncatingIfNeeded: id), UInt8(name.count)])
        result.append(name)
        if name.count.isMultiple(of: 2) { result.append(0) }
        withUnsafeBytes(of: UInt32(data.count).bigEndian) { result.append(contentsOf: $0) }
        result.append(data)
        if !data.count.isMultiple(of: 2) { result.append(0) }
        return result
    }

    private func splitLegacy(from bytes: Data) throws -> (payload: Data, remainder: Data) {
        let identifier = try XCTUnwrap(bytes.range(of: Self.photoshopIdentifier))
        let start = identifier.lowerBound - 4
        guard start >= 2, bytes[start] == 0xFF, bytes[start + 1] == 0xED else { throw JPEGFixtureError.invalidSegment }
        let length = Int(bytes[start + 2]) << 8 | Int(bytes[start + 3])
        let end = start + 2 + length
        guard end >= identifier.upperBound, end <= bytes.endIndex else { throw JPEGFixtureError.invalidSegment }
        var remainder = bytes
        remainder.removeSubrange(start..<end)
        return (bytes.subdata(in: identifier.lowerBound..<end), remainder)
    }

    private func splitXMP(from bytes: Data) throws -> (packet: Data, remainder: Data) {
        let identifier = try XCTUnwrap(bytes.range(of: JPEGTestFixture.xmpIdentifier))
        let start = identifier.lowerBound - 4
        guard start >= 2, bytes[start] == 0xFF, bytes[start + 1] == 0xE1 else {
            throw JPEGFixtureError.invalidSegment
        }
        let length = Int(bytes[start + 2]) << 8 | Int(bytes[start + 3])
        let end = start + 2 + length
        guard end >= identifier.upperBound, end <= bytes.endIndex else {
            throw JPEGFixtureError.invalidSegment
        }
        let packet = Data(bytes[identifier.upperBound..<end])
        var remainder = bytes
        remainder.removeSubrange(start..<end)
        XCTAssertNil(remainder.range(of: JPEGTestFixture.xmpIdentifier))
        return (packet, remainder)
    }

    private enum JPEGFixtureError: Error {
        case invalidSegment
    }

    private func assertDirectoryContainsOnlyJPEG(_ url: URL) throws {
        let names = try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)
        XCTAssertEqual(names, [url.lastPathComponent])
    }
}
