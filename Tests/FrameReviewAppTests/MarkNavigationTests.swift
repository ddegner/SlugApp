import AppKit
import Foundation
import FrameReviewCore
import Testing
@testable import FrameReviewApp

@MainActor
struct MarkNavigationTests {
    @Test(arguments: [ReviewMode.preview, .compare])
    func colorFilterHoldsInspectedFrame(_ mode: ReviewMode) async throws {
        try await withReview { workspace, tab, captures in
            workspace.preferences.autoAdvance = false
            tab.mode = mode
            if mode == .compare { tab.reference = captures[0].id }
            let current = captures[1]
            for capture in captures { workspace.marksStore.setLabel(KnownLabel(portable: nil), for: capture.id) }
            tab.enabledColors = [.none]
            tab.replaceCaptures(captures, complete: true, marks: [:], ratings: [:], labels: workspace.reviewLabels)
            tab.choose(current.id, extending: false, toggling: false)
            let preview = try makePresentedPreviewWindow(workspace, tab: tab, capture: current)
            defer { preview.contentView = nil }
            try #require(tab.focus == current.id && tab.visible.count == 4)
            let action = workspace.reviewCommandAction(.colorRed, surfaceMode: mode)
            try #require(action.isEnabled)
            action.perform()
            #expect(tab.focused?.filename == "B.JPG")
            await workspace.metadataSaves.drainWrites()
            let saved = try await workspace.metadata.read(current.sidecar)
            try #require(saved.metadata.label == LocalLabel.red.title)
            #expect(tab.focused?.filename == "B.JPG")
            #expect(tab.selection == [current.id])
            tab.advance(by: 1, surfaceMode: mode)
            #expect(tab.focused?.filename == "C.JPG")
            #expect(tab.position[current.id] == nil)
        }
    }


    @Test func exportDetectsUnavailableApplicationsAndRejectsInvalidChoices() async throws {
        try await withReview { _, tab, _ in
            let parent = tab.lease.url.deletingLastPathComponent()
            let editor = try makeTestEditor(in: parent)
            var destination = try ExportDestination.application(editor)
            #expect(destination.name == "Review Editor")
            #expect(try destination.applicationURL().standardizedFileURL == editor.standardizedFileURL)
            let moved = parent.appending(path: "Moved Editor.app", directoryHint: .isDirectory)
            try FileManager.default.moveItem(at: editor, to: moved)
            #expect(throws: HandoffAdmissionError.self) { _ = try destination.applicationURL() }
            let emptyApp = parent.appending(path: "Empty.app", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: emptyApp, withIntermediateDirectories: false)
            for invalid in [parent, emptyApp, Bundle.main.bundleURL] {
                #expect(throws: HandoffAdmissionError.self) { try destination.changeApplication(to: invalid) }
            }
            try destination.changeApplication(to: moved)
            #expect(try destination.applicationURL().standardizedFileURL == moved.standardizedFileURL)
            try FileManager.default.setAttributes([.posixPermissions: 0o644],
                                                   ofItemAtPath: moved.appending(path: "Contents/MacOS/TestEditor").path)
            #expect(throws: HandoffAdmissionError.self) { _ = try destination.applicationURL() }
        }
    }

    @Test func previewChecksOnlyTheRequestedImageAndReportsAnOpenFailure() async throws {
        try await withReview(files: ["A.ARW", "A.JPG", "A.XMP", "B.JPG", "C.JPG", "D.JPG"]) { workspace, tab, captures in
            workspace.preferences.metadataWriteMode = .sidecar
            let photo = try #require(captures.first)
            let jpeg = try #require(photo.raster)
            tab.replaceCaptures(captures, complete: true, marks: [:], ratings: [:])
            tab.selection = [photo.id, captures[1].id]
            tab.focus = photo.id
            let targets = workspace.fileTargets(in: .preview)
            try #require(targets == [photo])
            try Data([1, 2]).write(to: photo.sidecar, options: .atomic)
            var opened: [URL] = []
            let application = tab.lease.url.appending(path: "Preview.app")
            await workspace.openPhotosInPreview(targets, lease: tab.lease, application: application) { urls, _, _ in
                opened = urls
                throw HandoffAdmissionError(reason: "Preview declined the handoff")
            }?.value
            #expect(opened == [jpeg.url])
            #expect(workspace.displayedJobStatus?.message == "Preview declined the handoff")
            try Data([3, 4]).write(to: jpeg.url, options: .atomic)
            await workspace.openPhotosInPreview(targets, lease: tab.lease, application: application) { _, _, _ in
                Issue.record("Preview received a replacement file")
            }?.value
            #expect(workspace.displayedJobStatus?.phase == .failed)
        }
    }

    @Test func externalEditorOpensAllSelectedSourcesWithoutStartingATransfer() async throws {
        try await withReview(files: ["A.ARW", "A.JPG", "A.XMP", "B.JPG", "C.JPG", "D.JPG"]) { workspace, tab, captures in
            tab.replaceCaptures(captures, complete: true, marks: [:], ratings: [:])
            tab.choose(captures[0].id, extending: false, toggling: false)
            tab.choose(captures[1].id, extending: true, toggling: false)
            tab.focus = captures[0].id
            let editor = try makeTestEditor(in: tab.lease.url.deletingLastPathComponent())
            let item = try ExportDestination.application(editor)
            workspace.saved.exportDestinations = .init(items: [item], selection: item.id)
            workspace.beginExport(selecting: .primary)
            let draft = try #require(workspace.exports.draft)

            var opened: [URL] = []
            try await workspace.sendToApplication(draft) { files, application, lease in
                #expect(application.standardizedFileURL == editor.standardizedFileURL)
                #expect(lease === tab.lease)
                opened.append(contentsOf: files)
            }
            #expect(opened.map(\.lastPathComponent) == ["A.ARW", "B.JPG"])
            #expect(workspace.dialog == nil)
            #expect(workspace.currentJob == nil)
            #expect(tab.selection.count == 2)
            #expect(try FileManager.default.contentsOfDirectory(atPath: tab.lease.url.path).sorted()
                == ["A.ARW", "A.JPG", "A.XMP", "B.JPG", "C.JPG", "D.JPG"])
        }
    }

    @Test func externalEditorChecksTheOriginalRevisionBeforeLaunching() async throws {
        try await withReview { workspace, tab, captures in
            tab.replaceCaptures(captures, complete: true, marks: [:], ratings: [:])
            tab.choose(captures[1].id, extending: false, toggling: false)
            let editor = try makeTestEditor(in: tab.lease.url.deletingLastPathComponent())
            let item = try ExportDestination.application(editor)
            workspace.saved.exportDestinations = .init(items: [item], selection: item.id)
            workspace.beginExport(selecting: .primary)
            let draft = try #require(workspace.exports.draft)
            try Data([4, 5]).write(to: captures[1].primary.url, options: .atomic)

            await #expect(throws: HandoffAdmissionError.self) {
                try await workspace.sendToApplication(draft) { _, _, _ in Issue.record("The replaced source reached the editor.") }
            }
        }
    }

    @Test func reviewSurfacesPassThroughCommandOptionAndControlNavigation() async throws {
        try await withReview { workspace, tab, captures in
            tab.replaceCaptures(captures, complete: true, marks: [:], ratings: [:])
            let focused = captures[1]
            tab.choose(focused.id, extending: false, toggling: false)
            var dismissals = 0
            workspace.dismissPreviewWindow = { dismissals += 1 }
            let keys: [(UInt16, String)] = [
                (123, "\u{F702}"), (124, "\u{F703}"), (125, "\u{F701}"), (126, "\u{F700}"), (53, "\u{1B}")
            ]
            let reserved: [NSEvent.ModifierFlags] = [.command, .option, .control, [.shift, .option]]

            for mode in [ReviewMode.grid, .preview, .compare] {
                tab.mode = mode
                for (code, characters) in keys {
                    for modifiers in reserved {
                        let event = try keyEvent(code, characters: characters, modifiers: modifiers)
                        #expect(!workspace.handleReviewShortcut(event, verticalGridStep: 2, surfaceMode: mode))
                    }
                }
                #expect(tab.focused == focused)
                #expect(tab.selection == [focused.id])
                #expect(tab.mode == mode)
            }
            #expect(dismissals == 0)
        }
    }

    @Test func plainAndShiftArrowsNavigateContactSheetAndNativeCloseRevealsPreview() async throws {
        try await withReview { workspace, tab, captures in
            tab.replaceCaptures(captures, complete: true, marks: [:], ratings: [:])
            tab.choose(captures[1].id, extending: false, toggling: false)
            var dismissals = 0
            workspace.dismissPreviewWindow = { dismissals += 1 }

            let shiftRight = try keyEvent(124, characters: "\u{F703}", modifiers: [.shift, .numericPad, .function])
            #expect(workspace.handleReviewShortcut(shiftRight, surfaceMode: .grid))
            #expect(tab.focused == captures[2])
            #expect(tab.selection == [captures[1].id, captures[2].id])

            let left = try keyEvent(123, characters: "\u{F702}", modifiers: .numericPad)
            #expect(workspace.handleReviewShortcut(left, surfaceMode: .grid))
            #expect(tab.focused == captures[1])
            #expect(tab.selection == [captures[1].id, captures[2].id])
            #expect(tab.anchor == captures[1].id)

            let selectAll = try keyEvent(0, characters: "a", modifiers: .command)
            #expect(workspace.handleReviewShortcut(selectAll, surfaceMode: .preview))
            #expect(tab.selection == [captures[1].id, captures[2].id])
            #expect(workspace.handleReviewShortcut(selectAll, surfaceMode: .grid))
            #expect(tab.selection == Set(captures.map(\.id)))

            let contactSheet = NSWindow(contentRect: .zero, styleMask: .titled, backing: .buffered, defer: false)
            workspace.windowRouter.register(contactSheet, as: .contactSheet)
            tab.mode = .preview
            let escape = try keyEvent(53, characters: "\u{1B}")
            #expect(workspace.handleReviewShortcut(escape, surfaceMode: .preview))
            #expect(tab.mode == .grid)
            #expect(tab.contactSheetReveal?.captureID == captures[1].id)
            #expect(dismissals == 1)
            withExtendedLifetime(contactSheet) {}
        }
    }

    @Test func changingShiftRangeDropsOnlyFramesOutsideTheNewRange() async throws {
        try await withReview { workspace, tab, captures in
            tab.replaceCaptures(captures, complete: true, marks: [:], ratings: [:])
            workspace.select(captures[0].id, surfaceMode: .grid)
            workspace.select(captures[2].id, modifiers: .command, surfaceMode: .grid)
            workspace.select(captures[3].id, modifiers: .shift, surfaceMode: .grid)
            #expect(workspace.currentSelection == [captures[0], captures[2], captures[3]])

            let shiftLeft = try keyEvent(123, characters: "\u{F702}", modifiers: .shift)
            #expect(workspace.handleReviewShortcut(shiftLeft, surfaceMode: .grid))
            #expect(workspace.currentSelection == [captures[0], captures[2]])
            #expect(workspace.handleReviewShortcut(shiftLeft, surfaceMode: .grid))
            #expect(workspace.currentSelection == Array(captures.prefix(3)))

            workspace.clearSelection(surfaceMode: .grid)
            workspace.select(captures[0].id, modifiers: .shift, surfaceMode: .grid)
            #expect(workspace.currentSelection == [captures[0]])
        }
    }

    @Test func changingFiltersKeepsTheCurrentCaptureTimeRead() async throws {
        try await withReview { workspace, tab, captures in
            tab.replaceCaptures(captures, complete: true, marks: [:], ratings: [:])
            tab.sort = .captured
            workspace.changeFilters()
            let dates = try #require(tab.dateTask)
            workspace.applyReviewFilter(.scope(.untagged))
            #expect(tab.dateTask == dates)
            #expect(!dates.isCancelled)
            await dates.value
            #expect(tab.dates.count == captures.count)
        }
    }

    @Test(arguments: [ReviewFilterCommand.scope(.picks), .rating(4), .label(.red)])
    func returningToAFilteredParentReflectsSubfolderEdits(_ filter: ReviewFilterCommand) async throws {
        try await withReview { workspace, subfolder, captures in
            workspace.preferences.metadataWriteMode = .sidecar
            workspace.preferences.autoAdvance = false
            subfolder.replaceCaptures(captures, complete: true, marks: [:], ratings: [:])
            let parent = ReviewTab(lease: FolderLease(subfolder.lease.url.deletingLastPathComponent()), includesSubfolders: true)
            workspace.folderTabs.append(parent)
            defer { workspace.close(parent) }
            for try await batch in PhotoLibrary.scan(parent.lease.url, includingSubfolders: true) where batch.isComplete {
                parent.isLoading = false
                parent.replaceCaptures(batch.captures, complete: true, marks: [:], ratings: [:])
            }
            let target = captures[1]
            try #require(parent.byID[target.id] != nil)
            workspace.activate(parent)
            workspace.applyReviewFilter(filter, isolate: true)
            await parent.allRatingsTask?.value
            #expect(parent.visible.isEmpty)

            workspace.activate(subfolder)
            while let scan = subfolder.scanTask { await scan.value }
            workspace.select(target.id, surfaceMode: .grid)
            switch filter {
            case .scope:
                workspace.toggleReviewTag(surfaceMode: .grid)
                await workspace.metadataSaves.drainWrites()
            case .rating(let value):
                await workspace.rate(value, surfaceMode: .grid)?.value
            case .label(let label):
                await workspace.setLabel(label, surfaceMode: .grid)?.value
            default: Issue.record("Unexpected test filter")
            }
            workspace.activate(parent)
            while let scan = parent.scanTask { await scan.value }
            while let marks = parent.allRatingsTask { await marks.value }
            #expect(parent.visible.map(\.id) == [target.id])
        }
    }

    @Test func sheetMarksFollowTheArrowsWhenNothingIsSelected() async throws {
        try await withReview { workspace, tab, photos in
            workspace.preferences.autoAdvance = false
            tab.mode = .grid
            tab.replaceCaptures(photos, complete: true, marks: [:], ratings: [:])
            workspace.clearSelection(surfaceMode: .grid)
            #expect(!workspace.reviewCommandAction(.toggleTag, surfaceMode: .grid).isEnabled)
            let right = try keyEvent(124, characters: "\u{F703}", modifiers: .numericPad)
            #expect(workspace.handleReviewShortcut(right, surfaceMode: .grid))
            #expect(workspace.handleReviewShortcut(right, surfaceMode: .grid))
            let current = photos[1]
            try #require(tab.focused == current && tab.selection.isEmpty)
            let anchor = tab.anchor
            for command in [ShortcutCommand.rename, .moveToTrash, .exportPhotos] {
                #expect(!workspace.reviewCommandAction(command, surfaceMode: .grid).isEnabled)
            }
            let tag = try keyEvent(17, characters: "t")
            let rate = try keyEvent(21, characters: "4")
            let red = try keyEvent(18, characters: "1", modifiers: .command)
            for event in [tag, rate, red] {
                #expect(workspace.handleReviewShortcut(event, surfaceMode: .grid))
                #expect(tab.focus == current.id && tab.selection.isEmpty && tab.anchor == anchor)
            }
            #expect(workspace.handleReviewShortcut(right, surfaceMode: .grid))
            await workspace.metadataSaves.drainWrites()
            #expect(tab.focus == photos[2].id && tab.selection.isEmpty && tab.anchor == anchor)
            let saved = try await workspace.metadata.read(current.sidecar).metadata
            #expect(saved.iptc[.photoMechanicTag] == .text("True"))
            #expect(saved.rating == 4)
            #expect(saved.label == LocalLabel.red.title)
            for other in photos where other != current {
                #expect(!FileManager.default.fileExists(atPath: other.sidecar.path))
            }
        }
    }

    @Test(arguments: [1, 2])
    func sheetMarksKeepTheSelectionWhenTheCornersMoveOutsideIt(count: Int) async throws {
        try await withReview { workspace, tab, photos in
            tab.mode = .grid
            tab.replaceCaptures(photos, complete: true, marks: [:], ratings: [:])
            let selected = Set(photos.prefix(count).map(\.id))
            tab.selection = selected
            tab.focus = photos[1].id
            workspace.moveFocus(by: 1, surfaceMode: .grid)
            try #require(tab.focus == photos[2].id)
            if count == 2 { #expect(workspace.selectionMetadataScope(in: .grid)?.captureIDs == selected) }
            let tag = try keyEvent(17, characters: "t")
            #expect(workspace.handleReviewShortcut(tag, surfaceMode: .grid))
            await workspace.metadataSaves.drainWrites()
            #expect(tab.selection == selected && tab.focus == photos[2].id)
            for photo in photos {
                let saved = try await workspace.metadata.read(photo.sidecar).metadata
                #expect(saved.iptc[.photoMechanicTag] == (selected.contains(photo.id) ? .text("True") : nil))
            }
        }
    }

    @Test func plainTTogglesTheSheetSelectionOrFocusedPreviewFrame() async throws {
        try await withReview { workspace, tab, captures in
            workspace.preferences.autoAdvance = false
            tab.replaceCaptures(captures, complete: true, marks: [:], ratings: [:])
            let focused = captures[1]
            let other = captures[2]
            tab.choose(other.id, extending: false, toggling: false)
            tab.choose(focused.id, extending: false, toggling: true)
            let preview = try makePresentedPreviewWindow(workspace, tab: tab, capture: focused)
            defer { preview.contentView = nil }
            let tag = try keyEvent(17, characters: "t")
            let priorShortcut = try keyEvent(35, characters: "p")
            let modifiedTagKeys = try ([.command, .option, .control, .shift] as [NSEvent.ModifierFlags])
                .map { try keyEvent(17, characters: "t", modifiers: $0) }

            for mode in [ReviewMode.grid, .preview, .compare] {
                #expect(!workspace.handleReviewShortcut(priorShortcut, surfaceMode: mode))
                for modifiedTag in modifiedTagKeys {
                    #expect(!workspace.handleReviewShortcut(modifiedTag, surfaceMode: mode))
                }
                #expect(workspace.marksStore.entry(for: focused.id).isTagged != true)
                #expect(workspace.handleReviewShortcut(tag, surfaceMode: mode))
                await workspace.metadataSaves.drainWrites()
                #expect(workspace.marksStore.entry(for: focused.id).isTagged)
                #expect(try await workspace.metadata.read(focused.sidecar).metadata.iptc[.photoMechanicTag] == .text("True"))
                #expect((workspace.marksStore.entry(for: other.id).isTagged == true) == (mode == .grid))
                #expect(tab.selection == [focused.id, other.id])
                #expect(workspace.handleReviewShortcut(tag, surfaceMode: mode))
                await workspace.metadataSaves.drainWrites()
                #expect(!workspace.marksStore.entry(for: focused.id).isTagged)
                #expect(try await workspace.metadata.read(focused.sidecar).metadata.iptc[.photoMechanicTag] == .text("False"))
                #expect(workspace.marksStore.entry(for: other.id).isTagged != true)
            }
        }
    }

    @Test func photoMechanicFilterKeysDropHiddenSelectionsOnEverySurface() async throws {
        try await withReview { workspace, tab, captures in
            let chosen = captures[1]
            let tagged = captures[0]
            let other = captures[2]
            let unrated = captures[3]
            workspace.marksStore.replaceLocalMarks([tagged.id: LocalMark(picked: true)])
            workspace.marksStore.mergeRatings([tagged.id: 5, chosen.id: 2, other.id: 4, unrated.id: 0])
            workspace.marksStore.setLabel(LocalLabel.trash.reviewLabel, for: tagged.id)
            workspace.marksStore.setLabel(LocalLabel.none.reviewLabel, for: chosen.id)
            workspace.marksStore.setLabel(LocalLabel.red.reviewLabel, for: other.id)
            workspace.marksStore.setLabel(KnownLabel(portable: nil), for: unrated.id)
            tab.replaceCaptures(captures, complete: true, marks: workspace.marksStore.localSnapshot, ratings: workspace.ratings,
                                labels: workspace.reviewLabels)
            let all = try functionKey(1)
            let selected = try functionKey(2)
            let taggedOnly = try functionKey(3)
            let untagged = try functionKey(4)
            let fourStars = try functionKey(4, modifiers: [.command, .shift])
            let trash = try functionKey(8, modifiers: [.command, .control])
            let noColor = try functionKey(9, modifiers: [.command, .control])
            let unmatched = try functionKey(1, modifiers: [.command, .option])

            for mode in [ReviewMode.grid, .preview, .compare] {
                tab.choose(chosen.id, extending: false, toggling: false)
                #expect(workspace.handleReviewShortcut(selected, surfaceMode: mode))
                #expect(tab.scope == .selected)
                #expect(tab.visible == [chosen])
                #expect(workspace.handleReviewShortcut(taggedOnly, surfaceMode: mode))
                #expect(tab.scope == .picks)
                #expect(tab.visible == [tagged])
                #expect(workspace.handleReviewShortcut(untagged, surfaceMode: mode))
                #expect(tab.scope == .untagged)
                #expect(tab.visible == Array(captures.dropFirst()))
                #expect(workspace.handleReviewShortcut(all, surfaceMode: mode))
                #expect(tab.scope == .all)
                #expect(tab.visible == captures)
                #expect(workspace.handleReviewShortcut(fourStars, surfaceMode: mode))
                #expect(tab.enabledRatings == ReviewTab.allRatings.subtracting([4]))
                #expect(tab.visible == [tagged, chosen, unrated])
                #expect(workspace.handleReviewShortcut(trash, surfaceMode: mode))
                #expect(tab.enabledColors == ReviewTab.allColors.subtracting([.trash]))
                #expect(tab.visible == [chosen, unrated])
                #expect(workspace.handleReviewShortcut(noColor, surfaceMode: mode))
                #expect(tab.enabledColors == ReviewTab.allColors.subtracting([.trash, .none]))
                #expect(tab.visible.isEmpty)
                #expect(workspace.handleReviewShortcut(fourStars, surfaceMode: mode))
                #expect(tab.enabledRatings == ReviewTab.allRatings)
                #expect(tab.visible == [other])
                #expect(workspace.handleReviewShortcut(noColor, surfaceMode: mode))
                #expect(tab.enabledColors == ReviewTab.allColors.subtracting([.trash]))
                #expect(tab.visible == [chosen, other, unrated])
                #expect(tab.selection.isEmpty)
                #expect(!workspace.handleReviewShortcut(unmatched, surfaceMode: mode))
                workspace.clearReviewFilters(in: tab)
            }
        }
    }

    @Test func photoMechanicMarkKeysWriteOnlyTheCurrentCaptureAndKeepItsFilterSettings() async throws {
        try await withReview { workspace, tab, captures in
            workspace.preferences.autoAdvance = false
            workspace.preferences.metadataWriteMode = .sidecar
            tab.replaceCaptures(captures, complete: true, marks: [:], ratings: [:])
            let target = captures[1]
            let fiveStars = try keyEvent(23, characters: "5")
            let trash = try keyEvent(28, characters: "8", modifiers: .command)
            let clearColor = try keyEvent(29, characters: "0", modifiers: .command)
            let clearRating = try keyEvent(29, characters: "0")
            for mode in [ReviewMode.grid, .preview] {
                tab.choose(target.id, extending: false, toggling: false)
                let preview = mode == .preview ? try makePresentedPreviewWindow(workspace, tab: tab, capture: target) : nil
                defer { preview?.contentView = nil }
                #expect(workspace.handleReviewShortcut(fiveStars, surfaceMode: mode))
                await workspace.metadataSaves.write(for: target.id)?.value
                #expect(try await workspace.metadata.read(target.sidecar).metadata.rating == 5)
                #expect(workspace.handleReviewShortcut(trash, surfaceMode: mode))
                await workspace.metadataSaves.write(for: target.id)?.value
                #expect(try await workspace.metadata.read(target.sidecar).metadata.label == "Trash")
                #expect(workspace.handleReviewShortcut(clearColor, surfaceMode: mode))
                await workspace.metadataSaves.write(for: target.id)?.value
                #expect(try await workspace.metadata.read(target.sidecar).metadata.label == nil)
                #expect(workspace.handleReviewShortcut(clearRating, surfaceMode: mode))
                await workspace.metadataSaves.write(for: target.id)?.value
                #expect(try await workspace.metadata.read(target.sidecar).metadata.rating == 0)
                #expect(tab.enabledRatings == ReviewTab.allRatings)
                #expect(tab.enabledColors == ReviewTab.allColors)
            }
            for capture in captures where capture.id != target.id {
                #expect(!FileManager.default.fileExists(atPath: capture.sidecar.path))
            }
        }
    }

    @Test func taggingWhileShowingUntaggedRemovesTheFrameAndAdvances() async throws {
        try await withReview { workspace, tab, captures in
            tab.replaceCaptures(captures, complete: true, marks: [:], ratings: [:])
            let target = captures[1]
            tab.choose(target.id, extending: false, toggling: false)
            let preview = try makePresentedPreviewWindow(workspace, tab: tab, capture: target)
            defer { preview.contentView = nil }
            let untagged = try functionKey(4)
            let tag = try keyEvent(17, characters: "t")
            #expect(workspace.handleReviewShortcut(untagged, surfaceMode: .preview))
            #expect(workspace.handleReviewShortcut(tag, surfaceMode: .preview))
            await workspace.metadataSaves.drainWrites()
            #expect(workspace.marksStore.entry(for: target.id).isTagged)
            #expect(tab.visible == captures.filter { $0.id != target.id })
            #expect(tab.focused == captures[2])
        }
    }

    @Test func batchUnpickMovesFocusAndDropsTheFilteredPhotos() async throws {
        try await withReview { workspace, tab, captures in
            let first = captures[0]
            let focused = captures[1]
            let alsoSelected = captures[2]
            let next = captures[3]
            showPicks(in: workspace, tab: tab, captures: captures)
            tab.choose(focused.id, extending: false, toggling: false)
            tab.choose(alsoSelected.id, extending: true, toggling: false)
            tab.focus = focused.id

            workspace.setPickedForSelection(false)
            await workspace.metadataSaves.drainWrites()

            #expect(tab.visible == [first, next])
            #expect(tab.focused == next)
            #expect(tab.selection.isEmpty)
            #expect(workspace.currentSelection.isEmpty)
        }
    }

    @Test func filteredUnpickInCompareSkipsThePinnedFrameAndFindsThePredecessor() async throws {
        try await withReview { workspace, tab, captures in
            let preceding = captures[1]
            let focused = captures[2]
            let reference = captures[3]
            tab.mode = .compare
            showPicks(in: workspace, tab: tab, captures: captures)
            tab.reference = reference.id
            tab.choose(focused.id, extending: false, toggling: false)
            let preview = try makePresentedPreviewWindow(workspace, tab: tab, capture: focused)
            defer { preview.contentView = nil }

            let untag = try keyEvent(17, characters: "t")
            #expect(workspace.handleReviewShortcut(untag, surfaceMode: .compare))

            await workspace.metadataSaves.drainWrites()
            #expect(tab.visible == [captures[0], preceding, reference])
            #expect(tab.focused == preceding)
            #expect(tab.pinned == reference)
            #expect(tab.selection.isEmpty)
        }
    }

    @Test(arguments: [ReviewMode.preview, .compare])
    func markingTheDisplayedPhotoOutsideTheBatchKeepsTheBatch(_ mode: ReviewMode) async throws {
        try await withReview { workspace, tab, photos in
            workspace.preferences.autoAdvance = false
            workspace.preferences.metadataWriteMode = .sidecar
            tab.replaceCaptures(photos, complete: true, marks: [:], ratings: [:])
            tab.mode = mode
            let current = photos[1]
            let batch: Set<String> = [photos[0].id, photos[2].id]
            tab.selection = batch
            tab.focus = current.id
            if mode == .compare { tab.reference = photos[0].id }
            let preview = try makePresentedPreviewWindow(workspace, tab: tab, capture: current)
            defer { preview.contentView = nil }

            let tag = try keyEvent(17, characters: "t")
            let rate = try keyEvent(21, characters: "4")
            #expect(workspace.handleReviewShortcut(tag, surfaceMode: mode))
            await workspace.metadataSaves.drainWrites()
            #expect(workspace.reviewCommandAction(.toggleTag, surfaceMode: mode).isChecked)
            #expect(!workspace.reviewCommandAction(.toggleTag, surfaceMode: .grid).isChecked)
            #expect(workspace.handleReviewShortcut(rate, surfaceMode: mode))
            await workspace.metadataSaves.write(for: current.id)?.value
            #expect(workspace.reviewCommandAction(.rate4, surfaceMode: mode).isChecked)
            #expect(!workspace.reviewCommandAction(.rate4, surfaceMode: .grid).isChecked)
            // Publishing the rating added a sidecar to the displayed capture.
            let refreshed = try #require(tab.focused(in: mode))
            let menu = PhotoContextActions(workspace: workspace, tab: tab, capture: refreshed)
            menu.perform(.colorBlue)
            await workspace.metadataSaves.write(for: current.id)?.value
            #expect(workspace.reviewCommandAction(.colorBlue, surfaceMode: mode).isChecked)
            let saved = try await workspace.metadata.read(current.sidecar)
            #expect(saved.metadata.rating == 4)
            #expect(saved.metadata.label == LocalLabel.blue.title)
            #expect(tab.selection == batch)

            workspace.runReviewHistory(.undo)
            await workspace.reviewUndoTask?.value
            let undone = try await workspace.metadata.read(current.sidecar)
            #expect(undone.metadata.label != LocalLabel.blue.title)
            #expect(undone.metadata.rating == 4)
            #expect(tab.selection == batch)
            workspace.markButtonAction(.rate4, for: try #require(tab.focused(in: mode)), in: mode).perform()
            await workspace.metadataSaves.write(for: current.id)?.value
            #expect(try await workspace.metadata.read(current.sidecar).metadata.rating == 0)
            for other in photos where other != current {
                #expect(!FileManager.default.fileExists(atPath: other.sidecar.path))
                #expect(workspace.marksStore.entry(for: other.id).localMark?.picked != true)
            }
        }
    }

    @Test func previewMarksWithoutASelectionAndIgnoresAnObsoleteCommand() async throws {
        try await withReview { workspace, tab, photos in
            workspace.preferences.autoAdvance = false
            tab.replaceCaptures(photos, complete: true, marks: [:], ratings: [:])
            tab.selection = []
            tab.focus = photos[0].id
            let preview = try makePresentedPreviewWindow(workspace, tab: tab, capture: photos[0])
            defer { preview.contentView = nil }
            let old = workspace.reviewCommandAction(.rate5, surfaceMode: .preview)
            #expect(old.isEnabled)
            #expect(workspace.reviewCommandAction(.rate5, surfaceMode: .grid).isEnabled)
            workspace.reviewCommandAction(.toggleTag, surfaceMode: .preview).perform()
            await workspace.metadataSaves.drainWrites()
            #expect(workspace.marksStore.entry(for: photos[0].id).isTagged)
            #expect(tab.selection.isEmpty)
            tab.focus = photos[1].id
            let presentation = PreviewPresentationDriver(workspace: workspace, window: preview)
            presentation.stage(PreviewMarkTarget(tab: tab, capture: photos[1]))
            presentation.acknowledge(at: CACurrentMediaTime())
            old.perform()
            #expect(!workspace.metadataSaves.hasWork)
        }
    }

    @Test(arguments: [false, true])
    func consecutivePreviewRatingsAdvanceBeforeTheSaveTasksStart(keepingBatch: Bool) async throws {
        try await withReview { workspace, tab, captures in
            workspace.preferences.autoAdvance = true
            workspace.preferences.metadataWriteMode = .sidecar
            tab.replaceCaptures(captures, complete: true, marks: workspace.marksStore.localSnapshot, ratings: workspace.ratings)
            tab.choose(captures[0].id, extending: false, toggling: false)
            let batch: Set<String> = [captures[0].id, captures[3].id]
            if keepingBatch { tab.selection = batch }

            workspace.rate(2, surfaceMode: .preview)
            #expect(tab.focused?.id == captures[1].id)
            workspace.rate(4, surfaceMode: .preview)
            #expect(tab.focused?.id == captures[2].id)
            #expect(workspace.marksStore.entry(for: captures[0].id).queuedRating != nil)
            #expect(workspace.marksStore.entry(for: captures[1].id).queuedRating != nil)

            let flushed = try #require(workspace.flushPendingSaves())
            #expect(await flushed.value)
            #expect(try await workspace.metadata.read(captures[0].sidecar).metadata.rating == 2)
            #expect(try await workspace.metadata.read(captures[1].sidecar).metadata.rating == 4)
            #expect(!FileManager.default.fileExists(atPath: captures[3].sidecar.path))
            if keepingBatch { #expect(tab.selection == batch) }
        }
    }

    @Test(arguments: [ReviewMode.preview, .compare])
    func previewControlsSharePresentationReadinessAcrossAllMarkRoutes(mode: ReviewMode) async throws {
        try await withReview { workspace, tab, photos in
            workspace.preferences.metadataWriteMode = .sidecar
            tab.replaceCaptures(photos, complete: true, marks: [:], ratings: [:])
            tab.mode = mode
            tab.focus = photos[1].id
            if mode == .compare { tab.reference = photos[0].id }
            let window = NSWindow()
            let driver = PreviewPresentationDriver(workspace: workspace, window: window)
            workspace.windowRouter.register(window, as: .preview)
            driver.stage(PreviewMarkTarget(tab: tab, capture: photos[1]))

            @MainActor func actions() throws -> [ReviewCommandAction] {
                let menu = PhotoContextActions(workspace: workspace, tab: tab, capture: photos[1])
                let item = try #require(menu.entries.compactMap { entry -> PhotoContextActions.Item? in
                    if case .item(let item) = entry, item.action == .toggleTag { return item }
                    return nil
                }.first)
                return [item.command, workspace.markButtonAction(.toggleTag, for: photos[1], in: mode),
                        workspace.reviewCommandAction(.toggleTag, surfaceMode: mode),
                        workspace.paletteAction(.init(command: .toggleTag, alias: nil), surfaceMode: mode)]
            }
            let loading = try actions()
            #expect(loading.allSatisfy { !$0.isEnabled && $0.disabledReason != nil })
            #expect(Set(loading.compactMap(\.disabledReason)).count == 1)
            driver.acknowledge(at: CACurrentMediaTime())
            let ready = try actions()
            #expect(ready.allSatisfy { $0.isEnabled })
            #expect(!workspace.markButtonAction(.toggleTag, for: photos[0], in: mode).isEnabled)
            tab.focus = photos[2].id
            for command in ready { command.perform() }
            #expect(!workspace.metadataSaves.hasWork)
        }
    }

    @Test func previewMarksWaitForTheCurrentPhotoAndNeverQueueAnEarlyKey() async throws {
        try await withReview { workspace, tab, captures in
            workspace.preferences.metadataWriteMode = .sidecar
            tab.replaceCaptures(captures, complete: true, marks: [:], ratings: [:])
            tab.choose(captures[0].id, extending: false, toggling: false)
            let window = NSWindow(contentRect: .zero, styleMask: .titled, backing: .buffered, defer: false)
            let presentation = PreviewPresentationDriver(workspace: workspace, window: window)
            window.contentView = NSView()
            defer { window.contentView = nil }
            workspace.windowRouter.register(window, as: .preview)
            let rateTwo = try keyEvent(19, characters: "2")
            let rateFour = try keyEvent(21, characters: "4")
            let tag = try keyEvent(17, characters: "t")

            presentation.stage(PreviewMarkTarget(tab: tab, capture: captures[0]))
            #expect(workspace.handleReviewShortcut(rateTwo, surfaceMode: .preview))
            #expect(!workspace.metadataSaves.hasWork)
            #expect(workspace.previewMarkNotice != nil)
            #expect(workspace.notice == nil)
            presentation.acknowledge(at: CACurrentMediaTime())
            #expect(workspace.handleReviewShortcut(rateTwo, surfaceMode: .preview))
            #expect(tab.focus == captures[1].id)
            #expect(workspace.previewMarkNotice == nil)

            let previousFrame = CACurrentMediaTime()
            presentation.stage(PreviewMarkTarget(tab: tab, capture: captures[1]))
            presentation.acknowledge(at: previousFrame)
            #expect(workspace.handleReviewShortcut(rateFour, surfaceMode: .preview))
            #expect(workspace.handleReviewShortcut(tag, surfaceMode: .preview))
            #expect(workspace.marksStore.entry(for: captures[1].id).queuedRating == nil)
            #expect(workspace.marksStore.localSnapshot[captures[1].id]?.picked != true)
            #expect(tab.focus == captures[1].id)
            presentation.acknowledge(at: CACurrentMediaTime())
            #expect(workspace.marksStore.entry(for: captures[1].id).queuedRating == nil)
            #expect(workspace.handleReviewShortcut(rateFour, surfaceMode: .preview))
            #expect(tab.focus == captures[2].id)

            let flushed = try #require(workspace.flushPendingSaves())
            #expect(await flushed.value)
            #expect(try await workspace.metadata.read(captures[0].sidecar).metadata.rating == 2)
            #expect(try await workspace.metadata.read(captures[1].sidecar).metadata.rating == 4)
            #expect(!FileManager.default.fileExists(atPath: captures[2].sidecar.path))
        }
    }

    @Test func nativePreviewCloseRevealsTheLastPresentedPhotoWhileTheNextLoads() async throws {
        try await withReview { workspace, tab, captures in
            tab.replaceCaptures(captures, complete: true, marks: [:], ratings: [:])
            tab.choose(captures[0].id, extending: false, toggling: false)
            let contactSheet = NSWindow(contentRect: .zero, styleMask: .titled, backing: .buffered, defer: false)
            let preview = try makePresentedPreviewWindow(workspace, tab: tab, capture: captures[0])
            let presentation = workspace.previewPresentation
            defer { preview.contentView = nil }
            workspace.windowRouter.register(contactSheet, as: .contactSheet)
            workspace.moveFocus(by: 1, surfaceMode: .preview)
            #expect(tab.focus == captures[1].id)
            presentation.reset()
            workspace.reviewWindowDidClose(.preview)
            #expect(tab.mode == .grid)
            #expect(tab.focus == captures[0].id)
            #expect(tab.contactSheetReveal?.captureID == captures[0].id)
            #expect(workspace.lastPresentedPreviewTarget == nil)
            withExtendedLifetime(contactSheet) {}
        }
    }

    @Test func reusedPreviewWindowRestoresItsShortcutsAndRequiresFreshPresentation() async throws {
        try await withReview { workspace, tab, captures in
            tab.replaceCaptures(captures, complete: true, marks: [:], ratings: [:])
            let capture = captures[0]
            let window = NSWindow()
            let unrelated = NSWindow()
            let root = NSView()
            let registration = ReviewWindowRegistration.RegistrationView()
            registration.workspace = workspace
            registration.role = .preview
            let presentation = PreviewPresentationDriver(workspace: workspace, window: window)
            root.addSubview(registration)
            window.contentView = root
            defer { window.contentView = nil }
            tab.choose(capture.id, extending: false, toggling: false)
            presentation.stage(PreviewMarkTarget(tab: tab, capture: capture))
            presentation.acknowledge(at: CACurrentMediaTime())
            #expect(workspace.previewWindow === window)
            #expect(workspace.previewPresentation.readyTarget != nil)

            workspace.reviewWindowDidClose(.preview)
            NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: unrelated)
            #expect(workspace.previewWindow == nil)
            #expect(workspace.previewPresentation.readyTarget == nil)

            tab.mode = .preview
            NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
            #expect(workspace.previewWindow === window)
            #expect(workspace.permitsReviewShortcuts(in: window, surfaceMode: .preview))
            presentation.stage(PreviewMarkTarget(tab: tab, capture: capture))
            #expect(workspace.previewPresentation.readyTarget == nil)
            presentation.acknowledge(at: CACurrentMediaTime())
            #expect(workspace.permitsPreviewMark(in: .preview, for: capture))
            withExtendedLifetime(unrelated) {}
        }
    }

    @Test func previewPresentationDoesNotAuthorizeAnImageReplacedAtTheSamePath() async throws {
        try await withReview { workspace, tab, captures in
            let original = captures[0]
            tab.replaceCaptures(captures, complete: true, marks: [:], ratings: [:])
            tab.choose(original.id, extending: false, toggling: false)
            let preview = try makePresentedPreviewWindow(workspace, tab: tab, capture: original)
            defer { preview.contentView = nil }
            try Data([2, 3]).write(to: original.primary.url, options: .atomic)
            for try await batch in PhotoLibrary.scan(tab.lease.url) where batch.isComplete {
                tab.replaceCaptures(batch.captures, complete: true, marks: [:], ratings: [:])
            }
            let current = try #require(tab.focused)
            #expect(current.id == original.id)
            #expect(current.primary.revision != original.primary.revision)

            #expect(workspace.handleReviewShortcut(try keyEvent(17, characters: "t"), surfaceMode: .preview))
            #expect(workspace.previewMarkNotice != nil)
            #expect(workspace.marksStore.localSnapshot[current.id]?.picked != true)
        }
    }

    enum RatingCase: CaseIterable {
        case middleDowngrade, lastDowngrade, latestCorrection
    }

    @Test(arguments: RatingCase.allCases)
    func verifiedRatingFollowsTheVisibleReviewOrder(_ scenario: RatingCase) async throws {
        try await withReview { workspace, tab, originals in
            for capture in originals {
                let before = try await workspace.metadata.read(capture.sidecar)
                _ = try await workspace.metadata.apply(
                    XMPPatch(rating: .set(5)), to: capture.sidecar, expected: before.version,
                    sourceFiles: capture.files.filter { $0.kind.isImage }
                )
                workspace.marksStore.setRating(5, for: capture.id)
            }
            let captures = try await scanTestCaptures(in: tab.lease.url)
            try #require(captures.map(\.id) == originals.map(\.id))
            tab.enabledRatings = Set(4...5)
            tab.replaceCaptures(captures, complete: true, marks: workspace.marksStore.localSnapshot, ratings: workspace.ratings)
            let focused = captures[scenario == .lastDowngrade ? 3 : 1]
            let expected = captures[2]
            tab.choose(focused.id, extending: false, toggling: false)

            workspace.rate(2)
            #expect(tab.focused == expected)
            if scenario == .latestCorrection {
                workspace.registerReviewMark(.rating(5), for: [focused], in: tab, mode: .preview)
            }
            try #require(workspace.marksStore.entry(for: focused.id).queuedRating != nil)
            let deadline = ContinuousClock.now + .seconds(5)
            while workspace.marksStore.entry(for: focused.id).queuedRating != nil, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            try #require(workspace.marksStore.entry(for: focused.id).queuedRating == nil)

            let saved = try await workspace.metadata.read(focused.sidecar)
            let expectedRating = scenario == .latestCorrection ? 5 : 2
            #expect(saved.metadata.rating == expectedRating)
            #expect(workspace.ratings[focused.id] == expectedRating)
            let verified = try await scanTestCaptures(in: tab.lease.url)
            #expect(verified.map(\.id) == captures.map(\.id))
            #expect(tab.visible == (scenario == .latestCorrection ? verified : verified.filter { $0.id != focused.id }))
            #expect(tab.focused == expected)
            #expect(tab.selection.isEmpty)
        }
    }

    private func makeTestEditor(in parent: URL) throws -> URL {
        let editor = parent.appending(path: "Editor File.app", directoryHint: .isDirectory)
        let contents = editor.appending(path: "Contents", directoryHint: .isDirectory)
        let executable = contents.appending(path: "MacOS/TestEditor", directoryHint: .notDirectory)
        try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        let info = ["CFBundleIdentifier": "test.frame-review.editor", "CFBundlePackageType": "APPL",
                    "CFBundleName": "Editor Bundle", "CFBundleDisplayName": "Review Editor", "CFBundleExecutable": "TestEditor"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: contents.appending(path: "Info.plist"))
        return editor
    }

    private func showPicks(in workspace: Workspace, tab: ReviewTab, captures: [PhotoCapture]) {
        workspace.marksStore.replaceLocalMarks(Dictionary(uniqueKeysWithValues: captures.map { ($0.id, LocalMark(picked: true)) }))
        tab.scope = .picks
        tab.replaceCaptures(captures, complete: true, marks: workspace.marksStore.localSnapshot, ratings: workspace.ratings)
    }

    private func functionKey(_ number: Int, modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
        let character = try #require(UnicodeScalar(Int(NSF1FunctionKey) + number - 1))
        return try keyEvent(122, characters: String(character), modifiers: modifiers.union(.function))
    }

    private func keyEvent(
        _ code: UInt16, characters: String, modifiers: NSEvent.ModifierFlags = []
    ) throws -> NSEvent {
        try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
            windowNumber: 0, context: nil, characters: characters, charactersIgnoringModifiers: characters,
            isARepeat: false, keyCode: code
        ))
    }

    private func withReview(
        files: [String] = ["A.JPG", "B.JPG", "C.JPG", "D.JPG"],
        _ body: (Workspace, ReviewTab, [PhotoCapture]) async throws -> Void
    ) async throws {
        let manager = FileManager.default
        let root = testPrivateDirectory
            .appending(path: "frame-review-mark-navigation-" + UUID().uuidString, directoryHint: .isDirectory)
        let photos = root.appending(path: "Photos", directoryHint: .isDirectory)
        try manager.createDirectory(at: photos, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        for name in files {
            try Data([1]).write(to: photos.appending(path: name))
        }
        let workspace = testWorkspace(supportDirectory: root.appending(path: "Support", directoryHint: .isDirectory))
        workspace.preferences.autoAdvance = true
        workspace.preferences.metadataWriteMode = .sidecar
        workspace.preferences.metadataReadOrder = .sidecarRAWJPEG
        workspace.transferWorkflow.reservations = [:]
        let tab = ReviewTab(lease: FolderLease(photos))
        workspace.folderTabs.append(tab)
        workspace.folderTabs.activate(tab.id)
        tab.isLoading = false
        tab.mode = .preview
        defer { workspace.close(tab) }
        var captures: [PhotoCapture] = []
        for try await batch in PhotoLibrary.scan(tab.lease.url) where batch.isComplete { captures = batch.captures }
        try #require(captures.count == 4)

        try await body(workspace, tab, captures)
        await workspace.metadataSaves.drainWrites()
        await workspace.writeTask?.value
        await workspace.focusedMetadataTask?.value
    }
}

@MainActor
func makePresentedPreviewWindow(_ workspace: Workspace, tab: ReviewTab, capture: PhotoCapture) throws -> NSWindow {
    let window = NSWindow(contentRect: .zero, styleMask: .titled, backing: .buffered, defer: false)
    window.contentView = NSView()
    workspace.windowRouter.register(window, as: .preview)
    let presentation = PreviewPresentationDriver(workspace: workspace, window: window)
    presentation.stage(PreviewMarkTarget(tab: tab, capture: capture))
    presentation.acknowledge(at: CACurrentMediaTime())
    return window
}

private func previewMarkTestImage() throws -> CGImage {
    let context = try #require(CGContext(
        data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
    ))
    return try #require(context.makeImage())
}

@MainActor
private final class PreviewPresentationDriver {
    let workspace: Workspace
    let window: NSWindow
    let owner = UUID()
    var generation = UUID()
    init(workspace: Workspace, window: NSWindow) { self.workspace = workspace; self.window = window }
    func stage(_ target: PreviewMarkTarget?) {
        workspace.previewPresentation.isActive = true
        generation = workspace.previewPresentation.submit(target, image: try? previewMarkTestImage(), owner: owner, window: window)
    }
    func acknowledge(at timestamp: CFTimeInterval) {
        if let target = workspace.previewPresentation.acknowledge(owner: owner, generation: generation, at: timestamp) {
            workspace.lastPresentedPreviewTarget = target
        }
    }
}

// Worker tests can await completion without presenting a Preview window.
extension Workspace {
    func toggleReviewTag(surfaceMode: ReviewMode) {
        reviewCommandAction(.toggleTag, surfaceMode: surfaceMode).perform()
    }

    func setPickedForSelection(_ picked: Bool, surfaceMode: ReviewMode? = nil) {
        guard let tab = activeTab else { return }
        let mode = surfaceMode ?? activeReviewMode
        setPicked(picked, for: tab.selectedCaptures(in: mode), in: tab, surfaceMode: mode)
    }

    @discardableResult
    func setLabel(_ label: LocalLabel, surfaceMode: ReviewMode? = nil) -> Task<Void, Never>? {
        submitReviewMark(.label(label), surfaceMode: surfaceMode)
    }

    @discardableResult
    func rate(_ number: Int, surfaceMode: ReviewMode? = nil) -> Task<Void, Never>? {
        submitReviewMark(.rating(number), surfaceMode: surfaceMode)
    }

    private func submitReviewMark(_ value: ReviewMarkValue, surfaceMode: ReviewMode?) -> Task<Void, Never>? {
        guard let tab = activeTab else { return nil }
        let mode = surfaceMode ?? (tab.mode == .survey ? activeReviewMode : tab.mode)
        return registerReviewMark(value, for: tab.editingTargets(in: mode), in: tab, mode: mode)
    }
}
