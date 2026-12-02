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
    @Test func startWithIncompleteSetupHighlightsEachBlockingFieldWithoutWriting() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let card = try fixture.folder("Card")
        _ = try fixture.write("Frame.JPG", under: card, contents: "photo")
        let (workspace, _) = try await fixture.open()
        workspace.beginIngest()
        let draft = try #require(workspace.dialog)

        func expectBlocked(_ field: IngestStartField, sourceLocation: SourceLocation = #_sourceLocation) {
            #expect(workspace.startIngest(draft) == nil, sourceLocation: sourceLocation)
            #expect(draft.ingestStartFeedback?.field == field, sourceLocation: sourceLocation)
            #expect(!draft.preparing, sourceLocation: sourceLocation)
        }

        expectBlocked(.sources)
        let firstRequest = try #require(draft.ingestStartFeedback?.id)
        expectBlocked(.sources)
        #expect(draft.ingestStartFeedback?.id != firstRequest)
        workspace.addIngestFolders([FolderLease(card)], to: draft)
        for scan in draft.ingestScans.values { await scan.value }

        expectBlocked(.primaryDestination)
        draft.primary = FolderLease(fixture.destination)
        draft.ingestOptions = .initialManualDefaults
        draft.ingestOptions.backupPath = fixture.root.appending(path: "Unavailable Backup").path
        expectBlocked(.backupDestination)
        draft.ingestOptions.backupPath = nil

        expectBlocked(.jobName)
        draft.ingestOptions.jobName = "Assignment"
        draft.ingestOptions.jobFolderPattern = "Delivery/{unknown}"
        expectBlocked(.folderName)
        draft.ingestOptions.jobFolderPattern = "Delivery"
        draft.ingestOptions.filenamePattern = "{unknown}"
        expectBlocked(.fileNames)
        draft.ingestOptions.filenamePattern = "{original}"
        draft.ingestOptions.metadata = .job
        draft.ingestOptions.jobTemplate.setIPTCAction(.fixedDay, for: .dateCreated)
        draft.ingestOptions.jobTemplate.editIPTC(.dateCreated, value: .text("invalid"))
        draft.ingestOptions.jobTemplate.setApplied(true, for: .iptc(.dateCreated))
        expectBlocked(.metadata)

        let operations = try #require(workspace.operations)
        #expect(try await operations.jobs().isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.destination.path).isEmpty)
    }

    @Test func newIngestUsesCaptureDateJobAndFiveDigitSequence() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let workspace = Workspace(supportDirectory: fixture.root)
        var options = workspace.manualIngestDefaults
        #expect(options.incremental)
        #expect(options.filenameSequenceValue == "00001")
        #expect(options.captionTemplateID == IngestMetadataPresets.freelanceID)
        options.jobName = "Desk"
        let day = try Date.ISO8601FormatStyle().parse("2026-11-29T12:00:00Z")
        #expect(try options.jobFolderComponents(on: day, captureDay: "2026-11-25") == ["20261125_Desk"])
        #expect(try options.outputStem(original: "IMG", on: day, offset: 0, captureDay: "2026-11-25") == "20261125_Desk_00001")
    }

    @Test func ingestMetadataOverridesApplyOverSavedCreatorDefaults() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let workspace = Workspace(supportDirectory: fixture.root)
        workspace.saved.defaultIngestMetadata = CaptionTemplate(
            creator: "Creator", credit: "Usual Credit", copyright: "Usual Copyright",
            iptc: [.contactEmail: .set(.list(["mail@example.test"])), .source: .set(.text("Usual Source"))]
        )

        let defaults = try #require(workspace.ingestCaptionTemplate(for: IngestOptions()).patch)
        #expect(defaults.creator == .set("Creator"))
        #expect(defaults.credit == .set("Usual Credit"))

        let options = IngestOptions(metadata: .job, jobTemplate: CaptionTemplate(
            caption: "Assignment caption", credit: "Assignment Credit",
            iptc: [.source: .set(.text("Assignment Source"))]
        ))
        let patch = try #require(workspace.ingestCaptionTemplate(for: options).patch)
        #expect(patch.creator == .set("Creator"))
        #expect(patch.credit == .set("Assignment Credit"))
        #expect(patch.caption == .set("Assignment caption"))
        #expect(patch.copyright == .set("Usual Copyright"))
        #expect(patch.iptc[.source] == .set(.text("Assignment Source")))
        #expect(patch.iptc[.contactEmail] == .set(.list(["mail@example.test"])))
    }

    @Test func ingestPatternsKeepLegacyNamesAndRejectPathsOutsideTheDestination() throws {
        let day = try Date.ISO8601FormatStyle().parse("2026-11-25T12:00:00Z")
        let utc = try #require(TimeZone(secondsFromGMT: 0))
        var options = IngestOptions(jobFolderPattern: "{job}_{date}_{sequence}", jobName: "Desk", jobSequence: 7,
                                    filenamePattern: "{original}_{date}_{sequence}", sequenceStart: 5)
        #expect(try options.jobFolderComponents(on: day, timeZone: utc) == ["Desk_2026-11-25_007"])
        #expect(try options.outputStem(original: "IMG", on: day, offset: 2, timeZone: utc) == "IMG_2026-11-25_0007")
        #expect(!options.usesCaptureDate)

        options.jobFolderPattern = "Pictures/{year4}/{month0}/{day0}/{job}_{ingestsequence}"
        options.filenamePattern = "{filenamebase}_{datesort}_{todaysort}_{seqn}"
        #expect(options.usesCaptureDate)
        #expect(options.usesJobSequence)
        #expect(options.usesFilenameSequence)
        #expect(try options.jobFolderComponents(on: day, timeZone: utc, captureDay: "2024-02-29")
                == ["Pictures", "2024", "02", "29", "Desk_007"])
        #expect(try options.outputStem(original: "IMG", on: day, offset: 2, timeZone: utc, captureDay: "2024-02-29")
                == "IMG_20240229_20261125_0007")

        for pattern in ["/Pictures", "Pictures/", "Pictures//Review", "Pictures/../Review", "Pictures/./Review",
                        "Pictures/   /Review", "Pictures/{original}", "Pictures/{fbas}", "Pictures/{seqn}"] {
            options.jobFolderPattern = pattern
            #expect(throws: (any Error).self, "Invalid job folder: \(pattern)") {
                _ = try options.jobFolderComponents(on: day, timeZone: utc)
            }
        }
        options.jobFolderPattern = "Pictures/{job}"
        options.jobName = "../Review"
        #expect(throws: (any Error).self) { _ = try options.jobFolderComponents(on: day, timeZone: utc) }
        options.filenamePattern = "Nested/{original}"
        #expect(throws: (any Error).self) { _ = try options.outputStem(original: "IMG", on: day, offset: 0, timeZone: utc) }
    }

    @Test func paddedFilenameSequenceSetsStartAndWidthForBothVariables() throws {
        let day = try Date.ISO8601FormatStyle().parse("2026-11-04T12:00:00Z")
        let parsed = try #require(IngestOptions.parseFilenameSequence("005"))
        #expect(parsed.start == 5)
        #expect(parsed.digits == 3)

        var options = IngestOptions(filenamePattern: "{original}_{seqn}_{sequence}",
                                    sequenceStart: parsed.start, sequenceDigits: parsed.digits)
        #expect(options.usesFilenameSequence)
        #expect(options.filenameSequenceValue == "005")
        #expect(try options.outputStem(original: "IMG", on: day, offset: 0) == "IMG_005_005")
        #expect(try options.outputStem(original: "IMG", on: day, offset: 1) == "IMG_006_006")

        let restored = try JSONDecoder().decode(IngestOptions.self, from: JSONEncoder().encode(options))
        #expect(restored == options)
        #expect(restored.filenameSequenceValue == "005")

        options.sequenceStart = 999
        #expect(options.filenameSequenceValue == "999")
        #expect(try options.outputStem(original: "IMG", on: day, offset: 1) == "IMG_1000_1000")
    }

    @Test func paddedFilenameSequenceRejectsInvalidInputAndPreservesZero() throws {
        for value in ["", " 005", "005 ", "+5", "-5", "1.5", "００５", "٠٠٥", "0000000000001", "\(Int.max)0"] {
            #expect(IngestOptions.parseFilenameSequence(value) == nil, "Expected invalid photo number: \(value)")
        }

        let zero = try #require(IngestOptions.parseFilenameSequence("0000"))
        #expect(zero.start == 0)
        #expect(zero.digits == 4)
        let maxPadding = try #require(IngestOptions.parseFilenameSequence("000000000001"))
        #expect(maxPadding.start == 1)
        #expect(maxPadding.digits == 12)
        let maxStart = try #require(IngestOptions.parseFilenameSequence(String(Int.max)))
        #expect(maxStart.start == Int.max)
        #expect((1...12).contains(maxStart.digits))
    }

    @Test func folderSlugUsesTheResolvedJobFolderLeaf() throws {
        let day = try Date.ISO8601FormatStyle().parse("2026-11-04T12:00:00Z")
        let utc = try #require(TimeZone(secondsFromGMT: 0))
        var options = IngestOptions(jobFolderPattern: "20261104_Slug",
                                    filenamePattern: "{todaysort}_{folderslug}_{sequence}", sequenceDigits: 3)
        #expect(try options.jobFolderComponents(on: day, timeZone: utc) == ["20261104_Slug"])
        #expect(try options.outputStem(original: "IMG", on: day, offset: 0, timeZone: utc) == "20261104_Slug_001")

        options.jobFolderPattern = "Archive/{year4}/{capturedate}_Café & News_Desk - East"
        options.filenamePattern = "{datesort}_{folderslug}_{sequence}"
        #expect(options.usesCaptureDate)
        #expect(try options.jobFolderComponents(on: day, timeZone: utc, captureDay: "2024-02-29")
                == ["Archive", "2024", "2024-02-29_Café & News_Desk - East"])
        #expect(try options.outputStem(original: "IMG", on: day, offset: 1, timeZone: utc, captureDay: "2024-02-29")
                == "20240229_Café & News_Desk - East_002")

        options.jobFolderPattern = "Archive/{datesort}_Café & News_Desk - East"
        #expect(try options.outputStem(original: "IMG", on: day, offset: 0, timeZone: utc, captureDay: "YYYY-MM-DD")
                == "YYYYMMDD_Café & News_Desk - East_001")

        options.filenamePattern = "{folderslug}_{sequence}"
        for folder in ["Archive/News_Desk", "Archive/_News_Desk"] {
            options.jobFolderPattern = folder
            #expect(try options.outputStem(original: "IMG", on: day, offset: 0, timeZone: utc) == "News_Desk_001")
        }
    }

    @Test func folderSlugRejectsMissingAndRecursiveJobFolderNames() throws {
        let day = try Date.ISO8601FormatStyle().parse("2026-11-04T12:00:00Z")
        let utc = try #require(TimeZone(secondsFromGMT: 0))
        var options = IngestOptions(filenamePattern: "{folderslug}_{sequence}")
        for folder in ["", "_", "20261104", "20261104_", "2026-11-04_", "Archive/20261104_  ", "Archive/{folderslug}"] {
            options.jobFolderPattern = folder
            #expect(throws: (any Error).self, "Expected a missing or invalid slug in \(folder)") {
                _ = try options.outputStem(original: "IMG", on: day, offset: 0, timeZone: utc)
            }
        }
        #expect(throws: (any Error).self) { _ = try options.jobFolderComponents(on: day, timeZone: utc) }
    }

    @Test func folderSlugReplansEditedIngestNamesAndKeepsCompanionsTogether() async throws {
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
        let draft = try #require(workspace.dialog)
        draft.primary = FolderLease(fixture.destination)
        var options = IngestOptions(jobFolderPattern: "{datesort}_First Edit",
                                    filenamePattern: "{datesort}_{folderslug}_{sequence}", sequenceDigits: 3,
                                    completion: .closed)
        workspace.setIngestOptions(options, in: draft)
        workspace.addIngestFolders([FolderLease(card)], to: draft)
        for scan in draft.ingestScans.values { await scan.value }

        await (try #require(workspace.previewTransfer(draft))).value
        let first = try #require(draft.ingestPreview, Comment(rawValue: draft.error ?? "Ingest preview unavailable"))
        #expect(first.items.first(where: { $0.source.lastPathComponent == "A.jpg" })?.destination.pathComponents.suffix(2)
                == ["20261104_First Edit", "20261104_First Edit_001.jpg"])

        options.jobFolderPattern = "{datesort}_Slug"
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
        let draft = try #require(workspace.dialog)
        let primary = FolderLease(fixture.destination)
        draft.primary = primary
        draft.ingestOptions = IngestOptions(
            jobFolderPattern: "Pictures/{year4}/{datesortdash}/{job}_{ingestsequence}", jobName: "Desk", jobSequence: 7,
            filenamePattern: "{fbas}_{seqn}_{datesort}_{ingestdate}", completion: .closed
        )
        workspace.addIngestFolders([FolderLease(card)], to: draft)
        for scan in draft.ingestScans.values { await scan.value }
        let operations = try #require(workspace.operations)
        let preview = try await workspace.planIngest(
            sources: draft.ingestSources, options: draft.ingestOptions, patch: nil, date: ingestDate,
            primary: primary, backup: nil, operations: operations
        )
        draft.ingestPreview = preview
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
        #expect(workspace.saved.ingestOptions?.jobSequence == 8)
        for item in preview.items {
            #expect(try Data(contentsOf: item.destination) == Data(contentsOf: item.source))
        }
        await workspace.historyTask?.value
        if let flush = workspace.flushPendingSaves() { #expect(await flush.value) }
    }

    private func writeDatedJPEG(
        to url: URL, capturedAt: String = "2024:02:29 23:55:00", gps: GPSCoordinate? = nil
    ) throws {
        let context = try #require(CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let image = try #require(context.makeImage())
        let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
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
        let draft = try #require(workspace.dialog)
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
    func removingPrimaryPromotesAConnectedOrDisconnectedBackup(_ connected: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let backup = connected ? try fixture.folder("Backup") : fixture.root.appending(path: "Disconnected Backup")
        let (workspace, _) = try await fixture.open()
        let primaryLease = workspace.access.authorize(fixture.destination)
        if connected { _ = workspace.access.authorize(backup) }
        workspace.saved.ingestOptions = IngestOptions(primaryPath: primaryLease.url.path, backupPath: backup.path)

        workspace.beginIngest()
        let draft = try #require(workspace.dialog)
        let backupLease = draft.backup
        #expect((backupLease != nil) == connected)
        #expect(draft.ingestOptions.backupPath == backup.path)
        workspace.removeIngestDestination(backup: false, from: draft)

        #expect(draft.primary === backupLease)
        #expect(draft.ingestOptions.primaryPath == (backupLease?.url.path ?? backup.path))
        #expect(draft.backup == nil)
        #expect(draft.ingestOptions.backupPath == nil)
        #expect(workspace.manualIngestDefaults.primaryPath == primaryLease.url.path)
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
                initialWaitingCaptureIDs: completed == 0 ? waiting : nil,
                releasedCaptureIDs: Set(released), updatedItems: updated
            ))
        }

        let batch = mailbox.take()
        #expect(batch.progress?.jobID == job.id)
        #expect(batch.progress?.completedCount == 2)
        #expect(batch.initialWaitingCaptureIDs == waiting)
        #expect(batch.releasedCaptureIDs == waiting)
        #expect(Set(batch.itemsByID.keys) == Set(items.map(\.id)))
        #expect(batch.firstVerifiedPrimaryDirectory == firstVerifiedDirectory)
        #expect(batch.newlyVerifiedPrimaryDirectories == [firstVerifiedDirectory, originalDirectory])
        let drained = mailbox.take()
        #expect(drained.progress == nil)
        #expect(drained.initialWaitingCaptureIDs == nil)
        #expect(drained.releasedCaptureIDs.isEmpty)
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
        let draft = try #require(workspace.dialog)
        draft.primary = FolderLease(fixture.destination)
        draft.ingestOptions = IngestOptions(jobFolderPattern: "Unconfirmed", incremental: true)
        workspace.addIngestFolders([FolderLease(card)], to: draft)
        for scan in draft.ingestScans.values { await scan.value }
        let prepare = try #require(workspace.previewTransfer(draft))

        workspace.dialog = nil
        #expect(prepare.isCancelled)
        await prepare.value
        #expect(draft.ingestPreview == nil)
        #expect(!draft.preparing)
        #expect(!FileManager.default.fileExists(atPath: fixture.destination.appendingPathComponent("Unconfirmed").path))
    }

    @Test func namedIngestTemplateIsFrozenAtReviewAndUnavailableNamesBlockPlanning() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let card = try fixture.folder("Card")
        let photo = try fixture.write("Frame.JPG", under: card, contents: "photo")
        let (workspace, _) = try await fixture.open()
        defer { workspace.tabs.forEach(workspace.close) }
        workspace.saved.template = CaptionTemplate(caption: "Current template")
        let named = try workspace.saveNamedCaptionTemplate(CaptionTemplate(caption: "Reviewed ingest"), named: "Desk")
        workspace.beginIngest()
        let draft = try #require(workspace.dialog)
        draft.primary = FolderLease(fixture.destination)
        workspace.addIngestFolders([FolderLease(card)], to: draft)
        for scan in draft.ingestScans.values { await scan.value }

        var options = IngestOptions(metadata: .saved, captionTemplateID: UUID(), completion: .closed)
        workspace.setIngestOptions(options, in: draft)
        #expect(workspace.previewTransfer(draft) == nil)
        #expect(draft.error == CaptionTemplateLibraryError.missing.localizedDescription)
        #expect(draft.ingestPreview == nil)

        options.captionTemplateID = named.id
        workspace.setIngestOptions(options, in: draft)
        workspace.saveIngestPreset("Delivery", from: draft)
        let planning = try #require(workspace.previewTransfer(draft))
        _ = try workspace.renameNamedCaptionTemplate(named.id, to: "Renamed desk")
        _ = try workspace.saveNamedCaptionTemplate(CaptionTemplate(caption: "Later ingest"), named: "Renamed desk")
        await planning.value
        let preview = try #require(draft.ingestPreview, Comment(rawValue: draft.error ?? "Ingest review unavailable"))
        #expect(draft.previewCaptionTemplateName == "Desk")
        #expect(workspace.saved.ingestPresets?.first?.options.captionTemplateID == named.id)

        try workspace.deleteNamedCaptionTemplate(named.id)
        let committing = try #require(workspace.commitTransfer(draft))
        await committing.value
        await workspace.transferTask?.value
        let sidecar = try await workspace.metadata.read(preview.primary.appending(path: "Frame.xmp"))
        #expect(sidecar.metadata.caption == "Reviewed ingest")
        #expect(try Data(contentsOf: preview.primary.appending(path: "Frame.JPG")) == Data(contentsOf: photo))
        #expect(!FileManager.default.fileExists(atPath: card.appending(path: "Frame.xmp").path))
        if let flush = workspace.flushPendingSaves() { #expect(await flush.value) }
    }

    @Test func ingestMetadataCheckboxRemembersTemplateWhileUnchecked() throws {
        struct LegacyOptions: Decodable {
            let metadata: IngestMetadataChoice
        }

        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        let templateID = UUID()
        var named = IngestOptions(metadata: .saved, captionTemplateID: templateID)
        #expect(named.appliesMetadata)
        named.appliesMetadata = false
        let namedData = try encoder.encode(named)
        #expect(try decoder.decode(LegacyOptions.self, from: namedData).metadata == .none)
        var restored = try decoder.decode(IngestOptions.self, from: namedData)
        #expect(!restored.appliesMetadata)
        #expect(restored.selectedMetadataTemplate == .saved)
        #expect(restored.captionTemplateID == templateID)
        restored.appliesMetadata = true
        #expect(restored.metadata == .saved)
        #expect(restored.captionTemplateID == templateID)

        var job = IngestOptions()
        let template = CaptionTemplate(caption: "This ingest only")
        job.selectedMetadataTemplate = .job
        job.jobTemplate = template
        let jobData = try encoder.encode(job)
        #expect(try decoder.decode(LegacyOptions.self, from: jobData).metadata == .none)
        restored = try decoder.decode(IngestOptions.self, from: jobData)
        #expect(!restored.appliesMetadata)
        #expect(restored.selectedMetadataTemplate == .job)
        #expect(restored.jobTemplate == template)
        restored.appliesMetadata = true
        #expect(restored.metadata == .job)
        #expect(restored.jobTemplate == template)
    }

    @Test(arguments: [false, true])
    func ingestMetadataCheckboxControlsTransferOutput(apply: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let card = try fixture.folder("Card")
        let existing = try fixture.write("Frame.xmp", under: card, contents: Self.sourceXMP)
        _ = try fixture.write("Frame.JPG", under: card, contents: "photo with a sidecar")
        _ = try fixture.write("Other.JPG", under: card, contents: "photo without a sidecar")
        let (workspace, _) = try await fixture.open()
        defer { workspace.tabs.forEach(workspace.close) }
        let named = try workspace.saveNamedCaptionTemplate(CaptionTemplate(caption: "Desk caption"), named: "Desk")
        workspace.beginIngest()
        let draft = try #require(workspace.dialog)
        draft.primary = FolderLease(fixture.destination)
        workspace.addIngestFolders([FolderLease(card)], to: draft)
        for scan in draft.ingestScans.values { await scan.value }

        var options = IngestOptions(metadata: .saved, captionTemplateID: named.id, completion: .closed)
        workspace.setIngestOptions(options, in: draft)
        await (try #require(workspace.previewTransfer(draft))).value
        #expect(draft.previewCaptionTemplateName == "Desk")
        options.appliesMetadata = false
        workspace.setIngestOptions(options, in: draft)
        #expect(draft.ingestPreview == nil)
        #expect(draft.ingestOptions.captionTemplateID == named.id)
        if apply {
            options.appliesMetadata = true
            workspace.setIngestOptions(options, in: draft)
        }

        await (try #require(workspace.previewTransfer(draft))).value
        let preview = try #require(draft.ingestPreview, Comment(rawValue: draft.error ?? "Ingest review unavailable"))
        #expect(draft.previewCaptionTemplateName == (apply ? "Desk" : nil))
        #expect(draft.previewCaptionTemplateHasChanges == apply)
        await (try #require(workspace.commitTransfer(draft))).value
        await workspace.transferTask?.value

        let copied = preview.primary.appending(path: "Frame.xmp")
        let generated = preview.primary.appending(path: "Other.xmp")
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
        workspace.saved.template = template
        let named = useNamedTemplate ? try workspace.saveNamedCaptionTemplate(template, named: "Desk") : nil
        workspace.beginIngest()
        let draft = try #require(workspace.dialog)
        draft.primary = FolderLease(fixture.destination)
        workspace.addIngestFolders([FolderLease(card)], to: draft)
        for scan in draft.ingestScans.values { await scan.value }
        let options = IngestOptions(metadata: .saved, captionTemplateID: named?.id, completion: .closed)
        workspace.setIngestOptions(options, in: draft)
        workspace.saveIngestPreset("Delivery", from: draft)
        #expect(throws: (any Error).self) { try workspace.ingestCaptionTemplate(for: options) }

        let planning = try #require(workspace.previewTransfer(draft))
        await planning.value
        let preview = try #require(draft.ingestPreview, Comment(rawValue: draft.error ?? "Ingest review unavailable"))
        #expect(draft.previewCaptionTemplateName == (named?.name ?? "Current Template"))
        #expect(!draft.previewCaptionTemplateHasChanges)
        #expect(!FileManager.default.fileExists(atPath: preview.primary.appending(path: "Frame.xmp").path))

        let committing = try #require(workspace.commitTransfer(draft))
        await committing.value
        await workspace.transferTask?.value
        for file in [photo, sidecar, other] {
            #expect(try Data(contentsOf: preview.primary.appending(path: file.lastPathComponent)) == Data(contentsOf: file))
        }
        #expect(!FileManager.default.fileExists(atPath: preview.primary.appending(path: "Other.xmp").path))
        #expect(workspace.saved.template == template)
        #expect(workspace.saved.namedCaptionTemplates.first == named)
        #expect(workspace.saved.ingestPresets?.first?.options == options)
        if let flush = workspace.flushPendingSaves() { #expect(await flush.value) }
    }

    @Test(arguments: [IngestCompletion.firstVerified, .finished, .closed])
    func manualIngestWaitsForCompanionsAndReusesTheFirstOutputTab(_ completion: IngestCompletion) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let card = try fixture.folder("Card")
        _ = try fixture.write("DCIM/100MEDIA/Alpha.JPG", under: card, contents: "first capture")
        _ = try fixture.write("DCIM/100MEDIA/Alpha.xmp", under: card, contents: Self.sourceXMP)
        _ = try fixture.write("DCIM/200MEDIA/Zulu.JPG", under: card, contents: "later capture")
        _ = try fixture.write("Previous.JPG", under: fixture.review, contents: "previous take")
        let names = ["Alpha.JPG", "Alpha.xmp", "Zulu.JPG"]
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
        let draft = try #require(workspace.dialog)
        draft.primary = FolderLease(fixture.destination)
        draft.ingestOptions = IngestOptions(
            layout: .preserveHierarchy, separateSources: true, jobFolderPattern: "Assignment",
            completion: completion
        )
        workspace.addIngestFolders([FolderLease(card)], to: draft)
        for task in draft.ingestScans.values { await task.value }
        await (try #require(workspace.previewTransfer(draft))).value
        let preview = try #require(draft.ingestPreview, Comment(rawValue: draft.error ?? "Ingest preview unavailable"))
        let firstFolder = preview.primary.appending(path: "Assignment/Card/DCIM/100MEDIA", directoryHint: .isDirectory)
        let firstPhoto = firstFolder.appending(path: "Alpha.JPG")
        let laterPhoto = preview.primary.appending(path: "Assignment/Card/DCIM/200MEDIA/Zulu.JPG")
        #expect(preview.items.first?.destination.path == firstPhoto.path)
        #expect(preview.items.last?.destination.path == laterPhoto.path)
        #expect(!FileManager.default.fileExists(atPath: firstFolder.path))

        await (try #require(workspace.commitTransfer(draft))).value
        let transfer = try #require(workspace.transferTask)
        let inspection: Result<Void, any Error>
        do {
            try await waitForIngest("initial progress before publication") {
                reached.withLock { $0.contains("Alpha.JPG") } && workspace.liveTransferProgress?.primary.total == 3
            }
            #expect(workspace.dialog == nil)
            #expect(workspace.runningTransfer)
            #expect(workspace.activeID == originalTab.id)
            #expect(workspace.tabs.map(\.id) == [originalTab.id])
            #expect(presentations.isEmpty)
            #expect(workspace.liveTransferProgress?.primary.completed == 0)
            #expect(FileManager.default.fileExists(atPath: firstFolder.path))
            #expect(!FileManager.default.fileExists(atPath: firstPhoto.path))
            let operations = try #require(workspace.operations)
            let jobID = try #require(workspace.currentJob?.id)
            let recorded = try #require(try await operations.historyReader.job(id: jobID))
            #expect(recorded.items.map(\.destination) == preview.items.map(\.destination))
            #expect(recorded.ingestFinishAction == draft.ingestOptions.finishAction)

            gates["Alpha.JPG"]?.signal()
            try await waitForIngest("the sidecar pause") { reached.withLock { $0.contains("Alpha.xmp") } }
            #expect(FileManager.default.fileExists(atPath: firstPhoto.path))
            #expect(!FileManager.default.fileExists(atPath: firstFolder.appending(path: "Alpha.xmp").path))
            #expect(workspace.tabs.map(\.id) == [originalTab.id])
            // A user can open the folder themselves before its companions finish.
            // Verification must refresh that withheld capture and reuse the existing tab.
            workspace.addTab(FolderLease(firstFolder), activateTab: false)
            let openedTab = try #require(workspace.tabs.first { $0.lease.url.path == firstFolder.path })
            openedTab.watcher = nil
            let heldID = CopyDestinations.captureID(for: firstPhoto)
            workspace.scan(openedTab)
            try await waitForIngest("the scan to withhold the published JPEG") {
                openedTab.withheldIngestCaptureIDs.contains(heldID)
            }
            #expect(openedTab.captures.isEmpty)
            #expect(openedTab.visible.isEmpty)
            #expect(workspace.transferReservations?[jobID]?.captureIDs.contains(heldID) == true)

            gates["Alpha.xmp"]?.signal()
            try await waitForIngest("the first capture to be released while the later capture is paused") {
                reached.withLock { $0.contains("Zulu.JPG") } && openedTab.captures.first?.filename == firstPhoto.lastPathComponent
            }
            let capture = try #require(openedTab.captures.first)
            #expect(capture.primary.url.resolvingSymlinksInPath().path == firstPhoto.path)
            #expect(Set(capture.files.map(\.url.lastPathComponent)) == ["Alpha.JPG", "Alpha.xmp"])
            #expect(workspace.activeID == openedTab.id)
            #expect(workspace.tabs.map(\.id) == [originalTab.id, openedTab.id])
            #expect(originalTab.focus == previous)
            #expect(originalTab.selection == [previous])
            #expect(presentations == [.contactSheet])
            #expect(!FileManager.default.fileExists(atPath: laterPhoto.path))
            #expect(workspace.liveTransferProgress?.primary.completed == 2)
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
        #expect(workspace.tabs.count == 3)
        #expect(workspace.tabs.contains { $0.lease.url.path == laterPhoto.deletingLastPathComponent().path })
        #expect(presentations == [.contactSheet])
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
        let draft = try #require(workspace.dialog)
        draft.primary = FolderLease(fixture.destination)
        draft.ingestOptions = IngestOptions(jobFolderPattern: "{datesort}_Desk", filenamePattern: "{original}")
        workspace.addIngestFolders([FolderLease(card)], to: draft)
        for scan in draft.ingestScans.values { await scan.value }
        let starting = try #require(workspace.startIngest(draft))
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
            try await waitForIngest("the first photo before publication") { reached.withLock { $0.contains("Alpha.JPG") } }
            #expect(workspace.runningTransfer)
            #expect(workspace.dialog == nil)
            #expect(workspace.tabs.count == (changesTabsBeforeFirst ? 2 : 1))
            #expect(workspace.activeID == originalTab.id)
            #expect(presentations.isEmpty)
            gates["Alpha.JPG"]?.signal()
            try await waitForIngest("the first photo's unfinished companion") { reached.withLock { $0.contains("Alpha.xmp") } }
            #expect(!workspace.tabs.contains { $0.lease.url.path == folders[0].path })
            gates["Alpha.xmp"]?.signal()
            try await waitForIngest("the first cullable tab while the next photo is paused") {
                reached.withLock { $0.contains("Bravo.JPG") }
                    && workspace.tabs.first(where: { $0.lease.url.path == folders[0].path })?.visible.count == 1
            }
            let firstTab = try #require(workspace.tabs.first { $0.lease.url.path == folders[0].path })
            #expect(workspace.runningTransfer)
            #expect(workspace.activeID == (changesTabsBeforeFirst ? originalTab.id : firstTab.id))
            #expect(presentations == (changesTabsBeforeFirst ? [] : [.contactSheet]))
            #expect(workspace.transferBlock(for: try #require(firstTab.visible.first)) == nil)
            workspace.activate(firstTab)
            let first = try #require(firstTab.visible.first)
            firstTab.choose(first.id, extending: false, toggling: false)
            firstTab.mode = .preview
            gates["Bravo.JPG"]?.signal()
            try await waitForIngest("the next output's unpublished photo") { reached.withLock { $0.contains("Charlie.JPG") } }
            gates["Charlie.JPG"]?.signal()
            try await waitForIngest("the second output in a background tab before the third publishes") {
                reached.withLock { $0.contains("Delta.JPG") } && firstTab.visible.count == 2
                    && workspace.tabs.first(where: { $0.lease.url.path == folders[1].path })?.visible.count == 1
            }
            #expect(workspace.runningTransfer)
            #expect(!FileManager.default.fileExists(atPath: folders[2].appending(path: "Delta.JPG").path))
            #expect(workspace.activeID == firstTab.id)
            #expect(firstTab.focus == first.id)
            #expect(firstTab.selection == [first.id])
            #expect(firstTab.mode == .preview)
            #expect(workspace.tabs.filter { $0.lease.url.path == folders[0].path }.count == 1)
            let selected = try #require(firstTab.visible.first { $0.filename == "Bravo.JPG" })
            firstTab.choose(selected.id, extending: false, toggling: false)
            if changesTabsBeforeFirst { workspace.activate(originalTab) }
            gates["Delta.JPG"]?.signal()
            try await waitForIngest("the third output in a background tab while the last photo is paused", diagnostics:
                "Paused at \(reached.withLock { $0.sorted() }); expected \(folders.map(\.path)); tabs \(workspace.tabs.map { "\($0.lease.url.path): \($0.captures.map(\.filename)) / visible \($0.visible.count) / \($0.scanError ?? "no error")" })"
            ) {
                reached.withLock { $0.contains("Echo.JPG") }
                    && workspace.tabs.first(where: { $0.lease.url.path == folders[2].path })?.visible.count == 1
            }
            #expect(workspace.runningTransfer)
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
        #expect(workspace.dialog == nil)
        #expect(workspace.notice == nil)
        #expect(workspace.currentJob?.items.allSatisfy {
            (try? Data(contentsOf: $0.destination)) == (try? Data(contentsOf: $0.source))
        } == true)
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
        let draft = try #require(workspace.dialog)
        draft.primary = FolderLease(fixture.destination)
        draft.ingestOptions = IngestOptions(jobFolderPattern: "{datesort}_Desk")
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
        for index in failedOutput..<3 {
            let path = try #require(draft.primary).url.appending(path: "202402\(27 + index)_Desk").path
            #expect(!workspace.tabs.contains { $0.lease.url.path == path })
        }
        #expect(workspace.operationMessage?.contains("Primary") == true)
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
        let draft = try #require(workspace.dialog)
        draft.primary = FolderLease(fixture.destination)
        draft.ingestOptions = IngestOptions(jobFolderPattern: "Assignment")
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
        #expect(presentations.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: preview.primary.appending(path: "Assignment").path))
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
        let draft = try #require(workspace.dialog)
        draft.primary = FolderLease(fixture.destination)
        draft.backup = FolderLease(backup)
        draft.ingestOptions = IngestOptions(jobFolderPattern: "Assignment")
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
        #expect(capture.files.count == 2)
        #expect(workspace.transferBlock(for: capture) == nil)
        #expect(workspace.activeID == primaryTab.id)
    }

    private func waitForIngest(_ step: String, diagnostics: @autoclosure () -> String = "", until condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(condition(), Comment(rawValue: "Waiting for \(step). \(diagnostics())"))
    }

    @Test func separateSourcesWithEqualNamesPreserveHierarchyAndApplyJobTemplate() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let left = try fixture.folder("Left/Card")
        let right = try fixture.folder("Right/Card")
        let firstImage = try fixture.write("DCIM/100MEDIA/Frame.JPG", under: left, contents: "left photo")
        let sidecar = try fixture.write("DCIM/100MEDIA/Frame.xmp", under: left, contents: Self.sourceXMP)
        let secondImage = try fixture.write("DCIM/100MEDIA/Frame.JPG", under: right, contents: "right photo")
        _ = try fixture.write("Already Reviewing.JPG", under: fixture.review, contents: "review frame")
        let (workspace, originalTab) = try await fixture.open()
        defer { workspace.tabs.forEach(workspace.close) }

        workspace.beginIngest()
        let draft = try #require(workspace.dialog)
        draft.primary = FolderLease(fixture.destination)
        var template = CaptionTemplate(caption: "Ingested for the editor", headline: "Assignment", iptc: [
            .locationCreated: .set(.records([IPTCRecord(fields: [.locationCity: .text("Boston")])]))
        ])
        template.setAction(.clear, for: .keywords)
        draft.ingestOptions = IngestOptions(
            layout: .preserveHierarchy, separateSources: true,
            jobFolderPattern: "{job}_{sequence}", jobName: "Assignment", jobSequence: 7,
            filenamePattern: "{original}_{sequence}", sequenceStart: 1,
            metadata: .job,
            jobTemplate: template,
            completion: .firstVerified, openInBackground: true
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
        let tails = photos.map { Array($0.pathComponents.suffix(4)) }
        #expect(Set(tails.compactMap(\.first)).count == 2)
        for tail in tails {
            #expect(Array(tail.dropFirst().dropLast()) == ["DCIM", "100MEDIA"])
            #expect(tail.first?.hasPrefix("Card") == true)
        }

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
        #expect(workspace.saved.ingestOptions?.jobSequence == 8)
        #expect(workspace.saved.ingestOptions?.primaryPath == draft.primary?.url.path)
        if let flush = workspace.flushPendingSaves() { #expect(await flush.value) }
    }

    @Test func directStartIngestsRawJPEGAndSidecarOnceWithALegacyPreset() async throws {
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
        let legacy = IngestOptions(
            primaryPath: destination.url.path, layout: .preserveHierarchy, separateSources: true,
            jobFolderPattern: "Delivery", filenamePattern: "Delivery_{original}",
            fileFilter: .rawOnly, lockFilter: .locked, incremental: true,
            completion: .closed, openInBackground: true, ejectWhenComplete: true
        )
        let preset = IngestPreset(name: "Legacy", options: legacy)
        workspace.saved.ingestOptions = legacy
        workspace.saved.ingestPresets = [preset]

        workspace.beginIngest()
        let draft = try #require(workspace.dialog)
        #expect(draft.ingestOptions.fileFilter == .all)
        #expect(draft.ingestOptions.lockFilter == .all)
        workspace.loadIngestPreset(preset, in: draft)
        #expect(draft.ingestOptions.fileFilter == .all)
        #expect(draft.ingestOptions.lockFilter == .all)
        #expect(draft.ingestOptions.layout == .flatten)
        #expect(!draft.ingestOptions.separateSources)
        #expect(!draft.ingestOptions.openInBackground)
        #expect(!draft.ingestOptions.ejectWhenComplete)
        #expect(draft.ingestOptions.incremental)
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
        #expect(workspace.saved.ingestPresets == [preset])

        workspace.beginIngest()
        let next = try #require(workspace.dialog)
        workspace.addIngestFolders([FolderLease(card)], to: next)
        for scan in next.ingestScans.values { await scan.value }
        await (try #require(workspace.startIngest(next))).value

        #expect(workspace.dialog === next)
        #expect(next.ingestNotice == "All selected captures are already verified at the destination.")
        #expect(next.ingestPreview == nil)
        #expect(next.error == nil)
        let operations = try #require(workspace.operations)
        #expect(try await operations.jobs().map(\.id) == [job.id])

        var revisedOptions = next.ingestOptions
        revisedOptions.incremental = false
        workspace.setIngestOptions(revisedOptions, in: next)
        workspace.saveIngestPreset(preset.name, from: next)
        var expectedLegacy = preset
        expectedLegacy.options.incremental = false
        let savedPreset = try #require(workspace.saved.ingestPresets?.first)
        #expect(savedPreset == expectedLegacy)
        workspace.loadIngestPreset(savedPreset, in: next)
        #expect(!next.ingestOptions.incremental)
        #expect(next.ingestOptions.fileFilter == .all)
        #expect(next.ingestOptions.lockFilter == .all)
        if let flush = workspace.flushPendingSaves() { #expect(await flush.value) }
    }

    @Test func cancellingDirectStartBeforePlanningDoesNotWriteOutputOrJournal() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let card = try fixture.folder("Card")
        _ = try fixture.write("Frame.JPG", under: card, contents: "photo")
        let (workspace, _) = try await fixture.open()
        defer { workspace.tabs.forEach(workspace.close) }
        workspace.beginIngest()
        let draft = try #require(workspace.dialog)
        draft.primary = FolderLease(fixture.destination)
        draft.ingestOptions = IngestOptions(jobFolderPattern: "Cancelled")
        workspace.addIngestFolders([FolderLease(card)], to: draft)
        for scan in draft.ingestScans.values { await scan.value }

        let start = try #require(workspace.startIngest(draft))
        workspace.cancelTransferDraft(draft)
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
        let draft = try #require(workspace.dialog)
        draft.primary = destination
        draft.ingestOptions = IngestOptions(jobFolderPattern: "Delivery", incremental: true)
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
            workspace.setIngestReverseGeocoding(false, in: draft)
        }

        await (try #require(workspace.startIngest(draft))).value
        await workspace.transferTask?.value
        let job = try #require(workspace.currentJob, Comment(rawValue: draft.error ?? "Ingest job unavailable"))
        #expect(job.isComplete)
        let output = destination.url.appending(path: "Delivery")
        let sidecar = output.appending(path: "GPS.xmp")
        #expect(try Data(contentsOf: output.appending(path: "GPS.JPG")) == photoBytes)
        #expect(try Data(contentsOf: photo) == photoBytes)
        #expect(!FileManager.default.fileExists(atPath: card.appending(path: "GPS.xmp").path))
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
        let rerun = try #require(workspace.dialog)
        #expect(!rerun.reverseGeocodesGPS)
        #expect(rerun.ingestOptions.incremental)
        workspace.addIngestFolders([FolderLease(card)], to: rerun)
        for scan in rerun.ingestScans.values { await scan.value }
        if !optIn { workspace.setIngestReverseGeocoding(false, in: rerun) }
        await (try #require(workspace.startIngest(rerun))).value
        #expect(rerun.ingestNotice == "All selected captures are already verified at the destination.")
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
        workspace.preferences.metadataWriteMode = .sidecar
        let namedSidecar = card.appending(path: "Named.xmp")
        let original = try await workspace.metadata.read(namedSidecar)
        _ = try await workspace.metadata.apply(XMPPatch(iptc: [.city: .set(.text("Editorial city"))]),
                                               to: namedSidecar, expected: original.version)

        workspace.beginIngest()
        let draft = try #require(workspace.dialog)
        draft.primary = FolderLease(fixture.destination)
        workspace.addIngestFolders([FolderLease(card)], to: draft)
        for scan in draft.ingestScans.values { await scan.value }
        draft.reverseGeocodesGPS = true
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

        await (try #require(workspace.startIngest(draft))).value
        await workspace.transferTask?.value
        #expect(workspace.currentJob?.isComplete == true)
        #expect(requests.withLock { $0 } == 2)
        let written = try await workspace.metadata.read(fixture.destination.appending(path: "Anchor.xmp"))
        #expect(written.metadata.iptc[.locationCreated] == .records([IPTCRecord(fields: [
            .locationCity: .text("Cambridge"),
            .locationCountry: .text("United States of America"), .locationCountryCode: .text("US"),
            .locationStateOrProvince: .text("Massachusetts")
        ])]))
        #expect(written.metadata.iptc[.locationAttribution] == .text(try #require(suggestions["Anchor.JPG"]?.attribution)))
        let reused = try await workspace.metadata.read(fixture.destination.appending(path: "Nearby.xmp"))
        #expect(reused.metadata.iptc[.locationCreated] == written.metadata.iptc[.locationCreated])
        #expect(reused.metadata.iptc[.locationAttribution] == written.metadata.iptc[.locationAttribution])
        let preserved = try await workspace.metadata.read(fixture.destination.appending(path: "Named.xmp"))
        #expect(preserved.metadata.iptc[.city] == .text("Editorial city"))
        #expect(preserved.metadata.iptc[.locationAttribution] == nil)
    }

    @Test func typedCityWinsWhileBlankLocationFieldsFollowEachGPSResult() async throws {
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
        let draft = try #require(workspace.dialog)
        draft.primary = FolderLease(fixture.destination)
        workspace.addIngestFolders([FolderLease(card)], to: draft)
        for scan in draft.ingestScans.values { await scan.value }
        draft.cancelIngestGPSLookup()
        #expect(draft.reverseGeocodesGPS)
        #expect(!draft.ingestOptions.appliesMetadata)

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
        draft.ingestLocationOverrides = IngestLocationOverrides(city: "  Assignment City  ", stateOrProvince: " ", country: "")

        await (try #require(workspace.startIngest(draft))).value
        await workspace.transferTask?.value
        #expect(workspace.currentJob?.isComplete == true)
        for (city, region) in cities {
            let metadata = try await workspace.metadata.read(fixture.destination.appending(path: "\(city).xmp")).metadata
            #expect(metadata.iptc[.locationCreated] == .records([IPTCRecord(fields: [
                .locationCity: .text("Assignment City"), .locationStateOrProvince: .text(region),
                .locationCountry: .text("United States of America"), .locationCountryCode: .text("US")
            ])]))
            #expect(metadata.iptc[.city] == .text("Assignment City"))
            #expect(metadata.iptc[.locationAttribution] == .text(""))
        }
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
        workspace.saved.defaultIngestMetadata = CaptionTemplate(creator: "Saved Photographer", credit: "Saved Credit")
        let source = card.appending(path: "Frame.xmp")
        let previous = try await workspace.metadata.read(source)
        _ = try await workspace.metadata.apply(
            XMPPatch(creator: .set("Incoming Photographer"), credit: .set("Incoming Credit"),
                     iptc: [.city: .set(.text("Original City"))]),
            to: source, expected: previous.version
        )
        let sourceBytes = try Data(contentsOf: source)

        workspace.beginIngest()
        let draft = try #require(workspace.dialog)
        draft.primary = FolderLease(fixture.destination)
        workspace.addIngestFolders([FolderLease(card)], to: draft)
        for scan in draft.ingestScans.values { await scan.value }
        #expect(draft.ingestGPSAvailability == .available)
        #expect(draft.ingestGPSLookup == nil)
        let suppressed = await workspace.resolveIngestLocations(draft.ingestSources, configuredOnlineKey: {
            Issue.record("The master switch should prevent accessing any online credentials.")
            return nil
        })
        #expect(suppressed.places.isEmpty)
        #expect(suppressed.onlineSuggestions.isEmpty)
        #expect(!draft.ingestOptions.appliesMetadata)

        await (try #require(workspace.startIngest(draft))).value
        await workspace.transferTask?.value
        #expect(workspace.currentJob?.isComplete == true)
        let output = try await workspace.metadata.read(fixture.destination.appending(path: "Frame.xmp")).metadata
        #expect(output.creator == "Saved Photographer")
        #expect(output.credit == "Saved Credit")
        #expect(output.iptc[.city] == .text("Original City"))
        #expect(try Data(contentsOf: source) == sourceBytes)
    }

    @Test func typedLocationWorksWithoutGPSOrAMetadataTemplateAndStartsFreshNextTime() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let card = try fixture.folder("Untagged Card")
        try writeDatedJPEG(to: card.appending(path: "Frame.JPG"))

        let (workspace, _) = try await fixture.open()
        defer { workspace.tabs.forEach(workspace.close) }
        workspace.preferences.metadataWriteMode = .sidecar
        let sourceSidecar = card.appending(path: "Frame.xmp")
        let original = try await workspace.metadata.read(sourceSidecar)
        _ = try await workspace.metadata.apply(XMPPatch(iptc: [
            .locationCreated: .set(.records([IPTCRecord(fields: [
                .locationName: .text("Existing site"), .locationCity: .text("Boston"),
                .locationCountry: .text("United States of America"), .locationCountryCode: .text("US")
            ])])),
            .city: .set(.text("Boston")), .country: .set(.text("United States of America")),
            .countryCode: .set(.text("US")), .locationAttribution: .set(.text("Prior GPS source"))
        ]), to: sourceSidecar, expected: original.version)
        let originalBytes = try Data(contentsOf: sourceSidecar)

        workspace.beginIngest()
        let draft = try #require(workspace.dialog)
        draft.primary = FolderLease(fixture.destination)
        workspace.addIngestFolders([FolderLease(card)], to: draft)
        for scan in draft.ingestScans.values { await scan.value }
        #expect(!draft.reverseGeocodesGPS)
        #expect(!draft.ingestOptions.appliesMetadata)
        draft.ingestLocationOverrides = IngestLocationOverrides(city: "Montréal", stateOrProvince: "Quebec", country: "Canada")

        await (try #require(workspace.startIngest(draft))).value
        await workspace.transferTask?.value
        #expect(workspace.currentJob?.isComplete == true)
        let metadata = try await workspace.metadata.read(fixture.destination.appending(path: "Frame.xmp")).metadata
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
        #expect(record.fields[.locationName] == .text("Existing site"))
        #expect(record.fields[.locationCity] == .text("Montréal"))
        #expect(record.fields[.locationStateOrProvince] == .text("Quebec"))
        #expect(record.fields[.locationCountry] == .text("Canada"))
        #expect(record.fields[.locationCountryCode] == .text("CA"))
        #expect(try Data(contentsOf: sourceSidecar) == originalBytes)

        workspace.beginIngest()
        let next = try #require(workspace.dialog)
        #expect(next.ingestLocationOverrides.city.isEmpty)
        #expect(next.ingestLocationOverrides.stateOrProvince.isEmpty)
        #expect(next.ingestLocationOverrides.country.isEmpty)
    }

    @Test func startFromProvisionalSampleWaitsForPhotoCoordinates() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let card = try fixture.folder("Card")
        let coordinate = try #require(GPSCoordinate(latitude: 42.375, longitude: -71.125))
        try writeDatedJPEG(to: card.appending(path: "GPS.JPG"), gps: coordinate)
        let (workspace, _) = try await fixture.open()
        defer { workspace.tabs.forEach(workspace.close) }
        workspace.preferences.metadataWriteMode = .sidecar
        workspace.beginIngest()
        let draft = try #require(workspace.dialog)
        draft.primary = FolderLease(fixture.destination)

        let completed = try await Workspace.scanIngestSource(FolderLease(card), includesGPS: true)
        var provisional = completed
        provisional.scanning = true
        provisional.gpsReports = [:]
        draft.ingestSources = [provisional]
        #expect(draft.ingestGPSAvailability == .checking)
        #expect(!draft.reverseGeocodesGPS)
        var finishScan: CheckedContinuation<Void, Never>?
        defer { finishScan?.resume() }
        draft.ingestScans[completed.id] = Task {
            await withCheckedContinuation { finishScan = $0 }
            draft.ingestSources = [completed]
            draft.ingestScans.removeValue(forKey: completed.id)
        }
        try await waitForIngest("pending GPS scan") { finishScan != nil }
        #expect(draft.qualifies)
        let start = try #require(workspace.startIngest(draft))
        await Task.yield()
        #expect(draft.preparing)
        #expect(workspace.currentJob == nil)
        finishScan?.resume()
        finishScan = nil

        await start.value
        await workspace.transferTask?.value
        #expect(workspace.currentJob?.isComplete == true)
        let written = try await workspace.metadata.read(fixture.destination.appending(path: "GPS.xmp"))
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
        let draft = try #require(workspace.dialog)
        #expect(draft.ingestGPSAvailability == .noSources)

        workspace.addIngestFolders([FolderLease(geotagged)], to: draft)
        for scan in draft.ingestScans.values { await scan.value }
        let first = try #require(draft.ingestSources.first)
        #expect(first.gpsSample?.coordinatesFound == 1)
        #expect(draft.ingestGPSAvailability == .available)
        #expect(draft.reverseGeocodesGPS)
        workspace.setIngestReverseGeocoding(false, in: draft)
        #expect(!draft.reverseGeocodesGPS)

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
    }

    @Test(arguments: [false, true])
    func photoMechanicPresetGeocodesBeforeResolvingCaptionVariablesAndKeepsFallbacks(overridesCity: Bool) async throws {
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
        let draft = try #require(workspace.dialog)
        var options = IngestOptions(metadata: .saved, captionTemplateID: imported.id)
        workspace.setIngestOptions(options, in: draft)
        #expect(!draft.reverseGeocodesGPS)
        options.captionTemplateID = old.id
        workspace.setIngestOptions(options, in: draft)
        #expect(!draft.reverseGeocodesGPS)
        options.captionTemplateID = noLookup.id
        workspace.setIngestOptions(options, in: draft)
        #expect(!draft.reverseGeocodesGPS)
        options.captionTemplateID = imported.id
        workspace.setIngestOptions(options, in: draft)
        #expect(!draft.reverseGeocodesGPS)
        draft.primary = FolderLease(fixture.destination)
        workspace.addIngestFolders([FolderLease(card)], to: draft)
        for scan in draft.ingestScans.values { await scan.value }
        #expect(draft.reverseGeocodesGPS)
        let captionCity = overridesCity ? "Assignment City" : "Fallback city"
        if overridesCity {
            draft.ingestLocationOverrides = IngestLocationOverrides(city: captionCity, stateOrProvince: "", country: "")
        }

        await (try #require(workspace.startIngest(draft))).value
        await workspace.transferTask?.value
        let job = try #require(workspace.currentJob, Comment(rawValue: draft.error ?? "Ingest job unavailable"))
        #expect(job.isComplete)
        let geocoded = try await workspace.metadata.read(fixture.destination.appending(path: "GPS.xmp"))
        let fallback = try await workspace.metadata.read(fixture.destination.appending(path: "NoGPS.xmp"))
        #expect(geocoded.metadata.caption == "\(captionCity), Massachusetts, United States of America")
        #expect(geocoded.metadata.iptc[.countryCode] == .text("US"))
        #expect(geocoded.metadata.iptc[.stateOrProvince] == .text("Massachusetts"))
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
            options.metadata = .job
            options.jobTemplate = CaptionTemplate(iptc: [.locationCreated: .set(manualPlace)])
            sourceBytes = nil
        } else {
            let snapshot = try await workspace.metadata.read(sourceSidecar)
            let patch = XMPPatch(iptc: [.locationCreated: .set(manualPlace)])
            _ = try await workspace.metadata.apply(patch, to: sourceSidecar, expected: snapshot.version)
            sourceBytes = try Data(contentsOf: sourceSidecar)
        }

        workspace.beginIngest()
        let draft = try #require(workspace.dialog)
        draft.primary = FolderLease(fixture.destination)
        draft.ingestOptions = options
        workspace.addIngestFolders([FolderLease(card)], to: draft)
        for scan in draft.ingestScans.values { await scan.value }
        #expect(draft.ingestSources.first?.gpsReports.values.first?.hasExistingLocation == !useTemplate)
        workspace.setIngestReverseGeocoding(true, in: draft)

        await (try #require(workspace.startIngest(draft))).value
        await workspace.transferTask?.value
        let job = try #require(workspace.currentJob, Comment(rawValue: draft.error ?? "Ingest job unavailable"))
        #expect(job.isComplete)
        let sidecar = fixture.destination.appending(path: "Location.xmp")
        let place = try await workspace.metadata.read(sidecar)
        #expect(place.metadata.iptc[.locationCreated] == manualPlace)
        if let sourceBytes {
            #expect(try Data(contentsOf: sourceSidecar) == sourceBytes)
            #expect(try Data(contentsOf: sidecar) == sourceBytes)
        } else {
            #expect(!FileManager.default.fileExists(atPath: sourceSidecar.path))
        }
    }

    @Test func fileAndLockFiltersKeepCompanionsAndCancelLeavesNoOutput() async throws {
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
        let draft = try #require(workspace.dialog)
        draft.primary = FolderLease(fixture.destination)
        draft.ingestOptions = IngestOptions(jobFolderPattern: "Delivery", fileFilter: .rawOnly, lockFilter: .locked)
        workspace.addIngestFolders([FolderLease(card)], to: draft)
        for task in draft.ingestScans.values { await task.value }

        let rawPlanning = try #require(workspace.previewTransfer(draft))
        await rawPlanning.value
        let rawPlan = try #require(draft.ingestPreview, Comment(rawValue: draft.error ?? "Raw preview unavailable"))
        #expect(Set(rawPlan.items.map(\.source.lastPathComponent)) == ["Locked.NEF", "Locked.xmp", "Locked.acr", "Locked.WAV"])

        draft.ingestOptions.fileFilter = .nonRAWOnly
        draft.ingestOptions.lockFilter = .unlocked
        draft.invalidatePlan()
        let rasterPlanning = try #require(workspace.previewTransfer(draft))
        await rasterPlanning.value
        let rasterPlan = try #require(draft.ingestPreview, Comment(rawValue: draft.error ?? "Raster preview unavailable"))
        #expect(Set(rasterPlan.items.map(\.source.lastPathComponent)) == ["Open.JPG", "Open.xmp", "Open.WAV"])

        workspace.dialog = nil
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
        #expect(tab.selection.count == 2)
        #expect(workspace.currentSelection.map(\.filename) == ["Retain.JPG"])

        workspace.beginIngest()
        let draft = try #require(workspace.dialog)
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
        #expect(tab.selection.count == 2)
        workspace.dialog = nil
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.destination.path).isEmpty)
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
        let draft = try #require(workspace.dialog)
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
        let next = try #require(workspace.dialog)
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
        let draft = try #require(workspace.dialog)
        draft.primary = FolderLease(fixture.destination)
        draft.ingestOptions.completion = .closed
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
        let draft = try #require(workspace.dialog)
        draft.primary = FolderLease(fixture.destination)
        workspace.addIngestFolders([FolderLease(card)], to: draft)
        for scan in draft.ingestScans.values { await scan.value }
        if reviewed {
            await (try #require(workspace.previewTransfer(draft))).value
            try #require(draft.ingestPreview != nil)
        }
        try FileManager.default.moveItem(at: card, to: fixture.root.appending(path: "Unmounted"))
        _ = try fixture.write("Frame.JPG", under: card, contents: "replacement")

        let attempted = reviewed ? workspace.commitTransfer(draft) : workspace.previewTransfer(draft)
        await (try #require(attempted)).value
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
            root = URL(filePath: "/private/tmp", directoryHint: .isDirectory)
                .appending(path: "frame-review-ingest-workflow-" + id, directoryHint: .isDirectory)
            destination = root.appending(path: "Destination", directoryHint: .isDirectory)
            review = root.appending(path: "Review", directoryHint: .isDirectory)
            support = root.appending(path: "Support", directoryHint: .isDirectory)
            preferences = "FrameReviewIngestWorkflowTests." + id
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
            let workspace = Workspace(
                supportDirectory: support, transferFault: transferFault, folderAccess: FolderAccess(defaults: defaults)
            )
            // These workflows use fixtures with known names and independently test legacy options.
            if workspace.saved.ingestOptions == nil { workspace.saved.ingestOptions = IngestOptions() }
            let tab = ReviewTab(lease: FolderLease(review))
            workspace.tabs = [tab]
            workspace.activeID = tab.id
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
