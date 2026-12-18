import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import os
import SQLite3
import Testing
import UniformTypeIdentifiers
@testable import FrameReviewCore
@testable import FrameReviewMetadata

struct PhotoCopyMetadataTests {
    @Test(arguments: [true, false])
    func reviewedMetadataTracksACompanionExcludedFromTheCopy(companionChanged: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "FrameReviewTemplateCompanion-\(UUID())")
        let source = root.appending(path: "Source")
        let destination = root.appending(path: "Destination")
        for folder in [source, destination] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        defer { try? FileManager.default.removeItem(at: root) }
        let raw = source.appending(path: "Frame.dng")
        let jpeg = source.appending(path: "Frame.jpg")
        try writeImage(raw, format: .tiff, date: nil, offset: nil, subsecond: nil)
        try writeJPEG(jpeg, date: "2024:02:29 23:40:01", offset: "+05:45")
        let capture = PhotoCapture(id: raw.path, files: [try #require(PhotoFile(url: raw, kind: .raw)),
                                                       try #require(PhotoFile(url: jpeg, kind: .raster))],
                                   directory: source, storageStem: "Frame", hasAmbiguousCompanions: false)
        let instant = try Date.ISO8601FormatStyle().parse("2025-01-01T01:10:00Z")
        var patch = XMPPatch(caption: .set("{capturedate} {date}"), dateCreatedSource: .captureTime,
                             templateVariableStyle: .frameReview, templateVariableValues: ["date": "2025-01-01"])
        patch.prepareCaptureTemplate(filenameBase: capture.storageStem, date: CaptureTemplateDate(capture), on: instant,
                                     timeZone: .gmt, locale: .current, calendar: .current, place: nil, gps: [:], preservedFields: [])
        let metadata = PhotoCopyMetadata(image: raw, sidecar: capture.sidecar, patch: patch)
        let group = PhotoCopyGroup(files: [raw], metadata: metadata, reviewedCapture: capture)
        let journal = root.appending(path: "jobs.sqlite")
        let operations = try FileOperations(journalURL: journal)
        let preview = try await operations.previewPhotoCopy(groups: [group], destination: destination, conflicts: .fail)

        if companionChanged {
            try writeJPEG(jpeg, date: "2024:03:01 01:02:03")
            await #expect(throws: FileOperationError.self) { try await operations.confirmPhotoCopy(preview, after: nil) }
            #expect(try FileManager.default.contentsOfDirectory(atPath: destination.path).isEmpty)
        } else {
            let job = try await operations.confirmPhotoCopy(preview, after: nil)
            let reopened = try FileOperations(journalURL: journal, templateClock: { (instant.addingTimeInterval(86400), .gmt) })
            #expect(try await reopened.run(jobID: job.id).isComplete)
            let written = try await XMPStore().read(destination.appending(path: "Frame.xmp")).metadata
            #expect(written.caption == "2024-02-29 2025-01-01")
            #expect(written.iptc[.dateCreated] == .text("2024-02-29T23:40:01+05:45"))
            #expect(!FileManager.default.fileExists(atPath: destination.appending(path: "Frame.jpg").path))
        }
    }

    @Test(arguments: [false, true])
    func jpegDeliveryEmbedsAllSavedFieldsAndHonorsClears(applyTemplate: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "FrameReviewJPEGDelivery-\(UUID())")
        let source = root.appending(path: "Source")
        let destination = root.appending(path: "Delivery")
        for folder in [source, destination] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: root) }
        let raw = source.appending(path: "Frame.dng")
        let jpeg = source.appending(path: "Frame.jpg")
        let sidecar = source.appending(path: "Frame.xmp")
        try writeImage(raw, format: .tiff, date: "2026:11:15 13:09:21", offset: "-05:00", subsecond: nil)
        try writeJPEG(jpeg, date: "2023:07:04 12:17:40")
        let store = XMPStore()
        let cameraJPEG = try #require(PhotoFile(url: jpeg, kind: .raster))
        let edited = try await store.embedJPEG(
            XMPPatch(caption: .set("Old caption"), headline: .set("JPEG-only headline"),
                     keywords: .replace(["Old keyword"]), iptc: [.city: .set(.text("Old city"))]),
            in: cameraJPEG, expected: store.readJPEG(cameraJPEG).version
        ).image
        _ = try await store.apply(
            XMPPatch(rating: .set(4), caption: .set(""), keywords: .replace([]), iptc: [.city: .clear]),
            to: sidecar, expected: store.read(sidecar).version
        )
        let capture = PhotoCapture(id: raw.path, files: [
            try #require(PhotoFile(url: raw, kind: .raw)), edited, try #require(PhotoFile(url: sidecar, kind: .xmp))
        ], directory: source, storageStem: "Frame", hasAmbiguousCompanions: false)
        let template = applyTemplate ? PhotoCopyMetadata(
            image: raw, sidecar: sidecar, patch: XMPPatch(caption: .set("Delivery caption")), writePolicy: .sidecar
        ) : nil
        let original = try [raw, jpeg, sidecar].map { try Data(contentsOf: $0) }
        let journal = root.appending(path: "jobs.sqlite")
        let operations = try FileOperations(journalURL: journal)
        let group = PhotoCopyGroup(files: [jpeg, sidecar], metadata: template, reviewedCapture: capture, embedSavedJPEG: true)
        let preview = try await operations.previewPhotoCopy(groups: [group], destination: destination, conflicts: .fail)
        #expect(preview.items.first?.embedsMetadata == true)
        let reviewedJPEG = try #require(preview.items.first?.metadataWrite)
        #expect(reviewedJPEG.patch.caption == .set(applyTemplate ? "Delivery caption" : ""))
        #expect(reviewedJPEG.patch.rating == .set(4))
        #expect(reviewedJPEG.patch.keywords == .replace([]))
        #expect(reviewedJPEG.patch.iptc[.city] == .set(.text("")))
        let approved = try await operations.confirmPhotoCopy(preview, after: nil)
        let reopened = try FileOperations(journalURL: journal)
        #expect(try await reopened.run(jobID: approved.id).isComplete)
        let outputURL = destination.appending(path: "Frame.jpg")
        let output = try #require(PhotoFile(url: outputURL, kind: .raster))
        let embedded = try await store.readJPEG(output)
        #expect(embedded.metadata.rating == 4)
        #expect(embedded.metadata.caption == (applyTemplate ? "Delivery caption" : ""))
        #expect(embedded.metadata.headline == "JPEG-only headline")
        #expect(embedded.hasExplicitKeywords && embedded.metadata.keywords.isEmpty)
        #expect(embedded.metadata.iptc[.city] == .text(""))
        #expect(PhotoLibrary.captureDateCreatedText(for: output.url) == PhotoLibrary.captureDateCreatedText(for: edited.url))
        let current = try [raw, jpeg, sidecar].map { try Data(contentsOf: $0) }
        #expect(current == original)
        #expect(!FileManager.default.fileExists(atPath: destination.appending(path: "Frame.dng").path))
        let repeated = try await reopened.previewPhotoCopy(groups: [group], destination: destination, conflicts: .fail)
        #expect(repeated.alreadyPresentFileCount == 2)
        #expect(repeated.items.allSatisfy { $0.metadataWrite == nil })
    }

    @Test(arguments: [false, true])
    func protectedJPEGDeliveryCopiesTheSavedSidecar(applyTemplate: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "FrameReviewProtectedCopy-\(UUID())")
        let source = root.appending(path: "Source")
        let destination = root.appending(path: "Delivery")
        for folder in [source, destination] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: root) }
        let jpeg = source.appending(path: "Frame.jpg")
        let sidecar = source.appending(path: "Frame.xmp")
        try writeJPEG(jpeg, date: "2023:07:04 12:17:40")
        let protectedSegment = try JPEGTestFixture.segment(0xeb, payload: Data("JP".utf8))
        let protectedJPEG = JPEGTestFixture.inserting([protectedSegment], in: try Data(contentsOf: jpeg))
        try protectedJPEG.write(to: jpeg)
        let store = XMPStore()
        _ = try await store.apply(XMPPatch(rating: .set(4), caption: .set("Saved caption")),
                                  to: sidecar, expected: store.read(sidecar).version)
        let capture = PhotoCapture(id: jpeg.path, files: [
            try #require(PhotoFile(url: jpeg, kind: .raster)), try #require(PhotoFile(url: sidecar, kind: .xmp))
        ], directory: source, storageStem: "Frame", hasAmbiguousCompanions: false)
        let template = applyTemplate ? PhotoCopyMetadata(
            image: jpeg, sidecar: sidecar, patch: XMPPatch(caption: .set("Delivery caption")), writePolicy: .sidecarAndJPEG
        ) : nil
        let group = PhotoCopyGroup(files: [jpeg, sidecar], metadata: template, reviewedCapture: capture, embedSavedJPEG: true)
        let operations = try FileOperations(journalURL: root.appending(path: "jobs.sqlite"))
        if !applyTemplate {
            let jpegOnly = PhotoCopyGroup(files: [jpeg], reviewedCapture: capture, embedSavedJPEG: true)
            await #expect(throws: XMPStoreError.protectedJPEG) {
                try await operations.previewPhotoCopy(groups: [jpegOnly], destination: destination, conflicts: .fail)
            }
        }
        let preview = try await operations.previewPhotoCopy(groups: [group], destination: destination, conflicts: .fail)
        let previewJPEG = try #require(preview.items.first { $0.source.pathExtension == "jpg" })
        #expect(!previewJPEG.embedsMetadata)
        #expect(previewJPEG.metadataIssue?.isSkipped == true)
        #expect(previewJPEG.metadataIssue?.reason == XMPStoreError.protectedJPEG.localizedDescription)
        let approved = try await operations.confirmPhotoCopy(preview, after: nil)
        #expect(try await operations.run(jobID: approved.id).isComplete)
        #expect(try Data(contentsOf: jpeg) == protectedJPEG)
        #expect(try Data(contentsOf: destination.appending(path: "Frame.jpg")) == protectedJPEG)
        let delivered = try await store.read(destination.appending(path: "Frame.xmp")).metadata
        #expect(delivered.rating == 4)
        #expect(delivered.caption == (applyTemplate ? "Delivery caption" : "Saved caption"))
    }

    @Test func standaloneCopyAndExportEmbedSavedEditorialMetadataInBothRecords() async throws {
        let source = FileManager.default.temporaryDirectory.appending(path: "FrameReviewJPEGExport-\(UUID())")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: source) }
        let jpeg = source.appending(path: "Frame.jpg")
        let sidecar = source.appending(path: "Frame.xmp")
        try writeJPEG(jpeg, date: "2023:07:04 12:17:40")
        let store = XMPStore()
        let captions = XMPPatch(
            rating: .set(4), caption: .set("Alex Rivera photographs the opening."), keywords: .replace(["Portrait"]),
            creator: .set("Alex Rivera"), credit: .set("Alex Rivera/The Guardian"),
            iptc: [.source: .set(.text("The Guardian")), .dateCreated: .set(.text("2024-11-20T19:31:19Z")),
                   .instructions: .set(.text("Use with the commissioned story.")), .personsShown: .set(.list(["Morgan Chen"])),
                   .rightsUsageTerms: .set(.text("For the commissioned article."))]
        )
        let first = try await store.apply(captions, to: sidecar, expected: store.read(sidecar).version)
        let original = try Data(contentsOf: jpeg)
        let savedSidecar = try Data(contentsOf: sidecar)
        let capture = PhotoCapture(id: jpeg.path, files: [
            try #require(PhotoFile(url: jpeg, kind: .raster)), try #require(PhotoFile(url: sidecar, kind: .xmp))
        ], directory: source, storageStem: "Frame", hasAmbiguousCompanions: false)
        let descriptor = ExportPluginDescriptor(identifier: "test.jpeg-only", displayName: "JPEG", destinationLabel: "Folder",
                                                destinationKind: .folder, acceptedFileKinds: [.raster])
        let destination = source.appending(path: "Copy")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let group = PhotoCopyGroup(files: [jpeg], reviewedCapture: capture, embedSavedJPEG: true)
        let journal = source.appending(path: "jobs.sqlite")
        let operations = try FileOperations(journalURL: journal)
        let preview = try await operations.previewPhotoCopy(groups: [group], destination: destination, conflicts: .fail)
        #expect(preview.items.count == 1 && preview.items.first?.embedsMetadata == true)
        let approved = try await operations.confirmPhotoCopy(preview, after: nil)
        let reopened = try FileOperations(journalURL: journal)
        #expect(try await reopened.run(jobID: approved.id).isComplete)
        #expect(try FileManager.default.contentsOfDirectory(atPath: destination.path) == ["Frame.jpg"])

        let jobID = UUID()
        let jobs = source.appending(path: "Jobs")
        let staged = try await ExportJobStager.prepare(
            captures: [capture], descriptor: descriptor, destination: "/target", options: [:],
            jobID: jobID, jobsRoot: jobs, embedSavedJPEG: true
        )
        let member = try #require(staged.manifest.captures.first?.files.first)
        let outputURL = jobs.appending(path: jobID.uuidString).appending(path: member.path)
        let output = try #require(PhotoFile(url: outputURL, kind: .raster))
        #expect(output.bytes == member.byteCount && output.bytes != original.count)
        #expect(staged.manifest.captures.first?.files.count == 1)
        for url in [destination.appending(path: "Frame.jpg"), outputURL] {
            let file = try #require(PhotoFile(url: url, kind: .raster))
            let metadata = try await store.readJPEG(file).metadata
            let legacy = try #require(try JPEGXMPLayout.readHeaderMetadata(url, includesAllLegacyFields: true)).legacy
            #expect(metadata == first.metadata)
            #expect(legacy.caption == metadata.caption && legacy.keywords == metadata.keywords)
            #expect(legacy.creator == metadata.creator && legacy.credit == metadata.credit)
            #expect(legacy.iptc[.source] == .text("The Guardian"))
            #expect(legacy.iptc[.dateCreated] == .text("2024-11-20T19:31:19+00:00"))
            #expect(legacy.iptc[.instructions] == metadata.iptc[.instructions])
            #expect(legacy.iptc[.personsShown] == nil && legacy.iptc[.rightsUsageTerms] == nil)
            let delivered = try Data(contentsOf: url)
            let scan = Data([0xff, 0xda])
            let originalScan = try #require(original.range(of: scan)).lowerBound
            let outputScan = try #require(delivered.range(of: scan)).lowerBound
            #expect(delivered[outputScan...] == original[originalScan...])
        }
        #expect(try Data(contentsOf: jpeg) == original)
        #expect(try Data(contentsOf: sidecar) == savedSidecar)
        try staged.revalidate()
        let overlength = String(repeating: "0", count: 31) + "é"
        let updated = try await store.apply(XMPPatch(iptc: [.jobIdentifier: .set(.text(overlength))]),
                                            to: sidecar, expected: first.version)
        await #expect(throws: ExportJobStagingError.changedCapture("Frame.jpg")) {
            try await ExportJobStager.prepare(
                captures: [capture], descriptor: descriptor, destination: "/target", options: [:],
                jobID: UUID(), jobsRoot: jobs, embedSavedJPEG: true
            )
        }
        let changedCapture = PhotoCapture(id: jpeg.path, files: [
            try #require(PhotoFile(url: jpeg, kind: .raster)), try #require(PhotoFile(url: sidecar, kind: .xmp))
        ], directory: source, storageStem: "Frame", hasAmbiguousCompanions: false)
        let limit = XMPStoreError.legacyIPTCRoutingFieldTooLong("Job Identifier", limit: 32)
        let newGroup = PhotoCopyGroup(files: [jpeg], reviewedCapture: changedCapture, embedSavedJPEG: true)
        await #expect(throws: limit) {
            try await operations.previewPhotoCopy(groups: [newGroup], destination: destination, conflicts: .fail)
        }
        await #expect(throws: ExportJobStagingError.jpegMetadata("Frame.jpg", limit.localizedDescription)) {
            try await ExportJobStager.prepare(
                captures: [changedCapture], descriptor: descriptor, destination: "/target", options: [:],
                jobID: UUID(), jobsRoot: jobs, embedSavedJPEG: true
            )
        }
        #expect(updated.metadata.iptc[.jobIdentifier] == .text(overlength))
        #expect(try await store.read(sidecar) == updated)
    }

    @Test(arguments: Transfer.allCases, MetadataWritePolicy.allCases.filter(\.writesSidecar))
    func transferTemplateProjectsAuthoredFieldsToRequestedOutputMembers(
        _ transfer: Transfer, _ policy: FrameReviewMetadata.MetadataWritePolicy
    ) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "FrameReviewTransferProjection-\(UUID())")
        let source = root.appending(path: "Source")
        let destination = root.appending(path: "Destination")
        for folder in [source, destination] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: root) }
        let raw = source.appending(path: "Frame.dng")
        let jpeg = source.appending(path: "Frame.jpg")
        let sidecar = source.appending(path: "Frame.xmp")
        try DNGFixture(order: .little).file().write(to: raw)
        try writeJPEG(jpeg, date: "2026:11:15 13:09:21")
        let store = XMPStore()
        _ = try await store.apply(
            XMPPatch(label: .set("Green"), keywords: .replace(["Sidecar"])),
            to: sidecar, expected: store.read(sidecar).version
        )
        let jpegFile = try #require(PhotoFile(url: jpeg, kind: .raster))
        _ = try await store.embedJPEG(
            XMPPatch(caption: .set("Camera JPEG"), headline: .set("JPEG headline")),
            in: jpegFile, expected: store.readJPEG(jpegFile).version
        )
        let originals = try [raw, jpeg, sidecar].map { try Data(contentsOf: $0) }

        let attribution = IPTCValue.text("Powered by Geoapify (https://www.geoapify.com/) · © OpenStreetMap contributors")
        let patch = XMPPatch(caption: .set("Assigned"), keywords: .append(["Desk"]),
                             iptc: [.locationAttribution: .set(attribution)])
        let restoredPatch = try JSONDecoder().decode(XMPPatch.self, from: JSONEncoder().encode(patch))
        #expect(restoredPatch == patch)
        let metadata = PhotoCopyMetadata(
            image: raw, sidecar: sidecar, patch: restoredPatch, writePolicy: policy
        )
        let files = [raw, jpeg, sidecar]
        let expectsRAW = [.sidecarAndRAW, .sidecarRAWAndJPEG].contains(policy)
        let expectsJPEG = [.sidecarAndJPEG, .sidecarRAWAndJPEG].contains(policy)
        let journal = root.appending(path: "jobs.sqlite")
        let service = try FileOperations(journalURL: journal)
        let job: FileJob
        switch transfer {
        case .copy:
            let preview = try await service.previewPhotoCopy(
                groups: [PhotoCopyGroup(files: files, metadata: metadata)], destination: destination, conflicts: .fail
            )
            #expect(preview.items.allSatisfy { $0.metadataIssue == nil })
            job = try await service.confirmPhotoCopy(preview, after: nil)
        case .ingest:
            let preview = try await service.previewIngest(
                groups: [IngestGroup(files: files, metadata: metadata, sourceRoot: source)], primary: destination
            )
            #expect(preview.items.allSatisfy { $0.metadataIssue == nil })
            let rawItem = try #require(preview.items.first { $0.source.lastPathComponent == raw.lastPathComponent })
            let jpegItem = try #require(preview.items.first { $0.source.lastPathComponent == jpeg.lastPathComponent })
            #expect(rawItem.embedsMetadata == expectsRAW)
            #expect(jpegItem.embedsMetadata == expectsJPEG)
            job = try await service.confirmIngest(preview)
        }
        let reopened = try FileOperations(journalURL: journal)
        #expect(try await reopened.run(jobID: job.id).isComplete)
        #expect(try files.map { try Data(contentsOf: $0) } == originals)

        let outputRaw = destination.appending(path: "Frame.dng")
        let outputJPEG = destination.appending(path: "Frame.jpg")
        let outputSidecar = try await store.read(destination.appending(path: "Frame.xmp")).metadata
        let rawXMP = try await store.readDNG(#require(PhotoFile(url: outputRaw, kind: .raw))).metadata
        let jpegXMP = try await store.readJPEG(#require(PhotoFile(url: outputJPEG, kind: .raster))).metadata
        #expect(outputSidecar.caption == "Assigned" && outputSidecar.keywords == ["Sidecar", "Desk"])
        #expect(outputSidecar.iptc[.locationAttribution] == attribution)
        if !expectsRAW {
            #expect(try Data(contentsOf: outputRaw) == originals[0])
        } else {
            #expect(rawXMP.caption == "Assigned" && rawXMP.keywords == ["Sidecar", "Desk"])
            #expect(rawXMP.label == nil)
            #expect(rawXMP.iptc[.locationAttribution] == attribution)
        }
        if expectsJPEG {
            #expect(jpegXMP.caption == "Assigned" && jpegXMP.keywords == ["Sidecar", "Desk"])
            #expect(jpegXMP.headline == "JPEG headline" && jpegXMP.label == nil)
            #expect(jpegXMP.iptc[.locationAttribution] == attribution)
        } else {
            #expect(try Data(contentsOf: outputJPEG) == originals[1])
        }
        if case .copy = transfer {
            let repeated = try await reopened.previewPhotoCopy(
                groups: [PhotoCopyGroup(files: files, metadata: metadata)], destination: destination, conflicts: .fail
            )
            #expect(repeated.alreadyPresentFileCount == 3)
        }
    }

    @Test func strictJPEGCopyIncludesTheExistingSidecarWhenCheckingPriority() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "StrictCopy-\(UUID())")
        let source = root.appending(path: "Source")
        let destination = root.appending(path: "Destination")
        for folder in [source, destination] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        defer { try? FileManager.default.removeItem(at: root) }
        let jpeg = source.appending(path: "Frame.jpg")
        let raw = source.appending(path: "Frame.dng")
        let sidecar = source.appending(path: "Frame.xmp")
        try writeImage(raw, format: .tiff, date: nil, offset: nil, subsecond: nil)
        try writeJPEG(jpeg, date: "2024:02:29 23:40:01")
        let store = XMPStore()
        let version = try await store.read(sidecar).version
        _ = try await store.apply(XMPPatch(caption: .set("Retained")), to: sidecar, expected: version)
        let capture = PhotoCapture(id: raw.path, files: [
            try #require(PhotoFile(url: raw, kind: .raw)), try #require(PhotoFile(url: jpeg, kind: .raster)),
            try #require(PhotoFile(url: sidecar, kind: .xmp))
        ], directory: source, storageStem: "Frame", hasAmbiguousCompanions: false)
        let operations = try FileOperations(journalURL: root.appending(path: "jobs.sqlite"))
        func group(_ order: MetadataReadOrder) -> PhotoCopyGroup {
            let template = PhotoCopyMetadata(image: raw, sidecar: sidecar, patch: XMPPatch(caption: .set("JPEG edit")),
                                             writePolicy: .jpeg, readOrder: order)
            return PhotoCopyGroup(files: [jpeg], metadata: template, reviewedCapture: capture)
        }
        do {
            _ = try await operations.previewPhotoCopy(groups: [group(.default)], destination: destination, conflicts: .fail)
            Issue.record("The copied sidecar would hide the JPEG edit")
        } catch FileOperationError.unavailable(_, let reason) {
            #expect(reason == XMPStoreError.sidecarOverridesEmbeddedMetadata.localizedDescription)
        }
        let preview = try await operations.previewPhotoCopy(groups: [group(.jpegSidecarRAW)], destination: destination, conflicts: .fail)
        #expect(Set(preview.items.map(\.destination.lastPathComponent)) == ["Frame.jpg", "Frame.xmp"])
        let job = try await operations.confirmPhotoCopy(preview, after: nil)
        #expect(try await operations.run(jobID: job.id).isComplete)
        #expect(try await store.readEmbedded(destination.appending(path: "Frame.jpg")).caption == "JPEG edit")
        #expect(try Data(contentsOf: destination.appending(path: "Frame.xmp")) == Data(contentsOf: sidecar))
    }

    @Test func jpegOnlyCopyUsesThePairedRAWForTemplateInheritanceWithoutCopyingIt() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "FrameReviewJPEGOnlyTemplate-\(UUID())")
        let source = root.appending(path: "Source")
        let destination = root.appending(path: "Destination")
        for folder in [source, destination] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: root) }
        let raw = source.appending(path: "Frame.dng")
        let jpeg = source.appending(path: "Frame.jpg")
        // ImageIO can read the synthetic TIFF capture clock without a camera fixture.
        try writeImage(raw, format: .tiff, date: "2026:11:15 13:09:21", offset: "-05:00", subsecond: nil)
        try writeJPEG(jpeg, date: "2023:07:04 12:17:40")
        let store = XMPStore()
        let rawFile = try #require(PhotoFile(url: raw, kind: .raw))
        let jpegFile = try #require(PhotoFile(url: jpeg, kind: .raster))
        let capture = PhotoCapture(id: raw.path, files: [rawFile, jpegFile], directory: source,
                                   storageStem: "Frame", hasAmbiguousCompanions: false)
        let template = PhotoCopyMetadata(image: raw, sidecar: capture.sidecar, patch: XMPPatch(dateCreatedSource: .captureTime),
                                         writePolicy: .default)
        let service = try FileOperations(journalURL: root.appending(path: "jobs.sqlite"))
        let preview = try await service.previewPhotoCopy(
            groups: [PhotoCopyGroup(files: [jpeg], metadata: template, reviewedCapture: capture)],
            destination: destination, conflicts: .fail
        )
        #expect(preview.items.map(\.destination.lastPathComponent) == ["Frame.jpg", "Frame.xmp"])
        let job = try await service.confirmPhotoCopy(preview, after: nil)
        #expect(try await service.run(jobID: job.id).isComplete)
        let output = try #require(PhotoFile(url: destination.appending(path: "Frame.jpg"), kind: .raster))
        #expect(try await store.readJPEG(output).metadata.iptc[.dateCreated] == .text("2026-11-15T13:09:21-05:00"))
        #expect(try await store.read(capture.sidecar).version.exists == false)
        #expect(rawFile.isCurrent() && jpegFile.isCurrent())
    }

    @Test(arguments: ["raf", "dng"])
    func unsupportedRAWLayoutCopiesTheOriginalAndReportsTheSkippedEmbedding(fileExtension: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "FrameReviewCopyUnsupported-\(UUID())")
        let source = root.appending(path: "Source")
        let destination = root.appending(path: "Destination")
        for folder in [source, destination] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: root) }
        let raw = source.appending(path: "Frame.\(fileExtension)")
        let sidecar = source.appending(path: "Frame.xmp")
        let original = Data("Unsupported camera bytes".utf8)
        try original.write(to: raw)
        let metadata = PhotoCopyMetadata(image: raw, sidecar: sidecar, patch: XMPPatch(caption: .set("Assigned")),
                                         writePolicy: .sidecarAndRAW)
        let service = try FileOperations(journalURL: root.appending(path: "jobs.sqlite"))
        let preview = try await service.previewIngest(
            groups: [IngestGroup(files: [raw], metadata: metadata, sourceRoot: source)], primary: destination
        )
        #expect((preview.items.first?.metadataIssue?.isSkipped == true) == (fileExtension == "raf"))
        let job = try await service.confirmIngest(preview)
        let copied = try await service.run(jobID: job.id)
        #expect(copied.isComplete && copied.items.first?.metadataIssue?.isSkipped == true)
        #expect(try Data(contentsOf: destination.appending(path: raw.lastPathComponent)) == original)
        #expect(try await XMPStore().read(destination.appending(path: "Frame.xmp")).metadata.caption == "Assigned")
    }

    @Test func copyReviewShowsTheSidecarWriteWhenAnOtherwiseSupportedImageCannotEmbed() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "FrameReviewCopyReviewFallback-\(UUID())")
        let source = root.appending(path: "Source")
        let destination = root.appending(path: "Destination")
        for folder in [source, destination] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: root) }
        let raw = source.appending(path: "Frame.dng")
        let sidecar = source.appending(path: "Frame.xmp")
        let original = Data("Unsupported DNG layout".utf8)
        try original.write(to: raw)
        let template = PhotoCopyMetadata(image: raw, sidecar: sidecar, patch: XMPPatch(caption: .set("For the desk")),
                                         writePolicy: .sidecarAndRAW)
        let operations = try FileOperations(journalURL: root.appending(path: "jobs.sqlite"))
        let preview = try await operations.previewPhotoCopy(groups: [PhotoCopyGroup(files: [raw], metadata: template)],
                                                            destination: destination, conflicts: .fail)
        let rawItem = try #require(preview.items.first { $0.destination.pathExtension == "dng" })
        let xmpItem = try #require(preview.items.first { $0.destination.pathExtension == "xmp" })
        #expect(rawItem.metadataIssue?.isSkipped == true)
        #expect(!rawItem.embedsMetadata && rawItem.metadataWrite == nil)
        #expect(xmpItem.metadataWrite?.patch.caption == .set("For the desk"))
        #expect(try FileManager.default.contentsOfDirectory(atPath: destination.path).isEmpty)

        let job = try await operations.confirmPhotoCopy(preview, after: nil)
        let output = try await operations.run(jobID: job.id)
        #expect(output.isComplete)
        #expect(output.items.first { $0.id == rawItem.id }?.metadataIssue?.reason == rawItem.metadataIssue?.reason)
        #expect(try Data(contentsOf: rawItem.destination) == original)
        #expect(try await XMPStore().read(xmpItem.destination).metadata.caption == "For the desk")
    }

    @Test(arguments: [false, true])
    func incrementalIngestKeepsEarlierVerifiedMediaWhenOnlyEmbeddingPolicyChanges(startWithEmbedding: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "FrameReviewIngestPolicy-\(UUID())")
        let source = root.appending(path: "Source")
        let destination = root.appending(path: "Destination")
        for folder in [source, destination] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: root) }
        let raw = source.appending(path: "Frame.dng")
        let incoming = source.appending(path: "New.dng")
        let bytes = DNGFixture(order: .little).file()
        try bytes.write(to: raw)
        try bytes.write(to: incoming)
        func group(_ image: URL, _ policy: MetadataWritePolicy, caption: String = "Assigned") -> IngestGroup {
            let sidecar = image.deletingPathExtension().appendingPathExtension("xmp")
            let metadata = PhotoCopyMetadata(
                image: image, sidecar: sidecar, patch: XMPPatch(caption: .set(caption)), writePolicy: policy
            )
            return IngestGroup(files: [image], metadata: metadata, sourceRoot: source)
        }
        let service = try FileOperations(journalURL: root.appending(path: "jobs.sqlite"))
        let earlier: MetadataWritePolicy = startWithEmbedding ? .sidecarAndRAW : .sidecar
        let later: MetadataWritePolicy = startWithEmbedding ? .sidecar : .sidecarAndRAW
        let first = try await service.previewIngest(groups: [group(raw, earlier)], primary: destination, incremental: true)
        let committed = try await service.confirmIngest(first)
        #expect(try await service.run(jobID: committed.id).isComplete)
        let output = destination.appending(path: raw.lastPathComponent)
        let earlierOutput = try Data(contentsOf: output)
        #expect((earlierOutput != bytes) == startWithEmbedding)

        let next = try await service.previewIngest(
            groups: [group(raw, later), group(incoming, later)], primary: destination, incremental: true
        )
        #expect(next.skippedCaptureCount == 1)
        #expect(next.items.map(\.destination.lastPathComponent) == ["New.dng", "New.xmp"])
        let nextJob = try await service.confirmIngest(next)
        #expect(try await service.run(jobID: nextJob.id).isComplete)
        #expect(try Data(contentsOf: output) == earlierOutput)
        await #expect(throws: FileOperationError.self) {
            try await service.previewIngest(
                groups: [group(raw, later, caption: "Different")], primary: destination, incremental: true
            )
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_BACKUP_VOLUME"] != nil),
          arguments: [MetadataWritePolicy.sidecarAndRAW, .sidecarAndJPEG])
    func backupRecoversTheVerifiedTransformedMediaWithoutReapplyingTheNewTemplateSource(
        _ policy: FrameReviewMetadata.MetadataWritePolicy
    ) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "FrameReviewProjectedBackup-\(UUID())")
        let volume = try #require(ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_BACKUP_VOLUME"])
        let source = root.appending(path: "Source")
        let primary = root.appending(path: "Primary")
        let backup = URL(filePath: volume, directoryHint: .isDirectory)
            .appending(path: "FrameReviewProjectedBackup-\(UUID())", directoryHint: .isDirectory)
        for folder in [source, primary, backup] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: backup)
        }
        let raw = source.appending(path: "Frame.dng")
        let jpeg = source.appending(path: "Frame.jpg")
        let sidecar = source.appending(path: "Frame.xmp")
        try DNGFixture(order: .little).file().write(to: raw)
        try writeJPEG(jpeg, date: "2026:11:15 13:09:21")
        let originalRAW = try Data(contentsOf: raw)
        let originalJPEG = try Data(contentsOf: jpeg)
        let projectedExtension = policy == .sidecarAndJPEG ? "jpg" : "dng"
        let metadata = PhotoCopyMetadata(image: raw, sidecar: sidecar, patch: XMPPatch(caption: .set("Approved")),
                                         writePolicy: policy)
        let journal = root.appending(path: "jobs.sqlite")
        let interrupted = try FileOperations(journalURL: journal) { item, checkpoint in
            if item.role == .backup, item.destination.pathExtension == projectedExtension, checkpoint == .afterStageSync {
                throw CocoaError(.fileWriteUnknown)
            }
        }
        let preview = try await interrupted.previewIngest(
            groups: [IngestGroup(files: [raw, jpeg], metadata: metadata, sourceRoot: source)], primary: primary, backup: backup
        )
        let job = try await interrupted.confirmIngest(preview)
        #expect(try await interrupted.run(jobID: job.id).failedCount == 1)
        let approvedRAW = try Data(contentsOf: primary.appending(path: raw.lastPathComponent))
        let approvedJPEG = try Data(contentsOf: primary.appending(path: jpeg.lastPathComponent))
        #expect((approvedRAW != originalRAW) == (policy == .sidecarAndRAW))
        #expect((approvedJPEG != originalJPEG) == (policy == .sidecarAndJPEG))
        let store = XMPStore()
        _ = try await store.apply(XMPPatch(caption: .set("Later edit")), to: sidecar, expected: store.read(sidecar).version)

        let reopened = try FileOperations(journalURL: journal)
        let recovered = try await reopened.run(jobID: job.id)
        #expect(recovered.isComplete)
        #expect(try Data(contentsOf: backup.appending(path: raw.lastPathComponent)) == approvedRAW)
        #expect(try Data(contentsOf: backup.appending(path: jpeg.lastPathComponent)) == approvedJPEG)
        let primarySidecar = primary.appending(path: sidecar.lastPathComponent)
        let backupSidecar = backup.appending(path: sidecar.lastPathComponent)
        #expect(try Data(contentsOf: primarySidecar) == Data(contentsOf: backupSidecar))
        #expect(try await store.read(backupSidecar).metadata.caption == "Approved")
        #expect(try Data(contentsOf: raw) == originalRAW)
        #expect(try Data(contentsOf: jpeg) == originalJPEG)
        #expect(try await store.read(sidecar).metadata.caption == "Later edit")
    }

    @Test func generatedSidecarRecoversAfterPublicationAndKeepsOriginals() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("FrameReviewCopyTemplate-\(UUID())")
        let source = root.appendingPathComponent("source")
        let destination = root.appendingPathComponent("destination")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let photo = source.appendingPathComponent("Frame.jpg")
        let sidecar = source.appendingPathComponent("Frame.xmp")
        let bytes = Data("Source photo".utf8)
        try bytes.write(to: photo)
        let store = XMPStore()
        let before = try await store.read(sidecar)
        _ = try await store.apply(XMPPatch(label: .set("Green"), keywords: .replace(["travel"])),
                                  to: sidecar, expected: before.version)
        let originalSidecar = try Data(contentsOf: sidecar)
        let outputXMP = destination.appendingPathComponent("Deliver.xmp")
        let journal = root.appendingPathComponent("jobs.sqlite")
        let interrupted = try FileOperations(journalURL: journal) { item, checkpoint in
            if item.destination.lastPathComponent == "Deliver.xmp", checkpoint == .afterPublish {
                throw CocoaError(.fileWriteUnknown)
            }
        }
        let template = PhotoCopyMetadata(image: photo, sidecar: sidecar,
                                         patch: XMPPatch(caption: .set("For release"), keywords: .append(["press"])))
        let preview = try await interrupted.previewPhotoCopy(
            groups: [PhotoCopyGroup(files: [photo, sidecar], outputStem: "Deliver", metadata: template)],
            destination: destination, conflicts: .fail
        )
        #expect(!FileManager.default.fileExists(atPath: outputXMP.path))
        let job = try await interrupted.confirmPhotoCopy(preview, after: .open)
        let partial = try await interrupted.run(jobID: job.id)
        #expect(partial.completedCount == 1)
        #expect(partial.failedCount == 1)
        let alreadyPublished = try Data(contentsOf: outputXMP)
        #expect(alreadyPublished != originalSidecar)

        let recovered = try await FileOperations(journalURL: journal).run(jobID: job.id)
        #expect(recovered.isComplete)
        #expect(recovered.copyFinishAction == .open)
        #expect(try Data(contentsOf: outputXMP) == alreadyPublished)
        #expect(try Data(contentsOf: sidecar) == originalSidecar)
        #expect(try Data(contentsOf: destination.appendingPathComponent("Deliver.jpg")) == bytes)
        let copied = try await store.read(outputXMP)
        #expect(copied.metadata.caption == "For release")
        #expect(copied.metadata.keywords == ["travel", "press"])
        #expect(copied.metadata.label == "Green")
    }

    @Test(arguments: Transfer.allCases)
    func supplementalSlotsReplayWithTheReviewedSidecarBytes(_ transfer: Transfer) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "FrameReviewSupplemental-\(UUID())")
        let source = root.appending(path: "Source", directoryHint: .isDirectory)
        let destination = root.appending(path: "Destination", directoryHint: .isDirectory)
        for folder in [source, destination] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: root) }

        let image = source.appending(path: "Frame.jpg")
        let sidecar = source.appending(path: "Frame.xmp")
        try writeJPEG(image, date: nil)
        let originalImage = try Data(contentsOf: image)
        let store = XMPStore()
        let initial = try await store.read(sidecar)
        _ = try await store.apply(
            XMPPatch(copyright: .set("Keep rights"), iptc: [
                .supplementalCategories: .set(.list(["First", "Second", "Third", "Extra"]))
            ]), to: sidecar, expected: initial.version
        )
        let originalSidecar = try Data(contentsOf: sidecar)
        let packet = try PhotoMechanicTemplate.encode(XMPPatch(supplementalCategoryEdits: [
            .first: .set("New First"), .third: .clear
        ]))
        let template = try PhotoMechanicTemplate.decode(packet)
        let journal = root.appending(path: "jobs.sqlite")
        let interrupted = try FileOperations(journalURL: journal) { item, checkpoint in
            if item.destination.pathExtension == "xmp", checkpoint == .afterPublish {
                throw CocoaError(.fileWriteUnknown)
            }
        }
        let review = try await previewTemplatedTransfer(
            transfer, images: [image], from: source, to: destination, using: interrupted, patch: template
        )
        let job = try await review.confirm()
        let partial = try await interrupted.run(jobID: job.id)
        #expect(partial.completedCount == 1)
        #expect(partial.failedCount == 1)
        let writtenSidecar = destination.appending(path: "Frame.xmp")
        let published = try Data(contentsOf: writtenSidecar)

        let resumed = try await FileOperations(journalURL: journal).run(jobID: job.id)
        #expect(resumed.isComplete)
        #expect(try Data(contentsOf: writtenSidecar) == published)
        let result = try await store.read(writtenSidecar)
        #expect(result.metadata.iptc[.supplementalCategories] == .list(["New First", "Second", " ", "Extra"]))
        #expect(result.metadata.copyright == "Keep rights")
        #expect(try Data(contentsOf: destination.appending(path: "Frame.jpg")) == originalImage)
        #expect(try Data(contentsOf: image) == originalImage)
        #expect(try Data(contentsOf: sidecar) == originalSidecar)
    }

    @Test func inheritedEditorialFieldsSurviveAnUnrelatedInvalidPNGRating() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "FrameReviewSupplementalPNG-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let image = root.appending(path: "Fixture.png")
        let sidecar = root.appending(path: "Fixture.xmp")
        let xmp = Data("""
        <x:xmpmeta xmlns:x="adobe:ns:meta/">
        <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
          <rdf:Description rdf:about="" xmlns:xmp="http://ns.adobe.com/xap/1.0/"
              xmlns:photoshop="http://ns.adobe.com/photoshop/1.0/"
              xmlns:ext="http://iptc.org/std/Iptc4xmpExt/2008-02-29/" xmp:Rating="9">
            <photoshop:SupplementalCategories><rdf:Bag><rdf:li>Keep First</rdf:li><rdf:li>Old Second</rdf:li></rdf:Bag></photoshop:SupplementalCategories>
            <ext:PersonInImage><rdf:Bag><rdf:li>Keep Person</rdf:li><rdf:li>Another Person</rdf:li></rdf:Bag></ext:PersonInImage>
          </rdf:Description>
        </rdf:RDF>
        </x:xmpmeta>
        """.utf8)
        let tags = try #require(CGImageMetadataCreateFromXMPData(xmp as CFData))
        try writeImage(image, format: .png, date: nil, offset: nil, subsecond: nil, xmp: tags)
        let imageSource = try #require(CGImageSourceCreateWithURL(image as CFURL, nil))
        let readTags = try #require(CGImageSourceCopyMetadataAtIndex(imageSource, 0, nil))
        let readBytes = try #require(CGImageMetadataCreateXMPData(readTags, nil))
        let parsed = try XMPPacket(readBytes as Data)
        #expect(throws: XMPStoreError.self) { _ = try parsed.imageRating() }
        let embeddedXML = try XMLDocument(data: readBytes as Data)
        let categories = try embeddedXML.nodes(forXPath: "//*[local-name()='SupplementalCategories']//*[local-name()='li']")
        #expect(categories.compactMap(\.stringValue) == ["Keep First", "Old Second"])

        let original = try Data(contentsOf: image)
        let patch = XMPPatch(supplementalCategoryEdits: [.second: .set("New Second")])
        let rendered = try #require(try XMPStore.renderCopySidecar(patch, sourceSidecar: sidecar, sourceImage: image))
        #expect(try XMPPacket(rendered).metadata().iptc[.supplementalCategories] == .list(["Keep First", "New Second"]))
        let duplicate = XMPPatch(iptcAppends: [.personsShown: .list(["Keep Person"])])
        #expect(try XMPStore.renderCopySidecar(duplicate, sourceSidecar: sidecar, sourceImage: image) == nil)
        let append = XMPPatch(iptcAppends: [.personsShown: .list(["New Person"])])
        let appended = try #require(try XMPStore.renderCopySidecar(append, sourceSidecar: sidecar, sourceImage: image))
        #expect(try XMPPacket(appended).metadata().iptc[.personsShown] == .list(["Keep Person", "Another Person", "New Person"]))
        #expect(try Data(contentsOf: image) == original)
        #expect(!FileManager.default.fileExists(atPath: sidecar.path))
    }

    @Test func aSidecarAppearingAfterReviewLeavesTheNewDestinationUncreated() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("FrameReviewLateCopyXMP-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let photo = root.appendingPathComponent("Frame.jpg")
        let sidecar = root.appendingPathComponent("Frame.xmp")
        try Data([1]).write(to: photo)
        let operations = try FileOperations(journalURL: root.appendingPathComponent("jobs.sqlite"))
        let preview = try await operations.previewPhotoCopy(
            groups: [PhotoCopyGroup(files: [photo], expectedNoSidecar: sidecar)],
            destination: root, subfolder: "Copies", conflicts: .fail
        )
        try Data([2]).write(to: sidecar)
        await #expect(throws: FileOperationError.self) {
            _ = try await operations.confirmPhotoCopy(preview, after: nil)
        }
        #expect(!FileManager.default.fileExists(atPath: preview.destination.path))
        #expect(try await operations.jobs().isEmpty)
        #expect(try Data(contentsOf: sidecar) == Data([2]))
    }

    @Test(arguments: Transfer.allCases)
    func captureTimeTemplateResolvesEachSourceThroughTheJournal(_ transfer: Transfer) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "FrameReviewCaptureTime-\(UUID())")
        let source = root.appending(path: "source", directoryHint: .isDirectory)
        let destination = root.appending(path: "destination", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let clocked = source.appending(path: "East.jpg")
        let noOffset = source.appending(path: "West.jpg")
        let undated = source.appending(path: "Undated.jpg")
        try writeJPEG(clocked, date: "2026:11:15 13:09:21", offset: "-05:00", subsecond: "084")
        try writeJPEG(noOffset, date: "2026:11:16 05:14:25")
        try writeJPEG(undated, date: nil)
        let originals = [clocked, noOffset, undated]
        let originalImages = try originals.map { try Data(contentsOf: $0) }

        let store = XMPStore()
        let existing = undated.deletingPathExtension().appendingPathExtension("xmp")
        let previous = try await store.read(existing)
        let editorialDate = "2019-04-02"
        _ = try await store.apply(XMPPatch(iptc: [.dateCreated: .set(.text(editorialDate))]),
                                  to: existing, expected: previous.version)
        let originalSidecar = try Data(contentsOf: existing)

        let template = XMPPatch(headline: .set("Transferred"), dateCreatedSource: .captureTime)
        let metadata = originals.map { image in
            PhotoCopyMetadata(image: image, sidecar: image.deletingPathExtension().appendingPathExtension("xmp"), patch: template)
        }
        let journal = root.appending(path: "jobs.sqlite")
        let operations = try FileOperations(journalURL: journal)
        let job: FileJob
        switch transfer {
        case .copy:
            let reviewed = try await operations.previewPhotoCopy(groups: metadata.map {
                PhotoCopyGroup(files: [$0.image], metadata: $0)
            }, destination: destination, conflicts: .fail)
            job = try await operations.confirmPhotoCopy(reviewed, after: nil)
        case .ingest:
            let reviewed = try await operations.previewIngest(groups: metadata.map {
                IngestGroup(files: [$0.image], metadata: $0, sourceRoot: source)
            }, primary: destination)
            job = try await operations.confirmIngest(reviewed)
        }
        let restored = try FileOperations(journalURL: journal)
        let result = try await restored.run(jobID: job.id)
        #expect(result.isComplete)
        #expect(result.completedCount == 6)

        let dates = ["2026-11-15T13:09:21.084-05:00", "2026-11-16T05:14:25", editorialDate]
        for (index, image) in originals.enumerated() {
            let copiedImage = destination.appending(path: image.lastPathComponent)
            let copiedSidecar = copiedImage.deletingPathExtension().appendingPathExtension("xmp")
            let saved = try await store.read(copiedSidecar)
            #expect(saved.metadata.iptc[.dateCreated] == .text(dates[index]))
            #expect(saved.metadata.headline == "Transferred")
            #expect(try Data(contentsOf: copiedImage) == originalImages[index])
            #expect(try Data(contentsOf: image) == originalImages[index])
        }
        #expect(try Data(contentsOf: existing) == originalSidecar)
    }

    @Test(arguments: Transfer.allCases)
    func fixedDateUsesTheEditorialOrCameraClockAndPersistsBirthFallback(_ transfer: Transfer) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "FrameReviewFixedDate-\(UUID())")
        let source = root.appending(path: "Source", directoryHint: .isDirectory)
        let destination = root.appending(path: "Destination", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let editorial = source.appending(path: "Editorial.jpg")
        let camera = source.appending(path: "Camera.jpg")
        let birth = source.appending(path: "Birth.jpg")
        try writeJPEG(editorial, date: "2026:11:15 13:09:21", offset: "-05:00", subsecond: "084")
        try writeJPEG(camera, date: "2026:11:16 05:14:25", subsecond: "0023")
        try writeJPEG(birth, date: nil)
        let birthDate = Date(timeIntervalSince1970: 978_422_645)
        try FileManager.default.setAttributes([.creationDate: birthDate], ofItemAtPath: birth.path)
        let clock = DateFormatter()
        clock.locale = Locale(identifier: "en_US_POSIX")
        clock.timeZone = .current
        clock.dateFormat = "HH:mm:ssxxx"
        let expectedBirthClock = clock.string(from: birthDate)

        let store = XMPStore()
        let editorialSidecar = editorial.deletingPathExtension().appendingPathExtension("xmp")
        let prior = try await store.read(editorialSidecar)
        _ = try await store.apply(
            XMPPatch(iptc: [.dateCreated: .set(.text("2019-04-02T23:59:58.016-03:30"))]),
            to: editorialSidecar, expected: prior.version
        )
        let originals = [editorial, camera, birth, editorialSidecar]
        let originalBytes = try originals.map { try Data(contentsOf: $0) }

        let day = "2032-07-08"
        let journalURL = root.appending(path: "jobs.sqlite")
        let operations = try FileOperations(journalURL: journalURL)
        let reviewed = try await previewTemplatedTransfer(
            transfer, images: [editorial, camera, birth], from: source, to: destination, using: operations,
            patch: XMPPatch(dateCreatedSource: .fixedDay(day))
        )
        #expect(reviewed.names == ["Editorial.jpg", "Editorial.xmp", "Camera.jpg", "Camera.xmp", "Birth.jpg", "Birth.xmp"])
        let job = try await reviewed.confirm()

        let reopened = try FileOperations(journalURL: journalURL)
        let persisted = try #require(try await reopened.jobs().first { $0.id == job.id })
        let birthItem = try #require(persisted.items.first { $0.destination.lastPathComponent == "Birth.xmp" })
        let payload = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(birthItem)) as? [String: Any])
        let prepared = try #require(payload["copyMetadata"] as? [String: Any])
        #expect(prepared["fixedDateBirthClock"] as? String == expectedBirthClock)

        let copied = try await reopened.run(jobID: job.id)
        #expect(copied.isComplete)
        #expect(copied.completedCount == 6)
        let dates = [
            "Editorial.xmp": "\(day)T23:59:58.016-03:30",
            "Camera.xmp": "\(day)T05:14:25.0023",
            "Birth.xmp": "\(day)T\(expectedBirthClock)",
        ]
        for (name, expected) in dates {
            let saved = try await store.read(destination.appending(path: name))
            #expect(saved.metadata.iptc[.dateCreated] == .text(expected))
        }
        for (file, bytes) in zip(originals, originalBytes) {
            #expect(try Data(contentsOf: file) == bytes)
            if file.pathExtension == "jpg" {
                #expect(try Data(contentsOf: destination.appending(path: file.lastPathComponent)) == bytes)
            }
        }
    }

    @Test(arguments: Transfer.allCases)
    func todayKeepsOneLocalDayFromPreviewThroughResumedTransfer(_ transfer: Transfer) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "FrameReviewToday-\(UUID())")
        let source = root.appending(path: "Source", directoryHint: .isDirectory)
        let destination = root.appending(path: "Destination", directoryHint: .isDirectory)
        let newDestination = root.appending(path: "New Destination", directoryHint: .isDirectory)
        for folder in [source, destination, newDestination] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: root) }

        let editorial = source.appending(path: "Editorial.jpg")
        let camera = source.appending(path: "Camera.jpg")
        let birth = source.appending(path: "Birth.jpg")
        try writeJPEG(editorial, date: "2026:11:15 13:09:21", offset: "-05:00")
        try writeJPEG(camera, date: "2026:11:16 05:14:25", subsecond: "0023")
        try writeJPEG(birth, date: nil)
        try FileManager.default.setAttributes(
            [.creationDate: Date(timeIntervalSince1970: 978_422_645)], ofItemAtPath: birth.path
        )
        let store = XMPStore()
        let existingSidecar = editorial.deletingPathExtension().appendingPathExtension("xmp")
        let before = try await store.read(existingSidecar)
        _ = try await store.apply(
            XMPPatch(iptc: [.dateCreated: .set(.text("2019-04-02T23:59:58.016-03:30"))]),
            to: existingSidecar, expected: before.version
        )
        let images = [editorial, camera, birth]
        let originalFiles = images + [existingSidecar]
        let originalBytes = try originalFiles.map { try Data(contentsOf: $0) }

        let newYork = try #require(TimeZone(identifier: "America/New_York"))
        let kathmandu = try #require(TimeZone(identifier: "Asia/Kathmandu"))
        let beforeMidnight = try Date.ISO8601FormatStyle().parse("2031-11-26T04:59:58Z")
        let afterMidnight = try Date.ISO8601FormatStyle().parse("2031-11-26T05:00:02Z")
        let clockReads = OSAllocatedUnfairLock(initialState: 0)
        let templateClock: @Sendable () -> (Date, TimeZone) = {
            clockReads.withLock { reads in
                reads += 1
                return reads == 1 ? (beforeMidnight, newYork) : (afterMidnight, kathmandu)
            }
        }
        let patch = XMPPatch(headline: .set("Daily delivery"), dateCreatedSource: .today)
        let journal = root.appending(path: "jobs.sqlite")
        let firstProcess = try FileOperations(journalURL: journal, templateClock: templateClock) { item, checkpoint in
            if item.destination.lastPathComponent == "Birth.xmp", checkpoint == .afterStageSync {
                throw CocoaError(.fileWriteUnknown)
            }
        }
        let preview = try await previewTemplatedTransfer(
            transfer, images: images, from: source, to: destination, using: firstProcess, patch: patch
        )
        #expect(preview.names == ["Editorial.jpg", "Editorial.xmp", "Camera.jpg", "Camera.xmp", "Birth.jpg", "Birth.xmp"])
        let job = try await preview.confirm()
        let interrupted = try await firstProcess.run(jobID: job.id)
        #expect(interrupted.completedCount == 5)
        #expect(interrupted.failedCount == 1)
        let pending = try #require(interrupted.items.first { $0.destination.lastPathComponent == "Birth.xmp" })
        #expect(pending.verifiedSHA256 == nil)

        let reopened = try FileOperations(journalURL: journal, templateClock: templateClock)
        let recovered = try await reopened.run(jobID: job.id)
        #expect(recovered.isComplete)
        #expect(clockReads.withLock { $0 } == 1)
        let frozenDates = [
            "Editorial.xmp": "2031-11-25T23:59:58.016-03:30",
            "Camera.xmp": "2031-11-25T05:14:25.0023",
            "Birth.xmp": "2031-11-25T03:04:05-05:00",
        ]
        for (name, date) in frozenDates {
            let saved = try await store.read(destination.appending(path: name))
            #expect(saved.metadata.iptc[.dateCreated] == .text(date))
            #expect(saved.metadata.headline == "Daily delivery")
        }

        let next = try await previewTemplatedTransfer(
            transfer, images: images, from: source, to: newDestination, using: reopened, patch: patch
        ).confirm()
        #expect(try await reopened.run(jobID: next.id).isComplete)
        #expect(clockReads.withLock { $0 } == 2)
        let nextBirth = try await store.read(newDestination.appending(path: "Birth.xmp"))
        #expect(nextBirth.metadata.iptc[.dateCreated] == .text("2031-11-26T13:49:05+05:45"))
        #expect(patch.dateCreatedSource == .today)
        #expect(try originalFiles.map { try Data(contentsOf: $0) } == originalBytes)
        #expect(try FileManager.default.contentsOfDirectory(atPath: source.path).sorted() ==
                originalFiles.map(\.lastPathComponent).sorted())
    }

    @Test(arguments: Transfer.allCases)
    func templateVariablesUseEachSourceAndKeepThePreviewCreationDayOnResume(_ transfer: Transfer) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "FrameReviewVariables-\(UUID())")
        let source = root.appending(path: "Source", directoryHint: .isDirectory)
        let destination = root.appending(path: "Destination", directoryHint: .isDirectory)
        let newDestination = root.appending(path: "New Destination", directoryHint: .isDirectory)
        for folder in [source, destination, newDestination] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: root) }

        let camera = source.appending(path: "Camera.jpg")
        let birth = source.appending(path: "Birth.jpg")
        try writeJPEG(camera, date: "2027:03:04 05:14:25", offset: "+05:45")
        try writeJPEG(birth, date: nil)
        let creationTime = try Date.ISO8601FormatStyle().parse("2024-01-02T02:31:00Z")
        try FileManager.default.setAttributes([.creationDate: creationTime], ofItemAtPath: birth.path)

        let store = XMPStore()
        let images = [camera, birth]
        let sidecars = images.map { $0.deletingPathExtension().appendingPathExtension("xmp") }
        for (sidecar, country) in zip(sidecars, ["Canada", "France"]) {
            let prior = try await store.read(sidecar)
            _ = try await store.apply(
                XMPPatch(iptc: [
                    .city: .set(.text("Previous city")),
                    .country: .set(.text(country)),
                    .dateCreated: .set(.text("2019-04-02T23:59:58-03:30")),
                ]), to: sidecar, expected: prior.version
            )
        }
        let originalFiles = images + sidecars
        let originalBytes = try originalFiles.map { try Data(contentsOf: $0) }

        let kathmandu = try #require(TimeZone(identifier: "Asia/Kathmandu"))
        let newYork = try #require(TimeZone(identifier: "America/New_York"))
        let clockReads = OSAllocatedUnfairLock(initialState: 0)
        let templateClock: @Sendable () -> (Date, TimeZone) = {
            clockReads.withLock { reads in
                reads += 1
                return (creationTime, reads == 1 ? kathmandu : newYork)
            }
        }
        let patch = XMPPatch(
            caption: .set("{city}, {country} ({loc})"),
            headline: .set("{yr4}{mn0}{day0} {evnt} {filenamebase:0,3:UC}"),
            copyright: .set("©{year4} Example"),
            iptc: [
                .city: .set(.text("Template city")),
                .sublocation: .set(.text("North stand")),
                .event: .set(.text("Soccer")),
            ],
            dateCreatedSource: .fixedDay("2031-12-31"),
            templateVariableStyle: .photoMechanic
        )
        let journal = root.appending(path: "jobs.sqlite")
        let firstProcess = try FileOperations(journalURL: journal, templateClock: templateClock) { item, checkpoint in
            if item.destination.lastPathComponent == "Birth.xmp", checkpoint == .afterStageSync {
                throw CocoaError(.fileWriteUnknown)
            }
        }
        let preview = try await previewTemplatedTransfer(
            transfer, images: images, from: source, to: destination, using: firstProcess, patch: patch
        )
        #expect(preview.names == ["Camera.jpg", "Camera.xmp", "Birth.jpg", "Birth.xmp"])
        let job = try await preview.confirm()
        let interrupted = try await firstProcess.run(jobID: job.id)
        #expect(interrupted.completedCount == 3)
        #expect(interrupted.failedCount == 1)
        let failed = try #require(interrupted.items.first { $0.destination.lastPathComponent == "Birth.xmp" })
        #expect(failed.verifiedSHA256 == nil)

        let reopened = try FileOperations(journalURL: journal, templateClock: templateClock)
        let persisted = try #require(try await reopened.jobs().first { $0.id == job.id })
        let savedPlan = try #require(persisted.items.first { $0.destination.lastPathComponent == "Birth.xmp" })
        let payload = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(savedPlan)) as? [String: Any])
        let prepared = try #require(payload["copyMetadata"] as? [String: Any])
        #expect(prepared["variableCaptureDayFallback"] as? String == "2024-01-02")
        #expect(try await reopened.run(jobID: job.id).isComplete)
        #expect(clockReads.withLock { $0 } == 1)

        let cameraXMP = try await store.read(destination.appending(path: "Camera.xmp"))
        #expect(cameraXMP.metadata.headline == "20270304 Soccer CAM")
        #expect(cameraXMP.metadata.caption == "Template city, Canada (North stand)")
        #expect(cameraXMP.metadata.copyright == "©2027 Example")
        let birthXMP = try await store.read(destination.appending(path: "Birth.xmp"))
        #expect(birthXMP.metadata.headline == "20240102 Soccer BIR")
        #expect(birthXMP.metadata.caption == "Template city, France (North stand)")
        #expect(birthXMP.metadata.copyright == "©2024 Example")
        #expect(birthXMP.metadata.iptc[.dateCreated] == .text("2031-12-31T23:59:58-03:30"))

        let next = try await previewTemplatedTransfer(
            transfer, images: [birth], from: source, to: newDestination, using: reopened, patch: patch
        ).confirm()
        #expect(try await reopened.run(jobID: next.id).isComplete)
        #expect(clockReads.withLock { $0 } == 2)
        let nextBirth = try await store.read(newDestination.appending(path: "Birth.xmp"))
        #expect(nextBirth.metadata.headline == "20240101 Soccer BIR")
        #expect(try originalFiles.map { try Data(contentsOf: $0) } == originalBytes)
        for (image, bytes) in zip(images, originalBytes) {
            #expect(try Data(contentsOf: destination.appending(path: image.lastPathComponent)) == bytes)
        }
    }

    @Test(arguments: Transfer.allCases)
    func containerCaptureClockAppliesToNewTransfersAndPreservesAcceptedLegacyOutput(_ transfer: Transfer) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "FrameReviewContainerClock-\(UUID())")
        let source = root.appending(path: "Source", directoryHint: .isDirectory)
        let destination = root.appending(path: "Destination", directoryHint: .isDirectory)
        let legacyDestination = root.appending(path: "Legacy Destination", directoryHint: .isDirectory)
        for folder in [source, destination, legacyDestination] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: root) }

        let image = source.appending(path: "Camera.heic")
        let sourceSidecar = source.appending(path: "Camera.xmp")
        try writeImage(image, format: .heic, date: "2024:02:29 23:02:57", offset: "+05:45", subsecond: "0070")
        let creationTime = try Date.ISO8601FormatStyle().parse("2001-01-02T02:31:00Z")
        try FileManager.default.setAttributes([.creationDate: creationTime], ofItemAtPath: image.path)
        let originalImage = try Data(contentsOf: image)
        let patch = XMPPatch(headline: .set("{year4}{month0}{day0}"), dateCreatedSource: .captureTime,
                             templateVariableStyle: .photoMechanic)
        let journal = root.appending(path: "jobs.sqlite")
        let operations = try FileOperations(journalURL: journal, templateClock: { (creationTime, .gmt) })

        let preview = try await previewTemplatedTransfer(
            transfer, images: [image], from: source, to: destination, using: operations, patch: patch
        )
        #expect(preview.names == ["Camera.heic", "Camera.xmp"])
        let job = try await preview.confirm()
        let legacyJob = try await previewTemplatedTransfer(
            transfer, images: [image], from: source, to: legacyDestination, using: operations, patch: patch
        ).confirm()
        let legacyItem = try #require(legacyJob.items.first { $0.destination.pathExtension == "xmp" })
        let legacyOutput = try XMPStore.renderCopySidecar(
            patch, sourceSidecar: sourceSidecar, sourceImage: image, variableCaptureDayFallback: "2001-01-02",
            metadataReaderVersion: .original
        )
        let legacyBytes = try #require(legacyOutput)
        try restoreLegacyRecipe(legacyItem.id, output: legacyBytes, in: journal)

        let reopened = try FileOperations(journalURL: journal, templateClock: { (creationTime, .gmt) })
        #expect(try await reopened.run(jobID: job.id).isComplete)
        #expect(try await reopened.run(jobID: legacyJob.id).isComplete)
        let store = XMPStore()
        let saved = try await store.read(destination.appending(path: "Camera.xmp"))
        #expect(saved.metadata.headline == "20240229")
        #expect(saved.metadata.iptc[.dateCreated] == .text("2024-02-29T23:02:57.0070+05:45"))
        let legacySidecar = legacyDestination.appending(path: "Camera.xmp")
        #expect(try Data(contentsOf: legacySidecar) == legacyBytes)
        let previous = try await store.read(legacySidecar)
        #expect(previous.metadata.headline == "20010102")
        #expect(previous.metadata.iptc[.dateCreated] == nil)
        #expect(!FileManager.default.fileExists(atPath: sourceSidecar.path))
        for folder in [source, destination, legacyDestination] {
            #expect(try Data(contentsOf: folder.appending(path: "Camera.heic")) == originalImage)
        }
    }

    @Test(arguments: Transfer.allCases)
    func captureOnlyWithoutCameraTimeCopiesOnlyExistingFiles(_ transfer: Transfer) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "FrameReviewCaptureOnly-\(UUID())")
        let source = root.appending(path: "source", directoryHint: .isDirectory)
        let destination = root.appending(path: "destination", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let unpaired = source.appending(path: "Unpaired.jpg")
        let paired = source.appending(path: "Paired.jpg")
        let dated = source.appending(path: "Dated.jpg")
        try writeJPEG(unpaired, date: nil)
        try writeJPEG(paired, date: nil)
        try writeJPEG(dated, date: "2026:11:15 13:09:21", offset: "-05:00")
        let store = XMPStore()
        let existing = paired.deletingPathExtension().appendingPathExtension("xmp")
        let initial = try await store.read(existing)
        _ = try await store.apply(XMPPatch(headline: .set("Keep this")), to: existing, expected: initial.version)
        let inputFiles = [unpaired, paired, existing, dated]
        let originals = try inputFiles.map { try Data(contentsOf: $0) }
        let operations = try FileOperations(journalURL: root.appending(path: "jobs.sqlite"))
        let preview = try await previewTemplatedTransfer(
            transfer, images: [unpaired, paired, dated], from: source, to: destination, using: operations
        )

        #expect(preview.names == ["Unpaired.jpg", "Paired.jpg", "Paired.xmp", "Dated.jpg", "Dated.xmp"])
        let job = try await preview.confirm()
        let copied = try await operations.run(jobID: job.id)
        #expect(copied.isComplete)
        #expect(copied.completedCount == 5)
        #expect(!FileManager.default.fileExists(atPath: destination.appending(path: "Unpaired.xmp").path))
        let date = try await store.read(destination.appending(path: "Dated.xmp"))
        #expect(date.metadata.iptc[.dateCreated] == .text("2026-11-15T13:09:21-05:00"))
        for (file, bytes) in zip(inputFiles, originals) {
            #expect(try Data(contentsOf: file) == bytes)
            #expect(try Data(contentsOf: destination.appending(path: file.lastPathComponent)) == bytes)
        }
    }

    @Test(arguments: [false, true])
    func plainCopyRechecksAbsentSidecarAtPublication(paired: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "FrameReviewPlainCopyLateXMP-\(UUID())")
        let source = root.appending(path: "Source", directoryHint: .isDirectory)
        let destination = root.appending(path: "Destination", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let image = source.appending(path: "Frame.JPG")
        let sidecar = source.appending(path: "Frame.xmp")
        let raw = source.appending(path: "Frame.ARW")
        try writeJPEG(image, date: nil)
        if paired { try Data([1, 2, 3]).write(to: raw) }
        let lateBytes = Data("late review metadata".utf8)
        let journal = root.appending(path: "jobs.sqlite")
        let planner = try FileOperations(journalURL: journal)
        let group = PhotoCopyGroup(files: paired ? [raw, image] : [image], expectedNoSidecar: sidecar)
        let preview = try await planner.previewPhotoCopy(groups: [group], destination: destination, conflicts: .fail)
        let job = try await planner.confirmPhotoCopy(preview, after: nil)

        let reopened = try FileOperations(journalURL: journal) { _, step in
            if step == .beforePublish { try lateBytes.write(to: sidecar, options: .atomic) }
        }
        let result = try await reopened.run(jobID: job.id)
        #expect(result.completedCount == 0)
        #expect(result.failedCount == (paired ? 2 : 1))
        #expect(result.items.allSatisfy { $0.error == FileOperationError.changed(sidecar).localizedDescription })
        #expect(try FileManager.default.contentsOfDirectory(atPath: destination.path).allSatisfy { $0.hasPrefix(".") })
        #expect(try Data(contentsOf: sidecar) == lateBytes)
    }

    @Test(arguments: Transfer.allCases)
    func captureOnlyGuardsAgainstASidecarAppearingAfterPreviewAndAfterReopen(_ transfer: Transfer) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "FrameReviewCaptureOnlyLateXMP-\(UUID())")
        let source = root.appending(path: "source", directoryHint: .isDirectory)
        let destination = root.appending(path: "destination", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let photo = source.appending(path: "Frame.jpg")
        let sidecar = source.appending(path: "Frame.xmp")
        try writeJPEG(photo, date: nil)
        let journal = root.appending(path: "jobs.sqlite")
        let operations = try FileOperations(journalURL: journal)
        let reviewed = try await previewTemplatedTransfer(transfer, images: [photo], from: source, to: destination,
                                                     using: operations, subfolder: "Copies")
        try Data("late sidecar".utf8).write(to: sidecar)
        let previewError = await #expect(throws: FileOperationError.self) { _ = try await reviewed.confirm() }
        guard case .changed(let changed) = previewError else { Issue.record("Expected source-sidecar conflict"); return }
        #expect(changed.resolvingSymlinksInPath() == sidecar.resolvingSymlinksInPath())
        #expect(!FileManager.default.fileExists(atPath: destination.appending(path: "Copies").path))
        #expect(try await operations.jobs().isEmpty)

        try FileManager.default.removeItem(at: sidecar)
        let ready = try await previewTemplatedTransfer(transfer, images: [photo], from: source, to: destination,
                                                  using: operations)
        let job = try await ready.confirm()
        let lateBytes = Data("later sidecar".utf8)
        try lateBytes.write(to: sidecar)

        let reopened = try FileOperations(journalURL: journal)
        let blocked = try await reopened.run(jobID: job.id)
        #expect(blocked.failedCount == 1)
        #expect(blocked.completedCount == 0)
        #expect(blocked.items.first?.error == FileOperationError.changed(sidecar).localizedDescription)
        #expect(!FileManager.default.fileExists(atPath: destination.appending(path: "Frame.jpg").path))
        #expect(!FileManager.default.fileExists(atPath: destination.appending(path: "Frame.xmp").path))
        #expect(try Data(contentsOf: sidecar) == lateBytes)

        try FileManager.default.removeItem(at: sidecar)
        let interrupted = try FileOperations(journalURL: journal) { _, checkpoint in
            if checkpoint == .beforePublish { try lateBytes.write(to: sidecar) }
        }
        let staged = try await interrupted.run(jobID: job.id)
        #expect(staged.failedCount == 1)
        #expect(staged.items.first?.verifiedSHA256 != nil)
        #expect(!FileManager.default.fileExists(atPath: destination.appending(path: "Frame.jpg").path))

        try FileManager.default.removeItem(at: sidecar)
        let resumed = try await reopened.run(jobID: job.id)
        #expect(resumed.isComplete)
        #expect(resumed.completedCount == 1)
        #expect(try Data(contentsOf: destination.appending(path: "Frame.jpg")) == Data(contentsOf: photo))
    }

    @Test(arguments: Transfer.allCases)
    func editorialAndShortDatesKeepReviewedFallbacksWhenTransferReopens(_ transfer: Transfer) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "FrameReviewEditorialVariables-\(UUID())")
        let source = root.appending(path: "Source", directoryHint: .isDirectory)
        let destination = root.appending(path: "Destination", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let desk = source.appending(path: "Desk.jpg")
        let exif = source.appending(path: "EXIF.jpg")
        let birth = source.appending(path: "Birth.jpg")
        try writeJPEG(desk, date: "2026:11:25 20:30:00")
        try writeJPEG(exif, date: "2026:11:25 20:30:00")
        try writeJPEG(birth, date: nil)
        let instant = try Date.ISO8601FormatStyle().parse("2003-07-04T23:15:17Z")
        try FileManager.default.setAttributes([.creationDate: instant], ofItemAtPath: birth.path)

        let deskXMP = desk.deletingPathExtension().appendingPathExtension("xmp")
        let store = XMPStore()
        _ = try await store.apply(
            XMPPatch(iptc: [.city: .set(.text("Cambridge")), .stateOrProvince: .set(.text("Massachusetts")),
                            .dateCreated: .set(.text("2022-02-13T08:04:05-08:00"))]),
            to: deskXMP, expected: try await store.read(deskXMP).version
        )
        let originals = try [desk, exif, birth, deskXMP].map { try Data(contentsOf: $0) }
        let patch = XMPPatch(
            caption: .set("{city:UC}/{city:0:UC}/{province:0:lc} | {iptcmonthname} {iptcday0} {iptcyear4} | {date}"),
            iptc: [.instructions: .set(.text("File: {filenamebase}; date: {iptcdate}"))],
            templateVariableStyle: .photoMechanic
        )
        let newYork = try #require(TimeZone(identifier: "America/New_York"))
        let kathmandu = try #require(TimeZone(identifier: "Asia/Kathmandu"))
        let journal = root.appending(path: "jobs.sqlite")
        let planning = try FileOperations(journalURL: journal, templateClock: { (instant, newYork) })
        let preview = try await previewTemplatedTransfer(transfer, images: [desk, exif, birth], from: source,
                                                        to: destination, using: planning, patch: patch)
        let accepted = try await preview.confirm()
        let reopened = try FileOperations(journalURL: journal, templateClock: { (instant, kathmandu) })
        let complete = try await reopened.run(jobID: accepted.id)
        try #require(complete.isComplete)
        let exifShort = try #require(XMPDateCreatedSource.shortCaptureDay("2026-11-25"))
        let birthShort = try #require(XMPDateCreatedSource.shortCaptureDay("2003-07-04"))
        let expected = [
            ("Desk", "Cambridge/CAMBRIDGE/massachusetts | February 13 2022 | " + exifShort, "20220213"),
            ("EXIF", "// | November 25 2026 | " + exifShort, "20261125"),
            ("Birth", "// | July 04 2003 | " + birthShort, "20030704"),
        ]
        for (name, caption, date) in expected {
            let written = try await store.read(destination.appending(path: name + ".xmp")).metadata
            #expect(written.caption == caption)
            #expect(written.iptc[.instructions] == .text("File: \(name); date: \(date)"))
        }
        #expect(try [desk, exif, birth, deskXMP].map { try Data(contentsOf: $0) } == originals)
    }

    @Test func editorialVariablesUseTheDateSetByTheTemplateAndPreserveTheCaptureDay() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "FrameReviewFixedVariables-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let image = root.appending(path: "Desk.jpg")
        let sidecar = root.appending(path: "Desk.xmp")
        let written = root.appending(path: "Rendered.xmp")
        try writeJPEG(image, date: "2026:11:25 20:30:00")
        let patch = XMPPatch(
            caption: .set("{state:0:PC} {iptcmonthname:0:UC} {iptcmonthname3} {iptcday} {iptcyear2}/{iptcyear4}; {day0}"),
            iptc: [.stateOrProvince: .set(.text("rhode ISLAND"))], dateCreatedSource: .fixedDay("2041-05-01"),
            templateVariableStyle: .photoMechanic
        )
        let result = try #require(try XMPStore.renderCopySidecar(patch, sourceSidecar: sidecar, sourceImage: image))
        try result.write(to: written)
        let metadata = try await XMPStore().read(written).metadata
        #expect(metadata.caption == "Rhode Island MAY May 1 41/2041; 25")
        #expect(metadata.iptc[.dateCreated] == .text("2041-05-01T20:30:00"))
    }

    private func previewTemplatedTransfer(
        _ transfer: Transfer, images: [URL], from source: URL, to destination: URL,
        using operations: FileOperations, subfolder: String? = nil,
        patch: XMPPatch = XMPPatch(dateCreatedSource: .captureTime)
    ) async throws -> (names: [String], confirm: () async throws -> FileJob) {
        let metadata = images.map { image in
            PhotoCopyMetadata(image: image, sidecar: image.deletingPathExtension().appendingPathExtension("xmp"), patch: patch)
        }
        switch transfer {
        case .copy:
            let preview = try await operations.previewPhotoCopy(
                groups: metadata.map { PhotoCopyGroup(files: [$0.image], metadata: $0) },
                destination: destination, subfolder: subfolder, conflicts: .fail
            )
            return (preview.items.map(\.destination.lastPathComponent), {
                try await operations.confirmPhotoCopy(preview, after: nil)
            })
        case .ingest:
            let preview = try await operations.previewIngest(groups: metadata.map {
                IngestGroup(files: [$0.image], relativeDirectory: subfolder.map { [$0] } ?? [],
                            metadata: $0, sourceRoot: source)
            }, primary: destination)
            return (preview.items.map(\.destination.lastPathComponent), { try await operations.confirmIngest(preview) })
        }
    }

    private func restoreLegacyRecipe(_ itemID: UUID, output: Data, in journal: URL) throws {
        var connection: OpaquePointer?
        let status = sqlite3_open_v2(journal.path, &connection, SQLITE_OPEN_READWRITE, nil)
        defer { sqlite3_close(connection) }
        try #require(status == SQLITE_OK)
        let digest = SHA256.hash(data: output).map { String(format: "%02x", $0) }.joined()
        let sql = """
            UPDATE file_job_items
            SET payload = CAST(json_remove(json_set(CAST(payload AS TEXT),
                    '$.copyMetadata.plannedDigest', '\(digest)', '$.copyMetadata.plannedByteCount', \(output.count)),
                    '$.copyMetadata.readsContainerMetadata', '$.copyMetadata.metadataReaderVersion') AS BLOB)
            WHERE id = '\(itemID.uuidString)'
            """
        try #require(sqlite3_exec(connection, sql, nil, nil, nil) == SQLITE_OK)
        try #require(sqlite3_changes(connection) == 1)
    }

    private func writeJPEG(_ url: URL, date: String?, offset: String? = nil, subsecond: String? = nil) throws {
        try writeImage(url, format: .jpeg, date: date, offset: offset, subsecond: subsecond)
    }

    private func writeImage(
        _ url: URL, format: UTType, date: String?, offset: String?, subsecond: String?, xmp: CGImageMetadata? = nil
    ) throws {
        let dimension = format == .heic ? 32 : 8
        let context = try #require(CGContext(data: nil, width: dimension, height: dimension, bitsPerComponent: 8, bytesPerRow: 0,
                                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let image = try #require(context.makeImage())
        let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, format.identifier as CFString, 1, nil))
        var exif: [String: String] = [:]
        exif[kCGImagePropertyExifDateTimeOriginal as String] = date
        exif[kCGImagePropertyExifOffsetTimeOriginal as String] = offset
        exif[kCGImagePropertyExifSubsecTimeOriginal as String] = subsecond
        let properties = [kCGImagePropertyExifDictionary as String: exif] as CFDictionary
        if let xmp {
            CGImageDestinationAddImageAndMetadata(destination, image, xmp, properties)
        } else {
            CGImageDestinationAddImage(destination, image, properties)
        }
        try #require(CGImageDestinationFinalize(destination))
    }

    enum Transfer: CaseIterable {
        case copy, ingest
    }
}
