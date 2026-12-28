import Foundation
import ImageIO
import os
import Testing
import UniformTypeIdentifiers
@testable import FrameReviewCore
@testable import FrameReviewMetadata

struct CaptureMetadataWritingTests {
    @Test(arguments: [false, true])
    func copyPhotosLeavesTheCommonXMPAlone(applyTemplate: Bool) async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let jpeg = try fixture.makeFile("Frame.jpg", bytes: makeJPEG())
        let tiff = try fixture.makeFile("Frame.tif", bytes: makeImage(.tiff))
        let xmp = try fixture.makeFile("Frame.xmp", bytes: Data("Unrelated".utf8))
        let groups = try [jpeg, tiff].map { url in
            let photo = try #require(try PhotoLibrary.currentCapture(containing: url))
            let metadata = PhotoCopyMetadata(image: url, sidecar: photo.sidecar, patch: .init(caption: .set(photo.filename)),
                                             writePolicy: .default)
            return PhotoCopyGroup(files: [url], metadata: applyTemplate ? metadata : nil, reviewedCapture: photo,
                                  embedSavedJPEG: applyTemplate && url == jpeg)
        }
        let operations = try FileOperations(journalURL: fixture.journal)
        let preview = try await operations.previewPhotoCopy(groups: groups, destination: fixture.output, conflicts: .fail)
        #expect(preview.items.count == 2)
        try Data([7]).write(to: xmp, options: .atomic)
        let job = try await operations.confirmPhotoCopy(preview, after: nil)
        let reopened = try FileOperations(journalURL: fixture.journal)
        #expect(try await reopened.run(jobID: job.id).isComplete)
        #expect(try Data(contentsOf: xmp) == Data([7]))
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.output.path).sorted() == ["Frame.jpg", "Frame.tif"])
        for url in [jpeg, tiff] {
            let copy = fixture.output.appending(path: url.lastPathComponent)
            if applyTemplate {
                #expect(try await XMPStore().readEmbedded(copy).caption == url.lastPathComponent)
            } else {
                #expect(try Data(contentsOf: copy) == Data(contentsOf: url))
            }
        }
    }

    @Test(arguments: [false, true])
    func sameNameJPEGAndTIFFEditOnlyTheirOwnEmbeddedMetadata(existingXMP: Bool) async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let folder = fixture.source
        let jpeg = folder.appending(path: "Frame.jpg")
        let tiff = folder.appending(path: "Frame.tif")
        let sidecar = folder.appending(path: "Frame.xmp")
        try makeJPEG().write(to: jpeg)
        try makeImage(.tiff).write(to: tiff)
        let store = XMPStore()
        if existingXMP {
            _ = try await store.apply(.init(rating: .set(4), caption: .set("Unrelated")), to: sidecar, expected: .missing)
        }
        let originalXMP = try? Data(contentsOf: sidecar)
        let writer = CaptureMetadataWriter(store: store, images: store, folder: folder)
        for (index, url) in [jpeg, tiff].enumerated() {
            let sibling = index == 0 ? tiff : jpeg
            let unchanged = try Data(contentsOf: sibling)
            let before = try Data(contentsOf: url)
            let photo = try #require(try PhotoLibrary.currentCapture(containing: url))
            #expect(try await store.readReviewMetadata(for: photo).values.caption != "Unrelated")
            let patch = XMPPatch(rating: .set(index + 2), caption: .set(photo.filename))
            let plan = try await store.planCaptureWrite(patch, to: photo, policy: .default)
            #expect(plan.destinationURLs == [url])
            let (saved, pending) = try await writer.commit(plan, for: photo, jobID: UUID())
            #expect(saved.imageOnlyCapture != nil && pending == nil)
            #expect(try Data(contentsOf: sibling) == unchanged)
            #expect((try? Data(contentsOf: sidecar)) == originalXMP)
            if url == tiff {
                let after = try Data(contentsOf: url)
                #expect(after[8..<before.count] == before[8...])
            }
            let current = try #require(try PhotoLibrary.currentCapture(containing: url))
            #expect(current.id == photo.id)
            #expect(try await store.readReviewMetadata(for: current).values.caption == photo.filename)
            #expect(try await store.readEmbedded(url).caption == photo.filename)
            let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
            let embedded = try #require(CGImageSourceCopyMetadataAtIndex(source, 0, nil))
            let rating = CGImageMetadataCopyStringValueWithPath(embedded, nil, "xmp:Rating" as CFString)
            #expect(rating as String? == String(index + 2))
            #expect(CGImageSourceCreateImageAtIndex(source, 0, nil) != nil)
        }
        let photos = try [jpeg, tiff].compactMap { try PhotoLibrary.currentCapture(containing: $0) }
        let marks = try await store.readReviewMarks(for: photos)
        #expect(marks.map { $0?.rating } == [2, 3])
        #expect(try await store.readEmbedded(jpeg).caption == "Frame.jpg")
        #expect(try await store.readEmbedded(tiff).caption == "Frame.tif")
    }

    @Test func protectedTIFFUsesItsOwnSidecarAlongsideJPEG() async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let folder = fixture.source
        let jpeg = folder.appending(path: "Frame.jpg")
        let tiff = folder.appending(path: "Frame.tif")
        if let fixture = ProcessInfo.processInfo.environment["SLUG_TEST_PROTECTED_PAIR_STEM"] {
            for file in [jpeg, tiff] {
                try FileManager.default.copyItem(at: URL(filePath: fixture + "." + file.pathExtension), to: file)
            }
        } else {
            try makeJPEG().write(to: jpeg)
            // A second directory carries the Content Credentials tag, even when IFD0 has none.
            var bytes = try makeImage(.tiff)
            let order: TIFFByteOrder = bytes.first == 0x49 ? .little : .big
            let next = bytes.withUnsafeBytes { buffer in
                let first = Int(order.uint32(buffer, at: 4))
                return first + 2 + Int(order.uint16(buffer, at: first)) * 12
            }
            if !bytes.count.isMultiple(of: 2) { bytes.append(0) }
            bytes.replaceSubrange(next..<(next + 4), with: order.bytes(UInt32(bytes.count)))
            for value: UInt16 in [1, 52545, 7] { bytes.append(contentsOf: order.bytes(value)) }
            for value: UInt32 in [4, 1, 0] { bytes.append(contentsOf: order.bytes(value)) }
            try bytes.write(to: tiff)
        }
        let store = XMPStore()
        let sidecar = folder.appending(path: "Frame.xmp")
        let unrelated = Data("An unrelated or unreadable sidecar".utf8)
        try unrelated.write(to: sidecar)
        let chosen = try #require(try PhotoLibrary.currentCapture(containing: jpeg))
        let jpegPlan = try await store.planCaptureWrite(.init(rating: .set(2)), to: chosen, policy: .default)
        let writer = CaptureMetadataWriter(store: store, images: store, folder: folder)
        _ = try await writer.commit(jpegPlan, for: chosen, jobID: UUID())
        let protected = try #require(try PhotoLibrary.currentCapture(containing: tiff))
        let dedicated = tiff.appendingPathExtension("xmp")
        try #require(protected.reviewSidecar == dedicated)
        let patch = XMPPatch(rating: .set(4), label: .set("Red"), caption: .set("Proof"),
                             iptc: [.photoMechanicTag: .set(.text("True"))])
        for policy: MetadataWritePolicy in [.default, .jpeg, .sidecar] {
            let plan = try await store.planCaptureWrite(patch, to: protected, policy: policy, readOrder: .jpegRAWSidecar)
            #expect(plan.destinationURLs == [dedicated])
        }
        let plan = try await store.planCaptureWrite(patch, to: protected, policy: .default)
        let (_, pending) = try await writer.commit(plan, for: protected, jobID: UUID())
        #expect(pending == nil)
        let reopened = try #require(try PhotoLibrary.currentCapture(containing: tiff))
        #expect(reopened.id == protected.id)
        #expect(reopened.files.map(\.url) == [tiff, dedicated])
        #expect(try PhotoLibrary.currentCapture(containing: dedicated) == reopened)
        #expect(try !PhotoLibrary.captureGroupHasChanged(reopened))
        let reader = XMPStore()
        for order in MetadataReadOrder.allCases {
            let marks = try await reader.readReviewMarks(for: [reopened], readOrder: order)
            #expect(marks[0]?.rating == 4)
            #expect(marks[0]?.label == "Red")
            #expect(marks[0]?.tagged == true)
            #expect(try await reader.readReviewMetadata(for: reopened, readOrder: order).values.caption == "Proof")
        }
        #expect(try PhotoLibrary.currentCapture(containing: jpeg)?.files.count == 1)
        #expect(try Data(contentsOf: sidecar) == unrelated)
        #expect(try await store.readEmbedded(jpeg).rating == 2)
        #expect(protected.primary.isCurrent())
    }

    @Test func standaloneDevelopedImagesUseTheirFormatAndKeepDistinctEdits() async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let store = XMPStore()
        let writer = CaptureMetadataWriter(store: store, images: store, folder: fixture.source)
        let jpeg = try fixture.makeFile("Photo.jpg", bytes: makeJPEG())
        let standalone = try #require(try PhotoLibrary.currentCapture(containing: jpeg))
        let defaultPlan = try await store.planCaptureWrite(.init(rating: .set(4)), to: standalone, policy: .default)
        #expect(defaultPlan.destinationURLs == [jpeg])
        _ = try await writer.commit(defaultPlan, for: standalone, jobID: UUID())
        #expect(!FileManager.default.fileExists(atPath: standalone.sidecar.path))
        let png = try fixture.makeFile("Photo.png", bytes: makeImage(.png))
        let raw = try fixture.makeFile("Photo.NEF", bytes: Data([3]))
        let common = try fixture.makeFile("Photo.xmp", bytes: Data("Unrelated".utf8))
        let image = try #require(try PhotoLibrary.currentCapture(containing: png))
        let original = try Data(contentsOf: png)
        let patch = XMPPatch(rating: .set(2), label: .set("Green"))
        let plan = try await store.planCaptureWrite(patch, to: image, policy: .default)
        #expect(plan.destinationURLs == [png.appendingPathExtension("xmp")])
        _ = try await writer.commit(plan, for: image, jobID: UUID())
        let current = try #require(try PhotoLibrary.currentCapture(containing: png))
        #expect(try await store.readReviewMetadata(for: current).values.rating == 2)
        #expect(try Data(contentsOf: png) == original)
        #expect(try Data(contentsOf: common) == Data("Unrelated".utf8))
        #expect(try PhotoLibrary.currentCapture(containing: raw)?.isPair == true)
        #expect(try await store.readEmbedded(jpeg).rating == 4)
    }

    @Test func standaloneTIFFEmbedsMarksWithoutCreatingASidecar() async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let tiff = try fixture.makeFile("Photo.TIFF", bytes: makeImage(.tiff))
        let capture = try #require(try PhotoLibrary.currentCapture(containing: tiff))
        let store = XMPStore()
        let writer = CaptureMetadataWriter(store: store, images: store, folder: fixture.source)
        let patch = XMPPatch(rating: .set(5), label: .set("Green"), iptc: [.photoMechanicTag: .set(.text("True"))])
        let plan = try await store.planCaptureWrite(patch, to: capture, policy: .default)
        #expect(plan.destinationURLs == [tiff])
        _ = try await writer.commit(plan, for: capture, jobID: UUID())
        let embedded = try await store.readEmbedded(tiff)
        #expect(embedded.rating == 5)
        #expect(embedded.label == "Green")
        #expect(embedded.iptc[.photoMechanicTag] == .text("True"))
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.source.path) == ["Photo.TIFF"])
    }

    @Test func aBatchEmbedsDifferentRatingsAndUndoesBothImages() async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let folder = fixture.source
        let jpeg = folder.appending(path: "Review.jpeg")
        let tiff = folder.appending(path: "Review.TIFF")
        let originals = [jpeg: try makeJPEG(), tiff: try makeImage(.tiff)]
        for (url, data) in originals { try data.write(to: url) }
        let photos = try [tiff, jpeg].compactMap { try PhotoLibrary.currentCapture(containing: $0) }
        try #require(photos.count == 2)
        let store = XMPStore()
        let recorder = MetadataChangeRecorder(budget: .init(limit: 1_048_576))
        let writer = CaptureMetadataWriter(store: store, images: store, folder: folder, recordingChanges: recorder)
        var targets = try await store.planEdits(.init(rating: .set(4)), to: photos, policy: .default, readOrder: .default)
        targets[1] = try await store.planEdits(.init(rating: .set(3)), to: [photos[1]], policy: .default, readOrder: .default)[0]
        let job = MetadataBatch(targets: targets, reviewed: true, writer: writer)
        let result = await job.run(jobID: UUID())
        #expect(result.outcomes.map(\.status) == [.saved, .saved])
        #expect(recorder.changes.map(\.url) == [tiff, jpeg])
        #expect(try await store.readEmbedded(tiff).rating == 4)
        #expect(try await store.readEmbedded(jpeg).rating == 3)
        let undone = try await store.replayHistory(recorder.changes, captures: photos, direction: .undo)
        for (url, data) in originals { #expect(try Data(contentsOf: url) == data) }
        _ = try await store.replayHistory(undone, captures: photos, direction: .redo)
        #expect(try await store.readEmbedded(tiff).rating == 4)
        #expect(try await store.readEmbedded(jpeg).rating == 3)
        #expect(!FileManager.default.fileExists(atPath: photos[0].sidecar.path))
    }

    @Test func photoMechanicJPEGPickUsesTheSameReadOrderAsOtherFields() async throws {
        let folder = testTemporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let jpeg = folder.appending(path: "Take.jpg")
        try makeJPEG().write(to: jpeg)
        let store = XMPStore()
        let original = try #require(PhotoFile(url: jpeg, kind: .raster))
        let before = try await store.readJPEG(original)
        let tagged = XMPPatch(iptc: [.photoMechanicTag: .set(.text("True"))])
        let untagged = XMPPatch(iptc: [.photoMechanicTag: .set(.text("False"))])
        let embedded = try await store.embedJPEG(tagged, in: original, expected: before.version)
        let xmp = folder.appending(path: "Take.xmp")
        _ = try await store.apply(untagged, to: xmp, expected: .missing)
        var capture: PhotoCapture?
        for try await scan in PhotoLibrary.scan(folder) where scan.isComplete { capture = scan.captures.first }
        let reviewed = try #require(capture)
        #expect(try await store.readReviewMetadata(for: reviewed).tagged == false)
        #expect(try await store.readReviewMarks(for: [reviewed]).first??.tagged == false)
        #expect(try await store.readReviewMetadata(for: reviewed, readOrder: .jpegSidecarRAW).tagged == true)

        let oldSidecar = try await store.read(xmp)
        let newSidecar = try await store.apply(tagged, to: xmp, expected: oldSidecar.version)
        let sidecar = try #require(PhotoFile(url: xmp, kind: .xmp))
        let updated = try await store.embedJPEG(untagged, in: embedded.image, expected: embedded.snapshot.version)
        let changed = reviewed.replacingFile(embedded.image, with: updated.image)
            .publishingSidecar(sidecar, replacing: reviewed.files.first { $0.kind == .xmp })
        #expect(newSidecar.metadata.iptc[.photoMechanicTag] == .text("True"))
        #expect(try await store.readReviewMetadata(for: changed).tagged == true)
        #expect(try await store.readReviewMarks(for: [changed]).first??.tagged == true)
    }

    @Test func photoMechanicSharedTagAndExplicitClearTakePriorityOnAPair() async throws {
        try await withPair { capture in
            let store = XMPStore()
            let jpeg = try #require(capture.raster)
            let snapshot = try await store.readJPEG(jpeg)
            let tagged = XMPPatch(iptc: [.photoMechanicTag: .set(.text("True"))])
            let embedded = try await store.embedJPEG(tagged, in: jpeg, expected: snapshot.version)
            let pair = capture.replacingFile(jpeg, with: embedded.image)
            #expect(try await store.readReviewMetadata(for: pair).tagged == true)
            let original = try await store.read(pair.sidecar)
            let untag = XMPPatch(iptc: [.photoMechanicTag: .set(.text("False"))])
            _ = try await store.apply(untag, to: pair.sidecar, expected: original.version)
            let sidecar = try #require(PhotoFile(url: pair.sidecar, kind: .xmp))
            let updated = pair.publishingSidecar(sidecar, replacing: pair.files.first { $0.kind == .xmp })
            #expect(try await store.readReviewMetadata(for: updated).tagged == false)
            #expect(try await store.readReviewMarks(for: [updated], readOrder: .jpegSidecarRAW).first??.tagged == true)
        }
    }

    @Test(arguments: MetadataReadOrder.allCases)
    func priorityAgreesAcrossReviewSelectionAndClipboard(_ order: FrameReviewMetadata.MetadataReadOrder) async throws {
        try await withPair(distinctMarks: true) { capture in
            let store = XMPStore()
            let source = try #require(order.sources.first)
            let expected: (caption: String, rating: Int, label: String) = switch source {
            case .sidecar: ("Canonical", 1, "Blue")
            case .raw: ("RAW", 3, "Red")
            case .developedImage: ("JPEG", 5, "Green")
            }
            let review = try await store.readReviewMetadata(for: capture, readOrder: order)
            let selection = try await store.readSelectionEditorialMetadata(for: capture, readOrder: order)
            let clipboard = try await store.readEditorialMetadataSnapshot(for: capture, readOrder: order)
            let marks = try await store.readReviewMarks(for: [capture], readOrder: order)
            let nextEmbedded = try #require(order.sources.first { $0 != .sidecar })
            let inheritedHeadline = nextEmbedded == .raw ? "RAW headline" : "JPEG headline"
            #expect(review.values.caption == expected.caption)
            #expect(review.values.headline == inheritedHeadline)
            #expect(selection.values.caption == expected.caption)
            #expect(selection.values.headline == inheritedHeadline)
            #expect(clipboard.values.caption == expected.caption)
            #expect(clipboard.values.headline == inheritedHeadline)
            #expect(review.values.rating == expected.rating && review.portableLabel == expected.label)
            #expect(marks[0]?.rating == expected.rating && marks[0]?.label == expected.label)
        }
    }

    @Test func jpegOnlyEditsAPairWhenJPEGHasPriority() async throws {
        try await withPair { capture in
            let store = XMPStore()
            let jpeg = try #require(capture.raster)
            let originalRAW = try Data(contentsOf: capture.primary.url)
            let originalSidecar = try Data(contentsOf: capture.sidecar)
            let patch = XMPPatch(label: .clear, caption: .set("Desk caption"), keywords: .clear)
            let imageOnly = try await store.planCaptureWrite(patch, to: capture, policy: .jpeg, readOrder: .sidecarRAWJPEG)
            #expect(imageOnly.needsOrderedRead && imageOnly.destinationURLs == [jpeg.url])
            let sidecarOnly = try await store.planCaptureWrite(patch, to: capture, policy: .sidecar, readOrder: .jpegSidecarRAW)
            #expect(sidecarOnly.needsOrderedRead && sidecarOnly.destinationURLs == [capture.sidecar])
            let plan = try await store.planCaptureWrite(patch, to: capture, policy: .jpeg, readOrder: .jpegSidecarRAW)
            guard case .embedImages(let projections) = plan.mode else {
                Issue.record("Expected an image-only edit")
                return
            }
            let projection = try #require(projections.first)
            #expect(projections.map(\.image) == [jpeg])
            let updated = try await store.applyCaptureProjection(projection, capture: capture)
            let current = capture.replacingFile(jpeg, with: updated)
            let saved = try await store.readReviewMetadata(for: current, readOrder: .jpegSidecarRAW)
            #expect(saved.values.caption == "Desk caption")
            #expect(saved.values.keywords.isEmpty && saved.portableLabel == "")
            #expect(try await store.readJPEG(updated).hasExplicitLabel)
            #expect(try Data(contentsOf: current.primary.url) == originalRAW)
            #expect(try Data(contentsOf: current.sidecar) == originalSidecar)
        }
    }

    @Test(arguments: MetadataWritePolicy.allCases.filter(\.writesSidecar))
    func projectsOnlyTheResolvedEdit(_ policy: FrameReviewMetadata.MetadataWritePolicy) async throws {
        try await withPair { capture in
            let store = XMPStore()
            let raw = capture.primary
            let jpeg = try #require(capture.raster)
            let originalRAW = try Data(contentsOf: raw.url)
            let originalJPEG = try Data(contentsOf: jpeg.url)
            let edit = XMPPatch(rating: .clear, label: .clear, caption: .set(" and friends"),
                                captionPlacement: .append, keywords: .append(["editorial"]))
            let plan = try await store.planCaptureWrite(edit, to: capture, policy: policy)
            let targets = (policy.embedsRAW ? [raw] : []) + (policy.embedsDevelopedImage ? [jpeg] : [])
            #expect(plan.mode == .sidecar(targets: targets))
            try await store.validate(plan)
            let saved = try await store.applyCaptureSidecar(plan)
            #expect(saved.snapshot.metadata.caption == "Canonical and friends")
            #expect(saved.snapshot.metadata.rating == 0)
            #expect(saved.snapshot.metadata.keywords == ["canonical", "editorial"])
            #expect(saved.snapshot.hasExplicitLabel && saved.snapshot.metadata.label == nil)
            #expect(saved.snapshot.metadata.credit == "Sidecar credit")
            #expect(try Data(contentsOf: raw.url) == originalRAW)
            #expect(try Data(contentsOf: jpeg.url) == originalJPEG)

            #expect(saved.projections.map(\.image) == targets)
            var current = capture
            for projection in saved.projections {
                let encoded = try JSONEncoder().encode(projection)
                let decoded = try JSONDecoder().decode(CaptureMetadataProjection.self, from: encoded)
                #expect(projection == decoded)
                let updated = try await store.applyCaptureProjection(decoded, capture: current)
                current = current.replacingFile(projection.image, with: updated)
                let embedded = if updated.kind == .raw { try await store.readDNG(updated) } else { try await store.readJPEG(updated) }
                #expect(embedded.metadata.caption == "Canonical and friends")
                #expect(embedded.metadata.keywords == ["canonical", "editorial"])
                #expect(embedded.metadata.rating == 0)
                #expect(embedded.hasExplicitLabel)
                #expect(embedded.metadata.credit == (updated.kind == .raw ? "RAW credit" : "JPEG credit"))
                let imageBytes = try Data(contentsOf: updated.url)
                let xmp: Data? = if updated.kind == .raw { try DNGXMPLayout(imageBytes).packet(in: imageBytes) }
                                 else { try JPEGXMPLayout(imageBytes).packet(in: imageBytes) }
                let packet = try XMPPacket(xmp)
                #expect(try packet.document.nodes(forXPath: "//*[@xml:lang='fr']").first?.stringValue == "Target translation")
            }
            if !targets.contains(jpeg) { #expect(try Data(contentsOf: jpeg.url) == originalJPEG) }
            if !targets.contains(raw) { #expect(try Data(contentsOf: raw.url) == originalRAW) }
        }
    }

    @Test(arguments: [MetadataWritePolicy.raw, .rawAndJPEG])
    func imageOnlyProjectionEditsThePrimaryAndPreservesUnrelatedSidecar(_ policy: FrameReviewMetadata.MetadataWritePolicy) async throws {
        try await withPair { capture in
            let store = XMPStore()
            let xmp = try Data(contentsOf: capture.sidecar)
            let plan = try await store.planCaptureWrite(XMPPatch(headline: .set("New headline")), to: capture, policy: policy)
            guard case .embedImages(let projections) = plan.mode else {
                Issue.record("Expected an image-only edit")
                return
            }
            #expect(projections.map(\.image.kind) == (policy.embedsDevelopedImage ? [.raw, .raster] : [.raw]))
            var current = capture
            for projection in projections {
                let intended = OSAllocatedUnfairLock(initialState: Optional<XMPVersion>.none)
                let replacement = try await store.applyCaptureProjection(projection, capture: current,
                                                                         recordIntendedImageVersion: { proof in
                    intended.withLock { $0 = proof }
                })
                #expect(try await store.publishedImageVersion(for: replacement) == intended.withLock { $0 })
                current = current.replacingFile(projection.image, with: replacement)
            }
            let saved = try await store.readReviewMetadata(for: current)
            #expect(current != capture)
            #expect(saved.values.headline == "New headline")
            #expect(saved.values.caption == "Canonical")
            #expect(try Data(contentsOf: capture.sidecar) == xmp)
        }
    }

    @Test func emptyImageOnlyEditStillChecksTheSidecarVersion() async throws {
        try await withPair { capture in
            let store = XMPStore()
            let plan = try await store.planCaptureWrite(XMPPatch(), to: capture, policy: .rawAndJPEG)
            #expect(plan.mode == .verifyImageOnly)
            #expect(plan.destinationURLs.isEmpty)
            await #expect(throws: XMPStoreError.requiresAuthoritativeEmbedding(capture.primary.url.pathExtension)) {
                try await store.applyCaptureSidecar(plan)
            }
            _ = try await store.apply(XMPPatch(rating: .set(3)), to: capture.sidecar, expected: plan.expectedVersion)
            await #expect(throws: XMPStoreError.conflict) {
                try await store.validate(plan)
            }
        }
    }

    @Test func changedSidecarPreventsApplyingAnOlderProjection() async throws {
        try await withPair { capture in
            let store = XMPStore()
            let original = try Data(contentsOf: capture.primary.url)
            let plan = try await store.planCaptureWrite(XMPPatch(rating: .set(3)), to: capture, policy: .sidecarAndRAW)
            let saved = try await store.applyCaptureSidecar(plan)
            let projection = try #require(saved.projections.first)
            _ = try await store.apply(XMPPatch(rating: .set(4)), to: capture.sidecar, expected: saved.snapshot.version)
            do {
                _ = try await store.applyCaptureProjection(projection, capture: capture)
                Issue.record("An obsolete edit reached the original")
            } catch let failure as MetadataProjectionWriteFailure {
                #expect(failure.publication == .notPublished)
                #expect(failure.underlyingError as? XMPStoreError == .conflict)
            }
            #expect(try Data(contentsOf: capture.primary.url) == original)
            #expect(try await store.read(capture.sidecar).metadata.rating == 4)
        }
    }

    @Test func disjointEditCanUseFreshSidecarOnlyBeforePlanning() async throws {
        try await withPair { capture in
            let store = XMPStore()
            let old = try await store.read(capture.sidecar)
            let outside = try await store.apply(XMPPatch(credit: .set("New credit")), to: capture.sidecar, expected: old.version)
            let plan = try await store.planCaptureWrite(XMPPatch(caption: .set("Reviewed")), to: capture,
                                                        policy: .sidecarAndJPEG, baseline: old)
            #expect(plan.expectedVersion == outside.version)
            let later = try await store.apply(XMPPatch(credit: .set("Later credit")), to: capture.sidecar, expected: outside.version)
            await #expect(throws: XMPStoreError.conflict) { try await store.validate(plan) }
            await #expect(throws: XMPSidecarWriteFailure.self) { try await store.applyCaptureSidecar(plan) }
            await #expect(throws: XMPStoreError.conflict) {
                try await store.planCaptureWrite(XMPPatch(credit: .set("Mine")), to: capture, policy: .sidecar,
                                                 baseline: old)
            }
            #expect(try await store.read(capture.sidecar) == later)
        }
    }

    @Test func repeatedEditVerifiesTheUnchangedSidecarAndImageOnceEach() async throws {
        try await withPair { capture in
            let store = XMPStore()
            let writer = CaptureMetadataWriter(store: store, images: store, folder: capture.directory)
            let patch = XMPPatch(rating: .set(1))
            for expected in [MetadataBatch.Outcome.Status.saved, .unchanged] {
                let current = try #require(try PhotoLibrary.currentCapture(containing: capture.primary.url))
                let targets = try await store.planEdits(patch, to: [current], policy: .sidecarAndRAW, readOrder: .default)
                let job = MetadataBatch(targets: targets, reviewed: false, writer: writer)
                let id = UUID()
                let result = await job.run(jobID: id)
                #expect(result.jobID == id && result.isSuccessful)
                let outcome = try #require(result.outcomes.first)
                #expect(outcome.status == expected)
                #expect(outcome.files.map(\.url) == [current.sidecar, current.primary.url])
                #expect(outcome.files.map(\.outcome) == [.verified, .verified])
                #expect(try await store.read(capture.sidecar).metadata.rating == 1)
                #expect(try await store.readEmbedded(capture.primary.url).rating == 1)
                #expect(try await store.readEmbedded(capture.raster!.url).rating == 5)
            }
        }
    }

    @Test func stopOrRejectedReviewLeavesEveryDestinationUnattempted() async throws {
        try await withPair { capture in
            let store = XMPStore()
            let writer = CaptureMetadataWriter(store: store, images: store, folder: capture.directory)
            let targets = try await store.planEdits(.init(rating: .set(1)), to: [capture], policy: .sidecarAndJPEG,
                                                   readOrder: .default)
            let job = MetadataBatch(targets: targets, reviewed: true, writer: writer)
            let urls = [capture.sidecar, capture.raster!.url]
            let before = try urls.map { try Data(contentsOf: $0) }
            let stopped = await job.run(jobID: UUID(), stopped: { true })
            #expect(stopped.stopped && !stopped.isSuccessful)
            #expect(try urls.map { try Data(contentsOf: $0) } == before)
            _ = try await store.apply(.init(credit: .set("Changed")), to: capture.sidecar, expected: targets[0].write.expectedVersion)
            let changed = try urls.map { try Data(contentsOf: $0) }
            let rejected = await job.run(jobID: UUID())
            #expect(!rejected.stopped && !rejected.isSuccessful)
            for result in [stopped, rejected] {
                #expect(result.outcomes.flatMap(\.files).map(\.url) == urls)
                #expect(result.outcomes.flatMap(\.files).map(\.outcome) == [.unattempted, .unattempted])
            }
            #expect(try urls.map { try Data(contentsOf: $0) } == changed)
        }
    }

    @Test func imageSaveReturnsTheVerifiedImageAndDisplayReadsInheritedFieldsSeparately() async throws {
        try await withPair { capture in
            let store = XMPStore()
            let writer = CaptureMetadataWriter(store: store, images: store, folder: capture.directory)
            let plan = try await store.planCaptureWrite(.init(headline: .set("New headline")), to: capture, policy: .jpeg)
            let (write, pending) = try await writer.commit(plan, for: capture, jobID: UUID())
            #expect(pending == nil && write.imageFilesChanged)
            #expect(write.snapshot.version == plan.expectedVersion)
            #expect(write.snapshot.metadata.headline == "New headline")
            #expect(write.snapshot.metadata.caption == "JPEG")
            let current = try #require(write.imageOnlyCapture)
            let display = try await store.readReviewMetadata(for: current)
            #expect(display.values.headline == "New headline")
            #expect(display.values.caption == "Canonical")
        }
    }

    @Test func transferRendersWithoutWritingTheSource() async throws {
        try await withPair { capture in
            let jpeg = try #require(capture.raster)
            let before = try Data(contentsOf: jpeg.url)
            let originalSidecar = try Data(contentsOf: capture.sidecar)
            let edit = XMPPatch(keywords: .append(["added"]), credit: .clear)
            let plan = try XMPStore.renderCopyMetadata(edit, sourceSidecar: capture.sidecar, sourceImage: capture.primary.url)
            let rewritten = try #require(try XMPStore.renderMetadataProjection(plan.projection, in: jpeg.url))
            let layout = try JPEGXMPLayout(rewritten)
            let xmp = try #require(layout.packet(in: rewritten))
            let packet = try XMPPacket(xmp)
            #expect(try packet.metadata().keywords == ["canonical", "added"])
            #expect(try packet.metadata().credit == "")
            #expect(try Data(contentsOf: jpeg.url) == before)
            #expect(try Data(contentsOf: capture.sidecar) == originalSidecar)
        }
    }

    @Test func editorialPasteKeepsOrderedCreatorsAndExactKeywordEntries() async throws {
        try await withPair { capture in
            let jpeg = try #require(capture.raster)
            let sourceImage = capture.directory.appending(path: "Source.jpg")
            let sourceSidecar = capture.directory.appending(path: "Source.xmp")
            try Data(contentsOf: jpeg.url).write(to: sourceImage)
            try Data("""
                <x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
                  <rdf:Description rdf:about="" xmlns:dc="http://purl.org/dc/elements/1.1/">
                    <dc:creator><rdf:Seq><rdf:li>Reporter</rdf:li><rdf:li>Contributor</rdf:li></rdf:Seq></dc:creator>
                    <dc:subject><rdf:Bag><rdf:li>Repeat</rdf:li><rdf:li>Repeat</rdf:li></rdf:Bag></dc:subject>
                  </rdf:Description>
                </rdf:RDF></x:xmpmeta>
                """.utf8).write(to: sourceSidecar)
            let source = try #require(PhotoFile(url: sourceImage, kind: .raster))
            let sidecar = try #require(PhotoFile(url: sourceSidecar, kind: .xmp))
            let sourceCapture = PhotoCapture(id: "Source", files: [source, sidecar], directory: capture.directory,
                                             storageStem: "Source", hasAmbiguousCompanions: false)
            let store = XMPStore()
            let editorial = try await store.readEditorialMetadataSnapshot(for: sourceCapture)
            let plan = try await store.planCaptureEditorialPaste(editorial, to: capture, policy: .sidecarRAWAndJPEG)
            let saved = try await store.applyCaptureSidecar(plan)
            let projection = try #require(saved.projections.first { $0.image == jpeg })
            let updated = try await store.applyCaptureProjection(projection, capture: capture)
            let result = try await store.readJPEG(updated)
            #expect(result.metadata.keywords == ["Repeat", "Repeat"])
            #expect(result.metadata.rating == 5)
            let image = try Data(contentsOf: updated.url)
            let layout = try JPEGXMPLayout(image)
            let packet = try XMPPacket(layout.packet(in: image))
            #expect(try packet.document.nodes(forXPath: "//*[local-name()='creator']/*/*").map(\.stringValue) ==
                    ["Reporter", "Contributor"])
        }
    }

    @Test(arguments: MetadataReadOrder.allCases)
    func orderedAppends(order: FrameReviewMetadata.MetadataReadOrder) async throws {
        for policy in MetadataWritePolicy.allCases {
            try await checkOrderedAppend(order: order, policy: policy)
        }
    }

    private func checkOrderedAppend(order: MetadataReadOrder, policy: MetadataWritePolicy) async throws {
        try await withPair(distinctMarks: true) { capture in
            let store = XMPStore()
            let before = try await store.readReviewMetadata(for: capture, readOrder: order).values
            let visible = switch order.sources[0] {
            case .sidecar: policy.writesSidecar
            case .developedImage: policy.embedsDevelopedImage
            case .raw: policy.embedsRAW
            }
            let patch = XMPPatch(caption: .set(" plus"), captionPlacement: .append, keywords: .append(["plus"]))
            let plan = try await store.planCaptureWrite(patch, to: capture, policy: policy, readOrder: order)
            #expect(plan.needsOrderedRead == !visible)
            var current = capture
            let projections: [CaptureMetadataProjection]
            switch plan.mode {
            case .sidecar:
                let saved = try await store.applyCaptureSidecar(plan)
                projections = saved.projections
                if let file = saved.sidecarFile { current = current.publishingSidecar(file, replacing: saved.previousSidecar) }
            case .embedImages(let writes): projections = writes
            case .verifyImageOnly: projections = []
            }
            for projection in projections {
                let record: (@Sendable (XMPVersion) throws -> Void)? = if policy.writesSidecar { nil } else { { _ in } }
                let file = try await store.applyCaptureProjection(projection, capture: current, recordIntendedImageVersion: record)
                current = current.replacingFile(projection.image, with: file)
            }
            let after = try await store.readReviewMetadata(for: current, readOrder: order).values
            #expect(after.caption == (visible ? (before.caption ?? "") + " plus" : before.caption))
            #expect(after.keywords == (visible ? before.keywords + ["plus"] : before.keywords))
            #expect(after.credit == before.credit)
            #expect(after.rating == before.rating)
            for priority in MetadataReadOrder.allCases where policy.includes(priority.sources[0]) {
                let saved = try await store.readReviewMetadata(for: current, readOrder: priority).values
                #expect(saved.caption == (before.caption ?? "") + " plus")
                #expect(saved.keywords == before.keywords + ["plus"])
            }
        }
    }

    @Test func reopenedTransferKeepsTheReviewedOrderAndCompanion() async throws {
        try await withPair { capture in
            let jpeg = try #require(capture.raster?.url)
            let input = PreparedCopyMetadata(
                image: capture.primary.url, imageVersion: try FileVersion.read(capture.primary.url),
                sidecar: capture.sidecar, sidecarVersion: try FileVersion.read(capture.sidecar),
                companion: .init(image: jpeg, version: try FileVersion.read(jpeg)), readOrder: .jpegRAWSidecar,
                patch: XMPPatch(keywords: .append(["job"])), fixedDateBirthClock: nil,
                variableCaptureDayFallback: nil, variableCaptureShortDate: nil,
                readsContainerMetadata: true, metadataReaderVersion: .current
            )
            let planned = try #require(try input.plannedOutput())
            let journal = try JSONEncoder().encode(planned)
            let reopened = try JSONDecoder().decode(PreparedCopyMetadata.self, from: journal)
            #expect(reopened.readOrder == .jpegRAWSidecar)
            #expect(try reopened.render() == planned.render())
            #expect(try XMPPacket(reopened.render()).snapshot(version: .missing).metadata.keywords == ["jpeg", "job"])
            var legacy = input
            legacy.readOrder = nil
            let original = try JSONDecoder().decode(PreparedCopyMetadata.self, from: JSONEncoder().encode(legacy))
            #expect(original.readOrder == nil)
            #expect(try XMPPacket(original.render()).snapshot(version: .missing).metadata.keywords == ["canonical", "job"])
            try Data("changed".utf8).write(to: jpeg)
            #expect(throws: FileOperationError.self) { try reopened.render() }
        }
    }

    @Test func transferUsesSelectedBaseAndKeepsClears() async throws {
        try await withPair { capture in
            let paired = try #require(capture.raster?.url)
            let store = XMPStore()
            func rendered(_ order: MetadataReadOrder) throws -> XMPMetadata {
                var patch = XMPPatch(caption: .set(" ({credit})"), captionPlacement: .append, keywords: .append(["added"]))
                patch.templateVariableStyle = .frameReview
                let result = try XMPStore.renderCopyMetadata(
                    patch, sourceSidecar: capture.sidecar, sourceImage: capture.primary.url, readOrder: order, companion: paired
                )
                return try XMPPacket(result.sidecar).snapshot(version: .missing).metadata
            }
            for order in MetadataReadOrder.allCases {
                let before = try await store.readReviewMetadata(for: capture, readOrder: order).values
                let after = try rendered(order)
                #expect(after.caption == (before.caption ?? "") + " (\(before.credit ?? ""))")
                #expect(after.keywords == before.keywords + ["added"])
                #expect(after.credit == "Sidecar credit")
            }
            let version = try await store.read(capture.sidecar).version
            _ = try await store.apply(XMPPatch(caption: .set(""), keywords: .replace([])), to: capture.sidecar, expected: version)
            let cleared = try rendered(.default)
            #expect(cleared.caption == " (Sidecar credit)")
            #expect(cleared.keywords == ["added"])
            try FileManager.default.removeItem(at: capture.sidecar)
            let missing = try rendered(.default)
            #expect(missing.caption == "JPEG (JPEG credit)")
            #expect(missing.keywords == ["jpeg", "added"])
        }
    }

    private func withPair(distinctMarks: Bool = false, _ check: (PhotoCapture) async throws -> Void) async throws {
        let directory = testTemporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let raw = directory.appending(path: "Pair.dng")
        let jpeg = directory.appending(path: "Pair.jpg")
        let sidecar = directory.appending(path: "Pair.xmp")
        let rawPacket = packet(caption: "RAW", keyword: "raw", credit: "RAW credit",
                               rating: distinctMarks ? 3 : 5, label: distinctMarks ? "Red" : "Green",
                               headline: distinctMarks ? "RAW headline" : nil)
        try DNGFixture(order: .little).file(packet: rawPacket).write(to: raw)
        let jpegPacket = packet(caption: "JPEG", keyword: "jpeg", credit: "JPEG credit",
                                headline: distinctMarks ? "JPEG headline" : nil)
        try JPEGTestFixture.inserting([JPEGTestFixture.xmpSegment(jpegPacket)], in: makeJPEG()).write(to: jpeg)
        try packet(caption: "Canonical", keyword: "canonical", credit: "Sidecar credit",
                   rating: distinctMarks ? 1 : 5, label: distinctMarks ? "Blue" : "Green").write(to: sidecar)
        for try await scan in PhotoLibrary.scan(directory) where scan.isComplete {
            let capture = try #require(scan.captures.first)
            #expect(capture.isPair)
            try await check(capture)
            return
        }
        Issue.record("No complete capture scan")
    }

    private func packet(caption: String, keyword: String, credit: String, rating: Int = 5, label: String = "Green",
                        headline: String? = nil) -> Data {
        Data("""
            <x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
              <rdf:Description rdf:about="" xmlns:xmp="http://ns.adobe.com/xap/1.0/"
                  xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:photoshop="http://ns.adobe.com/photoshop/1.0/">
                <dc:description><rdf:Alt><rdf:li xml:lang="x-default">\(caption)</rdf:li><rdf:li xml:lang="fr">Target translation</rdf:li></rdf:Alt></dc:description>
                <dc:subject><rdf:Bag><rdf:li>\(keyword)</rdf:li></rdf:Bag></dc:subject>
                \(headline.map { "<photoshop:Headline>\($0)</photoshop:Headline>" } ?? "")
                <photoshop:Credit>\(credit)</photoshop:Credit><xmp:Label>\(label)</xmp:Label><xmp:Rating>\(rating)</xmp:Rating>
              </rdf:Description>
            </rdf:RDF></x:xmpmeta>
            """.utf8)
    }

    private func makeJPEG() throws -> Data { try makeImage(.jpeg) }

    private func makeImage(_ type: UTType) throws -> Data {
        let context = try #require(CGContext(data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 8,
                                            space: CGColorSpaceCreateDeviceRGB(),
                                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let image = try #require(context.makeImage())
        let data = NSMutableData()
        let output = try #require(CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(output, image, nil)
        #expect(CGImageDestinationFinalize(output))
        return data as Data
    }
}
