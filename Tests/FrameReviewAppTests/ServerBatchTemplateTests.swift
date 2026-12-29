import Foundation
import ImageIO
import FrameReviewCore
import Testing
@testable import FrameReviewApp

extension ServerSessionTests {
    @Test(arguments: [ReviewMode.grid, .preview, .compare])
    func remoteBatchTemplateFreezesSelectionAndQueuesBehindMarks(mode: ReviewMode) async throws {
        try await fixture(count: 3) { root, workspace, session, server in
            let tab = server.tab
            let photos = tab.visible
            tab.mode = mode
            tab.selection = [photos[2].id, photos[0].id]
            tab.focus = photos[1].id
            if mode == .compare { tab.reference = photos[0].id }
            let selection = try #require(BatchTemplateSelection(tab: tab, mode: mode))
            let selected = tab.selectedCaptures(in: mode)
            try #require(selected.map(\.id) == [photos[0].id, photos[2].id])
            server.policy = .jpeg
            await session.holdSaves(true)
            let mark = workspace.registerReviewMark(.rating(4), for: [photos[0]], in: tab, mode: mode)
            server.policy = .sidecar
            var template = CaptionTemplate()
            template.editTemplateText("{slug} {original} {sequence}", for: .caption)
            let job = try workspace.startBatchTemplate(template, slug: "Desk", sequenceStart: 8, matching: selection)
            tab.selection = [photos[1].id]
            server.policy = .jpeg
            await session.holdSaves(false)
            await mark?.value
            await job.waitForCompletion()
            try #require(job.result?.isSuccessful == true, "\(String(describing: job.result)) \(server.message ?? "")")
            #expect(job.result?.outcomes.map(\.id) == selected.map(\.id))
            #expect(job.verified == 2 && job.checked == 2)
            #expect(tab.selection == [photos[1].id])
            #expect(server.undo.count == 2)
            #expect(await session.templateFacts.isEmpty)
            #expect(await session.downloads.isEmpty)
            for (offset, photo) in selected.enumerated() {
                let row = try #require(server.rows[photo.id])
                let fields = try await session.value(row.id)
                #expect(fields.values.caption == "Desk \(photo.storageStem) 0000\(8 + offset)")
                if offset == 0 { #expect(fields.values.rating == 4) }
                #expect(FileManager.default.fileExists(atPath: root.appending(path: photo.filename + ".xmp").path))
            }
            #expect(!FileManager.default.fileExists(atPath: root.appending(path: photos[1].filename + ".xmp").path))
            server.history(.undo)
            try await eventually { !server.busy }
            for photo in selected {
                #expect(!FileManager.default.fileExists(atPath: root.appending(path: photo.filename + ".xmp").path))
            }
            server.history(.redo)
            try await eventually { !server.busy }
            try await eventually { server.fields[photos[0].id]?.values.caption == "Desk A0 00008" }
        }
    }

    @Test func remoteBatchTemplateEditorAppliesOnlyTheLightTableSelection() async throws {
        try await fixture(count: 3) { _, workspace, session, server in
            let tab = server.tab
            try await eventually { server.fields.count == 3 }
            await workspace.registerReviewMark(.tag(true), for: tab.captures, in: tab, mode: .grid)?.value
            tab.mode = .survey
            workspace.surveyHasFocus = true
            workspace.refreshSurvey(in: tab)
            let frames = tab.results(in: .survey)
            try #require(frames.count == 3)
            tab.selection = [frames[1].id, frames[2].id]
            tab.inspect(frames[0].id, in: .survey)
            let selection = try #require(BatchTemplateSelection(tab: tab, mode: .survey))
            let template = CaptionTemplate(caption: "From the Light Table")
            let editor = workspace.batchEditor
            editor.load(template, origin: .current, details: CaptionTemplate())
            let fields = BatchTemplateFields(layout: workspace.metadataLayout(for: .batch), template: template,
                                             lookupAllowed: workspace.preferences.automaticLocationLookupEnabled)
            let apply = editor.applyAction(fields, to: selection, in: workspace)
            try #require(apply.isEnabled, "\(apply.disabledReason ?? "")")
            apply.perform()
            let job = try #require(editor.execution)
            tab.selection = [frames[0].id]
            editor.load(.init(caption: "Newer draft"), origin: .detached("Newer"), details: CaptionTemplate())
            await editor.waitForAllRuns()
            #expect(job.result?.isSuccessful == true)
            #expect(editor.editing.draft.caption == "Newer draft")
            for photo in frames {
                let row = try #require(server.rows[photo.id])
                let value = try await session.value(row.id).values
                #expect(value.caption == (photo.id == frames[0].id ? nil : "From the Light Table"))
            }
        }
    }

    @Test func unreadableRemoteMetadataGoesToOneLogIssueAndBlocksOnlyAffectedSelections() async throws {
        try await fixture(count: 3) { root, workspace, session, server in
            for name in ["A0.arw", "A1.arw"] {
                try Data("broken header".utf8).write(to: root.appendingPathComponent(name))
            }
            server.open([])
            try await eventually { !server.loading && server.fields.count == 3 }
            let tab = server.tab
            tab.selection = Set(tab.visible.map(\.id))
            let editor = workspace.batchEditor
            let template = CaptionTemplate(caption: "For publication")
            editor.load(template, origin: .current, details: CaptionTemplate())
            let fields = BatchTemplateFields(layout: workspace.metadataLayout(for: .batch), template: template,
                                             lookupAllowed: workspace.preferences.automaticLocationLookupEnabled)
            let apply = editor.applyAction(fields, to: BatchTemplateSelection(tab: tab), in: workspace)
            #expect(!apply.isEnabled && apply.disabledReason == nil)
            #expect(server.message == nil)
            #expect(!workspace.reviewCommandAction(.toggleTag, surfaceMode: .grid).isEnabled)
            #expect(throws: BatchTemplateReviewError.self) { try workspace.startBatchTemplate(template) }
            #expect(await session.saveCount == 0)

            await workspace.jobLog.flush()
            let snapshot = await workspace.jobLog.snapshot(matching: .init(errorsOnly: true))
            let errors = snapshot.entries.filter { $0.step == "Read Metadata" }
            #expect(Set(errors.compactMap(\.affectedPath)) == ["/A0.arw", "/A1.arw"])
            #expect(errors.allSatisfy { $0.message.contains("Could not read embedded metadata") })
            let groups = JobLogSnapshot.groupIssues(errors)
            try #require(groups.count == 1)
            #expect(groups[0].occurrenceIDs.count == 2)
            workspace.reviewActivity.acknowledge(groups)
            server.open([])
            try await eventually { !server.loading && server.fields.count == 3 }
            await workspace.jobLog.flush()
            let again = await workspace.jobLog.snapshot(matching: .init(errorsOnly: true))
            #expect(again.entries.filter { $0.step == "Read Metadata" }.count == 2)

            let healthy = try #require(tab.visible.first { $0.filename == "A2.jpg" })
            tab.selection = [healthy.id]
            #expect(editor.applyAction(fields, to: BatchTemplateSelection(tab: tab), in: workspace).isEnabled)
            #expect(workspace.reviewCommandAction(.toggleTag, surfaceMode: .grid).isEnabled)
        }
    }

    @Test func remoteBatchTemplateChecksPermissionsDraftsAndLoadHistory() async throws {
        try await fixture(count: 2) { _, workspace, session, server in
            let tab = server.tab
            let first = tab.visible[0]
            tab.selection = [first.id]
            let commands = ReviewWindowCommandContext()
            commands.revealDetails = {}
            workspace.setWindowCommands(commands, for: .contactSheet)
            @MainActor func action() -> ReviewCommandAction { workspace.reviewCommandAction(.batchTemplate, surfaceMode: .grid) }
            server.writable = false
            #expect(!action().isEnabled)
            #expect(throws: BatchTemplateReviewError.self) { try workspace.startBatchTemplate(.init(caption: "Blocked")) }
            server.writable = true
            try #require(action().isEnabled)
            action().perform()
            #expect(workspace.batchEditor.window == .contactSheet)
            workspace.loadBatchTemplate(.init(caption: "One"), origin: .detached("One"))
            workspace.loadBatchTemplate(.init(caption: "Two"), origin: .detached("Two"))
            server.history(.undo)
            try await eventually { !server.busy }
            #expect(workspace.batchEditor.editing.draft.caption == "One")
            server.history(.redo)
            try await eventually { !server.busy }
            #expect(workspace.batchEditor.editing.draft.caption == "Two")
            try await eventually { server.fields[first.id] != nil }
            try await eventually { server.fields.count == tab.visible.count }
            server.changeCaption("Unfinished", keys: tab.visible.map(\.id))
            #expect(throws: BatchTemplateReviewError.self) { try workspace.startBatchTemplate(.init(caption: "Blocked")) }
            server.discardDraft()
            var numbered = CaptionTemplate()
            numbered.editTemplateText("{sequence}", for: .caption)
            #expect(throws: BatchTemplateReviewError.self) { try workspace.startBatchTemplate(numbered, sequenceStart: -1) }
            #expect(await session.saveCount == 0)
            await session.changeAppPatch()
            workspace.disconnectServer()
            let updated = try await attach(workspace, session)
            #expect(updated.canEdit)
            updated.tab.selection = Set(updated.tab.visible.map(\.id))
            #expect(action().isEnabled)
        }
    }

    @Test(arguments: [false, true])
    func remoteBatchTemplateStopsOrRecoversBetweenPhotos(lostReply: Bool) async throws {
        try await fixture(count: 3) { root, workspace, session, server in
            let photos = server.tab.visible
            server.tab.selection = Set(photos.map(\.id))
            if lostReply { await session.dropNextReply() } else { await session.holdTemplate(true) }
            let template = try CaptionTemplate(importing: .init(caption: .set(" by {fbas}"), captionPlacement: .append,
                                                                 templateVariableStyle: .photoMechanic))
            let execution = try workspace.startBatchTemplate(template)
            if !lostReply {
                try await eventually { FileManager.default.fileExists(atPath: root.appending(path: "A0.jpg.xmp").path) }
                let status = try #require(workspace.jobStatuses(includingBriefMetadataJobs: true).first { $0.id == execution.jobID })
                workspace.stopJob(status)
                await session.holdTemplate(false)
            }
            await execution.waitForCompletion()
            if lostReply {
                try #require(!server.connected && server.pending == execution.jobID)
                #expect(execution.result?.outcomes.allSatisfy { $0.status == .uncertain } == true)
                server.open([])
                try await eventually { !server.loading && server.connected }
            } else {
                #expect(execution.result?.stopped == true)
                #expect(execution.result?.outcomes.map(\.status) == [.saved, .unwritten, .unwritten])
            }
            #expect(server.undo.count == 1 && server.pending == nil)
            #expect(await session.templatePublications == 1)
            #expect(await session.saveCount == 1)
            #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).filter { $0.hasSuffix(".xmp") } == ["A0.jpg.xmp"])
            server.history(.undo)
            try await eventually { !server.busy }
            #expect(!FileManager.default.fileExists(atPath: root.appending(path: "A0.jpg.xmp").path))
        }
    }

    @Test(arguments: [true, false])
    func remoteBatchTemplateUsesTheCameraClockAndOptInMacLookup(allowed: Bool) async throws {
        try await fixture(count: 2) { folder, workspace, session, server in
            let context = try #require(CGContext(data: nil, width: 32, height: 24, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            let image = try #require(context.makeImage())
            for name in ["A0.jpg", "A1.jpg"] {
                let url = folder.appending(path: name)
                let dest = try #require(CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil))
                CGImageDestinationAddImage(dest, image, [
                    kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: "2024:03:29 13:37:01"],
                    kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 40.5, kCGImagePropertyGPSLatitudeRef: "N",
                                                  kCGImagePropertyGPSLongitude: 3.5, kCGImagePropertyGPSLongitudeRef: "W"]
                ] as CFDictionary)
                try #require(CGImageDestinationFinalize(dest))
            }
            try Data("""
                <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
                <rdf:Description rdf:about="" xmlns:photoshop="http://ns.adobe.com/photoshop/1.0/" photoshop:City="Saved"/>
                </rdf:RDF>
                """.utf8).write(to: folder.appending(path: "A1.jpg.xmp"))
            server.open([])
            try await eventually { server.connected && !server.loading }
            workspace.preferences.automaticLocationLookupEnabled = allowed
            let coordinate = try #require(GPSCoordinate(latitude: 40.5, longitude: -3.5))
            workspace.metadataLocationResolverOverride = MetadataLocationResolver(
                readGPSReport: { _, _, _ in
                    Issue.record("Remote captures must not be opened on the Mac.")
                    throw CancellationError()
                },
                offlinePlaces: { coordinates, _ in
                    #expect(allowed)
                    #expect(coordinates == [coordinate])
                    return [coordinate: OfflinePlace(country: "Spain", countryCode: "ES", region: "Madrid", city: "Madrid")]
                }, onlineCities: { _, _ in Issue.record("Offline place available."); return nil })
            let photos = server.tab.visible
            server.tab.selection = Set(photos.map(\.id))
            var template = CaptionTemplate()
            template.editTemplateText("{capturedate} {original}", for: .caption)
            template.editLocation(.city, .automatic(true))
            let job = try workspace.startBatchTemplate(template)
            await job.waitForCompletion()
            try #require(job.result?.isSuccessful == true, "\(String(describing: job.result)) \(server.message ?? "")")
            #expect((job.result?.locationWarning == nil) == allowed)
            let requests = await session.templateFacts
            try #require(requests.count == 1)
            #expect(requests[0].date && requests[0].place && requests[0].count == 2)
            #expect(requests[0].gps == allowed)
            for photo in photos {
                let row = try #require(server.rows[photo.id])
                let values = try await session.value(row.id).values
                #expect(values.caption == "2024-03-29 \(photo.storageStem)")
                if photo.filename == "A1.jpg" {
                    #expect(values.iptc[.city] == .text("Saved"))
                    #expect(values.iptc[.locationCreated] == nil)
                } else if allowed {
                    guard case .records(let records) = values.iptc[.locationCreated] else {
                        Issue.record("Missing resolved city.")
                        continue
                    }
                    #expect(records.first?.fields[.locationCity] == .text("Madrid"))
                } else { #expect(values.iptc[.locationCreated] == nil) }
            }
            #expect(await session.downloads.isEmpty)
        }
    }

    @Test func remoteBatchTemplateBatchesFactsAndChecksEveryDestinationBeforeWriting() async throws {
        try await fixture(count: 14) { root, workspace, session, server in
            let tab = server.tab
            tab.selection = Set(tab.visible.map(\.id))
            let last = try #require(tab.visible.last)
            try Data("invalid".utf8).write(to: root.appending(path: last.filename + ".xmp"))
            var template = CaptionTemplate()
            template.editTemplateText("{capturedate} {original}", for: .caption)
            let job = try workspace.startBatchTemplate(template)
            await job.waitForCompletion()
            #expect(job.result?.isSuccessful == false)
            #expect(job.result?.outcomes.allSatisfy { $0.status == .unwritten } == true)
            #expect(await session.templateFacts.map(\.count) == [12, 2])
            #expect(await session.saveCount == 0)
            #expect(server.connected && server.undo.isEmpty)
            #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).count == 15)
        }
    }

    @Test func batchSequenceChecksTheLastPhotoOnlyForNumberedTemplates() throws {
        var template = CaptionTemplate()
        template.editTemplateText("{sequence}", for: .caption)
        let numbered = MetadataTemplatePreparation(template)
        let sequence = try #require(try numbered.batchSequence(start: 0, count: 2))
        #expect(try sequence.number() == "00000")
        #expect(try sequence.number(at: 1) == "00001")
        #expect(throws: BatchTemplateReviewError.self) { try numbered.batchSequence(start: -1, count: 1) }
        #expect(throws: BatchTemplateReviewError.self) { try numbered.batchSequence(start: Int.max, count: 2) }
        #expect(try numbered.batchSequence(start: Int.max, count: 1)?.number() == String(Int.max))
        let plain = MetadataTemplatePreparation(CaptionTemplate(caption: "Desk"))
        #expect(try plain.batchSequence(start: -1, count: 2) == nil)
    }
}
