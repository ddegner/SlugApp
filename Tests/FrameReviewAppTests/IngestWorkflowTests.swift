import AppKit
import Dispatch
import Foundation
import ImageIO
import os
import Testing
import UniformTypeIdentifiers
@testable import FrameReviewApp
@testable import FrameReviewCore

@MainActor
struct IngestWorkflowTests {
    @Test(arguments: [false, true])
    func locationPreviewRechecksSavedPlaceAfterManualOverrideChanges(legacy: Bool) throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let workspace = testWorkspace(supportDirectory: fixture.root)
        workspace.preferences.automaticLocationLookupEnabled = true
        let draft = IngestDraft()
        workspace.transferWorkflow.draft = draft
        draft.ingestOptions.metadata.geocodesPhotoMechanicLocations = legacy
        let point = try #require(GPSCoordinate(latitude: 42.375, longitude: -71.125))
        let report = CaptureGPSReport(availability: .embedded, coordinate: point, hasExistingLocation: true,
                                     hasExistingCity: true, existingLocationCreated: nil, existingLegacyLocation: [.city: "Boston"],
                                     hasConflictingLocations: false, canReadExistingLocation: true)
        let file = PhotoFile(url: fixture.root.appending(path: "Example.JPG"), kind: .raster, fileState: stat())
        let capture = PhotoCapture(id: "Example", files: [file], directory: fixture.root, storageStem: "Example",
                                   hasAmbiguousCompanions: false)
        var source = IngestSourceEntry(lease: FolderLease(fixture.root))
        source.captures = [capture]
        source.gpsReports = [capture.id: report]
        draft.ingestSources = [source]
        draft.ingestLocationOverrides.update(.city, .text("Cambridge"))
        let place = OfflinePlace(country: "United States", countryCode: "US", region: "Massachusetts", city: "Cambridge")
        let result = IngestPlaceResults(includesCityLookup: true, places: [point: place])
        draft.ingestGPSResult = result
        let initial = workspace.ingestMetadataRules(for: draft).preparation
        draft.ingestLocationExamples = result.examples(from: [source], metadata: initial)
        #expect(draft.ingestLocationExamples.stateOrProvince == ["Massachusetts"])
        for checked in [false, true] {
            workspace.editIngestLocation(.city, .include(checked), in: draft)
            let metadata = workspace.ingestMetadataRules(for: draft).preparation
            #expect(metadata.gpsFields == initial.gpsFields)
            #expect(draft.ingestGPSResult?.startedAt == result.startedAt)
            #expect(draft.ingestGPSLookup == nil)
            var summary = IngestLocationSummary()
            let output = try metadata.prepare(capture, run: .init(slug: ""), sequence: nil, report: report,
                                              locations: result, summary: &summary)
            let state = output.patch?.captureTemplateContext?.locationValue(
                for: .stateOrProvince, replacement: nil, replacementPlace: nil)
            #expect(state == (checked ? "Massachusetts" : nil))
            #expect(draft.ingestLocationExamples.stateOrProvince.first == state)
            #expect(draft.ingestLocationExamples.matches[.stateOrProvince, default: 0] == (checked ? 1 : 0))
        }
    }

    @Test func filteredInventoryAndGPSStatusFollowSourceAndRouteChanges() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let draft = IngestDraft()
        let file = PhotoFile(url: fixture.root.appending(path: "Frame.JPG"), kind: .raster, fileState: stat())
        let capture = PhotoCapture(id: "Frame", files: [file], directory: fixture.root, storageStem: "Frame",
                                   hasAmbiguousCompanions: false)
        var source = IngestSourceEntry(lease: FolderLease(fixture.root))
        source.captures = [capture]
        draft.ingestSources = [source]
        #expect(draft.ingestGPSAvailability == .unchecked)
        draft.ingestSources[0].gpsReports[capture.id] = CaptureGPSReport(
            availability: .embedded, coordinate: GPSCoordinate(latitude: 42, longitude: -71),
            hasExistingLocation: false, hasExistingCity: false, existingLocationCreated: nil,
            existingLegacyLocation: [:], hasConflictingLocations: false, canReadExistingLocation: true)
        #expect(draft.ingestGPSAvailability == .available)
        draft.ingestOptions.incremental = true
        #expect(draft.ingestGPSAvailability == .checking)
        let route = try #require(draft.ingestHistoryRoute)
        draft.ingestSources[0].history = .init(route: route, entries: [capture.id: .init(receipt: nil, match: .completed)])
        #expect(draft.incomingIngestSources.first?.captures.isEmpty == true)
        #expect(draft.ingestGPSAvailability == .unavailable)
        draft.ingestSources[0].history = .init(route: route, entries: [
            capture.id: .init(receipt: nil, match: .incomplete(jobID: UUID()))
        ])
        #expect(draft.incomingIngestSources.first?.captures == [capture])
        #expect(draft.ingestGPSAvailability == .available)
        draft.primary = FolderLease(fixture.destination)
        #expect(draft.ingestGPSAvailability == .checking)
        #expect(draft.incomingIngestSources.isEmpty)
        draft.ingestOptions.incremental = false
        #expect(draft.incomingIngestSources.first?.captures == [capture])
        #expect(draft.ingestGPSAvailability == .available)
        draft.ingestSources.removeAll()
        #expect(draft.ingestGPSAvailability == .noSources)
    }

    @Test func enablingCityReusesCountryAndRegionLookupForTheSamePhotos() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let workspace = testWorkspace(supportDirectory: fixture.root)
        workspace.preferences.automaticLocationLookupEnabled = true
        let draft = IngestDraft()
        workspace.transferWorkflow.draft = draft
        defer { workspace.cancelTransferDraft(draft) }
        let card = try fixture.folder("Card")
        let point = try #require(GPSCoordinate(latitude: 42.375, longitude: -71.125))
        try writeDatedJPEG(to: card.appending(path: "Photo.JPG"), gps: point)
        let source = try await Workspace.scanIngestSource(FolderLease(card), id: UUID(), includesGPS: true)
        draft.ingestSources = [source]
        draft.ingestLocationOverrides.update(.city, .include(false))
        let coordinate = try #require(source.gpsReports.values.first?.coordinate)
        let place = OfflinePlace(country: "Test country", countryCode: "XX", region: "Test region", city: "Test city")
        draft.ingestGPSResult = IngestPlaceResults(includesCityLookup: false, places: [coordinate: place])
        workspace.editIngestLocation(.city, .automatic(true), in: draft)
        await draft.ingestGPSLookup?.value
        #expect(draft.ingestLocationExamples.city == ["Test city"])
        #expect(draft.ingestLocationExamples.stateOrProvince == ["Test region"])
        #expect(draft.ingestLocationExamples.country == ["Test country"])
        let lookup = try #require(draft.ingestGPSResult)
        workspace.editIngestLocation(.country, .include(false), in: draft)
        #expect(draft.ingestLocationExamples.country.isEmpty)
        #expect(draft.ingestLocationExamples.city == ["Test city"])
        #expect(draft.ingestGPSLookup == nil)
        #expect(draft.ingestGPSResult?.startedAt == lookup.startedAt)
    }

    @Test func metadataEditsLeaveCapacityChecksAndGPSResultsAlone() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let workspace = testWorkspace(supportDirectory: fixture.root)
        workspace.preferences.automaticLocationLookupEnabled = true
        let draft = IngestDraft()
        workspace.transferWorkflow.draft = draft
        draft.primary = FolderLease(fixture.destination)
        defer { workspace.cancelTransferDraft(draft) }
        let result = IngestPlaceResults(includesCityLookup: true)
        draft.ingestGPSResult = result
        workspace.checkIngestDestinations(draft)
        let original = try #require(draft.ingestDestinationCheck)
        var options = draft.ingestOptions
        options.metadata.editTemplateText("A caption", for: .caption)
        workspace.setIngestOptions(options, in: draft)
        workspace.editIngestLocation(.city, .text("Boston"), in: draft)
        #expect(draft.ingestDestinationCheck == original)
        #expect(!original.isCancelled)
        #expect(draft.ingestGPSResult?.startedAt == result.startedAt)
        options = draft.ingestOptions
        options.filenamePattern = "{slug}_{sequence}"
        workspace.setIngestOptions(options, in: draft)
        #expect(original.isCancelled)
        #expect(draft.ingestDestinationCheck != nil)
        #expect(draft.ingestGPSResult?.startedAt == result.startedAt)
        workspace.saveIngestCreatorDefaults(CaptionTemplate(credit: "Desk"), fields: [.common(.credit)])
        #expect(workspace.ingestMetadataRules(for: draft).preparation.patch.credit == .set("Desk"))
        #expect(draft.ingestGPSResult?.startedAt == result.startedAt)
        let namingCheck = try #require(draft.ingestDestinationCheck)
        workspace.addIngestDestination(FolderLease(try fixture.folder("New")), name: "New", to: draft)
        #expect(namingCheck.isCancelled)
        #expect(draft.ingestDestinationCheck != nil)
        #expect(draft.ingestGPSResult?.startedAt == result.startedAt)
    }

    @Test func importedCaptureDateKeepsItsMeaningAlongsideNativeCreatorDefaults() throws {
        let imported = try CaptionTemplate(importing: XMPPatch(caption: .set("{date}"), templateVariableStyle: .photoMechanic))
        var defaults = CaptionTemplate()
        defaults.editTemplateIPTC(.text("{date}"), for: .instructions)
        let rules = IngestMetadataRules(assignment: imported, defaults: defaults, locations: .init())
        #expect(rules.preparation.patch.caption == .set("{shot}"))
        #expect(rules.preparation.patch.iptc[.instructions] == .set(.text("{date}")))
        #expect(rules.preparation.requiredVariables == ["date"])
        #expect(imported.xmpPatch.caption == .set("{date}"))
    }

    @Test func oneSavedTemplateUsesTheSameCaptureFactsInEveryWorkflow() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let copies = try fixture.folder("Copies")
        try writeDatedJPEG(to: fixture.review.appending(path: "Structured.JPG"))
        try writeDatedJPEG(to: fixture.review.appending(path: "Legacy.JPG"), capturedAt: "2023:03:01 01:02:03")
        let cleared = fixture.review.appending(path: "Cleared.JPG")
        try writeDatedJPEG(to: cleared)
        _ = try fixture.write("Structured.CR2", under: fixture.review, contents: "RAW without a camera clock")

        let store = XMPStore()
        let clearedImage = try #require(PhotoFile(url: cleared, kind: .raster))
        let clearedVersion = try await store.readJPEG(clearedImage).version
        _ = try await store.embedJPEG(XMPPatch(iptc: [.city: .set(.text("Earlier embedded city"))]), in: clearedImage,
                                      expected: clearedVersion)
        let shown = IPTCValue.records([IPTCRecord(fields: [.locationCity: .text("City shown")])])
        let structured = IPTCValue.records([IPTCRecord(fields: [.locationCity: .text("Cambridge"), .locationCountry: .text("US")])])
        for (name, values) in [
            ("Structured", [IPTCField.locationCreated: XMPChange.set(structured), .city: .set(.text("Old legacy city"))]),
            ("Legacy", [.city: .set(.text("Providence")), .country: .set(.text("US"))]),
            ("Cleared", [.city: .set(.text(""))]),
        ] {
            let sidecar = fixture.review.appending(path: name + ".xmp")
            let snapshot = try await store.read(sidecar)
            var fields = values
            fields[.locationsShown] = .set(shown)
            _ = try await store.apply(XMPPatch(iptc: fields), to: sidecar, expected: snapshot.version)
        }

        let (workspace, originals) = try await fixture.open()
        defer { workspace.tabs.forEach(workspace.close) }
        workspace.preferences.automaticLocationLookupEnabled = false
        workspace.preferences.metadataWriteMode = .sidecarAndJPEG
        var template = CaptionTemplate(caption: "{city}|{state}|{country}|{capturedate}")
        template.editTemplateText("Desk", for: .credit)
        template.editTemplateIPTC(.text("{credit}"), for: .stateOrProvince)
        template.clearIngestField(.iptc(.country))
        template.keepIncomingInIngest(true, for: .iptc(.city))
        let preset = try workspace.saveNamedCaptionTemplate(template, named: "Shared assignment")

        workspace.selectAll()
        workspace.beginCopyPhotos()
        let copy = try #require(workspace.copyDraft)
        workspace.setCopyPhotoOptions(.init(destination: .chooseEachTime, applyTemplate: true, captionTemplateID: preset.id), for: copy)
        copy.primary = FolderLease(copies)
        await (try #require(workspace.previewTransfer(copy))).value
        await (try #require(workspace.commitTransfer(copy), Comment(rawValue: copy.error ?? "Copy review unavailable"))).value
        await workspace.transferTask?.value
        #expect(workspace.currentJob?.isComplete == true)

        workspace.beginIngest()
        let ingest = try #require(workspace.ingestDraft)
        ingest.primary = FolderLease(fixture.destination)
        #expect(workspace.loadIngestTemplate(.named(preset.id), in: ingest))
        workspace.addIngestFolders([FolderLease(fixture.review)], to: ingest)
        for scan in ingest.ingestScans.values { await scan.value }
        await (try #require(workspace.startIngest(ingest))).value
        await workspace.transferTask?.value
        #expect(workspace.currentJob?.isComplete == true)

        workspace.folderTabs.activate(originals.id)
        workspace.selectAll()
        let batch = try workspace.startBatchTemplate(preset.template)
        await batch.waitForCompletion()
        #expect(batch.result?.isSuccessful == true)

        for folder in [copies, fixture.destination, fixture.review] {
            for (stem, city, day) in [("Structured", "Cambridge", "2024-02-29"), ("Legacy", "Providence", "2023-03-01"),
                                      ("Cleared", "", "2024-02-29")] {
                let sidecar = try await store.read(folder.appending(path: stem + ".xmp")).metadata
                let jpeg = try await store.readEmbedded(folder.appending(path: stem + ".JPG"))
                for metadata in [sidecar, jpeg] {
                    #expect(metadata.caption == "\(city)|Desk||\(day)")
                    #expect(metadata.iptc[.stateOrProvince] == .text("Desk"))
                    #expect(metadata.iptc[.locationCreated]?.capturePlaceText(.locationCountry) == nil)
                }
                #expect(sidecar.iptc[.locationsShown] == shown)
            }
        }
    }

    @Test(arguments: [true, false])
    func savedGPSRulesRunOnlyWhenLocationSettingsPermit(lookupAllowed: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let copies = try fixture.folder("Copies")
        let coordinate = try #require(GPSCoordinate(latitude: 42.375, longitude: -71.125))
        try writeDatedJPEG(to: fixture.review.appending(path: "GPS.JPG"), gps: coordinate)
        try writeDatedJPEG(to: fixture.review.appending(path: "NoGPS.JPG"))
        let (workspace, _) = try await fixture.open()
        defer { workspace.tabs.forEach(workspace.close) }
        workspace.preferences.metadataWriteMode = .sidecar
        workspace.setAutomaticLocationLookup(lookupAllowed)

        var template = CaptionTemplate()
        template.editLocation(.country, .automatic(true))
        let preset = try workspace.saveNamedCaptionTemplate(template, named: "Country from GPS")
        #expect(preset.template.hasStoredValues)
        workspace.selectAll()
        workspace.beginCopyPhotos()
        let draft = try #require(workspace.copyDraft)
        workspace.setCopyPhotoOptions(.init(destination: .chooseEachTime, applyTemplate: true, captionTemplateID: preset.id), for: draft)
        draft.primary = FolderLease(copies)
        await (try #require(workspace.previewTransfer(draft))).value
        #expect(draft.review?.gpsFields == [.country])
        #expect(draft.review?.locationWarning?.contains(lookupAllowed ? "Country (1)" : "Country (2)") == true)
        await (try #require(workspace.commitTransfer(draft), Comment(rawValue: draft.error ?? "Copy review unavailable"))).value
        await workspace.transferTask?.value
        let copied = try await workspace.metadata.read(copies.appending(path: "GPS.JPG.xmp")).metadata
        #expect(copied.iptc[.locationCreated]?.capturePlaceText(.locationCountry) == (lookupAllowed ? "United States of America" : nil))
        #expect(copied.iptc[.locationCreated]?.capturePlaceText(.locationStateOrProvince) == nil)

        template.editTemplateText("Country: {country}", for: .caption)
        let batch = try workspace.startBatchTemplate(template)
        await batch.waitForCompletion()
        #expect(batch.result?.isSuccessful == true)
        let metadata = try await workspace.metadata.read(fixture.review.appending(path: "GPS.JPG.xmp")).metadata
        #expect(metadata.caption == (lookupAllowed ? "Country: United States of America" : "Country: "))
        #expect(metadata.iptc[.locationCreated] == copied.iptc[.locationCreated])
    }

    @Test(arguments: [true, false])
    func ingestUsesOneSlugForTitleAndNaming(usesSlugInNames: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let card = try fixture.folder("Card")
        let photo = card.appending(path: "Frame.JPG")
        try writeDatedJPEG(to: photo)
        let sourceBytes = try Data(contentsOf: photo)
        let (workspace, _) = try await fixture.open()
        defer { workspace.tabs.forEach(workspace.close) }
        workspace.preferences.automaticLocationLookupEnabled = false
        workspace.preferences.metadataWriteMode = .sidecarAndJPEG

        var template = CaptionTemplate()
        template.editTemplateIPTC(.text("{slug}"), for: .objectTitle)
        template.editTemplateIPTC(.text("{original} {capturedate} {sequence} {ingestsequence}"), for: .instructions)
        let preset = try workspace.saveNamedCaptionTemplate(template, named: "Assignment")
        workspace.beginIngest()
        let draft = try #require(workspace.ingestDraft)
        draft.primary = FolderLease(fixture.destination)
        draft.ingestOptions = IngestOptions(
            folderPattern: usesSlugInNames ? "{slug}" : "Delivery",
            ingestNumber: 12, filenamePattern: usesSlugInNames ? "{slug}_{sequence}" : "",
            sequenceStart: 42
        )
        #expect(workspace.loadIngestTemplate(.named(preset.id), in: draft))
        #expect(workspace.metadataLayout(for: .ingest).shown.contains(.iptc(.instructions)))
        workspace.addIngestFolders([FolderLease(card)], to: draft)
        for scan in draft.ingestScans.values { await scan.value }

        #expect(workspace.startIngest(draft) == nil)
        #expect(draft.ingestStartFeedback?.field == .slug)
        var options = draft.ingestOptions
        options.slug = "  Editorial-Story  "
        workspace.setIngestOptions(options, in: draft)
        await (try #require(workspace.startIngest(draft))).value
        await workspace.transferTask?.value
        #expect(workspace.currentJob?.isComplete == true)

        let folder = usesSlugInNames ? "Editorial-Story" : "Delivery"
        let stem = usesSlugInNames ? "Editorial-Story_0042" : "Frame"
        let output = fixture.destination.appending(path: folder).appending(path: stem)
        let image = output.appendingPathExtension("JPG")
        #expect(!FileManager.default.fileExists(atPath: image.appendingPathExtension("xmp").path))
        let metadata = try await workspace.metadata.readEmbedded(image)
        #expect(metadata.iptc[.objectTitle] == .text("Editorial-Story"))
        #expect(metadata.iptc[.instructions] == .text("Frame 2024-02-29 0042 012"))
        #expect(workspace.saved.ingestOptions?.sequenceStart == 43)
        #expect(workspace.saved.ingestOptions?.ingestNumber == 13)
        #expect(try Data(contentsOf: photo) == sourceBytes)
        #expect(workspace.templateLibrary.namedPresets.first?.template.iptcValue(for: .objectTitle) == .text("{slug}"))
    }

    @Test func destinationWarningTracksTheCurrentNameAndStartChecksAgain() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let card = try fixture.folder("Card")
        _ = try fixture.write("Frame.JPG", under: card, contents: "source")
        let existing = try fixture.write("Existing.JPG", under: fixture.destination, contents: "existing")
        let (workspace, _) = try await fixture.open()
        workspace.preferences.automaticLocationLookupEnabled = false
        workspace.beginIngest()
        let draft = try #require(workspace.ingestDraft)
        draft.primary = FolderLease(fixture.destination)
        draft.ingestOptions = IngestOptions(filenamePattern: "Existing")
        workspace.addIngestFolders([FolderLease(card)], to: draft)
        for scan in draft.ingestScans.values { await scan.value }
        // A capacity/name check that predates this edit must still report its result.
        var withCaption = draft.ingestOptions
        withCaption.metadata.editTemplateText("Caption", for: .caption)
        workspace.setIngestOptions(withCaption, in: draft)
        await draft.ingestDestinationCheck?.value
        #expect(draft.ingestDestinationWarning?.field == .fileNames)
        #expect(!draft.preparing)
        #expect(try String(contentsOf: existing, encoding: .utf8) == "existing")

        workspace.setIngestOptions(IngestOptions(filenamePattern: "Fresh"), in: draft)
        #expect(draft.ingestDestinationWarning == nil)
        await draft.ingestDestinationCheck?.value
        #expect(draft.ingestDestinationWarning == nil)
        let lateConflict = try fixture.write("Fresh.JPG", under: fixture.destination, contents: "late conflict")
        await (try #require(workspace.startIngest(draft))).value
        await draft.ingestDestinationCheck?.value
        #expect(workspace.currentJob == nil)
        #expect(workspace.dialog === draft)
        #expect(draft.error?.contains("Fresh.JPG") == true)
        #expect(draft.ingestDestinationWarning == nil)
        #expect(try String(contentsOf: lateConflict, encoding: .utf8) == "late conflict")

        workspace.setIngestOptions(IngestOptions(filenamePattern: "Existing"), in: draft)
        await draft.ingestDestinationCheck?.value
        #expect(draft.error == nil)
        #expect(draft.ingestDestinationWarning?.message.contains("Existing.JPG") == true)
    }

    @Test func ingestShowsTheEstimatedShortfallForTheSelectedPhotos() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let card = try fixture.folder("Card")
        let (workspace, _) = try await fixture.open()
        workspace.beginIngest()
        let draft = try #require(workspace.ingestDraft)
        defer { workspace.cancelTransferDraft(draft) }
        let destination = FolderLease(fixture.destination)
        draft.primary = destination
        let values = try destination.url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey,
                                                                  .volumeAvailableCapacityKey])
        let available = try #require(values.volumeAvailableCapacityForImportantUsage ?? values.volumeAvailableCapacity.map(Int64.init))
        // Simulate the inventory without allocating a large image. Allow for small changes in free space.
        let shortage: Int64 = 5_000_000_000_000
        var info = stat()
        info.st_size = available + shortage
        let file = PhotoFile(url: card.appending(path: "Large.JPG"), kind: .raster, fileState: info)
        var source = IngestSourceEntry(lease: FolderLease(card))
        source.captures = [PhotoCapture(id: "Large", files: [file], directory: card, storageStem: "Large",
                                        hasAmbiguousCompanions: false)]
        draft.ingestSources = [source]
        workspace.checkIngestDestinations(draft)
        await draft.ingestDestinationCheck?.value
        #expect(draft.ingestDestinationWarning?.field == .primaryDestination)
        #expect(draft.ingestDestinationWarning?.message == "Needs \(shortage.formatted(.byteCount(style: .file))) more space.")
    }

    @Test func sameVolumeBackupOnlyReportsAFailureAtStart() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let card = try fixture.folder("Card")
        let backup = try fixture.folder("Backup").standardizedFileURL
        _ = try fixture.write("Frame.JPG", under: card, contents: "photo")
        let (workspace, _) = try await fixture.open()
        workspace.beginIngest()
        let draft = try #require(workspace.ingestDraft)
        workspace.addIngestDestination(FolderLease(fixture.destination), name: "Work", to: draft)
        workspace.addIngestDestination(FolderLease(backup), name: "Archive", to: draft)
        workspace.addIngestFolders([FolderLease(card)], to: draft)
        for scan in draft.ingestScans.values { await scan.value }
        await (try #require(draft.ingestDestinationCheck)).value
        #expect(draft.ingestDestinationWarning == nil)
        #expect(draft.ingestStartFeedback == nil)
        #expect(draft.error == nil)

        await (try #require(workspace.startIngest(draft))).value
        await draft.ingestDestinationCheck?.value
        #expect(workspace.dialog === draft)
        #expect(draft.ingestStartFeedback?.field == .backupDestination)
        #expect(draft.error == FileOperationError.overlappingDestinations.localizedDescription)
        #expect(draft.ingestDestinationWarning == nil)
        #expect(workspace.currentJob == nil)
        for folder in [fixture.destination, backup] {
            #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
        }
        workspace.toggleIngestDestination(backup.path, in: draft)
        #expect(draft.error == nil)
        #expect(draft.ingestStartFeedback == nil)
        workspace.cancelTransferDraft(draft)
    }

    @Test func aChangedImageCannotUseItsPreparedCaptureDate() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let card = try fixture.folder("Card")
        let photo = card.appending(path: "Frame.JPG")
        try writeDatedJPEG(to: photo)
        let (workspace, _) = try await fixture.open()
        workspace.preferences.automaticLocationLookupEnabled = false
        workspace.beginIngest()
        let draft = try #require(workspace.ingestDraft)
        draft.primary = FolderLease(fixture.destination)
        draft.ingestOptions = IngestOptions(folderPattern: "{datesort}_{slug}", slug: "Assignment")
        workspace.addIngestFolders([FolderLease(card)], to: draft)
        for scan in draft.ingestScans.values { await scan.value }
        #expect(draft.qualifies)
        #expect(draft.ingestSources.first?.gpsReports.isEmpty == true)

        let writer = try FileHandle(forWritingTo: photo)
        try writer.seekToEnd()
        try writer.write(contentsOf: Data([0]))
        try writer.close()
        await (try #require(workspace.startIngest(draft))).value
        #expect(workspace.currentJob == nil)
        #expect(draft.ingestSources.first?.problem == "Source changed. Read it again.")
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.destination.path).isEmpty)
    }

    @Test func startWithIncompleteSetupHighlightsEachBlockingFieldWithoutWriting() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let card = try fixture.folder("Card")
        _ = try fixture.write("Frame.JPG", under: card, contents: "photo")
        let (workspace, _) = try await fixture.open()
        workspace.beginIngest()
        let draft = try #require(workspace.ingestDraft)

        func expectBlocked(_ field: IngestStartField, sourceLocation: SourceLocation = #_sourceLocation) {
            #expect(workspace.startIngest(draft) == nil, sourceLocation: sourceLocation)
            #expect(draft.ingestStartFeedback?.field == field, sourceLocation: sourceLocation)
            #expect(!draft.preparing, sourceLocation: sourceLocation)
            #expect(draft.windowPresentationID != nil, sourceLocation: sourceLocation)
        }

        expectBlocked(.sources)
        let firstRequest = try #require(draft.ingestStartFeedback?.id)
        expectBlocked(.sources)
        #expect(draft.ingestStartFeedback?.id != firstRequest)
        workspace.addIngestFolders([FolderLease(card)], to: draft)
        for scan in draft.ingestScans.values { await scan.value }

        expectBlocked(.primaryDestination)
        draft.primary = FolderLease(fixture.destination)
        draft.ingestOptions = .initialDefaults
        draft.ingestOptions.backupPath = fixture.root.appending(path: "Unavailable Backup").path
        expectBlocked(.backupDestination)
        draft.ingestOptions.backupPath = nil

        let waitingForHistory = try #require(workspace.startIngest(draft))
        #expect(draft.windowPresentationID != nil)
        await waitingForHistory.value
        #expect(draft.ingestStartFeedback?.field == .slug)
        #expect(draft.windowPresentationID != nil)
        expectBlocked(.slug)
        draft.ingestOptions.slug = "Assignment"
        draft.ingestOptions.folderPattern = "Delivery/{unknown}"
        expectBlocked(.folderName)
        draft.ingestOptions.folderPattern = "Delivery"
        draft.ingestOptions.filenamePattern = "{unknown}"
        expectBlocked(.fileNames)
        draft.ingestOptions.filenamePattern = "{original}"
        draft.ingestOptions.metadata.setIPTCAction(.fixedDay, for: .dateCreated)
        draft.ingestOptions.metadata.editIPTC(.dateCreated, value: .text("invalid"))
        draft.ingestOptions.metadata.setApplied(true, for: .iptc(.dateCreated))
        expectBlocked(.metadata)

        let operations = try #require(workspace.operations)
        #expect(try await operations.jobs().isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.destination.path).isEmpty)
    }

    @Test func newIngestUsesCaptureDateSlugFiveDigitSequenceAndTheFreelanceTemplate() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let workspace = testWorkspace(supportDirectory: fixture.root)
        var options = workspace.manualIngestDefaults
        #expect(options.incremental)
        #expect(!options.resetsSequenceDaily)
        #expect(options.filenameSequenceValue == "00001")
        let freelance = IngestMetadataPresets.freelance
        #expect(options.template == .named(freelance.id))
        #expect(options.metadata == freelance.template)
        #expect(options.metadataLayout == nil)
        #expect(options.usesSlug)
        options.slug = "Desk"
        let day = try Date.ISO8601FormatStyle().parse("2026-11-29T12:00:00Z")
        #expect(try options.folderComponents(on: day, captureDay: "2026-11-25") == ["20261125_Desk"])
        #expect(try options.outputStem(original: "IMG", on: day, sequence: 1, captureDay: "2026-11-25") == "20261125_Desk_00001")
    }

    @Test func freelanceClientStartsCheckedWithoutClearingBlankFields() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let workspace = testWorkspace(supportDirectory: fixture.root)
        let starter = IngestMetadataPresets.freelance
        #expect(starter.name == "Freelance Client")
        #expect(workspace.templateLibrary.current == starter.template)
        #expect(workspace.manualIngestDefaults.metadata == starter.template)
        let template = try JSONDecoder().decode(CaptionTemplate.self, from: JSONEncoder().encode(starter.template))
        let layout = try #require(starter.ingestLayout)
        let fields = BatchTemplateFields(layout: layout, template: template, lookupAllowed: true)
        let expected: [MetadataTemplateField] = [
            .common(.headline), .common(.caption), .common(.keywords), .iptc(.city),
            .iptc(.stateOrProvince), .iptc(.country), .iptc(.source), .iptc(.dateCreated)
        ]
        #expect(fields.checked == Set(expected))
        #expect(fields.layout.assignment == expected)
        #expect(workspace.ingestTemplate(.current)?.ingestLayout?.assignment == expected)
        #expect(!template.isTemplateFieldChecked(.iptc(.sublocation)))
        #expect(template.requestedGPSFields == [.city, .stateOrProvince, .country])
        #expect(template.xmpPatch.dateCreatedSource == .captureTime)
        #expect(template.xmpPatch.headline == .unchanged)
        #expect(template.xmpPatch.keywords == .unchanged)
        #expect(template.xmpPatch.iptc[.sublocation] == nil)
        #expect(template.xmpPatch.credit == .unchanged)
        #expect(template.xmpPatch.iptc[.captionWriter] == nil)
        #expect(template.validationError == nil)

        let defaults = CaptionTemplate(credit: "J. Smith", iptc: [.captionWriter: .set(.text("JS"))])
        let attribution: [MetadataTemplateField] = [.common(.credit), .iptc(.captionWriter)]
        let resolved = BatchTemplateFields(layout: layout, template: template.populated(with: defaults), lookupAllowed: true)
        #expect(Set(attribution).isSubset(of: resolved.applied))
        #expect(resolved.layout.assignment == expected)
        #expect(attribution.allSatisfy { resolved.layout.section(for: $0) == nil })
        var batch = resolved.templateToApply
        var assignment = template
        let locations = TemplateLocations.extract(from: &assignment)
        let rules = IngestMetadataRules(assignment: assignment, defaults: defaults, locations: locations)
        #expect(workspace.metadataLayout(for: .ingest).assignment == MetadataLocation.ingest.initial.assignment)
        #expect(Set(attribution).isSubset(of: rules.creatorFields))
        #expect(rules.patch == batch.xmpPatch)
        #expect(resolved.preparation.patch == rules.preparation.patch)
        batch.editTemplateKeywords(["First"])
        #expect(batch.xmpPatch.keywords == .replace(["First"]))

        let image = fixture.root.appending(path: "Example.jpg")
        try writeDatedJPEG(to: image)
        let photo = try #require(PhotoFile(url: image, kind: .raster))
        let sidecar = fixture.root.appending(path: "Example.xmp")
        let store = XMPStore()
        let before = try await store.apply(XMPPatch(headline: .set("Keep me"), keywords: .replace(["Saved"]),
            iptc: [.city: .set(.text("Boston")), .stateOrProvince: .set(.text("Massachusetts")),
                   .sublocation: .set(.text("Harbor"))]), to: sidecar, expected: .missing)
        let patch = try #require(rules.patch)
        let saved = try await store.apply(patch, to: sidecar, expected: before.version,
                                          sourceFiles: [photo], inheritingKeywordsFrom: photo)
        #expect(saved.metadata.caption == "BOSTON, MASSACHUSETTS - FEBRUARY 29: ShortDescription on February 29, 2024 in Boston, Massachusetts. LongDescriptionForAllPhotos. ( J. Smith )")
        #expect(saved.metadata.iptc[.source] == .text("J. Smith"))
        #expect(saved.metadata.iptc[.captionWriter] == .text("JS"))
        #expect(saved.metadata.headline == "Keep me")
        #expect(saved.metadata.keywords == ["Saved"])
        #expect(saved.metadata.iptc[.sublocation] == .text("Harbor"))
    }

    @Test func freelanceBatchFollowsCreatorDefaultsAndHonorsAssignmentOverrides() throws {
        let starter = IngestMetadataPresets.freelance
        let layout = try #require(starter.ingestLayout)
        var draft = starter.template
        let defaults = CaptionTemplate(credit: "Agency", iptc: [.captionWriter: .set(.text("JS"))])
        let first = BatchTemplateFields(layout: layout, template: draft.populated(with: defaults), lookupAllowed: true)
        #expect(first.templateToApply.credit == "Agency")
        #expect(draft.credit.isEmpty)
        let replacement = CaptionTemplate(credit: "Staff")
        let updated = BatchTemplateFields(layout: layout, template: draft.populated(with: replacement), lookupAllowed: true)
        #expect(updated.templateToApply.credit == "Staff")
        #expect(updated.templateToApply.iptc[.captionWriter] == nil)

        draft.editTemplateText("Assignment", for: .credit)
        draft.setBatchRule(.keepIncoming, for: .iptc(.captionWriter))
        let custom = BatchTemplateFields(layout: layout, template: draft.populated(with: defaults), lookupAllowed: true)
        #expect(custom.templateToApply.credit == "Assignment")
        #expect(custom.templateToApply.iptc[.captionWriter] == nil)
        let empty = CaptionTemplateEditSession(saved: CaptionTemplate(), details: defaults)
        let blank = BatchTemplateFields(layout: layout, template: empty.draft,
                                        lookupAllowed: true)
        #expect(blank.checked.isEmpty)
    }

    @Test func creatorDetailsUseOnlyPopulatedDefaultsAfterSavingAndReopening() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let workspace = testWorkspace(supportDirectory: fixture.root)
        let fields = IngestMetadataPresets.defaultsFields
        var details = CaptionTemplate(credit: "Old credit", iptc: [
            .captionWriter: .set(.text("Writer")), .contactEmail: .set(.text("old@example.test"))
        ])
        workspace.saveIngestCreatorDefaults(details, fields: fields)
        details.editText("Studio", for: .creator)
        details.editText("", for: .credit)
        details.editExtendedValue(.text("  \n"), for: .captionWriter)
        details.editExtendedValue(.text(""), for: .contactEmail)
        details.editExtendedValue(.text("Line one\nLine two"), for: .contactAddress)
        workspace.saveIngestCreatorDefaults(details, fields: fields)
        let expected = XMPPatch(creator: .set("Studio"), iptc: [.contactAddress: .set(.text("Line one\nLine two"))])
        #expect(workspace.ingestCreatorDefaults.xmpPatch == expected)
        if let flush = workspace.flushPendingSaves() { #expect(await flush.value) }

        let reopened = testWorkspace(supportDirectory: fixture.root)
        let defaults = reopened.ingestCreatorDefaults
        let rules = IngestMetadataRules(assignment: .init(), defaults: defaults, locations: .init())
        #expect(rules.patch == expected)
        #expect(CreatorSuggestion(.metadata(.credit), state: .empty, defaults: defaults) == nil)
        #expect(CreatorSuggestion(.metadata(.creator), state: .empty, defaults: defaults)?.title == "Studio")

        let store = XMPStore()
        let sidecar = fixture.root.appending(path: "Creator.xmp")
        let original = try await store.apply(XMPPatch(credit: .set("Incoming"), iptc: [
            .captionWriter: .set(.text("Original writer")), .contactEmail: .set(.text("photo@example.test"))
        ]), to: sidecar, expected: .missing)
        let patch = try #require(rules.patch)
        let saved = try await store.apply(patch, to: sidecar, expected: original.version)
        #expect(saved.metadata.creator == "Studio")
        #expect(saved.metadata.credit == "Incoming")
        #expect(saved.metadata.iptc[.captionWriter] == .text("Original writer"))
        #expect(saved.metadata.iptc[.contactEmail] == .text("photo@example.test"))
    }

    @Test func creatorDetailsAreLocalToOneOperationAndTemplateValuesWin() throws {
        let workspace = testWorkspace()
        let saved = CaptionTemplate(creator: "Photographer", credit: "Studio", copyright: "Studio copyright",
                                    iptc: [.captionWriter: .set(.text("Editor"))])
        workspace.saveIngestCreatorDefaults(saved, fields: IngestMetadataPresets.defaultsFields)
        var local = saved
        local.editTemplateText("One job", for: .credit)
        local.setApplied(false, for: .iptc(.captionWriter))

        let starter = IngestMetadataPresets.freelance
        let layout = try #require(starter.ingestLayout)
        var batch = CaptionTemplateEditSession(saved: starter.template, details: saved)
        #expect(!batch.hasChanges)
        batch.draft.editTemplateText("One job", for: .credit)
        batch.draft.setApplied(false, for: .iptc(.captionWriter))
        #expect(batch.hasChanges)
        let fields = BatchTemplateFields(layout: layout, template: batch.draft, lookupAllowed: true)
        #expect(fields.templateToApply.credit == "One job")
        #expect(fields.templateToApply.creator == "Photographer")
        #expect(fields.templateToApply.copyright == "Studio copyright")
        #expect(!fields.templateToApply.isApplied(.iptc(.captionWriter)))
        #expect(batch.saved == starter.template)
        batch.didSave()
        #expect(batch.saved.credit == "One job")
        #expect(!batch.hasChanges)
        let updated = CaptionTemplate(credit: "New studio", iptc: [.captionWriter: .set(.text("Writer"))])
        var reloaded = CaptionTemplateEditSession(saved: batch.saved, details: updated)
        #expect(reloaded.draft.credit == "One job")
        #expect(reloaded.draft.xmpPatch.iptc[.captionWriter] == nil)
        reloaded.draft.editTemplateText("Staff", for: .credit)
        #expect(reloaded.draft.xmpPatch.credit == .set("Staff"))
        reloaded.resetCreatorDetails(IngestMetadataPresets.defaultsFields, defaults: updated)
        #expect(reloaded.draft.credit == "One job")

        workspace.beginIngest()
        let draft = try #require(workspace.ingestDraft)
        let options = draft.ingestOptions
        workspace.setCreatorDetails(local, for: draft)
        #expect(draft.ingestOptions == options)
        #expect(workspace.ingestMetadataRules(for: draft).patch?.credit == .set("One job"))
        #expect(workspace.ingestMetadataRules(for: draft).patch?.iptc[.captionWriter] == nil)
        var state = draft.ingestTemplateState
        state.creatorDetails = nil
        state.metadata.editTemplateText("Template", for: .credit)
        try #require(workspace.setIngestTemplateState(state, in: draft))
        #expect(workspace.ingestMetadataRules(for: draft).patch?.credit == .set("Template"))
        workspace.setCreatorDetails(local, for: draft)
        #expect(workspace.ingestMetadataRules(for: draft).patch?.credit == .set("One job"))
        try workspace.saveIngestTemplate(named: "Local attribution", from: draft)
        let frozen = try #require(workspace.ingestTemplate(draft.ingestOptions.template))
        #expect(frozen.template.credit == "One job")
        #expect(frozen.template.xmpPatch.iptc[.captionWriter] == nil)
        #expect(workspace.ingestMetadataRules(for: draft).patch?.credit == .set("One job"))
        #expect(workspace.ingestCreatorDefaults == saved)
        workspace.cancelTransferDraft(draft)
        workspace.beginIngest()
        let next = try #require(workspace.ingestDraft)
        defer { workspace.cancelTransferDraft(next) }
        #expect(next.creatorDetails == nil)
        #expect(workspace.ingestMetadataRules(for: next).patch?.credit == .set("Studio"))
        #expect(workspace.ingestMetadataRules(for: next).patch?.iptc[.captionWriter] == .set(.text("Editor")))
        #expect(workspace.ingestCreatorDefaults == saved)
    }

    @Test func emptyCreatorRowsInAnOlderLayoutRemainEditableAndOptOutSurvivesSave() throws {
        let workspace = testWorkspace()
        workspace.beginIngest()
        let draft = try #require(workspace.ingestDraft)
        defer { workspace.cancelTransferDraft(draft) }
        draft.ingestOptions = IngestOptions()
        let credit = MetadataTemplateField.common(.credit)
        let initial = workspace.ingestMetadataRules(for: draft)
        #expect(initial.creatorFields.contains(credit))
        #expect(workspace.metadataLayout(for: .ingest).shown.filter { $0 == credit }.count == 1)
        var form = initial.form
        form.editTemplateText("Agency", for: .credit)
        workspace.setCreatorDetails(form, for: draft)
        #expect(workspace.ingestMetadataRules(for: draft).patch?.credit == .set("Agency"))
        form.setApplied(false, for: credit)
        workspace.setCreatorDetails(form, for: draft)
        try workspace.saveIngestTemplate(named: "Opt out", from: draft)
        workspace.saveIngestCreatorDefaults(CaptionTemplate(credit: "Studio"), fields: [credit])
        let rules = workspace.ingestMetadataRules(for: draft)
        #expect(rules.patch?.credit == nil || rules.patch?.credit == .unchanged)
        #expect(!rules.form.isTemplateFieldChecked(credit))
        var preserved = CaptionTemplate()
        preserved.keepIncomingInIngest(true, for: credit)
        let keep = IngestMetadataRules(assignment: preserved, defaults: workspace.ingestCreatorDefaults,
                                       locations: .init())
        #expect(keep.form.ingestPreservedFields?.contains(credit) == true)
        #expect(!keep.creatorFields.contains(credit))
        #expect(keep.patch == nil)
    }

    @Test func creatorSuggestionsRequireAnExplicitEdit() throws {
        let defaults = CaptionTemplate(credit: "Studio", iptc: [.captionWriter: .set(.text("JS"))])
        var value = XMPMetadata()
        let suggestion = try #require(CreatorSuggestion(.metadata(.credit), state: .empty, defaults: defaults))
        value.caption = "An unrelated edit"
        #expect(value.credit == nil)
        #expect(CreatorSuggestion(.metadata(.credit), state: .mixed, defaults: defaults) == nil)
        #expect(CreatorSuggestion(.metadata(.credit), state: .shared(.text("Agency")), defaults: defaults) == nil)
        suggestion.apply(to: &value)
        #expect(value.credit == "Studio")
        #expect(value.iptc[.captionWriter] == nil)
        value.credit = "Agency"
        suggestion.apply(to: &value)
        #expect(value.credit == "Agency")
        CreatorSuggestion(.iptc(.captionWriter), state: .empty, defaults: defaults)?.apply(to: &value)
        #expect(value.iptc[.captionWriter] == .text("JS"))
    }

    @Test func ingestMetadataOverridesApplyOverSavedCreatorDefaults() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let workspace = testWorkspace(supportDirectory: fixture.root)
        workspace.saved.creatorDefaults = CaptionTemplate(
            caption: "Default caption", headline: "Default headline", keywordText: "default keyword",
            appendKeywords: false, creator: "Creator", credit: "Usual Credit", copyright: "Usual Copyright", rating: 3,
            iptc: [.contactEmail: .set(.list(["mail@example.test"])), .source: .set(.text("Usual Source"))]
        )

        workspace.beginIngest()
        let draft = try #require(workspace.ingestDraft)
        draft.ingestOptions = IngestOptions()
        let defaults = try #require(workspace.ingestMetadataRules(for: draft).patch)
        #expect(defaults.creator == .set("Creator"))
        #expect(defaults.credit == .set("Usual Credit"))
        #expect(defaults.caption == .set("Default caption"))
        #expect(defaults.keywords == .replace(["default keyword"]))
        #expect(defaults.rating == .set(3))

        let options = IngestOptions(metadata: CaptionTemplate(
            caption: "Assignment caption", credit: "Assignment Credit",
            iptc: [.source: .set(.text("Assignment Source"))]
        ))
        draft.ingestOptions = options
        let rules = workspace.ingestMetadataRules(for: draft)
        let patch = try #require(rules.patch)
        #expect(patch.creator == .set("Creator"))
        #expect(patch.credit == .set("Assignment Credit"))
        #expect(patch.caption == .set("Assignment caption"))
        #expect(patch.copyright == .set("Usual Copyright"))
        #expect(patch.iptc[.source] == .set(.text("Assignment Source")))
        #expect(patch.iptc[.contactEmail] == .set(.list(["mail@example.test"])))

        #expect(rules.form.credit == "Assignment Credit")
        var layout = MetadataLayoutDraft(location: .ingest, layouts: workspace.metadataLayouts)
        layout.update { $0.place(.common(.credit), in: nil) }
        workspace.saveMetadataLayouts(layout)
        #expect(workspace.ingestMetadataRules(for: draft).patch == patch)
        draft.ingestOptions.metadata.removeIngestField(.common(.credit))
        #expect(workspace.ingestMetadataRules(for: draft).creatorFields.contains(.common(.credit)))
        draft.ingestOptions.metadata.editTemplateText("Pool Credit", for: .credit)
        draft.ingestOptions.metadata.keepIncomingInIngest(true, for: .iptc(.source))
        draft.ingestOptions.metadata.clearIngestField(.common(.keywords))
        let overridden = try #require(workspace.ingestMetadataRules(for: draft).patch)
        #expect(overridden.credit == .set("Pool Credit"))
        #expect(overridden.iptc[.source] == nil)
        #expect(overridden.keywords == .replace([]))
        #expect(overridden.creator == .set("Creator"))
        #expect(overridden.caption == .set("Assignment caption"))
    }

    @Test func ingestPatternsKeepLegacyNamesAndRejectPathsOutsideTheDestination() throws {
        let day = try Date.ISO8601FormatStyle().parse("2026-11-25T12:00:00Z")
        let utc = try #require(TimeZone(secondsFromGMT: 0))
        var options = IngestOptions(folderPattern: "{slug}_{date}_{sequence}", slug: "Desk", ingestNumber: 7,
                                    filenamePattern: "{original}_{date}_{sequence}", sequenceStart: 5)
        #expect(try options.folderComponents(on: day, timeZone: utc) == ["Desk_2026-11-25_007"])
        #expect(try options.outputStem(original: "IMG", on: day, sequence: 7, timeZone: utc) == "IMG_2026-11-25_0007")
        #expect(!options.usesCaptureDate)

        options.folderPattern = "Pictures/{year4}/{month0}/{day0}/{slug}_{ingestsequence}"
        options.filenamePattern = "{filenamebase}_{datesort}_{todaysort}_{seqn}"
        #expect(options.usesCaptureDate)
        #expect(options.usesIngestNumber)
        #expect(options.usesFilenameSequence)
        #expect(try options.folderComponents(on: day, timeZone: utc, captureDay: "2024-02-29")
                == ["Pictures", "2024", "02", "29", "Desk_007"])
        #expect(try options.outputStem(original: "IMG", on: day, sequence: 7, timeZone: utc, captureDay: "2024-02-29")
                == "IMG_20240229_20261125_0007")

        for pattern in ["/Pictures", "Pictures/", "Pictures//Review", "Pictures/../Review", "Pictures/./Review",
                        "Pictures/   /Review", "Pictures/{original}", "Pictures/{fbas}", "Pictures/{seqn}"] {
            options.folderPattern = pattern
            #expect(throws: (any Error).self, "Invalid folder: \(pattern)") {
                _ = try options.folderComponents(on: day, timeZone: utc)
            }
        }
        options.folderPattern = "Pictures/{slug}"
        options.slug = "../Review"
        #expect(throws: (any Error).self) { _ = try options.folderComponents(on: day, timeZone: utc) }
        options.filenamePattern = "Nested/{original}"
        #expect(throws: (any Error).self) { _ = try options.outputStem(original: "IMG", on: day, sequence: 1, timeZone: utc) }
        for retired in ["{job}", "{folderslug}"] {
            options.filenamePattern = retired
            #expect(throws: (any Error).self, "Retired variable: \(retired)") {
                _ = try options.outputStem(original: "IMG", on: day, sequence: 1, timeZone: utc)
            }
        }
    }

    @Test func paddedFilenameSequenceSetsStartAndWidthForBothVariables() throws {
        let day = try Date.ISO8601FormatStyle().parse("2026-11-04T12:00:00Z")
        let parsed = try #require(FilenameSequence("005"))
        #expect(parsed.start == 5)
        #expect(parsed.digits == 3)

        var options = IngestOptions(filenamePattern: "{original}_{seqn}_{sequence}",
                                    sequenceStart: parsed.start, sequenceDigits: parsed.digits)
        #expect(options.usesFilenameSequence)
        #expect(options.filenameSequenceValue == "005")
        #expect(try options.outputStem(original: "IMG", on: day, sequence: 5) == "IMG_005_005")
        #expect(try options.outputStem(original: "IMG", on: day, sequence: 6) == "IMG_006_006")

        let restored = try JSONDecoder().decode(IngestOptions.self, from: JSONEncoder().encode(options))
        #expect(restored == options)
        #expect(restored.filenameSequenceValue == "005")

        options.sequenceStart = 999
        #expect(options.filenameSequenceValue == "999")
        #expect(try options.outputStem(original: "IMG", on: day, sequence: 1000) == "IMG_1000_1000")
    }

    @Test func paddedFilenameSequenceRejectsInvalidInputAndPreservesZero() throws {
        for value in ["", " 005", "005 ", "+5", "-5", "1.5", "００５", "٠٠٥", "0000000000001", "\(Int.max)0"] {
            #expect(FilenameSequence(value) == nil, "Expected invalid photo number: \(value)")
        }

        let zero = try #require(FilenameSequence("0000"))
        #expect(zero.start == 0)
        #expect(zero.digits == 4)
        let maxPadding = try #require(FilenameSequence("000000000001"))
        #expect(maxPadding.start == 1)
        #expect(maxPadding.digits == 12)
        #expect(FilenameSequence(String(Int.max)) == nil)
    }

    @Test(arguments: ["policy", "destination", "slug"])
    func ingestKeepsAcceptedPreferencesAndRejectsChangedSetup(_ change: String) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let card = try fixture.folder("Card")
        let original = try fixture.write("A.NEF", under: card, contents: "raw")
        let (workspace, _) = try await fixture.open()
        defer { workspace.tabs.forEach(workspace.close) }
        workspace.beginIngest()
        let draft = try #require(workspace.ingestDraft)
        draft.primary = FolderLease(fixture.destination)
        workspace.setIngestOptions(IngestOptions(slug: "First", filenamePattern: "{slug}_{sequence}"), in: draft)
        workspace.addIngestFolders([FolderLease(card)], to: draft)
        for scan in draft.ingestScans.values { await scan.value }
        try await #require(workspace.previewTransfer(draft)).value
        try #require(draft.ingestPreview?.items.isEmpty == false)
        let before = workspace.saved.ingestOptions
        switch change {
        case "policy":
            workspace.preferences.metadataWriteMode = workspace.preferences.metadataWriteMode == .sidecar ? .sidecarAndJPEG : .sidecar
        case "destination":
            draft.primary = FolderLease(try fixture.folder("Second"))
        default:
            draft.ingestOptions.slug = "Second"
        }
        if change == "policy" {
            try await #require(workspace.commitTransfer(draft)).value
            await workspace.transferTask?.value
            let job = try #require(workspace.currentJob)
            #expect(job.isComplete)
            let target = try #require(job.items.first)
            #expect(target.source.resolvingSymlinksInPath().path == original.resolvingSymlinksInPath().path)
            #expect(target.destination.lastPathComponent.hasPrefix("First_"))
            #expect(try Data(contentsOf: target.destination) == Data("raw".utf8))
            return
        }
        #expect(workspace.commitTransfer(draft) == nil)
        #expect(draft.review == nil)
        #expect(draft.error?.contains("settings changed") == true)
        #expect(workspace.saved.ingestOptions == before)
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.destination.path).isEmpty)
        #expect(try Data(contentsOf: original) == Data("raw".utf8))
        let operations = try #require(workspace.operations)
        #expect(try await operations.jobs().isEmpty)
    }

    @Test func editedSlugReplansIngestNamesAndKeepsCompanionsTogether() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let card = try fixture.folder("Card")
        _ = try fixture.write("A.NEF", under: card, contents: "raw")
        _ = try fixture.write("A.xmp", under: card, contents: "sidecar")
        try writeDatedJPEG(to: card.appending(path: "A.jpg"), capturedAt: "2026:11:04 23:55:00")
        try writeDatedJPEG(to: card.appending(path: "B.jpg"), capturedAt: "2026:11:04 23:55:01")

        let (workspace, _) = try await fixture.open()
        defer { workspace.tabs.forEach(workspace.close) }
        workspace.beginIngest()
        let draft = try #require(workspace.ingestDraft)
        draft.primary = FolderLease(fixture.destination)
        var options = IngestOptions(folderPattern: "{datesort}_{slug}", slug: "First Edit",
                                    filenamePattern: "{datesort}_{slug}_{sequence}", sequenceDigits: 3)
        workspace.setIngestOptions(options, in: draft)
        workspace.addIngestFolders([FolderLease(card)], to: draft)
        for scan in draft.ingestScans.values { await scan.value }

        await (try #require(workspace.previewTransfer(draft))).value
        let first = try #require(draft.ingestPreview, Comment(rawValue: draft.error ?? "Ingest preview unavailable"))
        #expect(first.items.first(where: { $0.source.lastPathComponent == "A.jpg" })?.destination.pathComponents.suffix(2)
                == ["20261104_First Edit", "20261104_First Edit_001.jpg"])

        options.slug = "Slug"
        workspace.setIngestOptions(options, in: draft)
        #expect(draft.ingestPreview == nil)
        await (try #require(workspace.previewTransfer(draft))).value
        let updated = try #require(draft.ingestPreview, Comment(rawValue: draft.error ?? "Ingest preview unavailable"))
        let expected = [
            "A.jpg": "20261104_Slug_001.jpg", "A.NEF": "20261104_Slug_001.NEF", "A.xmp": "20261104_Slug_001.xmp",
            "B.jpg": "20261104_Slug_002.jpg"
        ]
        #expect(Dictionary(uniqueKeysWithValues: updated.items.map { ($0.source.lastPathComponent, $0.destination.lastPathComponent) })
                == expected)
        #expect(updated.items.allSatisfy { $0.destination.deletingLastPathComponent().lastPathComponent == "20261104_Slug" })
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.destination.path).isEmpty)

        await (try #require(workspace.commitTransfer(draft))).value
        await workspace.transferTask?.value
        let finished = try #require(workspace.currentJob)
        #expect(finished.isComplete)
        #expect(finished.items.map(\.destination) == updated.items.map(\.destination))
        for item in finished.items {
            #expect(try Data(contentsOf: item.destination) == Data(contentsOf: item.source))
        }
        if let flush = workspace.flushPendingSaves() { #expect(await flush.value) }
    }

    @Test func nestedIngestNamesUseThePairedCaptureClockOrFileBirthDateAndCommitThePreview() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let card = try fixture.folder("Card")
        let raw = try fixture.write("A.NEF", under: card, contents: "no original clock in RAW")
        let paired = card.appending(path: "A.JPG")
        try writeDatedJPEG(to: paired)
        let sidecar = try fixture.write("A.xmp", under: card, contents: "existing sidecar")
        let clockless = try fixture.write("B.JPG", under: card, contents: "no original clock")
        let creationDate = try Date.ISO8601FormatStyle().parse("2021-07-11T12:00:00Z")
        let modifiedDate = try Date.ISO8601FormatStyle().parse("2022-08-12T12:00:00Z")
        try FileManager.default.setAttributes([.creationDate: creationDate, .modificationDate: modifiedDate], ofItemAtPath: clockless.path)
        let local = TimeZone.current
        let fallback = IngestOptions.day(creationDate, in: local)
        let ingestDate = try Date.ISO8601FormatStyle().parse("2026-11-25T12:00:00Z")
        let ingestDay = IngestOptions.day(ingestDate, in: local)

        let (workspace, _) = try await fixture.open()
        workspace.beginIngest()
        let draft = try #require(workspace.ingestDraft)
        let primary = FolderLease(fixture.destination)
        draft.primary = primary
        draft.ingestOptions = IngestOptions(
            folderPattern: "Pictures/{year4}/{datesortdash}/{slug}_{ingestsequence}", slug: "Desk", ingestNumber: 7,
            filenamePattern: "{fbas}_{seqn}_{datesort}_{ingestdate}"
        )
        #expect(try IngestNamingSection.example(for: draft, on: ingestDate, timeZone: local).get()
                == "Pictures/YYYY/YYYY-MM-DD/Desk_007/IMG_0001_0001_YYYYMMDD_\(ingestDay)")
        workspace.addIngestFolders([FolderLease(card)], to: draft)
        for scan in draft.ingestScans.values { await scan.value }
        #expect(try IngestNamingSection.example(for: draft, on: ingestDate, timeZone: local).get()
                == "Pictures/2024/2024-02-29/Desk_007/A_0001_20240229_\(ingestDay).NEF")
        let operations = try #require(workspace.operations)
        try await #require(workspace.previewIngest(draft, operations: operations, on: ingestDate)).value
        let preview = try #require(draft.ingestPreview)
        let pairGroup = preview.items.filter { $0.group == 0 }
        #expect(pairGroup.count == 3)
        #expect(Set(pairGroup.map { $0.source.resolvingSymlinksInPath().path })
                == Set([raw, paired, sidecar].map { $0.resolvingSymlinksInPath().path }))
        #expect(Set(pairGroup.map { Array($0.destination.pathComponents.suffix(5).dropLast()) })
                == [["Pictures", "2024", "2024-02-29", "Desk_007"]])
        #expect(Set(pairGroup.map { $0.destination.deletingPathExtension().lastPathComponent })
                == ["A_0001_20240229_\(ingestDay)"])
        let fallbackItem = try #require(preview.items.first { $0.group == 1 })
        #expect(Array(fallbackItem.destination.pathComponents.suffix(5)) == [
            "Pictures", String(fallback.prefix(4)), fallback, "Desk_007",
            "B_0002_\(fallback.replacingOccurrences(of: "-", with: ""))_\(ingestDay).JPG",
        ])
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.destination.path).isEmpty)
        #expect(try await operations.jobs().isEmpty)

        let commit = try #require(workspace.commitTransfer(draft))
        await commit.value
        await workspace.transferTask?.value
        let finished = try #require(workspace.currentJob)
        #expect(finished.isComplete)
        #expect(finished.items.map(\.destination) == preview.items.map(\.destination))
        #expect(workspace.saved.ingestOptions?.ingestNumber == 8)
        for item in preview.items {
            #expect(try Data(contentsOf: item.destination) == Data(contentsOf: item.source))
        }
        await workspace.historyTask?.value
        if let flush = workspace.flushPendingSaves() { #expect(await flush.value) }
    }

    private func writeDatedJPEG(
        to url: URL, capturedAt: String = "2024:02:29 23:55:00", gps: GPSCoordinate? = nil
    ) throws {
        try writeDatedImage(to: url, type: .jpeg, capturedAt: capturedAt, gps: gps)
    }

    private func writeDatedImage(to url: URL, type: UTType, capturedAt: String, gps: GPSCoordinate? = nil) throws {
        let size = type == .heic ? 32 : 8
        let context = try #require(CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let image = try #require(context.makeImage())
        let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil))
        let exif = [
            kCGImagePropertyExifDateTimeOriginal: capturedAt,
            kCGImagePropertyExifOffsetTimeOriginal: "+05:45",
        ]
        var properties: [CFString: Any] = [kCGImagePropertyExifDictionary: exif]
        if let gps {
            properties[kCGImagePropertyGPSDictionary] = [
                kCGImagePropertyGPSLatitude: abs(gps.latitude),
                kCGImagePropertyGPSLatitudeRef: gps.latitude < 0 ? "S" : "N",
                kCGImagePropertyGPSLongitude: abs(gps.longitude),
                kCGImagePropertyGPSLongitudeRef: gps.longitude < 0 ? "W" : "E"
            ] as [CFString: Any]
        }
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        try #require(CGImageDestinationFinalize(destination))
    }

    @Test func latestIngestFolderSupersedesLegacyDefaultAndSurvivesGrantEviction() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let card = try fixture.folder("Card")
        let latest = try fixture.folder("Latest Destination")
        _ = try fixture.write("Frame.JPG", under: card, contents: "photo")
        let (workspace, _) = try await fixture.open()
        let legacy = workspace.access.authorize(fixture.destination)
        workspace.saved.defaultIngestDestination = FolderReference(path: legacy.url.path, bookmark: try legacy.bookmarkData())
        workspace.beginIngest()
        let draft = try #require(workspace.ingestDraft)
        let destination = workspace.access.authorize(latest)
        draft.primary = destination
        workspace.setIngestOptions(IngestOptions(primaryPath: destination.url.path), in: draft)
        workspace.addIngestFolders([FolderLease(card)], to: draft)
        for scan in draft.ingestScans.values { await scan.value }
        await (try #require(workspace.startIngest(draft))).value
        await workspace.transferTask?.value
        if let flush = workspace.flushPendingSaves() { #expect(await flush.value) }
        #expect(FileManager.default.fileExists(atPath: latest.appending(path: "Frame.JPG").path))

        for index in 0..<100 {
            _ = workspace.access.authorize(try fixture.folder("Other Folder \(index)"))
        }
        #expect(throws: FolderAccessError.self) { try workspace.access.restoredDestination(at: destination.url.path) }
        let (reopened, _) = try await fixture.open()
        reopened.beginIngest()
        #expect(reopened.dialog?.primary?.url.path == destination.url.path)
    }

    @Test(arguments: [true, false])
    func uncheckingPrimaryPromotesAConnectedOrDisconnectedBackup(_ connected: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let backup = connected ? try fixture.folder("Backup") : fixture.root.appending(path: "Disconnected Backup")
        let (workspace, _) = try await fixture.open()
        let primaryLease = workspace.access.authorize(fixture.destination)
        if connected { _ = workspace.access.authorize(backup) }
        workspace.saved.ingestOptions = IngestOptions(primaryPath: primaryLease.url.path, backupPath: backup.path)

        workspace.beginIngest()
        let draft = try #require(workspace.ingestDraft)
        let backupLease = draft.backup
        #expect((backupLease != nil) == connected)
        #expect(draft.ingestOptions.backupPath == backup.standardizedFileURL.path)
        workspace.toggleIngestDestination(primaryLease.url.path, in: draft)

        #expect(workspace.saved.ingestDestinations.map(\.id) == [primaryLease.url.path, backup.standardizedFileURL.path])
        #expect(draft.primary === backupLease)
        #expect(draft.ingestOptions.primaryPath == (backupLease?.url.path ?? backup.path))
        #expect(draft.backup == nil)
        #expect(draft.ingestOptions.backupPath == nil)
        #expect(workspace.manualIngestDefaults.primaryPath == primaryLease.url.path)
    }

    @Test func savedIngestDestinationsKeepTheirNamesOrderAndBookmarksAcrossJobs() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let first = fixture.destination.standardizedFileURL
        let second = try fixture.folder("Archive").standardizedFileURL
        let third = try fixture.folder("Other").standardizedFileURL
        let (workspace, _) = try await fixture.open()
        workspace.beginIngest()
        let draft = try #require(workspace.ingestDraft)
        #expect(!workspace.reuseIngestDestination(FolderLease(first), in: draft))
        workspace.addIngestDestination(FolderLease(first), name: " \n ", to: draft)
        #expect(workspace.saved.ingestDestinations.isEmpty)
        workspace.addIngestDestination(FolderLease(first), name: "  Studio  ", to: draft)
        workspace.addIngestDestination(FolderLease(second), name: "Backup", to: draft)
        workspace.addIngestDestination(FolderLease(third), name: "Location", to: draft)
        #expect(workspace.reuseIngestDestination(FolderLease(third), in: draft))
        #expect(workspace.saved.ingestDestinations.map(\.name) == ["Studio", "Backup", "Location"])
        #expect(draft.ingestOptions.destinationPaths == [first.path, second.path])
        workspace.toggleIngestDestination(third.path, in: draft)
        #expect(draft.ingestOptions.destinationPaths == [first.path, second.path])
        #expect(draft.error != nil)
        let primary = try #require(draft.primary)
        let backup = try #require(draft.backup)
        workspace.moveIngestDestinations([second.path], before: first.path, in: draft)
        #expect(draft.primary === backup && draft.backup === primary)
        #expect(draft.ingestOptions.destinationPaths == [second.path, first.path])
        #expect(draft.error == nil)
        workspace.toggleIngestDestination(first.path, in: draft)
        workspace.moveIngestDestinations([first.path], before: nil, in: draft)
        #expect(draft.primary === backup && draft.backup == nil)
        let card = try fixture.folder("Card")
        _ = try fixture.write("Frame.JPG", under: card, contents: "photo")
        workspace.addIngestFolders([FolderLease(card)], to: draft)
        for scan in draft.ingestScans.values { await scan.value }
        await (try #require(workspace.startIngest(draft))).value
        await workspace.transferTask?.value
        if let flush = workspace.flushPendingSaves() { #expect(await flush.value) }
        #expect(try String(contentsOf: second.appending(path: "Frame.JPG"), encoding: .utf8) == "photo")
        for unused in [first, third] { #expect(try FileManager.default.contentsOfDirectory(atPath: unused.path).isEmpty) }

        for index in 0..<100 { _ = workspace.access.authorize(try fixture.folder("Other Folder \(index)")) }
        let (reopened, _) = try await fixture.open()
        reopened.beginIngest()
        let next = try #require(reopened.ingestDraft)
        #expect(reopened.saved.ingestDestinations.map(\.name) == ["Backup", "Location", "Studio"])
        #expect(next.primary?.url.path == second.path)
        #expect(next.backup == nil)
        #expect(reopened.reuseIngestDestination(FolderLease(first), in: next))
        #expect(reopened.saved.ingestDestinations.map(\.name) == ["Backup", "Location", "Studio"])
        #expect(next.backup?.url.path == first.path)
        reopened.toggleIngestDestination(second.path, in: next)
        reopened.toggleIngestDestination(third.path, in: next)
        #expect(next.primary?.url.path == third.path)
        #expect(next.backup?.url.path == first.path)
        reopened.cancelTransferDraft(next)
    }

    @Test func minusDeletesOnlyTheSavedChoiceAndNeverResurrectsItOnCancel() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let other = try fixture.folder("Archive").standardizedFileURL
        let original = try fixture.write("Keep.JPG", under: fixture.destination, contents: "original")
        let (workspace, _) = try await fixture.open()
        let lease = FolderLease(fixture.destination)
        workspace.saved.ingestOptions = IngestOptions(primaryPath: lease.url.path, backupPath: other.path, slug: "Prior")
        workspace.saved.lastIngestDestinations = [.init(path: lease.url.path, bookmark: try lease.bookmarkData())]
        _ = workspace.access.authorize(other)
        workspace.beginIngest()
        let draft = try #require(workspace.ingestDraft)
        #expect(draft.primary?.url.path == lease.url.path)
        #expect(workspace.saved.ingestDestinations.map(\.id) == [lease.url.path, other.path])
        draft.ingestOptions.slug = "Unsaved"
        workspace.removeIngestDestination(lease.url.path, from: draft)
        #expect(draft.primary?.url.path == other.path)
        #expect(draft.backup == nil)
        workspace.removeIngestDestination(other.path, from: draft)
        #expect(draft.ingestOptions.destinationPaths.isEmpty)
        #expect(draft.primary == nil && draft.backup == nil)
        workspace.cancelTransferDraft(draft)
        if let flush = workspace.flushPendingSaves() { #expect(await flush.value) }
        let (reopened, _) = try await fixture.open()
        reopened.beginIngest()
        let next = try #require(reopened.ingestDraft)
        #expect(next.ingestOptions.slug == "Prior")
        #expect(next.ingestOptions.destinationPaths.isEmpty)
        #expect(reopened.saved.ingestDestinations.isEmpty)
        #expect(try String(contentsOf: original, encoding: .utf8) == "original")
        #expect(FileManager.default.fileExists(atPath: other.path))
        reopened.cancelTransferDraft(next)
    }

    @Test func ingestNameSuggestionCombinesTheDriveAndFolder() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let drive = try #require(fixture.destination.resourceValues(forKeys: [.volumeNameKey]).volumeName)
        #expect(IngestDestination.suggestedName(for: fixture.destination) == "\(drive) — Destination")
        let offline = URL(filePath: "/Volumes/Offline Test Drive", directoryHint: .isDirectory)
        #expect(IngestDestination.suggestedName(for: offline) == "Offline Test Drive")
        #expect(IngestDestination.suggestedName(for: offline.appending(path: "Jobs")) == "Offline Test Drive — Jobs")
    }

    @Test func aDisconnectedDestinationStaysCheckedAndBlocksStartUntilReconnectedOrUnchecked() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let card = try fixture.folder("Card")
        _ = try fixture.write("Picture.JPG", under: card, contents: "photo")
        let (workspace, _) = try await fixture.open()
        workspace.beginIngest()
        let draft = try #require(workspace.ingestDraft)
        let primary = FolderLease(fixture.destination)
        let backup = try FolderLease(fixture.folder("Backup"))
        workspace.addIngestDestination(primary, name: "Work", to: draft)
        workspace.addIngestDestination(backup, name: "Archive", to: draft)
        workspace.addIngestFolders([FolderLease(card)], to: draft)
        for scan in draft.ingestScans.values { await scan.value }
        workspace.ingestVolumeDidUnmount(at: backup.url, in: draft)
        #expect(draft.primary === primary && draft.backup == nil)
        #expect(draft.ingestOptions.destinationPaths == [primary.url.path, backup.url.path])
        #expect(workspace.startIngest(draft) == nil)
        #expect(draft.ingestStartFeedback?.field == .backupDestination)
        #expect(draft.ingestStartFeedback?.message == "Reconnect Archive.")
        workspace.addIngestDestination(FolderLease(backup.url), name: "Archive", to: draft)
        #expect(draft.backup?.url == backup.url)
        #expect(workspace.saved.ingestDestinations.count == 2)
        workspace.ingestVolumeDidUnmount(at: primary.url, in: draft)
        #expect(workspace.startIngest(draft) == nil)
        #expect(draft.ingestStartFeedback?.field == .primaryDestination)
        #expect(draft.ingestStartFeedback?.message == "Reconnect Work.")
        workspace.toggleIngestDestination(primary.url.path, in: draft)
        #expect(draft.primary?.url == backup.url && draft.backup == nil)
        #expect(draft.ingestStartFeedback == nil)
        workspace.cancelTransferDraft(draft)
    }

    @Test func coalescedProgressKeepsAllReleasesAndTheFirstVerifiedFolder() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let first = try fixture.write("First.JPG", under: fixture.review, contents: "first")
        let second = try fixture.write("Second.JPG", under: fixture.review, contents: "second")
        let operations = try FileOperations(journalURL: fixture.destination.appending(path: "transfers.sqlite"))
        let job = try await operations.previewCopy(groups: [[first], [second]], primary: fixture.destination)
        let items = job.items
        let originalDirectory = fixture.destination.appending(path: "Earlier in plan")
        let firstVerifiedDirectory = fixture.destination.appending(path: "First to verify")
        let waiting = Set(items.map { CopyDestinations.captureID(for: $0.destination) })
        let mailbox = TransferProgressMailbox()
        for (completed, folder) in [(0, nil), (1, firstVerifiedDirectory), (2, originalDirectory)] as [(Int, URL?)] {
            let released = completed == 0 ? [] : [CopyDestinations.captureID(for: items[completed - 1].destination)]
            let updated = completed == 0 ? [] : [items[completed - 1]]
            mailbox.append(TransferProgressUpdate(
                jobID: job.id, primary: TransferFileProgress(completed: completed, total: 2),
                backup: TransferFileProgress(completed: 0, total: 0), completedCount: completed,
                failedCount: 0, totalCount: 2, verifiedPrimaryDirectory: folder,
                newlyVerifiedPrimaryDirectories: folder.map { [$0] } ?? [],
                releasedCaptureIDs: Set(released), releasedImages: updated.map(\.destination), updatedItems: updated
            ))
        }

        let batch = mailbox.take()
        #expect(batch.progress?.jobID == job.id)
        #expect(batch.progress?.completedCount == 2)
        #expect(batch.releasedCaptureIDs == waiting)
        #expect(batch.releasedImages == Set(items.map(\.destination)))
        #expect(Set(batch.itemsByID.keys) == Set(items.map(\.id)))
        #expect(batch.firstVerifiedPrimaryDirectory == firstVerifiedDirectory)
        #expect(batch.newlyVerifiedPrimaryDirectories == [firstVerifiedDirectory, originalDirectory])
        let drained = mailbox.take()
        #expect(drained.progress == nil)
        #expect(drained.releasedCaptureIDs.isEmpty)
        #expect(drained.releasedImages.isEmpty)
        #expect(drained.itemsByID.isEmpty)
        #expect(drained.firstVerifiedPrimaryDirectory == nil)
        #expect(drained.newlyVerifiedPrimaryDirectories.isEmpty)
    }

    @Test func dismissingIngestCancelsItsPreviewTask() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let card = try fixture.folder("Card")
        _ = try fixture.write("Frame.JPG", under: card, contents: "photo")
        let (workspace, _) = try await fixture.open()
        defer { workspace.tabs.forEach(workspace.close) }
        workspace.beginIngest()
        let draft = try #require(workspace.ingestDraft)
        draft.primary = FolderLease(fixture.destination)
        draft.ingestOptions = IngestOptions(folderPattern: "Unconfirmed", incremental: true)
        workspace.addIngestFolders([FolderLease(card)], to: draft)
        for scan in draft.ingestScans.values { await scan.value }
        let prepare = try #require(workspace.previewTransfer(draft))

        workspace.transferWorkflow.draft = nil
        #expect(prepare.isCancelled)
        await prepare.value
        #expect(draft.ingestPreview == nil)
        #expect(!draft.preparing)
        #expect(!FileManager.default.fileExists(atPath: fixture.destination.appendingPathComponent("Unconfirmed").path))
    }

    @Test func loadedTemplateValuesStayWithTheIngestWhenTheTemplateChanges() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let card = try fixture.folder("Card")
        let photo = try fixture.write("Frame.JPG", under: card, contents: "photo")
        let (workspace, _) = try await fixture.open()
        workspace.preferences.metadataWriteMode = .sidecar
        defer { workspace.tabs.forEach(workspace.close) }
        _ = workspace.templateLibrary.saveCurrentCaptionTemplate(CaptionTemplate(caption: "Current template"))
        let named = try workspace.saveNamedCaptionTemplate(CaptionTemplate(caption: "Reviewed ingest"), named: "Desk")
        workspace.beginIngest()
        let draft = try #require(workspace.ingestDraft)
        draft.primary = FolderLease(fixture.destination)
        workspace.setIngestOptions(IngestOptions(), in: draft)
        workspace.addIngestFolders([FolderLease(card)], to: draft)
        for scan in draft.ingestScans.values { await scan.value }

        #expect(!workspace.loadIngestTemplate(.named(UUID()), in: draft))
        #expect(draft.ingestOptions.template == nil)
        #expect(workspace.loadIngestTemplate(.named(named.id), in: draft))
        #expect(draft.ingestOptions.template == .named(named.id))
        #expect(draft.ingestOptions.metadata.caption == "Reviewed ingest")
        let planning = try #require(workspace.previewTransfer(draft))
        _ = try workspace.renameNamedCaptionTemplate(named.id, to: "Renamed desk")
        _ = try workspace.saveNamedCaptionTemplate(CaptionTemplate(caption: "Later ingest"), named: "Renamed desk")
        await planning.value
        let preview = try #require(draft.ingestPreview, Comment(rawValue: draft.error ?? "Ingest review unavailable"))
        #expect(draft.review?.template.name == "Desk")

        try workspace.deleteNamedCaptionTemplate(named.id)
        let committing = try #require(workspace.commitTransfer(draft))
        await committing.value
        await workspace.transferTask?.value
        let sidecar = try await workspace.metadata.read(preview.primary.appending(path: "Frame.JPG.xmp"))
        #expect(sidecar.metadata.caption == "Reviewed ingest")
        #expect(try Data(contentsOf: preview.primary.appending(path: "Frame.JPG")) == Data(contentsOf: photo))
        #expect(!FileManager.default.fileExists(atPath: card.appending(path: "Frame.JPG.xmp").path))
        // The next ingest starts from these values, with the deleted template no longer named.
        #expect(workspace.saved.ingestOptions?.metadata.caption == "Reviewed ingest")
        #expect(workspace.ingestTemplateName(workspace.saved.ingestOptions?.template) == nil)
        if let flush = workspace.flushPendingSaves() { #expect(await flush.value) }
    }

    @Test func editingFieldsKeepsTheChosenTemplateAndLoadingOneCanBeUndone() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (workspace, _) = try await fixture.open()
        defer { workspace.tabs.forEach(workspace.close) }
        workspace.beginIngest()
        let draft = try #require(workspace.ingestDraft)
        let opened = draft.ingestTemplateState
        let commercial = try #require(IngestMetadataPresets.templates.first { $0.name == "Commercial" })

        #expect(workspace.loadIngestTemplate(.named(commercial.id), in: draft))
        #expect(draft.ingestOptions.template == .named(commercial.id))
        #expect(workspace.metadataLayout(for: .ingest) == MetadataLocation.ingest.initial)
        var edited = draft.ingestOptions
        edited.metadata.editTemplateText("Edited caption", for: .caption)
        workspace.setIngestOptions(edited, in: draft)
        #expect(draft.ingestOptions.template == .named(commercial.id))
        #expect(draft.ingestOptions.metadata.caption == "Edited caption")

        // Choosing the template shown again puts back its values.
        #expect(workspace.loadIngestTemplate(.named(commercial.id), in: draft))
        #expect(draft.ingestOptions.metadata == commercial.template)
        #expect(workspace.setIngestTemplateState(opened, in: draft))
        #expect(draft.ingestTemplateState == opened)

        // A template's place goes to the location fields, which apply to every photo.
        var located = CaptionTemplate(caption: "On location")
        located.editTemplateIPTC(.text("Lyon"), for: .city)
        located.editTemplateIPTC(.text("France"), for: .country)
        let lyon = try workspace.saveNamedCaptionTemplate(located, named: "Lyon")
        #expect(workspace.loadIngestTemplate(.named(lyon.id), in: draft))
        #expect(draft.ingestLocationOverrides == TemplateLocations(city: "Lyon", country: "France"))
        #expect(!draft.ingestOptions.metadata.isApplied(.iptc(.city)))
        let patch = try #require(workspace.ingestMetadataRules(for: draft).patch)
        #expect(patch.iptc[.city] == nil)
        #expect(patch.caption == .set("On location"))

        // Saving as a template keeps the place typed in the location fields.
        workspace.setIngestLocationOverrides(TemplateLocations(city: "Paris", country: "France"), in: draft)
        try workspace.saveIngestTemplate(named: "Paris", from: draft)
        let paris = try #require(workspace.templateLibrary.namedPresets.first { $0.name == "Paris" })
        #expect(draft.ingestOptions.template == .named(paris.id))
        #expect(paris.template.iptcValue(for: .city) == .text("Paris"))
        #expect(paris.template.caption == "On location")
        draft.ingestOptions.metadata.editTemplateText("A new assignment", for: .caption)
        try workspace.saveIngestTemplate(named: "PARIS", from: draft)
        let replacement = try #require(workspace.templateLibrary.namedPresets.first { $0.id == paris.id })
        #expect(replacement.template.caption == "A new assignment")
        let undo = UndoManager()
        undo.groupsByEvent = false
        undo.beginUndoGrouping()
        try workspace.deleteIngestTemplate(replacement, from: draft, undoManager: undo)
        undo.endUndoGrouping()
        #expect(undo.undoActionName == "Delete Template" && draft.ingestOptions.template == nil)
        undo.undo()
        #expect(workspace.templateLibrary.namedPresets.contains(replacement))
        #expect(draft.ingestOptions.template == .named(paris.id))
        undo.redo()
        #expect(draft.ingestOptions.template == nil)
        #expect(!workspace.templateLibrary.namedPresets.contains { $0.id == paris.id })
        #expect(draft.ingestOptions.metadata.caption == "A new assignment")
        #expect(draft.ingestLocationOverrides[.city].text == "Paris")
    }

    @Test(arguments: [false, true])
    func fieldApplyCheckboxControlsTransferOutput(apply: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let card = try fixture.folder("Card")
        let existing = try fixture.write("Frame.xmp", under: card, contents: Self.sourceXMP)
        _ = try fixture.write("Frame.JPG", under: card, contents: "photo with a sidecar")
        _ = try fixture.write("Other.JPG", under: card, contents: "photo without a sidecar")
        let (workspace, _) = try await fixture.open()
        workspace.preferences.metadataWriteMode = .sidecar
        defer { workspace.tabs.forEach(workspace.close) }
        let named = try workspace.saveNamedCaptionTemplate(CaptionTemplate(caption: "Desk caption"), named: "Desk")
        workspace.beginIngest()
        let draft = try #require(workspace.ingestDraft)
        draft.primary = FolderLease(fixture.destination)
        workspace.addIngestFolders([FolderLease(card)], to: draft)
        for scan in draft.ingestScans.values { await scan.value }

        workspace.setIngestOptions(IngestOptions(), in: draft)
        #expect(workspace.loadIngestTemplate(.named(named.id), in: draft))
        await (try #require(workspace.previewTransfer(draft))).value
        #expect(draft.review?.template.name == "Desk")
        var options = draft.ingestOptions
        options.metadata.setApplied(false, for: .common(.caption))
        workspace.setIngestOptions(options, in: draft)
        #expect(draft.ingestPreview == nil)
        #expect(draft.ingestOptions.template == .named(named.id))
        if apply {
            options.metadata.setApplied(true, for: .common(.caption))
            workspace.setIngestOptions(options, in: draft)
        }

        await (try #require(workspace.previewTransfer(draft))).value
        let preview = try #require(draft.ingestPreview, Comment(rawValue: draft.error ?? "Ingest review unavailable"))
        #expect(draft.review?.template.name == "Desk")
        #expect(draft.review?.template.hasChanges == apply)
        await (try #require(workspace.commitTransfer(draft))).value
        await workspace.transferTask?.value

        let copied = preview.primary.appending(path: "Frame.xmp")
        let generated = preview.primary.appending(path: "Other.JPG.xmp")
        if apply {
            let result = try await workspace.metadata.read(copied)
            #expect(result.metadata.caption == "Desk caption")
            #expect(result.metadata.keywords == ["from card"])
            #expect(try await workspace.metadata.read(generated).metadata.caption == "Desk caption")
        } else {
            #expect(try Data(contentsOf: copied) == Data(contentsOf: existing))
            #expect(!FileManager.default.fileExists(atPath: generated.path))
        }
        #expect(try String(contentsOf: existing, encoding: .utf8) == Self.sourceXMP)
        if let flush = workspace.flushPendingSaves() { #expect(await flush.value) }
    }

    @Test(arguments: [false, true])
    func inactiveIngestTemplateIsNamedInReviewAndKeepsExistingMetadata(useNamedTemplate: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let card = try fixture.folder("Card")
        let photo = try fixture.write("Frame.JPG", under: card, contents: "photo")
        let sidecar = try fixture.write("Frame.xmp", under: card, contents: Self.sourceXMP)
        let other = try fixture.write("Other.JPG", under: card, contents: "another photo")
        let (workspace, _) = try await fixture.open()
        defer { workspace.tabs.forEach(workspace.close) }
        var template = CaptionTemplate(caption: "Dormant caption")
        template.setApplied(false, for: .common(.caption))
        #expect(template.hasStoredValues && !template.hasContent)
        _ = workspace.templateLibrary.saveCurrentCaptionTemplate(template)
        let named = useNamedTemplate ? try workspace.saveNamedCaptionTemplate(template, named: "Desk") : nil
        workspace.beginIngest()
        let draft = try #require(workspace.ingestDraft)
        draft.primary = FolderLease(fixture.destination)
        workspace.addIngestFolders([FolderLease(card)], to: draft)
        for scan in draft.ingestScans.values { await scan.value }
        workspace.setIngestOptions(IngestOptions(), in: draft)
        let choice: IngestTemplateChoice = named.map { .named($0.id) } ?? .current
        #expect(workspace.loadIngestTemplate(choice, in: draft))
        #expect(workspace.ingestMetadataRules(for: draft).patch == nil)

        let planning = try #require(workspace.previewTransfer(draft))
        await planning.value
        let preview = try #require(draft.ingestPreview, Comment(rawValue: draft.error ?? "Ingest review unavailable"))
        #expect(draft.review?.template.name == (named?.name ?? "Current Template"))
        #expect(draft.review?.template.hasChanges == false)
        #expect(!FileManager.default.fileExists(atPath: preview.primary.appending(path: "Frame.xmp").path))

        let committing = try #require(workspace.commitTransfer(draft))
        await committing.value
        await workspace.transferTask?.value
        for file in [photo, sidecar, other] {
            #expect(try Data(contentsOf: preview.primary.appending(path: file.lastPathComponent)) == Data(contentsOf: file))
        }
        #expect(!FileManager.default.fileExists(atPath: preview.primary.appending(path: "Other.xmp").path))
        #expect(workspace.templateLibrary.current == template)
        #expect(workspace.templateLibrary.namedPresets.first == named)
        #expect(workspace.saved.ingestOptions?.template == choice)
        if let flush = workspace.flushPendingSaves() { #expect(await flush.value) }
    }

    @Test func pendingRAWDoesNotHideAnExistingTIFFOrTakeItsSelection() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let card = try fixture.folder("Card")
        let raw = try fixture.write("Frame.NEF", under: card, contents: "new RAW")
        let xmp = try fixture.write("Frame.xmp", under: card, contents: Self.sourceXMP)
        let tiff = try fixture.write("Frame.TIFF", under: fixture.review, contents: "existing edit")
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        tab.watcher = nil
        let photo = try #require(tab.captures.first)
        tab.selection = [photo.id]
        tab.reference = photo.id
        let operations = try #require(workspace.operations)
        var job = try await operations.previewCopy(groups: [[raw, xmp]], primary: fixture.review)
        job.recordedManualIngest = true
        let incoming = job.items[0].destination
        let reservation = try #require(TransferReservation(job: job))
        workspace.transferWorkflow.reservations = [job.id: reservation]
        #expect(reservation.captureIDs.contains(CopyDestinations.captureID(for: PhotoLibrary.resolvedMemberURL(tiff))))
        #expect(workspace.reviewableIngestCaptures(tab.captures, in: tab) == nil)
        try FileManager.default.copyItem(at: raw, to: incoming)
        job.items[0].status = .complete
        #expect(job.copyDestinations.waitingImages == [incoming])
        workspace.refresh()
        while let scan = tab.scanTask { await scan.value }
        #expect(tab.withheldIngestImages.contains(incoming.path))
        #expect(tab.captures.map(\.primary.url) == [tiff])
        #expect(tab.pinned?.primary.url == tiff)
        #expect(tab.selection == Set(tab.pinned.map { [$0.id] } ?? []))
        try FileManager.default.copyItem(at: xmp, to: job.items[1].destination)
        workspace.transferWorkflow.reservations = [:]
        workspace.refresh()
        while let scan = tab.scanTask { await scan.value }
        #expect(tab.captures.count == 2)
        #expect(tab.pinned?.primary.url == tiff)
        #expect(tab.selection == Set(tab.pinned.map { [$0.id] } ?? []))
        #expect(tab.focused?.primary.url == tiff)
    }

    @Test func sameStemIngestSlotsHaveUniqueIdentities() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let card = try fixture.folder("Card")
        let jpg = card.appending(path: "Alpha.JPG")
        try writeDatedJPEG(to: jpg)
        let source = try #require(CGImageSourceCreateWithURL(jpg as CFURL, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let tif = card.appending(path: "Alpha.tif")
        let output = try #require(CGImageDestinationCreateWithURL(tif as CFURL, UTType.tiff.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(output, image, nil)
        try #require(CGImageDestinationFinalize(output))
        let names = ["Alpha.JPG", "Alpha.tif"]
        let reached = OSAllocatedUnfairLock(initialState: Set<String>())
        let gates = Dictionary(uniqueKeysWithValues: names.map { ($0, DispatchSemaphore(value: 0)) })
        let (workspace, _) = try await fixture.open(transferFault: { item, checkpoint in
            let name = item.source.lastPathComponent
            guard item.role == .primary, let gate = gates[name], case .beforePublish = checkpoint else { return }
            reached.withLock { _ = $0.insert(name) }
            guard gate.wait(timeout: .now() + .seconds(20)) == .success else {
                throw FileOperationError.journal("The ingest test did not release \(name).")
            }
        })
        defer {
            for gate in gates.values { gate.signal() }
            workspace.tabs.forEach(workspace.close)
        }
        workspace.beginIngest()
        let draft = try #require(workspace.ingestDraft)
        draft.primary = FolderLease(fixture.destination)
        draft.ingestOptions = IngestOptions(folderPattern: "Assignment", filenamePattern: "{original}")
        workspace.addIngestFolders([FolderLease(card)], to: draft)
        for task in draft.ingestScans.values { await task.value }
        await (try #require(workspace.previewTransfer(draft))).value
        let preview = try #require(draft.ingestPreview, Comment(rawValue: draft.error ?? "Ingest preview unavailable"))
        let firstFolder = preview.primary.appending(path: "Assignment", directoryHint: .isDirectory)
        #expect(!FileManager.default.fileExists(atPath: firstFolder.path))

        await (try #require(workspace.commitTransfer(draft))).value
        let transfer = try #require(workspace.transferTask)
        try await waitForIngest("before first publish") {
            reached.withLock { !$0.isEmpty } && workspace.activeTab?.lease.url.path == firstFolder.path
        }
        let opened = try #require(workspace.activeTab)
        let slots = opened.plannedIngestSlots
        #expect(opened.showsPlannedIngestSlots)
        #expect(Set(slots.map(\.filename)) == ["Alpha.JPG", "Alpha.tif"])
        #expect(Set(slots.map(\.id)).count == 2)
        for gate in gates.values { gate.signal() }
        await transfer.value
        let photos = try await scanTestCaptures(in: firstFolder)
        #expect(photos.count == 2)
        #expect(Set(photos.map(\.id)).count == 2)
    }

    @Test func manualIngestWaitsForCompanionsAndReusesTheFirstOutputTab() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let card = try fixture.folder("Card")
        _ = try fixture.write("DCIM/100MEDIA/Alpha.ARW", under: card, contents: "raw of first capture")
        _ = try fixture.write("DCIM/100MEDIA/Alpha.JPG", under: card, contents: "first capture")
        _ = try fixture.write("DCIM/100MEDIA/Alpha.xmp", under: card, contents: Self.sourceXMP)
        _ = try fixture.write("DCIM/200MEDIA/Zulu.JPG", under: card, contents: "later capture")
        _ = try fixture.write("Previous.JPG", under: fixture.review, contents: "previous take")
        let names = ["Alpha.ARW", "Alpha.JPG", "Alpha.xmp", "Zulu.JPG"]
        let reached = OSAllocatedUnfairLock(initialState: Set<String>())
        let gates = Dictionary(uniqueKeysWithValues: names.map { ($0, DispatchSemaphore(value: 0)) })
        let (workspace, originalTab) = try await fixture.open(transferFault: { item, checkpoint in
            let name = item.source.lastPathComponent
            guard item.role == .primary, let gate = gates[name], case .beforePublish = checkpoint else { return }
            reached.withLock { _ = $0.insert(name) }
            guard gate.wait(timeout: .now() + .seconds(20)) == .success else {
                throw FileOperationError.journal("The ingest test did not release \(name).")
            }
        })
        defer {
            for gate in gates.values { gate.signal() }
            workspace.tabs.forEach(workspace.close)
        }
        let previous = try #require(originalTab.captures.first?.id)
        originalTab.focus = previous
        originalTab.selection = [previous]
        var presentations: [ReviewWindow] = []
        workspace.presentReviewWindow = { presentations.append($0) }

        workspace.beginIngest()
        let draft = try #require(workspace.ingestDraft)
        draft.primary = FolderLease(fixture.destination)
        draft.ingestOptions = IngestOptions(folderPattern: "Assignment", filenamePattern: "Copy-{original}")
        workspace.addIngestFolders([FolderLease(card)], to: draft)
        for task in draft.ingestScans.values { await task.value }
        await (try #require(workspace.previewTransfer(draft))).value
        let preview = try #require(draft.ingestPreview, Comment(rawValue: draft.error ?? "Ingest preview unavailable"))
        let firstFolder = preview.primary.appending(path: "Assignment", directoryHint: .isDirectory)
        let firstPhoto = firstFolder.appending(path: "Copy-Alpha.ARW")
        let laterPhoto = firstFolder.appending(path: "Copy-Zulu.JPG")
        #expect(preview.items.first?.destination.path == firstPhoto.path)
        #expect(preview.items.last?.destination.path == laterPhoto.path)
        #expect(!FileManager.default.fileExists(atPath: firstFolder.path))

        await (try #require(workspace.commitTransfer(draft))).value
        let transfer = try #require(workspace.transferTask)
        let inspection: Result<Void, any Error>
        do {
            try await waitForIngest("initial progress before publication") {
                reached.withLock { $0.contains("Alpha.ARW") } && workspace.liveTransferProgress?.primary.total == 4
                    && workspace.activeTab?.lease.url.path == firstFolder.path
            }
            let openedTab = try #require(workspace.activeTab)
            #expect(workspace.dialog == nil)
            #expect(workspace.runningTransfer)
            #expect(workspace.tabs.map(\.id) == [originalTab.id, openedTab.id])
            #expect(presentations == [.contactSheet])
            #expect(workspace.liveTransferProgress?.primary.completed == 0)
            #expect(FileManager.default.fileExists(atPath: firstFolder.path))
            #expect(!FileManager.default.fileExists(atPath: firstPhoto.path))
            #expect(!FileManager.default.fileExists(atPath: laterPhoto.path))
            #expect(openedTab.showsPlannedIngestSlots)
            #expect(openedTab.plannedIngestSlots.map(\.filename) == [firstPhoto.lastPathComponent, laterPhoto.lastPathComponent])
            let firstSlot = try #require(openedTab.plannedIngestSlots.first)
            #expect(Set(firstSlot.imageURLs.map(\.lastPathComponent)) == ["Copy-Alpha.ARW", "Copy-Alpha.JPG"])
            #expect(openedTab.visible.isEmpty)
            #expect(openedTab.focus == nil)
            #expect(openedTab.selection.isEmpty)
            let operations = try #require(workspace.operations)
            let jobID = try #require(workspace.currentJob?.id)
            let recorded = try #require(try await operations.historyReader.job(id: jobID))
            #expect(recorded.items.map(\.destination) == preview.items.map(\.destination))
            #expect(recorded.ingestFinishAction == .openFirst)

            gates["Alpha.ARW"]?.signal()
            gates["Alpha.JPG"]?.signal()
            try await waitForIngest("the sidecar pause") { reached.withLock { $0.contains("Alpha.xmp") } }
            #expect(FileManager.default.fileExists(atPath: firstPhoto.path))
            #expect(!FileManager.default.fileExists(atPath: firstFolder.appending(path: "Copy-Alpha.xmp").path))
            // A manual return to this folder reuses the tab created for the confirmed plan.
            workspace.activate(originalTab)
            workspace.addTab(FolderLease(firstFolder))
            #expect(workspace.tabs.map(\.id) == [originalTab.id, openedTab.id])
            openedTab.watcher = nil
            let heldID = CopyDestinations.captureID(for: firstPhoto)
            workspace.refresh()
            while let scan = openedTab.scanTask { await scan.value }
            try await waitForIngest("the scan to withhold the published JPEG") {
                openedTab.withheldIngestImages.contains(firstPhoto.path)
            }
            #expect(openedTab.captures.isEmpty)
            #expect(openedTab.visible.isEmpty)
            #expect(openedTab.plannedIngestSlots.first?.id == firstSlot.id)
            #expect(workspace.activeTab === openedTab)
            let outputRootID = try #require(workspace.sidebarRoots.roots.first { $0.path == firstFolder.path }).id
            #expect(workspace.transferReservations?[jobID]?.captureIDs.contains(heldID) == true)

            gates["Alpha.xmp"]?.signal()
            try await waitForIngest("the first capture to be released while the later capture is paused") {
                reached.withLock { $0.contains("Zulu.JPG") } && openedTab.captures.first?.filename == firstPhoto.lastPathComponent
            }
            let capture = try #require(openedTab.captures.first)
            #expect(capture.filename == firstSlot.filename)
            #expect(!openedTab.plannedIngestSlots.contains(firstSlot))
            #expect(capture.primary.url.resolvingSymlinksInPath().path == firstPhoto.path)
            #expect(Set(capture.files.map(\.url.lastPathComponent)) == ["Copy-Alpha.ARW", "Copy-Alpha.JPG", "Copy-Alpha.xmp"])
            #expect(workspace.activeID == openedTab.id)
            #expect(workspace.tabs.map(\.id) == [originalTab.id, openedTab.id])
            #expect(workspace.sidebarRoots.roots.filter { $0.path == firstFolder.path }.map(\.id) == [outputRootID])
            #expect(originalTab.focus == previous)
            #expect(originalTab.selection == [previous])
            // Publication leaves the selected tab in place.
            #expect(presentations == [.contactSheet])
            #expect(!FileManager.default.fileExists(atPath: laterPhoto.path))
            #expect(workspace.liveTransferProgress?.primary.completed == 3)
            #expect(workspace.transferBlock(for: capture) == nil)
            #expect(workspace.transferReservations?[jobID]?.captureIDs.contains(CopyDestinations.captureID(for: laterPhoto)) == true)
            workspace.activate(originalTab)
            inspection = .success(())
        } catch {
            inspection = .failure(error)
        }

        for gate in gates.values { gate.signal() }
        await transfer.value
        await workspace.historyTask?.value
        try inspection.get()
        #expect(workspace.activeID == originalTab.id)
        #expect(workspace.tabs.count == 2)
        #expect(workspace.tabs.contains { $0.lease.url.path == laterPhoto.deletingLastPathComponent().path })
        #expect(presentations == [.contactSheet])
        #expect(workspace.tabs.allSatisfy { $0.plannedIngestSlots.isEmpty })
        #expect(workspace.currentJob?.isComplete == true)
        #expect(try String(contentsOf: laterPhoto, encoding: .utf8) == "later capture")
    }

    @Test(arguments: [false, true])
    func threeDateOutputsOpenDuringIngestWithoutInterruptingCulling(_ changesTabsBeforeFirst: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let card = try fixture.folder("Card")
        let dates = ["2024:02:27 12:00:00", "2024:02:27 12:00:01", "2024:02:28 12:00:00",
                     "2024:02:29 12:00:00", "2024:02:29 12:00:01"]
        let names = ["Alpha.JPG", "Bravo.JPG", "Charlie.JPG", "Delta.JPG", "Echo.JPG"]
        for (name, date) in zip(names, dates) {
            try writeDatedJPEG(to: card.appending(path: name), capturedAt: date)
        }
        _ = try fixture.write("Alpha.xmp", under: card, contents: Self.sourceXMP)
        _ = try fixture.write("Previous.JPG", under: fixture.review, contents: "previous take")
        let reached = OSAllocatedUnfairLock(initialState: Set<String>())
        let gates = Dictionary(uniqueKeysWithValues: (names + ["Alpha.xmp"]).map { ($0, DispatchSemaphore(value: 0)) })
        let (workspace, originalTab) = try await fixture.open(transferFault: { item, checkpoint in
            let name = item.source.lastPathComponent
            guard item.role == .primary, let gate = gates[name], case .beforePublish = checkpoint else { return }
            reached.withLock { _ = $0.insert(name) }
            guard gate.wait(timeout: .now() + .seconds(20)) == .success else {
                throw FileOperationError.journal("The ingest test did not release \(name).")
            }
        })
        defer {
            for gate in gates.values { gate.signal() }
            workspace.tabs.forEach(workspace.close)
        }
        let previous = try #require(originalTab.captures.first?.id)
        originalTab.choose(previous, extending: false, toggling: false)
        var presentations: [ReviewWindow] = []
        workspace.presentReviewWindow = { presentations.append($0) }
        workspace.beginIngest()
        let draft = try #require(workspace.ingestDraft)
        draft.primary = FolderLease(fixture.destination)
        draft.ingestOptions = IngestOptions(folderPattern: "{datesort}_Desk", filenamePattern: "{original}")
        workspace.addIngestFolders([FolderLease(card)], to: draft)
        for scan in draft.ingestScans.values { await scan.value }
        let starting = try #require(workspace.startIngest(draft))
        let request = try #require(draft.previewRequest)
        if changesTabsBeforeFirst {
            let otherFolder = try fixture.folder("Other Review")
            workspace.addTab(FolderLease(otherFolder))
            // Returning during planning must also cancel automatic activation.
            workspace.activate(originalTab)
        }
        await starting.value
        let transfer = try #require(workspace.transferTask)
        let outputRoot = try #require(draft.primary).url
        let folders = ["20240227_Desk", "20240228_Desk", "20240229_Desk"].map {
            outputRoot.appending(path: $0)
        }
        let inspection: Result<Void, any Error>
        do {
            try await waitForIngest("the first planned folder before publication") {
                reached.withLock { $0.contains("Alpha.JPG") }
                    && workspace.tabs.contains {
                        $0.lease.url.path == folders[0].path && !$0.plannedIngestSlots.isEmpty
                    }
            }
            let firstTab = try #require(workspace.tabs.first { $0.lease.url.path == folders[0].path })
            let activity = try #require(workspace.displayedJobStatuses.first { $0.workflow == .ingest })
            #expect(activity.phase == .running)
            #expect(activity.id == request)
            #expect(workspace.currentJob?.id == request)
            #expect(activity.progress?.completed == 0)
            #expect((activity.progress?.total ?? 0) > 0)
            #expect(workspace.runningTransfer)
            #expect(workspace.dialog == nil)
            #expect(workspace.tabs.count == (changesTabsBeforeFirst ? 3 : 2))
            #expect(workspace.activeID == (changesTabsBeforeFirst ? originalTab.id : firstTab.id))
            #expect(presentations == (changesTabsBeforeFirst ? [] : [.contactSheet]))
            #expect(firstTab.plannedIngestSlots.map(\.filename) == ["Alpha.JPG", "Bravo.JPG"])
            #expect(firstTab.visible.isEmpty)
            #expect(!workspace.tabs.contains { $0.lease.url.path == folders[1].path || $0.lease.url.path == folders[2].path })
            gates["Alpha.JPG"]?.signal()
            try await waitForIngest("the first photo's unfinished companion") { reached.withLock { $0.contains("Alpha.xmp") } }
            #expect(firstTab.visible.isEmpty)
            gates["Alpha.xmp"]?.signal()
            try await waitForIngest("the first verified output while the next photo is paused") {
                reached.withLock { $0.contains("Bravo.JPG") }
                    && workspace.tabs.contains(where: { $0.lease.url.path == folders[0].path })
            }
            #expect(workspace.tabs.first { $0.lease.url.path == folders[0].path } === firstTab)
            #expect(workspace.runningTransfer)
            #expect(workspace.activeID == (changesTabsBeforeFirst ? originalTab.id : firstTab.id))
            #expect(presentations == (changesTabsBeforeFirst ? [] : [.contactSheet]))
            #expect(workspace.sidebarRoots.roots.filter { $0.path == folders[0].path }.count == 1)
            if changesTabsBeforeFirst {
                #expect(workspace.browser.isSuspended(firstTab))
                #expect(firstTab.captures.isEmpty)
            }
            workspace.activate(firstTab)
            while let scan = firstTab.scanTask { await scan.value }
            #expect(firstTab.visible.count == 1)
            #expect(workspace.transferBlock(for: try #require(firstTab.visible.first)) == nil)
            let first = try #require(firstTab.visible.first)
            firstTab.choose(first.id, extending: false, toggling: false)
            firstTab.mode = .preview
            gates["Bravo.JPG"]?.signal()
            try await waitForIngest("the next output's unpublished photo") { reached.withLock { $0.contains("Charlie.JPG") } }
            gates["Charlie.JPG"]?.signal()
            try await waitForIngest("the second verified output before the third publishes") {
                reached.withLock { $0.contains("Delta.JPG") } && firstTab.visible.count == 2
                    && workspace.tabs.contains(where: { $0.lease.url.path == folders[1].path })
            }
            let secondTab = try #require(workspace.tabs.first { $0.lease.url.path == folders[1].path })
            #expect(workspace.runningTransfer)
            #expect(!FileManager.default.fileExists(atPath: folders[2].appending(path: "Delta.JPG").path))
            #expect(try Data(contentsOf: folders[1].appending(path: "Charlie.JPG")) == Data(contentsOf: card.appending(path: "Charlie.JPG")))
            #expect(workspace.browser.isSuspended(secondTab))
            #expect(secondTab.captures.isEmpty)
            #expect(workspace.sidebarRoots.roots.filter { $0.path == folders[1].path }.count == 1)
            #expect(workspace.activeID == firstTab.id)
            #expect(firstTab.focus == first.id)
            #expect(firstTab.selection == [first.id])
            #expect(firstTab.mode == .preview)
            #expect(workspace.tabs.filter { $0.lease.url.path == folders[0].path }.count == 1)
            let selected = try #require(firstTab.visible.first { $0.filename == "Bravo.JPG" })
            firstTab.choose(selected.id, extending: false, toggling: false)
            if changesTabsBeforeFirst { workspace.activate(originalTab) }
            gates["Delta.JPG"]?.signal()
            try await waitForIngest("the third verified output while the last photo is paused", diagnostics:
                "Paused at \(reached.withLock { $0.sorted() }); expected \(folders.map(\.path)); tabs \(workspace.tabs.map { "\($0.lease.url.path): \($0.captures.map(\.filename)) / visible \($0.visible.count) / \($0.scanError ?? "no error")" })"
            ) {
                reached.withLock { $0.contains("Echo.JPG") }
                    && workspace.tabs.contains(where: { $0.lease.url.path == folders[2].path })
            }
            let thirdTab = try #require(workspace.tabs.first { $0.lease.url.path == folders[2].path })
            #expect(workspace.runningTransfer)
            #expect(try Data(contentsOf: folders[2].appending(path: "Delta.JPG")) == Data(contentsOf: card.appending(path: "Delta.JPG")))
            #expect(workspace.browser.isSuspended(thirdTab))
            #expect(thirdTab.captures.isEmpty)
            #expect(thirdTab.plannedIngestSlots.map(\.filename) == ["Delta.JPG", "Echo.JPG"])
            #expect(workspace.sidebarRoots.roots.filter { $0.path == folders[2].path }.count == 1)
            #expect(workspace.activeID == (changesTabsBeforeFirst ? originalTab.id : firstTab.id))
            #expect(originalTab.focus == previous)
            #expect(originalTab.selection == [previous])
            #expect(firstTab.focus == selected.id)
            #expect(firstTab.selection == [selected.id])
            #expect(firstTab.mode == .preview)
            workspace.activate(originalTab)
            inspection = .success(())
        } catch {
            inspection = .failure(error)
        }
        for gate in gates.values { gate.signal() }
        await transfer.value
        await workspace.historyTask?.value
        try inspection.get()
        #expect(workspace.currentJob?.isComplete == true)
        #expect(workspace.activeID == originalTab.id)
        #expect(originalTab.focus == previous)
        #expect(originalTab.selection == [previous])
        #expect(presentations == (changesTabsBeforeFirst ? [] : [.contactSheet]))
        #expect(workspace.tabs.filter { folders.map(\.path).contains($0.lease.url.path) }.count == 3)
        #expect(workspace.tabs.allSatisfy { $0.plannedIngestSlots.isEmpty })
        #expect(workspace.sidebarRoots.roots.filter { folders.map(\.path).contains($0.path) }.map(\.path) == folders.map(\.path))
        #expect(workspace.dialog == nil)
        #expect(workspace.notice == nil)
        #expect(workspace.currentJob?.items.allSatisfy {
            (try? Data(contentsOf: $0.destination)) == (try? Data(contentsOf: $0.source))
        } == true)
        // Inactive review contexts stay suspended until the user browses to them.
        // Opening every output must scan the verified files without adding roots.
        let rootIDs = workspace.sidebarRoots.roots.map(\.id)
        for (folder, expectedCount) in zip(folders, [2, 1, 2]) {
            let tab = try #require(workspace.tabs.first { $0.lease.url.path == folder.path })
            workspace.activate(tab)
            while let scan = tab.scanTask { await scan.value }
            #expect(tab.visible.count == expectedCount)
            #expect(!workspace.browser.isSuspended(tab))
            if folder == folders[0] {
                let selected = try #require(tab.focused)
                #expect(selected.filename == "Bravo.JPG")
                #expect(tab.selection == [selected.id])
                #expect(tab.mode == .preview)
            }
        }
        workspace.activate(originalTab)
        #expect(workspace.sidebarRoots.roots.map(\.id) == rootIDs)
        #expect(originalTab.focus == previous)
        #expect(originalTab.selection == [previous])
    }

    @Test(arguments: [0, 1])
    func failedAndPendingPrimaryOutputsStayClosed(_ failedOutput: Int) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let card = try fixture.folder("Card")
        let names = ["Alpha", "Bravo", "Charlie"]
        for (index, name) in names.enumerated() {
            try writeDatedJPEG(to: card.appending(path: name + ".JPG"), capturedAt: "2024:02:\(27 + index) 12:00:00")
            _ = try fixture.write(name + ".xmp", under: card, contents: Self.sourceXMP)
        }
        let failedSidecar = names[failedOutput] + ".xmp"
        let (workspace, originalTab) = try await fixture.open(transferFault: { item, checkpoint in
            guard item.role == .primary, item.source.lastPathComponent == failedSidecar, case .beforePublish = checkpoint else { return }
            throw FileOperationError.changed(item.source)
        })
        defer { workspace.tabs.forEach(workspace.close) }
        workspace.beginIngest()
        let draft = try #require(workspace.ingestDraft)
        draft.primary = FolderLease(fixture.destination)
        draft.ingestOptions = IngestOptions(folderPattern: "{datesort}_Desk")
        workspace.addIngestFolders([FolderLease(card)], to: draft)
        for scan in draft.ingestScans.values { await scan.value }
        await (try #require(workspace.startIngest(draft))).value
        await workspace.transferTask?.value
        await workspace.historyTask?.value
        let job = try #require(workspace.currentJob)
        #expect(job.failedCount == 1)
        #expect(!job.isComplete)
        #expect(job.items.last?.status == .pending)
        #expect(workspace.tabs.count == 1 + failedOutput)
        #expect(workspace.tabs.first === originalTab)
        #expect(workspace.tabs.allSatisfy { $0.plannedIngestSlots.isEmpty })
        for index in failedOutput..<3 {
            let path = try #require(draft.primary).url.appending(path: "202402\(27 + index)_Desk").path
            #expect(!workspace.tabs.contains { $0.lease.url.path == path })
        }
        #expect(workspace.operationMessage?.contains("202402\(27 + failedOutput)_Desk/\(failedSidecar)") == true)
        #expect(workspace.notice == nil)
    }

    @Test func backgroundIngestFolderReusesASymlinkWithoutChangingReviewState() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        _ = try fixture.write("Alpha.JPG", under: fixture.destination, contents: "first")
        _ = try fixture.write("Bravo.JPG", under: fixture.destination, contents: "selected")
        let alias = fixture.root.appending(path: "Output Alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: fixture.destination)
        let (workspace, originalTab) = try await fixture.open()
        defer { workspace.tabs.forEach(workspace.close) }
        var presentations: [ReviewWindow] = []
        workspace.presentReviewWindow = { presentations.append($0) }
        workspace.openIngestFolder(fixture.destination, inBackground: false, root: FolderLease(fixture.destination))
        let outputTab = try #require(workspace.activeTab)
        await outputTab.scanTask?.value
        let selected = try #require(outputTab.visible.first { $0.filename == "Bravo.JPG" })
        outputTab.choose(selected.id, extending: false, toggling: false)
        outputTab.mode = .preview
        workspace.activate(originalTab)

        workspace.openIngestFolder(alias, inBackground: true, root: nil)
        workspace.openIngestFolder(fixture.destination, inBackground: true, root: nil)

        #expect(workspace.tabs.count == 2)
        #expect(workspace.activeID == originalTab.id)
        #expect(outputTab.focus == selected.id)
        #expect(outputTab.selection == [selected.id])
        #expect(outputTab.mode == .preview)
        #expect(presentations == [.contactSheet])
    }

    @Test func plainManualIngestRefusesASidecarReassignedAfterReview() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let card = try fixture.folder("Card")
        _ = try fixture.write("Frame.tif", under: card, contents: "developed")
        _ = try fixture.write("Frame.xmp", under: card, contents: Self.sourceXMP)
        let (workspace, _) = try await fixture.open()
        defer { workspace.tabs.forEach(workspace.close) }
        workspace.preferences.automaticLocationLookupEnabled = false
        workspace.beginIngest()
        let draft = try #require(workspace.ingestDraft)
        draft.primary = FolderLease(fixture.destination)
        draft.ingestOptions = IngestOptions(folderPattern: "Assignment", incremental: false)
        workspace.addIngestFolders([FolderLease(card)], to: draft)
        for scan in draft.ingestScans.values { await scan.value }
        await (try #require(workspace.previewTransfer(draft))).value
        let preview = try #require(draft.ingestPreview)
        try #require(preview.skippedCaptureCount == 0 && preview.items.count == 2)
        _ = try fixture.write("Frame.ARW", under: card, contents: "camera")

        await (try #require(workspace.commitTransfer(draft))).value
        #expect(workspace.dialog === draft)
        #expect(draft.ingestSources.first?.problem == "Source changed. Read it again.")
        #expect(workspace.currentJob == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.destination.path).isEmpty)
    }

    @Test func plainIngestChecksTheScannedRevisionBeforePlanning() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let card = try fixture.folder("Card")
        let original = try fixture.write("Frame.JPG", under: card, contents: "reviewed")
        let (workspace, _) = try await fixture.open()
        defer { workspace.tabs.forEach(workspace.close) }
        workspace.preferences.automaticLocationLookupEnabled = false
        workspace.beginIngest()
        let draft = try #require(workspace.ingestDraft)
        draft.primary = FolderLease(fixture.destination)
        draft.ingestOptions = IngestOptions(folderPattern: "Assignment")
        workspace.addIngestFolders([FolderLease(card)], to: draft)
        for scan in draft.ingestScans.values { await scan.value }
        try Data("replaced".utf8).write(to: original, options: .atomic)
        await (try #require(workspace.previewTransfer(draft))).value
        #expect(draft.ingestPreview == nil)
        #expect(draft.error != nil || draft.ingestSources.first?.problem != nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.destination.path).isEmpty)
    }

    @Test func failedManualIngestConfirmationKeepsSetupAndTheExistingContactSheet() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let card = try fixture.folder("Card")
        let image = try fixture.write("Frame.JPG", under: card, contents: "reviewed")
        let (workspace, originalTab) = try await fixture.open()
        defer { workspace.tabs.forEach(workspace.close) }
        var presentations: [ReviewWindow] = []
        workspace.presentReviewWindow = { presentations.append($0) }

        workspace.beginIngest()
        let draft = try #require(workspace.ingestDraft)
        draft.primary = FolderLease(fixture.destination)
        draft.ingestOptions = IngestOptions(folderPattern: "Assignment")
        workspace.addIngestFolders([FolderLease(card)], to: draft)
        for scan in draft.ingestScans.values { await scan.value }
        await (try #require(workspace.previewTransfer(draft))).value
        let preview = try #require(draft.ingestPreview)
        try Data("a changed original".utf8).write(to: image, options: .atomic)

        await (try #require(workspace.commitTransfer(draft))).value
        #expect(workspace.dialog === draft)
        #expect(draft.error != nil)
        #expect(!draft.committing)
        #expect(workspace.currentJob == nil)
        #expect(workspace.transferTask == nil)
        #expect(workspace.activeID == originalTab.id)
        #expect(workspace.tabs.map(\.id) == [originalTab.id])
        #expect(originalTab.plannedIngestSlots.isEmpty)
        #expect(presentations.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: preview.primary.appending(path: "Assignment").path))
    }

    @Test(arguments: [false, true])
    func closingAPlannedIngestTabDoesNotAutomaticallyReopenIt(_ opensFolderManually: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let card = try fixture.folder("Card")
        _ = try fixture.write("Frame.JPG", under: card, contents: "photo")
        let reached = OSAllocatedUnfairLock(initialState: false)
        let gate = DispatchSemaphore(value: 0)
        let (workspace, originalTab) = try await fixture.open(transferFault: { item, checkpoint in
            guard item.role == .primary, item.source.lastPathComponent == "Frame.JPG",
                  case .beforePublish = checkpoint else { return }
            reached.withLock { $0 = true }
            guard gate.wait(timeout: .now() + .seconds(20)) == .success else {
                throw FileOperationError.journal("The ingest test did not release the capture.")
            }
        })
        defer {
            gate.signal()
            workspace.tabs.forEach(workspace.close)
        }
        workspace.beginIngest()
        let draft = try #require(workspace.ingestDraft)
        draft.primary = FolderLease(fixture.destination)
        draft.ingestOptions = IngestOptions(folderPattern: "Assignment", filenamePattern: "{original}")
        workspace.addIngestFolders([FolderLease(card)], to: draft)
        for scan in draft.ingestScans.values { await scan.value }
        await (try #require(workspace.startIngest(draft))).value
        let transfer = try #require(workspace.transferTask)
        let folder = fixture.destination.appending(path: "Assignment").resolvingSymlinksInPath()
        try await waitForIngest("the planned tab while publication is paused") {
            reached.withLock { $0 } && workspace.activeTab?.lease.url.path == folder.path
        }
        let planned = try #require(workspace.activeTab)
        #expect(planned.plannedIngestSlots.map(\.filename) == ["Frame.JPG"])
        workspace.close(planned)
        #expect(workspace.activeTab === originalTab)
        #expect(!workspace.tabs.contains { $0.lease.url.path == folder.path })

        if opensFolderManually {
            workspace.addTab(FolderLease(folder))
            let reopened = try #require(workspace.activeTab)
            #expect(reopened.id != planned.id)
            #expect(reopened.plannedIngestSlots.map(\.filename) == ["Frame.JPG"])
            #expect(reopened.visible.isEmpty)
        }

        gate.signal()
        await transfer.value
        #expect(workspace.currentJob?.isComplete == true)
        #expect(!workspace.tabs.contains { $0.id == planned.id })
        #expect(workspace.tabs.contains { $0.lease.url.path == folder.path } == opensFolderManually)
        if !opensFolderManually { workspace.addTab(FolderLease(folder)) }
        let output = try #require(workspace.activeTab)
        try await waitForIngest("the copied photo after opening the output") { output.visible.count == 1 }
        #expect(output.visible.first?.filename == "Frame.JPG")
        #expect(output.plannedIngestSlots.isEmpty)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_BACKUP_VOLUME"] != nil))
    func verifiedManualPrimaryRemainsReviewableAfterBackupFailure() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let backupVolume = try #require(ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_BACKUP_VOLUME"])
        let backup = URL(filePath: backupVolume, directoryHint: .isDirectory)
            .appending(path: "FrameReviewIngestTest-\(UUID())", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: backup) }
        let card = try fixture.folder("Card")
        _ = try fixture.write("Frame.JPG", under: card, contents: "photo")
        _ = try fixture.write("Frame.xmp", under: card, contents: Self.sourceXMP)
        let (workspace, _) = try await fixture.open(transferFault: { item, checkpoint in
            guard item.role == .backup, item.destination.pathExtension == "xmp", case .beforePublish = checkpoint else { return }
            throw FileOperationError.changed(item.destination.deletingLastPathComponent())
        })
        defer { workspace.tabs.forEach(workspace.close) }

        workspace.beginIngest()
        let draft = try #require(workspace.ingestDraft)
        draft.ingestOptions = IngestOptions(folderPattern: "Assignment")
        let work = FolderLease(fixture.destination)
        let archive = FolderLease(backup)
        workspace.addIngestDestination(archive, name: "Archive", to: draft)
        workspace.addIngestDestination(work, name: "Working", to: draft)
        workspace.moveIngestDestinations([work.url.path], before: archive.url.path, in: draft)
        #expect(draft.primary === work && draft.backup === archive)
        workspace.addIngestFolders([FolderLease(card)], to: draft)
        for scan in draft.ingestScans.values { await scan.value }
        await (try #require(workspace.previewTransfer(draft))).value
        await (try #require(workspace.commitTransfer(draft))).value
        await workspace.transferTask?.value
        await workspace.historyTask?.value
        let primaryTab = try #require(workspace.activeTab)
        try await waitForIngest("the verified primary capture after the backup failed") { primaryTab.captures.count == 1 }

        let job = try #require(workspace.currentJob)
        let capture = try #require(primaryTab.visible.first)
        #expect(primaryTab.lease.url.path == fixture.destination.appending(path: "Assignment").resolvingSymlinksInPath().path)
        #expect(job.copyDestinations.primary.completed == 2)
        #expect(job.copyDestinations.backup.completed == 1)
        #expect(job.failedCount == 1)
        let log = await workspace.jobLog.snapshot(matching: .init(jobID: job.id))
        let outcome = try #require(log.transferResults[job.id])
        #expect(outcome.primary == .init(completed: 2, total: 2))
        #expect(outcome.backup == .init(completed: 1, total: 2))
        #expect(log.entries.contains { $0.context?.role == .backup && $0.context?.failure?.stage == .publishCopy })
        #expect(capture.files.count == 2)
        #expect(workspace.transferBlock(for: capture) == nil)
        #expect(workspace.activeID == primaryTab.id)
        #expect(primaryTab.plannedIngestSlots.isEmpty)
    }

    private func waitForIngest(_ step: String, diagnostics: @autoclosure () -> String = "", until condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(condition(), Comment(rawValue: "Waiting for \(step). \(diagnostics())"))
    }

    @Test func savedWorkspaceDropsOnlyTransferSettingsItCannotRead() throws {
        var saved = SavedWorkspace()
        saved.marks = ["/Card/Frame.JPG": LocalMark(picked: true)]
        saved.creatorDefaults = CaptionTemplate(creator: "Saved Photographer")
        saved.ingestOptions = IngestOptions(slug: "Game", resetsSequenceDaily: true)
        saved.copyPhotoOptions = CopyPhotoOptions(slug: "Edit")
        let current = try JSONDecoder().decode(SavedWorkspace.self, from: JSONEncoder().encode(saved))
        #expect(current.ingestOptions == saved.ingestOptions)
        #expect(current.copyPhotoOptions == saved.copyPhotoOptions)

        var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(saved)) as? [String: Any])
        json["ingestOptions"] = ["jobFolderPattern": "Old", "jobName": "Old"]
        json["copyPhotoOptions"] = ["jobName": "Old"]
        json["copyPhotoPresets"] = [["name": "Old", "options": ["jobName": "Old"]]]
        let restored = try JSONDecoder().decode(SavedWorkspace.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(restored.ingestOptions == nil)
        #expect(restored.copyPhotoOptions == nil)
        #expect(restored.copyPhotoPresets == nil)
        #expect(restored.marks == saved.marks)
        #expect(restored.creatorDefaults == saved.creatorDefaults)
    }

    @Test func sequenceNumbersCarryOverAndResetEachCaptureDate() throws {
        var options = IngestOptions(filenamePattern: "{sequence}", sequenceStart: 5)
        var numbers = IngestSequenceNumbers(options)
        #expect(try numbers.take(on: "2024-02-29") == 5)
        #expect(try numbers.take(on: "2024-03-01") == 6)
        options = numbers.recorded(in: options)
        #expect(options.sequenceStart == 7)
        #expect(options.dailySequences.isEmpty)

        options.resetsSequenceDaily = true
        options.dailySequences = ["2024-02-29": 4]
        numbers = IngestSequenceNumbers(options)
        #expect(try numbers.take(on: "2024-02-29") == 4)
        #expect(try numbers.take(on: "2024-03-01") == 1)
        #expect(try numbers.take(on: "2024-03-01") == 2)
        options = numbers.recorded(in: options)
        #expect(options.sequenceStart == 7)
        #expect(options.dailySequences == ["2024-02-29": 5, "2024-03-01": 3])
        #expect(options.usesCaptureDate)
    }

    @Test func continuousSequenceWrapsAndDailySequenceKeepsItsDate() throws {
        let zone = TimeZone(identifier: "UTC")!
        let date = try Date.ISO8601FormatStyle().parse("2026-12-09T17:15:00Z")
        var options = IngestOptions(sequenceStart: 99_999, sequenceDigits: 5, dailySequences: ["2026-12-09": 37])
        #expect(options.filenameSequenceValue == "99999")
        #expect(options.dailySequenceValue(on: date, timeZone: zone) == "00037")
        var numbers = IngestSequenceNumbers(options)
        #expect(try numbers.take(on: nil) == 99_999)
        #expect(try numbers.take(on: nil) == 1)
        options = numbers.recorded(in: options)
        options.resetsSequenceDaily = true
        options.dailySequences["2026-12-08"] = 100_000
        numbers = IngestSequenceNumbers(options)
        #expect(throws: IngestSequenceError.self) { try numbers.take(on: "2026-12-08") }
        #expect(try numbers.take(on: "2026-12-09") == 37)
        options = numbers.recorded(in: options)
        #expect(options.filenameSequenceValue == "00002")
        #expect(options.dailySequenceValue(on: date, timeZone: zone) == "00038")
    }

    @Test func resetDailyNumbersEachCaptureDateAndContinuesInTheNextIngest() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let first = try fixture.folder("First Card")
        let second = try fixture.folder("Second Card")
        try writeDatedJPEG(to: first.appending(path: "A.JPG"), capturedAt: "2024:02:29 09:00:00")
        try writeDatedJPEG(to: first.appending(path: "B.JPG"), capturedAt: "2024:02:29 10:00:00")
        try writeDatedJPEG(to: first.appending(path: "C.JPG"), capturedAt: "2024:03:01 09:00:00")
        try writeDatedJPEG(to: second.appending(path: "D.JPG"), capturedAt: "2024:02:29 11:00:00")
        try writeDatedJPEG(to: second.appending(path: "E.JPG"), capturedAt: "2024:03:02 09:00:00")
        let (workspace, _) = try await fixture.open()
        defer { workspace.tabs.forEach(workspace.close) }
        workspace.saved.creatorDefaults = CaptionTemplate(credit: "Office Credit")
        workspace.saved.ingestOptions = IngestOptions(
            primaryPath: fixture.destination.path, filenamePattern: "{datesort}_{sequence}",
            sequenceStart: 1, sequenceDigits: 3, resetsSequenceDaily: true,
            metadata: CaptionTemplate(credit: "Pool Credit")
        )

        func ingest(_ card: URL) async throws -> Set<String> {
            workspace.beginIngest()
            let draft = try #require(workspace.ingestDraft)
            draft.primary = FolderLease(fixture.destination)
            workspace.addIngestFolders([FolderLease(card)], to: draft)
            for task in draft.ingestScans.values { await task.value }
            await (try #require(workspace.previewTransfer(draft))).value
            let preview = try #require(draft.ingestPreview, Comment(rawValue: draft.error ?? "Preview unavailable"))
            let firstImage = try #require(preview.items.first { $0.group == 0 && $0.source.pathExtension == "JPG" })
            #expect(try IngestNamingSection.example(for: draft).get() == firstImage.destination.lastPathComponent)
            await (try #require(workspace.commitTransfer(draft))).value
            await workspace.transferTask?.value
            #expect(workspace.currentJob?.isComplete == true)
            let readback = try await workspace.metadata.readEmbedded(firstImage.destination)
            #expect(readback.credit == "Pool Credit")
            return Set(preview.items.map(\.destination.lastPathComponent).filter { $0.hasSuffix(".JPG") })
        }

        #expect(try await ingest(first) == ["20240229_001.JPG", "20240229_002.JPG", "20240301_001.JPG"])
        #expect(workspace.saved.ingestOptions?.dailySequences == ["2024-02-29": 3, "2024-03-01": 2])
        #expect(try await ingest(second) == ["20240229_003.JPG", "20240302_001.JPG"])
        #expect(workspace.saved.ingestOptions?.dailySequences == ["2024-02-29": 4, "2024-03-01": 2, "2024-03-02": 2])
        #expect(workspace.saved.ingestOptions?.sequenceStart == 1)
    }

    @Test func incrementalIngestSkipsAnEarlierCaptureBeforeNamingAndApplyingTheNewTemplate() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let card = try fixture.folder("Card")
        _ = try fixture.write("A.ARW", under: card, contents: "original RAW")
        let sourceHIF = card.appending(path: "A.HIF")
        try writeDatedImage(to: sourceHIF, type: .heic, capturedAt: "2024:02:29 23:55:00")
        let originalHIF = try Data(contentsOf: sourceHIF)
        let (workspace, _) = try await fixture.open()
        defer { workspace.tabs.forEach(workspace.close) }
        workspace.preferences.automaticLocationLookupEnabled = false
        workspace.preferences.metadataWriteMode = .sidecar
        workspace.saved.ingestOptions = IngestOptions(
            primaryPath: fixture.destination.path, folderPattern: "{slug}", slug: "Game",
            filenamePattern: "{slug}_{sequence}", sequenceStart: 1, sequenceDigits: 4, incremental: true,
            metadata: CaptionTemplate(caption: "First selection")
        )

        func plan(_ update: (inout IngestOptions) -> Void = { _ in }) async throws -> IngestDraft {
            workspace.beginIngest()
            let draft = try #require(workspace.ingestDraft)
            draft.primary = FolderLease(fixture.destination)
            update(&draft.ingestOptions)
            workspace.addIngestFolders([FolderLease(card)], to: draft)
            for task in draft.ingestScans.values { await task.value }
            await (try #require(workspace.previewTransfer(draft))).value
            return draft
        }

        let first = try await plan()
        let firstPreview = try #require(first.ingestPreview, Comment(rawValue: first.error ?? "Preview unavailable"))
        #expect(firstPreview.skippedCaptureCount == 0)
        #expect(firstPreview.captureCount == 1)
        #expect(Set(firstPreview.items.map(\.destination.lastPathComponent)) == ["Game_0001.ARW", "Game_0001.HIF", "Game_0001.xmp"])
        await (try #require(workspace.commitTransfer(first))).value
        await workspace.transferTask?.value
        #expect(workspace.currentJob?.isComplete == true)
        #expect(workspace.saved.ingestOptions?.sequenceStart == 2)
        let previousOutputs = try firstPreview.items.map {
            (url: $0.destination, contents: try Data(contentsOf: $0.destination))
        }
        let store = XMPStore()
        let originalSidecar = try #require(previousOutputs.first { $0.url.pathExtension == "xmp" })
        #expect(try await store.read(originalSidecar.url).metadata.caption == "First selection")
        let hif = try #require(previousOutputs.first { $0.url.pathExtension == "HIF" })
        #expect(hif.contents == originalHIF)
        #expect(try PhotoLibrary.currentCapture(containing: hif.url)?.filename == "Game_0001.ARW")

        try writeDatedJPEG(to: card.appending(path: "B.JPG"), capturedAt: "2024:03:01 13:00:00")
        let second = try await plan {
            $0.filenamePattern = "{original}_Revised_{datesort}_{sequence}"
            $0.metadata = CaptionTemplate(caption: "Revised selection")
        }
        let secondPreview = try #require(second.ingestPreview, Comment(rawValue: second.error ?? "Preview unavailable"))
        #expect(secondPreview.skippedCaptureCount == 1)
        #expect(secondPreview.captureCount == 1)
        #expect(Set(secondPreview.items.map(\.destination.lastPathComponent))
                == ["B_Revised_20240301_0002.JPG", "B_Revised_20240301_0002.JPG.xmp"])
        #expect(try IngestNamingSection.example(for: second).get() == "Game/B_Revised_20240301_0002.JPG")
        let inventory = try #require(second.ingestSources.first)
        let previousCapture = try #require(inventory.captures.first { $0.storageStem == "A" })
        let incomingCapture = try #require(inventory.captures.first { $0.storageStem == "B" })
        #expect(inventory.preparedCaptureDay(for: previousCapture, on: .now, timeZone: .current) == nil)
        #expect(inventory.preparedCaptureDay(for: incomingCapture, on: .now, timeZone: .current) == "2024-03-01")
        await (try #require(workspace.commitTransfer(second))).value
        await workspace.transferTask?.value
        #expect(workspace.currentJob?.isComplete == true)
        #expect(workspace.saved.ingestOptions?.sequenceStart == 3)
        for output in previousOutputs {
            #expect(try Data(contentsOf: output.url) == output.contents)
        }
        let newSidecar = try #require(secondPreview.items.first { $0.destination.pathExtension == "xmp" })
        #expect(try await store.read(newSidecar.destination).metadata.caption == "Revised selection")
    }

    @Test func incrementalIngestUsesPersistedFullIngestHistoryAcrossDestinationsAfterAnOutputMoves() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let card = try fixture.folder("Card")
        try writeDatedJPEG(to: card.appending(path: "Frame.JPG"))
        let laterDestination = try fixture.folder("New Destination")
        let oldArchive = try fixture.folder("Archive")
        let (firstWorkspace, _) = try await fixture.open()
        defer { firstWorkspace.tabs.forEach(firstWorkspace.close) }
        firstWorkspace.preferences.automaticLocationLookupEnabled = false
        firstWorkspace.saved.ingestOptions = IngestOptions(
            primaryPath: fixture.destination.path, filenamePattern: "Frame_{sequence}", sequenceStart: 7
        )

        firstWorkspace.beginIngest()
        let first = try #require(firstWorkspace.ingestDraft)
        first.primary = FolderLease(fixture.destination)
        #expect(!first.ingestOptions.incremental)
        firstWorkspace.addIngestFolders([FolderLease(card)], to: first)
        for task in first.ingestScans.values { await task.value }
        await (try #require(firstWorkspace.startIngest(first))).value
        await firstWorkspace.transferTask?.value
        let job = try #require(firstWorkspace.currentJob, Comment(rawValue: first.error ?? "Ingest job unavailable"))
        #expect(job.isComplete)
        let previousOutput = try #require(job.items.first).destination
        let archived = oldArchive.appending(path: previousOutput.lastPathComponent)
        try FileManager.default.moveItem(at: previousOutput, to: archived)
        let archivedBytes = try Data(contentsOf: archived)
        #expect(firstWorkspace.saved.ingestOptions?.sequenceStart == 8)
        if let flush = firstWorkspace.flushPendingSaves() { #expect(await flush.value) }

        let (workspace, _) = try await fixture.open()
        defer { workspace.tabs.forEach(workspace.close) }
        workspace.preferences.automaticLocationLookupEnabled = false
        workspace.beginIngest()
        let repeated = try #require(workspace.ingestDraft)
        repeated.primary = FolderLease(laterDestination)
        workspace.rememberIngestSetting(\.incremental, true, in: repeated)
        repeated.ingestOptions.filenamePattern = "Another Name_{slug}_{sequence}"
        workspace.addIngestFolders([FolderLease(card)], to: repeated)
        for task in repeated.ingestScans.values { await task.value }
        await (try #require(workspace.startIngest(repeated))).value
        await workspace.transferTask?.value

        #expect(workspace.dialog === repeated)
        #expect(repeated.ingestNotice == "No new photos to ingest. 1 already ingested.")
        #expect(repeated.error == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: laterDestination.path).isEmpty)
        #expect(try Data(contentsOf: archived) == archivedBytes)
        #expect(workspace.saved.ingestOptions?.sequenceStart == 8)
        let operations = try #require(workspace.operations)
        #expect(try await operations.jobs().map(\.id) == [job.id])
    }

    @Test func incrementalIngestUsesOneAvailableSuffixForEveryMemberOfANewCapture() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let card = try fixture.folder("Card")
        _ = try fixture.write("Frame.ARW", under: card, contents: "RAW")
        _ = try fixture.write("Frame.JPG", under: card, contents: "JPEG")
        let occupied = try fixture.write("Frame_0007.JPG", under: fixture.destination, contents: "existing raster")
        let secondOccupied = try fixture.write("Frame_0007_2.xmp", under: fixture.destination, contents: Self.sourceXMP)
        let (workspace, _) = try await fixture.open()
        defer { workspace.tabs.forEach(workspace.close) }
        workspace.preferences.automaticLocationLookupEnabled = false
        workspace.preferences.metadataWriteMode = .sidecar
        workspace.beginIngest()
        let draft = try #require(workspace.ingestDraft)
        draft.primary = FolderLease(fixture.destination)
        draft.ingestOptions = IngestOptions(
            filenamePattern: "Frame_{sequence}", sequenceStart: 7, incremental: true,
            metadata: CaptionTemplate(caption: "Incoming")
        )
        workspace.addIngestFolders([FolderLease(card)], to: draft)
        for task in draft.ingestScans.values { await task.value }
        await (try #require(workspace.previewTransfer(draft))).value
        let preview = try #require(draft.ingestPreview, Comment(rawValue: draft.error ?? "Preview unavailable"))
        #expect(preview.skippedCaptureCount == 0)
        #expect(preview.captureCount == 1)
        #expect(Set(preview.items.map(\.destination.lastPathComponent))
                == ["Frame_0007_3.ARW", "Frame_0007_3.JPG", "Frame_0007_3.xmp"])
        await (try #require(workspace.commitTransfer(draft))).value
        await workspace.transferTask?.value

        #expect(workspace.currentJob?.isComplete == true)
        #expect(workspace.saved.ingestOptions?.sequenceStart == 8)
        #expect(try Data(contentsOf: occupied) == Data("existing raster".utf8))
        #expect(try Data(contentsOf: secondOccupied) == Data(Self.sourceXMP.utf8))
    }

    @Test(arguments: ["Original", "Fresh"])
    func incrementalIngestCopiesWhatAFailedJobMissed(folder: String) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let card = try fixture.folder("Card")
        _ = try fixture.write("A.JPG", under: card, contents: "verified photo")
        _ = try fixture.write("B.ARW", under: card, contents: "raw data")
        _ = try fixture.write("B.xmp", under: card, contents: Self.sourceXMP)
        _ = try fixture.write("C.JPG", under: card, contents: "later photo")
        let fails = OSAllocatedUnfairLock(initialState: true)
        let (workspace, _) = try await fixture.open(transferFault: { item, checkpoint in
            guard fails.withLock({ $0 }), item.source.pathExtension == "xmp", case .beforePublish = checkpoint,
                  item.destination.deletingLastPathComponent().lastPathComponent == "Original" else { return }
            throw FileOperationError.changed(item.source)
        })
        defer { workspace.tabs.forEach(workspace.close) }
        workspace.preferences.automaticLocationLookupEnabled = false
        workspace.beginIngest()
        let first = try #require(workspace.ingestDraft)
        first.primary = FolderLease(fixture.destination)
        first.ingestOptions = IngestOptions(folderPattern: "Original", incremental: true)
        workspace.addIngestFolders([FolderLease(card)], to: first)
        for task in first.ingestScans.values { await task.value }
        await (try #require(workspace.startIngest(first))).value
        await workspace.transferTask?.value
        await workspace.historyTask?.value
        let interrupted = try #require(workspace.currentJob)
        #expect(!interrupted.isComplete)
        #expect(interrupted.completedCount == 2)
        #expect(interrupted.failedCount == 1)

        fails.withLock { $0 = false }

        workspace.beginIngest()
        let repeated = try #require(workspace.ingestDraft)
        repeated.primary = FolderLease(fixture.destination)
        repeated.ingestOptions = IngestOptions(folderPattern: folder, filenamePattern: "{original}_Revised", incremental: true)
        workspace.addIngestFolders([FolderLease(card)], to: repeated)
        for task in repeated.ingestScans.values { await task.value }
        await (try #require(workspace.startIngest(repeated))).value
        await workspace.transferTask?.value

        let next = try #require(workspace.currentJob)
        try #require(next.id != interrupted.id && next.isComplete, Comment(rawValue: repeated.error ?? "Incomplete"))
        let expected: Set = ["B_Revised.ARW", "B_Revised.xmp", "C_Revised.JPG"]
        #expect(Set(next.items.map(\.destination.lastPathComponent)) == expected)
        let raw = fixture.destination.appending(path: "Original/B.ARW")
        #expect(try Data(contentsOf: raw) == Data("raw data".utf8))
    }

    @Test func sourcesWithEqualNamesShareOneSequenceAndApplyTheFields() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let left = try fixture.folder("Left/Card")
        let right = try fixture.folder("Right/Card")
        let firstImage = try fixture.write("DCIM/100MEDIA/Frame.JPG", under: left, contents: "left photo")
        let sidecar = try fixture.write("DCIM/100MEDIA/Frame.xmp", under: left, contents: Self.sourceXMP)
        let secondImage = try fixture.write("DCIM/100MEDIA/Frame.JPG", under: right, contents: "right photo")
        _ = try fixture.write("Already Reviewing.JPG", under: fixture.review, contents: "review frame")
        let (workspace, originalTab) = try await fixture.open()
        workspace.preferences.metadataWriteMode = .sidecar
        defer { workspace.tabs.forEach(workspace.close) }

        workspace.beginIngest()
        let draft = try #require(workspace.ingestDraft)
        draft.primary = FolderLease(fixture.destination)
        var template = CaptionTemplate(caption: "Ingested for the editor", headline: "Assignment", iptc: [
            .locationCreated: .set(.records([IPTCRecord(fields: [.locationCity: .text("Boston")])]))
        ])
        template.setAction(.clear, for: .keywords)
        draft.ingestOptions = IngestOptions(
            folderPattern: "{slug}_{sequence}", slug: "Assignment", ingestNumber: 7,
            filenamePattern: "{original}_{sequence}", sequenceStart: 1,
            metadata: template
        )
        workspace.addIngestFolders([FolderLease(left), FolderLease(right)], to: draft)
        for task in draft.ingestScans.values { await task.value }

        let planning = try #require(workspace.previewTransfer(draft))
        await planning.value
        let preview = try #require(draft.ingestPreview, Comment(rawValue: draft.error ?? "Preview unavailable"))
        let outputs = preview.items.map(\.destination)
        let photos = outputs.filter { $0.pathExtension.lowercased() == "jpg" }
        let xmp = outputs.filter { $0.pathExtension.lowercased() == "xmp" }
        #expect(photos.count == 2)
        #expect(xmp.count == 2)
        let root = preview.primary.appending(path: "Assignment_007", directoryHint: .isDirectory)
        #expect(!FileManager.default.fileExists(atPath: root.path))
        #expect(Set(photos.map(\.lastPathComponent)) == ["Frame_0001.JPG", "Frame_0002.JPG"])
        #expect(outputs.allSatisfy { $0.deletingLastPathComponent().path == root.path })

        let hidden = workspace.hiddenIngestChanges(draft)
        #expect(hidden.items.map(\.id) == [.iptc(.locationCreated)])
        draft.acceptedHiddenChanges = hidden
        let commit = try #require(workspace.commitTransfer(draft))
        await commit.value
        await workspace.transferTask?.value
        await workspace.historyTask?.value
        let jobID = try #require(workspace.currentJob?.id)
        let operations = try #require(workspace.operations)
        let job = try #require(try await operations.job(id: jobID))
        #expect(job.isComplete)
        #expect(job.items.count == 4)
        #expect(job.items.allSatisfy { $0.verifiedSHA256 != nil })
        #expect(workspace.activeID != originalTab.id)
        #expect(workspace.activeTab?.lease.url.path == photos.first?.deletingLastPathComponent().path)
        #expect(workspace.tabs.contains { $0 === originalTab })
        let copiedPhotographs = try photos.map { try String(contentsOf: $0, encoding: .utf8) }
        #expect(Set(copiedPhotographs) == ["left photo", "right photo"])

        let metadata = XMPStore()
        var carriedExistingRating = false
        for destination in xmp {
            let copied = try await metadata.read(destination)
            #expect(copied.metadata.caption == "Ingested for the editor")
            #expect(copied.metadata.headline == "Assignment")
            #expect(copied.hasExplicitKeywords)
            #expect(copied.metadata.keywords.isEmpty)
            #expect(copied.metadata.iptc[.locationCreated] == .records([IPTCRecord(fields: [.locationCity: .text("Boston")])]))
            if copied.metadata.rating == 4 {
                carriedExistingRating = true
                #expect(copied.metadata.label == "Blue")
            }
        }
        #expect(carriedExistingRating)
        #expect(try String(contentsOf: firstImage, encoding: .utf8) == "left photo")
        #expect(try String(contentsOf: secondImage, encoding: .utf8) == "right photo")
        #expect(try String(contentsOf: sidecar, encoding: .utf8) == Self.sourceXMP)
        #expect(!FileManager.default.fileExists(atPath: secondImage.deletingPathExtension().appendingPathExtension("xmp").path))
        #expect(workspace.saved.ingestOptions?.ingestNumber == 8)
        #expect(workspace.saved.ingestOptions?.sequenceStart == 3)
        #expect(workspace.saved.ingestOptions?.primaryPath == draft.primary?.url.path)
        if let flush = workspace.flushPendingSaves() { #expect(await flush.value) }
    }

    @Test func directStartIngestsRawJPEGAndSidecarOnceAndKeepsIncrementalAfterCancel() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let card = try fixture.folder("Card")
        let raw = try fixture.write("DCIM/Frame.NEF", under: card, contents: "raw")
        let jpeg = raw.deletingPathExtension().appendingPathExtension("JPG")
        try writeDatedJPEG(to: jpeg)
        let sidecar = try fixture.write("DCIM/Frame.xmp", under: card, contents: Self.sourceXMP)
        let (workspace, _) = try await fixture.open()
        defer { workspace.tabs.forEach(workspace.close) }
        let destination = workspace.access.authorize(fixture.destination)
        workspace.saved.ingestOptions = IngestOptions(
            primaryPath: destination.url.path, folderPattern: "Delivery", filenamePattern: "Delivery_{original}",
            incremental: true
        )

        workspace.beginIngest()
        let draft = try #require(workspace.ingestDraft)
        #expect(draft.ingestOptions.incremental)
        #expect(draft.primary?.url.path == destination.url.path)
        #expect(workspace.startIngest(draft) == nil)
        workspace.addIngestFolders([FolderLease(card)], to: draft)
        for scan in draft.ingestScans.values { await scan.value }

        let start = try #require(workspace.startIngest(draft))
        #expect(workspace.startIngest(draft) == nil)
        await start.value
        await workspace.transferTask?.value
        let job = try #require(workspace.currentJob, Comment(rawValue: draft.error ?? "Ingest job unavailable"))
        #expect(job.isComplete)
        #expect(workspace.dialog == nil)
        let output = destination.url.appending(path: "Delivery")
        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: output.path))
                == ["Delivery_Frame.NEF", "Delivery_Frame.JPG", "Delivery_Frame.xmp"])
        for file in [raw, jpeg, sidecar] {
            let copied = output.appending(path: "Delivery_" + file.lastPathComponent)
            #expect(try Data(contentsOf: copied) == Data(contentsOf: file))
        }

        workspace.beginIngest()
        let next = try #require(workspace.ingestDraft)
        workspace.addIngestFolders([FolderLease(card)], to: next)
        for scan in next.ingestScans.values { await scan.value }
        await (try #require(workspace.startIngest(next))).value

        #expect(workspace.dialog === next)
        #expect(next.ingestNotice == "No new photos to ingest. 1 already ingested.")
        #expect(next.ingestPreview == nil)
        #expect(next.error == nil)
        let operations = try #require(workspace.operations)
        #expect(try await operations.jobs().map(\.id) == [job.id])

        // Incremental and daily sequence reset are remembered even if the window is cancelled.
        workspace.rememberIngestSetting(\.incremental, false, in: next)
        workspace.rememberIngestSetting(\.resetsSequenceDaily, true, in: next)
        next.ingestOptions.folderPattern = "Not saved"
        workspace.cancelTransferDraft(next)
        #expect(workspace.dialog == nil)
        workspace.beginIngest()
        let reopened = try #require(workspace.ingestDraft)
        #expect(!reopened.ingestOptions.incremental)
        #expect(reopened.ingestOptions.resetsSequenceDaily)
        #expect(reopened.ingestOptions.folderPattern == "Delivery")
        workspace.cancelTransferDraft(reopened)
        if let flush = workspace.flushPendingSaves() { #expect(await flush.value) }
    }

    @Test(arguments: [false, true])
    func cancellingDirectStartBeforePlanningDoesNotWriteOutputOrJournal(quitting: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let card = try fixture.folder("Card")
        _ = try fixture.write("Frame.JPG", under: card, contents: "photo")
        let (workspace, _) = try await fixture.open()
        defer { workspace.tabs.forEach(workspace.close) }
        workspace.beginIngest()
        let draft = try #require(workspace.ingestDraft)
        draft.primary = FolderLease(fixture.destination)
        draft.ingestOptions = IngestOptions(folderPattern: "Cancelled")
        workspace.addIngestFolders([FolderLease(card)], to: draft)
        for scan in draft.ingestScans.values { await scan.value }

        let start = try #require(workspace.startIngest(draft))
        if quitting {
            var confirmed = false
            let quit = workspace.prepareToQuit { prompt in
                confirmed = true
                return prompt == .stopTransfer(isRename: false)
            }
            #expect(await quit.value)
            #expect(confirmed)
        } else {
            workspace.cancelTransferDraft(draft)
        }
        #expect(start.isCancelled)
        await start.value

        #expect(workspace.dialog == nil)
        #expect(!draft.preparing)
        #expect(draft.ingestPreview == nil)
        #expect(workspace.transferTask == nil)
        let operations = try #require(workspace.operations)
        #expect(try await operations.jobs().isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.destination.path).isEmpty)
    }

    @Test(arguments: [false, true])
    func oneClickIngestReadsEmbeddedGPSAndWritesLocationOnlyWhenEnabled(optIn: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let card = try fixture.folder("Card")
        let photo = card.appending(path: "GPS.JPG")
        let coordinate = try #require(GPSCoordinate(latitude: 42.375, longitude: -71.125))
        try writeDatedJPEG(to: photo, gps: coordinate)
        let photoBytes = try Data(contentsOf: photo)

        let (workspace, _) = try await fixture.open()
        defer { workspace.tabs.forEach(workspace.close) }
        workspace.preferences.metadataWriteMode = .sidecar
        let destination = workspace.access.authorize(fixture.destination)
        workspace.beginIngest()
        let draft = try #require(workspace.ingestDraft)
        draft.primary = destination
        draft.ingestOptions = IngestOptions(folderPattern: "Delivery", incremental: true)
        workspace.addIngestFolders([FolderLease(card)], to: draft)
        for scan in draft.ingestScans.values { await scan.value }

        let status = try #require(draft.ingestSources.first?.gpsReports.values.first)
        #expect(status.availability == .embedded)
        #expect(status.coordinate == coordinate)
        #expect(draft.ingestGPSAvailability == .available)
        #expect(draft.reverseGeocodesGPS)
        if optIn {
            await draft.ingestGPSLookup?.value
            let estimate = try #require(draft.ingestGPSResult?.places[coordinate])
            #expect(estimate.nearbyCity != nil)
            #expect(estimate.city == nil)
        } else {
            for field in LocationFieldState.fields {
                workspace.editIngestLocation(field, .automatic(false), in: draft)
            }
            #expect(workspace.ingestMetadataRules(for: draft).gpsFields.isEmpty)
        }

        await (try #require(workspace.startIngest(draft))).value
        await workspace.transferTask?.value
        let job = try #require(workspace.currentJob, Comment(rawValue: draft.error ?? "Ingest job unavailable"))
        #expect(job.isComplete)
        let output = destination.url.appending(path: "Delivery")
        let sidecar = output.appending(path: "GPS.JPG.xmp")
        #expect(try Data(contentsOf: output.appending(path: "GPS.JPG")) == photoBytes)
        #expect(try Data(contentsOf: photo) == photoBytes)
        #expect(!FileManager.default.fileExists(atPath: card.appending(path: "GPS.JPG.xmp").path))
        #expect(FileManager.default.fileExists(atPath: sidecar.path) == optIn)
        let placeBytes: Data?
        if optIn {
            let place = try await workspace.metadata.read(sidecar)
            #expect(place.metadata.iptc[.locationCreated] == .records([IPTCRecord(fields: [
                .locationCountry: .text("United States of America"), .locationCountryCode: .text("US"),
                .locationStateOrProvince: .text("Massachusetts")
            ])]))
            #expect(place.metadata.iptc[.locationsShown] == nil)
            placeBytes = try Data(contentsOf: sidecar)
        } else {
            placeBytes = nil
        }

        workspace.beginIngest()
        let rerun = try #require(workspace.ingestDraft)
        #expect(!rerun.reverseGeocodesGPS)
        #expect(rerun.ingestOptions.incremental)
        workspace.addIngestFolders([FolderLease(card)], to: rerun)
        for scan in rerun.ingestScans.values { await scan.value }
        #expect(rerun.ingestSources.first?.gpsReports.isEmpty == true)
        #expect(rerun.ingestGPSLookup == nil)
        if !optIn { #expect(workspace.ingestMetadataRules(for: rerun).gpsFields.isEmpty) }
        await (try #require(workspace.startIngest(rerun))).value
        #expect(rerun.ingestNotice == "No new photos to ingest. 1 already ingested.")
        #expect(rerun.error == nil)
        let operations = try #require(workspace.operations)
        #expect(try await operations.jobs().map(\.id) == [job.id])
        if let placeBytes { #expect(try Data(contentsOf: sidecar) == placeBytes) }
    }

    @Test func onlineCityFallbackSharesTrustedLookupsAndWritesAttributedCities() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let card = try fixture.folder("Card")
        let anchor = try #require(GPSCoordinate(latitude: 42.3736, longitude: -71.1097))
        let nearby = try #require(GPSCoordinate(latitude: 42.37719, longitude: -71.1097))
        let outsideRadius = try #require(GPSCoordinate(latitude: 42.37725, longitude: -71.1097))
        let named = try #require(GPSCoordinate(latitude: 42.3900, longitude: -71.1097))
        try writeDatedJPEG(to: card.appending(path: "Anchor.JPG"), gps: anchor)
        try writeDatedJPEG(to: card.appending(path: "Nearby.JPG"), gps: nearby)
        try writeDatedJPEG(to: card.appending(path: "OutsideRadius.JPG"), gps: outsideRadius)
        try writeDatedJPEG(to: card.appending(path: "Named.JPG"), gps: named)
        try writeDatedJPEG(to: card.appending(path: "NoGPS.JPG"))

        let (workspace, _) = try await fixture.open()
        defer { workspace.tabs.forEach(workspace.close) }
        workspace.preferences.metadataWriteMode = .sidecarAndJPEG
        let namedSidecar = card.appending(path: "Named.xmp")
        let original = try await workspace.metadata.read(namedSidecar)
        _ = try await workspace.metadata.apply(XMPPatch(iptc: [.city: .set(.text("Editorial city"))]),
                                               to: namedSidecar, expected: original.version)

        workspace.beginIngest()
        let draft = try #require(workspace.ingestDraft)
        draft.primary = FolderLease(fixture.destination)
        draft.ingestOptions.metadata.editTemplateText("Portrait in {city}, {state}", for: .caption)
        workspace.addIngestFolders([FolderLease(card)], to: draft)
        for scan in draft.ingestScans.values { await scan.value }
        workspace.refreshIngestGPSLocations(draft, configuredOnlineKey: { nil })
        await (try #require(draft.ingestGPSLookup)).value
        #expect(draft.ingestGPSResult?.onlineSuggestions.isEmpty == true)

        let requests = OSAllocatedUnfairLock(initialState: 0)
        let lookup = GeoapifyCityLookup(apiKey: "test-only") { _ in
            requests.withLock { $0 += 1 }
            let response = #"{"results":[{"city":"Cambridge","state":"Massachusetts","country_code":"us","distance":15,"rank":{"confidence_city_level":0.95}}]}"#
            return (Data(response.utf8), 200)
        }
        workspace.geoapifySession = ("test-only", lookup)
        workspace.refreshIngestGPSLocations(draft, configuredOnlineKey: { "test-only" })
        await (try #require(draft.ingestGPSLookup)).value
        #expect(requests.withLock { $0 } == 2)
        let result = try #require(draft.ingestGPSResult)
        let source = try #require(draft.ingestSources.first)
        let suggestions = Dictionary(uniqueKeysWithValues: source.captures.compactMap { capture in
            source.gpsReports[capture.id]?.coordinate.flatMap { result.onlineSuggestions[$0] }.map { (capture.filename, $0) }
        })
        #expect(suggestions["Anchor.JPG"]?.city == "Cambridge")
        #expect(suggestions["Anchor.JPG"]?.anchorDistanceMeters == 0)
        #expect(suggestions["Nearby.JPG"]?.city == "Cambridge")
        #expect((398...401).contains(try #require(suggestions["Nearby.JPG"]?.anchorDistanceMeters)))
        #expect(suggestions["OutsideRadius.JPG"]?.anchorDistanceMeters == 0)
        #expect(suggestions["Named.JPG"] == nil)

        let sample = try #require(await workspace.previewIngestSample(draft))
        #expect(sample.relativeName == "Anchor.JPG")
        #expect(sample.value(for: .common(.caption)) == "Portrait in Cambridge, Massachusetts")
        #expect(sample.value(for: .iptc(.city)) == "Cambridge")
        var layout = MetadataLayoutDraft(location: .ingest, layouts: workspace.metadataLayouts)
        layout.update { $0.place(.iptc(.city), in: .assignment, before: .common(.caption)) }
        workspace.saveMetadataLayouts(layout)
        #expect(try await workspace.previewIngestSample(draft)?.patch == sample.patch)

        await (try #require(workspace.startIngest(draft))).value
        await workspace.transferTask?.value
        #expect(workspace.currentJob?.isComplete == true)
        #expect(requests.withLock { $0 } == 2)
        #expect(!FileManager.default.fileExists(atPath: fixture.destination.appending(path: "Anchor.xmp").path))
        let embedded = try await workspace.metadata.readEmbedded(fixture.destination.appending(path: "Anchor.JPG"))
        #expect(embedded.caption == "Portrait in Cambridge, Massachusetts")
        #expect(embedded.iptc[.locationCreated] == .records([IPTCRecord(fields: [
            .locationCity: .text("Cambridge"),
            .locationCountry: .text("United States of America"), .locationCountryCode: .text("US"),
            .locationStateOrProvince: .text("Massachusetts")
        ])]))
        #expect(embedded.iptc[.locationAttribution] == .text(try #require(suggestions["Anchor.JPG"]?.attribution)))
        let reused = try await workspace.metadata.readEmbedded(fixture.destination.appending(path: "Nearby.JPG"))
        #expect(reused.iptc[.locationCreated] == embedded.iptc[.locationCreated])
        #expect(reused.iptc[.locationAttribution] == embedded.iptc[.locationAttribution])
        let preserved = try await workspace.metadata.read(fixture.destination.appending(path: "Named.xmp"))
        #expect(preserved.metadata.iptc[.city] == .text("Editorial city"))
        #expect(preserved.metadata.iptc[.locationAttribution] == nil)
    }

    @Test(arguments: [IPTCField.city, .stateOrProvince, .country])
    func globeAndCheckboxNeverClearOrLoseAManualValue(_ field: IPTCField) throws {
        var location = TemplateLocations()
        location.update(field, .automatic(false))
        #expect(!location[field].allowsGPS)
        #expect(location[field].change == .unchanged)
        location.update(field, .include(true))
        #expect(location.requestedGPS == [field])
        #expect(location[field].change == .unchanged)
        location.update(field, .text("Custom"))
        #expect(location.requestedGPS.isEmpty)
        #expect(location[field].change == .set("Custom"))
        location.update(field, .automatic(true))
        #expect(location[field].inputText.isEmpty)
        location.update(field, .text(""))
        #expect(location[field].change == .unchanged)
        var saved = location.storing(in: CaptionTemplate())
        #expect(saved.requestedGPSFields == [field])
        #expect(saved.iptcValue(for: field) == nil)
        let restored = TemplateLocations.extract(from: &saved)
        #expect(restored.requestedGPS == [field])
        location.update(field, .automatic(false))
        #expect(location[field].change == .set("Custom"))
        location.update(field, .include(false))
        #expect(location[field].change == .unchanged)
        location.update(field, .include(true))
        #expect(location[field].change == .set("Custom"))
        location.update(field, .text(""))
        #expect(!location[field].allowsGPS)
        #expect(location[field].change == .unchanged)
        location.update(field, .clear)
        #expect(location[field].change == .clear)
        location.update(field, .automatic(true))
        #expect(location[field].change == .unchanged)
    }

    @Test func perFieldGPSPreviewMatchesMixedIngestAndPreservesExistingLocations() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let card = try fixture.folder("Card")
        let point = try #require(GPSCoordinate(latitude: 42.375, longitude: -71.125))
        try writeDatedJPEG(to: card.appending(path: "A.JPG"), gps: point)
        try writeDatedJPEG(to: card.appending(path: "B.JPG"), gps: point)
        try writeDatedJPEG(to: card.appending(path: "C.JPG"))
        let (workspace, _) = try await fixture.open()
        defer { workspace.tabs.forEach(workspace.close) }
        workspace.preferences.metadataWriteMode = .sidecar
        let sidecar = card.appending(path: "B.xmp")
        let before = try await workspace.metadata.read(sidecar)
        _ = try await workspace.metadata.apply(XMPPatch(iptc: [.stateOrProvince: .set(.text("MA"))]),
                                               to: sidecar, expected: before.version)
        workspace.beginIngest()
        let draft = try #require(workspace.ingestDraft)
        draft.primary = FolderLease(fixture.destination)
        let rows = workspace.metadataLayout(for: .ingest).shown
        workspace.editIngestLocation(.country, .automatic(false), in: draft)
        workspace.editIngestLocation(.city, .text("Boston"), in: draft)
        workspace.editIngestLocation(.stateOrProvince, .automatic(true), in: draft)
        #expect(workspace.metadataLayout(for: .ingest).shown == rows)
        try workspace.saveIngestTemplate(named: "One globe", from: draft)
        let choice = try #require(draft.ingestOptions.template)
        #expect(workspace.loadIngestTemplate(choice, in: draft))
        #expect(workspace.ingestMetadataRules(for: draft).gpsFields == [.stateOrProvince])
        #expect(workspace.metadataLayout(for: .ingest).shown == rows)
        workspace.addIngestFolders([FolderLease(card)], to: draft)
        for scan in draft.ingestScans.values { await scan.value }
        await draft.ingestGPSLookup?.value
        #expect(draft.ingestGPSResult?.includesCityLookup == false)
        #expect(draft.ingestLocationExamples.total == 3)
        #expect(draft.ingestLocationExamples.matches[.stateOrProvince] == 1)
        #expect(draft.ingestLocationExamples.stateOrProvince == ["Massachusetts"])
        let preview = try #require(try await workspace.previewIngestSample(draft))
        #expect(preview.value(for: .iptc(.city)) == "Boston")
        #expect(preview.value(for: .iptc(.stateOrProvince)) == "Massachusetts")
        #expect(preview.value(for: .iptc(.country)) == nil)

        await (try #require(workspace.startIngest(draft))).value
        await workspace.transferTask?.value
        #expect(workspace.currentJob?.isComplete == true)
        for name in ["A", "B", "C"] {
            let metadata = try await workspace.metadata.read(fixture.destination.appending(path: name == "B" ? "B.xmp" : "\(name).JPG.xmp")).metadata
            let record = metadata.iptc[.locationCreated]
            #expect(metadata.iptc[.city] == .text("Boston"))
            #expect(record?.capturePlaceText(.locationStateOrProvince) == (name == "A" ? "Massachusetts" : nil))
            #expect(metadata.iptc[.stateOrProvince] == (name == "B" ? .text("MA") : nil))
            #expect(record?.capturePlaceText(.locationCountry) == nil)
            #expect(record?.capturePlaceText(.locationCountryCode) == nil)
        }
    }

    @Test func locationCheckboxesFollowGPSUntilExplicitlyChanged() {
        var overrides = TemplateLocations()
        for field in LocationFieldState.fields {
            #expect(overrides[field] == .followDefault)
            #expect(overrides.gpsFields.contains(field))
            #expect(overrides[field].change == .unchanged)
        }

        overrides.update(.city, .include(false))
        #expect(!overrides.gpsFields.contains(.city))
        overrides.update(.city, .text("Stored City"))
        #expect(overrides[.city].change == .set("Stored City"))
        overrides.update(.city, .include(false))
        #expect(overrides[.city] == .unchanged("Stored City"))
        #expect(overrides[.city].change == .unchanged)
        overrides.update(.city, .text(""))
        overrides.update(.city, .include(true))
        #expect(overrides[.city] == .automatic())
        #expect(overrides.gpsFields.contains(.city))
        #expect(overrides[.city].change == .unchanged)
        overrides.update(.city, .text("Manual City"))
        #expect(overrides[.city].change == .set("Manual City"))
        overrides.update(.city, .text(" "))
        #expect(overrides[.city].change == .unchanged)
        overrides.update(.city, .clear)
        #expect(overrides[.city].change == .clear)
    }

    @Test func photoMechanicGPSOptOutsKeepExistingCityAndCountryMetadata() throws {
        var overrides = TemplateLocations()
        overrides.update(.city, .include(false))
        overrides.update(.country, .include(false))
        let source = XMPPatch(iptc: [
            .city: .set(.text("Existing City")), .locationAttribution: .set(.text("Old Attribution")),
            .country: .set(.text("Canada")), .countryCode: .set(.text("CA"))
        ])
        let place = OfflinePlace(country: "United States of America", countryCode: "US", region: "Massachusetts", city: "Cambridge")
        var summary = IngestLocationSummary()
        let report = CaptureGPSReport(availability: .embedded, coordinate: nil, hasExistingLocation: false,
                                      hasExistingCity: false, existingLocationCreated: nil, existingLegacyLocation: [:],
                                      hasConflictingLocations: false, canReadExistingLocation: true)
        let rules = LocationFillRules(fields: overrides.gpsFields, patch: source, preserved: [], legacy: true)
        let changes = rules.changes(for: report, place: place, attribution: "New Attribution",
                                    capture: URL(filePath: "/Frame.jpg"), summary: &summary)
        #expect(changes == [.stateOrProvince: .set(.text("Massachusetts"))])
        #expect(summary.unresolved == 0)
    }

    @Test(arguments: [false, true])
    func typedCityWinsWhenAppliedAndUncheckedFieldsOmitGPS(applyCity: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let card = try fixture.folder("Two Cities")
        let cambridge = try #require(GPSCoordinate(latitude: 42.3736, longitude: -71.1097))
        let providence = try #require(GPSCoordinate(latitude: 41.824, longitude: -71.4128))
        try writeDatedJPEG(to: card.appending(path: "Cambridge.JPG"), gps: cambridge)
        try writeDatedJPEG(to: card.appending(path: "Providence.JPG"), gps: providence)

        let (workspace, _) = try await fixture.open()
        defer { workspace.tabs.forEach(workspace.close) }
        workspace.preferences.metadataWriteMode = .sidecar
        workspace.beginIngest()
        let draft = try #require(workspace.ingestDraft)
        draft.primary = FolderLease(fixture.destination)
        // Prepare the local reports without launching the draft's automatic lookup before injection.
        draft.ingestSources = [try await Workspace.scanIngestSource(FolderLease(card), includesGPS: true)]
        #expect(draft.reverseGeocodesGPS)
        #expect(draft.ingestOptions.template == nil)
        #expect(draft.ingestOptions.metadata == CaptionTemplate())

        let cities = ["Cambridge": "Massachusetts", "Providence": "Rhode Island"]
        let lookup = GeoapifyCityLookup(apiKey: "test-only") { request in
            let query = request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems }
            let latitude = query?.first { $0.name == "lat" }?.value.flatMap(Double.init)
            guard let latitude else { return (Data(), 400) }
            let city = latitude > 42 ? "Cambridge" : "Providence"
            let region = cities[city] ?? ""
            let response = #"{"results":[{"city":"\#(city)","state":"\#(region)","country_code":"us","distance":15,"rank":{"confidence_city_level":0.95}}]}"#
            return (Data(response.utf8), 200)
        }
        workspace.geoapifySession = ("test-only", lookup)
        workspace.refreshIngestGPSLocations(draft, configuredOnlineKey: { "test-only" })
        await (try #require(draft.ingestGPSLookup)).value
        #expect(Set(draft.ingestLocationExamples.city) == Set(cities.keys))
        #expect(Set(draft.ingestLocationExamples.stateOrProvince) == Set(cities.values))
        #expect(draft.ingestLocationExamples.country == ["United States of America"])
        var overrides = TemplateLocations()
        overrides.update(.city, .text("  Assignment City  "))
        #expect(overrides[.city].change == .set("Assignment City"))
        if !applyCity {
            overrides.update(.city, .include(false))
            overrides.update(.country, .include(false))
            #expect(overrides[.city].change == .unchanged)
            var reapplied = overrides
            reapplied.update(.city, .include(true))
            #expect(reapplied[.city].change == .set("Assignment City"))
        }
        workspace.setIngestLocationOverrides(overrides, in: draft)

        await (try #require(workspace.startIngest(draft))).value
        await workspace.transferTask?.value
        #expect(workspace.currentJob?.isComplete == true)
        for (city, region) in cities {
            let metadata = try await workspace.metadata.read(fixture.destination.appending(path: "\(city).JPG.xmp")).metadata
            var expected: [IPTCRecordField: IPTCValue] = [.locationStateOrProvince: .text(region)]
            if applyCity {
                expected[.locationCity] = .text("Assignment City")
                expected[.locationCountry] = .text("United States of America")
                expected[.locationCountryCode] = .text("US")
                #expect(metadata.iptc[.city] == .text("Assignment City"))
                #expect(metadata.iptc[.locationAttribution] == .text(""))
            } else {
                #expect(metadata.iptc[.city] == nil)
                #expect(metadata.iptc[.locationAttribution] == nil)
            }
            #expect(metadata.iptc[.locationCreated] == .records([IPTCRecord(fields: expected)]))
        }
    }

    @Test func priorIngestLocationActionsOpenAsEditableOverrides() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let workspace = testWorkspace(supportDirectory: fixture.root.appending(path: "Support"))
        var prior = IngestOptions.initialDefaults
        prior.metadata.editTemplateText("Existing caption", for: .caption)
        prior.metadata.editTemplateIPTC(.text("Paris"), for: .city)
        prior.metadata.editTemplateIPTC(.text("Unused state"), for: .stateOrProvince)
        prior.metadata.setTemplateFieldChecked(false, for: .iptc(.stateOrProvince))
        prior.metadata.clearIngestField(.iptc(.country))
        workspace.saved.ingestOptions = prior

        workspace.beginIngest()
        let draft = try #require(workspace.ingestDraft)
        #expect(draft.ingestLocationOverrides[.city].text == "Paris")
        #expect(draft.ingestLocationOverrides[.city].change == .set("Paris"))
        #expect(draft.ingestLocationOverrides[.stateOrProvince].change == .unchanged)
        #expect(draft.ingestLocationOverrides[.country].change == .clear)
        #expect(draft.ingestOptions.metadata.xmpPatch.caption == .set("Existing caption"))
        #expect(draft.ingestOptions.metadata.iptcValue(for: .city) == nil)
        #expect(draft.ingestOptions.metadata.iptcValue(for: .stateOrProvince) == nil)
        #expect(draft.ingestOptions.metadata.xmpPatch.iptc[.country] == nil)
        #expect(workspace.saved.ingestOptions == prior)
    }

    @Test func explicitLocationClearsRoundTripWithoutSavingUncheckedOverrides() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let card = try fixture.folder("Card")
        try writeDatedJPEG(to: card.appending(path: "Frame.JPG"))
        let (workspace, _) = try await fixture.open()
        defer { workspace.tabs.forEach(workspace.close) }
        workspace.preferences.metadataWriteMode = .sidecar
        workspace.preferences.automaticLocationLookupEnabled = false
        let originalSidecar = card.appending(path: "Frame.xmp")
        let original = try await workspace.metadata.read(originalSidecar)
        _ = try await workspace.metadata.apply(XMPPatch(iptc: [
            .city: .set(.text("Boston")), .stateOrProvince: .set(.text("Massachusetts")),
            .country: .set(.text("United States of America")), .countryCode: .set(.text("US")),
            .locationAttribution: .set(.text("Previous GPS")),
            .locationCreated: .set(.records([IPTCRecord(fields: [
                .locationName: .text("Existing site"), .locationCity: .text("Boston"),
                .locationStateOrProvince: .text("Massachusetts"), .locationCountry: .text("United States of America"),
                .locationCountryCode: .text("US")
            ])]))
        ]), to: originalSidecar, expected: original.version)
        let originalBytes = try Data(contentsOf: originalSidecar)

        workspace.beginIngest()
        let draft = try #require(workspace.ingestDraft)
        var overrides = TemplateLocations()
        overrides.update(.city, .text("Replacement City"))
        overrides.update(.city, .clear)
        overrides.update(.country, .clear)
        overrides.update(.stateOrProvince, .text("Do not apply"))
        overrides.update(.stateOrProvince, .include(false))
        workspace.setIngestLocationOverrides(overrides, in: draft)
        draft.ingestOptions.metadata.editTemplateIPTC(.text("Stale state"), for: .stateOrProvince)
        let beforeLoad = draft.ingestTemplateState

        try workspace.saveIngestTemplate(named: "Clear place", from: draft)
        let preset = try #require(workspace.templateLibrary.namedPresets.first { $0.name == "Clear place" })
        #expect(preset.template.xmpPatch.iptc[.city] == .clear)
        #expect(preset.template.xmpPatch.iptc[.country] == .clear)
        #expect(preset.template.xmpPatch.iptc[.stateOrProvince] == nil)
        #expect(preset.template.iptcValue(for: .stateOrProvince) == nil)
        #expect(workspace.loadIngestTemplate(.named(preset.id), in: draft))
        #expect(draft.ingestLocationOverrides[.city].change == .clear)
        #expect(draft.ingestLocationOverrides[.country].change == .clear)
        #expect(draft.ingestLocationOverrides[.stateOrProvince] == .unchanged())
        #expect(draft.ingestOptions.metadata.xmpPatch.iptc[.city] == nil)
        #expect(workspace.setIngestTemplateState(beforeLoad, in: draft))
        #expect(draft.ingestLocationOverrides == overrides)
        #expect(workspace.loadIngestTemplate(.named(preset.id), in: draft))

        draft.primary = FolderLease(fixture.destination)
        workspace.addIngestFolders([FolderLease(card)], to: draft)
        for scan in draft.ingestScans.values { await scan.value }
        await (try #require(workspace.startIngest(draft))).value
        await workspace.transferTask?.value
        #expect(workspace.currentJob?.isComplete == true)
        let metadata = try await workspace.metadata.read(fixture.destination.appending(path: "Frame.xmp")).metadata
        for cleared: IPTCField in [.city, .country, .countryCode, .locationAttribution] {
            #expect(metadata.iptc[cleared] == .text(""))
        }
        #expect(metadata.iptc[.stateOrProvince] == .text("Massachusetts"))
        #expect(metadata.iptc[.locationCreated] == .records([IPTCRecord(fields: [
            .locationName: .text("Existing site"), .locationStateOrProvince: .text("Massachusetts")
        ])]))
        #expect(try Data(contentsOf: originalSidecar) == originalBytes)
    }

    @Test func defaultsReplaceSourceCreditAndLocationMasterSkipsLookups() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let card = try fixture.folder("Defaults Test Card")
        let photo = card.appending(path: "Frame.JPG")
        let coordinate = try #require(GPSCoordinate(latitude: 42.3736, longitude: -71.1097))
        try writeDatedJPEG(to: photo, gps: coordinate)

        let (workspace, _) = try await fixture.open()
        defer { workspace.tabs.forEach(workspace.close) }
        workspace.preferences.metadataWriteMode = .sidecar
        workspace.preferences.automaticLocationLookupEnabled = false
        workspace.saved.creatorDefaults = CaptionTemplate(creator: "Saved Photographer", credit: "Saved Credit")
        let source = card.appending(path: "Frame.xmp")
        let previous = try await workspace.metadata.read(source)
        _ = try await workspace.metadata.apply(
            XMPPatch(creator: .set("Incoming Photographer"), credit: .set("Incoming Credit"),
                     iptc: [.city: .set(.text("Original City"))]),
            to: source, expected: previous.version
        )
        let sourceBytes = try Data(contentsOf: source)

        workspace.beginIngest()
        let draft = try #require(workspace.ingestDraft)
        draft.primary = FolderLease(fixture.destination)
        workspace.addIngestFolders([FolderLease(card)], to: draft)
        for scan in draft.ingestScans.values { await scan.value }
        #expect(draft.ingestGPSAvailability == .unchecked)
        #expect(draft.ingestSources.first?.gpsReports.isEmpty == true)
        #expect(draft.ingestGPSLookup == nil)
        let suppressed = await workspace.resolveIngestLocations(draft.ingestSources, configuredOnlineKey: {
            Issue.record("The master switch should prevent accessing any online credentials.")
            return nil
        })
        #expect(suppressed.places.isEmpty)
        #expect(suppressed.onlineSuggestions.isEmpty)
        #expect(draft.ingestOptions.template == nil)
        #expect(draft.ingestOptions.metadata == CaptionTemplate())

        await (try #require(workspace.startIngest(draft))).value
        await workspace.transferTask?.value
        #expect(workspace.currentJob?.isComplete == true)
        let output = try await workspace.metadata.read(fixture.destination.appending(path: "Frame.xmp")).metadata
        #expect(output.creator == "Saved Photographer")
        #expect(output.credit == "Saved Credit")
        #expect(output.iptc[.city] == .text("Original City"))
        #expect(try Data(contentsOf: source) == sourceBytes)
    }

    @Test(arguments: [false, true])
    func typedLocationWorksWithAutomaticLookupOffAndCarriesForward(existingPlace: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let card = try fixture.folder("Untagged Card")
        let photo = card.appending(path: "Frame.JPG")
        let coordinate = try #require(GPSCoordinate(latitude: 42.3736, longitude: -71.1097))
        try writeDatedJPEG(to: photo, gps: coordinate)
        let photoBytes = try Data(contentsOf: photo)

        let (workspace, _) = try await fixture.open()
        defer { workspace.tabs.forEach(workspace.close) }
        workspace.preferences.automaticLocationLookupEnabled = false
        workspace.preferences.metadataWriteMode = .sidecar
        let sourceSidecar = card.appending(path: "Frame.xmp")
        if existingPlace {
            let original = try await workspace.metadata.read(sourceSidecar)
            _ = try await workspace.metadata.apply(XMPPatch(iptc: [
                .locationCreated: .set(.records([IPTCRecord(fields: [
                    .locationName: .text("Existing site"), .locationCity: .text("Boston"),
                    .locationCountry: .text("United States of America"), .locationCountryCode: .text("US")
                ])])),
                .city: .set(.text("Boston")), .country: .set(.text("United States of America")),
                .countryCode: .set(.text("US")), .locationAttribution: .set(.text("Prior GPS source"))
            ]), to: sourceSidecar, expected: original.version)
        }
        let originalBytes = existingPlace ? try Data(contentsOf: sourceSidecar) : nil

        workspace.beginIngest()
        let draft = try #require(workspace.ingestDraft)
        draft.primary = FolderLease(fixture.destination)
        workspace.addIngestFolders([FolderLease(card)], to: draft)
        for scan in draft.ingestScans.values { await scan.value }
        #expect(!draft.reverseGeocodesGPS)
        #expect(draft.ingestOptions.template == nil)
        #expect(draft.ingestOptions.metadata == CaptionTemplate())
        #expect(draft.ingestSources.first?.gpsReports.isEmpty == true)
        workspace.setIngestLocationOverrides(.init(city: "Montréal", stateOrProvince: "Quebec", country: "Canada"), in: draft)
        let source = try #require(draft.ingestSources.first)
        #expect(draft.ingestSourceWork[source.id] == nil)
        #expect(draft.ingestGPSLookup == nil)

        await (try #require(workspace.startIngest(draft))).value
        await workspace.transferTask?.value
        #expect(workspace.currentJob?.isComplete == true)
        #expect(draft.ingestSources.first?.gpsReports.isEmpty == true)
        #expect(try Data(contentsOf: fixture.destination.appending(path: "Frame.JPG")) == photoBytes)
        let sidecarName = existingPlace ? "Frame.xmp" : "Frame.JPG.xmp"
        let metadata = try await workspace.metadata.read(fixture.destination.appending(path: sidecarName)).metadata
        #expect(metadata.iptc[.city] == .text("Montréal"))
        #expect(metadata.iptc[.stateOrProvince] == .text("Quebec"))
        #expect(metadata.iptc[.country] == .text("Canada"))
        #expect(metadata.iptc[.countryCode] == .text("CA"))
        #expect(metadata.iptc[.locationAttribution] == .text(""))
        guard case let .records(records)? = metadata.iptc[.locationCreated] else {
            Issue.record("Expected a structured capture location")
            return
        }
        let record = try #require(records.first)
        #expect(record.fields[.locationName] == (existingPlace ? .text("Existing site") : nil))
        #expect(record.fields[.locationCity] == .text("Montréal"))
        #expect(record.fields[.locationStateOrProvince] == .text("Quebec"))
        #expect(record.fields[.locationCountry] == .text("Canada"))
        #expect(record.fields[.locationCountryCode] == .text("CA"))
        if let originalBytes { #expect(try Data(contentsOf: sourceSidecar) == originalBytes) }
        else { #expect(!FileManager.default.fileExists(atPath: sourceSidecar.path)) }

        workspace.beginIngest()
        let next = try #require(workspace.ingestDraft)
        #expect(next.ingestLocationOverrides[.city].text == "Montréal")
        #expect(next.ingestLocationOverrides[.stateOrProvince].text == "Quebec")
        #expect(next.ingestLocationOverrides[.country].text == "Canada")
    }

    @Test func disablingAutomaticLookupCancelsQueuedGPSReads() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let card = try fixture.folder("Card")
        let coordinate = try #require(GPSCoordinate(latitude: 42.375, longitude: -71.125))
        try writeDatedJPEG(to: card.appending(path: "GPS.JPG"), gps: coordinate)
        let (workspace, _) = try await fixture.open()
        defer { workspace.tabs.forEach(workspace.close) }
        workspace.beginIngest()
        let draft = try #require(workspace.ingestDraft)
        let source = try await Workspace.scanIngestSource(FolderLease(card))
        draft.ingestSources = [source]
        workspace.prepareIngestSources(draft)
        let work = try #require(draft.ingestSourceWork[source.id])
        #expect(work.reads.contains(.location))

        workspace.setAutomaticLocationLookup(false)
        await work.task.value

        #expect(work.task.isCancelled)
        #expect(draft.ingestSourceWork[source.id] == nil)
        #expect(draft.ingestSources.first?.readingLocation == false)
        #expect(draft.ingestSources.first?.gpsReports.isEmpty == true)
        #expect(draft.ingestGPSLookup == nil)
    }

    @Test(arguments: [false, true])
    func restartingCanceledIngestPreparationGivesOnlyTheNewCommandAJob(stopAtPublication: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let card = try fixture.folder("Card")
        _ = try fixture.write("Frame.JPG", under: card, contents: "original")
        let (workspace, _) = try await fixture.open(transferFault: { _, checkpoint in
            if stopAtPublication, case .afterPublish = checkpoint {
                withUnsafeCurrentTask { $0?.cancel() }
            }
        })
        defer { workspace.tabs.forEach(workspace.close) }
        workspace.beginIngest()
        let draft = try #require(workspace.ingestDraft)
        draft.primary = FolderLease(fixture.destination)
        workspace.addIngestFolders([FolderLease(card)], to: draft)
        for scan in draft.ingestScans.values { await scan.value }

        let canceled = try #require(workspace.startIngest(draft))
        let initial = try #require(draft.previewRequest)
        canceled.cancel()
        await canceled.value
        #expect(draft.previewRequest == nil)
        #expect(workspace.currentJob == nil)
        let restarted = try #require(workspace.startIngest(draft))
        let next = try #require(draft.previewRequest)
        #expect(next != initial)
        await restarted.value
        await workspace.transferTask?.value
        let worker = try #require(workspace.operations)
        #expect(try await worker.jobs().map(\.id) == [next])
        let log = await workspace.jobLog.snapshot(matching: .init(jobID: next))
        #expect(log.entries.contains { $0.step == "Start" })
        #expect(workspace.currentJob?.id == next)
        #expect(workspace.currentJob?.completedCount == 1)
        #expect(workspace.reviewUndoHistory.next(.undo)?.id == next)
        #expect(workspace.jobOutcomes.first { $0.id == next }?.phase == (stopAtPublication ? .stopped : .done))
    }

    @Test func startFromInventoryWaitsForRequestedPhotoCoordinatesInTheFooter() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let card = try fixture.folder("Card")
        let coordinate = try #require(GPSCoordinate(latitude: 42.375, longitude: -71.125))
        try writeDatedJPEG(to: card.appending(path: "GPS.JPG"), gps: coordinate)
        let (workspace, _) = try await fixture.open()
        defer { workspace.tabs.forEach(workspace.close) }
        workspace.preferences.metadataWriteMode = .sidecar
        workspace.beginIngest()
        let draft = try #require(workspace.ingestDraft)
        draft.primary = FolderLease(fixture.destination)

        let completed = try await Workspace.scanIngestSource(FolderLease(card), includesGPS: true)
        var provisional = completed
        provisional.readingLocation = true
        provisional.gpsReports = [:]
        draft.ingestSources = [provisional]
        #expect(draft.ingestGPSAvailability == .checking)
        #expect(!draft.reverseGeocodesGPS)
        var finishScan: CheckedContinuation<Void, Never>?
        defer { finishScan?.resume() }
        let location: Task<Void, Never> = Task {
            await withCheckedContinuation { finishScan = $0 }
            draft.ingestSources = [completed]
            draft.ingestSourceWork.removeValue(forKey: completed.id)
        }
        draft.ingestSourceWork[completed.id] = (.location, Set(completed.captures.map(\.id)), location)
        try await waitForIngest("pending GPS scan") { finishScan != nil }
        #expect(draft.qualifies)
        let start = try #require(workspace.startIngest(draft))
        #expect(draft.windowPresentationID == nil)
        #expect(!workspace.canBeginIngest)
        let activity = try #require(workspace.displayedJobStatuses.first { $0.workflow == .ingest })
        #expect(activity.id == draft.previewRequest)
        #expect(activity.workflow == .ingest)
        #expect(activity.phase == .preparing)
        #expect(activity.headline == "Preparing ingest…")
        #expect(activity.showsProgressImmediately)
        await Task.yield()
        #expect(draft.preparing)
        #expect(workspace.currentJob == nil)
        finishScan?.resume()
        finishScan = nil

        await start.value
        await workspace.transferTask?.value
        #expect(workspace.currentJob?.isComplete == true)
        #expect(workspace.currentJob?.id == activity.id)
        #expect(workspace.reviewUndoHistory.next(.undo)?.id == activity.id)
        #expect(workspace.jobOutcomes.first { $0.id == activity.id }?.phase == .done)
        let written = try await workspace.metadata.read(fixture.destination.appending(path: "GPS.JPG.xmp"))
        #expect(written.metadata.iptc[.locationCreated] == .records([IPTCRecord(fields: [
            .locationCountry: .text("United States of America"), .locationCountryCode: .text("US"),
            .locationStateOrProvince: .text("Massachusetts")
        ])]))
    }

    @Test func sourceChoiceRefreshesGlobeDefaultsAndSamples() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let geotagged = try fixture.folder("Geotagged Card")
        let untagged = try fixture.folder("Untagged Card")
        let coordinate = try #require(GPSCoordinate(latitude: 42.375, longitude: -71.125))
        try writeDatedJPEG(to: geotagged.appending(path: "GPS.JPG"), gps: coordinate)
        try writeDatedJPEG(to: untagged.appending(path: "NoGPS.JPG"))
        let (workspace, _) = try await fixture.open()
        defer { workspace.tabs.forEach(workspace.close) }
        workspace.beginIngest()
        let draft = try #require(workspace.ingestDraft)
        #expect(draft.ingestGPSAvailability == .noSources)

        workspace.addIngestFolders([FolderLease(geotagged)], to: draft)
        for scan in draft.ingestScans.values { await scan.value }
        let first = try #require(draft.ingestSources.first)
        #expect(first.gpsSample?.coordinatesFound == 1)
        #expect(draft.ingestGPSAvailability == .available)
        #expect(draft.reverseGeocodesGPS)
        workspace.editIngestLocation(.city, .automatic(false), in: draft)
        #expect(workspace.ingestMetadataRules(for: draft).gpsFields == [.stateOrProvince, .country])

        workspace.removeIngestSource(first.id, in: draft)
        workspace.addIngestFolders([FolderLease(untagged)], to: draft)
        for scan in draft.ingestScans.values { await scan.value }
        let second = try #require(draft.ingestSources.first)
        #expect(second.gpsSample?.coordinatesFound == 0)
        #expect(draft.ingestGPSAvailability == .unavailable)
        #expect(!draft.reverseGeocodesGPS)

        workspace.removeIngestSource(second.id, in: draft)
        workspace.selectIngestFolder(first.lease.url, in: draft)
        for scan in draft.ingestScans.values { await scan.value }
        let chosenAgain = try #require(draft.ingestSources.first)
        #expect(chosenAgain.id != first.id)
        #expect(chosenAgain.gpsSample?.coordinatesFound == 1)
        #expect(draft.reverseGeocodesGPS)
        #expect(workspace.ingestMetadataRules(for: draft).gpsFields == [.stateOrProvince, .country])
    }

    @Test(arguments: [false, true])
    func photoMechanicPresetPutsItsPlaceInTheLocationFieldsBeforeResolvingCaptionVariables(overridesCity: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let card = try fixture.folder("Card")
        let coordinate = try #require(GPSCoordinate(latitude: 42.375, longitude: -71.125))
        try writeDatedJPEG(to: card.appending(path: "GPS.JPG"), gps: coordinate)
        try writeDatedJPEG(to: card.appending(path: "NoGPS.JPG"))

        let (workspace, _) = try await fixture.open()
        defer { workspace.tabs.forEach(workspace.close) }
        workspace.preferences.metadataWriteMode = .sidecar
        var template = try CaptionTemplate(importing: XMPPatch(
            caption: .set("{city}, {state}, {country}"),
            iptc: [.city: .set(.text("Fallback city")), .stateOrProvince: .set(.text("Fallback state"))],
            templateVariableStyle: .photoMechanic
        ))
        template.geocodesPhotoMechanicLocations = true
        let old = try workspace.saveNamedCaptionTemplate(template, named: "Legacy Frame Review")
        let imported = try workspace.saveNamedCaptionTemplate(template, named: "Imported",
                                                            ingestReverseGeocodesGPS: true)
        let noLookup = try workspace.saveNamedCaptionTemplate(template, named: "Without GPS",
                                                            ingestReverseGeocodesGPS: false)
        workspace.beginIngest()
        let draft = try #require(workspace.ingestDraft)
        #expect(workspace.loadIngestTemplate(.named(imported.id), in: draft))
        #expect(!draft.reverseGeocodesGPS)
        #expect(workspace.loadIngestTemplate(.named(old.id), in: draft))
        #expect(!draft.reverseGeocodesGPS)
        #expect(workspace.loadIngestTemplate(.named(noLookup.id), in: draft))
        #expect(!draft.reverseGeocodesGPS)
        #expect(workspace.loadIngestTemplate(.named(imported.id), in: draft))
        #expect(!draft.reverseGeocodesGPS)
        #expect(draft.ingestOptions.template == .named(imported.id))
        // The template's place fills the location fields, which apply to every photo.
        #expect(draft.ingestLocationOverrides == TemplateLocations(city: "Fallback city", stateOrProvince: "Fallback state"))
        draft.primary = FolderLease(fixture.destination)
        workspace.addIngestFolders([FolderLease(card)], to: draft)
        for scan in draft.ingestScans.values { await scan.value }
        #expect(draft.reverseGeocodesGPS)
        let captionCity = overridesCity ? "Assignment City" : "Fallback city"
        if overridesCity { draft.ingestLocationOverrides.update(.city, .text(captionCity)) }

        await (try #require(workspace.startIngest(draft))).value
        await workspace.transferTask?.value
        let job = try #require(workspace.currentJob, Comment(rawValue: draft.error ?? "Ingest job unavailable"))
        #expect(job.isComplete)
        let geocoded = try await workspace.metadata.read(fixture.destination.appending(path: "GPS.JPG.xmp"))
        let fallback = try await workspace.metadata.read(fixture.destination.appending(path: "NoGPS.JPG.xmp"))
        #expect(geocoded.metadata.caption == "\(captionCity), Fallback state, United States of America")
        #expect(geocoded.metadata.iptc[.countryCode] == .text("US"))
        #expect(geocoded.metadata.iptc[.stateOrProvince] == .text("Fallback state"))
        #expect(fallback.metadata.caption == "\(captionCity), Fallback state, ")
        #expect(fallback.metadata.iptc[.countryCode] == nil)
        #expect(fallback.metadata.iptc[.stateOrProvince] == .text("Fallback state"))
    }

    @Test(arguments: [false, true])
    func offlineIngestRetainsManualLocationFromSidecarOrTemplate(useTemplate: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let card = try fixture.folder("Card")
        let photo = card.appending(path: "Location.JPG")
        let coordinate = try #require(GPSCoordinate(latitude: 42.375, longitude: -71.125))
        try writeDatedJPEG(to: photo, gps: coordinate)
        let manualPlace = IPTCValue.records([IPTCRecord(fields: [
            .locationCity: .text("Editorial Location"), .locationCountryCode: .text("CA")
        ])])
        let (workspace, _) = try await fixture.open()
        defer { workspace.tabs.forEach(workspace.close) }
        workspace.preferences.metadataWriteMode = .sidecar
        let sourceSidecar = card.appending(path: "Location.xmp")
        var options = IngestOptions()
        let sourceBytes: Data?
        if useTemplate {
            options.metadata = CaptionTemplate(iptc: [.locationCreated: .set(manualPlace)])
            sourceBytes = nil
        } else {
            let snapshot = try await workspace.metadata.read(sourceSidecar)
            let patch = XMPPatch(iptc: [.locationCreated: .set(manualPlace)])
            _ = try await workspace.metadata.apply(patch, to: sourceSidecar, expected: snapshot.version)
            sourceBytes = try Data(contentsOf: sourceSidecar)
        }

        workspace.beginIngest()
        let draft = try #require(workspace.ingestDraft)
        draft.primary = FolderLease(fixture.destination)
        draft.ingestOptions = options
        workspace.addIngestFolders([FolderLease(card)], to: draft)
        for scan in draft.ingestScans.values { await scan.value }
        if useTemplate {
            #expect(!workspace.wantsIngestLocationLookup(draft))
            #expect(draft.ingestSources.first?.gpsReports.isEmpty == true)
            #expect(workspace.startIngest(draft) == nil)
            draft.acceptedHiddenChanges = workspace.hiddenIngestChanges(draft)
        } else {
            #expect(draft.ingestSources.first?.gpsReports.values.first?.hasExistingLocation == true)
        }

        await (try #require(workspace.startIngest(draft))).value
        await workspace.transferTask?.value
        let job = try #require(workspace.currentJob, Comment(rawValue: draft.error ?? "Ingest job unavailable"))
        #expect(job.isComplete)
        let sidecar = fixture.destination.appending(path: useTemplate ? "Location.JPG.xmp" : "Location.xmp")
        let place = try await workspace.metadata.read(sidecar)
        #expect(place.metadata.iptc[.locationCreated] == manualPlace)
        if let sourceBytes {
            #expect(try Data(contentsOf: sourceSidecar) == sourceBytes)
            #expect(try Data(contentsOf: sidecar) == sourceBytes)
        } else {
            #expect(!FileManager.default.fileExists(atPath: sourceSidecar.path))
        }
    }

    @Test func lockedAndUnlockedCapturesKeepCompanionsAndCancelLeavesNoOutput() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let card = try fixture.folder("Card")
        let lockedRaw = try fixture.write("Locked.NEF", under: card, contents: "locked raw")
        let lockedJPEG = try fixture.write("Locked.JPG", under: card, contents: "locked JPEG")
        for name in ["Locked.xmp", "Locked.acr", "Locked.WAV", "Open.JPG", "Open.NEF", "Open.xmp", "Open.acr", "Open.WAV"] {
            _ = try fixture.write(name, under: card, contents: name)
        }
        for locked in [lockedRaw, lockedJPEG] {
            try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: locked.path)
        }

        let (workspace, originalTab) = try await fixture.open()
        defer { workspace.tabs.forEach(workspace.close) }
        workspace.beginIngest()
        let draft = try #require(workspace.ingestDraft)
        draft.primary = FolderLease(fixture.destination)
        draft.ingestOptions = IngestOptions(folderPattern: "Delivery")
        workspace.addIngestFolders([FolderLease(card)], to: draft)
        for task in draft.ingestScans.values { await task.value }

        let planning = try #require(workspace.previewTransfer(draft))
        await planning.value
        let plan = try #require(draft.ingestPreview, Comment(rawValue: draft.error ?? "Preview unavailable"))
        #expect(Set(plan.items.map(\.source.lastPathComponent)) == [
            "Locked.NEF", "Locked.JPG", "Locked.xmp", "Locked.acr", "Locked.WAV",
            "Open.NEF", "Open.JPG", "Open.xmp", "Open.acr", "Open.WAV"
        ])

        workspace.transferWorkflow.draft = nil
        let operations = try #require(workspace.operations)
        #expect(try await operations.jobs().isEmpty)
        #expect(workspace.transferTask == nil)
        #expect(workspace.activeID == originalTab.id)
        #expect(!FileManager.default.fileExists(atPath: fixture.destination.appending(path: "Delivery").path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.destination.path).isEmpty)
        #expect(try String(contentsOf: lockedRaw, encoding: .utf8) == "locked raw")
    }

    @Test func folderSourceIsIndependentOfTheContactSheetSelectionAndFilter() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        _ = try fixture.write("Retain.JPG", under: fixture.review, contents: "visible")
        _ = try fixture.write("Retain.xmp", under: fixture.review, contents: Self.sourceXMP)
        _ = try fixture.write("Hide.JPG", under: fixture.review, contents: "hidden")
        let (workspace, tab) = try await fixture.open()
        defer { workspace.tabs.forEach(workspace.close) }
        workspace.selectAll()
        workspace.setFilenameQuery("Retain", in: tab)
        #expect(tab.selection.count == 1)
        #expect(workspace.currentSelection.map(\.filename) == ["Retain.JPG"])

        workspace.beginIngest()
        let draft = try #require(workspace.ingestDraft)
        draft.primary = FolderLease(fixture.destination)
        _ = workspace.access.authorize(fixture.review)
        workspace.chooseIngestFolders(draft, startingAt: fixture.review)
        let sources = draft.ingestSources.map { $0.lease.url.resolvingSymlinksInPath().path }
        #expect(sources == [fixture.review.resolvingSymlinksInPath().path])
        #expect(!workspace.hasTransferPicker(for: draft))
        for task in draft.ingestScans.values { await task.value }
        let planning = try #require(workspace.previewTransfer(draft))
        await planning.value
        let preview = try #require(draft.ingestPreview, Comment(rawValue: draft.error ?? "Folder preview unavailable"))
        #expect(preview.captureCount == 2)
        #expect(Set(preview.items.map(\.source.lastPathComponent)) == ["Hide.JPG", "Retain.JPG", "Retain.xmp"])
        #expect(tab.selection.count == 1)
        workspace.transferWorkflow.draft = nil
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.destination.path).isEmpty)
    }

    @Test func oneGrantOfTheFolderHoldingCardsAddsAnyCardWithoutAPicker() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let volumes = try fixture.folder("Volumes")
        let card = volumes.appending(path: "EOS_DIGITAL", directoryHint: .isDirectory)
        _ = try fixture.write("DCIM/100CANON/Frame.JPG", under: card, contents: "photo")
        let (workspace, _) = try await fixture.open()
        defer { workspace.tabs.forEach(workspace.close) }
        #expect(workspace.authorizedIngestVolume(card) == nil)

        _ = workspace.access.authorize(volumes)
        let lease = try #require(workspace.authorizedIngestVolume(card))
        #expect(lease.url.path == card.standardizedFileURL.path)

        workspace.beginIngest()
        let draft = try #require(workspace.ingestDraft)
        workspace.chooseIngestFolders(draft, startingAt: card)
        #expect(!workspace.hasTransferPicker(for: draft))
        #expect(draft.ingestSources.map { $0.lease.url.path } == [card.standardizedFileURL.path])
        for task in draft.ingestScans.values { await task.value }
        #expect(draft.ingestSources.first?.captures.map(\.filename) == ["Frame.JPG"])
    }

    @Test func deselectedFoldersStayAvailableAndScanAgainWhenSelected() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let first = FolderLease(try fixture.folder("First Folder"))
        let second = FolderLease(try fixture.folder("Second Folder"))
        _ = try fixture.write("First.JPG", under: first.url, contents: "first")
        _ = try fixture.write("Second.JPG", under: second.url, contents: "second")
        let (workspace, _) = try await fixture.open()
        defer { workspace.tabs.forEach(workspace.close) }

        workspace.beginIngest()
        let draft = try #require(workspace.ingestDraft)
        draft.primary = FolderLease(fixture.destination)
        let choices = [first.url, second.url]
        workspace.addIngestFolders([first, second], to: draft)

        func previewFileNames() async throws -> Set<String> {
            for scan in draft.ingestScans.values { await scan.value }
            await (try #require(workspace.previewTransfer(draft))).value
            let preview = try #require(draft.ingestPreview, Comment(rawValue: draft.error ?? "Folder preview unavailable"))
            return Set(preview.items.map(\.source.lastPathComponent))
        }

        #expect(draft.ingestFolderChoices.map(\.url) == choices)
        #expect(try await previewFileNames() == ["First.JPG", "Second.JPG"])

        draft.invalidatePlan()
        let firstSource = try #require(draft.ingestSources.first { $0.lease.url == first.url })
        workspace.removeIngestSource(firstSource.id, in: draft)
        #expect(draft.ingestFolderChoices.map(\.url) == choices)
        #expect(draft.ingestSources.map(\.lease.url) == [second.url])
        #expect(try await previewFileNames() == ["Second.JPG"])

        _ = try fixture.write("Added.JPG", under: first.url, contents: "added while deselected")
        draft.invalidatePlan()
        workspace.selectIngestFolder(first.url, in: draft)
        #expect(draft.ingestFolderChoices.map(\.url) == choices)
        #expect(draft.ingestSources.map(\.lease.url) == choices)
        #expect(try await previewFileNames() == ["Added.JPG", "First.JPG", "Second.JPG"])

        workspace.cancelTransferDraft(draft)
        workspace.beginIngest()
        let next = try #require(workspace.ingestDraft)
        #expect(next.ingestFolderChoices.isEmpty)
        #expect(next.ingestSources.isEmpty)
        workspace.cancelTransferDraft(next)
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.destination.path).isEmpty)
    }

    @Test func unmountClearsTheReviewedCardAndKeepsOtherSourcesReady() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let card = try fixture.folder("Card")
        let cardFolder = card.appending(path: "DCIM", directoryHint: .isDirectory)
        let other = try fixture.folder("Card Backup")
        _ = try fixture.write("Frame.JPG", under: cardFolder, contents: "original")
        _ = try fixture.write("Other.JPG", under: other, contents: "unaffected")
        let (workspace, _) = try await fixture.open()
        defer { workspace.tabs.forEach(workspace.close) }
        workspace.startReviewMonitoring()
        await workspace.historyTask?.value
        workspace.beginIngest()
        let draft = try #require(workspace.ingestDraft)
        draft.primary = FolderLease(fixture.destination)
        workspace.addIngestFolders([FolderLease(cardFolder), FolderLease(other)], to: draft)
        for scan in draft.ingestScans.values { await scan.value }
        let disconnectedID = try #require(draft.ingestSources.first?.id)
        await (try #require(workspace.previewTransfer(draft))).value
        #expect(draft.ingestPreview?.captureCount == 2)

        try FileManager.default.moveItem(at: card, to: fixture.root.appending(path: "Unmounted"))
        _ = try fixture.write("Frame.JPG", under: cardFolder, contents: "replacement")
        let notifications = NSWorkspace.shared.notificationCenter
        notifications.post(name: NSWorkspace.didUnmountNotification, object: nil,
                           userInfo: [NSWorkspace.volumeURLUserInfoKey: card])
        notifications.post(name: NSWorkspace.didMountNotification, object: nil,
                           userInfo: [NSWorkspace.volumeURLUserInfoKey: card])
        let deadline = ContinuousClock.now + .seconds(1)
        while draft.ingestSources.first?.problem == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(draft.ingestSources.first?.problem == "Source disconnected. Read it again.")
        #expect(draft.ingestSources.first?.captures.isEmpty == true)
        #expect(draft.ingestSources.last?.captures.map(\.filename) == ["Other.JPG"])
        #expect(draft.ingestSources.last?.problem == nil)
        #expect(draft.ingestPreview == nil)
        #expect(workspace.previewTransfer(draft) == nil)
        #expect(workspace.commitTransfer(draft) == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.destination.path).isEmpty)

        workspace.rescanIngestSource(disconnectedID, in: draft)
        await (try #require(draft.ingestScans[disconnectedID])).value
        #expect(draft.ingestSources.first?.problem == nil)
        await (try #require(workspace.previewTransfer(draft))).value
        #expect(draft.ingestPreview?.captureCount == 2)
        await (try #require(workspace.commitTransfer(draft))).value
        await workspace.transferTask?.value
        #expect(workspace.currentJob?.isComplete == true)
        #expect(try String(contentsOf: fixture.destination.appending(path: "Frame.JPG"), encoding: .utf8) == "replacement")
        #expect(try String(contentsOf: fixture.destination.appending(path: "Other.JPG"), encoding: .utf8) == "unaffected")
        if let flush = workspace.flushPendingSaves() { #expect(await flush.value) }
    }

    @Test(arguments: [false, true])
    func anUnannouncedSourceReplacementCannotBeReviewedOrCommitted(reviewed: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let card = try fixture.folder("Card")
        _ = try fixture.write("Frame.JPG", under: card, contents: "original")
        let (workspace, _) = try await fixture.open()
        defer { workspace.tabs.forEach(workspace.close) }
        workspace.beginIngest()
        let draft = try #require(workspace.ingestDraft)
        draft.primary = FolderLease(fixture.destination)
        let source = FolderLease(card)
        workspace.addIngestFolders([source], to: draft)
        for scan in draft.ingestScans.values { await scan.value }
        let presentationID = try #require(draft.windowPresentationID)
        if reviewed {
            await (try #require(workspace.previewTransfer(draft))).value
            try #require(draft.ingestPreview != nil)
        }
        try FileManager.default.moveItem(at: card, to: fixture.root.appending(path: "Unmounted"))
        _ = try fixture.write("Frame.JPG", under: card, contents: "replacement")

        let attempted = reviewed ? workspace.commitTransfer(draft) : workspace.startIngest(draft)
        if !reviewed { #expect(draft.windowPresentationID == nil) }
        await (try #require(attempted)).value
        #expect(workspace.dialog === draft)
        if !reviewed {
            let reopenedPresentationID = try #require(draft.windowPresentationID)
            #expect(reopenedPresentationID != presentationID)
            #expect(draft.ingestStartFeedback?.field == .source(source.url.path))
        }
        #expect(draft.ingestSources.first?.problem == "Source changed. Read it again.")
        #expect(draft.ingestSources.first?.captures.isEmpty == true)
        #expect(draft.ingestPreview == nil)
        #expect(!draft.qualifies)
        let operations = try #require(workspace.operations)
        #expect(try await operations.jobs().isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.destination.path).isEmpty)
    }

    private static let sourceXMP = """
    <x:xmpmeta xmlns:x="adobe:ns:meta/">
      <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
        <rdf:Description rdf:about="" xmlns:xmp="http://ns.adobe.com/xap/1.0/"
            xmlns:dc="http://purl.org/dc/elements/1.1/" xmp:Rating="4" xmp:Label="Blue">
          <dc:subject><rdf:Bag><rdf:li>from card</rdf:li></rdf:Bag></dc:subject>
        </rdf:Description>
      </rdf:RDF>
    </x:xmpmeta>
    """

    private struct Fixture {
        let root: URL
        let destination: URL
        let review: URL
        let support: URL
        let preferences: String

        init() throws {
            let id = UUID().uuidString
            root = testPrivateDirectory
                .appending(path: "frame-review-ingest-workflow-" + id, directoryHint: .isDirectory)
            destination = root.appending(path: "Destination", directoryHint: .isDirectory)
            review = root.appending(path: "Review", directoryHint: .isDirectory)
            support = root.appending(path: "Support", directoryHint: .isDirectory)
            preferences = testDefaultsDomain("FrameReviewIngestWorkflowTests." + id)
            for directory in [destination, review] {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            }
        }

        func folder(_ name: String) throws -> URL {
            let folder = root.appending(path: name, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            return folder
        }

        func write(_ path: String, under source: URL, contents: String) throws -> URL {
            let file = source.appending(path: path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(contents.utf8).write(to: file)
            return file
        }

        @MainActor
        func open(transferFault: @escaping FileOperations.FaultInjection = { _, _ in }) async throws -> (Workspace, ReviewTab) {
            let defaults = try #require(UserDefaults(suiteName: preferences))
            let workspace = testWorkspace(
                supportDirectory: support, transferFault: transferFault, folderAccess: FolderAccess(defaults: defaults)
            )
            // These workflows use fixtures with known names: no folder, original file names and no template.
            if workspace.saved.ingestOptions == nil { workspace.saved.ingestOptions = IngestOptions() }
            let tab = ReviewTab(lease: FolderLease(review))
            workspace.folderTabs.append(tab)
            workspace.folderTabs.activate(tab.id)
            workspace.refreshHistory()
            await workspace.historyTask?.value
            workspace.scan(tab)
            await tab.scanTask?.value
            return (workspace, tab)
        }

        func remove() {
            UserDefaults(suiteName: preferences)?.removePersistentDomain(forName: preferences)
            try? FileManager.default.removeItem(at: root)
        }
    }
}

extension IngestWorkflowTests {
    @Test func exportAvailableDuringIndependentIngest() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let card = try fixture.folder("Card")
        try writeDatedJPEG(to: card.appending(path: "New.JPG"), capturedAt: "2024:02:27 12:00:00")
        let previous = fixture.review.appending(path: "Previous.JPG")
        try writeDatedJPEG(to: previous, capturedAt: "2024:02:26 12:00:00")
        for number in 1...104 {
            try FileManager.default.copyItem(at: previous, to: fixture.review.appending(path: "Previous-\(number).JPG"))
        }
        let reached = OSAllocatedUnfairLock(initialState: false)
        let gate = DispatchSemaphore(value: 0)
        let (w, tab) = try await fixture.open(transferFault: { item, stage in
            guard item.role == .primary, case .beforePublish = stage else { return }
            reached.withLock { $0 = true }
            guard gate.wait(timeout: .now() + .seconds(15)) == .success else { throw CocoaError(.fileWriteUnknown) }
        })
        defer {
            gate.signal()
            w.tabs.forEach(w.close)
        }
        let old = try #require(tab.captures.first)
        tab.choose(old.id, extending: false, toggling: false)
        let before = w.canBeginExport(for: [old])
        try #require(before)
        w.beginIngest()
        let draft = try #require(w.ingestDraft)
        draft.primary = FolderLease(fixture.destination)
        draft.ingestOptions = IngestOptions(folderPattern: "{datesort}_Desk", filenamePattern: "{original}")
        w.addIngestFolders([FolderLease(card)], to: draft)
        for scan in draft.ingestScans.values { await scan.value }
        let starting = try #require(w.startIngest(draft))
        let other = try fixture.folder("Other Review")
        w.addTab(FolderLease(other))
        w.activate(tab)
        await starting.value
        let transfer = try #require(w.transferTask)
        try await waitForIngest("unrelated card paused") { reached.withLock { $0 } && w.dialog == nil }
        try #require(w.activeTab === tab && !tab.isLoading && w.runningTransfer)
        try #require(w.deliveryHandoffBlock(for: old) == nil)
        let during = w.canBeginExport(for: [old])
        // Exercise command execution, not just the router, while the worker is blocked on a different card.
        try #require(tab.visible.count == 105)
        let frames = tab.visible
        for mode in [ReviewMode.preview, .compare] {
            tab.mode = mode
            tab.reference = mode == .compare ? frames[53].id : nil
            let candidates = frames.filter { $0.id != tab.reference }
            tab.choose(candidates[1].id, extending: false, toggling: false)
            for (key, direction) in [("rightArrow", 1), ("leftArrow", -1)] {
                for step in 1...100 {
                    let event = ReviewKeyEvent(chord: .init(key: key), repeating: step > 1)
                    try #require(w.routeReviewKey(event, surface: .canvas, mode: mode))
                    let target = direction == 1 ? 1 + step : 101 - step
                    try #require(tab.focus == candidates[target].id)
                }
            }
        }
        let finalFocus = tab.focus
        gate.signal()
        await transfer.value
        #expect(tab.focus == finalFocus)
        #expect(w.activeTab === tab)
        let after = w.canBeginExport(for: [old])
        try #require(after)
        #expect(during)
    }
}
