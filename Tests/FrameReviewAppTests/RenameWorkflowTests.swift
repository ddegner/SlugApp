import AppKit
import Foundation
import ImageIO
import UniformTypeIdentifiers
@testable import FrameReviewCore
import os
import SwiftUI
import Testing
@testable import FrameReviewApp

@MainActor
struct RenameWorkflowTests {
    @Test(arguments: ["clipboard", "internal", "finder"])
    func delayedRenameDistinguishesPhotoCommandsFromExplicitPaths(route: String) async throws {
        let gate = WriteGate()
        let fixture = try RenameFixture(transferFault: { _, checkpoint in
            if case .beforePublish = checkpoint { try gate.pause() }
        })
        defer { gate.resumeAll(); fixture.remove() }
        let original = try fixture.photo("A.NEF")
        let output = fixture.root.appending(path: "Copies", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let workspace = fixture.workspace
        _ = workspace.access.authorize(fixture.root)
        let tab = await fixture.open()
        let photo = try #require(tab.captures.first)
        let drag = workspace.freezePhotoDrag([photo], lease: tab.lease)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        try #require(board.writeObjects([original as NSURL]))
        let rename = try #require(workspace.renamePhotoInline(photo, stem: "New", in: tab))
        try await gate.waitUntilEntered()
        let copying: Task<Bool, Never>?
        if route == "clipboard" {
            copying = workspace.copyToClipboard([photo], board: board)
            try #require(copying != nil)
        } else {
            copying = nil
            if route == "internal" {
                try #require(workspace.receivePhotoDrop(drag, into: PhotoDropDestination(output, workspace: workspace), move: false))
            } else {
                try #require(workspace.receivePhotoDrop(board, into: output, opensFolders: false, move: false))
            }
        }
        let drop = workspace.dropJobStatus?.id
        gate.resumeAll()
        await rename.value
        await workspace.transferTask?.value
        await workspace.dropTransferTask?.value
        if let copying {
            #expect(await copying.value)
            #expect(board.string(forType: .string) == "New.NEF")
        } else if route == "internal" {
            #expect(try Data(contentsOf: output.appending(path: "New.NEF")) == Data([1]))
        } else {
            #expect(workspace.jobOutcomes.first { $0.id == drop }?.phase == .failed)
            #expect(try FileManager.default.contentsOfDirectory(atPath: output.path).isEmpty)
        }
        #expect(drag.captures.first?.filename == "New.NEF")
        #expect(workspace.metadataSaves.fileCommands.isEmpty)
    }

    @Test(arguments: ["same", "other", "stop", "original"])
    func queuedInlineRenameKeepsItsTargetAndStopRequest(route: String) async throws {
        let gate = WriteGate()
        let fixture = try RenameFixture(transferFault: { _, checkpoint in
            if case .beforePublish = checkpoint { try gate.pause() }
        })
        defer { gate.resumeAll(); fixture.remove() }
        _ = try fixture.photo("A.NEF")
        _ = try fixture.photo("B.NEF")
        let workspace = fixture.workspace
        let tab = await fixture.open()
        workspace.preferences.metadataWriteMode = .sidecar
        let first = try #require(tab.captures.first { $0.filename == "A.NEF" })
        let other = try #require(tab.captures.first { $0.filename == "B.NEF" })
        let target = route == "other" ? other : first
        let stem = route == "original" ? "A" : "Two"
        let one = try #require(workspace.renamePhotoInline(first, stem: "One", in: tab))
        await one.value
        try await gate.waitUntilEntered()
        let two = try #require(workspace.renamePhotoInline(target, stem: stem, in: tab))
        #expect(workspace.displayFilename(for: target) == "\(stem).NEF")
        let rating = try #require(workspace.registerReviewMark(.rating(5), for: [target], in: tab, mode: .grid))
        #expect(workspace.marksStore.entry(for: target.id).displayedRating == 5)
        if route == "stop" {
            let pending = try #require(workspace.transferWorkflow.inlinePreparations.last)
            workspace.stopTransfer(id: pending.status.id)
        }
        gate.resumeAll()
        await two.value
        await workspace.transferTask?.value
        await rating.value
        while let scan = tab.scanTask { await scan.value }
        let final = route == "stop" ? "One" : stem
        #expect(tab.captures.contains { $0.filename == final + ".NEF" })
        #expect(try await workspace.metadata.read(fixture.source.appending(path: final + ".xmp")).metadata.rating == 5)
        #expect(workspace.metadataSaves.fileCommands.isEmpty)
        #expect(workspace.transferWorkflow.inlinePreparations.isEmpty)
    }

    @Test(arguments: ["inline", "submit", "review"], ["finish", "fail", "stop"])
    func acceptedRenameShowsItsNameBeforeTheWorkerFinishes(route: String, outcome: String) async throws {
        let gate = WriteGate()
        let refresh = AsyncThrowingStream<FolderScan, any Error>.makeStream()
        defer { refresh.continuation.finish() }
        let fixture = try RenameFixture(folderScanner: { url, previous, observer in
            previous == nil ? PhotoLibrary.scan(url, observe: observer) : refresh.stream
        }, transferFault: { _, checkpoint in
            if case .beforePublish = checkpoint {
                try gate.pause()
                if outcome == "fail" { throw CocoaError(.fileWriteUnknown) }
            }
        })
        defer { gate.resumeAll(); fixture.remove() }
        let source = try fixture.photo("First.NEF")
        _ = try fixture.photo("First.jPeG")
        _ = try fixture.photo("Next.JPG")
        let workspace = fixture.workspace
        let tab = await fixture.open()
        let first = try #require(tab.captures.first { $0.filename == "First.NEF" })
        let next = try #require(tab.captures.first { $0.filename == "Next.JPG" })
        tab.choose(first.id, extending: false, toggling: false)
        let tile = PhotoTile(nibName: nil, bundle: nil)
        func label(_ capture: PhotoCapture) -> String? {
            tile.show(capture: capture, request: nil, selected: true, focused: true,
                      workspace: workspace, lease: tab.lease, tab: tab)
            return tile.thumbnailMetadata?.filename
        }
        #expect(label(first) == "First.NEF")
        let preparation: Task<Void, Never>
        if route == "inline" {
            preparation = try #require(workspace.renamePhotoInline(first, stem: "First_07", in: tab))
        } else {
            workspace.beginRename()
            let draft = try #require(workspace.renameDraft)
            draft.renamePattern = "{original}_{sequence}"
            draft.renameNumber = "07"
            if route == "review" {
                try await #require(workspace.previewTransfer(draft)).value
                #expect(label(first) == "First.NEF")
                preparation = try #require(workspace.commitTransfer(draft))
            } else {
                preparation = try #require(workspace.submitPhotoTransfer(draft))
            }
        }
        #expect(!workspace.hasReviewModal)
        #expect(label(first) == "First_07.NEF")
        #expect(workspace.displayStem(for: first) == "First_07")
        #expect(workspace.photoToolTip(for: first, in: tab).files.map(\.name) == ["First_07.NEF", "First_07.jPeG"])
        try await gate.waitUntilEntered()
        try #require(FileManager.default.fileExists(atPath: source.path))
        #expect(!FileManager.default.fileExists(atPath: fixture.source.appending(path: "First_07.NEF").path))
        workspace.select(next.id)
        #expect(tab.focus == next.id)
        #expect(workspace.displayFilename(for: next) == "Next.JPG")
        #expect(label(first) == "First_07.NEF")
        if outcome == "stop" { workspace.stopTransfer() }
        gate.resumeAll()
        await preparation.value
        await workspace.transferTask?.value
        // A delayed refresh must not flash the pre-command name or hold the edit queue.
        #expect(label(first) == (outcome == "finish" ? "First_07.NEF" : "First.NEF"))
        #expect(workspace.metadataSaves.fileCommands.isEmpty)
        for try await batch in PhotoLibrary.scan(tab.lease.url) { refresh.continuation.yield(batch) }
        refresh.continuation.finish()
        while let scan = tab.scanTask { await scan.value }
        let current = try #require(tab.captures.first { $0.primary.kind == .raw })
        #expect(label(current) == (outcome == "finish" ? "First_07.NEF" : "First.NEF"))
        #expect(workspace.displayFilename(for: current) == current.filename)
        #expect(tab.focus == next.id)
        #expect(tab.selection == [next.id])
        #expect(FileManager.default.fileExists(atPath: source.path) == (outcome != "finish"))
    }

    @Test(arguments: ["inline", "submit", "fail", "case"])
    func captionAndRatingFollowAcceptedRenameWhileAnotherPhotoSaves(route: String) async throws {
        let gate = WriteGate()
        let fixture = try RenameFixture(transferFault: { _, checkpoint in
            if case .beforePublish = checkpoint {
                try gate.pause()
                if route == "fail" { throw CocoaError(.fileWriteUnknown) }
            }
        })
        defer { gate.resumeAll(); fixture.remove() }
        _ = try fixture.photo("Original.NEF")
        _ = try fixture.photo("Other.NEF")
        let workspace = fixture.workspace
        let tab = await fixture.open()
        let photo = try #require(tab.captures.first { $0.filename == "Original.NEF" })
        let other = try #require(tab.captures.first { $0.filename == "Other.NEF" })
        workspace.select(photo.id)
        workspace.preferences.metadataWriteMode = .sidecar
        workspace.loadFocusedMetadata(force: true)
        await workspace.focusedMetadataTask?.value
        try #require(workspace.inspectorDraft(for: photo) != nil)
        let stem = route == "case" ? "ORIGINAL" : "Final01"
        let preparation: Task<Void, Never>
        if route == "submit" {
            workspace.beginRename()
            let draft = try #require(workspace.renameDraft)
            draft.renamePattern = "Final{sequence}"
            draft.renameNumber = "01"
            preparation = try #require(workspace.submitPhotoTransfer(draft))
        } else {
            preparation = try #require(workspace.renamePhotoInline(photo, stem: stem, in: tab))
        }
        try await gate.waitUntilEntered()
        #expect(workspace.displayFilename(for: photo) == stem + ".NEF")
        workspace.updateInspectorMetadata(photo, in: tab, surfaceMode: .grid) { $0.caption = "After rename" }
        #expect(workspace.inspectorDraft(for: photo)?.value.caption == "After rename")
        let last = try #require(workspace.registerReviewMark(.rating(5), for: [photo], in: tab, mode: .grid))
        #expect(workspace.marksStore.entry(for: photo.id).displayedRating == 5)
        let independent = try #require(workspace.registerReviewMark(.rating(2), for: [other], in: tab, mode: .grid))
        await independent.value
        #expect(try await workspace.metadata.read(other.sidecar).metadata.rating == 2)
        #expect(!FileManager.default.fileExists(atPath: photo.sidecar.path))
        let output = fixture.source.appending(path: stem + ".xmp")
        #expect(!FileManager.default.fileExists(atPath: output.path))
        gate.resumeAll()
        await preparation.value
        await workspace.transferTask?.value
        await last.value
        while let scan = tab.scanTask { await scan.value }
        let target = route == "fail" ? photo.sidecar : output
        let saved = try await workspace.metadata.read(target)
        #expect(saved.metadata.caption == "After rename")
        #expect(saved.metadata.rating == 5)
        if route == "case" {
            let names = try FileManager.default.contentsOfDirectory(atPath: fixture.source.path)
            #expect(names.contains("ORIGINAL.xmp"))
        } else {
            #expect(!FileManager.default.fileExists(atPath: (route == "fail" ? output : photo.sidecar).path))
        }
        #expect(workspace.marksStore.pendingIDs.isEmpty)
        #expect(workspace.metadataSaves.fileCommands.isEmpty)
    }

    @Test func auditRenameDevelopedTIFFPreservesUnrelatedRawSelection() async throws {
        let fixture = try RenameFixture()
        defer { fixture.remove() }
        _ = try fixture.photo("Original.NEF")
        _ = try fixture.photo("Original.tif")
        let workspace = fixture.workspace
        let tab = await fixture.open()
        let raw = try #require(tab.captures.first { $0.filename == "Original.NEF" })
        let tiff = try #require(tab.captures.first { $0.filename == "Original.tif" })
        tab.choose(raw.id, extending: false, toggling: false)
        tab.reference = raw.id
        tab.focus = tiff.id
        workspace.marksStore.setLocalMark(LocalMark(picked: true), for: raw.id)
        let request = try #require(workspace.renamePhotoInline(tiff, stem: "Proof", in: tab))
        await request.value
        await workspace.transferTask?.value
        while let scan = tab.scanTask { await scan.value }
        try #require(workspace.currentJob?.isComplete == true)
        let proof = try #require(tab.captures.first { $0.filename == "Proof.tif" })
        #expect(workspace.currentSelection.map(\.filename) == ["Original.NEF"])
        #expect(tab.pinned?.filename == "Original.NEF")
        #expect(tab.focused?.filename == "Proof.tif")
        #expect(workspace.marksStore.entry(for: raw.id).localMark?.picked == true)
        #expect(workspace.marksStore.entry(for: proof.id).localMark?.picked != true)
        for direction in [ReviewHistoryDirection.undo, .redo] {
            workspace.runReviewHistory(direction)
            await workspace.reviewUndoTask?.value
            while let scan = tab.scanTask { await scan.value }
            #expect(workspace.currentSelection.map(\.filename) == ["Original.NEF"])
            #expect(tab.pinned?.filename == "Original.NEF")
            #expect(tab.focused?.filename == (direction == .undo ? "Original.tif" : "Proof.tif"))
            #expect(workspace.marksStore.entry(for: raw.id).localMark?.picked == true)
        }
        await workspace.writeTask?.value
        await workspace.historyTask?.value
    }

    @Test(arguments: ["NEF", "tif"])
    func verifiedRenameFollowsThePhotoWhenDestinationAlreadyHasDevelopedImages(_ ext: String) async throws {
        let fixture = try RenameFixture()
        defer { fixture.remove() }
        let original = "Source.\(ext)"
        let proof = "Proof.\(ext)"
        let neighbor = ext == "NEF" ? "Proof.tif" : "Proof.png"
        _ = try fixture.photo(original)
        _ = try fixture.photo(neighbor)
        if ext == "tif" { _ = try fixture.photo("Proof.jpg") }
        let workspace = fixture.workspace
        let tab = await fixture.open()
        let source = try #require(tab.captures.first { $0.filename == original })
        let other = try #require(tab.captures.first { $0.filename == neighbor })
        tab.choose(source.id, extending: false, toggling: false)
        tab.reference = other.id
        workspace.marksStore.setLocalMark(LocalMark(picked: true), for: source.id)
        try await #require(workspace.renamePhotoInline(source, stem: "Proof", in: tab)).value
        await workspace.transferTask?.value
        try #require(workspace.currentJob?.isComplete == true)
        for direction in [nil, ReviewHistoryDirection.undo, .redo] {
            if let direction {
                workspace.runReviewHistory(direction)
                await workspace.reviewUndoTask?.value
            }
            while let scan = tab.scanTask { await scan.value }
            let expected = direction == .undo ? original : proof
            let photo = try #require(tab.captures.first { $0.filename == expected })
            let pinned = try #require(tab.pinned)
            #expect(pinned.filename == neighbor)
            #expect(tab.selection == [photo.id])
            #expect(tab.focused?.filename == expected)
            #expect(workspace.marksStore.entry(for: photo.id).localMark?.picked == true)
            #expect(workspace.marksStore.entry(for: pinned.id).localMark?.picked != true)
            #expect(tab.visibleArrivals.isEmpty)
        }
        await workspace.writeTask?.value
        await workspace.historyTask?.value
    }

    @Test func templateSubmissionUsesOneNumberPerCaptureAndPreservesCompanions() async throws {
        let fixture = try RenameFixture()
        defer { fixture.remove() }
        for name in ["First.NEF", "First.jPeG", "Next.JPG"] { _ = try fixture.photo(name) }
        let workspace = fixture.workspace
        let sidecar = fixture.source.appending(path: "First.xmp")
        let before = try await workspace.metadata.read(sidecar)
        _ = try await workspace.metadata.apply(XMPPatch(caption: .set("One")), to: sidecar, expected: before.version)
        let tab = await fixture.open()
        tab.selection = Set(tab.captures.map(\.id))
        #expect(workspace.renameSelectionProblem == nil)
        workspace.beginRename()
        let draft = try #require(workspace.renameDraft)
        draft.renamePattern = "{original}_{sequence}_{slug}"
        draft.renameSlug = "Desk"
        draft.renameNumber = "07"
        try await #require(workspace.submitPhotoTransfer(draft)).value
        await workspace.transferTask?.value
        #expect(workspace.dialog == nil)
        #expect(workspace.currentJob?.isComplete == true)
        for name in ["First_07_Desk.NEF", "First_07_Desk.jPeG", "First_07_Desk.xmp", "Next_08_Desk.JPG"] {
            #expect(FileManager.default.fileExists(atPath: fixture.source.appending(path: name).path))
        }
        #expect(workspace.saved.renamePattern == draft.renamePattern)
        #expect(workspace.currentJob?.id == draft.id)
        #expect(workspace.reviewUndoHistory.next(.undo)?.id == draft.id)
    }

    @Test func batchFailureRetainsPublishedRenamesAndSignalsOnce() async throws {
        let refresh = AsyncThrowingStream<FolderScan, any Error>.makeStream()
        defer { refresh.continuation.finish() }
        let fixture = try RenameFixture(folderScanner: { url, previous, observer in
            previous == nil ? PhotoLibrary.scan(url, observe: observer) : refresh.stream
        }, transferFault: { item, checkpoint in
            if case .afterPublish = checkpoint, item.group == 1 { throw CocoaError(.fileWriteUnknown) }
        })
        defer { fixture.remove() }
        let files = try ["First.JPG", "Next.JPG", "Third.JPG"].map(fixture.photo)
        let workspace = fixture.workspace
        let tab = await fixture.open()
        tab.selection = Set(tab.captures.map(\.id))
        var sounds = 0
        workspace.reviewActivity.failureSound = { sounds += 1 }
        workspace.beginRename()
        let draft = try #require(workspace.renameDraft)
        draft.renamePattern = "{sequence}_Desk"
        try await #require(workspace.submitPhotoTransfer(draft)).value
        await workspace.transferTask?.value
        let job = try #require(workspace.currentJob)
        #expect(!job.isComplete && !job.wasReversed)
        #expect(job.items.map(\.status) == [.complete, .failed, .pending])
        for (index, file) in files.enumerated() {
            let item = job.items[index]
            let expected = item.outcome == .verified ? item.destination : item.source
            #expect(workspace.displayFilename(for: tab.captures[index]) == expected.lastPathComponent)
            #expect(FileManager.default.fileExists(atPath: file.path) == (index == 2))
            #expect(FileManager.default.fileExists(atPath: job.items[index].destination.path) == (index < 2))
        }
        for try await batch in PhotoLibrary.scan(tab.lease.url) { refresh.continuation.yield(batch) }
        refresh.continuation.finish()
        while let scan = tab.scanTask { await scan.value }
        let actual = Set(job.items.prefix(2).map { $0.destination.lastPathComponent } + ["Third.JPG"])
        #expect(Set(tab.captures.map { workspace.displayFilename(for: $0) }) == actual)
        #expect(sounds == 1 && workspace.reviewActivity.issueCount == 1)
        #expect(try await workspace.operations?.unfinishedJobs(kind: .rename).isEmpty == true)
    }

    @Test(arguments: [ReviewWindow.contactSheet, .preview])
    func toolbarDoubleClickFocusesImmediatelyAndReturnRenamesOnDisk(role: ReviewWindow) async throws {
        let fixture = try RenameFixture()
        defer { fixture.remove() }
        let original = try fixture.rendering("Original.JPG", type: .jpeg)
        let bytes = try Data(contentsOf: original)
        let tab = await fixture.open()
        tab.choose(tab.captures[0].id, extending: false, toggling: false)
        tab.mode = role == .preview ? .preview : .grid
        _ = fixture.workspace.access.authorize(fixture.root)
        let content = role == .contactSheet ? AnyView(WorkspaceView(workspace: fixture.workspace))
            : AnyView(PreviewWindowView(workspace: fixture.workspace))
        let host = NSHostingController(rootView: content)
        host.sceneBridgingOptions = [.toolbars]
        let window = NSWindow(contentViewController: host)
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 1200, height: 600))
        window.setFrameOrigin(NSPoint(x: -2200, y: -2200))
        (role == .preview ? ReviewToolbarLayout.compact : .standard).apply(to: window)
        if role == .preview { fixture.workspace.windowRouter.register(window, as: .preview) }
        else { fixture.workspace.windowRouter.register(window, as: .contactSheet) }
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        for _ in 0..<20 where window.toolbar?.items.contains(where: { $0.itemIdentifier == role.toolbarTitleIdentifier }) != true {
            try await Task.sleep(for: .milliseconds(25))
        }
        let toolbar = try #require(window.toolbar)
        toolbar.isVisible = true
        let title = try #require(toolbar.items.first { $0.itemIdentifier == role.toolbarTitleIdentifier }?.view)
        window.contentView?.superview?.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        // Finish the window's initial sidebar focus before simulating a user's double-click.
        try await Task.sleep(for: .milliseconds(100))
        for count in 1...2 {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try #require(NSEvent.mouseEvent(
                    with: type, location: title.convert(NSPoint(x: title.bounds.midX, y: title.bounds.midY), to: nil),
                    modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: count, clickCount: count, pressure: 1
                ))
                window.sendEvent(event)
            }
        }
        try await Task.sleep(for: .milliseconds(75))
        let editor = try #require(window.firstResponder as? NSTextView)
        #expect(editor.isFieldEditor)
        let originalTitle = role == .preview ? original.deletingPathExtension().lastPathComponent : fixture.source.lastPathComponent
        #expect(editor.string == originalTitle)
        #expect(editor.selectedRange() == NSRange(location: 0, length: originalTitle.utf16.count))
        let name = role == .preview ? "Renamed" : "Renamed Folder"
        editor.insertText(name, replacementRange: editor.selectedRange())
        let enter = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                                 windowNumber: window.windowNumber, context: nil, characters: "\r",
                                                 charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        window.sendEvent(enter)
        let expected = role == .preview ? fixture.source.appending(path: name).appendingPathExtension(original.pathExtension)
            : fixture.root.appending(path: name).appending(path: original.lastPathComponent)
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: expected.path)
            || (role == .preview ? tab.focused?.storageStem != name : tab.lease.url.lastPathComponent != name) {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(FileManager.default.fileExists(atPath: expected.path))
        #expect(!FileManager.default.fileExists(atPath: original.path))
        #expect(try Data(contentsOf: expected) == bytes)
        if role == .contactSheet { #expect(tab.lease.url.lastPathComponent == name) }
        else { #expect(tab.focused?.storageStem == name) }
    }

    @Test func copyAndRenameFreezeVisibleOrderForSparseDenseAndCompleteSelections() async throws {
        let fixture = try RenameFixture()
        defer { fixture.remove() }
        for index in 1...6 { _ = try fixture.photo("Keep_\(index).JPG") }
        _ = try fixture.photo("Other.JPG")
        let workspace = fixture.workspace
        let tab = await fixture.open()
        tab.filenameQuery = "Keep_"
        tab.reverse = true
        tab.updateVisible(marks: [:], ratings: [:])
        let hidden = try #require(tab.captures.first { $0.filename == "Other.JPG" })
        let visible = tab.visible.map(\.id)
        try #require(visible.count == 6)

        for offsets in [[1], [0, 2, 4, 5], Array(visible.indices)] {
            let expected = offsets.map { visible[$0] }
            tab.selection = Set(expected + [hidden.id])
            workspace.beginCopyPhotos()
            let copy = try #require(workspace.copyDraft)
            workspace.cancelTransferDraft(copy)
            workspace.beginRename()
            let rename = try #require(workspace.renameDraft)
            tab.selection = [hidden.id]
            #expect(workspace.currentSelection.isEmpty)
            #expect(copy.copyCaptures.map(\.id) == expected)
            #expect(rename.renameCaptures.map(\.id) == expected)
            workspace.cancelTransferDraft(rename)
        }
    }

    @Test func setupUsesVisibleSelectionAndRealExtensionsBeforeCheckingCompanions() async throws {
        let fixture = try RenameFixture()
        defer { fixture.remove() }
        let raw = try fixture.photo("Keep_01.NEF")
        let raster = try fixture.photo("Keep_01.jPeG")
        let next = try fixture.rendering("Keep_02.HeIc", type: .heic)
        let hidden = try fixture.photo("Other.JPG")
        let tab = await fixture.open()
        tab.selection = Set(tab.captures.map(\.id))
        tab.filenameQuery = "Keep_"
        tab.updateVisible(marks: [:], ratings: [:])

        fixture.workspace.beginRename()
        let draft = try #require(fixture.workspace.renameDraft)
        #expect(!draft.preparing)
        #expect(draft.plan == nil)
        #expect(draft.renameCaptures.map(\.filename) == [raw.lastPathComponent, next.lastPathComponent])
        draft.prefix = "Desk_"
        draft.renameNumber = "07"

        let sidecar = try fixture.photo("Keep_01.xmp")
        let hiddenCapture = try #require(tab.captures.first { $0.filename == hidden.lastPathComponent })
        tab.selection = [hiddenCapture.id]
        let checking = try #require(fixture.workspace.previewTransfer(draft))
        await checking.value
        let plan = try #require(draft.plan)
        let destinations = Dictionary(uniqueKeysWithValues: plan.items.map {
            ($0.source.lastPathComponent, $0.destination.lastPathComponent)
        })
        #expect(destinations == [
            raw.lastPathComponent: "Desk_07.NEF", raster.lastPathComponent: "Desk_07.jPeG",
            sidecar.lastPathComponent: "Desk_07.xmp", next.lastPathComponent: "Desk_08.HeIc"
        ])
    }

    @Test func renameTemplateKeepsItsTokensAndPaddingAndRejectsStaleInput() async throws {
        let fixture = try RenameFixture()
        defer { fixture.remove() }
        let original = try fixture.photo("Frame.JPG")
        let tab = await fixture.open()
        tab.selection = Set(tab.captures.map(\.id))
        let workspace = fixture.workspace
        workspace.beginRename()
        let draft = try #require(workspace.renameDraft)
        draft.renameTemplate = RenameTemplate(prefix: "{date}_{slug}_", number: "007")
        draft.renameSlug = "Story"
        #expect(try draft.renameRecipe().filename(groupOffset: 0, extension: "JPG").hasSuffix("_Story_007.JPG"))
        workspace.saveRenameTemplate(draft)
        draft.renameNumber = "0007"
        workspace.saveRenameTemplate(draft)
        await workspace.writeTask?.value
        let reopened = testWorkspace(supportDirectory: fixture.root.appending(path: "Support"))
        #expect(reopened.saved.renameTemplates == [draft.renameTemplate])

        try await #require(workspace.previewTransfer(draft)).value
        let plan = try #require(draft.plan)
        #expect(plan.items.first?.destination.lastPathComponent.hasSuffix("_Story_0007.JPG") == true)
        #expect(FileManager.default.fileExists(atPath: original.path))
        draft.renameSlug = "Different"
        #expect(workspace.commitTransfer(draft) == nil)
        draft.invalidatePlan()
        for invalid in ["", "0000000000001", "0.2", "1A", "-1", "+1"] {
            draft.renameNumber = invalid
            #expect(draft.renameIssue != nil)
            #expect(workspace.previewTransfer(draft) == nil)
        }
        draft.renameNumber = "000"
        #expect(try draft.renameRecipe().filename(groupOffset: 0, extension: "JPG").hasSuffix("_Different_000.JPG"))
        draft.prefix = "{invalid}_"
        #expect(draft.renameIssue != nil)
    }

    @Test(arguments: [true, false])
    func inlineRenameKeepsThePairAndSidecarWithoutChangingSelection(selected: Bool) async throws {
        let fixture = try RenameFixture()
        defer { fixture.remove() }
        _ = try fixture.photo("Original.NEF")
        _ = try fixture.photo("Original.JPG")
        let sidecar = fixture.source.appending(path: "Original.xmp")
        let writer = XMPStore()
        let original = try await writer.read(sidecar)
        _ = try await writer.apply(XMPPatch(caption: .set("Preserve this caption")), to: sidecar, expected: original.version)
        let tab = await fixture.open()
        let capture = try #require(tab.captures.first)
        fixture.workspace.select(capture.id)
        if !selected { tab.selection.removeAll() }
        let request = try #require(fixture.workspace.renamePhotoInline(capture, name: "A new name.NEF", in: tab))
        await fixture.finishRename(request, in: tab)
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.source.path).sorted()
            == ["A new name.JPG", "A new name.NEF", "A new name.xmp"])
        #expect(tab.focused?.filename == "A new name.NEF")
        #expect(fixture.workspace.currentSelection.map(\.filename) == (selected ? ["A new name.NEF"] : []))
    }

    @Test(arguments: ["A new name", "Session.v2", "Final.NEF"], ["jPg", "HiF"])
    func inlineStemRenamePreservesAllPairedExtensionsAndContents(stem: String, suffix: String) async throws {
        let fixture = try RenameFixture()
        defer { fixture.remove() }
        let raw = try fixture.photo("Original.NEF")
        let rendering = try fixture.rendering("Original.\(suffix)", type: suffix == "HiF" ? .heic : .jpeg)
        let sidecar = fixture.source.appending(path: "Original.xmp")
        let writer = XMPStore()
        let original = try await writer.read(sidecar)
        _ = try await writer.apply(XMPPatch(caption: .set("Keep the saved metadata")), to: sidecar, expected: original.version)
        let originals = try [raw, rendering, sidecar].map { ($0.pathExtension, try Data(contentsOf: $0)) }
        let tab = await fixture.open()
        let capture = try #require(tab.captures.first)
        #expect(capture.isPair)
        #expect(capture.files.count == 3)
        #expect(try await writer.readReviewMetadata(for: capture).values.caption == "Keep the saved metadata")
        fixture.workspace.select(capture.id)
        let request = try #require(fixture.workspace.renamePhotoInline(capture, stem: stem, in: tab))
        await fixture.finishRename(request, in: tab)
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.source.path).sorted()
                == [stem + ".NEF", stem + "." + suffix, stem + ".xmp"].sorted())
        for (ext, bytes) in originals {
            #expect(try Data(contentsOf: fixture.source.appending(path: stem).appendingPathExtension(ext)) == bytes)
        }
        #expect(tab.focused?.storageStem == stem)
    }

    @Test func submittingTheDisplayedStemDoesNotStripAnExtensionLikePartOfTheName() async throws {
        let fixture = try RenameFixture()
        defer { fixture.remove() }
        _ = try fixture.photo("Original.NEF.NEF")
        _ = try fixture.photo("Original.NEF.JPG")
        let tab = await fixture.open()
        let capture = try #require(tab.captures.first)
        #expect(capture.storageStem == "Original.NEF")
        #expect(fixture.workspace.renamePhotoInline(capture, stem: capture.storageStem, in: tab) == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.source.path).sorted()
                == ["Original.NEF.JPG", "Original.NEF.NEF"])
    }

    @Test func changedOptionsAndDismissedDraftCannotPublishOrCommitAnOldPlan() async throws {
        let fixture = try RenameFixture()
        defer { fixture.remove() }
        let photo = try fixture.photo("Original.JpG")
        let tab = await fixture.open()
        tab.selection = Set(tab.captures.map(\.id))
        fixture.workspace.beginRename()
        let first = try #require(fixture.workspace.renameDraft)
        first.prefix = "Old_"
        let checking = try #require(fixture.workspace.previewTransfer(first))
        first.prefix = "New_"
        await checking.value
        #expect(first.plan == nil)

        let settled = try #require(fixture.workspace.previewTransfer(first))
        await settled.value
        #expect(first.plan?.items.first?.destination.lastPathComponent == "New_0001.JpG")
        first.renameNumber = "0012"
        #expect(fixture.workspace.commitTransfer(first) == nil)
        first.renameNumber = "0001"

        fixture.workspace.cancelTransferDraft(first)
        fixture.workspace.beginRename()
        #expect(fixture.workspace.dialog !== first)
        #expect(fixture.workspace.commitTransfer(first) == nil)
        #expect(!fixture.workspace.runningTransfer)
        #expect(try Data(contentsOf: photo) == Data([1]))
    }

    @Test(arguments: [true, false])
    func renameRoutesCheckDestinationReservationsBeforePublishing(inline: Bool) async throws {
        let fixture = try RenameFixture()
        defer { fixture.remove() }
        let source = try fixture.photo("Original.JPG")
        let tab = await fixture.open()
        let workspace = fixture.workspace
        let capture = try #require(tab.captures.first)
        tab.selection = [capture.id]
        let destination = fixture.source.appending(path: "New_01.JPG")
        let reserved = CopyDestinations.captureID(for: destination)
        try #require(workspace.marksStore.beginWrite(reserved))
        defer { workspace.marksStore.endWrite(reserved) }
        if inline {
            let task = try #require(workspace.renamePhotoInline(capture, stem: "New_01", in: tab))
            await task.value
            #expect(workspace.displayedJobStatus?.message?.contains("metadata save") == true)
        } else {
            workspace.beginRename()
            let draft = try #require(workspace.renameDraft)
            draft.renamePattern = "New_{sequence}"
            draft.renameNumber = "01"
            try await #require(workspace.previewTransfer(draft)).value
            try #require(draft.plan?.items.first?.destination.lastPathComponent == destination.lastPathComponent)
            #expect(workspace.commitTransfer(draft) == nil)
            #expect(draft.error?.contains("metadata save") == true)
        }
        await workspace.transferTask?.value
        #expect(FileManager.default.fileExists(atPath: source.path))
        #expect(!FileManager.default.fileExists(atPath: destination.path))
        #expect(workspace.reviewUndoHistory.next(.undo) == nil)
    }

    @Test func renameRoutesRejectReusedIDsAndReservedPhotosTogether() async throws {
        let fixture = try RenameFixture()
        defer { fixture.remove() }
        let file = try fixture.photo("Original.JPG")
        let tab = await fixture.open()
        let workspace = fixture.workspace
        let original = try #require(tab.captures.first)
        tab.selection = [original.id]
        let command = workspace.renameAction(for: [original], in: tab, window: .contactSheet)
        try #require(command.isEnabled)
        let reservation = TransferReservation(captureIDs: [CopyDestinations.captureID(for: file)], kind: .rename)
        workspace.transferWorkflow.reservations?[UUID()] = reservation
        #expect(!workspace.canRename)
        #expect(!workspace.renameAction(for: [original], in: tab, window: .contactSheet).isEnabled)
        #expect(workspace.renamePhotoInline(original, name: "Denied.JPG", in: tab) == nil)
        workspace.transferWorkflow.reservations = [:]
        try Data([2]).write(to: file, options: .atomic)
        workspace.refresh()
        await tab.scanTask?.value
        try #require(tab.byID[original.id]?.primary != original.primary)
        command.perform()
        #expect(workspace.renameDraft == nil)
        #expect(workspace.renamePhotoInline(original, stem: "Stale", in: tab) == nil)
        #expect(try Data(contentsOf: file) == Data([2]))
    }

    @Test func atomicImageReplacementBeforeReviewCannotBecomeARenamePlan() async throws {
        let name = "Original.JPG"
        let fixture = try RenameFixture()
        defer { fixture.remove() }
        let photo = try fixture.photo("Original.JPG")
        let sidecar = fixture.source.appending(path: "Original.xmp")
        let xmp = Data("""
            <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
                <rdf:Description rdf:about=""/>
            </rdf:RDF>
            """.utf8)
        try xmp.write(to: sidecar)
        let tab = await fixture.open()
        tab.selection = Set(tab.captures.map(\.id))
        fixture.workspace.beginRename()
        let draft = try #require(fixture.workspace.renameDraft)
        draft.prefix = "Renamed_"
        let original = try #require(draft.renameCaptures.first?.files.first { $0.url.lastPathComponent == name })
        let bytes = try Data(contentsOf: original.url)

        // Keep the pathname and bytes identical so only the original review identity distinguishes the occupant.
        try bytes.write(to: original.url, options: .atomic)
        #expect(!original.isCurrent())
        let checking = try #require(fixture.workspace.previewTransfer(draft))
        await checking.value

        #expect(draft.plan == nil)
        #expect(draft.error?.contains(name) == true)
        #expect(draft.error?.contains("reopen Rename") == true)
        #expect(fixture.workspace.commitTransfer(draft) == nil)
        #expect(!fixture.workspace.runningTransfer)
        #expect(try Data(contentsOf: photo) == Data([1]))
        #expect(try Data(contentsOf: sidecar) == xmp)
        let jobs = try await fixture.workspace.operations?.jobs()
        #expect(jobs?.isEmpty == true)
    }

    @Test(arguments: [false, true])
    func renameAndUndoUseTheCurrentSidecar(alreadyPresent: Bool) async throws {
        let fixture = try RenameFixture()
        defer { fixture.remove() }
        let raw = try fixture.photo("Original.NEF")
        let raster = try fixture.photo("Original.JPG")
        let sidecar = fixture.source.appending(path: "Original.xmp")
        let writer = XMPStore()
        let initial = try await writer.read(sidecar)
        if alreadyPresent {
            _ = try await writer.apply(XMPPatch(caption: .set("Original")), to: sidecar, expected: initial.version)
        }
        let tab = await fixture.open()
        tab.selection = Set(tab.captures.map(\.id))
        fixture.workspace.beginRename()
        let draft = try #require(fixture.workspace.renameDraft)
        draft.prefix = "Renamed_"
        let checking = try #require(fixture.workspace.previewTransfer(draft))
        await checking.value
        let plan = try #require(draft.plan)
        #expect(plan.items.count == (alreadyPresent ? 3 : 2))

        let previous = try await writer.read(sidecar)
        _ = try await writer.apply(XMPPatch(caption: .set("Outside edit")), to: sidecar, expected: previous.version)
        let outside = try Data(contentsOf: sidecar)
        let workspace = fixture.workspace
        try await #require(workspace.commitTransfer(draft)).value
        await workspace.transferTask?.value
        while let scan = tab.scanTask { await scan.value }
        let job = try #require(workspace.currentJob)
        #expect(job.id == plan.id && job.isComplete && job.items.count == 3)
        #expect(try Data(contentsOf: fixture.source.appending(path: "Renamed_0001.xmp")) == outside)
        workspace.runReviewHistory(.undo)
        await workspace.reviewUndoTask?.value
        #expect(try Data(contentsOf: raw) == Data([1]))
        #expect(try Data(contentsOf: raster) == Data([1]))
        #expect(try Data(contentsOf: sidecar) == outside)
    }

    @Test func renameFromNestedContactSheetRemapsEachDirectoryAndReleasesBothTabs() async throws {
        let fixture = try RenameFixture()
        defer { fixture.remove() }
        let childA = fixture.source.appending(path: "A", directoryHint: .isDirectory)
        let childB = fixture.source.appending(path: "B", directoryHint: .isDirectory)
        for child in [childA, childB] {
            try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false)
        }
        let rootPhoto = try fixture.photo("Same.JPG")
        try Data([2]).write(to: childA.appending(path: "Same.JPG"))
        try Data([3]).write(to: childB.appending(path: "Same.JPG"))

        let workspace = fixture.workspace
        let tab = await fixture.open()
        workspace.setFolderIncludesSubfolders(true, at: fixture.source)
        while let scan = tab.scanTask { await scan.value }
        #expect(tab.captures.count == 3)
        let originalA = try #require(tab.captures.first { $0.directory.lastPathComponent == childA.lastPathComponent })
        let originalB = try #require(tab.captures.first { $0.directory.lastPathComponent == childB.lastPathComponent })
        tab.choose(originalA.id, extending: false, toggling: false)
        tab.choose(originalB.id, extending: false, toggling: true)
        tab.reference = originalA.id
        workspace.preferences.metadataWriteMode = .sidecar
        workspace.preferences.metadataReadOrder = .sidecarRAWJPEG
        workspace.setPickedForSelection(true)
        await workspace.metadataSaves.drainWrites()

        // Visit the child before caching it; inactive contexts do not perform an initial photo scan.
        workspace.addTab(FolderLease(childB))
        let childTab = try #require(workspace.activeTab)
        defer { workspace.close(childTab) }
        while let scan = childTab.scanTask { await scan.value }
        childTab.choose(originalB.id, extending: false, toggling: false)
        #expect(childTab.selection == [originalB.id])
        workspace.activate(tab)
        while let scan = tab.scanTask { await scan.value }

        workspace.beginRename()
        let draft = try #require(workspace.renameDraft)
        draft.prefix = "Renamed_"
        await workspace.previewTransfer(draft)?.value
        try #require(draft.plan != nil)
        let confirmation = try #require(workspace.commitTransfer(draft))
        await confirmation.value
        await workspace.transferTask?.value
        await tab.scanTask?.value
        await childTab.scanTask?.value

        let renamedA = try #require(tab.captures.first { $0.directory.lastPathComponent == childA.lastPathComponent })
        let renamedB = try #require(tab.captures.first { $0.directory.lastPathComponent == childB.lastPathComponent })
        #expect(renamedA.filename == "Renamed_0001.JPG")
        #expect(renamedB.filename == "Renamed_0002.JPG")
        #expect(try Data(contentsOf: renamedA.primary.url) == Data([2]))
        #expect(try Data(contentsOf: renamedB.primary.url) == Data([3]))
        #expect(try Data(contentsOf: rootPhoto) == Data([1]))
        #expect(tab.selection == [renamedA.id, renamedB.id])
        #expect(tab.pinned?.id == renamedA.id)
        #expect(childTab.selection == [renamedB.id])
        // Rename remaps the cached selection immediately; its capture listing refreshes on return.
        workspace.activate(childTab)
        while let scan = childTab.scanTask { await scan.value }
        #expect(childTab.selection == [renamedB.id])
        #expect(childTab.focused?.id == renamedB.id)
        #expect(workspace.marksStore.entry(for: renamedA.id).isTagged)
        #expect(workspace.marksStore.entry(for: renamedB.id).isTagged)
        #expect(!tab.isRenaming)
        #expect(!childTab.isRenaming)
        await workspace.writeTask?.value
        await workspace.historyTask?.value
    }

    @Test func partialRenameUndoKeepsTagsAndSelectionWithTheVerifiedPhoto() async throws {
        let interrupt = OSAllocatedUnfairLock(initialState: false)
        let fixture = try RenameFixture(transferFault: { _, checkpoint in
            if interrupt.withLock({ $0 }), case .afterPublish = checkpoint {
                throw FileOperationError.journal("Stopped between photos.")
            }
        })
        defer { fixture.remove() }
        _ = try fixture.photo("First.JPG")
        _ = try fixture.photo("Next.JPG")
        let workspace = fixture.workspace
        let tab = await fixture.open()
        tab.selection = Set(tab.captures.map(\.id))
        workspace.beginRename()
        let draft = try #require(workspace.renameDraft)
        draft.renamePattern = "{sequence}_Desk"
        try await #require(workspace.submitPhotoTransfer(draft)).value
        await workspace.transferTask?.value
        while let scan = tab.scanTask { await scan.value }
        await workspace.historyTask?.value
        let job = try #require(workspace.transferWorkflow.currentJob)
        let first = try #require(job.items.first)
        try #require(job.isComplete)
        try #require(workspace.reviewUndoHistory.next(.undo) != nil)
        try #require(Set(tab.captures.map(\.filename)) == Set(job.items.map(\.destination.lastPathComponent)))
        let renamed = try #require(tab.captures.first { $0.filename == first.destination.lastPathComponent })
        workspace.marksStore.setLocalMark(LocalMark(picked: true), for: renamed.id)
        tab.choose(renamed.id, extending: false, toggling: false)

        interrupt.withLock { $0 = true }
        workspace.runReviewHistory(.undo)
        await workspace.reviewUndoTask?.value
        while let scan = tab.scanTask { await scan.value }
        let steps = await workspace.jobLog.snapshot().entries.map(\.step)
        try #require(steps.contains("Moved"))
        try #require(FileManager.default.fileExists(atPath: first.source.path))
        let original = try #require(tab.captures.first { $0.filename == first.source.lastPathComponent })
        #expect(tab.selection == [original.id])
        #expect(workspace.marksStore.entry(for: original.id).localMark?.picked == true)
        #expect(workspace.marksStore.entry(for: renamed.id).localMark == nil)
        let redo = try #require(workspace.reviewUndoHistory.next(.redo))
        guard case .files(let change) = redo.effect else { Issue.record("Expected Redo of the verified rename."); return }
        #expect(change.receipt.members.map(\.original.url) == [first.source])

        interrupt.withLock { $0 = false }
        workspace.runReviewHistory(.redo)
        await workspace.reviewUndoTask?.value
        while let scan = tab.scanTask { await scan.value }
        #expect(tab.selection == [renamed.id])
        #expect(workspace.marksStore.entry(for: renamed.id).localMark?.picked == true)
        #expect(Set(tab.captures.map(\.filename)) == Set(job.items.map(\.destination.lastPathComponent)))
        #expect(job.items.allSatisfy { FileManager.default.fileExists(atPath: $0.destination.path) })
        await workspace.writeTask?.value
        await workspace.historyTask?.value
    }

    @Test(arguments: [false, true])
    func interruptedRenameReversalLogsTheSplitAndEndsTheAttempt(_ redo: Bool) async throws {
        let interrupt = OSAllocatedUnfairLock(initialState: false)
        let fixture = try RenameFixture(transferFault: { item, checkpoint in
            if interrupt.withLock({ $0 }), case .afterPublish = checkpoint {
                throw FileOperationError.journal("Stopped after moving a companion.")
            }
        })
        defer { fixture.remove() }
        _ = try fixture.photo("Original.NEF")
        _ = try fixture.photo("Original.JPG")
        let workspace = fixture.workspace
        let tab = await fixture.open()
        let capture = try #require(tab.captures.first)
        tab.choose(capture.id, extending: false, toggling: false)
        workspace.beginRename()
        let draft = try #require(workspace.renameDraft)
        draft.prefix = "Renamed_"
        await workspace.previewTransfer(draft)?.value
        await workspace.commitTransfer(draft)?.value
        await workspace.transferTask?.value
        await tab.scanTask?.value
        await workspace.historyTask?.value
        let initialRename = try #require(workspace.transferWorkflow.currentJob)
        try #require(workspace.reviewUndoHistory.next(.undo) != nil)
        if redo {
            workspace.runReviewHistory(.undo)
            await workspace.reviewUndoTask?.value
            try #require(workspace.reviewUndoHistory.next(.redo) != nil)
        }

        let direction: ReviewHistoryDirection = redo ? .redo : .undo
        let destinations = initialRename.items.map { redo ? $0.destination : $0.source }
        interrupt.withLock { $0 = true }
        workspace.runReviewHistory(direction)
        await workspace.reviewUndoTask?.value
        let restored = try #require(destinations.first { FileManager.default.fileExists(atPath: $0.path) })
        let untouched = try #require(destinations.first { $0 != restored })
        #expect(!FileManager.default.fileExists(atPath: untouched.path))
        #expect(workspace.reviewUndoHistory.next(.undo) == nil)
        #expect(workspace.reviewUndoHistory.next(.redo) == nil)
        let log = await workspace.jobLog.snapshot()
        let failure = try #require(log.entries.first { $0.step == "\(direction.name) failed" })
        let jobID = try #require(failure.jobID)
        let entries = log.entries.filter { $0.jobID == jobID }
        #expect(entries.contains { $0.step == "Moved" && $0.affectedPath == restored.path })
        #expect(entries.contains { $0.step == "Unchanged" && $0.message.contains(untouched.path) })
        let recorded = try await workspace.operations?.job(id: jobID)
        #expect(recorded?.isComplete == false)

        workspace.runReviewHistory(direction)
        await workspace.reviewUndoTask?.value
        #expect(!FileManager.default.fileExists(atPath: untouched.path))
    }

    @Test(arguments: [TransferPurpose.ingest, TransferPurpose.copyPhotos])
    func inlineRenamePreservesOpenIngestOrCopyDraftAndRenamesAfterDismissal(purpose: TransferPurpose) async throws {
        let fixture = try RenameFixture()
        defer { fixture.remove() }
        let raw = try fixture.photo("Keep.NEF")
        let jpeg = try fixture.photo("Keep.JPG")
        let xmp = fixture.source.appending(path: "Keep.xmp")
        let seeder = XMPStore()
        let initial = try await seeder.read(xmp)
        _ = try await seeder.apply(XMPPatch(caption: .set("Keep caption")), to: xmp, expected: initial.version)
        let tab = await fixture.open()
        let workspace = fixture.workspace
        let capture = try #require(tab.captures.first)
        tab.choose(capture.id, extending: false, toggling: false)

        if purpose == .ingest {
            workspace.beginIngest()
            let ingest = try #require(workspace.ingestDraft)
            ingest.ingestOptions.filenamePattern = "Preserve_"
            ingest.ingestOptions.slug = "Field"
        } else {
            workspace.beginCopyPhotos()
            let copy = try #require(workspace.copyDraft)
            copy.copyOptions.filenamePattern = "Preserve_"
            copy.copyOptions.subfolderPattern = "Selects"
        }
        let openDraft = try #require(workspace.dialog)

        #expect(workspace.renameProblem(for: [capture], in: tab) != nil)
        let blocked = workspace.renamePhotoInline(capture, stem: "Renamed", in: tab)
        #expect(blocked == nil)
        #expect(workspace.dialog === openDraft)
        #expect(openDraft.purpose == purpose)
        if purpose == .ingest {
            #expect(workspace.ingestDraft?.ingestOptions.filenamePattern == "Preserve_")
            #expect(workspace.ingestDraft?.ingestOptions.slug == "Field")
        } else {
            #expect(workspace.copyDraft?.copyOptions.filenamePattern == "Preserve_")
            #expect(workspace.copyDraft?.copyOptions.subfolderPattern == "Selects")
        }
        #expect(workspace.displayedJobStatus?.workflow == .rename)
        #expect(workspace.displayedJobStatus?.phase == .failed)
        #expect(workspace.displayedJobStatus?.message?.contains(purpose.rawValue) == true)
        for url in [raw, jpeg, xmp] {
            #expect(FileManager.default.fileExists(atPath: url.path))
        }
        let operations = try #require(workspace.operations)
        let jobs = try await operations.unfinishedJobs()
        #expect(jobs.isEmpty)

        workspace.cancelTransferDraft(openDraft)
        #expect(workspace.dialog == nil)
        #expect(workspace.renameProblem(for: [capture], in: tab) == nil)

        let renameTask = try #require(workspace.renamePhotoInline(capture, stem: "Renamed", in: tab))
        await renameTask.value
        await workspace.transferTask?.value
        for name in ["Renamed.NEF", "Renamed.JPG", "Renamed.xmp"] {
            #expect(FileManager.default.fileExists(atPath: fixture.source.appending(path: name).path))
        }
        for url in [raw, jpeg, xmp] {
            #expect(!FileManager.default.fileExists(atPath: url.path))
        }
    }

    @Test func inlineRenameFinishesWithoutReplacingDraftOpenedDuringMetadataWait() async throws {
        let gate = WriteGate()
        let fixture = try RenameFixture(metadataWriter: XMPStore(beforePublish: gate.pause))
        defer {
            gate.resumeAll()
            fixture.remove()
        }
        let raw = try fixture.photo("Wait.NEF")
        let jpeg = try fixture.photo("Wait.JPG")
        let tab = await fixture.open()
        let workspace = fixture.workspace
        workspace.preferences.metadataWriteMode = .sidecar
        let capture = try #require(tab.captures.first)
        tab.choose(capture.id, extending: false, toggling: false)

        workspace.rate(4, surfaceMode: .grid)
        try await gate.waitUntilEntered()

        let task = try #require(workspace.renamePhotoInline(capture, stem: "Renamed", in: tab))
        let id = try #require(workspace.transferWorkflow.inlinePreparations.first?.status.id)
        workspace.beginIngest()
        let ingestDraft = try #require(workspace.ingestDraft)
        ingestDraft.ingestOptions.filenamePattern = "DuringWait_"
        ingestDraft.ingestOptions.slug = "Hold"

        gate.resumeAll()
        await task.value
        await workspace.transferTask?.value

        #expect(workspace.dialog === ingestDraft)
        #expect(ingestDraft.purpose == .ingest)
        #expect(ingestDraft.ingestOptions.filenamePattern == "DuringWait_")
        #expect(ingestDraft.ingestOptions.slug == "Hold")
        #expect(workspace.currentJob?.isComplete == true)
        #expect(workspace.currentJob?.id == id)
        #expect(workspace.reviewUndoHistory.next(.undo)?.id == id)
        #expect(!FileManager.default.fileExists(atPath: raw.path))
        #expect(!FileManager.default.fileExists(atPath: jpeg.path))
        for name in ["Renamed.NEF", "Renamed.JPG", "Renamed.xmp"] {
            #expect(FileManager.default.fileExists(atPath: fixture.source.appending(path: name).path))
        }
        let operations = try #require(workspace.operations)
        let jobs = try await operations.unfinishedJobs()
        #expect(jobs.isEmpty)
    }

    @Test func inlineRenameRejectsAReplacementDuringTheMetadataWait() async throws {
        let fixture = try RenameFixture()
        defer { fixture.remove() }
        let url = try fixture.photo("Original.NEF")
        let tab = await fixture.open()
        await fixture.workspace.focusedMetadataTask?.value
        let reviewed = try #require(tab.captures.first)
        tab.choose(reviewed.id, extending: false, toggling: false)
        let gate = AsyncStream<Void>.makeStream()
        fixture.workspace.metadataSaves.sidecarChecks[reviewed.id] = Task { for await _ in gate.stream {} }
        defer {
            fixture.workspace.metadataSaves.sidecarChecks.removeValue(forKey: reviewed.id)
            gate.continuation.finish()
        }
        let task = try #require(fixture.workspace.renamePhotoInline(reviewed, stem: "Published", in: tab))
        let replacement = Data([77, 78, 79])
        try replacement.write(to: url, options: .atomic)
        fixture.workspace.scan(tab)
        await tab.scanTask?.value
        let refreshed = try #require(tab.byID[reviewed.id])
        try #require(refreshed.primary != reviewed.primary)
        #expect(fixture.workspace.displayFilename(for: refreshed) == refreshed.filename)
        fixture.workspace.metadataSaves.sidecarChecks.removeValue(forKey: reviewed.id)
        gate.continuation.finish()
        await task.value
        await fixture.workspace.transferTask?.value
        #expect(fixture.workspace.displayedJobStatus?.phase == .failed)
        #expect(try Data(contentsOf: url) == replacement)
        #expect(!FileManager.default.fileExists(atPath: fixture.source.appending(path: "Published.NEF").path))
    }

    @Test func inlineRenameCarriesForwardTheSidecarWrittenDuringItsWait() async throws {
        let gate = WriteGate()
        let fixture = try RenameFixture(metadataWriter: XMPStore(beforePublish: gate.pause))
        defer {
            gate.resumeAll()
            fixture.remove()
        }
        _ = try fixture.photo("Original.NEF")
        let tab = await fixture.open()
        let workspace = fixture.workspace
        workspace.preferences.metadataWriteMode = .sidecar
        let capture = try #require(tab.captures.first)
        tab.choose(capture.id, extending: false, toggling: false)
        let write = try #require(workspace.rate(4, surfaceMode: .grid))
        try await gate.waitUntilEntered()
        let rename = try #require(workspace.renamePhotoInline(capture, stem: "Final", in: tab))
        gate.resumeAll()
        await write.value
        await rename.value
        await workspace.transferTask?.value
        #expect(workspace.currentJob?.isComplete == true)
        let saved = try await workspace.metadata.read(fixture.source.appending(path: "Final.xmp"))
        #expect(saved.metadata.rating == 4)
    }

    private final class WriteGate: @unchecked Sendable {
        private let count = OSAllocatedUnfairLock(initialState: 0)
        private let release = DispatchSemaphore(value: 0)

        @Sendable func pause() throws {
            let call = count.withLock {
                $0 += 1
                return $0
            }
            if call == 1, release.wait(timeout: .now() + .seconds(10)) != .success {
                throw CocoaError(.userCancelled)
            }
        }

        func waitUntilEntered() async throws {
            for _ in 0..<200 {
                if count.withLock({ $0 > 0 }) { return }
                try await Task.sleep(for: .milliseconds(5))
            }
            Issue.record("Timed out waiting for gated write.")
        }

        func resumeAll() {
            release.signal()
        }
    }

    @MainActor private struct RenameFixture {
        let workspace: Workspace
        let source: URL
        let root: URL

        init(
            metadataWriter: XMPStore = XMPStore(),
            folderScanner: Workspace.FolderScanner? = nil,
            transferFault: @escaping FileOperations.FaultInjection = { _, _ in }
        ) throws {
            root = testTemporaryDirectory.appending(path: UUID().uuidString)
            source = root.appending(path: "Source", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
            workspace = testWorkspace(
                supportDirectory: root.appending(path: "Support"),
                folderScanner: folderScanner,
                transferFault: transferFault,
                metadataWriter: metadataWriter
            )
        }

        func photo(_ name: String) throws -> URL {
            let url = source.appending(path: name)
            try Data([1]).write(to: url)
            return url
        }

        /// Background review can read the pair before Rename. A one-byte
        /// HEIF placeholder fails that read and correctly blocks the handoff.
        func rendering(_ name: String, type: UTType) throws -> URL {
            let url = source.appending(path: name)
            let context = try #require(CGContext(data: nil, width: 32, height: 32, bitsPerComponent: 8, bytesPerRow: 0,
                                                 space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            let image = try #require(context.makeImage())
            let output = try #require(CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(output, image, nil)
            try #require(CGImageDestinationFinalize(output))
            return url
        }

        func finishRename(_ request: Task<Void, Never>, in tab: ReviewTab) async {
            await request.value
            await workspace.transferTask?.value
            // A scan finishing after Rename may start the queued refresh.
            while let scan = tab.scanTask { await scan.value }
            #expect(workspace.currentJob?.isComplete == true)
        }

        func open() async -> ReviewTab {
            let tab = ReviewTab(lease: FolderLease(source))
            workspace.folderTabs.append(tab)
            workspace.folderTabs.activate(tab.id)
            workspace.refreshHistory()
            await workspace.historyTask?.value
            workspace.refresh()
            await tab.scanTask?.value
            return tab
        }

        func remove() {
            if let tab = workspace.activeTab { workspace.close(tab) }
            try? FileManager.default.removeItem(at: root)
        }
    }
}
