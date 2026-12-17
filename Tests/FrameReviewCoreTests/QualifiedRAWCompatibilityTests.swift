import CryptoKit
import Foundation
import Testing
@testable import FrameReviewCore
@testable import FrameReviewMetadata

struct QualifiedRAWCompatibilityTests {
    @Test func orfSeparatesPhysicalCaptureClockFromStoredEditorialFields() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let image = folder.appendingPathComponent("Editorial.ORF")
        let sidecar = folder.appendingPathComponent("Editorial.xmp")
        let bytes = syntheticRAW(header: Data([0x49, 0x49, 0x52, 0x4f, 8, 0, 0, 0]))
        try bytes.write(to: image)

        #expect(PhotoLibrary.captureDateCreatedText(for: image) == "2022-03-05T15:47:24-05:00")
        let store = XMPStore()
        let values = try await store.readEmbedded(image)
        #expect(values.caption == "Physical IIM caption")
        #expect(values.creator == nil)
        #expect(values.iptc[.dateCreated] == .text("2020-12-31T01:02:03-07:00"))
        #expect(values.iptc[.city] == .text("Boston"))
        #expect(values.rating == 3)

        let transfer = XMPPatch(headline: .set("City: {city}"), dateCreatedSource: .fixedDay("2030-03-15"),
                                templateVariableStyle: .photoMechanic)
        let planned = try #require(try XMPStore.renderCopySidecar(transfer, sourceSidecar: sidecar, sourceImage: image))
        let metadata = try XMPPacket(planned).metadata()
        #expect(metadata.headline == "City: Boston")
        #expect(metadata.iptc[.dateCreated] == .text("2030-03-15T01:02:03-07:00"))

        let capture = try await scanCapture(folder)
        let plan = try await store.planCaptureWrite(XMPPatch(caption: .clear, iptc: [.city: .set(.text("Cambridge"))]),
                                                    to: capture, policy: .sidecar)
        _ = try await store.applyCaptureSidecar(plan)
        let updatedCapture = try await scanCapture(folder)
        let review = try await store.readReviewMetadata(for: updatedCapture)
        #expect(review.values.caption?.isEmpty != false)
        #expect(review.values.iptc[.city] == .text("Cambridge"))
        #expect(try Data(contentsOf: image) == bytes)
    }

    @Test func rw2CaptureClockRequiresThePhysicalHeader() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let image = folder.appendingPathComponent("Clock.RW2")
        let sidecar = folder.appendingPathComponent("Clock.xmp")
        let header = Data([0x49, 0x49, 0x55, 0x00, 0x18, 0, 0, 0,
                           0x88, 0xe7, 0x74, 0xd8, 0xf8, 0x25, 0x1d, 0x4d,
                           0x94, 0x7a, 0x6e, 0x77, 0x82, 0x2b, 0x5d, 0x6a])
        let bytes = syntheticRAW(header: header, subseconds: "429")
        try bytes.write(to: image)

        let clock = "2022-03-05T15:47:24.429-05:00"
        #expect(PhotoLibrary.captureDateCreatedText(for: image) == clock)
        #expect(PhotoLibrary.originalCaptureText(for: image) == clock)
        let patch = XMPPatch(headline: .set("Clock"), dateCreatedSource: .captureTime)
        let current = try #require(try XMPStore.renderCopySidecar(patch, sourceSidecar: sidecar, sourceImage: image))
        #expect(try XMPPacket(current).metadata().iptc[.dateCreated] == .text(clock))
        #expect(try Data(contentsOf: image) == bytes)

        var damaged = bytes
        damaged[23] ^= 1
        try damaged.write(to: image)
        #expect(PhotoLibrary.captureDateCreatedText(for: image) == nil)
    }

    @Test(arguments: RAWClockSample.available)
    func rafAndRW2ReadTheIndependentRecordedClock(_ sample: RAWClockSample) async throws {
        let image = try sample.verifiedURL()
        #expect(PhotoLibrary.captureDateCreatedText(for: image) == sample.clock)
        if image.pathExtension == "RAF" {
            #expect(try await XMPStore().readEmbedded(image).rating == 0)
        }
    }

    @Test func crwCaptureClockUsesOnlyAValidRecordedOffset() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let image = folder.appendingPathComponent("Clock.CRW")
        let order = TIFFByteOrder.little
        func heap(_ tag: UInt16, recording bytes: Data) -> Data {
            bytes + Data(order.bytes(UInt16(1)) + order.bytes(tag) + order.bytes(UInt32(bytes.count))
                         + order.bytes(UInt32(0)) + order.bytes(UInt32(bytes.count)))
        }
        func crw(timeZoneInfo: UInt32) -> Data {
            let header = Data([0x49, 0x49] + order.bytes(UInt32(14)) + Array("HEAPCCDR".utf8))
            let clock = Data(order.bytes(UInt32(1_467_566_074)) + order.bytes(Int32(-19_800)) + order.bytes(timeZoneInfo))
            return header + heap(0x300a, recording: heap(0x180e, recording: clock))
        }
        try crw(timeZoneInfo: 0).write(to: image)
        #expect(PhotoLibrary.captureDateCreatedText(for: image) == "2016-07-03T17:14:34")
        try crw(timeZoneInfo: 0x8000_0000).write(to: image)
        #expect(PhotoLibrary.originalCaptureText(for: image) == "2016-07-03T17:14:34-05:30")
        var invalid = crw(timeZoneInfo: 0)
        invalid.removeLast()
        try invalid.write(to: image)
        #expect(PhotoLibrary.captureDateCreatedText(for: image) == nil)
    }

    @Test(arguments: LegacyRAWClockSample.available)
    func legacyRAWReadsTheIndependentCaptureClockWithoutCreatingAnEditorialDate(_ sample: LegacyRAWClockSample) async throws {
        let image = try sample.verifiedURL()
        #expect(PhotoLibrary.captureDateCreatedText(for: image) == sample.clock)
        #expect(PhotoLibrary.originalCaptureText(for: image) == sample.clock)
        let values = try await XMPStore().readEmbedded(image)
        #expect(values.iptc[.dateCreated] == nil)
        let sidecar = image.deletingPathExtension().appendingPathExtension("xmp")
        let metadata = try #require(try XMPStore.renderCopySidecar(
            XMPPatch(dateCreatedSource: .captureTime), sourceSidecar: sidecar, sourceImage: image
        ))
        #expect(try XMPPacket(metadata).metadata().iptc[.dateCreated] == .text(sample.clock))
    }

    struct RAWClockSample: CustomTestStringConvertible, Sendable {
        let filename: String
        let sha256: String
        let clock: String
        var testDescription: String { filename }

        private static var directory: String? {
            ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_RAW_CLOCK_FIXTURES"]
        }

        static var available: [Self] {
            guard directory != nil else { return [] }
            return [
                Self(filename: "Fujifilm-X-T5-6122.RAF", sha256: "b2a067e7fda16338f15c2532caa12b238b2415dc1c75a96a6d24d3445cfd0ae3",
                     clock: "2022-11-20T15:38:30+02:00"),
                Self(filename: "Fujifilm-X-T5-6123.RAF", sha256: "cddd7ae0c43f9280876e5fdcbdf8878718972ebd3d034d8affc8cfc6752d33dc",
                     clock: "2022-11-20T15:38:58+02:00"),
                Self(filename: "Fujifilm-X-T5-6124.RAF", sha256: "8695176eec781eb0baa2d03cfcd4bf9b5884efb49b9455ab88406f14dda437fc",
                     clock: "2022-11-20T15:39:16+02:00"),
                Self(filename: "Panasonic-DC-G9-16x9.RW2", sha256: "d14e7823411f247ae3b95df30e68c7cc32f7e1d54b2e10396f406ed985579686",
                     clock: "2019-06-18T08:20:38.429-05:00"),
                Self(filename: "Panasonic-DC-G9-4x3.RW2", sha256: "cfb015a89d7af92306328868e6d87ac7974c427612608016821dfb336e8e3faa",
                     clock: "2019-06-18T08:21:09.940-05:00"),
            ]
        }

        func verifiedURL() throws -> URL {
            let directory = try #require(Self.directory)
            _ = try verifiedFixture(in: directory, named: filename, sha256: sha256)
            return URL(fileURLWithPath: directory).appendingPathComponent(filename)
        }
    }

    struct LegacyRAWClockSample: CustomTestStringConvertible, Sendable {
        let filename: String
        let clock: String
        let sha256: String
        var testDescription: String { filename }

        private static var directory: String? {
            ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_LEGACY_RAW_CLOCK_FIXTURES"]
        }

        static var available: [Self] {
            guard directory != nil else { return [] }
            return [
                Self(filename: "Canon-EOS-D60.CRW", clock: "2016-07-03T17:14:34",
                     sha256: "2b98659ecff170af1dfe44f89b493139e75e995b2979686f6ff0847cfb56b97f"),
                Self(filename: "Sigma-DP0-Quattro.X3F", clock: "2017-02-03T16:07:55",
                     sha256: "9e3095dd20237d35117faaaf1c66e22d0c271ab931f60775b3538519b49f54aa"),
                Self(filename: "Sigma-DP1-Merrill.X3F", clock: "2014-02-17T13:21:03",
                     sha256: "1392ea8149f8643e2654e4d0e3e79ea02a37fc6e7cf9209129718a357cad1d68"),
                Self(filename: "Sigma-DP1.X3F", clock: "2010-02-01T08:27:32",
                     sha256: "44508f7df4191aacaecb6461e1841dae002e5b71a4f95a00aa3f52d1c6d6bc5f"),
                Self(filename: "Sigma-DP2-Merrill.X3F", clock: "2014-07-16T14:02:02",
                     sha256: "6598fd78ac45f0d142e5685eff02b7b202be67ff6a51c7d857e8d17a70b4a9d5"),
                Self(filename: "Sigma-DP2-Quattro.X3F", clock: "2022-05-25T16:06:15",
                     sha256: "e89f40df6881bbf60a83e56eee92d04f71b89e9ff55d6ff5d498afd4590cfcb3"),
                Self(filename: "Sigma-DP3-Merrill.X3F", clock: "2020-08-17T10:36:17",
                     sha256: "95b6f40addad470bda1b648371d2b002a6af7aa84401389c1b9700daa127b7ac"),
                Self(filename: "Sigma-SD-Quattro-H.X3F", clock: "2018-04-09T11:49:15",
                     sha256: "c6823f88e7dae554d3ec951d2366aab4b9ba2f8d64ad2d93028b2f9c50c811f2"),
                Self(filename: "Sigma-SD-Quattro.X3F", clock: "2023-08-14T14:55:27",
                     sha256: "bf26469746e5937ca4f9cfb34a022891f9c8518febd676355930b805b9307b48"),
                Self(filename: "Sigma-SD1-Merrill.X3F", clock: "2021-09-04T17:20:45",
                     sha256: "74c0421f53e82b6a37a9ed63c7963f7cf34e49b5a51e70ff0ea7b41f726b2141"),
                Self(filename: "Sigma-SD14.X3F", clock: "2012-08-18T13:12:01",
                     sha256: "c32f247eb372c3e66ad3b433518ec11f898fdc317c8432ebe025b46d4917bcf3"),
                Self(filename: "Sigma-SD15.X3F", clock: "2010-05-02T20:52:31",
                     sha256: "e9bf8ca29bb9c533b764a4af7830bcf029ee6792323bad3e4179d0e5c29389c0"),
            ]
        }

        func verifiedURL() throws -> URL {
            let directory = try #require(Self.directory)
            _ = try verifiedFixture(in: directory, named: filename, sha256: sha256)
            return URL(fileURLWithPath: directory).appendingPathComponent(filename)
        }
    }

    @Test(arguments: Sample.positive)
    func qualifiedCodecVerifiesOnlyItsPacketOrRootLocation(_ sample: Sample) throws {
        let original = try sample.readVerified()
        let layout = try QualifiedRAWXMPLayout(original, as: sample.format)
        let written = try layout.replacingPacket(Self.packet, in: original)
        if let existing = layout.packet(in: original), let range = original.range(of: existing) {
            #expect(written.count == original.count)
            #expect(written[..<range.lowerBound] == original[..<range.lowerBound])
            #expect(written[range.upperBound...] == original[range.upperBound...])
            #expect(existing.count == (sample.format == .cr2 ? 8192 : 2299))
        } else {
            #expect(sample.format == .pef)
            #expect(written.count > original.count)
            #expect(written.prefix(4) == original.prefix(4))
            #expect(written[8..<original.count] == original[8..<original.count])
            #expect(throws: XMPStoreError.self) { try QualifiedRAWXMPLayout(original + [0x77], as: sample.format) }
        }
        let installed = try QualifiedRAWXMPLayout(written, as: sample.format)
        let stored = try #require(installed.packet(in: written))
        #expect(try XMPPacket(stored).metadata().caption == "Frame Review RAW qualification")
        #expect(try installed.replacingPacket(Self.packet, in: written) == written)
        let overCapacity = Self.packet + Data(repeating: 0x20, count: 16_384)
        #expect(throws: XMPStoreError.self) { try installed.replacingPacket(overCapacity, in: written) }
    }

    @Test(arguments: Sample.excluded)
    func unqualifiedCaptureModesRefuseBeforeWriting(_ sample: Sample) throws {
        let input = try sample.readVerified()
        #expect(throws: sample.format.unsupported) { try QualifiedRAWXMPLayout(input, as: sample.format) }
    }

    @Test(arguments: Sample.positive)
    func captureMetadataPolicyUsesTheQualifiedPublisherOnlyWhenItsGateIsEnabled(_ sample: Sample) async throws {
        let original = try sample.readVerified()
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let image = folder.appendingPathComponent("Publish.\(sample.format.rawValue)")
        try original.write(to: image)
        let permissionsAndDates: [FileAttributeKey: Any] = [
            .posixPermissions: 0o640,
            .creationDate: Date(timeIntervalSince1970: 1_577_836_800),
            .modificationDate: Date(timeIntervalSince1970: 1_577_840_400),
        ]
        try FileManager.default.setAttributes(permissionsAndDates, ofItemAtPath: image.path)
        let attributesBefore = try FileManager.default.attributesOfItem(atPath: image.path)
        let capture = try await scanCapture(folder)
        let store = XMPStore()
        let patch = XMPPatch(rating: .set(4), label: .clear, caption: .set("Qualified publisher"))
        let plan = try await store.planCaptureWrite(patch, to: capture, policy: .sidecarAndRAW)
        let saved = try await store.applyCaptureSidecar(plan)
        #expect(saved.snapshot.metadata.caption == "Qualified publisher")
        #expect(try Data(contentsOf: image) == original)

        let format = sample.embeddingFormat
        if format.isAvailable {
            let projection = try #require(saved.projections.first)
            let withSidecar = try await scanCapture(folder)
            let updated = try await store.applyCaptureProjection(projection, capture: withSidecar)
            #expect(updated.revision != capture.primary.revision)
            let attributesAfter = try FileManager.default.attributesOfItem(atPath: image.path)
            for key in permissionsAndDates.keys {
                #expect(attributesBefore[key] as? NSObject == attributesAfter[key] as? NSObject)
            }
            try FileManager.default.removeItem(at: capture.sidecar)
            let published = try await scanCapture(folder)
            let readback = try await store.readReviewMetadata(for: published)
            #expect(readback.values.caption == "Qualified publisher")
            #expect(readback.values.rating == 4)
            #expect(readback.portableLabel == "")
            #expect(!readback.snapshot.version.exists)

            let newBytes = try Data(contentsOf: image)
            let longCaption = String(repeating: "x", count: 16_384)
            let oversized = try await store.planCaptureWrite(XMPPatch(caption: .set(longCaption)),
                                                             to: published, policy: .sidecarAndRAW)
            let savedOversized = try await store.applyCaptureSidecar(oversized)
            let oversizedProjection = try #require(savedOversized.projections.first)
            do {
                _ = try await store.applyCaptureProjection(oversizedProjection, capture: published)
                Issue.record("An oversized packet was embedded")
            } catch let failure as MetadataProjectionWriteFailure {
                #expect(failure.publication == .notPublished)
                #expect((failure.underlyingError as? XMPStoreError)?.usesMetadataSidecarFallback == true)
            }
            #expect(try Data(contentsOf: image) == newBytes)
            #expect(try await store.read(published.sidecar).metadata.caption == longCaption)

            let remaining = try await scanCapture(folder)
            let next = try await store.planCaptureWrite(XMPPatch(caption: .set("A fitting replacement")),
                                                        to: remaining, policy: .sidecarAndRAW)
            let savedNext = try await store.applyCaptureSidecar(next)
            let pending = try #require(savedNext.projections.first)
            let external = Data("External replacement".utf8)
            let racingWriter = XMPStore(beforePublish: { try external.write(to: image, options: .atomic) })
            do {
                _ = try await racingWriter.applyCaptureProjection(pending, capture: remaining)
                Issue.record("A stale RAW projection exchanged the source")
            } catch let failure as MetadataProjectionWriteFailure {
                #expect(failure.publication == .notPublished)
                #expect(failure.underlyingError as? XMPStoreError == .sourceChanged)
            }
            #expect(try Data(contentsOf: image) == external)
            #expect(try await store.read(remaining.sidecar).metadata.caption == "A fitting replacement")
        } else {
            #expect(saved.projections.isEmpty)
            #expect(!MetadataEmbeddingFormat.allCases.contains(format))
            #expect(MetadataEmbeddingFormat(image: capture.primary) == nil)
            let withSidecar = try await scanCapture(folder)
            let sidecarBytes = try Data(contentsOf: withSidecar.sidecar)
            await #expect(throws: XMPStoreError.requiresAuthoritativeEmbedding(image.pathExtension)) {
                try await store.planCaptureWrite(XMPPatch(rating: .set(5)), to: withSidecar, policy: .raw)
            }
            #expect(try Data(contentsOf: image) == original)
            #expect(try Data(contentsOf: withSidecar.sidecar) == sidecarBytes)
        }
    }

    @Test(arguments: RAWRecoverySample.available)
    func imageOnlyRAWRecoveryVerifiesThePersistedIntentWithoutReapplyingIt(_ sample: RAWRecoverySample) async throws {
        let original = try sample.readVerified()
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let image = folder.appendingPathComponent(sample.filename)
        try original.write(to: image)
        let store = XMPStore()
        let beforeSidecar = try await scanCapture(folder)
        let existing = try await store.read(beforeSidecar.sidecar)
        let sidecar = try await store.apply(XMPPatch(credit: .set("Unrelated credit")), to: beforeSidecar.sidecar,
                                            expected: existing.version)
        let sidecarBytes = try Data(contentsOf: beforeSidecar.sidecar)
        let capture = try await scanCapture(folder)
        let patch = XMPPatch(rating: .set(5), label: .clear, headline: .set("Recovered RAW headline"))
        let plan = try await store.planCaptureWrite(patch, to: capture, policy: .raw)
        guard case .embedImages(let projections) = plan.mode else {
            Issue.record("Expected a RAW embedding plan")
            return
        }
        #expect(projections.count == 1)
        let projection = try #require(projections.first)
        let failureToSaveIntent = XMPStoreError.io("Persist RAW recovery intent", EIO)
        do {
            _ = try await store.applyCaptureProjection(projection, capture: capture, recordIntendedImageVersion: { _ in
                throw failureToSaveIntent
            })
            Issue.record("The RAW was published after its recovery intent failed")
        } catch let failure as MetadataProjectionWriteFailure {
            #expect(failure.publication == .notPublished)
            #expect(failure.underlyingError as? XMPStoreError == failureToSaveIntent)
        }
        #expect(try Data(contentsOf: image) == original)

        let receiptURL = folder.appendingPathComponent("recovery.json")
        let replacement = try await store.applyCaptureProjection(projection, capture: capture,
                                                                  recordIntendedImageVersion: { version in
            #expect(try Data(contentsOf: image) == original)
            let receipt = RAWRecoveryReceipt(projection: projection, intendedImageVersion: version)
            try JSONEncoder().encode(receipt).write(to: receiptURL, options: .atomic)
        })
        let publishedBytes = try Data(contentsOf: image)
        #expect(publishedBytes != original)
        #expect(try Data(contentsOf: capture.sidecar) == sidecarBytes)

        let readback = XMPStore()
        let reopened = try await scanCapture(folder)
        let receipt = try JSONDecoder().decode(RAWRecoveryReceipt.self, from: Data(contentsOf: receiptURL))
        #expect(receipt.projection == projection)
        #expect(reopened.primary == replacement)
        #expect(try await readback.publishedImageVersion(for: reopened.primary) == receipt.intendedImageVersion)
        try await readback.verifyInterruptedImageProjection(receipt.projection, published: reopened.primary,
                                                           expected: receipt.intendedImageVersion, in: reopened)
        let review = try await readback.readReviewMetadata(for: reopened)
        #expect(review.values.headline == "Recovered RAW headline")
        #expect(review.values.rating == 5)
        #expect(review.portableLabel == "")
        #expect(review.values.credit == "Unrelated credit")
        #expect(review.snapshot.version == sidecar.version)

        do {
            _ = try await readback.applyCaptureProjection(receipt.projection, capture: reopened)
            Issue.record("The pre-exchange projection reapplied to the published RAW")
        } catch let failure as MetadataProjectionWriteFailure {
            #expect(failure.publication == .notPublished)
            #expect(failure.underlyingError as? XMPStoreError == .sourceChanged)
        }
        _ = try await readback.apply(XMPPatch(credit: .set("Later sidecar edit")), to: reopened.sidecar,
                                     expected: sidecar.version)
        let changed = try await scanCapture(folder)
        await #expect(throws: XMPStoreError.conflict) {
            try await readback.verifyInterruptedImageProjection(receipt.projection, published: changed.primary,
                                                               expected: receipt.intendedImageVersion, in: changed)
        }
        #expect(try Data(contentsOf: image) == publishedBytes)
    }

    private struct RAWRecoveryReceipt: Codable {
        let projection: CaptureMetadataProjection
        let intendedImageVersion: XMPVersion
    }

    struct RAWRecoverySample: CustomTestStringConvertible, Sendable {
        let filename: String
        let sha256: String
        var testDescription: String { filename }

        private static var directory: String? {
            ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_RAW_RECOVERY_FIXTURES"]
        }

        static var available: [Self] {
            guard directory != nil else { return [] }
            return [
                Self(filename: "02_Nikon.NEF", sha256: "8ca94584578b35a422744c1a610174ce37df0691588edfdecaec3111b3fbbb02"),
                Self(filename: "03_Canon.CR3", sha256: "cfd118af4477ef37538eb953421572a7a5c80694e59764049223107cc0c9ae83"),
                Self(filename: "04_Sony.ARW", sha256: "250784580ea527442c09004417bb0eead484f2bf3ee8f9121a776ac65bb50d0f"),
                Self(filename: "05_Ricoh.DNG", sha256: "05513ee72f7cac4165534c9f64995412084f414a033c80c473c79fd94154292e"),
            ]
        }

        func readVerified() throws -> Data {
            try verifiedFixture(in: Self.directory, named: filename, sha256: sha256)
        }
    }

    private func syntheticRAW(header: Data, subseconds: String? = nil) -> Data {
        let order = TIFFByteOrder.little
        func short(_ number: UInt16) -> [UInt8] { order.bytes(number) }
        func long(_ number: UInt32) -> [UInt8] { order.bytes(number) }
        func text(_ string: String) -> Data { Data(string.utf8) + [0] }
        func iim(_ id: UInt8, _ value: String) -> Data {
            Data([0x1c, 2, id, 0, UInt8(value.utf8.count)]) + Data(value.utf8)
        }
        let packet = Data("""
            <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
              <rdf:Description rdf:about="" xmlns:xmp="http://ns.adobe.com/xap/1.0/" xmlns:dc="http://purl.org/dc/elements/1.1/"
                xmp:Rating="3"><dc:creator><rdf:Seq/></dc:creator></rdf:Description>
            </rdf:RDF>
            """.utf8) + [0]
        let iptc = iim(55, "20201231") + iim(60, "010203-0700") + iim(80, "IIM author")
            + iim(90, "Boston") + iim(120, "Physical IIM caption")
        let fields: [(UInt16, UInt16, Data)] = [(315, 2, text("Camera artist")), (700, 1, packet), (33723, 7, iptc)]
        let rootCount = fields.count + 1
        let exifOffset = header.count + 2 + rootCount * 12 + 4
        var exifFields: [(UInt16, Data)] = [(36867, text("2022:03:05 15:47:24")), (36881, text("-05:00"))]
        if let subseconds { exifFields.append((37521, text(subseconds))) }
        let dataOffset = exifOffset + 2 + exifFields.count * 12 + 4
        var payload = Data()
        func row(_ tag: UInt16, _ type: UInt16, _ value: Data) -> Data {
            let header = Data(short(tag) + short(type) + long(UInt32(value.count)))
            if value.count <= 4 { return header + value + Data(count: 4 - value.count) }
            let offset = dataOffset + payload.count
            payload.append(value)
            return header + Data(long(UInt32(offset)))
        }
        var bytes = header + Data(short(UInt16(rootCount)))
        for (tag, type, value) in fields { bytes.append(row(tag, type, value)) }
        bytes.append(contentsOf: short(34665) + short(4) + long(1) + long(UInt32(exifOffset)))
        bytes.append(contentsOf: long(0) + short(UInt16(exifFields.count)))
        for (tag, value) in exifFields { bytes.append(row(tag, 2, value)) }
        bytes.append(contentsOf: long(0))
        bytes.append(payload)
        return bytes
    }

    private func temporaryFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("FrameReview-QualifiedRAW-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        return folder
    }

    private func scanCapture(_ folder: URL) async throws -> PhotoCapture {
        for try await batch in PhotoLibrary.scan(folder) where batch.isComplete {
            try #require(batch.captures.count == 1)
            return try #require(batch.captures.first)
        }
        throw CocoaError(.fileReadUnknown)
    }

    private static let packet = Data("""
        <?xpacket begin='﻿' id='W5M0MpCehiHzreSzNTczkc9d'?>
        <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
          <rdf:Description rdf:about="" xmlns:dc="http://purl.org/dc/elements/1.1/">
            <dc:description><rdf:Alt><rdf:li xml:lang="x-default">Frame Review RAW qualification</rdf:li></rdf:Alt></dc:description>
          </rdf:Description>
        </rdf:RDF>
        <?xpacket end='w'?>
        """.utf8)

    struct Sample: CustomTestStringConvertible, Sendable {
        let id: Int
        let format: QualifiedRAWXMPLayout.Format
        let sha256: String
        var testDescription: String { "\(id).\(format.rawValue.uppercased())" }

        var embeddingFormat: MetadataEmbeddingFormat {
            switch format {
            case .cr2: .cr2
            case .orf: .orf
            case .pef: .pef
            }
        }

        private static var configuredFolder: String? {
            ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_QUALIFIED_RAW_FIXTURES"]
        }

        static var positive: [Sample] {
            guard configuredFolder != nil else { return [] }
            return [
                Sample(id: 983, format: .cr2, sha256: "02b23f9cc6dc4c99fb39aa4d1f65ac227804d06461ac1bd0f842aa2f3beb8fe4"),
                Sample(id: 5283, format: .orf, sha256: "bf2eef6becc0851e48231617c3e2eac27a2cdb44c75b93035c561d837952c18b"),
                Sample(id: 4677, format: .pef, sha256: "351be88038b2dd28af39e11dbece6de74efd71119a9ef667d35cdf02dcff919f"),
                Sample(id: 5832, format: .pef, sha256: "29714bc4cc754a81d2ab154a4ecf1eb5fa125d3901b10f3bd88d731c674f69c4"),
            ]
        }

        static var excluded: [Sample] {
            guard configuredFolder != nil else { return [] }
            return [
                Sample(id: 980, format: .cr2, sha256: "85bfec149261ffbae90797e45caae5e204e1e61ac62b92783925b5ee0f267d76"),
                Sample(id: 981, format: .cr2, sha256: "25d928f9e9a65525ac796bdff13e93b7b36b627568d7a17338e12dc44424078a"),
                Sample(id: 982, format: .cr2, sha256: "3ea2d03556747afcafa24f13fee69106f383dfaf3a2f436f8331f14518f20037"),
                Sample(id: 986, format: .cr2, sha256: "041bce2db5e41239795a71ff540999a8cc17e3df4af34da6a947c36a12864b8a"),
                Sample(id: 5284, format: .orf, sha256: "f0301e1b49a4ffbb366ec9800ebe9210f421fb25e75dcdf7d63e4b05bc063caf"),
                Sample(id: 5285, format: .orf, sha256: "862dda54644400335633578ea3a37912fbe56429f755499fdbcab9e993543874"),
                Sample(id: 5833, format: .pef, sha256: "dbcbd2848c0635c3bc035034b9860ef72c1de855b78e03749c65fd31e77e227e"),
                Sample(id: 5834, format: .pef, sha256: "babd6c58e5a95f0ae8396a908106a75b5d014bf0e9cb1cd315fd12fb8905815c"),
                Sample(id: 5835, format: .pef, sha256: "f90d749cb1a8aa02aad3645a2aa97ac548e240a00d2d4ce2b0674c5a407f581b"),
            ]
        }

        func readVerified() throws -> Data {
            try verifiedFixture(in: Self.configuredFolder, named: testDescription, sha256: sha256)
        }
    }
}

private func verifiedFixture(in directory: String?, named filename: String, sha256: String) throws -> Data {
    let directory = try #require(directory)
    let file = URL(fileURLWithPath: directory).appendingPathComponent(filename)
    let bytes = try Data(contentsOf: file, options: .mappedIfSafe)
    let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    try #require(digest == sha256)
    return bytes
}
