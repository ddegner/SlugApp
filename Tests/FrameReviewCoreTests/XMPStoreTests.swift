import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import FrameReviewCore
@testable import FrameReviewMetadata

@MainActor
final class XMPStoreTests: XCTestCase {
    func testPlannedExampleMatchesWrittenSidecarAndShowsEmbeddedFallback() async throws {
        try await withFixture { sidecar in
            let jpeg = sidecar.deletingPathExtension().appendingPathExtension("jpg")
            try writeJPEG(jpeg, properties: [kCGImagePropertyIPTCDictionary: [
                kCGImagePropertyIPTCHeadline: "Embedded headline",
                kCGImagePropertyIPTCKeywords: ["embedded", "portrait"]
            ]] as CFDictionary)
            let photo = try XCTUnwrap(PhotoFile(url: jpeg, kind: .raster))
            let store = XMPStore()
            let empty = try await store.read(sidecar)
            let prior = try await store.apply(XMPPatch(headline: .set("Sidecar headline")), to: sidecar, expected: empty.version)
            let originalJPEG = try Data(contentsOf: jpeg)
            let originalSidecar = try Data(contentsOf: sidecar)
            let plan = try await store.planSidecarWrite(
                XMPPatch(headline: .clear, keywords: .append(["portrait", "news"])), to: sidecar,
                inheritingKeywordsFrom: photo, includePreview: true
            )
            let preview = try XCTUnwrap(plan.preview)
            XCTAssertEqual(plan.expectedVersion, prior.version)
            XCTAssertTrue(preview.willWrite)
            XCTAssertEqual(preview.before.headline, "Sidecar headline")
            XCTAssertEqual(preview.after.headline, "Embedded headline")
            XCTAssertNil(preview.sidecarAfter.metadata.headline)
            XCTAssertEqual(preview.embedded?.headline, "Embedded headline")
            XCTAssertEqual(preview.after.keywords, ["embedded", "portrait", "news"])
            try await store.validate(plan)
            XCTAssertEqual(try Data(contentsOf: sidecar), originalSidecar)

            let saved = try await store.apply(plan)
            XCTAssertEqual(saved.metadata, preview.sidecarAfter.metadata)
            XCTAssertEqual(saved.hasExplicitKeywords, preview.sidecarAfter.hasExplicitKeywords)
            XCTAssertEqual(try Data(contentsOf: jpeg), originalJPEG)
        }
    }

    func testUnsampledPlansGuardReviewedVersionsAndDeferPacketDecoding() async throws {
        try await withFixture { sidecar in
            let store = XMPStore()
            try Data("No XMP packet".utf8).write(to: sidecar)
            let patch = XMPPatch(caption: .set("Assignment"))
            let plan = try await store.planSidecarWrite(patch, to: sidecar)
            XCTAssertNil(plan.preview)
            try await store.validate(plan)
            do {
                _ = try await store.apply(plan)
                XCTFail("Expected invalid XMP to prevent the write")
            } catch let failure as XMPSidecarWriteFailure {
                XCTAssertEqual(failure.publication, .notPublished)
                XCTAssertEqual(failure.underlyingError as? XMPStoreError, .invalidPacket)
            }

            let changed = Data("Another packet".utf8)
            try changed.write(to: sidecar, options: .atomic)
            do {
                try await store.validate(plan)
                XCTFail("Expected the changed version outside the examples to conflict")
            } catch let error as XMPStoreError {
                XCTAssertEqual(error, .conflict)
            }
            do {
                _ = try await store.apply(plan)
                XCTFail("Expected the reviewed version to prevent a stale write")
            } catch let failure as XMPSidecarWriteFailure {
                XCTAssertEqual(failure.publication, .notPublished)
                XCTAssertEqual(failure.underlyingError as? XMPStoreError, .conflict)
            }
            XCTAssertEqual(try Data(contentsOf: sidecar), changed)
        }
    }

    func testBatchSidecarReuseKeepsInheritedKeywordsSpecificToEachSource() async throws {
        try await withFixture { sidecar in
            let store = XMPStore()
            let folder = sidecar.deletingLastPathComponent()
            for keyword in ["first", "second"] {
                let jpg = folder.appending(path: keyword + ".jpg")
                let xmp = folder.appending(path: keyword + ".xmp")
                try writeJPEG(jpg, properties: [kCGImagePropertyIPTCDictionary: [
                    kCGImagePropertyIPTCKeywords: [keyword]
                ]] as CFDictionary)
                let image = try XCTUnwrap(PhotoFile(url: jpg, kind: .raster))
                let plan = try await store.planSidecarWrite(
                    XMPPatch(caption: .set("Assignment"), keywords: .append(["news"])), to: xmp,
                    inheritingKeywordsFrom: image
                )
                let saved = try await store.apply(plan)
                XCTAssertEqual(saved.metadata.keywords, [keyword, "news"])
            }
        }
    }

    func testPlannedWritesCheckCompanionRevisionAndPreviouslyScannedMissingSidecar() async throws {
        try await withFixture { sidecar in
            let jpeg = sidecar.deletingPathExtension().appendingPathExtension("jpg")
            try writeJPEG(jpeg)
            let original = try XCTUnwrap(PhotoFile(url: jpeg, kind: .raster))
            let store = XMPStore()
            let patch = XMPPatch(caption: .set("Assignment"))
            do {
                _ = try await store.planSidecarWrite(patch, to: sidecar, requiresExistingSidecar: true)
                XCTFail("An XMP seen during the scan must still be present to review the change")
            } catch let error as XMPStoreError {
                XCTAssertEqual(error, .sourceChanged)
            }

            let plan = try await store.planSidecarWrite(patch, to: sidecar, sourceFiles: [original])
            try Data(contentsOf: jpeg).write(to: jpeg, options: .atomic)
            do {
                try await store.validate(plan)
                XCTFail("Replacing a companion at the same path invalidates the reviewed plan")
            } catch let error as XMPStoreError {
                XCTAssertEqual(error, .sourceChanged)
            }
            do {
                _ = try await store.apply(plan)
                XCTFail("Expected the reviewed companion revision to prevent publication")
            } catch let failure as XMPSidecarWriteFailure {
                XCTAssertEqual(failure.publication, .notPublished)
                XCTAssertEqual(failure.underlyingError as? XMPStoreError, .sourceChanged)
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: sidecar.path))
        }
    }

    func testPlannedWriteRejectsAMateArrivingAfterPreflightBeforePublication() async throws {
        try await withFixture { sidecar in
            let raw = sidecar.deletingPathExtension().appendingPathExtension("arw")
            let mate = sidecar.deletingPathExtension().appendingPathExtension("jpg")
            let rawBytes = Data("Review fixture camera RAW".utf8)
            let mateBytes = Data("Fixture JPEG arriving after the review".utf8)
            try rawBytes.write(to: raw)
            let store = XMPStore()
            let missing = try await store.read(sidecar)
            _ = try await store.apply(XMPPatch(caption: .set("Reviewed prior caption")), to: sidecar, expected: missing.version)
            let originalSidecar = try Data(contentsOf: sidecar)
            var captures: [PhotoCapture] = []
            for try await scan in PhotoLibrary.scan(raw.deletingLastPathComponent()) where scan.isComplete {
                captures = scan.captures
            }
            let capture = try XCTUnwrap(captures.first)
            XCTAssertEqual(capture.primary.url.resolvingSymlinksInPath(), raw.resolvingSymlinksInPath())
            XCTAssertFalse(capture.isPair)

            let plan = try await store.planSidecarWrite(
                XMPPatch(caption: .set("New caption")), to: sidecar, sourceFiles: [capture.primary],
                validatingCapture: capture
            )
            try await store.validate(plan)
            let writer = XMPStore(beforePublish: { try mateBytes.write(to: mate) })
            do {
                _ = try await writer.apply(plan)
                XCTFail("Expected the final capture-group check to reject a newly arrived mate")
            } catch let failure as XMPSidecarWriteFailure {
                XCTAssertEqual(failure.publication, .notPublished)
                XCTAssertEqual(failure.underlyingError as? XMPStoreError, .sourceChanged)
            }
            XCTAssertEqual(try Data(contentsOf: raw), rawBytes)
            XCTAssertEqual(try Data(contentsOf: mate), mateBytes)
            XCTAssertEqual(try Data(contentsOf: sidecar), originalSidecar)
            let directory = try FileManager.default.contentsOfDirectory(atPath: raw.deletingLastPathComponent().path)
            XCTAssertEqual(Set(directory), Set([raw, mate, sidecar].map(\.lastPathComponent)))
        }
    }

    func testPlannedRatingPreviewShowsExactEmbeddedFractionalAndNewIntegralRating() async throws {
        try await withFixture { sidecar in
            let jpeg = sidecar.deletingPathExtension().appendingPathExtension("jpg")
            let fractional = "+02.5000000000000000000000001"
            try writeJPEGWithLabel("Blue", rating: fractional, to: jpeg)
            let image = try XCTUnwrap(PhotoFile(url: jpeg, kind: .raster))
            let store = XMPStore()
            let plan = try await store.planSidecarWrite(
                XMPPatch(rating: .set(0)), to: sidecar, inheritingKeywordsFrom: image, includePreview: true
            )
            let preview = try XCTUnwrap(plan.preview)
            XCTAssertNil(preview.sidecarBefore.metadata.ratingText)
            XCTAssertNil(preview.before.rating)
            XCTAssertEqual(preview.before.ratingText, fractional)
            XCTAssertEqual(preview.embedded?.ratingText, fractional)
            XCTAssertEqual(preview.after.ratingText, "0")
            XCTAssertEqual(XMPMetadata(rating: -1).ratingText, "-1")
            XCTAssertFalse(FileManager.default.fileExists(atPath: sidecar.path))
            let written = try await store.apply(plan)
            XCTAssertEqual(written.metadata.ratingText, preview.after.ratingText)
        }
    }

    func testPlannedWriteClassifiesFailuresBeforeAndAfterPublication() async throws {
        try await withFixture { sidecar in
            let clean = XMPStore()
            let plan = try await clean.planSidecarWrite(XMPPatch(keywords: .append(["reviewed"])), to: sidecar)
            let beforePublication = XMPStore(beforePublish: { throw XMPStoreError.io("Injected staging failure", ENOSPC) })
            do {
                _ = try await beforePublication.apply(plan)
                XCTFail("Expected a failure before the exchange")
            } catch let failure as XMPSidecarWriteFailure {
                XCTAssertEqual(failure.publication, .notPublished)
                XCTAssertEqual(failure.underlyingError as? XMPStoreError, .io("Injected staging failure", ENOSPC))
            }
            try await clean.validate(plan)
            XCTAssertFalse(FileManager.default.fileExists(atPath: sidecar.path))

            let external = Data("External data after publication".utf8)
            let afterPublication = XMPStore(beforePublish: {}, afterExchange: {
                try? external.write(to: sidecar, options: .atomic)
            })
            do {
                _ = try await afterPublication.apply(plan)
                XCTFail("Expected failed readback after a successful publication")
            } catch let failure as XMPSidecarWriteFailure {
                XCTAssertEqual(failure.publication, .uncertain)
                XCTAssertEqual(failure.underlyingError as? XMPStoreError, .conflict)
            }
            XCTAssertEqual(try Data(contentsOf: sidecar), external)
        }
    }

    func testPlannedWriteClassifiesAVerifiedInverseSwapAsNotPublished() async throws {
        try await withFixture { sidecar in
            let clean = XMPStore()
            let empty = try await clean.read(sidecar)
            _ = try await clean.apply(XMPPatch(caption: .set("Original caption")), to: sidecar, expected: empty.version)
            let plan = try await clean.planSidecarWrite(XMPPatch(caption: .set("Batch caption")), to: sidecar)
            let external = Data("Written by another app after the final check".utf8)
            let writer = XMPStore(beforePublish: { try external.write(to: sidecar, options: .atomic) })

            do {
                _ = try await writer.apply(plan)
                XCTFail("Expected the displaced version to prevent the batch write")
            } catch let failure as XMPSidecarWriteFailure {
                XCTAssertEqual(failure.publication, .notPublished)
                XCTAssertEqual(failure.underlyingError as? XMPStoreError, .conflict)
            }

            XCTAssertEqual(try Data(contentsOf: sidecar), external)
            let entries = try FileManager.default.contentsOfDirectory(atPath: sidecar.deletingLastPathComponent().path)
            XCTAssertEqual(entries, [sidecar.lastPathComponent])
        }
    }

    func testPlannedWritePreservesDisplacedVersionWhenAnotherWriterChangesThePublicFile() async throws {
        try await withFixture { sidecar in
            let clean = XMPStore()
            let empty = try await clean.read(sidecar)
            _ = try await clean.apply(XMPPatch(caption: .set("Original caption")), to: sidecar, expected: empty.version)
            let plan = try await clean.planSidecarWrite(XMPPatch(caption: .set("Batch caption")), to: sidecar)
            let displaced = Data("Written shortly before the exchange".utf8)
            let latest = Data("Written after the exchange".utf8)
            let writer = XMPStore(beforePublish: { try displaced.write(to: sidecar, options: .atomic) }, afterExchange: {
                try? latest.write(to: sidecar, options: .atomic)
            })

            do {
                _ = try await writer.apply(plan)
                XCTFail("Expected the later public version to prevent inverse swap")
            } catch let failure as XMPSidecarWriteFailure {
                XCTAssertEqual(failure.publication, .uncertain)
                guard case let .recoveryCopy(copy) = failure.underlyingError as? XMPStoreError else {
                    return XCTFail("Expected the displaced file to be retained")
                }
                XCTAssertEqual(try Data(contentsOf: copy), displaced)
            }

            XCTAssertEqual(try Data(contentsOf: sidecar), latest)
        }
    }

    func testPlannedWriteStaysUncertainWhenThePublicDirectoryIsReplaced() async throws {
        try await withFixture { sidecar in
            let folder = sidecar.deletingLastPathComponent()
            let moved = folder.deletingLastPathComponent().appendingPathComponent("FrameReview-Moved-(UUID())", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: moved) }
            let clean = XMPStore()
            let empty = try await clean.read(sidecar)
            _ = try await clean.apply(XMPPatch(caption: .set("Original caption")), to: sidecar, expected: empty.version)
            let plan = try await clean.planSidecarWrite(XMPPatch(caption: .set("Batch caption")), to: sidecar)
            let displaced = Data("Written shortly before the exchange".utf8)
            let visible = Data("Owned by the new folder".utf8)
            let writer = XMPStore(beforePublish: { try displaced.write(to: sidecar, options: .atomic) }, afterExchange: {
                try? FileManager.default.moveItem(at: folder, to: moved)
                try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
                try? visible.write(to: sidecar, options: .atomic)
            })

            do {
                _ = try await writer.apply(plan)
                XCTFail("Expected the directory identity change to prevent inverse swap")
            } catch let failure as XMPSidecarWriteFailure {
                XCTAssertEqual(failure.publication, .uncertain)
                guard case let .recoveryCopy(copy) = failure.underlyingError as? XMPStoreError else {
                    return XCTFail("Expected the displaced file to be retained")
                }
                XCTAssertEqual(try Data(contentsOf: moved.appendingPathComponent(copy.lastPathComponent)), displaced)
            }

            let actual = try await clean.read(moved.appendingPathComponent(sidecar.lastPathComponent))
            XCTAssertEqual(actual.metadata.caption, "Batch caption")
            XCTAssertEqual(try Data(contentsOf: sidecar), visible)
        }
    }

    func testUnpreviewedWriteUsesTheReviewedShortDateLocaleAndCalendar() async throws {
        try await withFixture { sidecar in
            let raw = sidecar.deletingPathExtension().appendingPathExtension("arw")
            try Data("Readable RAW without ImageIO metadata".utf8).write(to: raw)
            let birth = try XCTUnwrap(ISO8601DateFormatter().date(from: "2001-01-02T03:04:05Z"))
            try FileManager.default.setAttributes([.creationDate: birth], ofItemAtPath: raw.path)
            let photo = try XCTUnwrap(PhotoFile(url: raw, kind: .raw))
            let store = XMPStore()
            let locale = Locale(identifier: "th_TH")
            let calendar = Calendar(identifier: .buddhist)
            let expected = try XCTUnwrap(XMPDateCreatedSource.shortCaptureDay("2001-01-02", locale: locale, calendar: calendar))
            let plan = try await store.planSidecarWrite(
                XMPPatch(caption: .set("{date} {shot}"), templateVariableStyle: .photoMechanic), to: sidecar,
                inheritingKeywordsFrom: photo, fixedDateTimeZone: .gmt, locale: locale, calendar: calendar
            )
            let saved = try await store.apply(plan)
            XCTAssertEqual(saved.metadata.caption, "\(expected) \(expected)")
        }
    }

    func testPhotoMechanicVariablesRespectClearsAndResolveOnlyAuthoredTemplateText() async throws {
        try await withFixture { sidecar in
            let store = XMPStore()
            let empty = try await store.read(sidecar)
            let prior = try await store.apply(
                XMPPatch(caption: .set("Archive caption {city}"), iptc: [.country: .set(.text("Prior country"))]),
                to: sidecar, expected: empty.version
            )
            let expanded = try await store.apply(
                XMPPatch(
                    caption: .set("{city} | {country} | "), captionPlacement: .prefix,
                    iptc: [.city: .set(.text("Local desk {day0}")), .country: .clear],
                    templateVariableStyle: .photoMechanic
                ),
                to: sidecar, expected: prior.version
            )
            XCTAssertEqual(expanded.metadata.caption, "Local desk {day0} |  | Archive caption {city}")
            let unchanged = try Data(contentsOf: sidecar)
            do {
                _ = try await store.apply(
                    XMPPatch(headline: .set("{unknown}"), templateVariableStyle: .photoMechanic),
                    to: sidecar, expected: expanded.version
                )
                XCTFail("An unsupported native variable must prevent the edit.")
            } catch let error as PhotoMechanicTemplateError {
                XCTAssertEqual(error, .unsupported(["Headline variables or code replacements"]))
            }
            XCTAssertEqual(try Data(contentsOf: sidecar), unchanged)
        }
    }

    func testPhotoMechanicCreditVariableUsesTemplateAndAuthoritativePhotoMetadata() async throws {
        try await withFixture { sidecar in
            let jpeg = sidecar.deletingPathExtension().appendingPathExtension("jpg")
            try writeJPEG(jpeg)
            let packet = Data("""
                <x:xmpmeta xmlns:x="adobe:ns:meta/">
                  <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
                    <rdf:Description rdf:about="" xmlns:photoshop="http://ns.adobe.com/photoshop/1.0/"
                        photoshop:Credit="Embedded desk"/>
                  </rdf:RDF>
                </x:xmpmeta>
                """.utf8)
            let imageData = try Data(contentsOf: jpeg)
            try JPEGTestFixture.inserting([try JPEGTestFixture.xmpSegment(packet)], in: imageData).write(to: jpeg)
            let image = try XCTUnwrap(PhotoFile(url: jpeg, kind: .raster))
            let store = XMPStore()
            let template = XMPPatch(caption: .set("Credit: [{credit}]"), templateVariableStyle: .photoMechanic)
            let before = try await store.read(sidecar)
            let inherited = try await store.apply(template, to: sidecar, expected: before.version, inheritingKeywordsFrom: image)
            XCTAssertEqual(inherited.metadata.caption, "Credit: [Embedded desk]")

            var withCredit = template
            withCredit.credit = .set("Template desk")
            let authored = try await store.apply(withCredit, to: sidecar, expected: inherited.version, inheritingKeywordsFrom: image)
            XCTAssertEqual(authored.metadata.caption, "Credit: [Template desk]")

            let existing = try await store.apply(template, to: sidecar, expected: authored.version, inheritingKeywordsFrom: image)
            XCTAssertEqual(existing.metadata.caption, "Credit: [Template desk]")

            var clearCredit = template
            clearCredit.credit = .clear
            let cleared = try await store.apply(clearCredit, to: sidecar, expected: existing.version, inheritingKeywordsFrom: image)
            XCTAssertEqual(cleared.metadata.caption, "Credit: []")

            let empty = try await store.apply(XMPPatch(credit: .set("")), to: sidecar, expected: cleared.version)
            let ownsEmpty = try await store.apply(template, to: sidecar, expected: empty.version, inheritingKeywordsFrom: image)
            XCTAssertEqual(ownsEmpty.metadata.caption, "Credit: []")
        }
    }

    func testPhotoMechanicVariablesUseCreationDayOnReadableRawWithoutEmbeddedMetadata() async throws {
        try await withFixture { sidecar in
            let raw = sidecar.deletingLastPathComponent().appending(path: "Unsupported.ARW")
            try Data("Readable RAW without an ImageIO decoder".utf8).write(to: raw)
            let birth = try XCTUnwrap(ISO8601DateFormatter().date(from: "2001-01-02T03:04:05Z"))
            try FileManager.default.setAttributes([.creationDate: birth], ofItemAtPath: raw.path)
            let image = try XCTUnwrap(PhotoFile(url: raw, kind: .raw))
            let utc = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
            let store = XMPStore()
            let before = try await store.read(sidecar)
            let saved = try await store.apply(
                XMPPatch(caption: .set("Location: {city}. Day: {day0}."), templateVariableStyle: .photoMechanic),
                to: sidecar, expected: before.version, inheritingKeywordsFrom: image, fixedDateTimeZone: utc
            )
            XCTAssertEqual(saved.metadata.caption, "Location: . Day: 02.")
        }
    }

    func testTodayResolvesToTheOperationsLocalDayAcrossNewYear() throws {
        let instant = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-31T23:45:00Z"))
        let eastern = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        let kathmandu = try XCTUnwrap(TimeZone(identifier: "Asia/Kathmandu"))
        let template = XMPPatch(caption: .set("Assignment"), dateCreatedSource: .today)
        let before = template.resolvingToday(on: instant, in: eastern)
        let after = template.resolvingToday(on: instant, in: kathmandu)
        XCTAssertEqual(before, XMPPatch(caption: .set("Assignment"), dateCreatedSource: .fixedDay("2026-12-31")))
        XCTAssertEqual(after, XMPPatch(caption: .set("Assignment"), dateCreatedSource: .fixedDay("2027-01-01")))
        XCTAssertEqual(template.dateCreatedSource, .today)
        XCTAssertEqual(before.resolvingToday(on: instant, in: kathmandu), before)
    }

    func testWritesCaptureOneFieldsAndReadsAPersistedSidecar() async throws {
        try await withFixture { sidecar in
            let store = XMPStore()
            let start = try await store.read(sidecar)
            XCTAssertFalse(start.version.exists)
            let metadata = XMPMetadata(
                rating: 4,
                caption: "Tour de café\nPortrait & rehearsal",
                headline: "Opening night",
                keywords: ["Boston", "Music", "Youth"],
                creator: "David",
                credit: "News desk",
                copyright: "© 2026"
            )
            let saved = try await store.save(metadata, to: sidecar, expected: start.version)
            XCTAssertTrue(saved.version.exists)
            XCTAssertEqual(saved.metadata, metadata)
            let afterRelaunch = try await XMPStore().read(sidecar)
            XCTAssertEqual(afterRelaunch, saved)
        }
    }

    func testPatchMergesExistingRDFWithoutRewritingUnrelatedValues() async throws {
        try await withFixture { sidecar in
            try Data(
                """
                <?xpacket begin="\u{FEFF}" id="W5M0MpCehiHzreSzNTczkc9d"?>
                <x:xmpmeta xmlns:x="adobe:ns:meta/">
                  <r:RDF xmlns:r="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
                    <r:Description r:about="" xmlns:alt="http://purl.org/dc/elements/1.1/"
                      xmlns:m="http://ns.adobe.com/xap/1.0/" xmlns:c="http://example.test/custom/"
                      m:Rating="2" c:OtherAttribute="keep">
                      <alt:description><r:Alt><r:li xml:lang="x-default">before</r:li><r:li xml:lang="fr">garder</r:li></r:Alt></alt:description>
                      <alt:subject><r:Bag><r:li>portrait</r:li></r:Bag></alt:subject>
                      <alt:creator><r:Seq><r:li>old</r:li><r:li>other creator</r:li></r:Seq></alt:creator>
                      <c:Opaque r:parseType="Resource"><c:code>unchanged</c:code></c:Opaque>
                    </r:Description>
                    <r:Description r:about="urn:external:thing" xmlns:m="http://ns.adobe.com/xap/1.0/" m:Rating="5"/>
                  </r:RDF>
                </x:xmpmeta>
                <?xpacket end="w"?>
                """.utf8
            ).write(to: sidecar)
            let store = XMPStore()
            let start = try await store.read(sidecar)
            XCTAssertEqual(start.metadata.rating, 2)
            let saved = try await store.apply(
                XMPPatch(rating: .set(3), caption: .set("Updated"), keywords: .append(["portrait", "music"]), creator: .set("new")),
                to: sidecar,
                expected: start.version
            )
            XCTAssertEqual(saved.metadata.keywords, ["portrait", "music"])
            XCTAssertEqual(saved.metadata.rating, 3)
            XCTAssertEqual(saved.metadata.creator, "new")
            let clear = try await store.apply(XMPPatch(caption: .clear), to: sidecar, expected: saved.version)
            XCTAssertNil(clear.metadata.caption)
            let document = try XMLDocument(contentsOf: sidecar, options: [.nodeLoadExternalEntitiesNever])
            XCTAssertEqual(try document.nodes(forXPath: "//*[@xml:lang = 'fr']").first?.stringValue, "garder")
            XCTAssertEqual(try document.nodes(forXPath: "//*[local-name() = 'code']").first?.stringValue, "unchanged")
            XCTAssertEqual(try document.nodes(forXPath: "//@*[local-name() = 'OtherAttribute']").first?.stringValue, "keep")
            XCTAssertEqual(try document.nodes(forXPath: "//*[local-name() = 'creator']//*[local-name() = 'li']").map(\.stringValue), ["new", "other creator"])
            XCTAssertEqual(try document.nodes(forXPath: "//*[@*[local-name() = 'about'] = 'urn:external:thing']/@*[local-name() = 'Rating']").first?.stringValue, "5")

            let beforeCreatorClear = try Data(contentsOf: sidecar)
            for creator: XMPChange<String> in [.clear, .set("")] {
                do {
                    _ = try await store.apply(XMPPatch(creator: creator), to: sidecar, expected: clear.version)
                    XCTFail("A primary creator clear must preserve the contributor list.")
                } catch let error as XMPStoreError {
                    XCTAssertEqual(error, .unsupportedProperty("dc:creator"))
                }
                XCTAssertEqual(try Data(contentsOf: sidecar), beforeCreatorClear)
            }
        }
    }

    func testQualifiedKeywordBagFailsClosedWhenReplacingOrClearingButAppendsInPlace() async throws {
        try await withFixture { sidecar in
            let input = opaqueRDF("""
              <dc:subject opaque:property="retained">
                <rdf:Bag opaque:array="retained"><rdf:li opaque:item="retained">Prior</rdf:li></rdf:Bag>
              </dc:subject>
              """)
            try input.write(to: sidecar)
            let store = XMPStore()
            let before = try await store.read(sidecar)
            for edit: XMPKeywordsChange in [.replace(["New"]), .replace([]), .clear] {
                try await assertOpaqueWriteRejected(XMPPatch(keywords: edit), property: "dc:subject", current: before,
                                                    sidecar: sidecar, bytes: input, store: store)
            }

            let same = try await store.apply(XMPPatch(keywords: .replace(["Prior"])), to: sidecar, expected: before.version)
            XCTAssertEqual(same, before)
            XCTAssertEqual(try Data(contentsOf: sidecar), input)
            let appended = try await store.apply(XMPPatch(keywords: .append(["New"])), to: sidecar, expected: before.version)
            XCTAssertEqual(appended.metadata.keywords, ["Prior", "New"])
            let document = try XMLDocument(contentsOf: sidecar, options: [.nodeLoadExternalEntitiesNever])
            for attribute in ["property", "array", "item"] {
                XCTAssertEqual(try document.nodes(forXPath: "//@*[local-name()='\(attribute)']").map(\.stringValue), ["retained"])
            }
        }
    }

    func testUnrelatedEditPreservesQualifiedSupplementalCategorySpace() async throws {
        try await withFixture { sidecar in
            let input = opaqueRDF("""
              <ps:SupplementalCategories xmlns:r="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
                <r:Bag>
                  <r:li xmlns:q="https://example.test/qualified/" q:item="retained" opaque:rank="one"> </r:li>
                  <r:li>Two</r:li>
                </r:Bag>
              </ps:SupplementalCategories>
              """)
            try input.write(to: sidecar)
            let store = XMPStore()
            let before = try await store.read(sidecar)
            XCTAssertEqual(before.metadata.iptc[.supplementalCategories], .list([" ", "Two"]))

            let saved = try await store.apply(XMPPatch(rating: .set(3)), to: sidecar, expected: before.version)
            let readback = try await store.read(sidecar)
            XCTAssertEqual(readback.metadata.rating, 3)
            XCTAssertEqual(readback.metadata.iptc[.supplementalCategories], .list([" ", "Two"]))
            let bytes = try Data(contentsOf: sidecar)
            let document = try XMLDocument(data: bytes, options: [.nodeLoadExternalEntitiesNever])
            let item = try XCTUnwrap(document.nodes(forXPath: "//*[local-name()='SupplementalCategories']//*[local-name()='li']").first as? XMLElement)
            XCTAssertEqual(item.name, "r:li")
            XCTAssertEqual(item.attribute(forLocalName: "item", uri: "https://example.test/qualified/")?.name, "q:item")
            XCTAssertEqual(item.attribute(forLocalName: "item", uri: "https://example.test/qualified/")?.stringValue, "retained")
            XCTAssertEqual(item.attribute(forLocalName: "rank", uri: "https://example.test/opaque/")?.stringValue, "one")
            XCTAssertNotNil(String(decoding: bytes, as: UTF8.self).range(of: #"<r:li\b[^>]*> </r:li>"#, options: .regularExpression))

            for edit: XMPChange<String> in [.set("New"), .clear] {
                try await assertOpaqueWriteRejected(
                    XMPPatch(supplementalCategoryEdits: [.first: edit]), property: "photoshop:SupplementalCategories",
                    current: saved, sidecar: sidecar, bytes: bytes, store: store
                )
            }
        }
    }

    func testQualifiedScalarKeywordsCannotBeDiscardedWhenConvertingToABag() async throws {
        try await withFixture { sidecar in
            let input = opaqueRDF("<dc:subject opaque:id=\"retained\">Prior</dc:subject>")
            try input.write(to: sidecar)
            let store = XMPStore()
            let before = try await store.read(sidecar)
            XCTAssertEqual(before.metadata.keywords, ["Prior"])
            try await assertOpaqueWriteRejected(XMPPatch(keywords: .append(["New"])), property: "dc:subject", current: before,
                                                sidecar: sidecar, bytes: input, store: store)

            try opaqueRDF("<dc:subject>Prior</dc:subject>").write(to: sidecar)
            let plain = try await store.read(sidecar)
            let appended = try await store.apply(XMPPatch(keywords: .append(["New"])), to: sidecar, expected: plain.version)
            XCTAssertEqual(appended.metadata.keywords, ["Prior", "New"])
        }
    }

    func testGuardedLiteralLanguageAndCreatorDetachesKeepOpaqueMetadata() async throws {
        try await withFixture { sidecar in
            let fixtures: [(String, XMPPatch, String)] = [
                ("<ps:Headline opaque:id=\"retained\">Heading</ps:Headline>", XMPPatch(headline: .clear), "photoshop:Headline"),
                ("<dc:description><rdf:Alt><rdf:li xml:lang=\"x-default\" opaque:id=\"retained\">Prior</rdf:li></rdf:Alt></dc:description>",
                 XMPPatch(caption: .clear), "dc:description"),
                ("<dc:rights><rdf:Alt opaque:id=\"retained\"><rdf:li xml:lang=\"x-default\">Owner</rdf:li></rdf:Alt></dc:rights>",
                 XMPPatch(copyright: .clear), "dc:rights"),
                ("<dc:description opaque:id=\"retained\">Prior</dc:description>", XMPPatch(caption: .set("Replacement")), "dc:description"),
                ("<dc:creator><rdf:Seq><rdf:li opaque:id=\"retained\">Prior</rdf:li></rdf:Seq></dc:creator>",
                 XMPPatch(creator: .clear), "dc:creator"),
                ("<dc:creator opaque:id=\"retained\">Prior</dc:creator>", XMPPatch(creator: .set("Replacement")), "dc:creator")
            ]
            let store = XMPStore()
            for (property, patch, expected) in fixtures {
                let input = opaqueRDF(property)
                try input.write(to: sidecar)
                let before = try await store.read(sidecar)
                try await assertOpaqueWriteRejected(patch, property: expected, current: before,
                                                    sidecar: sidecar, bytes: input, store: store)
            }
        }
    }

    func testRemovingPlainDefaultFromQualifiedLanguageArrayKeepsOtherLanguagesAndTheirQualifiers() async throws {
        try await withFixture { sidecar in
            try opaqueRDF("""
              <dc:description opaque:property="retained"><rdf:Alt opaque:array="retained">
                <rdf:li xml:lang="x-default">English default</rdf:li>
                <rdf:li xml:lang="fr" opaque:item="retained">Description française</rdf:li>
              </rdf:Alt></dc:description>
              """).write(to: sidecar)
            let store = XMPStore()
            let before = try await store.read(sidecar)
            let cleared = try await store.apply(XMPPatch(caption: .clear), to: sidecar, expected: before.version)
            XCTAssertNil(cleared.metadata.caption)
            let document = try XMLDocument(contentsOf: sidecar, options: [.nodeLoadExternalEntitiesNever])
            XCTAssertEqual(try document.nodes(forXPath: "//*[@xml:lang='fr']").map(\.stringValue), ["Description française"])
            for attribute in ["property", "array", "item"] {
                XCTAssertEqual(try document.nodes(forXPath: "//@*[local-name()='\(attribute)']").map(\.stringValue), ["retained"])
            }
        }
    }

    private func opaqueRDF(_ input: String) -> Data {
        Data("""
        <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
          <rdf:Description rdf:about="" xmlns:dc="http://purl.org/dc/elements/1.1/"
            xmlns:ps="http://ns.adobe.com/photoshop/1.0/" xmlns:opaque="https://example.test/opaque/">
            \(input)
          </rdf:Description>
        </rdf:RDF>
        """.utf8)
    }

    private func assertOpaqueWriteRejected(
        _ patch: XMPPatch, property: String, current: XMPSnapshot, sidecar: URL, bytes: Data, store: XMPStore
    ) async throws {
        do {
            _ = try await store.apply(patch, to: sidecar, expected: current.version)
            XCTFail("Expected opaque qualifiers on \(property) to prevent replacement")
        } catch let error as XMPStoreError {
            XCTAssertEqual(error, .unsupportedProperty(property))
        }
        XCTAssertEqual(try Data(contentsOf: sidecar), bytes)
    }

    func testRejectsStaleWriterAndDoesNotChangeExistingSidecar() async throws {
        try await withFixture { sidecar in
            let writer = XMPStore()
            let old = try await writer.read(sidecar)
            let first = try await writer.apply(XMPPatch(rating: .set(2)), to: sidecar, expected: old.version)
            let updated = try await XMPStore().apply(
                XMPPatch(caption: .set("External edit")),
                to: sidecar,
                expected: first.version
            )
            let currentData = try Data(contentsOf: sidecar)
            do {
                _ = try await writer.apply(XMPPatch(rating: .set(5)), to: sidecar, expected: first.version)
                XCTFail("Expected an optimistic conflict")
            } catch let error as XMPStoreError {
                XCTAssertEqual(error, .conflict)
            }
            XCTAssertEqual(try Data(contentsOf: sidecar), currentData)
            let current = try await writer.read(sidecar)
            XCTAssertEqual(current, updated)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: sidecar.deletingLastPathComponent().path), [sidecar.lastPathComponent])
        }
    }

    func testConcurrentReplacementBetweenPreflightAndPublishIsRestored() async throws {
        try await withFixture { sidecar in
            let normal = XMPStore()
            let missing = try await normal.read(sidecar)
            let start = try await normal.apply(
                XMPPatch(caption: .set("First save")), to: sidecar, expected: missing.version
            )
            let rival = sidecar.deletingLastPathComponent().appendingPathComponent("rival.xmp")
            _ = try await normal.save(XMPMetadata(caption: "Concurrent edit"), to: rival, expected: missing.version)
            let rivalData = try Data(contentsOf: rival)
            let racingWriter = XMPStore(beforePublish: {
                try rivalData.write(to: sidecar, options: .atomic)
            })
            do {
                _ = try await racingWriter.apply(XMPPatch(rating: .set(5)), to: sidecar, expected: start.version)
                XCTFail("Expected a conflict after the concurrent replacement")
            } catch let error as XMPStoreError {
                XCTAssertEqual(error, .conflict)
            }
            XCTAssertEqual(try Data(contentsOf: sidecar), rivalData)
            let parent = sidecar.deletingLastPathComponent()
            XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: parent.path)), ["rival.xmp", "Fixture.xmp"])
        }
    }

    func testRejectsDocumentTypeAndSymlinkSidecars() async throws {
        try await withFixture { sidecar in
            let store = XMPStore()
            let dtd = Data(
                """
                <!DOCTYPE x:xmpmeta [ <!ENTITY indirect SYSTEM "file:///private/test-unreadable"> ]>
                <x:xmpmeta xmlns:x="adobe:ns:meta/">&indirect;</x:xmpmeta>
                """.utf8
            )
            try dtd.write(to: sidecar)
            do {
                _ = try await store.read(sidecar)
                XCTFail("Expected document type rejection")
            } catch let error as XMPStoreError {
                XCTAssertEqual(error, .invalidPacket)
            }

            let symbolicLink = sidecar.deletingLastPathComponent().appendingPathComponent("Ref.xmp")
            try FileManager.default.createSymbolicLink(at: symbolicLink, withDestinationURL: sidecar)
            do {
                _ = try await store.read(symbolicLink)
                XCTFail("Expected symbolic link rejection")
            } catch let error as XMPStoreError {
                XCTAssertEqual(error, .invalidLocation)
            }
            XCTAssertEqual(try Data(contentsOf: sidecar), dtd)
        }
    }

    func testExplicitEmptyValuesSurviveRelaunchForInheritedMetadata() async throws {
        try await withFixture { sidecar in
            let store = XMPStore()
            let start = try await store.read(sidecar)
            XCTAssertFalse(start.hasExplicitKeywords)
            let patch = XMPPatch(caption: .set(""), keywords: .replace([]))
            let saved = try await store.apply(patch, to: sidecar, expected: start.version)
            XCTAssertEqual(saved.metadata.caption, "")
            XCTAssertTrue(saved.hasExplicitKeywords)
            let persisted = try await XMPStore().read(sidecar)
            XCTAssertEqual(persisted, saved)
            let cleared = try await store.apply(
                XMPPatch(caption: .clear, keywords: .clear), to: sidecar, expected: persisted.version
            )
            XCTAssertNil(cleared.metadata.caption)
            XCTAssertFalse(cleared.hasExplicitKeywords)
        }
    }

    func testEmbeddedImageIOReadOnlyHandoff() async throws {
        try await withFixture { sidecar in
            let writer = XMPStore()
            let empty = try await writer.read(sidecar)
            let metadata = XMPMetadata(rating: 5, caption: "Test image caption", keywords: ["Color"])
            _ = try await writer.save(metadata, to: sidecar, expected: empty.version)
            let jpeg = sidecar.deletingPathExtension().appendingPathExtension("jpg")
            let packet = try Data(contentsOf: sidecar)
            let xmp = try XCTUnwrap(CGImageMetadataCreateFromXMPData(packet as CFData))
            try writeJPEG(jpeg, xmp: xmp)
            let repeated = try await writer.readEmbedded(jpeg)
            XCTAssertEqual(repeated, metadata)
            let missingSidecar = sidecar.deletingLastPathComponent().appendingPathComponent("Other.xmp")
            let embeddedRating = try await writer.readRating(sidecar: missingSidecar, embedded: jpeg)
            XCTAssertEqual(embeddedRating, 5)
            let previous = try await writer.read(sidecar)
            _ = try await writer.apply(XMPPatch(rating: .set(0)), to: sidecar, expected: previous.version)
            let sidecarRating = try await writer.readRating(sidecar: sidecar, embedded: jpeg)
            XCTAssertEqual(sidecarRating, 0)
        }
    }

    func testFractionalSidecarRatingPreservesItsTextAndTakesPrecedenceOverEmbeddedStars() async throws {
        try await withFixture { sidecar in
            let image = sidecar.deletingPathExtension().appendingPathExtension("jpg")
            try writeJPEGWithLabel("Blue", rating: "4", to: image)
            let fractional = "+02.5000000000000000000000001"
            try Data("""
                <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
                  <rdf:Description rdf:about="" xmlns:xmp="http://ns.adobe.com/xap/1.0/" xmp:Rating="\(fractional)"/>
                </rdf:RDF>
                """.utf8).write(to: sidecar)

            let store = XMPStore()
            let start = try await store.read(sidecar)
            XCTAssertTrue(start.metadata.hasExplicitRating)
            XCTAssertNil(start.metadata.rating)
            let marks = try await store.readReviewMarks(sidecar: sidecar, embedded: image)
            XCTAssertNil(marks.rating)
            XCTAssertEqual(marks.label, "Blue")
            let rating = try await store.readRating(sidecar: sidecar, embedded: image)
            XCTAssertNil(rating)

            let saved = try await store.apply(XMPPatch(caption: .set("New caption")), to: sidecar, expected: start.version)
            XCTAssertEqual(saved.metadata.caption, "New caption")
            XCTAssertTrue(saved.metadata.hasExplicitRating)
            let document = try XMLDocument(contentsOf: sidecar, options: [.nodeLoadExternalEntitiesNever])
            XCTAssertEqual(try document.nodes(forXPath: "//@*[local-name()='Rating']").first?.stringValue, fractional)

            let cleared = try await store.apply(XMPPatch(rating: .clear), to: sidecar, expected: saved.version)
            XCTAssertFalse(cleared.metadata.hasExplicitRating)
            let clearedDocument = try XMLDocument(contentsOf: sidecar, options: [.nodeLoadExternalEntitiesNever])
            XCTAssertTrue(try clearedDocument.nodes(forXPath: "//@*[local-name()='Rating']").isEmpty)
            let revealedRating = try await store.readRating(sidecar: sidecar, embedded: image)
            XCTAssertEqual(revealedRating, 4)
        }
    }

    func testJPEGFractionalRatingSurvivesAnUnrelatedEmbedAndCanBeReplaced() async throws {
        try await withFixture { sidecar in
            let image = sidecar.deletingPathExtension().appendingPathExtension("jpg")
            try writeJPEGWithLabel("Purple", rating: ".2500", to: image)
            let file = try XCTUnwrap(PhotoFile(url: image, kind: .raster))
            let store = XMPStore()
            let start = try await store.readJPEG(file)
            XCTAssertTrue(start.metadata.hasExplicitRating)
            XCTAssertNil(start.metadata.rating)
            let embedded = try await store.readEmbedded(image)
            XCTAssertEqual(embedded.label, "Purple")
            XCTAssertTrue(embedded.hasExplicitRating)
            XCTAssertNil(embedded.rating)

            let result = try await store.embedJPEG(XMPPatch(caption: .set("Embedded caption")), in: file, expected: start.version)
            XCTAssertEqual(result.snapshot.metadata.caption, "Embedded caption")
            XCTAssertTrue(result.snapshot.metadata.hasExplicitRating)
            let data = try Data(contentsOf: image)
            let packet = try XCTUnwrap(JPEGXMPLayout(data).packet(in: data))
            let document = try XMLDocument(data: packet, options: [.nodeLoadExternalEntitiesNever])
            XCTAssertEqual(try document.nodes(forXPath: "//@*[local-name()='Rating']").first?.stringValue, ".2500")
            let replaced = try await store.embedJPEG(XMPPatch(rating: .set(3)), in: result.image, expected: result.snapshot.version)
            XCTAssertTrue(replaced.snapshot.metadata.hasExplicitRating)
            XCTAssertEqual(replaced.snapshot.metadata.rating, 3)
        }
    }

    func testEmbedsSavedFractionalRatingExactlyWithOrWithoutAnotherEdit() async throws {
        let fractional = "+02.5000000000000000000000001"
        for caption: String? in [nil, "Saved caption"] {
            try await withFixture { sidecar in
                let image = sidecar.deletingPathExtension().appendingPathExtension("jpg")
                if caption == nil {
                    try writeJPEG(image)
                } else {
                    try writeJPEGWithLabel("Blue", rating: "4", to: image)
                }
                let captionElement = caption.map {
                    "<dc:description><rdf:Alt><rdf:li xml:lang=\"x-default\">\($0)</rdf:li></rdf:Alt></dc:description>"
                } ?? ""
                let savedPacket = Data("""
                    <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
                      <rdf:Description rdf:about="" xmlns:xmp="http://ns.adobe.com/xap/1.0/"
                        xmlns:dc="http://purl.org/dc/elements/1.1/" xmp:Rating="\(fractional)">\(captionElement)</rdf:Description>
                    </rdf:RDF>
                    """.utf8)
                try savedPacket.write(to: sidecar)

                let store = XMPStore()
                let file = try XCTUnwrap(PhotoFile(url: image, kind: .raster))
                let updated = try await store.embedSavedMetadata(from: sidecar, in: file)
                XCTAssertNotEqual(updated.revision, file.revision)
                let readback = try await store.readJPEG(updated)
                XCTAssertTrue(readback.metadata.hasExplicitRating)
                XCTAssertNil(readback.metadata.rating)
                XCTAssertEqual(readback.metadata.caption, caption)
                XCTAssertEqual(readback.metadata.label, caption == nil ? nil : "Blue")
                let bytes = try Data(contentsOf: image)
                let packet = try XCTUnwrap(JPEGXMPLayout(bytes).packet(in: bytes))
                let document = try XMLDocument(data: packet, options: [.nodeLoadExternalEntitiesNever])
                let rating = try document.nodes(forXPath: "//*[local-name()='Rating'] | //@*[local-name()='Rating']")
                XCTAssertEqual(rating.map(\.stringValue), [fractional])
                let repeated = try await store.embedSavedMetadata(from: sidecar, in: updated)
                XCTAssertEqual(repeated, updated)
                XCTAssertEqual(try Data(contentsOf: image), bytes)
                XCTAssertEqual(try Data(contentsOf: sidecar), savedPacket)
            }
        }
    }

    func testMalformedAndOutOfRangeDecimalRatingsRemainUnsupported() async throws {
        try await withFixture { sidecar in
            let store = XMPStore()
            for text in ["-0.01", "-1.1", "5.000000000000000000000000001", "2e0", "."] {
                try Data("""
                    <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
                      <rdf:Description rdf:about="" xmlns:xmp="http://ns.adobe.com/xap/1.0/" xmp:Rating="\(text)"/>
                    </rdf:RDF>
                    """.utf8).write(to: sidecar)
                do {
                    _ = try await store.read(sidecar)
                    XCTFail("Expected an unsupported XMP rating for \(text)")
                } catch let error as XMPStoreError {
                    XCTAssertEqual(error, .unsupportedProperty("xmp:Rating"))
                }
            }
        }
    }

    func testStopAfterFinalPublicationKeepsBatchAndHistoryReceiptsWithoutAWorkspace() async throws {
        try await withFixture { sidecar in
            let folder = sidecar.deletingLastPathComponent()
            let jpeg = folder.appending(path: "One.jpg")
            try writeJPEG(jpeg)
            var photos: [PhotoCapture] = []
            for try await result in PhotoLibrary.scan(folder) where result.isComplete { photos = result.captures }
            let photo = try XCTUnwrap(photos.first)
            let store = XMPStore()
            let recorder = MetadataChangeRecorder(budget: .init(limit: 8192))
            let writer = CaptureMetadataWriter(store: store, images: store, folder: folder, recordingChanges: recorder)
            let targets = try await store.planEdits(.init(rating: .set(4)), to: photos, policy: .sidecar, readOrder: .default)
            let job = MetadataBatch(targets: targets, reviewed: false, writer: writer)
            let result = await Task {
                await job.run(jobID: UUID(), progress: { event in
                    if case .verified = event { withUnsafeCurrentTask { $0?.cancel() } }
                })
            }.value
            XCTAssertTrue(result.stopped)
            XCTAssertFalse(result.isSuccessful)
            XCTAssertEqual(result.outcomes.map(\.status), [.saved])
            let saved = try Data(contentsOf: photo.sidecar)
            let changes = recorder.changes
            do {
                _ = try await Task {
                    try await store.replayHistory(changes, captures: [photo], direction: .undo) { event in
                        if case .verified = event { withUnsafeCurrentTask { $0?.cancel() } }
                    }
                }.value
                XCTFail("An explicit Stop must not become a successful Undo.")
            } catch let failure as MetadataReplayFailure {
                XCTAssertTrue(failure.stopped)
                XCTAssertTrue(failure.unattempted.isEmpty)
                XCTAssertEqual(failure.verified.map(\.url), [photo.sidecar])
                XCTAssertFalse(FileManager.default.fileExists(atPath: photo.sidecar.path))
                _ = try await store.replayHistory(failure.verified, captures: [photo], direction: .redo)
                XCTAssertEqual(try Data(contentsOf: photo.sidecar), saved)
            }
        }
    }

    func testCancellationAfterVerifiedJPEGKeepsUndoAndLeavesNextPhotoUntouched() async throws {
        try await withFixture { sidecar in
            let folder = sidecar.deletingLastPathComponent()
            for name in ["A.jpg", "B.jpg"] { try writeJPEG(folder.appendingPathComponent(name)) }
            var photos: [PhotoCapture] = []
            for try await scan in PhotoLibrary.scan(folder) where scan.isComplete { photos = scan.captures }
            XCTAssertEqual(photos.count, 2)
            let store = XMPStore()
            let changes = MetadataChangeRecorder(budget: .init(limit: 8_192))
            let writer = CaptureMetadataWriter(store: store, images: store, folder: folder,
                                               recordingChanges: changes) { event in
                // Cancel at the verified exchange, before the batch receives the capture.
                if case .finished(_, _, _, .some) = event { withUnsafeCurrentTask { $0?.cancel() } }
            }
            var targets: [MetadataBatchTarget] = []
            for capture in photos {
                let patch = XMPPatch(caption: .set("Accepted"))
                let plan = try await store.planCaptureWrite(patch, to: capture, policy: .jpeg)
                targets.append(.init(capture: capture, write: plan, patch: patch))
            }
            let job = MetadataBatch(targets: targets, reviewed: false, writer: writer)
            let result = await Task { await job.run(jobID: UUID()) }.value
            XCTAssertTrue(result.stopped)
            XCTAssertFalse(result.isSuccessful)
            let outcomes = result.outcomes
            XCTAssertEqual(outcomes.first?.status, .saved)
            XCTAssertEqual(outcomes.dropFirst().map(\.status), [.unwritten])
            XCTAssertEqual(outcomes[0].files.map { $0.1 }, [.verified])
            XCTAssertEqual(outcomes[1].files.map { $0.1 }, [.unattempted])
            XCTAssertEqual(changes.changes.map(\.url), [photos[0].primary.url])
            let first = try await store.readEmbedded(photos[0].primary.url)
            let second = try await store.readEmbedded(photos[1].primary.url)
            XCTAssertEqual(first.caption, "Accepted")
            XCTAssertNil(second.caption)
        }
    }

    func testExhaustedSharedHistoryBudgetStoresSidecarAndJPEGReceiptsOnDisk() async throws {
        try await withFixture { sidecar in
            let jpeg = sidecar.deletingPathExtension().appendingPathExtension("jpg")
            try writeJPEG(jpeg, properties: [:] as CFDictionary)
            var photos: [PhotoCapture] = []
            for try await batch in PhotoLibrary.scan(jpeg.deletingLastPathComponent()) where batch.isComplete {
                photos = batch.captures
            }
            let capture = try XCTUnwrap(photos.first)
            let writer = XMPStore()
            let budget = MetadataHistoryBudget(limit: 8_192)
            let earlier = MetadataChangeRecorder(budget: budget)
            let first = try await writer.planCaptureWrite(.init(caption: .set("Earlier caption")), to: capture, policy: .sidecar)
            let initial = try await writer.applyCaptureSidecar(first, recordingChanges: earlier)
            let firstFile = try XCTUnwrap(initial.sidecarFile)
            let firstCost = try XCTUnwrap(earlier.changes.first).byteCount
            XCTAssertEqual(budget.retainedBytes, firstCost)

            do {
                let held = try XCTUnwrap(budget.reserve(budget.limit - firstCost))
                defer { withExtendedLifetime(held) {} }
                let sidecarRecorder = MetadataChangeRecorder(budget: budget)
                let embeddingRecorder = MetadataChangeRecorder(budget: budget)
                let second = try await writer.planCaptureWrite(
                    .init(caption: .set("Saved at capacity")), to: capture.publishingSidecar(firstFile, replacing: nil),
                    policy: .sidecarAndJPEG
                )
                let saved = try await writer.applyCaptureSidecar(second, recordingChanges: sidecarRecorder)
                let finalSidecar = try XCTUnwrap(saved.sidecarFile)
                let projection = try XCTUnwrap(saved.projections.first)
                let updated = try await writer.applyCaptureProjection(projection,
                    capture: capture.publishingSidecar(finalSidecar, replacing: nil), recordingChanges: embeddingRecorder)
                let native = try await writer.readJPEG(updated)
                let packet = try await writer.read(capture.sidecar)
                XCTAssertEqual(native.metadata.caption, "Saved at capacity")
                XCTAssertEqual(packet.metadata.caption, "Saved at capacity")
                XCTAssertFalse(sidecarRecorder.capacityExceeded || embeddingRecorder.capacityExceeded)
                let diskSidecar = try XCTUnwrap(sidecarRecorder.changes.first)
                let diskImage = try XCTUnwrap(embeddingRecorder.changes.first)
                XCTAssertEqual(diskSidecar.byteCount + diskImage.byteCount, 0)
                _ = try await writer.restoreHistoryChange(diskImage, direction: .undo)
                _ = try await writer.restoreHistoryChange(diskSidecar, direction: .undo)
                let restored = try await writer.read(capture.sidecar)
                XCTAssertEqual(restored.metadata.caption, "Earlier caption")
                XCTAssertEqual(budget.retainedBytes, budget.limit)
            }
            XCTAssertEqual(budget.retainedBytes, firstCost)
            _ = earlier.takeChanges()
            XCTAssertEqual(budget.retainedBytes, 0)
        }
    }

    func testMetadataHistoryRecoversDifferentExistingJPEGCaptionBlocksExactly() async throws {
        try await withFixture { sidecar in
            let jpeg = sidecar.deletingPathExtension().appendingPathExtension("jpg")
            try writeJPEG(jpeg, properties: [
                kCGImagePropertyIPTCDictionary: [kCGImagePropertyIPTCCaptionAbstract: "Older IPTC caption"]
            ] as CFDictionary)
            let originalPacket = Data("""
                <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
                  <rdf:Description rdf:about="" xmlns:dc="http://purl.org/dc/elements/1.1/">
                    <dc:description><rdf:Alt><rdf:li xml:lang="x-default">Different XMP caption</rdf:li></rdf:Alt></dc:description>
                  </rdf:Description>
                </rdf:RDF>
                """.utf8)
            let original = try JPEGTestFixture.inserting([JPEGTestFixture.xmpSegment(originalPacket)], in: Data(contentsOf: jpeg))
            try original.write(to: jpeg)
            let before = try XCTUnwrap(JPEGXMPLayout.readHeaderMetadata(jpeg, includesAllLegacyFields: true))
            XCTAssertEqual(before.legacy.caption, "Older IPTC caption")
            XCTAssertEqual(before.packet, originalPacket)
            try Data([1]).write(to: jpeg.deletingPathExtension().appendingPathExtension("NEF"))
            var photos: [PhotoCapture] = []
            for try await batch in PhotoLibrary.scan(jpeg.deletingLastPathComponent()) where batch.isComplete {
                photos = batch.captures
            }
            let capture = try XCTUnwrap(photos.first)
            let writer = XMPStore()
            let recorder = MetadataChangeRecorder()
            let plan = try await writer.planCaptureWrite(
                .init(caption: .set("Edited caption")), to: capture, policy: .init(embedsDevelopedImage: true, embedsRAW: false)
            )
            let sidecarResult = try await writer.applyCaptureSidecar(plan, recordingChanges: recorder)
            let sidecarFile = try XCTUnwrap(sidecarResult.sidecarFile)
            let withSidecar = capture.publishingSidecar(sidecarFile, replacing: nil)
            let projection = try XCTUnwrap(sidecarResult.projections.first)
            let saved = try await writer.applyCaptureProjection(projection, capture: withSidecar, recordingChanges: recorder)
            let after = try XCTUnwrap(JPEGXMPLayout.readHeaderMetadata(jpeg, includesAllLegacyFields: true))
            let writtenXMP = try await writer.readJPEG(saved)
            XCTAssertEqual(writtenXMP.metadata.caption, "Edited caption")
            XCTAssertEqual(after.legacy.caption, "Edited caption")
            let edited = try Data(contentsOf: jpeg)

            var changes = recorder.changes
            XCTAssertEqual(changes.count, 2)
            for index in changes.indices.reversed() {
                let restored = try await writer.restoreHistoryChange(changes[index], direction: .undo)
                changes[index].rebind(changes[index].before, to: restored)
            }
            XCTAssertEqual(try Data(contentsOf: jpeg), original)
            XCTAssertFalse(FileManager.default.fileExists(atPath: sidecar.path))

            for change in changes { _ = try await writer.restoreHistoryChange(change, direction: .redo) }
            XCTAssertEqual(try Data(contentsOf: jpeg), edited)
            let redone = try await writer.read(sidecar)
            XCTAssertEqual(redone.metadata.caption, "Edited caption")
        }
    }

    func testReadsLegacyEmbeddedIPTCCaptionsAndKeywords() async throws {
        try await withFixture { sidecar in
            let jpeg = sidecar.deletingPathExtension().appendingPathExtension("jpg")
            try writeJPEG(jpeg, properties: [
                kCGImagePropertyIPTCDictionary: [
                    kCGImagePropertyIPTCCaptionAbstract: "Legacy embedded caption",
                    kCGImagePropertyIPTCKeywords: ["legacy", "portrait"]
                ]
            ] as CFDictionary)
            let metadata = try await XMPStore().readEmbedded(jpeg)
            XCTAssertEqual(metadata.caption, "Legacy embedded caption")
            XCTAssertEqual(metadata.keywords, ["legacy", "portrait"])
        }
    }

    func testRelativeCaptionRespectsExplicitSidecarValueAndFallsBackToEmbeddedJPEG() async throws {
        try await withFixture { sidecar in
            let jpeg = sidecar.deletingPathExtension().appendingPathExtension("jpg")
            try writeJPEG(jpeg, properties: [
                kCGImagePropertyIPTCDictionary: [
                    kCGImagePropertyIPTCCaptionAbstract: "Embedded caption",
                    kCGImagePropertyIPTCKeywords: ["embedded", "portrait"]
                ]
            ] as CFDictionary)
            let photo = try XCTUnwrap(PhotoFile(url: jpeg, kind: .raster))
            let originalJPEG = try Data(contentsOf: jpeg)
            let store = XMPStore()
            let initial = try await store.read(sidecar)
            let merged = try await store.apply(
                XMPPatch(caption: .set("Desk: "), captionPlacement: .prefix, keywords: .append(["portrait", "news"])),
                to: sidecar, expected: initial.version, inheritingKeywordsFrom: photo
            )
            XCTAssertEqual(merged.metadata.caption, "Desk: Embedded caption")
            XCTAssertEqual(merged.metadata.keywords, ["embedded", "portrait", "news"])
            let noChange = try await store.apply(XMPPatch(caption: .set(""), captionPlacement: .append),
                                                 to: sidecar, expected: merged.version, inheritingKeywordsFrom: photo)
            XCTAssertEqual(noChange, merged)
            let cleared = try await store.apply(XMPPatch(caption: .set(""), keywords: .replace([])),
                                                to: sidecar, expected: merged.version, inheritingKeywordsFrom: photo)
            XCTAssertEqual(cleared.metadata.caption, "")
            XCTAssertTrue(cleared.hasExplicitKeywords)
            let appended = try await store.apply(
                XMPPatch(caption: .set("New caption"), captionPlacement: .append, keywords: .append(["news"])),
                to: sidecar, expected: cleared.version, inheritingKeywordsFrom: photo
            )
            XCTAssertEqual(appended.metadata.caption, "New caption")
            XCTAssertEqual(appended.metadata.keywords, ["news"])
            XCTAssertEqual(try Data(contentsOf: jpeg), originalJPEG)
        }
    }

    func testPortableLabelLeavesLegacyUrgencyAndRatingIndependent() async throws {
        try await withFixture { sidecar in
            let legacy = Data("""
                <x:xmpmeta xmlns:x="adobe:ns:meta/">
                  <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
                    <rdf:Description rdf:about="" xmlns:m="http://ns.adobe.com/xap/1.0/"
                      xmlns:ps="http://ns.adobe.com/photoshop/1.0/" m:Rating="3" ps:Urgency="2" ps:Headline="Existing headline"/>
                  </rdf:RDF>
                </x:xmpmeta>
                """.utf8)
            try legacy.write(to: sidecar)
            let store = XMPStore()
            let original = try await store.read(sidecar)
            XCTAssertEqual(original.metadata.rating, 3)
            XCTAssertNil(original.metadata.label)
            XCTAssertFalse(original.hasExplicitLabel)

            let saved = try await store.apply(XMPPatch(label: .set("Blue")), to: sidecar, expected: original.version)
            XCTAssertEqual(saved.metadata.rating, 3)
            XCTAssertEqual(saved.metadata.headline, "Existing headline")
            XCTAssertEqual(saved.metadata.label, "Blue")
            XCTAssertTrue(saved.hasExplicitLabel)
            let persisted = try await XMPStore().read(sidecar)
            XCTAssertEqual(persisted, saved)
            let document = try XMLDocument(contentsOf: sidecar, options: [.nodeLoadExternalEntitiesNever])
            XCTAssertEqual(try document.nodes(forXPath: "//@*[local-name() = 'Urgency']").map(\.stringValue), ["2"])
        }
    }

    func testPreservesAnUnknownLabelAcrossUnrelatedMetadataEdits() async throws {
        try await withFixture { sidecar in
            try Data("""
                <x:xmpmeta xmlns:x="adobe:ns:meta/">
                  <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
                    <rdf:Description rdf:about="" xmlns:m="http://ns.adobe.com/xap/1.0/" xmlns:c="http://example.test/custom/"
                      m:Label="  Desk &amp; café  " c:Label="Outside XMP"/>
                    <rdf:Description rdf:about="urn:other:subject" xmlns:m="http://ns.adobe.com/xap/1.0/" m:Label="Other subject"/>
                  </rdf:RDF>
                </x:xmpmeta>
                """.utf8).write(to: sidecar)
            let store = XMPStore()
            let original = try await store.read(sidecar)
            XCTAssertEqual(original.metadata.label, "  Desk & café  ")
            XCTAssertTrue(original.hasExplicitLabel)

            let saved = try await store.apply(
                XMPPatch(rating: .set(4), caption: .set("New caption"), keywords: .append(["Portrait"])),
                to: sidecar,
                expected: original.version
            )
            XCTAssertEqual(saved.metadata.label, original.metadata.label)
            XCTAssertEqual(saved.metadata.rating, 4)
            XCTAssertEqual(saved.metadata.caption, "New caption")
            XCTAssertEqual(saved.metadata.keywords, ["Portrait"])
            let persisted = try await XMPStore().read(sidecar)
            XCTAssertEqual(persisted, saved)
            let image = sidecar.deletingPathExtension().appendingPathExtension("jpg")
            let marks = try await store.readReviewMarks(sidecar: sidecar, embedded: image)
            XCTAssertEqual(marks.label, "  Desk & café  ")
            let document = try XMLDocument(contentsOf: sidecar, options: [.nodeLoadExternalEntitiesNever])
            XCTAssertEqual(
                Set(try document.nodes(forXPath: "//@*[local-name() = 'Label']").compactMap(\.stringValue)),
                ["  Desk & café  ", "Outside XMP", "Other subject"]
            )
        }
    }

    func testExplicitLabelClearSurvivesRelaunchWithAnOlderEmbeddedLabel() async throws {
        try await withFixture { sidecar in
            let jpeg = sidecar.deletingPathExtension().appendingPathExtension("jpg")
            let companion = sidecar.deletingLastPathComponent().appendingPathComponent("Companion.jpg")
            let unlabeled = sidecar.deletingLastPathComponent().appendingPathComponent("Unlabeled.jpg")
            try writeJPEGWithLabel("Purple", rating: "3", to: jpeg)
            try writeJPEGWithLabel("Yellow", rating: "5", to: companion)
            try writeJPEG(unlabeled)
            let sourceBytes = try Data(contentsOf: jpeg)
            let store = XMPStore()
            let original = try await store.read(sidecar)
            let imageMetadata = try await store.readEmbedded(jpeg)
            XCTAssertEqual(imageMetadata.label, "Purple")
            XCTAssertNil(original.metadata.label)
            XCTAssertFalse(original.hasExplicitLabel)
            let inherited = try await store.readReviewMarks(sidecar: sidecar, embedded: jpeg, pairedJPEG: companion)
            XCTAssertEqual(inherited.label, "Purple")
            XCTAssertEqual(inherited.rating, 3)
            let companionFallback = try await store.readReviewMarks(
                sidecar: sidecar, embedded: unlabeled, pairedJPEG: companion
            )
            XCTAssertEqual(companionFallback.label, "Yellow")
            // Both fields are missing on the primary. Each inherits from the same companion.
            XCTAssertEqual(companionFallback.rating, 5)

            let cleared = try await store.apply(XMPPatch(label: .clear), to: sidecar, expected: original.version)
            XCTAssertTrue(cleared.version.exists)
            XCTAssertNil(cleared.metadata.label)
            XCTAssertTrue(cleared.hasExplicitLabel)
            let persisted = try await XMPStore().read(sidecar)
            XCTAssertEqual(persisted, cleared)
            let visible = try await store.readReviewMarks(sidecar: sidecar, embedded: jpeg, pairedJPEG: companion)
            XCTAssertEqual(visible.label, "")
            XCTAssertEqual(visible.rating, 3)
            let decoded = try JSONDecoder().decode(XMPSnapshot.self, from: JSONEncoder().encode(cleared))
            XCTAssertEqual(decoded, cleared)
            let repeated = try await store.apply(XMPPatch(label: .set("")), to: sidecar, expected: persisted.version)
            XCTAssertEqual(repeated, cleared)
            let rated = try await store.apply(XMPPatch(rating: .set(2)), to: sidecar, expected: repeated.version)
            XCTAssertTrue(rated.hasExplicitLabel)
            let ratedMarks = try await store.readReviewMarks(sidecar: sidecar, embedded: jpeg, pairedJPEG: companion)
            XCTAssertEqual(ratedMarks.rating, 2)
            XCTAssertEqual(ratedMarks.label, "")
            _ = try await store.apply(XMPPatch(label: .set("Red")), to: sidecar, expected: rated.version)
            let relabeled = try await store.readReviewMarks(sidecar: sidecar, embedded: jpeg, pairedJPEG: companion)
            XCTAssertEqual(relabeled.rating, 2)
            XCTAssertEqual(relabeled.label, "Red")
            XCTAssertEqual(try Data(contentsOf: jpeg), sourceBytes)
        }
    }

    func testReviewMarksFindLateSidecarsAndIgnoreUnsafeReplacements() async throws {
        try await withFixture { sidecar in
            let folder = sidecar.deletingLastPathComponent()
            let image = sidecar.deletingPathExtension().appendingPathExtension("jpg")
            try writeJPEGWithLabel("Blue", rating: "3", to: image)
            var scanned: [PhotoCapture] = []
            for try await batch in PhotoLibrary.scan(folder) where batch.isComplete {
                scanned = batch.captures
            }
            let capture = try XCTUnwrap(scanned.first)
            let sidecar = capture.sidecar
            XCTAssertEqual(capture.files.map(\.kind), [.raster])

            let store = XMPStore()
            let original = try await store.read(sidecar)
            _ = try await store.apply(XMPPatch(rating: .set(5), label: .clear), to: sidecar, expected: original.version)
            let late = try await store.readReviewMarks(for: [capture])
            XCTAssertEqual(late[0]?.rating, 5)
            XCTAssertEqual(late[0]?.label, "")

            let other = folder.appendingPathComponent("Other.XMP")
            try FileManager.default.moveItem(at: sidecar, to: other)
            let missing = try await store.readReviewMarks(for: [capture])
            XCTAssertEqual(missing[0]?.rating, 3)
            XCTAssertEqual(missing[0]?.label, "Blue")

            try FileManager.default.createSymbolicLink(at: sidecar, withDestinationURL: other)
            let linked = try await store.readReviewMarks(for: [capture])
            XCTAssertEqual(linked[0]?.rating, 3)
            XCTAssertEqual(linked[0]?.label, "Blue")

            try FileManager.default.removeItem(at: sidecar)
            let madeFIFO = sidecar.withUnsafeFileSystemRepresentation { path in
                path.map { mkfifo($0, 0o600) } ?? -1
            }
            XCTAssertEqual(madeFIFO, 0)
            let fifo = try await store.readReviewMarks(for: [capture])
            XCTAssertEqual(fifo[0]?.rating, 3)
            XCTAssertEqual(fifo[0]?.label, "Blue")
        }
    }

    func testBatchDistinguishesUnavailableCapturesFromReadableUnmarkedNeighbors() async throws {
        try await withFixture { sidecar in
            let folder = sidecar.deletingLastPathComponent()
            let names = ["Gone.jpg", "Unmarked.jpg", "Fixture.jpg", "Malformed.jpg", "Marked.jpg"]
            let images = names.map { folder.appendingPathComponent($0) }
            for image in images.prefix(3) { try writeJPEG(image) }
            try writeJPEGWithLabel("Blue", rating: "3", to: images[3])
            try writeJPEGWithLabel("Red", rating: "2", to: images[4])
            let malformed = images[3].deletingPathExtension().appendingPathExtension("xmp")
            try Data("This is not XML".utf8).write(to: malformed)
            let store = XMPStore()
            let original = try await store.read(sidecar)
            _ = try await store.apply(XMPPatch(rating: .set(5)), to: sidecar, expected: original.version)
            var scanned: [PhotoCapture] = []
            for try await batch in PhotoLibrary.scan(folder) where batch.isComplete { scanned = batch.captures }
            let captures = try names.map { name in try XCTUnwrap(scanned.first { $0.filename == name }) }
            XCTAssertEqual(captures[2].files.map(\.kind), [.raster, .xmp])

            try FileManager.default.removeItem(at: images[0])
            try FileManager.default.removeItem(at: sidecar)
            let marks = try await store.readReviewMarks(for: captures)

            XCTAssertNil(marks[0])
            let unmarked = try XCTUnwrap(marks[1])
            XCTAssertNil(unmarked.rating)
            XCTAssertNil(unmarked.label)
            XCTAssertNil(marks[2])
            XCTAssertNil(marks[3], "Corrupt sidecar metadata must not expose older embedded marks as current.")
            XCTAssertEqual(marks[4]?.rating, 2)
            XCTAssertEqual(marks[4]?.label, "Red")
        }
    }

    func testCollidingImagesUseEmbeddedMarksUntilTheSidecarHasOneOwner() async throws {
        try await withFixture { sidecar in
            let folder = sidecar.deletingLastPathComponent()
            let first = folder.appendingPathComponent("Fixture.jpg")
            let second = folder.appendingPathComponent("Fixture.jpeg")
            try writeJPEGWithLabel("Blue", rating: "2", to: first)
            try writeJPEGWithLabel("Green", rating: "4", to: second)
            let store = XMPStore()
            let original = try await store.read(sidecar)
            _ = try await store.apply(XMPPatch(rating: .set(5), label: .set("Red")), to: sidecar, expected: original.version)
            var scanned: [PhotoCapture] = []
            for try await batch in PhotoLibrary.scan(folder) where batch.isComplete { scanned = batch.captures }
            let captures = try [first, second].map { url in
                try XCTUnwrap(scanned.first { $0.filename == url.lastPathComponent })
            }
            XCTAssertTrue(captures.allSatisfy(\.hasAmbiguousCompanions))

            let marks = try await store.readReviewMarks(for: captures)
            XCTAssertEqual(marks[0]?.rating, 2)
            XCTAssertEqual(marks[0]?.label, "Blue")
            XCTAssertEqual(marks[1]?.rating, 4)
            XCTAssertEqual(marks[1]?.label, "Green")
            for capture in captures {
                let disputed = try await store.readReviewSidecar(for: capture)
                XCTAssertFalse(disputed.version.exists)
            }

            try FileManager.default.removeItem(at: second)
            for try await batch in PhotoLibrary.scan(folder) where batch.isComplete { scanned = batch.captures }
            let remaining = try XCTUnwrap(scanned.first)
            XCTAssertFalse(remaining.hasAmbiguousCompanions)
            let snapshot = try await store.readReviewSidecar(for: remaining)
            XCTAssertEqual(snapshot.metadata.label, "Red")
            let resolved = try await store.readReviewMarks(for: [remaining])
            XCTAssertEqual(resolved[0]?.rating, 5)
            XCTAssertEqual(resolved[0]?.label, "Red")
        }
    }

    func testEmbeddedExplicitEmptyLabelMasksACompanionLabel() async throws {
        try await withFixture { sidecar in
            let primary = sidecar.deletingPathExtension().appendingPathExtension("jpg")
            let companion = sidecar.deletingLastPathComponent().appendingPathComponent("Companion.jpg")
            try writeJPEGWithLabel("", rating: "2", to: primary)
            try writeJPEGWithLabel("Green", rating: "4", to: companion)
            let store = XMPStore()

            let embedded = try await store.readEmbedded(primary)
            let label = try await store.readEmbeddedLabel(primary)
            let marks = try await store.readReviewMarks(sidecar: sidecar, embedded: primary, pairedJPEG: companion)
            XCTAssertEqual(embedded.label, "")
            XCTAssertEqual(label, "")
            XCTAssertEqual(marks.label, "")
            XCTAssertEqual(marks.rating, 2)
        }
    }

    func testPhotoMechanicClassMapsToAReviewColorWithoutBecomingAnXMPLabel() async throws {
        try await withFixture { sidecar in
            let jpeg = sidecar.deletingPathExtension().appendingPathExtension("jpg")
            let store = XMPStore()
            let labels = ["", "Red", "Orange", "Yellow", "Green", "Blue", "Pink", "Purple", "Trash"]
            for (number, expected) in labels.enumerated() {
                try writeJPEGWithReviewColor(classPacket(String(number)), to: jpeg)
                let marks = try await store.readReviewMarks(sidecar: sidecar, embedded: jpeg)
                XCTAssertEqual(marks.rating, 3)
                XCTAssertEqual(marks.label, expected)
            }
            let embedded = try await store.readEmbedded(jpeg)
            let explicit = try await store.readEmbeddedLabel(jpeg)
            let photo = try XCTUnwrap(PhotoFile(url: jpeg, kind: .raster))
            let capture = try XCTUnwrap(PhotoLibrary.groupFiles(key: jpeg.path, files: [photo]).first)
            let focused = try await store.readReviewMetadata(for: capture)
            XCTAssertNil(embedded.label)
            XCTAssertNil(explicit)
            XCTAssertNil(focused.values.label)
            XCTAssertFalse(focused.snapshot.hasExplicitLabel)
            XCTAssertEqual(focused.portableLabel, "Trash")
            XCTAssertEqual(focused.values.iptc[.photoMechanicColorClass], .text("8"))
        }
    }

    func testExplicitPortableLabelsAndClearsWinOverNumericFallback() async throws {
        try await withFixture { sidecar in
            let jpeg = sidecar.deletingPathExtension().appendingPathExtension("jpg")
            let packet = String(decoding: classPacket("5", label: "Desk color"), as: UTF8.self)
                .replacingOccurrences(of: "/>", with: #" xmlns:photoshop="http://ns.adobe.com/photoshop/1.0/" photoshop:Credit="Agency"/>"#)
            try writeJPEGWithReviewColor(Data(packet.utf8), to: jpeg)
            let sidecar = jpeg.appendingPathExtension("xmp")
            try classPacket("7").write(to: sidecar)
            let store = XMPStore()
            let photo = try XCTUnwrap(PhotoFile(url: jpeg, kind: .raster))
            let capture = try XCTUnwrap(PhotoLibrary.groupFiles(key: jpeg.path, files: [photo]).first)

            let inherited = try await store.readReviewMarks(sidecar: sidecar, embedded: jpeg)
            let focused = try await store.readReviewMetadata(for: capture)
            XCTAssertEqual(inherited.label, "Desk color")
            XCTAssertEqual(focused.portableLabel, "Desk color")
            XCTAssertEqual(focused.values.label, "Desk color")

            try classPacket("7", label: "").write(to: sidecar, options: .atomic)
            let cleared = try await store.readReviewMarks(sidecar: sidecar, embedded: jpeg)
            let clearedFocused = try await store.readReviewMetadata(for: capture)
            XCTAssertEqual(cleared.label, "")
            XCTAssertEqual(clearedFocused.portableLabel, "")
            XCTAssertNil(clearedFocused.values.label)
            XCTAssertTrue(clearedFocused.snapshot.hasExplicitLabel)

            // A malformed label is still owned. Neither the stale numeric class
            // nor the embedded label should be presented as the current color.
            let malformed = String(decoding: classPacket("7"), as: UTF8.self).replacingOccurrences(
                of: "/>", with: "><xmp:Label><rdf:Bag><rdf:li>Red</rdf:li></rdf:Bag></xmp:Label></rdf:Description>"
            )
            try Data(malformed.utf8).write(to: sidecar, options: .atomic)
            do {
                _ = try await store.readReviewMarks(sidecar: sidecar, embedded: jpeg)
                XCTFail("A malformed label is unknown, not an explicit clear.")
            } catch let error as XMPStoreError {
                XCTAssertEqual(error, .unsupportedProperty("xmp:Label"))
            }
            let rejectedFocused = try await store.readReviewMetadata(for: capture)
            XCTAssertNil(rejectedFocused.portableLabel)
            XCTAssertNil(rejectedFocused.values.label)
            XCTAssertNotNil(rejectedFocused.sidecarWriteError)
            XCTAssertEqual(rejectedFocused.values.credit, "Agency")
            let selection = try await store.readSelectionEditorialMetadata(for: capture)
            XCTAssertEqual(selection.values.credit, rejectedFocused.values.credit)
            XCTAssertNil(selection.values.label)
        }
    }

    func testBrokenEmbeddedPacketKeepsIndependentSidecarMarksAndBlocksFallback() async throws {
        try await withFixture { sidecar in
            let jpeg = sidecar.deletingPathExtension().appendingPathExtension("jpg")
            try writeJPEGWithReviewColor(Data("<x:xmpmeta".utf8), to: jpeg)
            let raw = sidecar.deletingPathExtension().appendingPathExtension("nef")
            try Data([0]).write(to: raw)
            let store = XMPStore()
            _ = try await store.apply(.init(rating: .set(4)), to: sidecar, expected: .missing)
            let marks = try await store.readReviewMarks(sidecar: sidecar, embedded: raw, pairedJPEG: jpeg)
            XCTAssertEqual(marks.rating, 4)
            XCTAssertEqual(marks.unreadable, [.tag, .label])
        }
    }

    func testNumericReviewColorsFollowSourceOrderAndInvalidValuesLeaveAFallback() async throws {
        try await withFixture { sidecar in
            let primary = sidecar.deletingPathExtension().appendingPathExtension("arw")
            let jpeg = sidecar.deletingPathExtension().appendingPathExtension("jpg")
            try Data([0]).write(to: primary)
            try writeJPEGWithReviewColor(classPacket("4"), to: jpeg)
            let rawFile = try XCTUnwrap(PhotoFile(url: primary, kind: .raw))
            let jpegFile = try XCTUnwrap(PhotoFile(url: jpeg, kind: .raster))
            let capture = try XCTUnwrap(PhotoLibrary.groupFiles(key: primary.path, files: [rawFile, jpegFile]).first)
            let store = XMPStore()

            let paired = try await store.readReviewMarks(for: [capture])
            let focusedPair = try await store.readReviewMetadata(for: capture)
            XCTAssertEqual(paired[0]?.label, "Green")
            XCTAssertEqual(paired[0]?.rating, 3)
            XCTAssertEqual(focusedPair.values.rating, 3)
            XCTAssertEqual(focusedPair.portableLabel, "Green")
            XCTAssertNil(focusedPair.values.label)

            for (stored, expected) in [("0", ""), ("6", "Pink"), ("9", "Green"), ("0.0", "Green"), ("", "Green")] {
                try classPacket(stored).write(to: sidecar, options: .atomic)
                let marks = try await store.readReviewMarks(for: [capture])
                let focused = try await store.readReviewMetadata(for: capture)
                XCTAssertEqual(marks[0]?.label, expected)
                XCTAssertEqual(focused.portableLabel, expected)
                XCTAssertNil(focused.values.label)
            }

            try writeJPEGWithReviewColor(classPacket("99"), to: jpeg)
            let invalid = try await store.readReviewMarks(sidecar: sidecar, embedded: jpeg)
            XCTAssertNil(invalid.label)
        }
    }

    func testImageIOReviewMarksReadPhotoMechanicClassFromTiffMetadata() async throws {
        try await withFixture { sidecar in
            let jpeg = sidecar.deletingPathExtension().appendingPathExtension("jpg")
            let tiff = sidecar.deletingPathExtension().appendingPathExtension("tiff")
            try writeJPEG(jpeg)
            let source = try XCTUnwrap(CGImageSourceCreateWithURL(jpeg as CFURL, nil))
            let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
            let packet = try XCTUnwrap(CGImageMetadataCreateFromXMPData(classPacket("2") as CFData))
            let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(tiff as CFURL, UTType.tiff.identifier as CFString, 1, nil))
            CGImageDestinationAddImageAndMetadata(destination, image, packet, nil)
            XCTAssertTrue(CGImageDestinationFinalize(destination))

            let store = XMPStore()
            let marks = try await store.readReviewMarks(sidecar: sidecar, embedded: tiff)
            let explicit = try await store.readEmbeddedLabel(tiff)
            let photo = try XCTUnwrap(PhotoFile(url: tiff, kind: .raster))
            let capture = try XCTUnwrap(PhotoLibrary.groupFiles(key: tiff.path, files: [photo]).first)
            let focused = try await store.readReviewMetadata(for: capture)
            XCTAssertEqual(marks.label, "Orange")
            XCTAssertEqual(marks.rating, 3)
            XCTAssertNil(explicit)
            XCTAssertEqual(focused.portableLabel, "Orange")
            XCTAssertNil(focused.values.label)
        }
    }

    func testReadsClassFromARealPhotoMechanicJPEGWhenAvailable() async throws {
        guard let path = ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_PHOTO_MECHANIC_CLASS_JPEG"] else {
            throw XCTSkip("The native fixture is optional.")
        }
        let jpeg = URL(fileURLWithPath: path)
        let directory = jpeg.deletingLastPathComponent()
        let absentSidecar = directory.appendingPathComponent(UUID().uuidString).appendingPathExtension("xmp")
        let photo = try XCTUnwrap(PhotoFile(url: jpeg, kind: .raster))
        let capture = try XCTUnwrap(PhotoLibrary.groupFiles(key: jpeg.path, files: [photo]).first)
        let store = XMPStore()
        let marks = try await store.readReviewMarks(sidecar: absentSidecar, embedded: jpeg)
        let focused = try await store.readReviewMetadata(for: capture)
        XCTAssertEqual(marks.label, "Red")
        XCTAssertEqual(focused.portableLabel, "Red")
        XCTAssertNil(focused.values.label)
    }

    func testLegacyCheckpointDecodesWithoutAnExplicitLabel() throws {
        let digest = Data(repeating: 1, count: 32).base64EncodedString()
        let checkpoint = Data("""
            {
              "metadata": {"rating": 4, "caption": "Old checkpoint", "keywords": ["Original"]},
              "version": {"digest": "\(digest)", "device": 1, "inode": 42},
              "hasExplicitKeywords": true
            }
            """.utf8)
        let restored = try JSONDecoder().decode(XMPSnapshot.self, from: checkpoint)
        XCTAssertTrue(restored.version.exists)
        XCTAssertEqual(restored.metadata.rating, 4)
        XCTAssertEqual(restored.metadata.caption, "Old checkpoint")
        XCTAssertEqual(restored.metadata.keywords, ["Original"])
        XCTAssertTrue(restored.hasExplicitKeywords)
        XCTAssertNil(restored.metadata.label)
        XCTAssertFalse(restored.hasExplicitLabel)
    }

    func testRejectsAStaleLabelClearAfterAnExternalLabelChange() async throws {
        try await withFixture { sidecar in
            let writer = XMPStore()
            let original = try await writer.read(sidecar)
            let red = try await writer.apply(
                XMPPatch(label: .set("Red"), caption: .set("Keep editorial text")), to: sidecar, expected: original.version
            )
            let external = try await XMPStore().apply(
                XMPPatch(label: .set("Desk label")), to: sidecar, expected: red.version
            )
            let externalBytes = try Data(contentsOf: sidecar)
            do {
                _ = try await writer.apply(XMPPatch(label: .clear), to: sidecar, expected: red.version)
                XCTFail("Expected a conflict after the label changed externally")
            } catch let error as XMPStoreError {
                XCTAssertEqual(error, .conflict)
            }
            let persisted = try await writer.read(sidecar)
            XCTAssertEqual(persisted, external)
            XCTAssertEqual(persisted.metadata.label, "Desk label")
            XCTAssertEqual(persisted.metadata.caption, "Keep editorial text")
            XCTAssertEqual(try Data(contentsOf: sidecar), externalBytes)
        }
    }

    private func writeJPEGWithLabel(_ label: String, rating: String, to url: URL) throws {
        let attributes = "xmp:Label=\"\(label)\" xmp:Rating=\"\(rating)\""
        let packet = Data("""
            <x:xmpmeta xmlns:x="adobe:ns:meta/">
              <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
                <rdf:Description rdf:about="" xmlns:xmp="http://ns.adobe.com/xap/1.0/" \(attributes)/>
              </rdf:RDF>
            </x:xmpmeta>
            """.utf8)
        try writeJPEG(url)
        let image = try Data(contentsOf: url)
        try JPEGTestFixture.inserting([try JPEGTestFixture.xmpSegment(packet)], in: image).write(to: url)
    }

    private func classPacket(_ number: String, label: String? = nil) -> Data {
        let portable = label.map { "xmp:Label=\"\($0)\"" } ?? ""
        return Data("""
            <x:xmpmeta xmlns:x="adobe:ns:meta/">
              <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
                <rdf:Description rdf:about="" xmlns:xmp="http://ns.adobe.com/xap/1.0/"
                    xmlns:p="http://ns.camerabits.com/photomechanic/1.0/" xmp:Rating="3" p:ColorClass="\(number)" \(portable)/>
              </rdf:RDF>
            </x:xmpmeta>
            """.utf8)
    }

    private func writeJPEGWithReviewColor(_ packet: Data, to url: URL) throws {
        try writeJPEG(url)
        let image = try Data(contentsOf: url)
        try JPEGTestFixture.inserting([try JPEGTestFixture.xmpSegment(packet)], in: image).write(to: url)
    }

    private func writeJPEG(_ url: URL, xmp: CGImageMetadata? = nil, properties: CFDictionary? = nil) throws {
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try XCTUnwrap(CGContext(
            data: nil,
            width: 16,
            height: 8,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: space,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        context.setFillColor(CGColor(red: 0.4, green: 0.1, blue: 0.7, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 16, height: 8))
        let image = try XCTUnwrap(context.makeImage())
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        if let xmp {
            CGImageDestinationAddImageAndMetadata(destination, image, xmp, properties)
        } else {
            CGImageDestinationAddImage(destination, image, properties)
        }
        XCTAssertTrue(CGImageDestinationFinalize(destination))
    }

    private func withFixture(_ test: (URL) async throws -> Void) async throws {
        let folder = testTemporaryDirectory.appendingPathComponent("FrameReview-XMP-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        try await test(folder.appendingPathComponent("Fixture.xmp"))
    }
}

enum JPEGTestFixture {
    static let xmpIdentifier = Data("http://ns.adobe.com/xap/1.0/\0".utf8)

    static func xmpSegment(_ packet: Data) throws -> Data {
        try segment(0xE1, payload: xmpIdentifier + packet)
    }

    static func segment(_ marker: UInt8, payload: Data) throws -> Data {
        let length = try XCTUnwrap(UInt16(exactly: payload.count + 2))
        return Data([0xFF, marker, UInt8(length >> 8), UInt8(truncatingIfNeeded: length)]) + payload
    }

    static func inserting(_ segments: [Data], in image: Data) -> Data {
        XCTAssertEqual(image.prefix(2), Data([0xFF, 0xD8]))
        return segments.reduce(Data(image.prefix(2)), +) + image.dropFirst(2)
    }
}
