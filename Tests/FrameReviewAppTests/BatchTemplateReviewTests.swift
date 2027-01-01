import AppKit
import CoreGraphics
import Foundation
@testable import FrameReviewCore
import os
import ImageIO
import SwiftUI
import Testing
import UniformTypeIdentifiers
@testable import FrameReviewApp

@MainActor
struct BatchTemplateReviewTests {
    @Test func failedColorAfterBatchReturnsToThePhotosSavedColor() async throws {
        let gate = EmbeddingGate(failingCalls: [4])
        try await withMetadataFrames(count: 3, writer: XMPStore(), sidecars: XMPStore(beforePublish: gate.pause)) {
            workspace, tab, frames, _ in
            workspace.preferences.metadataWriteMode = .sidecar
            let other = frames[2]
            workspace.select(other.id, surfaceMode: .grid)
            workspace.reviewCommandAction(.colorBlue, surfaceMode: .grid).perform()
            await workspace.metadataSaves.drainWrites()
            try #require(workspace.reviewCommandAction(.colorBlue, surfaceMode: .grid).isChecked)

            tab.selection = [frames[0].id, frames[1].id]
            let patch = XMPPatch(iptc: [.photoMechanicColorClass: .set(.text("1"))])
            let batch = try workspace.startBatchTemplate(CaptionTemplate(importing: patch))
            workspace.select(other.id, surfaceMode: .grid)
            workspace.reviewCommandAction(.colorRed, surfaceMode: .grid).perform()
            #expect(workspace.reviewCommandAction(.colorRed, surfaceMode: .grid).isChecked)

            await workspace.metadataSaves.drainWrites()
            #expect(batch.result?.outcomes.map(\.status) == [.saved, .saved])
            #expect(workspace.marksStore.hasFailedWrite(for: other.id))
            #expect(try await workspace.metadata.read(other.sidecar).metadata.label == "Blue")
            #expect(workspace.reviewCommandAction(.colorBlue, surfaceMode: .grid).isChecked)
        }
    }

    @Test func retryAfterPartialBatchRepairsOnlyTheFailedPhoto() async throws {
        let gate = EmbeddingGate(failingCalls: [2])
        try await withMetadataFrames(count: 3, writer: XMPStore(beforePublish: gate.pause)) { workspace, tab, frames, _ in
            tab.selection = Set(frames.map(\.id))
            tab.focus = frames[0].id
            let session = try await readySelection(in: workspace)
            workspace.editSelectionMetadata(.metadata(.caption), value: .text("Batch caption"))
            workspace.saveSelectionMetadata()
            try await #require(session.saveTask).value
            try #require(session.execution?.result?.outcomes.map(\.status) == [.saved, .partial, .unwritten])
            let notice = workspace.reviewStatusMessage.post("Template unavailable", warning: true)
            let warning = try #require(workspace.reviewWarning(in: .contactSheet))
            workspace.reviewStatusMessage.dismiss(notice)
            #expect(warning.lines.first == "Template unavailable")
            #expect(warning.issues.map(\.status) == [.partial, .unwritten])
            #expect(warning.lines.filter { $0 == "2 of 3 photos need attention." }.count == 1)
            let partial = frames[1]
            let saved = try await workspace.metadata.read(partial.sidecar)
            workspace.discardSelectionMetadataEdits()
            await workspace.selectionMetadataLoadTask?.value
            workspace.select(partial.id, surfaceMode: .grid)
            await workspace.focusedMetadataTask?.value
            let photo = try #require(workspace.focusedCapture)
            try #require(photo.id == partial.id && workspace.retryableInspectorWrite(for: photo) != nil)
            workspace.saveMetadata(photo)
            await workspace.metadataSaves.drainWrites()
            #expect(try await workspace.metadata.readEmbedded(photo.raster!.url).caption == "Batch caption")
            #expect(try await workspace.metadata.read(partial.sidecar) == saved)
            #expect(gate.calls == 3)
            #expect(!FileManager.default.fileExists(atPath: frames[2].sidecar.path))
            #expect(workspace.marksStore.unresolvedFiles.isEmpty)
        }
    }

    @Test func failedBatchPasteDoesNotRememberAClearAfterOneVerifiedPhoto() async throws {
        let gate = EmbeddingGate(failingCalls: [2])
        try await withMetadataFrames(count: 3, writer: XMPStore(), sidecars: XMPStore(beforePublish: gate.pause)) {
            workspace, tab, frames, _ in
            workspace.preferences.metadataWriteMode = .sidecar
            tab.selection = Set(frames.prefix(2).map(\.id))
            tab.focus = frames[0].id
            let session = try await readySelection(in: workspace)
            let clipboard = EditorialClipboard(sourceName: "Source.jpg",
                                              snapshot: .init(values: XMPMetadata(caption: "Batch caption"), creators: []))
            let caption = InspectorField.metadata(.caption)
            workspace.rememberMetadataPasteFields([caption])
            try #require(workspace.stageSelectionMetadataPaste(clipboard))
            session.draft.setChecked(true, for: .metadata(.copyright))
            workspace.saveSelectionMetadata()
            try await #require(session.saveTask).value
            try #require(session.execution?.result?.outcomes.map(\.status) == [.saved, .failed])
            workspace.discardSelectionMetadataEdits()
            await workspace.selectionMetadataLoadTask?.value
            try #require(workspace.stageSelectionMetadataPaste(clipboard))
            #expect(workspace.preferences.metadataPasteFields == [caption])
            #expect(session.draft.checked == [caption])
            #expect(session.draft.patch.copyright == .unchanged)
            #expect(try await workspace.metadata.read(frames[0].sidecar).metadata.caption == "Batch caption")
            #expect(!FileManager.default.fileExists(atPath: frames[1].sidecar.path))
        }
    }

    @Test(arguments: ["offlineLookup", "onlineLookup", "queued"])
    func stoppingBatchTemplateDuringLookupOrWhileQueuedStopsImmediately(_ mode: String) async throws {
        let gate = EmbeddingGate(pauses: mode == "queued" ? 1 : 0)
        try await withMetadataFrames(count: 2, paired: false, writer: XMPStore(),
                                     sidecars: XMPStore(beforePublish: gate.pause)) { workspace, tab, frames, _ in
            defer { gate.resumeAll() }
            workspace.preferences.metadataWriteMode = .sidecar
            workspace.preferences.automaticLocationLookupEnabled = true
            tab.selection = Set(frames.map(\.id))
            tab.focus = frames[0].id

            if mode == "queued" {
                let first = try workspace.startBatchTemplate(CaptionTemplate(caption: "First batch"))
                try await gate.wait(for: 1)
                let second = try workspace.startBatchTemplate(CaptionTemplate(headline: "Queued batch"))
                let queuedStatus = try #require(workspace.jobStatuses(includingBriefMetadataJobs: true).first { $0.id == second.jobID })
                #expect(queuedStatus.isQueued)
                #expect(queuedStatus.canStop)
                workspace.stopJob(queuedStatus)
                #expect(second.stopRequested)
                #expect(second.jobStatus.phase == .stopping)
                #expect(!second.jobStatus.canStop)
                // Second batch settles immediately as stopped while first is STILL paused at gate 1!
                await second.waitForCompletion()
                #expect(second.result?.stopped == true)
                #expect(second.result?.outcomes.allSatisfy { $0.status == .unwritten } == true)
                #expect(workspace.reviewActivity.outcomes.first(where: { $0.id == second.jobID })?.phase == .stopped)
                // First batch is still running: live reservations must remain intact for every photo!
                for frame in frames {
                    #expect(workspace.metadataSaves.write(for: frame.id) != nil)
                    #expect(workspace.metadataSaves.hasAdmission(for: frame.id))
                    #expect(workspace.marksStore.isWriting(frame.id))
                }
                gate.resume()
                await first.waitForCompletion()
                #expect(first.result?.isSuccessful == true)
                for frame in frames {
                    #expect(workspace.metadataSaves.write(for: frame.id) == nil)
                    #expect(!workspace.metadataSaves.hasAdmission(for: frame.id))
                    #expect(!workspace.marksStore.isWriting(frame.id))
                }
                #expect(try await workspace.metadata.read(frames[0].sidecar).metadata.caption == "First batch")
                #expect(try await workspace.metadata.read(frames[0].sidecar).metadata.headline == nil)
                return
            }

            let lookupEntered = OSAllocatedUnfairLock(initialState: false)
            let coordinate = try #require(GPSCoordinate(latitude: 42.3601, longitude: -71.0589))
            workspace.metadataLocationResolverOverride = MetadataLocationResolver(
                readGPSReport: { _, _, _ in
                    CaptureGPSReport(availability: .embedded, coordinate: coordinate,
                                     hasExistingLocation: false, hasExistingCity: false,
                                     existingLocationCreated: nil, existingLegacyLocation: [:],
                                     hasConflictingLocations: false, canReadExistingLocation: true)
                },
                offlinePlaces: { _, stop in
                    if mode == "offlineLookup" {
                        lookupEntered.withLock { $0 = true }
                        while !stop() && !Task.isCancelled {
                            try await Task.sleep(for: .milliseconds(5))
                        }
                        throw CancellationError()
                    }
                    return [coordinate: OfflinePlace(country: "United States", countryCode: "US", region: "Massachusetts", city: nil)]
                },
                onlineCities: { _, stop in
                    lookupEntered.withLock { $0 = true }
                    while !stop() && !Task.isCancelled {
                        try await Task.sleep(for: .milliseconds(5))
                    }
                    throw CancellationError()
                }
            )
            var template = CaptionTemplate(caption: "With GPS")
            template.editLocation(.city, .automatic(true))
            let execution = try workspace.startBatchTemplate(template)
            let deadline = ContinuousClock.now + .seconds(5)
            while !lookupEntered.withLock({ $0 }), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            try #require(lookupEntered.withLock { $0 })
            let status = try #require(workspace.jobStatuses(includingBriefMetadataJobs: true).first { $0.id == execution.jobID })
            #expect(status.canStop)
            workspace.stopJob(status)
            #expect(execution.jobStatus.phase == .stopping)
            #expect(!execution.jobStatus.canStop)
            await execution.waitForCompletion()
            #expect(execution.result?.stopped == true)
            #expect(execution.result?.outcomes.allSatisfy { $0.status == .unwritten } == true)
            #expect(workspace.reviewActivity.outcomes.first(where: { $0.id == execution.jobID })?.phase == .stopped)
            for frame in frames {
                #expect(!FileManager.default.fileExists(atPath: frame.sidecar.path))
            }
        }
    }

    @Test func auditCopyRespectsCheckedBatchCaptionOnCurrentPhoto() async throws {
        try await withFrames { workspace, tab, frames in
            let source = frames[0]
            let target = frames[2]
            tab.focus = source.id
            tab.selection = [source.id, frames[1].id]
            workspace.preferences.showInspector = true
            let session = try await readySelection(in: workspace)
            let before = try folderBytes(tab)
            let caption = InspectorField.metadata(.caption)
            let headline = InspectorField.metadata(.headline)
            workspace.editSelectionMetadata(caption, value: .text("Checked correction"))
            workspace.editSelectionMetadata(headline, value: .text("Unchecked proposal"))
            session.draft.setChecked(false, for: headline)
            try #require(session.canSave && session.draft.checked == [caption])
            try await #require(workspace.copyEditorialMetadata(from: target)).value
            #expect(workspace.editorialClipboard?.snapshot.values.caption == self.caption(for: target.primary.url))
            let copy = workspace.reviewCommandAction(.copyMetadata, surfaceMode: .grid)
            try #require(copy.isEnabled)
            copy.perform()
            await workspace.editorialCopyTask?.value
            let clipboard = try #require(workspace.editorialClipboard)
            try #require(clipboard.sourceName == source.filename)
            #expect(clipboard.snapshot.values.caption == "Checked correction")
            #expect(clipboard.snapshot.values.headline == nil)
            #expect(try folderBytes(tab) == before)
            workspace.discardSelectionMetadataEdits()
            tab.choose(target.id, extending: false, toggling: false)
            workspace.loadFocusedMetadata()
            await workspace.focusedMetadataTask?.value
            workspace.pasteEditorialMetadata(surface: .grid)
            let draft = try #require(workspace.editorialPastes[target.id]?.draft)
            draft.setChecked(true, for: caption)
            let apply = workspace.metadataSaveAction(in: .grid)
            try #require(apply.isEnabled)
            apply.perform()
            await workspace.metadataSaves.drainWrites()
            let saved = try await workspace.metadata.read(target.sidecar).metadata
            #expect(saved.caption == "Checked correction")
            #expect(try Data(contentsOf: source.sidecar) == before[source.sidecar.lastPathComponent])
        }
    }

    @Test func batchLayoutStaysFixedAndRequiresReviewOfHiddenOperations() {
        var template = CaptionTemplate(caption: "Assignment", headline: "Dormant", keywordText: "desk")
        template.setApplied(false, for: .common(.headline))
        template.clearIngestField(.iptc(.rightsUsageTerms))
        template.editTemplateIPTC(.text("Canada"), for: .country)
        template.editLocation(.city, .automatic(true))
        let layout = MetadataTemplateLayout(assignment: [.common(.caption)], savedDefaults: [])
        let fields = BatchTemplateFields(layout: layout, template: template, lookupAllowed: true)

        #expect(fields.layout.fields(in: .assignment) == [.common(.caption)])
        #expect(fields.checked == [.common(.caption), .common(.keywords), .iptc(.rightsUsageTerms), .iptc(.city), .iptc(.country)])
        #expect(fields.applied == [.common(.caption), .common(.keywords), .iptc(.rightsUsageTerms), .iptc(.city),
                                   .iptc(.country), .iptc(.countryCode), .iptc(.locationCreated), .iptc(.locationAttribution)])
        #expect(fields.derived == [.iptc(.countryCode), .iptc(.locationCreated), .iptc(.locationAttribution)])
        #expect(fields.layout == layout)
        let hidden = HiddenMetadataChanges(layout: layout, patch: fields.preparation.patch, gps: fields.preparation.requestedGPSFields)
        #expect(Set(hidden.items.map(\.id)) == fields.checked.subtracting([.common(.caption)]))
        #expect(hidden.requiresReview(nil))
        #expect(!hidden.requiresReview(hidden))

        let lookupOff = BatchTemplateFields(layout: layout, template: template, lookupAllowed: false)
        #expect(lookupOff.layout == layout)
        #expect(!lookupOff.applied.contains(.iptc(.city)) && !lookupOff.applied.contains(.iptc(.locationAttribution)))
        #expect(!lookupOff.checked.contains(.iptc(.city)))
    }

    @Test func incompleteSelectionKeywordsBlockEverySaveEntryPoint() async throws {
        try await withFrames { workspace, tab, frames in
            tab.selection = Set(frames.prefix(2).map(\.id))
            let session = try await readySelection(in: workspace)
            let folderBefore = try folderBytes(tab)
            workspace.editSelectionKeywords("first keyword", in: session.scope)
            #expect(session.canSave)
            workspace.editSelectionKeywords("\"unfinished", in: session.scope)
            #expect(session.draft.keywordInput == "\"unfinished")
            #expect(session.hasInvalidKeywords && !session.canSave && !session.canStagePaste)
            workspace.saveSelectionMetadata(in: session.scope)
            #expect(session.saveTask == nil)
            #expect(try folderBytes(tab) == folderBefore)
            session.draft.setChecked(false, for: .metadata(.keywords))
            #expect(!session.hasInvalidKeywords && !session.canSave)
            session.draft.setAll(true)
            #expect(session.hasInvalidKeywords && !session.canSave)
            workspace.resetSelectionMetadataField(.metadata(.keywords), in: session.scope)
            #expect(session.draft.keywordInput == nil && !session.isDirty)
        }
    }

    @Test(arguments: [false, true], [false, true])
    func inspectionWaitsForAChoiceOnBatchEditsAndPastes(pasting: Bool, invalid: Bool) async throws {
        try await withFrames { workspace, tab, frames in
            workspace.preferences.showInspector = true
            let selection = Set(frames.prefix(2).map(\.id))
            tab.selection = selection
            tab.focus = frames[2].id
            let session = try await readySelection(in: workspace)
            let original = try folderBytes(tab)
            if pasting {
                let snapshot = try await workspace.metadata.readEditorialMetadataSnapshot(for: frames[3])
                try #require(workspace.stageSelectionMetadataPaste(.init(sourceName: frames[3].filename, snapshot: snapshot)))
            }
            workspace.editSelectionMetadata(.metadata(.caption), value: .text("Pending"))
            if invalid { workspace.editSelectionKeywords("\"unfinished", in: session.scope) }
            try #require(session.isDirty && session.canSave == !invalid)
            let checked = session.draft.checked
            for key in ["\r", "\u{3}"] {
                let event = ReviewKeyEvent(chord: .init(key: key))
                #expect(workspace.routeReviewKey(event, surface: .grid, mode: .grid))
                let request = try #require(workspace.selectionMetadataState.departure)
                #expect(request.applyTitle == "Apply to 2 Photos")
                #expect(workspace.departureApplyAction(request).isEnabled == !invalid)
                #expect(tab.mode == .grid && tab.focused == frames[2] && tab.selection == selection)
                #expect(session.saveTask == nil && session.isDirty)
                #expect(try folderBytes(tab) == original)
                if invalid {
                    workspace.resolveSelectionMetadataDeparture(request, decision: .save)
                    #expect(workspace.selectionMetadataState.departure?.id == request.id)
                    #expect(session.saveTask == nil)
                }
                workspace.resolveSelectionMetadataDeparture(request, decision: .cancel)
                #expect(tab.mode == .grid && session.draft.checked == checked)
                #expect(session.draft.isPaste == pasting && session.hasInvalidKeywords == invalid)
                #expect(session.value(for: .metadata(.caption)) == .shared(.text("Pending")))
            }
            workspace.openPreview()
            let request = try #require(workspace.selectionMetadataState.departure)
            workspace.resolveSelectionMetadataDeparture(request, decision: invalid ? .discard : .save)
            if invalid {
                #expect(try folderBytes(tab) == original)
            } else {
                try await #require(session.saveTask).value
                await waitForDeparture(in: workspace)
                for frame in frames.prefix(2) {
                    #expect(try await workspace.metadata.read(frame.sidecar).metadata.caption == "Pending")
                }
                #expect(try Data(contentsOf: frames[2].sidecar) == original[frames[2].sidecar.lastPathComponent])
            }
            #expect(!session.isDirty && tab.mode == .preview && tab.previewFocused == frames[2])
            #expect(tab.selection == selection)
        }
    }

    @Test func filmstripAndClosingPreviewResolveTheCurrentEditBeforeLeaving() async throws {
        try await withFrames { workspace, tab, frames in
            tab.mode = .preview
            tab.selection = Set(frames.prefix(2).map(\.id))
            tab.focus = frames[0].id
            let session = try await readySelection(in: workspace)
            let original = try folderBytes(tab)
            workspace.editSelectionMetadata(.metadata(.headline), value: .text("Stay here"))
            let destination = FrozenMenuTarget(workspace: workspace, tab: tab, capture: frames[2])
            destination.choosePreviewFrame()
            let cancel = try #require(workspace.selectionMetadataState.departure)
            workspace.resolveSelectionMetadataDeparture(cancel, decision: .cancel)
            #expect(tab.previewFocused == frames[0] && session.isDirty)
            destination.choosePreviewFrame()
            let discard = try #require(workspace.selectionMetadataState.departure)
            workspace.resolveSelectionMetadataDeparture(discard, decision: .discard)
            #expect(tab.previewFocused == frames[2] && !session.isDirty)
            #expect(try folderBytes(tab) == original)

            workspace.editSelectionMetadata(.metadata(.headline), value: .text("Keep this"))
            workspace.closePreview()
            let apply = try #require(workspace.selectionMetadataState.departure)
            #expect(apply.window == .preview && tab.mode == .preview)
            workspace.resolveSelectionMetadataDeparture(apply, decision: .save)
            try await #require(session.saveTask).value
            await waitForDeparture(in: workspace)
            #expect(tab.mode == .grid && tab.focus == frames[2].id)
            for photo in frames.prefix(2) {
                #expect(try await workspace.metadata.read(photo.sidecar).metadata.headline == "Keep this")
            }
            #expect(try Data(contentsOf: frames[2].sidecar) == original[frames[2].sidecar.lastPathComponent])
        }
    }

    @Test func switchingReviewWindowsPresentsTheDecisionWhereTheEditStarted() async throws {
        try await withFrames { workspace, tab, frames in
            _ = NSApplication.shared
            let sheet = NSWindow(contentRect: NSRect(x: -2200, y: -1800, width: 620, height: 420),
                                 styleMask: [.titled], backing: .buffered, defer: false)
            let preview = NSWindow(contentRect: sheet.frame, styleMask: [.titled], backing: .buffered, defer: false)
            sheet.isReleasedWhenClosed = false
            preview.isReleasedWhenClosed = false
            workspace.windowRouter.register(sheet, as: .contactSheet)
            workspace.windowRouter.register(preview, as: .preview)
            defer {
                workspace.windowRouter.register(nil, as: .contactSheet)
                workspace.windowRouter.register(nil, as: .preview)
                sheet.close()
                preview.close()
            }
            preview.orderFront(nil)
            sheet.makeKeyAndOrderFront(nil)
            workspace.reviewWindowDidBecomeKey(sheet)
            tab.selection = Set(frames.prefix(2).map(\.id))
            let session = try await readySelection(in: workspace)
            workspace.editSelectionMetadata(.metadata(.caption), value: .text("Still here"))
            let deferred = workspace.deferReviewWindowClose(.preview) { Issue.record("Unexpected departure") }
            #expect(!deferred)
            #expect(workspace.selectionMetadataState.departure == nil && session.isDirty)
            workspace.refreshSelectionMetadata(in: .preview)
            workspace.reviewWindowDidBecomeKey(preview)
            let decision = try #require(workspace.selectionMetadataState.departure)
            #expect(decision.window == .contactSheet)
            #expect(workspace.departureApplyAction(decision).isEnabled)
            workspace.resolveSelectionMetadataDeparture(decision, decision: .cancel)
            #expect(session.isDirty && !workspace.surveyHasFocus)
            workspace.reviewWindowDidBecomeKey(preview)
            let retry = try #require(workspace.selectionMetadataState.departure)
            workspace.resolveSelectionMetadataDeparture(retry, decision: .discard)
            #expect(!session.isDirty && workspace.selectionMetadataState.departure == nil)
        }
    }

    @Test func returnConfirmsOnlyTheVisibleApplyDecision() async throws {
        try await withFrames { workspace, tab, frames in
            let content = Color.clear.frame(width: 600, height: 400)
                .modifier(MetadataDeparturePrompt(workspace: workspace, role: .contactSheet))
            let window = NSWindow(contentViewController: NSHostingController(rootView: content))
            window.isReleasedWhenClosed = false
            window.setFrameOrigin(NSPoint(x: -2000, y: -2000))
            workspace.windowRouter.register(window, as: .contactSheet)
            window.makeKeyAndOrderFront(nil)
            workspace.presentReviewWindow = { [weak window] _ in
                #expect(window?.attachedSheet == nil)
            }
            defer {
                if let sheet = window.attachedSheet { window.endSheet(sheet) }
                workspace.windowRouter.register(nil, as: .contactSheet)
                window.close()
            }
            tab.selection = Set(frames.prefix(2).map(\.id))
            tab.focus = frames[2].id
            let session = try await readySelection(in: workspace)
            workspace.editSelectionMetadata(.metadata(.caption), value: .text("Confirm once"))
            let before = try folderBytes(tab)
            @MainActor func requestInspectionAndRespond(with key: String, code: UInt16) async throws {
                #expect(workspace.routeReviewKey(.init(chord: .init(key: "return")), surface: .grid, mode: .grid))
                for _ in 0..<120 where window.attachedSheet?.isVisible != true {
                    try await Task.sleep(for: .milliseconds(10))
                }
                let sheet = try #require(window.attachedSheet)
                #expect(try folderBytes(tab) == before)
                #expect(tab.mode == .grid && session.isDirty)
                @MainActor func press(_ character: String, _ keyCode: UInt16) throws {
                    let event = try #require(NSEvent.keyEvent(
                        with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                        windowNumber: sheet.windowNumber, context: nil, characters: character,
                        charactersIgnoringModifiers: character, isARepeat: false, keyCode: keyCode))
                    NSApplication.shared.sendEvent(event)
                }
                if !session.hasInvalidKeywords {
                    try press("\u{1B}", 53)
                    await Task.yield()
                    #expect(workspace.hasReviewModal && session.isDirty && tab.mode == .grid)
                }
                try press(key, code)
                for _ in 0..<200 where workspace.selectionMetadataState.departure != nil || window.attachedSheet != nil {
                    try await Task.sleep(for: .milliseconds(10))
                }
                #expect(window.attachedSheet == nil)
                try #require(!workspace.hasReviewModal)
            }
            workspace.editSelectionKeywords("\"unfinished", in: session.scope)
            try await requestInspectionAndRespond(with: "\u{1B}", code: 53)
            #expect(session.hasInvalidKeywords && tab.mode == .grid && tab.focus == frames[2].id)
            #expect(try folderBytes(tab) == before)
            workspace.resetSelectionMetadataField(.metadata(.keywords), in: session.scope)
            try await requestInspectionAndRespond(with: "\r", code: 36)
            #expect(!session.isDirty && tab.mode == .preview)
            #expect(tab.previewFocused?.id == frames[2].id)
            await session.saveTask?.value
            for photo in frames.prefix(2) {
                #expect(try await workspace.metadata.read(photo.sidecar).metadata.caption == "Confirm once")
            }
            #expect(try Data(contentsOf: frames[2].sidecar) == before[frames[2].sidecar.lastPathComponent])
        }
    }

    @Test func selectionChecksFollowEditsWithoutChangingTheNextPaste() async throws {
        try await withFrames { workspace, tab, frames in
            let selected = Array(frames.prefix(2))
            let caption = InspectorField.metadata(.caption)
            let headline = InspectorField.metadata(.headline)
            let city = InspectorField.iptc(.city)
            tab.selection = Set(selected.map(\.id))
            workspace.preferences.showInspector = true
            workspace.preferences.metadataPasteFields = [caption]
            let session = try await readySelection(in: workspace)
            let draft = session.draft
            let original = try folderBytes(tab)
            #expect(!draft.isPaste && draft.checked.isEmpty && !draft.canDiscard)
            #expect(session.value(for: caption) == .mixed)
            draft.setAll(true)
            draft.setChecked(true, for: caption)
            #expect(draft.checked.isEmpty && !session.canSave)

            workspace.editSelectionMetadata(caption, value: .text("Proposed caption"))
            workspace.editSelectionMetadata(headline, value: .text("For the desk"))
            workspace.editSelectionMetadata(city, value: .text("Boston"))
            #expect(draft.checked == [caption, headline, city])
            draft.setAll(false)
            #expect(draft.canDiscard && !session.canSave && session.isDirty)
            #expect(session.value(for: caption) == .shared(.text("Proposed caption")))
            workspace.saveSelectionMetadata()
            #expect(session.saveTask == nil)
            workspace.editSelectionMetadata(headline, value: .text("Revised headline"))
            #expect(draft.checked == [headline])
            draft.setAll(true)
            #expect(draft.checked == [caption, headline, city])
            draft.setChecked(false, for: caption)
            workspace.resetSelectionMetadataField(city)
            #expect(draft.checked == [headline] && session.canSave)
            #expect(try folderBytes(tab) == original)
            #expect(workspace.routeReviewKey(.init(chord: .init(key: "s", modifiers: .command)), surface: .grid, mode: .grid))
            try await #require(session.saveTask).value
            await workspace.selectionMetadataLoadTask?.value
            #expect(!session.isDirty && session.draft.checked.isEmpty)
            #expect(session.value(for: caption) == .mixed)
            for capture in selected {
                let saved = try await workspace.metadata.read(capture.sidecar).metadata
                #expect(saved.caption == self.caption(for: capture.primary.url))
                #expect(saved.headline == "Revised headline" && saved.iptc[.city] == nil)
            }
            let snapshot = try await workspace.metadata.readEditorialMetadataSnapshot(for: frames[2])
            #expect(workspace.stageSelectionMetadataPaste(.init(sourceName: frames[2].filename, snapshot: snapshot)))
            #expect(session.draft.checked == [caption])
            workspace.editSelectionMetadata(city, value: .text("Cambridge"))
            #expect(session.draft.checked == [caption, city])
            workspace.discardSelectionMetadataEdits()
            #expect(workspace.preferences.metadataPasteFields == [caption])
            #expect(session.value(for: caption) == .mixed && !session.canSave)
        }
    }

    @Test func selectionInspectorEditsOnlyExplicitFieldsOnVisibleFrames() async throws {
        try await withFrames { workspace, tab, frames in
            let selected = Array(frames.prefix(2))
            tab.selection = Set(selected.map(\.id) + ["outside-view"])
            tab.focus = nil
            let before = try folderBytes(tab)
            #expect(workspace.selectionMetadataScope != nil)
            let session = try await readySelection(in: workspace)
            let caption: InspectorField = .metadata(.caption)
            let headline: InspectorField = .metadata(.headline)
            #expect(session.scope.count == 2)
            #expect(session.value(for: caption) == .mixed)
            #expect(session.value(for: headline) == .empty)

            workspace.editSelectionMetadata(caption, value: .text(""), in: session.scope)
            #expect(!session.canSave && session.value(for: caption) == .mixed)
            workspace.editSelectionMetadata(headline, value: .text("Shared headline"), in: session.scope)
            workspace.saveSelectionMetadata(in: session.scope)
            try await #require(session.saveTask).value
            #expect(session.message == nil && !session.isDirty)
            for frame in selected {
                let readback = try await workspace.metadata.read(frame.sidecar)
                #expect(readback.metadata.caption == self.caption(for: frame.primary.url))
                #expect(readback.metadata.headline == "Shared headline")
                #expect(try Data(contentsOf: frame.primary.url) == before[frame.filename])
            }
            for frame in frames.dropFirst(2) {
                #expect(try Data(contentsOf: frame.sidecar) == before[frame.sidecar.lastPathComponent])
            }

            _ = try await readySelection(in: workspace)
            #expect(session.value(for: headline) == .shared(.text("Shared headline")))
            workspace.editSelectionMetadata(headline, value: .text("Shared headline"), in: session.scope)
            #expect(!session.isDirty)
            workspace.editSelectionMetadata(caption, value: nil, in: session.scope)
            #expect(session.draft.edits[caption] == .clear)
            workspace.saveSelectionMetadata(in: session.scope)
            try await #require(session.saveTask).value
            #expect(session.message == nil && !session.isDirty)
            for frame in selected {
                let readback = try await workspace.metadata.read(frame.sidecar)
                #expect(readback.metadata.caption == "")
                #expect(readback.metadata.headline == "Shared headline")
            }
        }
    }

    @Test func previewRatingWaitsForBatchApplyBeforeAdvancingAndKeepsTheVisibleSelection() async throws {
        try await withFrames { workspace, tab, frames in
            let selected = Array(frames.prefix(2))
            tab.selection = Set(selected.map(\.id) + ["outside-view"])
            tab.focus = selected[1].id
            tab.mode = .preview
            workspace.preferences.autoAdvance = true
            let unrelated = try Data(contentsOf: frames[2].sidecar)
            let session = try await readySelection(in: workspace)
            workspace.editSelectionMetadata(.metadata(.headline), value: .text("Shared headline"), in: session.scope)

            #expect(workspace.rate(4, surfaceMode: .preview) == nil)
            let apply = try #require(workspace.selectionMetadataState.departure)
            #expect(tab.focus == selected[1].id && session.isDirty)
            workspace.resolveSelectionMetadataDeparture(apply, decision: .save)
            try await #require(session.saveTask).value
            await waitForDeparture(in: workspace)
            await workspace.metadataSaves.drainWrites()
            #expect(tab.focus == frames[2].id)
            try await #require(workspace.setLabel(.blue, surfaceMode: .grid)).value
            #expect(!session.isDirty && session.message == nil)
            #expect(tab.focus == frames[2].id)
            #expect(workspace.currentSelection.map(\.id) == selected.map(\.id))
            for capture in selected {
                let saved = try await workspace.metadata.read(capture.sidecar)
                #expect(saved.metadata.rating == (capture == selected[1] ? 4 : nil))
                #expect(saved.metadata.label == LocalLabel.blue.title)
                #expect(saved.metadata.headline == "Shared headline")
                #expect(saved.metadata.caption == self.caption(for: capture.primary.url))
            }
            #expect(try Data(contentsOf: frames[2].sidecar) == unrelated)
        }
    }

    @Test func filteringPreviewMarkProtectsTheBatchDraftAndCannotFollowALaterFocus() async throws {
        try await withFrames { workspace, tab, frames in
            tab.mode = .preview
            for frame in frames { workspace.marksStore.setRating(0, for: frame.id) }
            tab.enabledRatings = [0]
            tab.selection = [frames[0].id, frames[1].id]
            tab.focus = frames[0].id
            let session = try await readySelection(in: workspace)
            workspace.editSelectionMetadata(.metadata(.headline), value: .text("In progress"), in: session.scope)
            let before = try folderBytes(tab)

            #expect(workspace.rate(4, surfaceMode: .preview) == nil)
            let cancelled = try #require(workspace.selectionMetadataState.departure)
            workspace.resolveSelectionMetadataDeparture(cancelled, decision: .cancel)
            #expect(session.isDirty)
            #expect(try folderBytes(tab) == before)

            #expect(workspace.rate(4, surfaceMode: .preview) == nil)
            let deferred = try #require(workspace.selectionMetadataState.departure)
            tab.focus = frames[1].id
            workspace.resolveSelectionMetadataDeparture(deferred, decision: .discard)
            await workspace.metadataSaves.drainWrites()
            let target = frames[0].sidecar
            #expect(try await workspace.metadata.read(target).metadata.rating == 4)
            #expect(tab.focus == frames[1].id)
            let after = try folderBytes(tab)
            #expect(after.filter { $0.key != target.lastPathComponent } == before.filter { $0.key != target.lastPathComponent })
        }
    }

    @Test func handoffWaitsForAnAppliedSelectionButLeavesUnapprovedEditsInTheInspector() async throws {
        try await withFrames { workspace, tab, frames in
            let selected = Array(frames.prefix(2))
            tab.selection = Set(selected.map(\.id))
            let session = try await readySelection(in: workspace)
            let before = try folderBytes(tab)
            workspace.editSelectionMetadata(.metadata(.headline), value: .text("Reviewed headline"), in: session.scope)

            @MainActor func handoff() async throws {
                let inputs = PhotoFileSelection(selected, lease: tab.lease)
                workspace.acceptFileCommand(inputs)
                defer { workspace.finishFileCommand(inputs) }
                try await workspace.awaitEarlierMetadata(for: inputs)
            }
            await #expect(throws: HandoffAdmissionError.self) { try await handoff() }
            for frame in selected {
                #expect(workspace.selectionHandoffBlock(for: frame)?.contains("Apply or discard") == true)
            }
            #expect(workspace.selectionHandoffBlock(for: frames[2]) == nil)
            #expect(try folderBytes(tab) == before)

            workspace.saveSelectionMetadata(in: session.scope)
            #expect(workspace.selectionMetadataWriteInProgress(for: selected[0]))
            #expect(!workspace.selectionMetadataWriteInProgress(for: frames[2]))
            try await handoff()

            #expect(!session.isDirty)
            for frame in selected {
                #expect(workspace.selectionHandoffBlock(for: frame) == nil)
                #expect(try await workspace.metadata.read(frame.sidecar).metadata.headline == "Reviewed headline")
            }
        }
    }

    @Test(arguments: ["save", "discard", "cancel"])
    func leavingADirtyBatchResolvesBeforeChangingSelection(_ decision: String) async throws {
        try await withFrames { workspace, tab, frames in
            tab.selection = [frames[0].id, frames[1].id]
            let original = try await readySelection(in: workspace)
            let caption: InspectorField = .metadata(.caption)
            workspace.editSelectionMetadata(caption, value: .text("Draft for the first pair"), in: original.scope)
            let before = try folderBytes(tab)
            var performed = false

            workspace.select(frames[2].id) { performed = true }
            let departure = try #require(workspace.selectionMetadataState.departure)
            guard case .selection(let session) = departure.edit else { Issue.record("Expected a batch edit"); return }
            #expect(session === original)
            #expect(workspace.departureApplyAction(departure).isEnabled)
            #expect(tab.selection == original.scope.captureIDs)
            #expect(!performed)

            switch decision {
            case "save":
                workspace.resolveSelectionMetadataDeparture(departure, decision: .save)
                let save = try #require(original.saveTask)
                await save.value
                await waitForDeparture(in: workspace)
                for frame in frames.prefix(2) {
                    #expect(try await workspace.metadata.read(frame.sidecar).metadata.caption == "Draft for the first pair")
                }
                #expect(try await workspace.metadata.read(frames[2].sidecar).metadata.caption == self.caption(for: frames[2].primary.url))
            case "discard":
                workspace.resolveSelectionMetadataDeparture(departure, decision: .discard)
                #expect(try folderBytes(tab) == before)
            default:
                workspace.resolveSelectionMetadataDeparture(departure, decision: .cancel)
                #expect(try folderBytes(tab) == before)
                #expect(tab.selection == original.scope.captureIDs)
                #expect(original.isDirty && !performed)
                return
            }
            #expect(tab.selection == [frames[2].id])
            #expect(performed && !workspace.hasUncommittedSelectionMetadata(in: tab.id))
        }
    }

    @Test func togglingTheCurrentPhotoProtectsAnUnfinishedBatchEdit() async throws {
        try await withFrames { workspace, tab, frames in
            tab.mode = .grid
            tab.selection = [frames[0].id, frames[1].id]
            tab.focus = frames[0].id
            let session = try await readySelection(in: workspace)
            workspace.editSelectionMetadata(.metadata(.caption), value: .text("Draft"), in: session.scope)
            let space = ReviewKeyEvent(chord: .init(key: "space"))
            #expect(workspace.routeReviewKey(space, surface: .grid, mode: .grid))
            let cancelled = try #require(workspace.selectionMetadataState.departure)
            workspace.resolveSelectionMetadataDeparture(cancelled, decision: .cancel)
            #expect(session.isDirty)
            #expect(tab.selection == [frames[0].id, frames[1].id])
            #expect(workspace.routeReviewKey(space, surface: .grid, mode: .grid))
            let confirmed = try #require(workspace.selectionMetadataState.departure)
            workspace.resolveSelectionMetadataDeparture(confirmed, decision: .discard)
            #expect(tab.selection == [frames[1].id])
            #expect(tab.focus == frames[0].id)
        }
    }

    @Test func navigatingOrFilteringWaitsForTheBatchDecision() async throws {
        try await withFrames { workspace, tab, frames in
            tab.selection = Set(frames.prefix(2).map(\.id))
            tab.focus = frames[0].id
            let session = try await readySelection(in: workspace)
            workspace.editSelectionMetadata(.metadata(.caption), value: .text("Draft"), in: session.scope)

            workspace.moveFocus(by: 1, surfaceMode: .preview)
            let browse = try #require(workspace.selectionMetadataState.departure)
            #expect(tab.focus == frames[0].id)
            workspace.resolveSelectionMetadataDeparture(browse, decision: .cancel)
            #expect(tab.focus == frames[0].id && session.isDirty)
            workspace.setFilenameQuery(frames[0].filename, in: tab)
            let departure = try #require(workspace.selectionMetadataState.departure)
            #expect(tab.filenameQuery.isEmpty)
            #expect(workspace.selectionMetadataScope == session.scope)
            workspace.resolveSelectionMetadataDeparture(departure, decision: .discard)
            #expect(tab.filenameQuery == frames[0].filename)
            #expect(tab.visible.map(\.id) == [frames[0].id])
            #expect(!session.isDirty)
        }
    }

    @Test(arguments: [false, true])
    func aConflictedBatchSaveStaysWithTheOriginalPhotos(applyBeforeLeaving: Bool) async throws {
        try await withFrames { workspace, tab, frames in
            tab.selection = Set(frames.prefix(2).map(\.id))
            let session = try await readySelection(in: workspace)
            workspace.editSelectionMetadata(.metadata(.headline), value: .text("Draft"), in: session.scope)
            try Data("A different process replaced the sidecar".utf8).write(to: frames[0].sidecar, options: .atomic)
            let before = try folderBytes(tab)
            if applyBeforeLeaving { workspace.metadataSaveAction(in: .grid).perform() }
            workspace.select(frames[2].id)
            if !applyBeforeLeaving {
                let departure = try #require(workspace.selectionMetadataState.departure)
                workspace.resolveSelectionMetadataDeparture(departure, decision: .save)
                workspace.resolveSelectionMetadataDeparture(departure, decision: .save)
            }
            #expect(workspace.selectionMetadataState.departure == nil && tab.selection == [frames[2].id])
            try await #require(session.saveTask).value
            #expect(tab.selection == [frames[2].id])
            #expect(!workspace.deferSelectionMetadataDeparture { Issue.record("Unexpected resumption") })
            tab.selection = session.scope.captureIDs
            workspace.refreshSelectionMetadata()
            #expect(workspace.selectionMetadataSession === session)
            #expect(session.isDirty && session.message != nil)
            #expect(try folderBytes(tab) == before)
        }
    }

    @Test(arguments: [false, true])
    func acceptedBatchKeepsNewTypingAndOnlyRecoversFailedWork(fail: Bool) async throws {
        let gate = EmbeddingGate(pauses: 1, failingCalls: fail ? [2] : [])
        try await withMetadataFrames(count: 3, paired: false, writer: XMPStore(),
                                     sidecars: XMPStore(beforePublish: gate.pause)) { workspace, tab, frames, _ in
            defer { gate.resumeAll() }
            workspace.preferences.metadataWriteMode = .sidecar
            tab.selection = Set(frames.prefix(2).map(\.id))
            let session = try await readySelection(in: workspace)
            workspace.editSelectionMetadata(.metadata(.headline), value: .text("Only A and B"))
            let next = frames[2]
            var moves = 0
            workspace.select(next.id) { moves += 1 }
            let prompt = try #require(workspace.selectionMetadataState.departure)
            workspace.resolveSelectionMetadataDeparture(prompt, decision: .save)
            workspace.resolveSelectionMetadataDeparture(prompt, decision: .save)
            #expect(moves == 1 && tab.focus == next.id && !workspace.hasReviewModal)
            let save = try #require(session.saveTask)
            try await gate.wait(for: 1)
            #expect(workspace.pendingMetadataEdit(.editor, in: tab.id) == nil)
            #expect(workspace.pendingMetadataEdit(in: tab.id) != nil)
            workspace.loadFocusedMetadata()
            await workspace.focusedMetadataTask?.value
            workspace.updateMetadata(next) { $0.caption = "New text on C" }
            #expect(workspace.drafts[next.id]?.value.caption == "New text on C")
            gate.resumeAll()
            await save.value
            #expect(moves == 1 && tab.focus == next.id && tab.selection == [next.id])
            #expect(workspace.drafts[next.id]?.value.caption == "New text on C")
            #expect(try await workspace.metadata.read(frames[0].sidecar).metadata.headline == "Only A and B")
            #expect(try await workspace.metadata.read(next.sidecar).metadata.headline == nil)
            #expect(session.isDirty == fail)
            if fail {
                #expect(session.draft.checked == [.metadata(.headline)])
                #expect(session.execution?.result?.outcomes.map(\.status) == [.saved, .failed])
                #expect(workspace.pendingMetadataEdit(matching: { $0 == frames[0].id }) == nil)
                #expect(workspace.pendingMetadataEdit(matching: { $0 == frames[1].id }) != nil)
            }
            await workspace.drainMetadataAutosaves()
        }
    }

    @Test func returningToOnePhotoCancelsTheGroupReadUntilTheSelectionReturns() async throws {
        try await withFrames { workspace, tab, frames in
            tab.selection = [frames[0].id, frames[1].id]
            workspace.refreshSelectionMetadata()
            let cancelled = try #require(workspace.selectionMetadataLoadTask)
            tab.selection = [frames[0].id]
            workspace.refreshSelectionMetadata()
            #expect(workspace.selectionMetadataLoadTask == nil)
            #expect(cancelled.isCancelled)
            await cancelled.value
            tab.selection = [frames[0].id, frames[1].id]
            let ready = try await readySelection(in: workspace)
            #expect(ready.value(for: .metadata(.caption)) == .mixed)
        }
    }

    @Test func acceptedSelectionEditKeepsItsOriginalPhotosAndOutsideRating() async throws {
        try await withFrames { workspace, tab, frames in
            let first = frames[0], second = frames[1], third = frames[2]
            tab.selection = [first.id, second.id]
            let session = try await readySelection(in: workspace)
            workspace.editSelectionMetadata(.metadata(.caption), value: .text("Deadline"), in: session.scope)
            let writer = XMPStore()
            let old = try await writer.read(second.sidecar)
            _ = try await writer.apply(XMPPatch(rating: .set(4)), to: second.sidecar, expected: old.version)
            let outside = try Data(contentsOf: second.sidecar)
            let untouched = try Data(contentsOf: third.sidecar)
            workspace.saveSelectionMetadata(in: session.scope)
            tab.selection = [second.id, third.id]
            try await #require(session.saveTask).value
            #expect(!session.isDirty)
            #expect(try await writer.read(first.sidecar).metadata.caption == "Deadline")
            let saved = try await writer.read(second.sidecar)
            #expect(saved.metadata.caption == "Deadline")
            #expect(saved.metadata.rating == 4)
            #expect(try Data(contentsOf: third.sidecar) == untouched)
            workspace.runReviewHistory(.undo)
            await workspace.reviewUndoTask?.value
            #expect(try Data(contentsOf: second.sidecar) == outside)
        }
    }

    @Test(arguments: [false, true])
    func batchDraftRejectsARefreshedReplacementJPEGBeforeApply(paste: Bool) async throws {
        try await withMetadataFrames(count: 2, paired: false, writer: XMPStore()) { workspace, tab, frames, _ in
            tab.selection = Set(frames.map(\.id))
            tab.focus = frames[0].id
            let session = try await readySelection(in: workspace)
            let field = InspectorField.metadata(.caption)
            if paste {
                let clipboard = EditorialClipboard(sourceName: "Source.jpg",
                                                  snapshot: .init(values: XMPMetadata(caption: "Draft"), creators: []))
                try #require(workspace.stageSelectionMetadataPaste(clipboard, in: session.scope))
                session.draft.setChecked(true, for: field)
            } else {
                workspace.editSelectionMetadata(field, value: .text("Draft"), in: session.scope)
            }

            let image = frames[1].primary
            let original = try await workspace.metadata.readJPEG(image)
            _ = try await workspace.metadata.embedJPEG(XMPPatch(caption: .set("Outside edit")), in: image, expected: original.version)
            let refreshed = try await scanTestCaptures(in: tab.lease.url)
            tab.replaceCaptures(refreshed, complete: true, marks: [:], ratings: [:])
            workspace.refreshSelectionMetadata()
            try #require(tab.byID[frames[1].id]?.primary != image)
            let unchanged = try folderBytes(tab)
            workspace.saveSelectionMetadata(in: session.scope)
            try await #require(session.saveTask).value
            #expect(session.isDirty && session.message?.contains(frames[1].filename) == true)
            #expect(try folderBytes(tab) == unchanged)

            workspace.reloadSelectionMetadata(in: session.scope)
            await workspace.selectionMetadataLoadTask?.value
            workspace.saveSelectionMetadata(in: session.scope)
            try await #require(session.saveTask).value
            #expect(!session.isDirty)
            for photo in frames {
                #expect(try await workspace.metadata.readEmbedded(photo.primary.url).caption == "Draft")
            }
        }
    }

    @Test func batchDraftFollowsAnEarlierVerifiedJPEGMark() async throws {
        try await withMetadataFrames(count: 2, paired: false, writer: XMPStore()) { workspace, tab, frames, _ in
            tab.selection = Set(frames.map(\.id))
            tab.focus = frames[0].id
            let session = try await readySelection(in: workspace)
            workspace.editSelectionMetadata(.metadata(.caption), value: .text("Draft"), in: session.scope)
            let mark = try #require(workspace.registerReviewMark(.rating(4), for: [frames[0]], in: tab, mode: .grid))
            workspace.saveSelectionMetadata(in: session.scope)
            await mark.value
            try await #require(session.saveTask).value
            #expect(!session.isDirty)
            let first = try await workspace.metadata.readEmbedded(frames[0].primary.url)
            #expect(first.rating == 4 && first.caption == "Draft")
            #expect(try await workspace.metadata.readEmbedded(frames[1].primary.url).caption == "Draft")
        }
    }

    @Test func selectionInspectorRejectsSidecarChangesAfterReadingItsBaseline() async throws {
        try await withFrames { workspace, tab, frames in
            let first = frames[0], second = frames[1]
            tab.selection = [first.id, second.id]
            let session = try await readySelection(in: workspace)
            let caption: InspectorField = .metadata(.caption)
            workspace.editSelectionMetadata(caption, value: .text("Reviewed batch edit"), in: session.scope)
            let external = XMPStore()
            let old = try await external.read(second.sidecar)
            let latest = try await external.apply(XMPPatch(caption: .set("Outside edit")), to: second.sidecar, expected: old.version)
            let unchanged = try folderBytes(tab)

            workspace.saveSelectionMetadata(in: session.scope)
            try await #require(session.saveTask).value
            #expect(session.isDirty)
            #expect(session.message?.contains(second.filename) == true)
            #expect(workspace.selectionHandoffBlock(for: second)?.contains(second.filename) == true)
            #expect(workspace.selectionHandoffBlock(for: frames[2]) == nil)
            #expect(try folderBytes(tab) == unchanged)
            #expect(try await external.read(second.sidecar) == latest)

            workspace.reloadSelectionMetadata(in: session.scope)
            await workspace.selectionMetadataLoadTask?.value
            #expect(session.isDirty && session.message == nil)
            workspace.saveSelectionMetadata(in: session.scope)
            try await #require(session.saveTask).value
            #expect(try await external.read(first.sidecar).metadata.caption == "Reviewed batch edit")
            #expect(try await external.read(second.sidecar).metadata.caption == "Reviewed batch edit")
        }
    }

    @Test func selectionInspectorReadsAndEditsFullTypedStructuredValues() async throws {
        try await withFrames { workspace, tab, frames in
            let selected = Array(frames.prefix(2))
            let sharedRows = [IPTCRecord(fields: [
                .locationCity: .text("Boston"), .locationCountry: .text("United States")
            ])]
            let shared = IPTCValue.records(sharedRows)
            for frame in selected {
                let before = try await workspace.metadata.read(frame.sidecar)
                _ = try await workspace.metadata.apply(
                    XMPPatch(iptc: [.locationsShown: .set(shared), .contactCity: .set(.text(frame.filename))]),
                    to: frame.sidecar, expected: before.version
                )
            }
            tab.selection = Set(selected.map(\.id))
            let session = try await readySelection(in: workspace)
            let field: InspectorField = .iptc(.locationsShown)
            #expect(session.value(for: field) == .shared(shared))
            #expect(session.value(for: .iptc(.contactCity)) == .mixed)
            var rows = sharedRows
            rows[0].fields[.locationCity] = .text("Cambridge")
            workspace.editSelectionMetadata(field, value: .records(rows), in: session.scope)
            #expect(session.draft.checked == [field])
            workspace.saveSelectionMetadata(in: session.scope)
            #expect(session.saveTask == nil)
            let hidden = workspace.hiddenChanges(for: session.draft)
            #expect(hidden.items.map(\.id) == [.iptc(.locationsShown)])
            session.draft.acceptedHiddenChanges = hidden
            workspace.saveSelectionMetadata(in: session.scope)
            try await #require(session.saveTask).value
            for frame in selected {
                let readback = try await workspace.metadata.read(frame.sidecar)
                #expect(readback.metadata.iptc[.locationsShown] == .records(rows))
                #expect(readback.metadata.iptc[.contactCity] == .text(frame.filename))
            }
        }
    }

    @Test func selectionInspectorStagesEditorialPasteWithoutWritingBeforeSave() async throws {
        try await withFrames { workspace, tab, frames in
            let source = frames[0], selected = Array(frames[1...2])
            tab.selection = Set(selected.map(\.id))
            let session = try await readySelection(in: workspace)
            let original = try folderBytes(tab)
            let snapshot = try await workspace.metadata.readEditorialMetadataSnapshot(for: source)
            let clipboard = EditorialClipboard(sourceName: source.filename, snapshot: snapshot)
            #expect(workspace.stageSelectionMetadataPaste(clipboard, in: session.scope))
            let paste = session.draft
            try #require(paste.isPaste)
            #expect(session.canEdit && !session.canSave)
            #expect(paste.checked.isEmpty && paste.clipboard?.sourceName == source.filename)
            #expect(session.value(for: .metadata(.caption)) == .shared(.text(caption(for: source.primary.url))))
            workspace.saveSelectionMetadata(in: session.scope)
            #expect(session.saveTask == nil)
            paste.setChecked(true, for: .metadata(.caption))
            #expect(session.canSave)
            #expect(try folderBytes(tab) == original)

            workspace.saveSelectionMetadata(in: session.scope)
            try await #require(session.saveTask).value
            #expect(session.message == nil && !session.isDirty)
            for frame in selected {
                let saved = try await workspace.metadata.readReviewMetadata(for: frame)
                #expect(saved.values.caption == caption(for: source.primary.url))
                #expect(try Data(contentsOf: frame.primary.url) == original[frame.filename])
            }
            #expect(try Data(contentsOf: source.sidecar) == original[source.sidecar.lastPathComponent])
        }
    }

    @Test func checkPopulatedReplacesChecksUsingCurrentPasteValuesWithinTheLayout() {
        let snapshot = EditorialMetadataSnapshot(values: XMPMetadata(
            caption: "Original", headline: " \t", keywords: ["News"],
            iptc: [.city: .text("Boston"), .altText: .text("Hidden"), .personsShown: .list([" ", "\n"])]
        ), creators: [])
        let clipboard = EditorialClipboard(sourceName: "Source.jpg", snapshot: snapshot)
        #expect(clipboard.initialChecks([.metadata(.headline), .iptc(.personsShown), .metadata(.caption)]) == [.metadata(.caption)])
        let draft = EditorialMetadataDraft(clipboard: clipboard)
        let shown = Set(MetadataLocation.paste.initial.inspectorRows(editorialOnly: true))
        #expect(draft.checked.isEmpty && !draft.canApply)
        draft.setAll(true, within: shown)
        #expect(draft.checked == shown && draft.checked.contains(.metadata(.copyright)))
        draft.edit(.metadata(.caption), value: .text(""))
        draft.edit(.metadata(.credit), value: .text("Typed credit"))
        draft.editKeywords("")
        draft.setChecked(false, for: .metadata(.credit))
        draft.setChecked(true, for: .iptc(.altText))
        draft.checkPopulated(within: shown)
        #expect(draft.checked == [.metadata(.credit), .iptc(.city)])
        #expect(draft.patch.credit == .set("Typed credit"))
        #expect(draft.patch.caption == .unchanged && draft.patch.iptc[.altText] == nil)
        draft.setAll(false)
        #expect(!draft.canApply && draft.value(for: .metadata(.credit)) == .shared(.text("Typed credit")))
        draft.editKeywords("\"unfinished")
        draft.checkPopulated(within: shown)
        #expect(draft.hasInvalidKeywords && !draft.canApply)
    }

    @Test(arguments: [1, 2])
    func newCopyProtectsCopyrightAndOnlyAnAppliedClearRepeats(count: Int) async throws {
        try await withFrames { workspace, tab, frames in
            let targets = Array(frames.prefix(count))
            let first = targets[0], source = frames[3]
            let caption = InspectorField.metadata(.caption), copyright = InspectorField.metadata(.copyright)
            for target in targets {
                let baseline = try await workspace.metadata.read(target.sidecar)
                _ = try await workspace.metadata.apply(XMPPatch(copyright: .set("© " + target.filename)),
                                                       to: target.sidecar, expected: baseline.version)
            }
            tab.selection = Set(targets.map(\.id))
            tab.focus = first.id
            workspace.preferences.showInspector = true
            workspace.loadFocusedMetadata()
            await workspace.focusedMetadataTask?.value
            if count > 1 { _ = try await readySelection(in: workspace) }
            workspace.rememberMetadataPasteFields([caption, copyright])
            try await #require(workspace.copyEditorialMetadata(from: source)).value

            @MainActor func stage() throws -> EditorialMetadataDraft {
                try #require(workspace.canPasteEditorialMetadata)
                workspace.pasteEditorialMetadata()
                return try #require(workspace.selectionMetadataSession?.draft ?? workspace.editorialPastes[first.id]?.draft)
            }
            @MainActor func discard() {
                if count > 1 { workspace.discardSelectionMetadataEdits() }
                else { workspace.discardEditorialPaste(for: first) }
            }
            @MainActor func apply() async throws {
                let save = workspace.metadataSaveAction(in: .grid)
                try #require(save.isEnabled)
                save.perform()
                try await #require(workspace.selectionMetadataSession?.saveTask ?? workspace.metadataSaves.write(for: first.id)).value
                await workspace.selectionMetadataLoadTask?.value
            }

            let proposed = try stage()
            #expect(proposed.checked == [caption])
            proposed.setChecked(true, for: copyright)
            discard()
            #expect(workspace.preferences.metadataPasteFields == [caption, copyright])
            let safe = try stage()
            #expect(safe.checked == [caption])
            safe.edit(.metadata(.headline), value: .text("One-time headline"))
            try await apply()
            for target in targets {
                let saved = try await workspace.metadata.read(target.sidecar).metadata
                #expect(saved.copyright == "© " + target.filename)
                #expect(saved.caption == self.caption(for: source.primary.url))
                #expect(saved.headline == "One-time headline")
            }

            let explicit = try stage()
            // Typing a value into a blank does not authorize clearing it on repeat.
            #expect(explicit.checked == [caption])
            explicit.setChecked(true, for: copyright)
            try await apply()
            for target in targets {
                let saved = try await workspace.metadata.read(target.sidecar).metadata
                #expect(saved.copyright == "")
                #expect(saved.headline == "One-time headline")
            }
            #expect(try stage().checked == [caption, copyright])
            discard()
            // A new Copy resets the deliberate clear, even when the file is the same.
            for nextSource in [source, frames[4]] {
                try await #require(workspace.copyEditorialMetadata(from: nextSource)).value
                #expect(try stage().checked == [caption])
                discard()
            }
        }
    }

    @Test func checkedFieldsApplyWhileLoadingAndOnlyChoicesSurviveTheNextPaste() async throws {
        try await withFrames { workspace, tab, frames in
            let source = frames[0], selected = Array(frames[1...2])
            tab.selection = Set(selected.map(\.id))
            let before = try folderBytes(tab)
            let snapshot = try await workspace.metadata.readEditorialMetadataSnapshot(
                for: source, applying: XMPPatch(headline: .set("Copied headline"), iptc: [.city: .set(.text("Boston"))])
            )
            workspace.editorialClipboard = EditorialClipboard(sourceName: source.filename, snapshot: snapshot)
            workspace.preferences.showInspector = true
            workspace.pasteEditorialMetadata()
            let session = try #require(workspace.selectionMetadataSession)
            let paste = session.draft
            try #require(paste.isPaste)
            #expect(session.isLoading && !session.isDirty && !workspace.canPasteEditorialMetadata)
            paste.setAll(true)
            #expect(paste.checked == Set(InspectorField.editorialFields))
            #expect(!paste.checked.contains(.metadata(.label)))
            #expect(!paste.checked.contains(.iptc(.photoMechanicTag)))
            paste.setAll(false)
            #expect(!session.canSave && !session.isDirty)
            workspace.editSelectionMetadata(.metadata(.headline), value: .text("Edited headline"))
            workspace.editSelectionMetadata(.iptc(.city), value: .text("Cambridge"))
            workspace.editSelectionKeywords("\"incomplete", in: session.scope)
            #expect(paste.checked == [.metadata(.headline), .iptc(.city), .metadata(.keywords)])
            #expect(!session.canSave && session.hasInvalidKeywords)
            workspace.saveSelectionMetadata()
            #expect(session.saveTask == nil)
            paste.setChecked(false, for: .metadata(.keywords))
            #expect(session.canSave && !session.hasInvalidKeywords)
            #expect(try folderBytes(tab) == before)
            #expect(workspace.routeReviewKey(.init(chord: .init(key: "s", modifiers: .command)), surface: .grid, mode: .grid))
            try await #require(session.saveTask).value
            #expect(!session.isDirty && session.message == nil)
            for frame in selected {
                let values = try await workspace.metadata.read(frame.sidecar).metadata
                #expect(values.caption == caption(for: frame.primary.url))
                #expect(values.headline == "Edited headline" && values.iptc[.city] == .text("Cambridge"))
                #expect(try Data(contentsOf: frame.primary.url) == before[frame.filename])
            }
            let checked: Set<InspectorField> = [.metadata(.headline), .iptc(.city)]
            let settings = try #require(workspace.defaults.data(forKey: "reviewPreferences"))
            #expect(try JSONDecoder().decode(ReviewPreferences.self, from: settings).metadataPasteFields == checked)
            await workspace.selectionMetadataLoadTask?.value
            workspace.pasteEditorialMetadata()
            let next = session.draft
            try #require(next.isPaste)
            #expect(next.checked == checked && session.canSave)
            #expect(next.clipboard?.snapshot.values == snapshot.values && next.edits.isEmpty && next.keywordInput == nil)
            let saved = try folderBytes(tab)
            next.setAll(true)
            workspace.discardSelectionMetadataEdits()
            #expect(!session.draft.isPaste && workspace.preferences.metadataPasteFields == checked)
            #expect(try folderBytes(tab) == saved)
        }
    }

    enum PasteApplication: CaseIterable {
        case click, saveShortcut, immediateReturn, returnKey, keypadEnter, checkCaption, checkPopulated
    }

    @Test(arguments: [1, 2], PasteApplication.allCases)
    func explicitApplyAndSaveShortcutSkipTheDeparturePrompt(count: Int, method: PasteApplication) async throws {
        let app = NSApplication.shared
        try await withFrames { workspace, tab, frames in
            let targets = Array(frames.prefix(count))
            let next = frames[2]
            tab.selection = Set(targets.map(\.id))
            tab.focus = targets[0].id
            workspace.preferences.showInspector = true
            workspace.loadFocusedMetadata()
            await workspace.focusedMetadataTask?.value
            if count > 1 { _ = try await readySelection(in: workspace) }
            try await #require(workspace.copyEditorialMetadata(from: frames[3])).value
            let firstPaste = method == .checkCaption || method == .checkPopulated
            if !firstPaste { workspace.rememberMetadataPasteFields([.metadata(.caption)]) }

            let inspector = MetadataInspector(workspace: workspace, tab: tab, surfaceMode: .grid)
                .modifier(MetadataDeparturePrompt(workspace: workspace, role: .contactSheet))
            let host = NSHostingView(rootView: inspector)
            let window = NSWindow(contentRect: NSRect(x: -2000, y: -2000, width: 320, height: 900),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: count == 1 ? .aqua : .darkAqua)
            window.contentView = host
            workspace.windowRouter.register(window, as: .contactSheet)
            defer {
                if let sheet = window.attachedSheet { window.endSheet(sheet) }
                workspace.windowRouter.register(nil, as: .contactSheet)
                window.close()
            }
            @MainActor func settle() async {
                for _ in 0..<12 { host.layoutSubtreeIfNeeded(); await Task.yield() }
            }
            @MainActor func click(_ point: NSPoint) throws {
                for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                    let event = try #require(NSEvent.mouseEvent(with: type, location: point,
                        modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                        context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
                    app.sendEvent(event)
                }
            }
            window.makeKeyAndOrderFront(nil)
            await settle()
            try #require(!workspace.reviewCommandAction(.saveMetadata, surfaceMode: .grid).isEnabled)
            let paste = ReviewKeyEvent(chord: .init(key: "v", modifiers: [.command, .shift]))
            let staged = workspace.routeReviewKey(paste, surface: .grid, mode: .grid)
            try #require(staged)
            let session = workspace.selectionMetadataSession
            switch method {
            case .saveShortcut, .immediateReturn:
                // A repeat paste and its confirmation can arrive in the same render turn.
                let save = ReviewKeyEvent(chord: method == .immediateReturn
                    ? .init(key: "return") : .init(key: "s", modifiers: .command))
                let handled = workspace.routeReviewKey(save, surface: .grid, mode: .grid)
                try #require(handled)
            case .returnKey, .keypadEnter, .checkCaption, .checkPopulated:
                await settle()
                if firstPaste {
                    try #require(!workspace.metadataSaveAction(in: .grid).isEnabled)
                    let draft = try #require(session?.draft ?? workspace.editorialPastes[targets[0].id]?.draft)
                    let headingHeight = count > 1
                        ? NSHostingView(rootView: MetadataInspector.selectionHeading(count)).fittingSize.height : 0
                    let checklistTop = host.frame.height - headingHeight
                    if method == .checkCaption {
                        try click(NSPoint(x: 15, y: checklistTop - 42))
                    } else {
                        // Exercise the three icon buttons on an initially empty checklist.
                        let y = checklistTop - 17
                        try click(NSPoint(x: 20, y: y))
                        await settle()
                        #expect(draft.checked.contains(.metadata(.copyright)))
                        try click(NSPoint(x: 68, y: y))
                        await settle()
                        #expect(draft.checked.isEmpty)
                        try click(NSPoint(x: 44, y: y))
                    }
                    await settle()
                    #expect(draft.checked == [.metadata(.caption)])
                    try #require(workspace.metadataSaveAction(in: .grid).isEnabled)
                }
                let keypad = method == .keypadEnter
                let text = keypad ? "\u{3}" : "\r"
                let event = try #require(NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: keypad ? .numericPad : [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, characters: text, charactersIgnoringModifiers: text,
                    isARepeat: false, keyCode: keypad ? 76 : 36))
                app.sendEvent(event)
            case .click:
                await settle()
                // The trailing button in the inspector footer is Apply for both scopes.
                try click(NSPoint(x: host.frame.width - 30, y: 18))
            }
            #expect(workspace.selectionMetadataState.departure == nil)
            let write = try #require(session?.saveTask ?? workspace.metadataSaves.write(for: targets[0].id))
            var moves = 0
            workspace.select(next.id) { moves += 1 }
            #expect(workspace.selectionMetadataState.departure == nil && tab.focus == next.id)
            #expect(workspace.metadataSaves.acceptedEdits.count == 1 && moves == 1)
            host.layoutSubtreeIfNeeded()
            #expect(window.attachedSheet == nil)
            await write.value
            await waitForDeparture(in: workspace)
            #expect(window.attachedSheet == nil && moves == 1 && tab.focus == next.id)
            for target in targets {
                #expect(try await workspace.metadata.read(target.sidecar).metadata.caption == caption(for: frames[3].primary.url))
            }
            #expect(try await workspace.metadata.read(next.sidecar).metadata.caption == caption(for: next.primary.url))
        }
    }

    @Test func rememberedHiddenPasteRequiresReviewEvenFromTheSaveShortcut() async throws {
        try await withFrames { workspace, tab, frames in
            let source = frames[0], target = frames[1]
            tab.selection = [target.id]
            tab.focus = target.id
            workspace.loadFocusedMetadata()
            await workspace.focusedMetadataTask?.value
            let snapshot = try await workspace.metadata.readEditorialMetadataSnapshot(
                for: source, applying: XMPPatch(iptc: [.altText: .set(.text("A mountain at sunset"))])
            )
            workspace.editorialClipboard = EditorialClipboard(sourceName: source.filename, snapshot: snapshot)
            workspace.rememberMetadataPasteFields([.iptc(.altText), .metadata(.caption)])
            workspace.pasteEditorialMetadata()
            let paste = try #require(workspace.editorialPastes[target.id]?.draft)
            let hidden = workspace.hiddenChanges(for: paste)
            #expect(hidden.items.map(\.id) == [.iptc(.altText)])
            #expect(!workspace.metadataSaveAction(in: .grid, displayed: target).isEnabled)
            workspace.saveMetadata(target)
            #expect(workspace.metadataSaves.write(for: target.id) == nil)
            #expect(try await workspace.metadata.read(target.sidecar).metadata.caption == caption(for: target.primary.url))
            paste.setChecked(false, for: .iptc(.altText))
            #expect(!workspace.needsHiddenReview(paste))
            workspace.saveMetadata(target)
            try await #require(workspace.metadataSaves.write(for: target.id)).value
            #expect(try await workspace.metadata.read(target.sidecar).metadata.caption == caption(for: source.primary.url))
            #expect(workspace.preferences.metadataPasteFields == [.metadata(.caption)])
        }
    }

    @Test func singlePasteClearsOnlyCheckedBlanksAndRetainsTheOtherInspectorValues() async throws {
        try await withFrames { workspace, tab, frames in
            let source = frames[0], target = frames[1]
            tab.selection = [target.id]
            tab.focus = target.id
            workspace.loadFocusedMetadata()
            await workspace.focusedMetadataTask?.value
            try await #require(workspace.copyEditorialMetadata(from: source)).value
            workspace.pasteEditorialMetadata()
            let paste = try #require(workspace.editorialPastes[target.id]?.draft)
            paste.setChecked(true, for: .metadata(.caption))
            paste.edit(.metadata(.caption), value: .text(""))
            paste.setChecked(true, for: .metadata(.keywords))
            paste.editKeywords(#"Portrait, "Boston, MA""#)
            paste.setChecked(true, for: .metadata(.headline))
            paste.edit(.metadata(.headline), value: .text("Ignore"))
            paste.setChecked(false, for: .metadata(.headline))
            #expect(workspace.inspectorDraft(for: target)?.isDirty == false)
            #expect(!workspace.hasScheduledMetadataAutosave(for: target))
            workspace.preferences.showInspector = true
            let before = try folderBytes(tab)
            #expect(workspace.routeReviewKey(.init(chord: .init(key: "return")), surface: .grid, mode: .grid))
            let request = try #require(workspace.selectionMetadataState.departure)
            #expect(request.applyTitle == "Apply to 1 Photo")
            #expect(workspace.departureApplyAction(request).isEnabled)
            #expect(tab.mode == .grid && tab.focused == target)
            #expect(workspace.editorialPastes[target.id]?.draft === paste)
            #expect(try folderBytes(tab) == before)
            workspace.resolveSelectionMetadataDeparture(request, decision: .save)
            try await #require(workspace.metadataSaves.write(for: target.id)).value
            await waitForDeparture(in: workspace)
            #expect(tab.mode == .preview)
            #expect(tab.previewFocused?.id == target.id)
            let values = try await workspace.metadata.read(target.sidecar).metadata
            #expect(values.caption == "" && values.headline == nil)
            #expect(values.keywords == ["Portrait", "Boston, MA"])
            #expect(workspace.editorialClipboard?.snapshot.values.caption == caption(for: source.primary.url))
            #expect(workspace.editorialPastes[target.id] == nil && workspace.metadataErrors[target.id] == nil)
        }
    }

    @Test func selectionAndTemplateWritesRespectAnUncommittedSinglePhotoPaste() async throws {
        try await withFrames { workspace, tab, frames in
            let first = frames[0], second = frames[1], source = frames[2]
            tab.selection = [first.id, second.id]
            let session = try await readySelection(in: workspace)
            let sourceSnapshot = try await workspace.metadata.readEditorialMetadataSnapshot(for: source)
            let targetVersion = try await workspace.metadata.read(first.sidecar).version
            workspace.editorialPastes[first.id] = SingleEditorialPaste(
                tabID: tab.id, capture: first, expectedSidecarVersion: targetVersion,
                clipboard: EditorialClipboard(sourceName: source.filename, snapshot: sourceSnapshot), fields: [.metadata(.caption)]
            )
            let original = try folderBytes(tab)

            workspace.editSelectionMetadata(.metadata(.caption), value: .text("Batch caption"), in: session.scope)
            let save = workspace.metadataSaveAction(in: .grid)
            #expect(!save.isEnabled && save.disabledReason?.contains(first.filename) == true)
            workspace.saveSelectionMetadata(in: session.scope)
            #expect(session.saveTask == nil && workspace.metadataSaves.acceptedEdits.isEmpty)
            #expect(session.isDirty && session.message?.contains(first.filename) == true)
            #expect(throws: BatchTemplateReviewError.self) {
                try workspace.startBatchTemplate(CaptionTemplate(caption: "Template caption"))
            }
            #expect(workspace.editorialPastes[first.id] != nil)
            #expect(try folderBytes(tab) == original)
        }
    }

    @Test func renameRefusesASelectionDraftAndRechecksAStagedPasteAfterPreview() async throws {
        try await withFrames { workspace, tab, frames in
            let first = frames[0], second = frames[1], source = frames[2]
            tab.selection = [first.id, second.id]
            let session = try await readySelection(in: workspace)
            workspace.editSelectionMetadata(.metadata(.caption), value: .text("Unsaved caption"), in: session.scope)
            #expect(!workspace.canRename)
            workspace.beginRename()
            #expect(workspace.dialog == nil)
            workspace.discardSelectionMetadataEdits(in: session.scope)

            workspace.beginRename()
            let draft = try #require(workspace.renameDraft)
            draft.prefix = "Renamed_"
            try await #require(workspace.previewTransfer(draft)).value
            _ = try #require(draft.plan)
            let sourceSnapshot = try await workspace.metadata.readEditorialMetadataSnapshot(for: source)
            let targetVersion = try await workspace.metadata.read(first.sidecar).version
            workspace.editorialPastes[first.id] = SingleEditorialPaste(
                tabID: tab.id, capture: first, expectedSidecarVersion: targetVersion,
                clipboard: EditorialClipboard(sourceName: source.filename, snapshot: sourceSnapshot), fields: [.metadata(.caption)]
            )
            let original = try folderBytes(tab)
            #expect(workspace.commitTransfer(draft) == nil)
            #expect(draft.error?.contains("Save the metadata paste") == true)
            #expect(try folderBytes(tab) == original)
            workspace.discardEditorialPaste(for: first)
            workspace.cancelTransferDraft(draft)
        }
    }

    enum Departure { case closeTab, keepWorking, finishAndQuit }

    @Test(arguments: [Departure.closeTab, .keepWorking, .finishAndQuit])
    func acceptedTemplateKeepsItsPhotosDuringCloseAndQuit(_ departure: Departure) async throws {
        try await withFrames { workspace, tab, frames in
            tab.selection = [frames[0].id, frames[1].id]
            let selection = try #require(BatchTemplateSelection(tab: tab))
            let template = CaptionTemplate(caption: "Original selection")
            let editor = workspace.batchEditor
            editor.load(template, origin: .current, details: CaptionTemplate())
            let fields = BatchTemplateFields(layout: workspace.metadataLayout(for: .batch), template: template,
                                             lookupAllowed: workspace.preferences.automaticLocationLookupEnabled)
            let untouched = try Data(contentsOf: frames[2].sidecar)
            editor.apply(fields, to: selection, in: workspace)
            try #require(editor.busy)
            if departure == .closeTab {
                workspace.close(tab)
                #expect(workspace.activeTab == nil)
            } else {
                var prompts: [Workspace.QuitPrompt] = []
                let finished = await workspace.prepareToQuit { prompt in
                    prompts.append(prompt)
                    return departure == .finishAndQuit
                }.value
                #expect(prompts == [.finishTemplate])
                #expect(finished == (departure == .finishAndQuit))
                #expect(workspace.isQuitting == finished)
                if finished { #expect(!editor.busy) }
            }
            await editor.waitForAllRuns()
            #expect(editor.status == nil && editor.issues == nil)
            #expect(try await workspace.metadata.read(frames[0].sidecar).metadata.caption == "Original selection")
            #expect(try await workspace.metadata.read(frames[1].sidecar).metadata.caption == "Original selection")
            #expect(try Data(contentsOf: frames[2].sidecar) == untouched)
        }
    }

    @Test func changingTheSelectionAfterApplyCannotRedirectTheTemplate() async throws {
        try await withFrames { workspace, tab, frames in
            workspace.setFilenameQuery(frames[0].filename, in: tab)
            tab.selection = [frames[0].id, frames[1].id]
            let displayed = try #require(BatchTemplateSelection(tab: tab))
            #expect(displayed.scope.captureIDs == [frames[0].id])
            let original = try folderBytes(tab)

            let template = CaptionTemplate(caption: "Selected frame")
            let execution = try workspace.startBatchTemplate(template, matching: displayed)
            workspace.setFilenameQuery("", in: tab)
            tab.selection = [frames[1].id]

            let result = try await waitForResult(execution, in: workspace)
            #expect(result.isSuccessful)
            #expect(result.outcomes.map(\.id) == [frames[0].id])
            let saved = try await workspace.metadata.read(frames[0].sidecar)
            #expect(saved.metadata.caption == "Selected frame")
            for frame in frames.dropFirst() {
                #expect(try Data(contentsOf: frame.sidecar) == original[frame.sidecar.lastPathComponent])
            }
        }
    }

    @Test func singleApplyWritesOnlySelectedSidecarsAndKeepsCurrentTemplate() async throws {
        try await withFrames { workspace, tab, frames in
            let selected = Array(frames.prefix(5))
            let outside = frames[5]
            let approvedIDs = selected.map(\.id)
            let first = try #require(selected.first)
            let initial = try await workspace.metadata.read(first.sidecar)
            _ = try await workspace.metadata.apply(XMPPatch(keywords: .replace(["Cambridge, MA"])),
                                                   to: first.sidecar, expected: initial.version)
            let reviewed = try await scanTestCaptures(in: tab.lease.url)
            tab.replaceCaptures(reviewed, complete: true, marks: workspace.marksStore.localSnapshot, ratings: workspace.ratings)
            let current = CaptionTemplate(caption: "Saved Current Template")
            _ = workspace.templateLibrary.saveCurrentCaptionTemplate(current)
            var template = CaptionTemplate(caption: suffix, keywordText: "Cambridge, MA", appendKeywords: false)
            template.setAction(.append, for: .caption)
            let original = try folderBytes(tab)

            let execution = try workspace.startBatchTemplate(template)
            #expect(workspace.displayedJobStatus == nil)
            #expect(execution.jobStatus.phase == .checking)
            #expect(execution.jobStatus.progressLabel == "0 of 5 photos checked")
            let result = try await waitForResult(execution, in: workspace)

            #expect(execution.total == approvedIDs.count)
            #expect(result.outcomes.map(\.id) == approvedIDs)
            #expect(result.outcomes.map(\.status) == Array(repeating: .saved, count: selected.count))
            #expect(execution.verified == 5)
            #expect(workspace.displayedJobStatus == nil && workspace.notice == nil)
            await workspace.jobLog.flush()
            let log = await workspace.jobLog.snapshot(matching: .init(jobID: execution.jobID, order: .oldestFirst))
            #expect(log.entries.map(\.step) == ["Started", "Writing metadata", "Done"])
            #expect(log.entries.allSatisfy { $0.workflow == .batchMetadata && $0.affectedPath == tab.lease.url.path })
            for capture in selected {
                let saved = try await workspace.metadata.read(capture.sidecar)
                #expect(saved.metadata.caption == caption(for: capture.primary.url) + suffix)
                #expect(saved.metadata.keywords == ["Cambridge", "MA"])
                #expect(try Data(contentsOf: capture.primary.url) == original[capture.filename])
            }
            #expect(try Data(contentsOf: outside.sidecar) == original[outside.sidecar.lastPathComponent])
            #expect(workspace.templateLibrary.current == current)
        }
    }

    @Test func aNewCompanionAfterPlanningPreventsEveryWrite() async throws {
        try await withFrames { workspace, tab, frames in
            let review = try await workspace.prepareBatchTemplate(appendTemplate())
            let changed = frames[1]
            let companion = changed.primary.url.deletingPathExtension().appendingPathExtension("acr")
            try Data("Outside adjustment".utf8).write(to: companion)
            let before = try folderBytes(tab)
            let execution = try workspace.applyBatchTemplate(review)
            let result = try await waitForResult(execution, in: workspace)
            #expect(execution.verified == 0)
            #expect(result.outcomes.first { $0.id == changed.id }?.status == .conflict)
            #expect(try folderBytes(tab) == before)
        }
    }

    @Test func changedSidecarPreventsEveryWrite() async throws {
        try await withFrames { workspace, tab, frames in
            let selected = Array(frames.prefix(5))
            let drifted = selected[1]
            let originalFolder = try folderBytes(tab)
            let review = try await workspace.prepareBatchTemplate(appendTemplate())
            #expect(review.targets.map(\.capture.id) == selected.map(\.id))
            #expect(workspace.metadataPending.isEmpty)
            #expect(try folderBytes(tab) == originalFolder)
            let external = XMPStore()
            let original = try await external.read(drifted.sidecar)
            let latest = try await external.apply(XMPPatch(caption: .set("External edit")),
                                                  to: drifted.sidecar, expected: original.version)
            let beforeApply = try folderBytes(tab)

            let execution = try workspace.applyBatchTemplate(review)
            let result = try await waitForResult(execution, in: workspace)

            #expect(execution.checked == 1) // Preflight stopped at the second photo.
            #expect(execution.verified == 0 && !execution.isWriting)
            #expect(result.outcomes.map(\.id) == selected.map(\.id))
            for outcome in result.outcomes {
                #expect(outcome.status == (outcome.id == drifted.id ? .conflict : .unwritten))
            }
            #expect(try folderBytes(tab) == beforeApply)
            #expect(try await external.read(drifted.sidecar) == latest)
            #expect(workspace.displayedJobStatus?.phase == .failed)
            #expect(workspace.displayedJobStatus?.progressLabel == "0 of 5 photos saved")
            #expect(workspace.notice == nil)
            await workspace.jobLog.flush()
            let errors = await workspace.jobLog.snapshot(matching: .init(jobID: execution.jobID, errorsOnly: true, order: .oldestFirst))
            #expect(errors.entries.map(\.step) == ["Failed"])
            #expect(errors.entries.first?.affectedPath == drifted.sidecar.path)
        }
    }

    @Test func failedBatchKeepsVerifiedSidecarsAndAllowsExplicitUndo() async throws {
        try await withFrames(corruptSidecarAt: 1) { workspace, tab, frames in
            let original = try folderBytes(tab)
            var sounds = 0
            workspace.reviewActivity.failureSound = { sounds += 1 }
            let batch = try workspace.startBatchTemplate(appendTemplate(), sequenceStart: 37)
            let result = try await waitForResult(batch, in: workspace)

            #expect(!result.isSuccessful)
            #expect(result.outcomes.map(\.status) == [.saved, .failed, .unwritten, .unwritten, .unwritten])
            let retained = try folderBytes(tab)
            let filename = frames[0].sidecar.lastPathComponent
            #expect(retained[filename] != original[filename])
            #expect(retained.filter { $0.key != filename } == original.filter { $0.key != filename })
            #expect(workspace.reviewUndoHistory.next(.undo) != nil)
            workspace.runReviewHistory(.undo)
            await workspace.reviewUndoTask?.value
            #expect(try folderBytes(tab) == original)
            #expect(sounds == 1)
            #expect(workspace.displayedJobStatus?.phase == .failed)
            await workspace.jobLog.flush()
            let errors = await workspace.jobLog.snapshot(matching: .init(jobID: batch.jobID, errorsOnly: true))
            #expect(errors.entries.map(\.step) == ["Failed"])
            #expect(errors.entries.first?.affectedPath == frames[1].sidecar.path)
        }
    }

    @Test(arguments: [ReviewHistoryDirection.undo, .redo], [0, 1])
    func stoppingMetadataHistoryKeepsTheVerifiedInverse(_ direction: ReviewHistoryDirection, completed: Int) async throws {
        let countdown = OSAllocatedUnfairLock(initialState: -1)
        let blocked = DispatchSemaphore(value: 0)
        let resume = DispatchSemaphore(value: 0)
        let writer = XMPStore(beforePublish: {
            guard countdown.withLock({ value in
                defer { value -= 1 }
                return value == 0
            }) else { return }
            blocked.signal()
            guard resume.wait(timeout: .now() + 5) == .success else { throw CocoaError(.fileWriteUnknown) }
            try Task.checkCancellation()
        })
        defer { resume.signal() }
        try await withFrames(metadataWriter: writer) { workspace, tab, frames in
            tab.selection = Set(frames.prefix(3).map(\.id))
            let batch = try workspace.startBatchTemplate(appendTemplate())
            _ = try await waitForResult(batch, in: workspace)
            if direction == .redo {
                workspace.runReviewHistory(.undo)
                await workspace.reviewUndoTask?.value
            }
            let baseline = try folderBytes(tab)
            var sounds = 0
            workspace.reviewActivity.failureSound = { sounds += 1 }
            countdown.withLock { $0 = completed }
            workspace.runReviewHistory(direction)
            let paused = await withCheckedContinuation { continuation in
                DispatchQueue.global().async { continuation.resume(returning: blocked.wait(timeout: .now() + 4) == .success) }
            }
            try #require(paused)
            workspace.stopJob(try #require(workspace.reviewUndoProgress))
            resume.signal()
            await workspace.reviewUndoTask?.value
            #expect(workspace.displayedJobStatus?.phase == .stopped)
            #expect(sounds == 0)
            let after = try folderBytes(tab)
            #expect(baseline.keys.count { baseline[$0] != after[$0] } == completed)
            if completed == 0 {
                #expect(workspace.reviewUndoHistory.next(direction) != nil)
            } else {
                let inverse: ReviewHistoryDirection = direction == .undo ? .redo : .undo
                #expect(workspace.reviewUndoHistory.next(inverse)?.name == "Completed Changes")
                tab.selection = [frames[5].id]
                workspace.runReviewHistory(inverse)
                await workspace.reviewUndoTask?.value
                #expect(try folderBytes(tab) == baseline)
                #expect(sounds == 0)
            }
        }
    }

    @Test func templateWarningsStayInTheOriginatingWindowAndClearWithTheEdit() async throws {
        try await withFrames { workspace, tab, frames in
            tab.selection = [frames[0].id]
            workspace.showBatchTemplate(in: .contactSheet)
            let editor = workspace.batchEditor
            var template = CaptionTemplate()
            template.editTemplateText("{seqn}", for: .headline)
            editor.load(template, origin: .detached("Sequence"), details: CaptionTemplate())
            editor.sequence = "invalid"
            #expect(workspace.reviewWarning(in: .contactSheet)?.text == "Enter a valid starting sequence.")
            #expect(workspace.reviewWarning(in: .preview) == nil)
            editor.sequence = "001"
            #expect(workspace.reviewWarning(in: .contactSheet) == nil)
            editor.editing.draft.setBatchRule(.clear, for: .common(.headline))
            #expect(workspace.reviewWarning(in: .contactSheet)?.text == "Will clear Headline")
            editor.editing.draft.setTemplateFieldChecked(false, for: .common(.headline))
            #expect(workspace.reviewWarning(in: .contactSheet) == nil)
        }
    }

    @Test func sidebarTemplateSurvivesEmptySelectionAndAppliesOnlyToReviewedFrames() async throws {
        try await withFrames { workspace, tab, frames in
            tab.selection = []
            workspace.showBatchTemplate(in: .contactSheet)
            let editor = workspace.batchEditor
            var template = CaptionTemplate()
            template.editTemplateText("{slug} {seqn}", for: .headline)
            template.editTemplateIPTC(.text("Accessible description"), for: .altText)
            editor.load(template, origin: .detached("Race"), details: CaptionTemplate())
            editor.slug = "Race"
            editor.sequence = "17"
            let layout = workspace.metadataLayout(for: .batch)
            let fields = BatchTemplateFields(layout: layout, template: editor.editing.draft,
                                             lookupAllowed: workspace.preferences.automaticLocationLookupEnabled)
            #expect(!editor.applyAction(fields, to: BatchTemplateSelection(tab: tab), in: workspace).isEnabled)
            tab.selection = [frames[0].id]
            let first = try #require(BatchTemplateSelection(tab: tab))
            #expect(!editor.applyAction(fields, to: first, in: workspace).isEnabled)
            editor.accepted = editor.hidden(fields, for: first)
            let apply = editor.applyAction(fields, to: first, in: workspace)
            #expect(apply.isEnabled)
            tab.selection = [frames[1].id]
            let stale = editor.applyAction(fields, to: first, in: workspace)
            #expect(!stale.isEnabled && stale.disabledReason != nil)
            apply.perform()
            #expect(!editor.busy)
            #expect(!editor.applyAction(fields, to: BatchTemplateSelection(tab: tab), in: workspace).isEnabled)
            tab.selection = [frames[0].id]
            editor.apply(fields, to: first, in: workspace)
            try #require(editor.busy)
            await editor.waitForAllRuns()
            #expect(editor.issues == nil && editor.status == nil)
            #expect(try await workspace.metadata.read(frames[0].sidecar).metadata.headline == "Race 00017")
            #expect(try await workspace.metadata.read(frames[0].sidecar).metadata.iptc[.altText] == .text("Accessible description"))
            editor.window = nil
            tab.selection = []
            workspace.showBatchTemplate(in: .preview)
            #expect(editor.editing.draft == template)
            #expect(editor.slug == "Race" && editor.sequence == "17")
            tab.selection = [frames[1].id, frames[2].id]
            let group = try #require(BatchTemplateSelection(tab: tab, mode: .preview))
            editor.editing.draft.setTemplateFieldChecked(false, for: .iptc(.altText))
            let omitted = BatchTemplateFields(layout: layout, template: editor.editing.draft, lookupAllowed: fields.lookupAllowed)
            editor.apply(omitted, to: group, in: workspace)
            try #require(editor.busy)
            await editor.waitForAllRuns()
            let second = try await workspace.metadata.read(frames[2].sidecar).metadata
            #expect(second.headline == "Race 00018")
            #expect(second.iptc[.altText] == nil)
            #expect(try await workspace.metadata.read(frames[3].sidecar).metadata.headline == nil)
            #expect(workspace.metadataLayout(for: .batch) == layout)
        }
    }

    @Test func aTemplateCannotOverwriteAnOverlappingCorrectionStartedInAnotherWindow() async throws {
        try await withFrames { workspace, tab, frames in
            tab.selection = [frames[0].id, frames[1].id]
            workspace.showBatchTemplate(in: .preview)
            let editor = workspace.batchEditor
            var template = CaptionTemplate()
            template.editTemplateText("Template value", for: .headline)
            editor.load(template, origin: .current, details: CaptionTemplate())
            let fields = BatchTemplateFields(layout: workspace.metadataLayout(for: .batch), template: template,
                                             lookupAllowed: workspace.preferences.automaticLocationLookupEnabled)
            let target = try #require(BatchTemplateSelection(tab: tab, mode: .preview))
            #expect(editor.applyAction(fields, to: target, in: workspace).isEnabled)
            let session = try await readySelection(in: workspace)
            workspace.editSelectionMetadata(.metadata(.headline), value: .text("Correction"), in: session.scope)
            #expect(!editor.applyAction(fields, to: target, in: workspace).isEnabled)
            let before = try folderBytes(tab)
            #expect(throws: BatchTemplateReviewError.self) {
                _ = try workspace.startBatchTemplate(template, matching: target)
            }
            #expect(try folderBytes(tab) == before)
            #expect(session.isDirty)
            workspace.discardSelectionMetadataEdits(in: session.scope)
            #expect(editor.applyAction(fields, to: target, in: workspace).isEnabled)
        }
    }

    @Test func switchingFromDirectEditsToATemplateRequiresResolvingTheOriginalSelection() async throws {
        try await withFrames { workspace, tab, frames in
            tab.selection = [frames[0].id, frames[1].id]
            let session = try await readySelection(in: workspace)
            workspace.editSelectionMetadata(.metadata(.headline), value: .text("Unfinished"), in: session.scope)
            workspace.showBatchTemplate(in: .contactSheet)
            let first = try #require(workspace.selectionMetadataState.departure)
            workspace.resolveSelectionMetadataDeparture(first, decision: .cancel)
            #expect(session.isDirty && workspace.batchEditor.window == nil)
            workspace.showBatchTemplate(in: .contactSheet)
            let second = try #require(workspace.selectionMetadataState.departure)
            workspace.resolveSelectionMetadataDeparture(second, decision: .discard)
            await waitForDeparture(in: workspace)
            #expect(workspace.batchEditor.window == .contactSheet)
            #expect(try await workspace.metadata.read(frames[0].sidecar).metadata.headline == nil)
        }
    }

    @Test func batchSequenceFollowsVisibleContactSheetOrder() async throws {
        try await withFrames { workspace, tab, frames in
            let first = frames[0], last = frames[4]
            tab.reverse = true
            tab.enabledRatings = [4]
            tab.replaceCaptures(frames, complete: true, marks: [:], ratings: [first.id: 4, last.id: 4])
            tab.selection = Set(frames.map(\.id))
            try #require(workspace.currentSelection.map(\.id) == [last.id, first.id])
            var template = CaptionTemplate()
            template.editTemplateText("Frame {seqn}", for: .headline)
            let execution = try workspace.startBatchTemplate(template)
            let result = try await waitForResult(execution, in: workspace)
            #expect(result.isSuccessful)
            #expect(try await workspace.metadata.read(last.sidecar).metadata.headline == "Frame 00001")
            #expect(try await workspace.metadata.read(first.sidecar).metadata.headline == "Frame 00002")
            #expect(try await workspace.metadata.read(frames[1].sidecar).metadata.headline == nil)
        }
    }

    @Test func confirmedUnchangedFramesCountAsVerifiedWithoutRewritingTheirSidecars() async throws {
        try await withFrames { workspace, tab, frames in
            let first = frames[0], second = frames[1]
            tab.selection = [first.id, second.id]
            let original = try await workspace.metadata.read(first.sidecar)
            let execution = try workspace.startBatchTemplate(CaptionTemplate(caption: caption(for: first.primary.url)))
            let result = try await waitForResult(execution, in: workspace)
            #expect(result.outcomes.map(\.status) == [.unchanged, .saved])
            #expect(execution.verified == 2)
            #expect(workspace.displayedJobStatus == nil)
            #expect(try await workspace.metadata.read(first.sidecar) == original)
        }
    }

    @Test func batchColorClassUpdatesSortAndOtherTabsWithoutOverridingAnXMPLabel() async throws {
        try await withFrames { workspace, tab, frames in
            let (first, explicit, third) = (frames[0], frames[1], frames[2])
            let original = try await workspace.metadata.read(explicit.sidecar)
            _ = try await workspace.metadata.apply(XMPPatch(label: .set("Blue")), to: explicit.sidecar,
                                                   expected: original.version)
            let reviewed = try await scanTestCaptures(in: tab.lease.url)
            tab.replaceCaptures(reviewed, complete: true, marks: workspace.marksStore.localSnapshot, ratings: workspace.ratings)
            tab.sort = .colorClass
            workspace.changeFilters()
            await tab.allRatingsTask?.value
            try #require(tab.visible.first?.id == explicit.id)

            let mirror = ReviewTab(lease: tab.lease)
            mirror.enabledColors = [.red]
            mirror.isLoading = false
            mirror.replaceCaptures(tab.captures, complete: true, marks: workspace.marksStore.localSnapshot,
                                   ratings: workspace.ratings, labels: workspace.reviewLabels)
            workspace.folderTabs.append(mirror)
            defer { workspace.close(mirror) }
            #expect(mirror.visible.isEmpty)
            tab.selection = [first.id, explicit.id, third.id]

            let patch = XMPPatch(iptc: [.photoMechanicColorClass: .set(.text("1"))])
            let execution = try workspace.startBatchTemplate(CaptionTemplate(importing: patch))
            let result = try await waitForResult(execution, in: workspace)
            #expect(result.outcomes.map(\.status) == [.saved, .saved, .saved])
            #expect(workspace.reviewLabels[first.id]?.portable == "Red")
            #expect(workspace.reviewLabels[explicit.id]?.portable == "Blue")
            #expect(workspace.reviewLabels[third.id]?.portable == "Red")
            #expect(tab.visible.map(\.id) == [first.id, third.id, explicit.id] + frames.dropFirst(3).map(\.id))
            #expect(mirror.visible.map(\.id) == [first.id, third.id])
        }
    }

    @Test func savingColorClassInDetailsUpdatesTheCurrentFilter() async throws {
        try await withFrames { workspace, tab, frames in
            let capture = frames[0]
            tab.enabledColors = [.none]
            workspace.changeFilters()
            await tab.allRatingsTask?.value
            workspace.select(capture.id)
            await workspace.focusedMetadataTask?.value
            try #require(tab.focus == capture.id && tab.visible.count == frames.count)

            workspace.updateMetadata(capture) { $0.iptc[.photoMechanicColorClass] = .text("1") }
            workspace.saveMetadata(capture)
            let task = try #require(workspace.metadataSaves.write(for: capture.id))
            await task.value

            #expect(workspace.reviewLabels[capture.id]?.portable == "Red")
            #expect(tab.visible.map(\.id) == frames.dropFirst().map(\.id))
            #expect(tab.focus == frames[1].id)
        }
    }

    @Test func reusableBatchTemplateSessionAllowsEditingAndApplyingSecondRunWhileFirstIsPausedWithoutLateReset() async throws {
        let gate = EmbeddingGate(pauses: 1)
        try await withMetadataFrames(count: 2, paired: false, writer: XMPStore(),
                                     sidecars: XMPStore(beforePublish: gate.pause)) { workspace, tab, frames, _ in
            defer { gate.resumeAll() }
            workspace.preferences.metadataWriteMode = .sidecar
            let editor = workspace.batchEditor

            // 1. Load Template 1 and apply to frames[0] — pauses inside gate call 1.
            tab.selection = [frames[0].id]
            let firstSelection = try #require(BatchTemplateSelection(tab: tab))
            let template1 = CaptionTemplate(caption: "Template One")
            editor.load(template1, origin: .current, details: CaptionTemplate())
            editor.apply(editor.fields(in: workspace), to: firstSelection, in: workspace)
            try await gate.wait(for: 1)
            #expect(editor.busy)

            // 2. While Run 1 is paused, immediately load Template 2, apply to frames[1], then type a newer edit!
            tab.selection = [frames[1].id]
            let secondSelection = try #require(BatchTemplateSelection(tab: tab))
            let template2 = CaptionTemplate(caption: "Template Two")
            workspace.loadBatchTemplate(template2, origin: .detached("Second"))
            #expect(editor.editing.draft.caption == "Template Two")
            let fields2 = editor.fields(in: workspace)
            #expect(editor.applyAction(fields2, to: secondSelection, in: workspace).isEnabled)
            editor.apply(fields2, to: secondSelection, in: workspace)

            // Make a newer unsaved edit in the template editor BEFORE Run 1 finishes!
            editor.editing.draft.editTemplateText("Newer unsaved edit", for: .headline)
            let savedRevision = editor.revision

            // 3. Release Run 1 and let both runs complete -> Run 1's late result MUST NOT reset Template 2 or clear newer edits!
            gate.resumeAll()
            await editor.waitForAllRuns()
            await workspace.metadataSaves.drainWrites()

            #expect(!editor.busy)
            #expect(editor.origin == .detached("Second"))
            #expect(editor.editing.draft.caption == "Template Two")
            #expect(editor.editing.draft.headline == "Newer unsaved edit")
            #expect(editor.revision == savedRevision)
            #expect(editor.status == nil && editor.issues == nil)
            #expect(try await workspace.metadata.read(frames[0].sidecar).metadata.caption == "Template One")
            #expect(try await workspace.metadata.read(frames[1].sidecar).metadata.caption == "Template Two")

            // 4. Real pending template edits still prompt Discard on Quit, and declining keeps the app open.
            var quitPrompts: [Workspace.QuitPrompt] = []
            let declinedQuit = await workspace.prepareToQuit { prompt in
                quitPrompts.append(prompt)
                return false
            }.value
            #expect(!declinedQuit)
            #expect(quitPrompts == [.discardTemplate])
            #expect(editor.editing.draft.headline == "Newer unsaved edit")
        }
    }

    private let suffix = "\nDesk note."

    private func appendTemplate() throws -> CaptionTemplate {
        try CaptionTemplate(importing: XMPPatch(caption: .set(suffix), captionPlacement: .append))
    }

    private func readySelection(in workspace: Workspace, canEdit: Bool = true) async throws -> SelectionMetadataSession {
        workspace.refreshSelectionMetadata()
        let session = try #require(workspace.selectionMetadataSession)
        await workspace.selectionMetadataLoadTask?.value
        try #require(!session.isLoading && session.canEdit == canEdit)
        return session
    }

    private func waitForDeparture(in workspace: Workspace) async {
        for _ in 0..<30 where workspace.selectionMetadataState.departure != nil { await Task.yield() }
        #expect(workspace.selectionMetadataState.departure == nil)
    }

    private func caption(for image: URL) -> String {
        "Original caption for \(image.lastPathComponent)"
    }

    private func folderBytes(_ tab: ReviewTab) throws -> [String: Data] {
        let files = try FileManager.default.contentsOfDirectory(
            at: tab.lease.url, includingPropertiesForKeys: nil
        )
        return try Dictionary(uniqueKeysWithValues: files.map { ($0.lastPathComponent, try Data(contentsOf: $0)) })
    }

    private func waitForResult(
        _ execution: BatchTemplateExecution, in workspace: Workspace
    ) async throws -> BatchTemplateResult {
        if execution.result == nil {
            try #require(workspace.metadataSaves.acceptedEdits.count == 1)
            await execution.waitForCompletion()
        }
        await workspace.focusedMetadataTask?.value
        #expect(workspace.metadataPending.isEmpty)
        return try #require(execution.result)
    }

    private func withFrames(
        corruptSidecarAt corruptIndex: Int? = nil, metadataWriter: XMPStore = XMPStore(),
        _ test: (Workspace, ReviewTab, [PhotoCapture]) async throws -> Void
    ) async throws {
        let manager = FileManager.default
        let root = testTemporaryDirectory.appending(path: "batch-template-" + UUID().uuidString, directoryHint: .isDirectory)
        let photos = root.appending(path: "Photos", directoryHint: .isDirectory)
        try manager.createDirectory(at: photos, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        let workspace = testWorkspace(supportDirectory: root.appending(path: "Support", directoryHint: .isDirectory),
                                      metadataWriter: metadataWriter)
        workspace.preferences.metadataWriteMode = .sidecar
        workspace.refreshHistory()
        await workspace.historyTask?.value
        try #require(workspace.transferReservations?.isEmpty == true)
        let jpeg = try testJPEG()
        let names = ["A.jpg", "B.jpg", "C.jpg", "D.jpg", "E.jpg", "Outside.jpg"]
        for (index, name) in names.enumerated() {
            let image = photos.appending(path: name)
            try jpeg.write(to: image)
            let sidecar = image.deletingPathExtension().appendingPathExtension("xmp")
            if corruptIndex == index {
                try Data("<NotXMP/>".utf8).write(to: sidecar)
            } else {
                let initial = try await workspace.metadata.read(sidecar)
                _ = try await workspace.metadata.apply(XMPPatch(caption: .set(caption(for: image))),
                                                       to: sidecar, expected: initial.version)
            }
        }

        let tab = ReviewTab(lease: FolderLease(photos))
        workspace.folderTabs.append(tab)
        workspace.folderTabs.activate(tab.id)
        tab.isLoading = false
        for try await batch in PhotoLibrary.scan(tab.lease.url) where batch.isComplete {
            tab.replaceCaptures(batch.captures, complete: true, marks: [:], ratings: [:])
        }
        let frames = tab.visible
        try #require(frames.map(\.filename) == names)
        try #require(tab.canWrite)
        tab.selection = Set(frames.prefix(5).map(\.id))
        try await test(workspace, tab, frames)
    }

    private func testJPEG() throws -> Data {
        let context = try #require(CGContext(
            data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        context.setFillColor(red: 0.3, green: 0.5, blue: 0.7, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        let image = try #require(context.makeImage())
        let bytes = NSMutableData()
        let encoder = try #require(CGImageDestinationCreateWithData(bytes, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(encoder, image, nil)
        try #require(CGImageDestinationFinalize(encoder))
        return bytes as Data
    }
}
