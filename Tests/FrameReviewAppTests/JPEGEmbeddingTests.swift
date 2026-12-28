import CoreGraphics
import Foundation
import ImageIO
import os
import Testing
import UniformTypeIdentifiers
@testable import FrameReviewApp
@testable import FrameReviewCore

@MainActor
struct JPEGEmbeddingTests {
    @Test func embedSavedTIFFMetadataSkipsContentCredentials() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let ordinary = try fixture.makeJPEG("Proof.tiff", type: .tiff)
        let protected = try fixture.makeJPEG("Original.tif", type: .tiff)
        let original = try Data(contentsOf: protected)
        try Data([1]).write(to: protected.appendingPathExtension("c2pa"))
        let store = XMPStore()
        for image in [ordinary, protected] {
            _ = try await store.apply(.init(rating: .set(4)), to: image.appendingPathExtension("xmp"), expected: .missing)
        }
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        workspace.selectAll()
        #expect(ShortcutCommand.embedCommands.contains(.embedTIFF))
        let request = try #require(workspace.embeddingRequest(in: .tiff, surfaceMode: .grid))
        #expect(request.captures.map(\.primary.url) == [ordinary])
        try await #require(workspace.embedMetadata(request)).value
        #expect(try await store.readEmbedded(ordinary).rating == 4)
        #expect(try Data(contentsOf: protected) == original)
    }

    @Test func mixedDevelopedImagesSaveMarksReopenAndUndoTogether() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let jpeg = fixture.photos.appending(path: "Photo.jpg")
        let tiff = fixture.photos.appending(path: "Photo.tif")
        if let stem = ProcessInfo.processInfo.environment["SLUG_TEST_PROTECTED_PAIR_STEM"] {
            for file in [jpeg, tiff] {
                try FileManager.default.copyItem(at: URL(filePath: stem + "." + file.pathExtension), to: file)
            }
        } else {
            _ = try fixture.makeJPEG("Photo.jpg")
            _ = try fixture.makeJPEG("Photo.tif", type: .tiff)
            try Data([1]).write(to: tiff.appendingPathExtension("c2pa"))
        }
        let original = try #require(PhotoFile(url: tiff, kind: .raster))
        _ = try fixture.makeJPEG("Other.jpg")
        let common = fixture.photos.appending(path: "Photo.xmp")
        try Data([7]).write(to: common)
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        try #require(tab.captures.count == 3)
        await workspace.loadViewportReviewMarks(tab.captures, in: tab)
        let protected = try #require(tab.captures.first { $0.primary.url == tiff })
        let before = workspace.photoToolTip(for: protected, in: tab)
        #expect(before.files.map(\.name) == ["Photo.tif"])
        #expect(before.notes.first?.kind == .protection)
        #expect(before.notes.first?.destination == "Photo.tif.xmp")
        tab.selection = Set(tab.captures.map(\.id))
        tab.focus = tab.captures.first?.id
        try await #require(workspace.rate(5, surfaceMode: .grid)).value
        try await #require(workspace.setLabel(.red, surfaceMode: .grid)).value
        workspace.toggleReviewTag(surfaceMode: .grid)
        await workspace.metadataSaves.drainWrites()
        let saved = try #require(tab.byID[protected.id])
        let after = workspace.photoToolTip(for: saved, in: tab)
        #expect(after.files.map(\.name) == ["Photo.tif", "Photo.tif.xmp"])
        #expect(after.notes.first?.kind == .protection)
        #expect(after.notes.first?.destination == nil)
        #expect(after.total == saved.totalBytes.formatted(.byteCount(style: .file, spellsOutZero: false)))
        let reader = XMPStore()
        func check(_ tagged: Bool) async throws {
            let photos = try tab.captures.compactMap { try PhotoLibrary.currentCapture(containing: $0.primary.url) }
            let marks = try await reader.readReviewMarks(for: photos)
            #expect(marks.count == 3)
            #expect(marks.allSatisfy { $0?.rating == 5 && $0?.label == "Red" && ($0?.tagged == true) == tagged })
            #expect(original.isCurrent())
            #expect(try Data(contentsOf: common) == Data([7]))
            #expect(!FileManager.default.fileExists(atPath: jpeg.appendingPathExtension("xmp").path))
            #expect(try await reader.read(tiff.appendingPathExtension("xmp")).metadata.rating == 5)
        }
        try await check(true)
        workspace.runReviewHistory(.undo)
        try await #require(workspace.reviewUndoTask).value
        try await check(false)
        workspace.runReviewHistory(.redo)
        try await #require(workspace.reviewUndoTask).value
        try await check(true)
    }

    @Test(arguments: [false, true])
    func sameNameJPEGAndTIFFHaveIndependentRatingsAndUndo(existingXMP: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let jpeg = try fixture.makeJPEG("Photo.jpg")
        let tiff = try fixture.makeJPEG("Photo.tif", type: .tiff)
        let sidecar = fixture.photos.appending(path: "Photo.xmp")
        if existingXMP { _ = try await XMPStore().apply(.init(rating: .set(1)), to: sidecar, expected: .missing) }
        let originalXMP = try? Data(contentsOf: sidecar)
        let originalTIFF = try Data(contentsOf: tiff)
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        let first = try #require(tab.captures.first { $0.primary.url == jpeg })
        let second = try #require(tab.captures.first { $0.primary.url == tiff })
        #expect(first.sidecar == jpeg.appendingPathExtension("xmp"))
        #expect(second.sidecar == tiff.appendingPathExtension("xmp"))
        await workspace.loadViewportReviewMarks([first, second], in: tab)
        let originalRating = workspace.ratings[second.id]
        #expect(workspace.ratings[first.id] == 2 && originalRating != 1)
        tab.choose(first.id, extending: false, toggling: false)
        try await #require(workspace.rate(4)).value
        await tab.allRatingsTask?.value
        #expect(workspace.ratings[first.id] == 4 && workspace.ratings[second.id] == originalRating)
        #expect(try Data(contentsOf: tiff) == originalTIFF)
        #expect(tab.byID[second.id]?.metadataFilesAreCurrent() == true)
        let savedJPEG = try Data(contentsOf: jpeg)
        tab.choose(second.id, extending: false, toggling: false)
        try await #require(workspace.rate(5)).value
        await tab.allRatingsTask?.value
        #expect(workspace.ratings[first.id] == 4 && workspace.ratings[second.id] == 5)
        #expect(try await workspace.metadata.readEmbedded(tiff).rating == 5)
        #expect(try Data(contentsOf: jpeg) == savedJPEG)
        #expect(tab.byID[first.id]?.metadataFilesAreCurrent() == true)
        workspace.runReviewHistory(.undo)
        try await #require(workspace.reviewUndoTask).value
        await tab.allRatingsTask?.value
        #expect(try Data(contentsOf: tiff) == originalTIFF)
        #expect((try? Data(contentsOf: sidecar)) == originalXMP)
        await workspace.loadViewportReviewMarks(tab.captures, in: tab)
        #expect(workspace.ratings[first.id] == 4 && workspace.ratings[second.id] == originalRating)
    }

    @Test(arguments: [false, true])
    func tUsesTheSameJPEGDestinationAsOtherMarks(embed: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let url = try fixture.makeJPEG("A.jpg")
        let original = try Data(contentsOf: url)
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        workspace.preferences.embedInDevelopedImages = embed
        let capture = try #require(tab.captures.first)
        tab.choose(capture.id, extending: false, toggling: false)
        workspace.toggleReviewTag(surfaceMode: .grid)
        #expect(workspace.needsDeliveryMetadataWait(for: [capture]))
        await workspace.metadataSaves.drainWrites()
        if let flush = workspace.flushPendingSaves() { #expect(await flush.value) }
        let sidecar = try await workspace.metadata.read(capture.sidecar)
        #expect(sidecar.metadata.iptc[.photoMechanicTag] == (embed ? nil : .text("True")))
        let jpeg = try #require(PhotoFile(url: url, kind: .raster))
        let embedded = try await workspace.metadata.readJPEG(jpeg)
        #expect(embedded.metadata.iptc[.photoMechanicTag] == (embed ? .text("True") : nil))
        if !embed { #expect(try Data(contentsOf: url) == original) }
    }

    @Test func pendingToggleReadsAnExistingJPEGTagBeforeRating() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let url = try fixture.makeJPEG("Marked.jpg")
        _ = try fixture.makeJPEG("Next.jpg")
        let store = XMPStore()
        let source = try #require(PhotoFile(url: url, kind: .raster))
        let original = try await store.readJPEG(source)
        let tag = XMPPatch(iptc: [.photoMechanicTag: .set(.text("True"))])
        _ = try await store.embedJPEG(tag, in: source, expected: original.version)
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        workspace.preferences.metadataWriteMode = .sidecarAndJPEG
        workspace.preferences.autoAdvance = false
        let first = try #require(tab.captures.first(where: { $0.primary.url == url }))
        tab.choose(first.id, extending: false, toggling: false)
        workspace.reviewCommandAction(.toggleTag, surfaceMode: .grid).perform()
        workspace.reviewCommandAction(.rate4, surfaceMode: .grid).perform()
        workspace.moveFocus(by: 1, surfaceMode: .grid)
        await workspace.metadataSaves.drainWrites()
        let sidecar = try await store.read(first.sidecar)
        let jpeg = try #require(PhotoFile(url: url, kind: .raster))
        let embedded = try await store.readJPEG(jpeg)
        #expect(!sidecar.version.exists)
        #expect(embedded.metadata.iptc[.photoMechanicTag] == .text("False"))
        #expect(embedded.metadata.rating == 4)
        #expect(tab.focused?.filename == "Next.jpg")
    }

    @Test(arguments: [false, true], ["jpg", "JFIF"])
    func defaultRatingEmbedsInJPEGAndPreservesRAW(paired: Bool, fileExtension: String) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let jpeg = try fixture.makeJPEG("A.\(fileExtension)")
        let raw = paired ? try fixture.makeRAW("A.ARW") : nil
        let rawBytes = try raw.map { try Data(contentsOf: $0) }
        try await fixture.writeSidecar(XMPPatch(caption: .set("Sidecar caption")), for: jpeg)

        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        let capture = try #require(tab.captures.first)
        #expect(capture.isPair == paired)
        tab.choose(capture.id, extending: false, toggling: false)
        workspace.rate(4)
        let write = try #require(workspace.metadataSaves.write(for: capture.id))
        await write.value
        if let flush = workspace.flushPendingSaves() { #expect(await flush.value) }

        let sidecar = try await workspace.metadata.read(capture.sidecar)
        #expect(sidecar.metadata.rating == 4 && sidecar.metadata.caption == "Sidecar caption")
        let image = try #require(PhotoFile(url: jpeg, kind: .raster))
        let embedded = try await workspace.metadata.readJPEG(image)
        #expect(embedded.metadata.rating == 4 && embedded.metadata.caption == "Embedded caption")
        if let raw {
            #expect(try Data(contentsOf: raw) == rawBytes)
        }
    }

    @Test func unsupportedJPEGRequiresExplicitSidecarOnlyEdits() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let url = try fixture.makeJPEG("Multi-picture JPEG.jpg")
        let original = try Data(contentsOf: url)
        var multiPicture = Data(original.prefix(2))
        multiPicture.append(contentsOf: [0xFF, 0xE2, 0x00, 0x06, 0x4D, 0x50, 0x46, 0x00])
        multiPicture.append(contentsOf: original.dropFirst(2))
        try multiPicture.write(to: url)
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        let capture = try #require(tab.captures.first)
        tab.choose(capture.id, extending: false, toggling: false)
        for rating in [3, 4] {
            try await #require(workspace.rate(rating)).value
        }
        let sidecar = try await workspace.metadata.read(capture.sidecar)
        #expect(sidecar.metadata.rating == nil)
        #expect(try Data(contentsOf: url) == multiPicture)
        await workspace.jobLog.flush()
        let rows = await workspace.jobLog.snapshot(matching: .init(workflow: .saveMetadata)).entries
        #expect(rows.contains { $0.severity == .error && $0.message.contains("Multi-Picture Format (MPF) index") })
        #expect(!rows.contains { $0.step == "Saved in XMP" })
        workspace.preferences.metadataWriteMode = .sidecar
        try await #require(workspace.rate(4)).value
        #expect(try await workspace.metadata.read(capture.sidecar).metadata.rating == 4)
        #expect(try Data(contentsOf: url) == multiPicture)
    }

    enum JPEGSidecarRefusal: CaseIterable {
        case truncatedSegment, duplicateXMP, unreadableXMP, namedXMPSubject, unindexedTrailer

        var message: String {
            switch self {
            case .truncatedSegment: "truncated or invalid image data"
            case .duplicateXMP: "multiple standard XMP packets"
            case .unreadableXMP: "embedded standard XMP packet is unreadable"
            case .namedXMPSubject: "identifies the image with a named RDF subject"
            case .unindexedTrailer: "unindexed data after the primary image"
            }
        }

        func replacing(_ baseline: Data) throws -> Data {
            let identifier = Data("http://ns.adobe.com/xap/1.0/\0".utf8)
            switch self {
            case .truncatedSegment:
                return baseline.prefix(2) + Data([0xff, 0xe1, 0xff, 0xff]) + baseline.dropFirst(2)
            case .duplicateXMP:
                let signature = try #require(baseline.range(of: identifier))
                let lengthOffset = signature.lowerBound - 2
                let length = Int(baseline[lengthOffset]) << 8 | Int(baseline[lengthOffset + 1])
                return baseline.prefix(2) + baseline[(lengthOffset - 2)..<(lengthOffset + length)] + baseline.dropFirst(2)
            case .unreadableXMP, .namedXMPSubject:
                let signature = try #require(baseline.range(of: identifier))
                let lengthOffset = signature.lowerBound - 2
                let length = Int(baseline[lengthOffset]) << 8 | Int(baseline[lengthOffset + 1])
                let xml = self == .unreadableXMP ? "<invalid-xmp />" : """
                    <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
                      <rdf:Description rdf:about="uuid:8a412e0d-8812-4f58-b232-23048d4cd4b1"/>
                    </rdf:RDF>
                    """
                let payload = identifier + Data(xml.utf8)
                let payloadLength = payload.count + 2
                var changed = baseline
                changed.replaceSubrange(lengthOffset..<(lengthOffset + length),
                                        with: Data([UInt8(payloadLength >> 8), UInt8(payloadLength & 0xff)]) + payload)
                return changed
            case .unindexedTrailer:
                return baseline + Data("Unindexed camera bytes".utf8)
            }
        }
    }

    @Test(arguments: JPEGSidecarRefusal.allCases)
    func jpegLayoutRefusalRejectsTheWholeBatchBeforeWriting(_ refusal: JPEGSidecarRefusal) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let refusedURL = try fixture.makeJPEG("A layout.jpg")
        let healthyURL = try fixture.makeJPEG("B healthy.jpg")
        let healthyBefore = try Data(contentsOf: healthyURL)
        let original = try refusal.replacing(Data(contentsOf: refusedURL))
        try original.write(to: refusedURL)
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        workspace.selectAll()
        try await #require(workspace.rate(4)).value

        #expect(try Data(contentsOf: refusedURL) == original)
        #expect(!FileManager.default.fileExists(atPath: fixture.sidecar(for: refusedURL).path))
        #expect(!FileManager.default.fileExists(atPath: fixture.sidecar(for: healthyURL).path))
        #expect(try Data(contentsOf: healthyURL) == healthyBefore)
        await workspace.jobLog.flush()
        let rows = await workspace.jobLog.snapshot(matching: .init(workflow: .saveMetadata)).entries
        #expect(rows.contains { $0.severity == .error && $0.message.contains(refusal.message) })
    }

    @Test func strictJPEGEditsPersistWithoutAnXMPAndKeepUnrelatedSidecarFields() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let first = try fixture.makeJPEG("A.jpg")
        let second = try fixture.makeJPEG("B.jpg")
        try await fixture.writeSidecar(XMPPatch(caption: .set("Preserved caption")), for: second)
        let originalSidecar = try Data(contentsOf: fixture.sidecar(for: second))
        let (workspace, tab) = try await fixture.open(metadataWriteMode: .jpeg)
        defer { workspace.close(tab) }
        workspace.selectAll()
        try await #require(workspace.rate(4)).value

        #expect(!FileManager.default.fileExists(atPath: fixture.sidecar(for: first).path))
        #expect(try Data(contentsOf: fixture.sidecar(for: second)) == originalSidecar)
        #expect(tab.captures.allSatisfy { workspace.ratings[$0.id] == 4 })
        for capture in tab.captures {
            #expect(try await workspace.metadata.readReviewMetadata(for: capture).values.rating == 4)
            #expect(try await workspace.metadata.readJPEG(capture.primary).metadata.rating == 4)
        }
        let secondCapture = try #require(tab.captures.last)
        #expect(try await workspace.metadata.readReviewMetadata(for: secondCapture).values.caption == "Preserved caption")
        #expect(workspace.metadataSaves.pendingEmbeddings.isEmpty)
    }

    @Test func emptyJPEGEditVerifiesMetadataWithoutWritingAnImageSidecarOrReceipt() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let jpeg = try fixture.makeJPEG("A.jpg")
        let original = try Data(contentsOf: jpeg)
        let (workspace, tab) = try await fixture.open(metadataWriteMode: .jpeg)
        defer { workspace.close(tab) }
        let capture = try #require(tab.captures.first)
        let plan = try await workspace.metadata.planCaptureWrite(XMPPatch(), to: capture, policy: .jpeg)
        #expect(plan.mode == .verifyImageOnly)
        let writer = CaptureMetadataWriter(store: workspace.metadata, images: workspace.embeddingMetadataWriter, folder: tab.lease.url)
        let (result, pending) = try await writer.commit(plan, for: capture, jobID: UUID())
        #expect(try await workspace.metadata.readReviewMetadata(for: capture).values.caption == "Embedded caption")
        #expect(result.imageOnlyCapture == capture)
        #expect(!result.imageFilesChanged)
        #expect(pending == nil)
        #expect(capture.primary.isCurrent())
        #expect(try Data(contentsOf: jpeg) == original)
        #expect(!FileManager.default.fileExists(atPath: capture.sidecar.path))
        #expect(workspace.metadataSaves.pendingEmbeddings.isEmpty)
    }

    @Test(arguments: [false, true])
    func jpegOnlyBatchMarkExplainsSidecarPriorityAndSavesOnlyDevelopedFiles(paired: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let first = try fixture.makeJPEG("A.jpg")
        let second = try fixture.makeJPEG("B.jpg")
        let raw = paired ? try fixture.makeRAW("B.ARW") : nil
        try await fixture.writeSidecar(XMPPatch(rating: .set(3)), for: second)
        let untouched = [fixture.sidecar(for: second)] + [raw].compactMap { $0 }
        let before = try untouched.map { try Data(contentsOf: $0) }
        let (workspace, tab) = try await fixture.open(metadataWriteMode: .jpeg)
        defer { workspace.close(tab) }
        let warning = try #require(workspace.preferences.metadataWarning)
        #expect(warning.message.contains(MetadataReadOrder.Source.sidecar.title))
        #expect(warning.message.contains(MetadataReadOrder.Source.developedImage.title))
        #expect(warning.suggestedOrder?.sources.first == .developedImage)
        workspace.selectAll()
        try await #require(workspace.rate(4)).value
        for image in [first, second] {
            #expect(try await workspace.metadata.readEmbedded(image).rating == 4)
        }
        #expect(try untouched.map { try Data(contentsOf: $0) } == before)
        #expect(!FileManager.default.fileExists(atPath: fixture.sidecar(for: first).path))
        let capture = try #require(tab.captures.first { $0.raster?.url == second })
        #expect(try await workspace.metadata.readReviewMetadata(for: capture).values.rating == 3)
        await workspace.jobLog.flush()
        let rows = await workspace.jobLog.snapshot(matching: .init(workflow: .saveMetadata)).entries
        #expect(!rows.contains { $0.severity == .error })
    }

    @Test func strictTransferTemplateEmbedsOnIngestAndKeepsAnExistingSidecarByteForByte() async throws {
        try await checkStrictTransferTemplate(backup: nil)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_BACKUP_VOLUME"] != nil))
    func strictTransferTemplateEmbedsAndVerifiesOnBothIngestDestinations() async throws {
        let volume = try #require(ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_BACKUP_VOLUME"])
        let backup = URL(filePath: volume, directoryHint: .isDirectory)
            .appending(path: "FrameReviewStrictIngest-\(UUID())", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: backup) }
        try await checkStrictTransferTemplate(backup: backup)
    }

    private func checkStrictTransferTemplate(backup: URL?) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let first = try fixture.makeJPEG("A.jpg")
        let second = try fixture.makeJPEG("B.jpg")
        try await fixture.writeSidecar(XMPPatch(credit: .set("Original credit")), for: second)
        let secondSidecar = fixture.sidecar(for: second)
        let preserved = try [first, second, secondSidecar].map { try Data(contentsOf: $0) }
        let (workspace, sourceTab) = try await fixture.open(metadataWriteMode: .jpeg)
        defer { workspace.tabs.forEach(workspace.close) }
        let destination = fixture.root.appending(path: "Ingested", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let template = try CaptionTemplate(importing: XMPPatch(caption: .set("Assignment caption")))
        workspace.beginIngest()
        let ingest = try #require(workspace.ingestDraft)
        ingest.primary = FolderLease(destination)
        ingest.backup = backup.map { FolderLease($0) }
        ingest.ingestOptions = IngestOptions(backupPath: backup?.path, metadata: template)
        workspace.addIngestFolders([FolderLease(fixture.photos)], to: ingest)
        for task in ingest.ingestScans.values { await task.value }
        try await #require(workspace.previewTransfer(ingest)).value
        let preview = try #require(ingest.ingestPreview)
        #expect(preview.items.count == (backup == nil ? 3 : 6))
        try await #require(workspace.commitTransfer(ingest)).value
        await workspace.transferTask?.value
        #expect(workspace.currentJob?.isComplete == true)
        workspace.activate(sourceTab)
        _ = workspace.templateLibrary.saveCurrentCaptionTemplate(template)
        workspace.selectAll()
        workspace.beginCopyPhotos()
        let copy = try #require(workspace.copyDraft)
        workspace.setCopyPhotoOptions(CopyPhotoOptions(destination: .sourceSubfolder, subfolderPattern: "Copied",
                                                       applyTemplate: true), for: copy)
        try await #require(workspace.previewTransfer(copy)).value
        let copyPreview = try #require(copy.copyPreview)
        try await #require(workspace.commitTransfer(copy)).value
        await workspace.transferTask?.value
        #expect(workspace.currentJob?.isComplete == true)
        for folder in [destination, backup, copyPreview.destination].compactMap({ $0 }) {
            for name in ["A.jpg", "B.jpg"] {
                let image = try #require(PhotoFile(url: folder.appending(path: name), kind: .raster))
                #expect(try await workspace.metadata.readJPEG(image).metadata.caption == "Assignment caption")
            }
            #expect(!FileManager.default.fileExists(atPath: folder.appending(path: "A.xmp").path))
            #expect(try Data(contentsOf: folder.appending(path: "B.xmp")) == preserved[2])
        }
        #expect(try [first, second, secondSidecar].map { try Data(contentsOf: $0) } == preserved)
    }

    @Test func batchTemplateExpandsImportedPhotoMechanicVariablesPerPhoto() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let first = try fixture.makeJPEG("A.jpg", captureTime: ("2025:03:04 06:28:17", "+05:45"))
        let second = try fixture.makeJPEG("B.jpg", caption: "Prior second", captureTime: ("2026:12:21 14:08:16", "-05:00"))
        let images = [first, second]
        let originals = try images.map { try Data(contentsOf: $0) }
        try await fixture.writeSidecar(XMPPatch(caption: .set("Prior first"), iptc: [
            .city: .set(.text("Sidecar city")), .event: .set(.text("Old event"))
        ]), for: first)
        let patch = XMPPatch(
            caption: .set("{evnt} in {city}. "), captionPlacement: .prefix,
            headline: .set("Filed {yr4}{mn0}{day0}"), copyright: .set("© {year4} Newsroom"),
            iptc: [.event: .set(.text("New event"))], templateVariableStyle: .photoMechanic
        )
        let template = try CaptionTemplate(importing: PhotoMechanicTemplate.decode(PhotoMechanicTemplate.encode(patch)))
        let (workspace, tab) = try await fixture.open(metadataWriteMode: .sidecar)
        defer { workspace.close(tab) }
        workspace.selectAll()
        let firstSidecar = fixture.sidecar(for: first)
        let originalSidecar = try Data(contentsOf: firstSidecar)

        var invalid = template
        invalid.caption = "{unsupportedVariable}"
        #expect(throws: CaptionTemplate.ValidationError.self) {
            try workspace.startBatchTemplate(invalid)
        }
        #expect(!workspace.saveCurrentCaptionTemplate(invalid))
        #expect(try Data(contentsOf: firstSidecar) == originalSidecar)
        #expect(!FileManager.default.fileExists(atPath: fixture.sidecar(for: second).path))

        let result = try await finishBatch(workspace.startBatchTemplate(template), in: workspace)

        let savedFirst = try await workspace.metadata.read(firstSidecar)
        let savedSecond = try await workspace.metadata.read(second.appendingPathExtension("xmp"))
        #expect(savedFirst.metadata.caption == "New event in Sidecar city. Prior first")
        #expect(savedSecond.metadata.caption == "New event in Embedded city. Prior second")
        #expect(savedFirst.metadata.headline == "Filed 20250304")
        #expect(savedSecond.metadata.headline == "Filed 20261221")
        #expect(savedFirst.metadata.copyright == "© 2025 Newsroom")
        #expect(savedSecond.metadata.copyright == "© 2026 Newsroom")
        #expect(workspace.templateLibrary.current == IngestMetadataPresets.freelance.template)
        #expect(workspace.saveCurrentCaptionTemplate(template))
        #expect(workspace.templateLibrary.current.xmpPatch == patch)
        #expect(result.outcomes.map(\.status) == [.saved, .saved])
        #expect(try images.map { try Data(contentsOf: $0) } == originals)
    }

    @Test func batchTemplateAppendsEmbeddedKeywordsAndHonorsAnExplicitSidecarClear() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let inherited = try fixture.makeJPEG("A.jpg")
        let cleared = try fixture.makeJPEG("B.jpg")
        try await fixture.writeSidecar(XMPPatch(keywords: .replace([])), for: cleared)
        let before = try [inherited, cleared].map { try Data(contentsOf: $0) }
        let (workspace, tab) = try await fixture.open(metadataWriteMode: .sidecar)
        defer { workspace.close(tab) }
        workspace.selectAll()
        let template = try CaptionTemplate(importing: XMPPatch(
            keywords: .append(["Assignment, Assignment", "Cambridge, MA"])
        ))
        #expect(workspace.saveCurrentCaptionTemplate(template))
        let result = try await finishBatch(workspace.startBatchTemplate(workspace.templateLibrary.current), in: workspace)

        let merged = try await workspace.metadata.read(inherited.appendingPathExtension("xmp"))
        let replaced = try await workspace.metadata.read(fixture.sidecar(for: cleared))
        #expect(merged.metadata.keywords == ["Embedded keyword", "Assignment", "Cambridge", "MA"])
        #expect(replaced.metadata.keywords == ["Assignment", "Cambridge", "MA"])
        #expect(result.outcomes.map(\.status) == [.saved, .saved])
        #expect(try [inherited, cleared].map { try Data(contentsOf: $0) } == before)
    }

    @Test func batchTemplateAppliesActiveContactAndRightsWithoutOverwritingPhotoLocation() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let image = try fixture.makeJPEG("A.jpg")
        let original = try Data(contentsOf: image)
        let sidecar = fixture.sidecar(for: image)
        try Data("""
        <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"
          xmlns:photoshop="http://ns.adobe.com/photoshop/1.0/"
          xmlns:core="http://iptc.org/std/Iptc4xmpCore/1.0/xmlns/"
          xmlns:rights="http://ns.adobe.com/xap/1.0/rights/" xmlns:vendor="urn:example:vendor">
          <rdf:Description rdf:about="" photoshop:City="Photo City" photoshop:State="Photo State"
            rights:Marked="True">
            <core:CreatorContactInfo core:CiAdrCity="Old City" core:CiAdrRegion="Old State"
              core:CiAdrPcode="99000" core:CiEmailWork="keep@example.test" vendor:OfficeHours="Weekdays"/>
            <rights:UsageTerms><rdf:Alt>
              <rdf:li xml:lang="x-default">Old terms</rdf:li>
              <rdf:li xml:lang="fr">Conditions conservées</rdf:li>
            </rdf:Alt></rights:UsageTerms>
            <rights:WebStatement rdf:resource="https://old.example.test/rights"/>
          </rdf:Description>
        </rdf:RDF>
        """.utf8).write(to: sidecar)

        let imported = try PhotoMechanicTemplate.decode(Data("""
        <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"
          xmlns:pm="http://ns.camerabits.com/photomechanic/1.0/" xmlns:photoshop="http://ns.adobe.com/photoshop/1.0/"
          xmlns:core="http://iptc.org/std/Iptc4xmpCore/1.0/xmlns/" xmlns:rights="http://ns.adobe.com/xap/1.0/rights/">
          <rdf:Description rdf:about="" photoshop:City="Inactive City" photoshop:State="Inactive State"
            rights:WebStatement="https://example.test/rights">
            <core:CreatorContactInfo core:CiAdrCity="Contact City" core:CiAdrRegion=""
              core:CiAdrPcode="02115" core:CiEmailWork="inactive@example.test"/>
            <rights:UsageTerms><rdf:Alt><rdf:li xml:lang="x-default">Editorial use by permission</rdf:li></rdf:Alt></rights:UsageTerms>
            <pm:FieldsToApply><rdf:Bag>
              <rdf:li>0x8004</rdf:li><rdf:li>0x8006</rdf:li><rdf:li>0x8007</rdf:li>
              <rdf:li>0x8008</rdf:li><rdf:li>0x800d</rdf:li>
            </rdf:Bag></pm:FieldsToApply>
          </rdf:Description>
        </rdf:RDF>
        """.utf8))
        let template = try CaptionTemplate(importing: imported)
        let (workspace, tab) = try await fixture.open(metadataWriteMode: .sidecar)
        defer { workspace.close(tab) }
        workspace.selectAll()
        let result = try await finishBatch(workspace.startBatchTemplate(template), in: workspace)

        let saved = try await workspace.metadata.read(sidecar)
        #expect(saved.metadata.iptc[.contactCity] == .text("Contact City"))
        #expect(saved.metadata.iptc[.contactStateOrProvince] == .text(""))
        #expect(saved.metadata.iptc[.contactPostalCode] == .text("02115"))
        #expect(saved.metadata.iptc[.rightsUsageTerms] == .text("Editorial use by permission"))
        #expect(saved.metadata.iptc[.copyrightURL] == .text("https://example.test/rights"))
        #expect(saved.metadata.iptc[.city] == .text("Photo City"))
        #expect(saved.metadata.iptc[.stateOrProvince] == .text("Photo State"))
        #expect(saved.metadata.iptc[.contactEmail] == .text("keep@example.test"))
        let document = try XMLDocument(contentsOf: sidecar, options: [.nodeLoadExternalEntitiesNever])
        #expect(try document.nodes(forXPath: "//*[local-name()='UsageTerms']//*[@xml:lang='fr']").first?.stringValue == "Conditions conservées")
        #expect(try document.nodes(forXPath: "//@*[local-name()='OfficeHours']").first?.stringValue == "Weekdays")
        #expect(try document.nodes(forXPath: "//@*[local-name()='Marked']").first?.stringValue == "True")
        #expect(template.xmpPatch == imported)
        #expect(result.outcomes.map(\.status) == [.saved])
        #expect(try Data(contentsOf: image) == original)
    }

    @Test func batchTemplateUsesCaptureTimeAndPreservesDatesOnFramesWithoutACaptureClock() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let dated = try fixture.makeJPEG("A.jpg", captureTime: ("2026:11:25 06:28:17", "-05:00"))
        let missing = try fixture.makeJPEG("B.jpg")
        let originalDate = IPTCValue.text("2019-05-12")
        try await fixture.writeSidecar(XMPPatch(iptc: [.dateCreated: .set(originalDate)]), for: missing)
        let missingSidecar = fixture.sidecar(for: missing)
        let preservedFiles = [dated, missing, missingSidecar]
        let originals = try preservedFiles.map { try Data(contentsOf: $0) }
        let (workspace, tab) = try await fixture.open(metadataWriteMode: .sidecar)
        defer { workspace.close(tab) }
        workspace.selectAll()
        var template = CaptionTemplate()
        template.setIPTCAction(.captureTime, for: .dateCreated)

        let result = try await finishBatch(workspace.startBatchTemplate(template), in: workspace)
        #expect(workspace.metadataPending.isEmpty)
        #expect(template.xmpPatch.dateCreatedSource == .captureTime)
        let saved = try await workspace.metadata.read(dated.appendingPathExtension("xmp"))
        let preserved = try await workspace.metadata.read(missingSidecar)
        #expect(saved.metadata.iptc[.dateCreated] == .text("2026-11-25T06:28:17-05:00"))
        #expect(preserved.metadata.iptc[.dateCreated] == originalDate)
        #expect(try preservedFiles.map { try Data(contentsOf: $0) } == originals)
        #expect(result.outcomes.map(\.status) == [.saved, .unchanged])
    }

    @Test func batchFixedDateRejectsAnInvalidDayAndPreservesEachPhotoClock() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let first = try fixture.makeJPEG("A.jpg", captureTime: ("2026:11:25 06:28:17", "-05:00"))
        let second = try fixture.makeJPEG("B.jpg", captureTime: ("2025:06:22 20:41:04", "-04:00"))
        let editorial = IPTCValue.text("2019-05-12T14:06:09.004+05:45")
        try await fixture.writeSidecar(XMPPatch(iptc: [.dateCreated: .set(editorial)]), for: first)
        let firstSidecar = fixture.sidecar(for: first)
        let originalSidecar = try Data(contentsOf: firstSidecar)
        let images = [first, second]
        let originalImages = try images.map { try Data(contentsOf: $0) }
        let (workspace, tab) = try await fixture.open(metadataWriteMode: .sidecar)
        defer { workspace.close(tab) }
        workspace.selectAll()
        var template = CaptionTemplate()
        template.setIPTCAction(.fixedDay, for: .dateCreated)
        template.editIPTC(.dateCreated, value: .text("2030-02-30"))
        template.editIPTC(.city, value: .text("Cambridge"))

        #expect(throws: CaptionTemplate.ValidationError.invalidFixedDay) {
            try workspace.startBatchTemplate(template)
        }
        #expect(!workspace.saveCurrentCaptionTemplate(template))
        #expect(workspace.metadataPending.isEmpty)
        #expect(workspace.templateLibrary.current == IngestMetadataPresets.freelance.template)
        #expect(try Data(contentsOf: firstSidecar) == originalSidecar)
        #expect(!FileManager.default.fileExists(atPath: fixture.sidecar(for: second).path))

        template.editIPTC(.dateCreated, value: .text("2032-02-29"))
        let result = try await finishBatch(workspace.startBatchTemplate(template), in: workspace)
        let savedFirst = try await workspace.metadata.read(firstSidecar)
        let savedSecond = try await workspace.metadata.read(second.appendingPathExtension("xmp"))
        #expect(savedFirst.metadata.iptc[.dateCreated] == .text("2032-02-29T14:06:09.004+05:45"))
        #expect(savedSecond.metadata.iptc[.dateCreated] == .text("2032-02-29T20:41:04-04:00"))
        #expect(savedSecond.metadata.iptc[.city] == .text("Cambridge"))
        #expect(template.xmpPatch.dateCreatedSource == .fixedDay("2032-02-29"))
        #expect(result.outcomes.map(\.status) == [.saved, .saved])
        #expect(try images.map { try Data(contentsOf: $0) } == originalImages)
    }

    @Test(arguments: [IPTCTemplateAction.captureTime, .fixedDay])
    func copyPhotosAndIngestApplyTemplateDatesAndKeywordsToDestinationSidecarsOnly(
        dateAction: IPTCTemplateAction
    ) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let dated = try fixture.makeJPEG("A.jpg", captureTime: ("2026:11:25 06:28:17", "-05:00"))
        let missing = try fixture.makeJPEG("B.jpg")
        let oldDate = IPTCValue.text("2019-05-12T14:06:09.004+05:45")
        try await fixture.writeSidecar(XMPPatch(iptc: [.dateCreated: .set(oldDate)]), for: missing)
        let sources = [dated, missing, fixture.sidecar(for: missing)]
        let original = try sources.map { try Data(contentsOf: $0) }
        let (workspace, sourceTab) = try await fixture.open(metadataWriteMode: .sidecar)
        defer { workspace.tabs.forEach(workspace.close) }
        var template = CaptionTemplate()
        template.setIPTCAction(dateAction, for: .dateCreated)
        if dateAction == .fixedDay { template.editIPTC(.dateCreated, value: .text("2032-02-29")) }

        template.editTemplateText("Cambridge, MA", for: .keywords)
        let ingestFolder = fixture.root.appending(path: "Ingested", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: ingestFolder, withIntermediateDirectories: false)
        workspace.beginIngest()
        let ingest = try #require(workspace.ingestDraft)
        ingest.primary = FolderLease(ingestFolder)
        ingest.ingestOptions = IngestOptions(metadata: template)
        workspace.addIngestFolders([FolderLease(fixture.photos)], to: ingest)
        for task in ingest.ingestScans.values { await task.value }
        if dateAction == .fixedDay {
            var invalid = template
            invalid.editIPTC(.dateCreated, value: .text("2031-02-29"))
            ingest.ingestOptions.metadata = invalid
            #expect(!ingest.qualifies)
            #expect(workspace.previewTransfer(ingest) == nil)
            #expect(workspace.startIngest(ingest) == nil)
            #expect(ingest.ingestStartFeedback?.field == .metadata)
            #expect(ingest.ingestStartFeedback?.message == "Enter a valid Fixed Date in YYYY-MM-DD format.")
            ingest.ingestOptions.metadata = template
            #expect(ingest.qualifies)
        }
        let ingestPlanning = try #require(workspace.previewTransfer(ingest))
        await ingestPlanning.value
        let readyIngest = try #require(ingest.ingestPreview)
        #expect(readyIngest.items.count == 4)
        let ingestCommit = try #require(workspace.commitTransfer(ingest))
        await ingestCommit.value
        await workspace.transferTask?.value
        #expect(workspace.currentJob?.isComplete == true)

        workspace.activate(sourceTab)
        _ = workspace.templateLibrary.saveCurrentCaptionTemplate(template)
        workspace.selectAll()
        workspace.beginCopyPhotos()
        let copy = try #require(workspace.copyDraft)
        workspace.setCopyPhotoOptions(CopyPhotoOptions(
            destination: .sourceSubfolder, subfolderPattern: "Copied", applyTemplate: true
        ), for: copy)
        let copyPlanning = try #require(workspace.previewTransfer(copy))
        await copyPlanning.value
        let readyCopy = try #require(copy.copyPreview)
        #expect(readyCopy.items.count == 4)
        let copyCommit = try #require(workspace.commitTransfer(copy))
        await copyCommit.value
        await workspace.transferTask?.value
        #expect(workspace.currentJob?.isComplete == true)

        for folder in [ingestFolder, readyCopy.destination] {
            let first = try await workspace.metadata.read(folder.appending(path: "A.jpg.xmp"))
            let second = try await workspace.metadata.read(folder.appending(path: "B.xmp"))
            let expectedFirst = dateAction == .fixedDay ? "2032-02-29T06:28:17-05:00" : "2026-11-25T06:28:17-05:00"
            let expectedSecond = dateAction == .fixedDay ? IPTCValue.text("2032-02-29T14:06:09.004+05:45") : oldDate
            #expect(first.metadata.iptc[.dateCreated] == .text(expectedFirst))
            #expect(second.metadata.iptc[.dateCreated] == expectedSecond)
            #expect(first.metadata.keywords == ["Embedded keyword", "Cambridge", "MA"])
            #expect(second.metadata.keywords == first.metadata.keywords)
            #expect(try Data(contentsOf: folder.appending(path: "A.jpg")) == original[0])
            #expect(try Data(contentsOf: folder.appending(path: "B.jpg")) == original[1])
        }
        #expect(try sources.map { try Data(contentsOf: $0) } == original)
        #expect(!FileManager.default.fileExists(atPath: fixture.sidecar(for: dated).path))
    }

    @Test func batchTodayUsesOneDayAndKeepsTheTemplateDynamic() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let first = try fixture.makeJPEG("A.jpg", captureTime: ("2026:11:25 06:28:17", "-05:00"))
        let second = try fixture.makeJPEG("B.jpg", captureTime: ("2025:06:22 20:41:04", "-04:00"))
        let editorial = IPTCValue.text("2019-05-12T14:06:09.004+05:45")
        try await fixture.writeSidecar(XMPPatch(iptc: [.dateCreated: .set(editorial)]), for: first)
        let originals = try [first, second].map { try Data(contentsOf: $0) }
        let (workspace, tab) = try await fixture.open(metadataWriteMode: .sidecar)
        defer { workspace.close(tab) }
        workspace.selectAll()
        var template = CaptionTemplate()
        template.setIPTCAction(.today, for: .dateCreated)
        let timeZone = TimeZone.current
        let beforeApply = template.xmpPatch.resolvingToday(in: timeZone)
        let execution = try workspace.startBatchTemplate(template)
        let afterApply = template.xmpPatch.resolvingToday(in: timeZone)
        let result = try await finishBatch(execution, in: workspace)

        let savedFirst = try await workspace.metadata.read(fixture.sidecar(for: first))
        let savedSecond = try await workspace.metadata.read(second.appendingPathExtension("xmp"))
        #expect([beforeApply, afterApply].contains { accepted in
            guard case .fixedDay(let day) = accepted.dateCreatedSource else { return false }
            return savedFirst.metadata.iptc[.dateCreated] == .text(day + "T14:06:09.004+05:45")
                && savedSecond.metadata.iptc[.dateCreated] == .text(day + "T20:41:04-04:00")
        })
        #expect(workspace.saveCurrentCaptionTemplate(template))
        #expect(workspace.templateLibrary.current.xmpPatch.dateCreatedSource == .today)
        #expect(result.outcomes.map(\.status) == [.saved, .saved])
        #expect(try [first, second].map { try Data(contentsOf: $0) } == originals)
    }

    private func finishBatch(_ execution: BatchTemplateExecution, in workspace: Workspace) async throws -> BatchTemplateResult {
        await execution.waitForCompletion()
        return try #require(execution.result)
    }

    @Test func viewportReadsMoreThanOneBatchAndUsesPortableMarks() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        for index in 1...17 {
            let image = try fixture.makeJPEG(String(format: "%02d.jpg", index))
            if index == 17 { try await fixture.writeSidecar(XMPPatch(rating: .set(5), label: .clear), for: image) }
        }
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        let last = try #require(tab.captures.last)
        await workspace.loadViewportReviewMarks(tab.captures, in: tab)

        #expect(tab.captures.count == 17)
        #expect(tab.captures.dropLast().allSatisfy { workspace.ratings[$0.id] == 2 && workspace.reviewLabels[$0.id]?.portable == "Blue" })
        #expect(workspace.ratings[last.id] == 5)
        #expect(workspace.reviewLabels[last.id]?.portable == "")
        #expect(tab.captures.allSatisfy { workspace.ratingVersions[$0.id] != nil })

        let canceled = Task { try await workspace.ratingReader.readReviewMarks(for: tab.captures) }
        canceled.cancel()
        do {
            _ = try await canceled.value
            Issue.record("Canceled review-mark reads should exit before processing the batch.")
        } catch is CancellationError {
        }
    }

    @Test func focusedMetadataDoesNotShowOlderEmbeddedStarsOverAFractionalSidecarRating() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let image = try fixture.makeJPEG("A.jpg")
        try Data("""
            <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
              <rdf:Description rdf:about="" xmlns:xmp="http://ns.adobe.com/xap/1.0/" xmp:Rating="2.75"/>
            </rdf:RDF>
            """.utf8).write(to: fixture.sidecar(for: image))

        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        let capture = try #require(tab.captures.first)
        tab.choose(capture.id, extending: false, toggling: false)
        workspace.loadFocusedMetadata()
        await workspace.focusedMetadataTask?.value

        let draft = try #require(workspace.drafts[capture.id])
        #expect(draft.snapshot.metadata.hasExplicitRating)
        #expect(draft.value.rating == nil)
        #expect(draft.value.caption == "Embedded caption")
        #expect(workspace.ratings[capture.id] == 0)
        #expect(workspace.metadataErrors[capture.id] == nil)
    }

    @Test func focusedCollidingImagesKeepSeparateEmbeddedCaptionsAndRejectSidecarEditing() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let first = try fixture.makeJPEG("Frame.jpg", caption: "First image", rating: 2, label: "Blue")
        let second = try fixture.makeJPEG("Frame.jpeg", caption: "Second image", rating: 4, label: "Green")
        let nested = try fixture.makeRAW("Frame.jpg.arw")
        try await fixture.writeSidecar(XMPPatch(rating: .set(5), label: .set("Red"), caption: .set("Shared stem")), for: first)
        try await fixture.writeSidecar(XMPPatch(rating: .set(3), caption: .set("Nested stem")), for: nested)
        let sources = [first, second, nested, fixture.sidecar(for: first), fixture.sidecar(for: nested)]
        let before = try sources.map { try Data(contentsOf: $0) }
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }

        for (url, caption, rating, label) in [(first, "First image", 2, "Blue"), (second, "Second image", 4, "Green")] {
            let capture = try #require(tab.captures.first { $0.primary.url == url })
            workspace.select(capture.id)
            await workspace.focusedMetadataTask?.value
            let draft = try #require(workspace.drafts[capture.id])
            #expect(draft.value.caption == caption)
            #expect(draft.value.rating == rating)
            #expect(draft.value.label == label)
            #expect(!draft.snapshot.version.exists)
            #expect(!workspace.canWriteMetadata(for: capture, in: tab))
            #expect(!workspace.canHandoff)
            #expect(!workspace.canRename)
            #expect(workspace.embeddingRequest(in: .jpeg) == nil)
            workspace.updateMetadata(capture) { $0.caption = "Attempted edit" }
            #expect(workspace.drafts[capture.id]?.isDirty == false)
        }

        let raw = try #require(tab.captures.first { $0.primary.url == nested })
        workspace.select(raw.id)
        await workspace.focusedMetadataTask?.value
        // Frame.jpg.xmp remains reserved for Frame.jpg even when the two
        // JPEG extensions make their companion assignments ambiguous.
        #expect(raw.reviewSidecar == nil)
        let draft = try #require(workspace.drafts[raw.id])
        #expect(!draft.snapshot.version.exists)
        #expect(draft.value.caption == nil)
        #expect(draft.value.rating == nil)
        #expect(try sources.map { try Data(contentsOf: $0) } == before)
    }

    @Test func mixedSelectionEmbedsExplicitSavedFieldsAndKeepsReviewIdentity() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let standalone = try fixture.makeJPEG("A.jpg")
        let pairedJPEG = try fixture.makeJPEG("B.JPEG")
        let pairedRAW = try fixture.makeRAW("B.ARW")
        let otherRAW = try fixture.makeRAW("C.ARW")
        let noSidecar = try fixture.makeJPEG("D.jpg")
        try await fixture.writeSidecar(XMPPatch(label: .clear, keywords: .replace([]), iptc: [.city: .clear]), for: standalone)
        try await fixture.writeSidecar(
            XMPPatch(rating: .set(5), caption: .set("Paired editorial caption"),
                     iptc: [.altText: .set(.text("Close-up on stage"))]), for: pairedJPEG
        )
        try await fixture.writeSidecar(XMPPatch(label: .set("Red")), for: otherRAW)
        let untouchedFiles = [pairedRAW, otherRAW, noSidecar, fixture.sidecar(for: standalone),
                              fixture.sidecar(for: pairedJPEG), fixture.sidecar(for: otherRAW)]
        let untouchedBytes = try untouchedFiles.map { try Data(contentsOf: $0) }

        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        let original = tab.captures
        try #require(original.map(\.filename) == ["A.jpg", "B.ARW", "C.ARW", "D.jpg"])
        try #require(original[1].isPair)
        let gridRequest = reviewRequest(original[0], representation: .thumbnail, pixels: 384, pairedJPEG: true)
        let previewRequest = reviewRequest(original[1], representation: .fit, pixels: 2048, pairedJPEG: true)
        let gridPixels = try await workspace.media.image(for: gridRequest, priority: .visible).image
        let previewPixels = try await workspace.media.image(for: previewRequest, priority: .preview).image
        workspace.selectAll()
        tab.focus = original[1].id
        let request = try #require(workspace.embeddingRequest(in: .jpeg))
        #expect(request.captures.map(\.id) == [original[0].id, original[1].id, original[3].id])
        let write = try #require(workspace.embedMetadata(request))
        #expect(workspace.metadataEmbeddingProgress?.total == 3)
        let jobID = try #require(workspace.metadataEmbeddingProgress?.jobID)
        #expect(workspace.displayedJobStatus == nil)
        #expect(workspace.metadataEmbeddingProgress?.jobStatus.progressLabel == "0 of 3 files saved")
        #expect(!workspace.metadataPending.contains(original[2].id))
        await write.value

        #expect(workspace.metadataEmbeddingProgress == nil)
        #expect(workspace.metadataPending.isEmpty)
        #expect(workspace.displayedJobStatus == nil && workspace.notice == nil)
        await workspace.jobLog.flush()
        let log = await workspace.jobLog.snapshot(matching: .init(jobID: jobID, order: .oldestFirst))
        #expect(log.entries.map(\.step) == ["Started", "Done"])
        #expect(log.entries.last?.message.contains("2 JPEGs updated, 1 unchanged") == true)
        #expect(log.entries.allSatisfy { $0.workflow == .embedMetadata && $0.affectedPath == tab.lease.url.path })
        let refreshed = tab.captures
        try #require(refreshed.map(\.id) == original.map(\.id))
        #expect(refreshed[0].primary.revision != original[0].primary.revision)
        #expect(refreshed[1].raster?.revision != original[1].raster?.revision)
        #expect(refreshed[1].primary == original[1].primary)
        #expect(refreshed[2] == original[2])
        #expect(refreshed[3] == original[3])
        #expect(tab.focused == refreshed[1])
        #expect(tab.selection == Set(original.map(\.id)))
        let refreshedGrid = reviewRequest(refreshed[0], representation: .thumbnail, pixels: 384, pairedJPEG: true)
        let refreshedPreview = reviewRequest(refreshed[1], representation: .fit, pixels: 2048, pairedJPEG: true)
        #expect(workspace.media.peekCachedImage(for: refreshedGrid)?.image === gridPixels)
        #expect(workspace.media.peekCachedImage(for: refreshedPreview)?.image === previewPixels)

        let standaloneMetadata = try await workspace.metadata.readJPEG(refreshed[0].primary)
        #expect(standaloneMetadata.hasExplicitLabel)
        #expect(standaloneMetadata.metadata.label == nil)
        #expect(standaloneMetadata.hasExplicitKeywords)
        #expect(standaloneMetadata.metadata.keywords.isEmpty)
        #expect(standaloneMetadata.metadata.rating == 2)
        #expect(standaloneMetadata.metadata.caption == "Embedded caption")
        #expect(standaloneMetadata.metadata.iptc[.city] == .text(""))

        let pairedFile = try #require(refreshed[1].raster)
        let pairMetadata = try await workspace.metadata.readJPEG(pairedFile)
        #expect(pairMetadata.metadata.rating == 5)
        #expect(pairMetadata.metadata.caption == "Paired editorial caption")
        #expect(pairMetadata.metadata.label == "Blue")
        #expect(pairMetadata.metadata.keywords == ["Embedded keyword"])
        #expect(pairMetadata.metadata.iptc[.altText] == .text("Close-up on stage"))
        #expect(try untouchedFiles.map { try Data(contentsOf: $0) } == untouchedBytes)
        #expect(!FileManager.default.fileExists(atPath: fixture.sidecar(for: noSidecar).path))
        await workspace.focusedMetadataTask?.value
    }

    @Test(arguments: [false, true])
    func verifiedStandaloneJPEGExchangeKeepsItsArrangementSlot(reopenInFilename: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        _ = try fixture.makeJPEG("A.jpg")
        _ = try fixture.makeJPEG("B.jpg")
        let image = try fixture.makeJPEG("C.jpg")
        try await fixture.writeSidecar(XMPPatch(caption: .set("Saved arrangement caption")), for: image)

        let (initial, firstTab) = try await fixture.open()
        initial.makeArrangement(in: firstTab)
        let capture = try #require(firstTab.captures.first { $0.filename == "C.jpg" })
        #expect(initial.moveArrangement([capture.id], to: 0, in: firstTab))
        let order = ["C.jpg", "A.jpg", "B.jpg"]
        #expect(firstTab.visible.map(\.filename) == order)

        let workspace: Workspace
        let tab: ReviewTab
        if reopenInFilename {
            firstTab.sort = .filename
            initial.changeFilters()
            if let flush = initial.flushPendingSaves() { #expect(await flush.value) }
            initial.close(firstTab)
            (workspace, tab) = try await fixture.open(watchesFolder: true)
            #expect(tab.sort == .filename)
            #expect(tab.arrangement == nil)
        } else {
            (workspace, tab) = (initial, firstTab)
        }
        defer { workspace.close(tab) }

        workspace.select(capture.id)
        let request = try #require(workspace.embeddingRequest(in: .jpeg))
        let embedding = try #require(workspace.embedMetadata(request))
        await embedding.value
        while let scan = tab.scanTask { await scan.value }
        let published = try #require(tab.byID[capture.id])
        let originalIdentity = try #require(capture.primary.physicalIdentity)
        let publishedIdentity = try #require(published.primary.physicalIdentity)
        #expect(publishedIdentity != originalIdentity)
        #expect(try await workspace.metadata.readJPEG(published.primary).metadata.caption == "Saved arrangement caption")

        tab.sort = .arrangement
        workspace.changeFilters()
        while let arrangement = tab.arrangementTask { await arrangement.value }
        #expect(tab.visible.map(\.filename) == order)
        if let flush = workspace.flushPendingSaves() { #expect(await flush.value) }

        let (reopened, restored) = try await fixture.open(watchesFolder: true)
        defer { reopened.close(restored) }
        while let arrangement = restored.arrangementTask { await arrangement.value }
        #expect(restored.visible.map(\.filename) == order)
    }

    @Test func mixedEmbeddingStopsAfterMalformedIPTCAndLeavesHealthyPhotoUntouched() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let malformed = try fixture.makeJPEG("A malformed.jpg")
        let healthy = try fixture.makeJPEG("B healthy.jpg")
        let malformedSidecar = fixture.sidecar(for: malformed)
        let healthySidecar = fixture.sidecar(for: healthy)
        try Data("""
        <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
          <rdf:Description rdf:about="" xmlns:dc="http://purl.org/dc/elements/1.1/"
            xmlns:photoshop="http://ns.adobe.com/photoshop/1.0/" photoshop:Headline="Unpublishable headline">
            <dc:title><rdf:Seq><rdf:li>Title in the wrong container</rdf:li></rdf:Seq></dc:title>
          </rdf:Description>
        </rdf:RDF>
        """.utf8).write(to: malformedSidecar)
        try await fixture.writeSidecar(
            XMPPatch(headline: .set("Healthy sidecar headline"), iptc: [.objectTitle: .set(.text("Healthy title"))]),
            for: healthy
        )
        let preserved = [malformed, malformedSidecar, healthySidecar]
        let originalBytes = try preserved.map { try Data(contentsOf: $0) }
        let originalHealthy = try Data(contentsOf: healthy)

        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        workspace.selectAll()
        let request = try #require(workspace.embeddingRequest(in: .jpeg))
        try #require(request.captures.map(\.filename) == ["A malformed.jpg", "B healthy.jpg"])
        let embedding = try #require(workspace.embedMetadata(request))
        let jobID = try #require(workspace.metadataEmbeddingProgress?.jobID)
        await embedding.value

        let error = XMPStoreError.unsupportedProperty("dc:title").localizedDescription
        #expect(workspace.displayedJobStatus?.message == "A malformed.jpg. \(error)\n0 saved, 0 failed, 0 uncertain, 2 unattempted.")
        #expect(workspace.displayedJobStatus?.id == jobID && workspace.displayedJobStatus?.phase == .failed)
        #expect(workspace.displayedJobStatus?.progressLabel == "0 of 2 files saved" && workspace.notice == nil)
        await workspace.jobLog.flush()
        let log = await workspace.jobLog.snapshot(matching: .init(jobID: jobID, errorsOnly: true, order: .oldestFirst))
        #expect(log.entries.map(\.step) == ["Failed"])
        #expect(workspace.marksStore.hasFailedWrite(for: request.captures[0].id))
        #expect(!workspace.marksStore.hasFailedWrite(for: request.captures[1].id))
        let details = await workspace.jobLog.snapshot(matching: .init(jobID: jobID, order: .oldestFirst))
        #expect(details.entries.filter { $0.step.hasPrefix("Embed · ") }.map(\.step) == ["Embed · unattempted", "Embed · unattempted"])
        #expect(log.entries.first?.affectedPath == request.captures.first?.primary.url.path)
        #expect(log.entries.first?.message.contains(error) == true)
        #expect(workspace.metadataPending.isEmpty)
        #expect(workspace.metadataEmbeddingProgress == nil)
        #expect(try preserved.map { try Data(contentsOf: $0) } == originalBytes)
        #expect(try Data(contentsOf: healthy) == originalHealthy)
        let healthyCapture = try #require(tab.captures.first { $0.filename == healthy.lastPathComponent })
        tab.choose(healthyCapture.id, extending: false, toggling: false)
        let retry = try #require(workspace.embeddingRequest(in: .jpeg))
        try await #require(workspace.embedMetadata(retry)).value
        let saved = try await workspace.metadata.readEmbedded(healthy)
        #expect(saved.headline == "Healthy sidecar headline")
        #expect(saved.iptc[.objectTitle] == .text("Healthy title"))
    }

    @Test func aReplacedImageWithNoSavedFieldsIsNotCountedAsVerified() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let image = try fixture.makeJPEG("A.jpg")
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        workspace.selectAll()
        let request = try #require(workspace.embeddingRequest(in: .jpeg))
        let job = try #require(workspace.embedMetadata(request))
        let bytes = try Data(contentsOf: image)
        try bytes.write(to: image, options: .atomic)
        await job.value

        #expect(workspace.displayedJobStatus?.phase == .failed)
        #expect(workspace.displayedJobStatus?.progressLabel == "0 of 1 file saved")
        #expect(try Data(contentsOf: image) == bytes)
        #expect(workspace.notice == nil)
    }

    @Test func embeddingKeepsTheOriginalGroupThroughAFilterChangeAndCanUndoIt() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let first = try fixture.makeJPEG("A.jpg")
        let last = try fixture.makeJPEG("B.jpg")
        try await fixture.writeSidecar(XMPPatch(rating: .set(5)), for: first)
        try await fixture.writeSidecar(XMPPatch(rating: .set(5)), for: last)
        let original = try [first, last].map { try Data(contentsOf: $0) }
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        workspace.selectAll()
        let request = try #require(workspace.embeddingRequest(in: .jpeg))
        try #require(request.captures.count == 2)

        workspace.setFilenameQuery("A.jpg", in: tab)
        #expect(tab.selection == Set(tab.visible.map(\.id)))
        #expect(workspace.currentSelection.map(\.filename) == ["A.jpg"])
        try await #require(workspace.embedMetadata(request)).value
        for image in [first, last] { #expect(try await workspace.metadata.readEmbedded(image).rating == 5) }
        workspace.runReviewHistory(.undo)
        await workspace.reviewUndoTask?.value
        #expect(try [first, last].map { try Data(contentsOf: $0) } == original)
        await workspace.focusedMetadataTask?.value
    }

    @Test func undoAndRedoPromoteOnlyTheVerifiedJPEGRevision() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let jpeg = try fixture.makeJPEG("History.jpg")
        try await fixture.writeSidecar(XMPPatch(rating: .set(5)), for: jpeg)
        let originalBytes = try Data(contentsOf: jpeg)
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        let before = try #require(tab.captures.first)
        workspace.select(before.id)
        let preview = reviewRequest(before, representation: .fit, pixels: 2048, pairedJPEG: true)
        let pixels = try await workspace.media.image(for: preview, priority: .preview).image
        let request = try #require(workspace.embeddingRequest(in: .jpeg))
        try await #require(workspace.embedMetadata(request)).value
        let embeddedBytes = try Data(contentsOf: jpeg)
        try #require(embeddedBytes != originalBytes)
        var previous = try #require(tab.byID[before.id])
        for direction in [ReviewHistoryDirection.undo, .redo] {
            workspace.runReviewHistory(direction)
            try await #require(workspace.reviewUndoTask).value
            let current = try #require(tab.byID[before.id])
            #expect(previous.primary.revision != current.primary.revision)
            #expect(try Data(contentsOf: jpeg) == (direction == .undo ? originalBytes : embeddedBytes))
            let key = reviewRequest(current, representation: .fit, pixels: 2048, pairedJPEG: true)
            #expect(workspace.media.peekCachedImage(for: key)?.image === pixels)
            previous = current
        }
    }

    @Test(arguments: [(false, false), (true, true), (true, false)])
    func refreshDuringJPEGPublicationKeepsDecodedPixelsAndRefreshesOtherCaptures(
        replaceDuringPublication: Bool, recursive: Bool
    ) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let original = try fixture.makeJPEG("A.jpg")
        let jpeg: URL
        if recursive {
            let nested = fixture.photos.appending(path: "Nested", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: false)
            jpeg = nested.appending(path: "A.jpg")
            try FileManager.default.moveItem(at: original, to: jpeg)
        } else {
            jpeg = original
        }
        let replacement = try fixture.makeJPEG("outside.jpg", width: 19)
        let replacementBytes = try Data(contentsOf: replacement)
        try FileManager.default.removeItem(at: replacement)
        try await fixture.writeSidecar(XMPPatch(rating: .set(5)), for: jpeg)

        let exchanged = OSAllocatedUnfairLock(initialState: false)
        let release = DispatchSemaphore(value: 0)
        let writer = XMPStore(beforePublish: {}, afterExchange: {
            exchanged.withLock { $0 = true }
            _ = release.wait(timeout: .now() + .seconds(10))
        })
        let (workspace, tab) = try await fixture.open(
            embeddingMetadataWriter: writer,
            recursive: recursive,
            watchesFolder: !replaceDuringPublication
        )
        defer { workspace.close(tab) }
        let before = try #require(tab.captures.first)
        if !recursive {
            workspace.makeArrangement(in: tab)
            #expect(tab.sort == .arrangement)
        }
        let grid = reviewRequest(before, representation: .thumbnail, pixels: 384, pairedJPEG: true)
        let preview = reviewRequest(before, representation: .fit, pixels: 2048, pairedJPEG: true)
        let gridPixels = try await workspace.media.image(for: grid, priority: .visible).image
        let previewPixels = try await workspace.media.image(for: preview, priority: .preview).image

        workspace.select(before.id)
        let request = try #require(workspace.embeddingRequest(in: .jpeg))
        let task = try #require(workspace.embedMetadata(request))
        defer { release.signal() }
        let deadline = ContinuousClock.now + .seconds(5)
        while !exchanged.withLock({ $0 }), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(exchanged.withLock { $0 })
        let published = try #require(PhotoFile(url: jpeg, kind: .raster))
        try #require(published.revision != before.primary.revision)

        _ = try fixture.makeJPEG("B.jpg")
        if replaceDuringPublication {
            workspace.scheduleRefresh(tab)
            await tab.debounce?.value
            await tab.scanTask?.value
        } else {
            let refreshDeadline = ContinuousClock.now + .seconds(5)
            while !tab.captures.contains(where: { $0.filename == "B.jpg" }), ContinuousClock.now < refreshDeadline {
                try await Task.sleep(for: .milliseconds(10))
            }
        }

        #expect(workspace.metadataEmbeddingProgress?.verified == 0)
        #expect(Set(tab.captures.map(\.filename)) == ["A.jpg", "B.jpg"])
        while let arrangement = tab.arrangementTask { await arrangement.value }
        if !recursive { #expect(tab.visible.map(\.filename) == ["A.jpg", "B.jpg"]) }
        let during = try #require(tab.byID[before.id])
        #expect(during.primary == before.primary)
        let duringGrid = reviewRequest(during, representation: .thumbnail, pixels: 384, pairedJPEG: true)
        let duringPreview = reviewRequest(during, representation: .fit, pixels: 2048, pairedJPEG: true)
        #expect(workspace.media.peekCachedImage(for: duringGrid)?.image === gridPixels)
        #expect(workspace.media.peekCachedImage(for: duringPreview)?.image === previewPixels)

        if !replaceDuringPublication {
            release.signal()
            await task.value
            while let arrangement = tab.arrangementTask { await arrangement.value }
            let completed = try #require(tab.byID[before.id])
            #expect(completed.primary == published)
            #expect(tab.visible.map(\.filename) == ["A.jpg", "B.jpg"])
            let completedPreview = reviewRequest(completed, representation: .fit, pixels: 2048, pairedJPEG: true)
            #expect(workspace.media.peekCachedImage(for: completedPreview)?.image === previewPixels)
            #expect(workspace.jobOutcomes.allSatisfy { $0.workflow != .embedMetadata || $0.phase != .done })
            let embeddingLog = await workspace.jobLog.snapshot(matching: .init(workflow: .embedMetadata))
            #expect(embeddingLog.entries.contains { $0.step == "Done" && $0.message == "1 JPEG updated, 0 unchanged, 0 couldn’t be updated." })
        }

        try replacementBytes.write(to: jpeg, options: .atomic)
        workspace.scan(tab)
        // A watcher scan can already be running. Wait for the scan queued behind it too.
        while let scan = tab.scanTask { await scan.value }
        while let arrangement = tab.arrangementTask { await arrangement.value }

        let outside = try #require(tab.byID[before.id])
        #expect(outside.primary.revision != published.revision)
        #expect(outside.primary.revision != before.primary.revision)
        if !recursive { #expect(tab.visible.map(\.filename) == ["B.jpg", "A.jpg"]) }
        let outsidePreview = reviewRequest(outside, representation: .fit, pixels: 2048, pairedJPEG: true)
        #expect(workspace.media.peekCachedImage(for: outsidePreview) == nil)
        let outsidePixels = try await workspace.media.image(for: outsidePreview, priority: .preview)
        #expect(outsidePixels.pixelWidth == 19)
        #expect(outsidePixels.pixelHeight == 8)

        if replaceDuringPublication {
            #expect(workspace.metadataEmbeddingProgress?.verified == 0)
            release.signal()
            await task.value
            #expect(workspace.displayedJobStatus?.message?.contains("0 saved, 0 failed, 1 uncertain, 0 unattempted.") == true)
            #expect(tab.byID[before.id]?.primary == outside.primary)
            #expect(try Data(contentsOf: jpeg) == replacementBytes)
        }
    }

    @Test(arguments: [0, 1, 3])
    func closingTheSourceTabContinuesEmbeddingAndOnlyFooterStopInterruptsIt(stopAt: Int) async throws {
        let stopFromFooter = stopAt > 0
        let fixture = try Fixture()
        defer { fixture.remove() }
        let originals = try ["A.jpg", "B.jpg", "C.jpg"].map { try fixture.makeJPEG($0) }
        for image in originals { try await fixture.writeSidecar(XMPPatch(rating: .set(5)), for: image) }
        let sidecars = originals.map(fixture.sidecar(for:))
        let originalImages = try originals.map { try Data(contentsOf: $0) }
        let originalSidecars = try sidecars.map { try Data(contentsOf: $0) }

        let entered = OSAllocatedUnfairLock(initialState: 0)
        let release = DispatchSemaphore(value: 0)
        let writer = XMPStore {
            entered.withLock { $0 += 1 }
            guard release.wait(timeout: .now() + .seconds(10)) == .success else {
                throw CocoaError(.userCancelled)
            }
        }
        let (workspace, tab) = try await fixture.open(embeddingMetadataWriter: writer)
        defer { workspace.close(tab) }
        let destination = fixture.root.appending(path: "Other", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        workspace.addTab(FolderLease(destination), activateTab: false)
        let other = try #require(workspace.tabs.last)
        try #require(other !== tab)
        defer { workspace.close(other) }
        await other.scanTask?.value

        workspace.selectAll()
        let request = try #require(workspace.embeddingRequest(in: .jpeg))
        let task = try #require(workspace.embedMetadata(request))
        defer {
            task.cancel()
            release.signal()
        }
        let id = try #require(workspace.metadataEmbeddingProgress?.jobID)
        try await waitForJobProgress(workspace, [id])
        let status = try #require(workspace.displayedJobStatus)
        #expect(status.canStop)
        func awaitPublish(_ count: Int) async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            while entered.withLock({ $0 }) < count, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            try #require(entered.withLock { $0 } == count)
        }
        try await awaitPublish(1)
        workspace.activate(other)
        if stopFromFooter {
            for count in 1..<stopAt {
                release.signal()
                try await awaitPublish(count + 1)
            }
            workspace.stopJob(status)
            let stopping = try #require(workspace.displayedJobStatuses.first { $0.id == status.id })
            #expect(stopping.phase == .stopping && !stopping.canStop)
            #expect(workspace.metadataEmbeddingProgress?.stopRequested == true)
        } else {
            release.signal()
            try await awaitPublish(2)
            #expect(workspace.metadataEmbeddingProgress?.verified == 1)
            workspace.close(tab)
            #expect(request.captures.allSatisfy { workspace.metadataSaves.write(for: $0.id) != nil })
            #expect(workspace.folderMutationBlock(for: [fixture.photos]) != nil)
            release.signal()
            try await awaitPublish(3)
        }
        release.signal()
        await task.value

        #expect(workspace.activeTab === other)
        #expect(workspace.metadataEmbeddingProgress == nil)
        #expect(request.captures.allSatisfy { workspace.metadataSaves.write(for: $0.id) == nil })
        #expect(workspace.metadataPending.isEmpty)
        #expect(!workspace.metadataSaves.hasWork)
        #expect(workspace.notice == nil)
        await workspace.jobLog.flush()
        let log = await workspace.jobLog.snapshot(matching: .init(jobID: status.id, order: .oldestFirst))
        if stopFromFooter {
            #expect(workspace.displayedJobStatus?.id == status.id && workspace.displayedJobStatus?.phase == .stopped)
            #expect(workspace.displayedJobStatus?.progressLabel == "\(stopAt) of 3 files saved")
            let expected = stopAt == 1 ? "1 JPEG updated, 0 unchanged, 0 couldn’t be updated. 2 not attempted."
                : "3 JPEGs updated, 0 unchanged, 0 couldn’t be updated."
            #expect(workspace.displayedJobStatus?.message == "Embedding stopped. " + expected)
            #expect(entered.withLock { $0 } == stopAt)
            #expect(log.entries.map(\.step) == ["Started", "Stop requested"] + Array(repeating: "Embed · done", count: stopAt)
                + Array(repeating: "Embed · unattempted", count: 3 - stopAt) + ["Stopped"])
            #expect(workspace.reviewUndoHistory.next(.undo) != nil)
        } else {
            #expect(log.entries.last?.step == "Done")
            #expect(entered.withLock { $0 } == 3)
        }
        let currentImages = try originals.map { try Data(contentsOf: $0) }
        for index in originals.indices {
            let changed = !stopFromFooter || index < stopAt
            #expect((currentImages[index] != originalImages[index]) == changed)
            if changed { #expect(try await workspace.metadata.readEmbedded(originals[index]).rating == 5) }
        }
        #expect(try sidecars.map { try Data(contentsOf: $0) } == originalSidecars)
        let saved = try await workspace.metadata.readEmbedded(originals[0])
        #expect(saved.rating == 5)
        let folderNames = try FileManager.default.contentsOfDirectory(atPath: fixture.photos.path)
        #expect(!folderNames.contains { $0.hasPrefix(".frame-review-xmp-") })
    }

    @Test func unsavedCaptionProtectsAnEarlierMenuTarget() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let image = try fixture.makeJPEG("A.jpg")
        let original = try Data(contentsOf: image)
        try await fixture.writeSidecar(XMPPatch(caption: .set("Verified sidecar caption")), for: image)
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        let capture = try #require(tab.captures.first)
        tab.choose(capture.id, extending: false, toggling: false)
        workspace.loadFocusedMetadata()
        await workspace.focusedMetadataTask?.value
        try #require(workspace.drafts[capture.id]?.value.caption == "Verified sidecar caption")
        let request = try #require(workspace.embeddingRequest(in: .jpeg))

        workspace.updateMetadata(capture) { $0.caption = "Unsaved caption" }
        #expect(workspace.embeddingRequest(in: .jpeg) == nil)
        #expect(workspace.embedMetadata(request) == nil)
        #expect(workspace.drafts[capture.id]?.isDirty == true)
        #expect(workspace.drafts[capture.id]?.value.caption == "Unsaved caption")
        #expect(try await workspace.metadata.read(capture.sidecar).metadata.caption == "Verified sidecar caption")
        #expect(try Data(contentsOf: image) == original)
        if let flush = workspace.flushPendingSaves() {
            #expect(await flush.value)
        }
    }

    @Test func capturedEmbedActionTargetsOriginalPhotoAfterSelectionChangesAndRespectsMixedOrIneligibleFormats() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let jpegA = try fixture.makeJPEG("A.jpg", caption: "Old A", rating: 1)
        let jpegB = try fixture.makeJPEG("B.jpg", caption: "Old B", rating: 1)
        let tiffC = try fixture.makeJPEG("C.tif", caption: "Old C", rating: 1, type: .tiff)
        try await fixture.writeSidecar(XMPPatch(rating: .set(5), caption: .set("Saved A")), for: jpegA)
        try await fixture.writeSidecar(XMPPatch(rating: .set(4), caption: .set("Saved B")), for: jpegB)
        try await fixture.writeSidecar(XMPPatch(rating: .set(3), caption: .set("Saved C")), for: tiffC)
        let originalB = try Data(contentsOf: jpegB)
        let originalC = try Data(contentsOf: tiffC)

        let (workspace, tab) = try await fixture.open(metadataWriteMode: .sidecar)
        defer { workspace.close(tab) }
        let photoA = try #require(tab.captures.first { $0.primary.url == jpegA })
        let photoB = try #require(tab.captures.first { $0.primary.url == jpegB })
        let photoC = try #require(tab.captures.first { $0.primary.url == tiffC })

        // 1. Capture Embed JPEG action for A, change selection to B BEFORE performing -> A embeds, B untouched.
        tab.selection = [photoA.id]
        tab.focus = photoA.id
        let embedAction = workspace.reviewCommandAction(.embedJPEG, surfaceMode: .grid)
        try #require(embedAction.isEnabled)
        tab.selection = [photoB.id]
        tab.focus = photoB.id
        embedAction.perform()
        await workspace.metadataSaves.drainWrites()

        #expect(try await workspace.metadata.readEmbedded(jpegA).caption == "Saved A")
        #expect(try await workspace.metadata.readEmbedded(jpegA).rating == 5)
        #expect(try Data(contentsOf: jpegB) == originalB)
        #expect(try Data(contentsOf: tiffC) == originalC)

        // 2. Mixed formats (B JPEG + C TIFF selected): .embedJPEG targets only [B], .embedTIFF targets only [C].
        tab.selection = [photoB.id, photoC.id]
        tab.focus = photoA.id
        #expect(workspace.embeddingRequest(in: .jpeg, surfaceMode: .grid)?.captures == [photoB])
        #expect(workspace.embeddingRequest(in: .tiff, surfaceMode: .grid)?.captures == [photoC])

        // 3. Ineligible selection (only TIFF C selected, JPEG A focused): .embedJPEG is disabled and never falls back to A.
        tab.selection = [photoC.id]
        tab.focus = photoA.id
        #expect(workspace.embeddingRequest(in: .jpeg, surfaceMode: .grid) == nil)
        #expect(!workspace.reviewCommandAction(.embedJPEG, surfaceMode: .grid).isEnabled)

        // 4. Changed capture after capturing Embed request: replacing B on disk before running fails before overwriting.
        tab.selection = [photoB.id]
        let staleRequest = try #require(workspace.embeddingRequest(in: .jpeg, surfaceMode: .grid))
        let replacement = try fixture.makeJPEG("B-replacement.jpg", caption: "External replacement", rating: 2)
        let replacementBytes = try Data(contentsOf: replacement)
        try FileManager.default.removeItem(at: replacement)
        try replacementBytes.write(to: jpegB)
        let write = try #require(workspace.embedMetadata(staleRequest))
        await write.value
        #expect(try Data(contentsOf: jpegB) == replacementBytes)
        #expect(try await workspace.metadata.readEmbedded(jpegB).caption == "External replacement")
    }

    private struct Fixture {
        let root: URL
        let photos: URL

        init() throws {
            root = testPrivateDirectory
                .appending(path: "frame-review-jpeg-embedding-" + UUID().uuidString, directoryHint: .isDirectory)
            photos = root.appending(path: "Photos", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: true)
        }

        func remove() { try? FileManager.default.removeItem(at: root) }

        func makeJPEG(
            _ name: String, caption: String = "Embedded caption", rating: Int = 2, label: String = "Blue",
            captureTime: (clock: String, offset: String)? = nil, width: Int = 8, type: UTType = .jpeg
        ) throws -> URL {
            let context = try #require(CGContext(
                data: nil, width: width, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            ))
            context.setFillColor(red: 0.2, green: 0.5, blue: 0.7, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: width, height: 8))
            let image = try #require(context.makeImage())
            let packet = Data("""
                <x:xmpmeta xmlns:x="adobe:ns:meta/">
                  <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
                    <rdf:Description rdf:about="" xmlns:xmp="http://ns.adobe.com/xap/1.0/" xmlns:dc="http://purl.org/dc/elements/1.1/"
                        xmlns:photoshop="http://ns.adobe.com/photoshop/1.0/" xmp:Rating="\(rating)" xmp:Label="\(label)" photoshop:City="Embedded city">
                      <dc:description><rdf:Alt><rdf:li xml:lang="x-default">\(caption)</rdf:li></rdf:Alt></dc:description>
                      <dc:subject><rdf:Bag><rdf:li>Embedded keyword</rdf:li></rdf:Bag></dc:subject>
                    </rdf:Description>
                  </rdf:RDF>
                </x:xmpmeta>
                """.utf8)
            let tags = try #require(CGImageMetadataCreateFromXMPData(packet as CFData))
            let url = photos.appending(path: name)
            let encoder = try #require(CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil))
            let properties = captureTime.map { time in
                [kCGImagePropertyExifDictionary: [
                    kCGImagePropertyExifDateTimeOriginal: time.clock,
                    kCGImagePropertyExifOffsetTimeOriginal: time.offset
                ]] as CFDictionary
            }
            CGImageDestinationAddImageAndMetadata(encoder, image, tags, properties)
            try #require(CGImageDestinationFinalize(encoder))
            return url
        }

        func makeRAW(_ name: String) throws -> URL {
            let url = photos.appending(path: name)
            try Data("Untouched RAW test companion".utf8).write(to: url)
            return url
        }

        func sidecar(for image: URL) -> URL { image.deletingPathExtension().appendingPathExtension("xmp") }

        func writeSidecar(_ patch: XMPPatch, for image: URL) async throws {
            let store = XMPStore()
            let target = sidecar(for: image)
            let prior = try await store.read(target)
            _ = try await store.apply(patch, to: target, expected: prior.version)
        }

        @MainActor
        func open(
            metadataWriteMode: MetadataWritePolicy? = nil,
            embeddingMetadataWriter: XMPStore = XMPStore(qos: .utility),
            recursive: Bool = false, watchesFolder: Bool = false
        ) async throws -> (Workspace, ReviewTab) {
            let workspace = testWorkspace(
                supportDirectory: root.appending(path: "Support", directoryHint: .isDirectory),
                folderScanner: { PhotoLibrary.scan($0, recursive: recursive, previousCaptures: $1, observe: $2) },
                embeddingMetadataWriter: embeddingMetadataWriter
            )
            if let metadataWriteMode { workspace.preferences.metadataWriteMode = metadataWriteMode }
            workspace.transferWorkflow.reservations = [:]
            let lease = FolderLease(photos)
            let tab: ReviewTab
            if watchesFolder {
                workspace.addTab(lease)
                tab = try #require(workspace.activeTab)
                try #require(tab.watcher != nil)
            } else {
                tab = ReviewTab(lease: lease)
                workspace.folderTabs.append(tab)
                workspace.folderTabs.activate(tab.id)
                workspace.scan(tab)
            }
            await tab.scanTask?.value
            try #require(tab.canWrite)
            try #require(tab.completedOnce)
            return (workspace, tab)
        }
    }
}
