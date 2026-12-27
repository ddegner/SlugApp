import AppKit
import Foundation
import FrameReviewCore
import Observation
import Testing
import UniformTypeIdentifiers
import os
@testable import FrameReviewApp

@MainActor
struct FolderDropTests {
    @Test func acceptsOnlyAnExistingOrdinaryFolder() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let folder = try makeFolder("Photos", in: root)
        let file = root.appendingPathComponent("Photo.jpg")
        try Data([0]).write(to: file)
        let package = try makeFolder("Helper.app", in: root)
        let contents = try makeFolder("Contents", in: package)
        let info = ["CFBundlePackageType": "APPL", "CFBundleIdentifier": "com.frame-review.drop-fixture"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))

        #expect(FolderLease.droppedFolder(folder)?.url.path == folder.path)
        #expect(FolderLease.droppedFolder(file) == nil)
        #expect(FolderLease.droppedFolder(package) == nil)
        #expect(FolderLease.droppedFolder(root.appendingPathComponent("Missing", isDirectory: true)) == nil)
        let nonFile = try #require(URL(string: "https://example.com/photos"))
        #expect(FolderLease.droppedFolder(nonFile) == nil)
    }

    @Test func modalDropDoesNotOpenOrRememberFolders() async throws {
        try await withWorkspace { workspace, root in
            let folder = try makeFolder("Photos", in: root)
            let lease = try #require(FolderLease.droppedFolder(folder))
            workspace.folderRenameInProgress = true
            workspace.commandPalette = .startup

            workspace.openDroppedFolders([lease])
            #expect(workspace.commandPalette == .startup)

            #expect(workspace.tabs.isEmpty)
            #expect(workspace.activeID == nil)
            #expect(workspace.recents.isEmpty)

            workspace.folderRenameInProgress = false
            workspace.openDroppedFolders([lease])
            #expect(workspace.commandPalette == nil)
            let tab = try #require(workspace.activeTab)
            await tab.scanTask?.value
            #expect(tab.lease.url.path == folder.path)
            #expect(workspace.recents.map(\.path) == [folder.path])
        }
    }

    @Test func pendingFolderDropOpensWhileLogStaysOpen() async throws {
        try await withWorkspace { workspace, root in
            let folder = try makeFolder("Photos", in: root)
            let provider = DeferredFileURLProvider()
            var presentations = 0
            let logWindow = NSWindow()
            workspace.presentJobLogWindow = { presentations += 1 }

            try #require(workspace.receivePhotoDrop([provider.provider], into: nil, opensFolders: true, move: false))
            workspace.openJobLog()
            #expect(presentations == 1)
            workspace.jobLogWindow = logWindow
            defer { workspace.jobLogWindowDidClose() }
            #expect(workspace.jobLogWindow === logWindow)
            #expect(!workspace.hasReviewModal)

            try #require(await eventually { provider.isWaiting })
            try #require(provider.deliver(folder))
            try #require(await eventually { workspace.activeTab?.lease.url.path == folder.path })
            await workspace.activeTab?.scanTask?.value

            #expect(workspace.jobLogWindow === logWindow)
            #expect(workspace.recents.map(\.path) == [folder.path])
        }
    }

    @Test func multipleFoldersAddRootsInOrderAndADuplicateDropRenewsTheFirstReviewContext() async throws {
        try await withWorkspace { workspace, root in
            let first = try makeFolder("First", in: root)
            let second = try makeFolder("Second", in: root)
            for filename in ["Keep.jpg", "Reference.jpg"] {
                try Data([0]).write(to: first.appendingPathComponent(filename))
            }
            let firstLease = try #require(FolderLease.droppedFolder(first))
            let extraFirstLease = try #require(FolderLease.droppedFolder(first))
            let secondLease = try #require(FolderLease.droppedFolder(second))

            workspace.openDroppedFolders([firstLease, extraFirstLease, secondLease])

            #expect(workspace.sidebarRoots.roots.map(\.path) == [first.path, second.path])
            let rootIDs = workspace.sidebarRoots.roots.map(\.id)
            #expect(workspace.tabs.map { $0.lease.url.path } == [first.path])
            #expect(workspace.tabs.first?.lease === firstLease)
            #expect(workspace.recents.map(\.path) == [first.path, second.path])
            let tab = try #require(workspace.activeTab)
            #expect(tab.lease === firstLease)
            #expect(workspace.browser.current?.reference.path == first.path)
            for item in workspace.tabs { await item.scanTask?.value }
            let keep = try #require(tab.captures.first { $0.filename == "Keep.jpg" })
            let pinned = try #require(tab.captures.first { $0.filename == "Reference.jpg" })
            tab.reverse = true
            workspace.setFilenameQuery("Keep", in: tab)
            tab.selection = [keep.id, pinned.id]
            tab.focus = keep.id
            tab.anchor = keep.id
            tab.reference = pinned.id
            tab.mode = .compare
            let updatedLease = try #require(FolderLease.droppedFolder(first))
            let extraUpdatedLease = try #require(FolderLease.droppedFolder(first))

            workspace.openDroppedFolders([updatedLease, extraUpdatedLease])
            await tab.scanTask?.value

            #expect(workspace.tabs.count == 1)
            #expect(workspace.sidebarRoots.roots.map(\.id) == rootIDs)
            #expect(workspace.sidebarRoots.roots.map(\.path) == [first.path, second.path])
            #expect(workspace.activeTab === tab)
            #expect(tab.lease === updatedLease)
            #expect(tab.focused == keep)
            #expect(tab.anchor == keep.id)
            #expect(tab.pinned == pinned)
            #expect(tab.selection == [keep.id, pinned.id])
            #expect(tab.filenameQuery == "Keep")
            #expect(tab.reverse)
        }
    }

    @Test func folderProvidersOpenInInputOrderAfterAsynchronousDelivery() async throws {
        try await withWorkspace { workspace, root in
            let first = try makeFolder("First", in: root)
            let second = try makeFolder("Second", in: root)
            let typed = try makeFolder("Typed", in: root)
            let photo = root.appendingPathComponent("Photo.jpg")
            try Data([0]).write(to: photo)
            let firstProvider = DeferredFileURLProvider()
            let secondProvider = DeferredFileURLProvider()
            let photoProvider = NSItemProvider(object: photo as NSURL)
            let typedProvider = NSItemProvider(object: typed as NSURL)
            try #require(typedProvider.canLoadObject(ofClass: NSURL.self))

            try #require(workspace.receivePhotoDrop([firstProvider.provider, photoProvider, secondProvider.provider, typedProvider],
                                                        into: nil, opensFolders: true, move: false))
            try #require(await eventually { firstProvider.isWaiting && secondProvider.isWaiting })
            try #require(secondProvider.deliver(second))
            #expect(workspace.tabs.isEmpty)
            try #require(firstProvider.deliver(first))

            // AppKit can share the main actor with other window tests while the typed provider resolves.
            try #require(await eventually(timeout: .seconds(6)) {
                workspace.sidebarRoots.roots.count == 3 && workspace.activeTab?.lease.url.path == first.path
            })
            #expect(workspace.sidebarRoots.roots.map(\.path) == [first.path, second.path, typed.path])
            #expect(workspace.tabs.map { $0.lease.url.path } == [first.path])
            #expect(workspace.activeTab?.lease.url.path == first.path)
            #expect(workspace.recents.map(\.path) == [first.path, typed.path, second.path])
            for tab in workspace.tabs { await tab.scanTask?.value }
        }
    }

    @Test func providerCompletionDoesNotOpenAFolderWhenAModalHasAppeared() async throws {
        try await withFixture { access, root in
            let folder = try makeFolder("Photos", in: root)
            var workspace: Workspace? = makeWorkspace(access: access, root: root)
            weak let pendingDrop = workspace
            let provider = DeferredFileURLProvider()
            let tabsChanged = OSAllocatedUnfairLock(initialState: false)
            withObservationTracking {
                _ = workspace?.tabs
            } onChange: {
                tabsChanged.withLock { $0 = true }
            }

            try #require(workspace?.receivePhotoDrop([provider.provider], into: nil, opensFolders: true, move: false) == true)
            workspace?.folderRenameInProgress = true
            try #require(await eventually { provider.isWaiting })
            try #require(provider.deliver(folder))
            workspace = nil

            // The drop consumer holds the workspace until it handles the delivered item.
            try #require(await eventually { pendingDrop == nil })
            #expect(!tabsChanged.withLock { $0 })
            #expect(access.recent.isEmpty)
        }
    }

    @Test func aFileDropCopiesVerifiedBytesIntoTheOpenSheet() async throws {
        try await withWorkspace { workspace, root in
            let folder = try makeFolder("Destination", in: root)
            let photo = root.appendingPathComponent("Source.jpg")
            let bytes = Data("Frame Review drag test".utf8)
            try bytes.write(to: photo)
            for extra in ["Source.NEF", "Source.xmp"] { try bytes.write(to: root.appending(path: extra)) }
            let lease = try #require(FolderLease.droppedFolder(folder))
            workspace.openDroppedFolders([lease])
            await workspace.activeTab?.scanTask?.value
            let provider = NSItemProvider(object: photo as NSURL)

            try #require(workspace.receivePhotoDrop([provider], into: folder, opensFolders: true, move: false))
            let copy = folder.appendingPathComponent(photo.lastPathComponent)
            try #require(await eventually(timeout: .seconds(6)) { workspace.jobOutcomes.contains { $0.headline == "Photos Copied" } })
            #expect(try Data(contentsOf: copy) == bytes)
            #expect(try Data(contentsOf: photo) == bytes)
            #expect(!FileManager.default.fileExists(atPath: folder.appending(path: "Source.NEF").path))
            #expect(!FileManager.default.fileExists(atPath: folder.appending(path: "Source.xmp").path))
        }
    }

    @Test(arguments: [true, false])
    func rejectedTransferLeavesNoPendingJournalEntry(duplicate: Bool) async throws {
        try await withWorkspace { workspace, root in
            let folder = try makeFolder("Destination", in: root)
            let photo = (duplicate ? folder : root).appending(path: "Frame.JPG")
            let output = folder.appending(path: duplicate ? "Frame copy.JPG" : "Frame.JPG")
            try Data([1]).write(to: photo)
            workspace.openDroppedFolders([FolderLease(folder)])
            let tab = try #require(workspace.activeTab)
            await tab.scanTask?.value
            await workspace.loadPhotoTransferHistory()
            let reserved = try #require(TransferReservation(
                captureIDs: [CopyDestinations.captureID(for: output)], kind: .copy))
            workspace.transferWorkflow.reservations = [UUID(): reserved]
            if duplicate {
                tab.selection = [try #require(tab.captures.first?.id)]
                workspace.reviewCommandAction(.duplicatePhotos, surfaceMode: .grid).perform()
            } else {
                let provider = NSItemProvider(object: photo as NSURL)
                try #require(workspace.receivePhotoDrop([provider], into: folder, opensFolders: false, move: false))
            }
            let id = try #require(workspace.dropJobStatus?.id)
            await workspace.dropTransferTask?.value
            let operations = try #require(workspace.operations)
            #expect(workspace.jobOutcomes.first { $0.id == id }?.phase == .failed)
            #expect(try await operations.job(id: id) == nil)
            #expect(workspace.reviewUndoHistory.next(.undo) == nil)
            #expect(!FileManager.default.fileExists(atPath: output.path))
        }
    }

    @Test(arguments: ["copy", "cancel", "missing"])
    func delayedFileDropReservesUndoBeforeTheNextRating(_ outcome: String) async throws {
        try await withWorkspace { workspace, root in
            let destination = try makeFolder("Destination", in: root)
            let source = root.appending(path: "Incoming.JPG")
            try Data([1]).write(to: destination.appending(path: "Review.JPG"))
            if outcome == "copy" { try Data([2]).write(to: source) }
            workspace.preferences.metadataWriteMode = .sidecar
            workspace.openDroppedFolders([FolderLease(destination)])
            let tab = try #require(workspace.activeTab)
            await tab.scanTask?.value
            // A late history load starts embedding recovery after the folder scan.
            await workspace.loadPhotoTransferHistory()
            let frame = try #require(tab.captures.first)
            tab.choose(frame.id, extending: false, toggling: false)
            let provider = DeferredFileURLProvider()
            try #require(workspace.receivePhotoDrop([provider.provider], into: destination, opensFolders: false, move: false))
            let drop = try #require(workspace.dropJobStatus?.id)
            try #require(workspace.reviewUndoHistory.next(.undo)?.id == drop)
            try #require(await eventually { provider.isWaiting })
            let rating = try #require(workspace.rate(3, surfaceMode: .grid))
            await rating.value
            let edit = try #require(workspace.reviewUndoHistory.next(.undo))
            try #require(edit.id != drop)
            if outcome == "cancel" { workspace.dropTransferTask?.cancel() }
            try #require(provider.deliver(source))
            await workspace.dropTransferTask?.value
            await tab.scanTask?.value
            let result = try #require(workspace.jobOutcomes.first { $0.id == drop })
            #expect(result.phase == (outcome == "copy" ? .done : outcome == "cancel" ? .stopped : .failed))
            #expect(workspace.reviewUndoHistory.next(.undo) === edit)
            workspace.runReviewHistory(.undo)
            await workspace.reviewUndoTask?.value
            #expect(try await workspace.metadata.read(frame.sidecar).metadata.rating == nil)
            #expect(workspace.reviewUndoHistory.next(.undo)?.id == (outcome == "copy" ? drop : nil))
            #expect(FileManager.default.fileExists(atPath: destination.appending(path: "Incoming.JPG").path) == (outcome == "copy"))
        }
    }

    @Test func mixedGridDropOpensFoldersAndCopiesPhotosIntoTheOriginalSheet() async throws {
        try await withWorkspace { workspace, root in
            let destination = try makeFolder("Original Sheet", in: root)
            let opened = try makeFolder("Dropped Folder", in: root)
            let photo = root.appending(path: "Dropped.jpg")
            let bytes = Data("Fixture photo".utf8)
            try bytes.write(to: photo)
            workspace.openDroppedFolders([try #require(FolderLease.droppedFolder(destination))])
            await workspace.activeTab?.scanTask?.value
            let pasteboard = NSPasteboard.withUniqueName()
            defer { pasteboard.releaseGlobally() }
            #expect(pasteboard.writeObjects([opened as NSURL, photo as NSURL]))

            try #require(workspace.receivePhotoDrop(pasteboard, into: destination, opensFolders: true, move: true))
            await workspace.dropTransferTask?.value

            #expect(workspace.activeTab?.lease.url == opened)
            #expect(try Data(contentsOf: destination.appending(path: "Dropped.jpg")) == bytes)
            #expect(try Data(contentsOf: photo) == bytes)
            #expect(!FileManager.default.fileExists(atPath: opened.appending(path: "Dropped.jpg").path))
        }
    }

    @Test func nativeImageDataDropCopiesTheOriginalPNGBytes() async throws {
        try await withWorkspace { workspace, root in
            let destination = try makeFolder("Destination", in: root)
            workspace.openDroppedFolders([try #require(FolderLease.droppedFolder(destination))])
            await workspace.activeTab?.scanTask?.value
            let bytes = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jY1sAAAAASUVORK5CYII="))
            let pasteboard = NSPasteboard.withUniqueName()
            defer { pasteboard.releaseGlobally() }
            let item = NSPasteboardItem()
            #expect(item.setData(bytes, forType: .png))
            #expect(pasteboard.writeObjects([item]))

            try #require(workspace.receivePhotoDrop(pasteboard, into: destination, opensFolders: true, move: false))
            await workspace.dropTransferTask?.value

            #expect(try Data(contentsOf: destination.appending(path: "Dropped Photo 1.png")) == bytes)
            #expect(workspace.jobOutcomes.contains { $0.headline == "Photos Copied" && $0.phase == .done })
        }
    }

    @Test(arguments: ["JPG", "HIF"])
    func droppedPairsKeepOneStemWhenTheirDestinationNameCollides(_ suffix: String) async throws {
        try await withWorkspace { workspace, root in
            let destination = try makeFolder("Destination", in: root)
            let filenames = ["Capture.NEF", "Capture.\(suffix)", "Capture.xmp"]
            let urls = try filenames.enumerated().map { index, name in
                let url = root.appending(path: name)
                try Data([UInt8(index + 1)]).write(to: url)
                return url
            }
            let existing = destination.appending(path: "Capture.\(suffix)")
            try Data([99]).write(to: existing)
            workspace.openDroppedFolders([try #require(FolderLease.droppedFolder(destination))])
            await workspace.activeTab?.scanTask?.value
            let window = openDropWindow(workspace)
            defer { closeDropWindow(window, workspace: workspace) }
            let pasteboard = NSPasteboard.withUniqueName()
            defer { pasteboard.releaseGlobally() }
            #expect(pasteboard.writeObjects(urls.map { $0 as NSURL }))

            try #require(workspace.receivePhotoDrop(pasteboard, into: destination, opensFolders: false, move: false))
            try #require(await eventually { window.attachedSheet != nil })
            try #require(workspace.photoTransferConflictAlert).buttons[0].performClick(nil)
            await workspace.dropTransferTask?.value

            #expect(try Data(contentsOf: existing) == Data([99]))
            let copies = try FileManager.default.contentsOfDirectory(at: destination, includingPropertiesForKeys: nil)
                .filter { $0.lastPathComponent != existing.lastPathComponent }
            #expect(copies.count == filenames.count)
            #expect(Set(copies.map { $0.deletingPathExtension().lastPathComponent }) == ["Capture copy"])
            for (index, file) in urls.enumerated() {
                let copy = try #require(copies.first { $0.pathExtension == file.pathExtension })
                #expect(try Data(contentsOf: copy) == Data([UInt8(index + 1)]))
            }
        }
    }

    @Test(arguments: [nil, .keepBoth, .replace] as [PhotoTransferConflictChoice?], [false, true])
    func sidebarTransfersShareConflictChoicesAndApplyToAll(_ choice: PhotoTransferConflictChoice?, move: Bool) async throws {
        try await withWorkspace { workspace, root in
            let source = try makeFolder("Source", in: root)
            let destination = try makeFolder("Destination", in: root)
            let stem = "FrameReviewMoveAlert-\(UUID())"
            defer {
                if let trash = try? FileManager.default.url(for: .trashDirectory, in: .userDomainMask,
                                                            appropriateFor: source, create: false),
                   let paths = try? FileManager.default.contentsOfDirectory(at: trash, includingPropertiesForKeys: nil) {
                    for path in paths where path.lastPathComponent.hasPrefix(stem) { try? FileManager.default.removeItem(at: path) }
                }
            }
            let stems = [stem + " A", stem + " B"]
            let originals = stems.map { source.appending(path: $0 + ".JPG") }
            for (index, original) in originals.enumerated() {
                let bytes = Data([UInt8(index + 1)])
                try bytes.write(to: original)
                try Data([99]).write(to: destination.appending(path: original.lastPathComponent))
            }
            _ = workspace.access.authorize(root)
            workspace.openDroppedFolders([FolderLease(destination)])
            await workspace.activeTab?.scanTask?.value
            let window = openDropWindow(workspace)
            defer { closeDropWindow(window, workspace: workspace) }
            let pasteboard = NSPasteboard.withUniqueName()
            defer { pasteboard.releaseGlobally() }
            try #require(pasteboard.writeObjects(originals.map { $0 as NSURL }))

            try #require(workspace.receivePhotoDrop(pasteboard, into: destination, opensFolders: false, move: move))
            try #require(await eventually { window.attachedSheet != nil })
            let alert = try #require(workspace.photoTransferConflictAlert)
            #expect(alert.buttons.map(\.title) == ["Keep Both", "Stop", "Replace"])
            #expect(alert.suppressionButton?.title == "Apply to All")
            #expect(try FileManager.default.contentsOfDirectory(atPath: destination.path).count == 2)
            if choice == nil {
                alert.buttons[1].performClick(nil)
            } else {
                alert.suppressionButton?.state = .on
                alert.buttons[choice == .keepBoth ? 0 : 2].performClick(nil)
            }
            try #require(await eventually { workspace.dropTransferTask == nil })
            for (index, original) in originals.enumerated() {
                let bytes = Data([UInt8(index + 1)])
                #expect(try Data(contentsOf: destination.appending(path: original.lastPathComponent)) == (choice == .replace ? bytes : Data([99])))
                #expect((try? Data(contentsOf: original)) == (move && choice != nil ? nil : bytes))
                let kept = destination.appending(path: stems[index] + " copy.JPG")
                #expect((try? Data(contentsOf: kept)) == (choice == .keepBoth ? bytes : nil))
            }
            if choice == .replace {
                workspace.runReviewHistory(.undo)
                await workspace.reviewUndoTask?.value
                for (index, original) in originals.enumerated() {
                    #expect(try Data(contentsOf: destination.appending(path: original.lastPathComponent)) == Data([99]))
                    #expect(try Data(contentsOf: original) == Data([UInt8(index + 1)]))
                }
            }
        }
    }

    @Test func duplicateAddsAFinderSuffixEveryTime() async throws {
        try await withWorkspace { workspace, root in
            let source = try makeFolder("Source", in: root)
            let photo = source.appending(path: "Frame.JPG")
            try Data([1]).write(to: photo)
            workspace.openDroppedFolders([FolderLease(source)])
            await workspace.activeTab?.scanTask?.value
            let capture = try #require(workspace.activeTab?.captures.first)
            for _ in 0..<2 {
                workspace.activeTab?.selection = [capture.id]
                let duplicateAction = workspace.reviewCommandAction(.duplicatePhotos, surfaceMode: .grid)
                try #require(duplicateAction.isEnabled)
                workspace.activeTab?.selection = []
                duplicateAction.perform()
                await workspace.dropTransferTask?.value
                await workspace.activeTab?.scanTask?.value
            }
            let names = try FileManager.default.contentsOfDirectory(atPath: source.path)
            #expect(Set(names) == ["Frame.JPG", "Frame copy.JPG", "Frame copy 2.JPG"])
        }
    }

    @Test(arguments: [false, true], [["JPG"], ["xmp"], ["txt", ""], ["JPG", "PDF", "MOV", "txt", "xmp", ""]])
    func finderDropUsesOnlyTheDraggedFilesThroughUndoAndRedo(move: Bool, extensions: [String]) async throws {
        try await withWorkspace { workspace, root in
            let source = try makeFolder("Source", in: root)
            let destination = try makeFolder("Destination", in: root)
            let stem = "FileDrop-\(UUID())"
            let manager = FileManager.default
            defer {
                if let trash = try? manager.url(for: .trashDirectory, in: .userDomainMask, appropriateFor: source, create: false),
                   let paths = try? manager.contentsOfDirectory(at: trash, includingPropertiesForKeys: nil) {
                    for url in paths where url.lastPathComponent.hasPrefix(stem) { try? manager.removeItem(at: url) }
                }
            }
            func file(_ ext: String, in folder: URL) -> URL {
                folder.appending(path: stem + (ext.isEmpty ? "" : "." + ext))
            }
            let all = ["NEF", "JPG", "xmp", "acr", "WAV", "PDF", "MOV", "txt", ""]
            for ext in all { try Data(ext.utf8).write(to: file(ext, in: source)) }
            let first = try #require(extensions.first)
            let original = file(first, in: source)
            let attribute = "com.example.slug-drop"
            var tag: UInt8 = 42
            try #require(setxattr(original.path, attribute, &tag, 1, 0, 0) == 0)
            let modified = Date(timeIntervalSince1970: 1_000_000_000)
            try manager.setAttributes([.posixPermissions: 0o640, .modificationDate: modified], ofItemAtPath: original.path)
            let created = try manager.attributesOfItem(atPath: original.path)[.creationDate] as? Date
            _ = workspace.access.authorize(root)
            workspace.openDroppedFolders([FolderLease(destination)])
            await workspace.historyTask?.value
            await workspace.activeTab?.scanTask?.value
            let pasteboard = NSPasteboard.withUniqueName()
            defer { pasteboard.releaseGlobally() }
            #expect(pasteboard.writeObjects(extensions.map { file($0, in: source) as NSURL }))
            try #require(workspace.receivePhotoDrop(pasteboard, into: destination, opensFolders: false, move: move))
            await workspace.dropTransferTask?.value

            func verify(transferred: Bool) throws {
                for ext in all {
                    let included = transferred && extensions.contains(ext)
                    let expected = Data(ext.utf8)
                    #expect((try? Data(contentsOf: file(ext, in: source))) == (move && included ? nil : expected))
                    #expect((try? Data(contentsOf: file(ext, in: destination))) == (included ? expected : nil))
                }
                let url = file(first, in: transferred ? destination : source)
                let values = try manager.attributesOfItem(atPath: url.path)
                #expect((values[.posixPermissions] as? NSNumber)?.intValue == 0o640)
                #expect(values[.creationDate] as? Date == created)
                #expect(values[.modificationDate] as? Date == modified)
                var copied: UInt8 = 0
                #expect(getxattr(url.path, attribute, &copied, 1, 0, 0) == 1)
                #expect(copied == tag)
            }

            @MainActor func replay(_ direction: ReviewHistoryDirection) async throws {
                let action = try #require(workspace.reviewUndoHistory.next(direction))
                workspace.runReviewHistory(direction)
                await workspace.reviewUndoTask?.value
                let opposite: ReviewHistoryDirection = direction == .undo ? .redo : .undo
                let problem = workspace.jobOutcomes.first { $0.phase == .failed }?.message ?? workspace.reviewStatusMessage.text
                try #require(workspace.reviewUndoHistory.next(opposite) === action,
                             "\(direction.name) did not finish. \(problem ?? "No status recorded.")")
            }

            let drop = try #require(workspace.jobOutcomes.first)
            try #require(drop.phase == .done, "\(drop.message ?? drop.headline)")
            let recorded = try #require(try await workspace.operations?.job(id: drop.id))
            #expect(recorded.items.map(\.source.lastPathComponent) == extensions.map { file($0, in: source).lastPathComponent })
            #expect(workspace.reviewUndoHistory.next(.undo)?.id == drop.id)
            await workspace.activeTab?.scanTask?.value
            #expect(workspace.activeTab?.captures.count == (extensions.contains("JPG") ? 1 : 0))
            try verify(transferred: true)
            for _ in 0..<2 {
                try await replay(.undo)
                try verify(transferred: false)
                try await replay(.redo)
                try verify(transferred: true)
            }

            if extensions == ["JPG"] {
                try await replay(.undo)
                try verify(transferred: false)
                let newSidecar = file("xmp", in: destination)
                try Data([9]).write(to: newSidecar)
                workspace.runReviewHistory(.redo)
                await workspace.reviewUndoTask?.value
                #expect(workspace.jobOutcomes.contains { $0.phase == .failed && $0.message?.contains(newSidecar.lastPathComponent) == true })
                #expect(try Data(contentsOf: newSidecar) == Data([9]))
                #expect(try Data(contentsOf: original) == Data(first.utf8))
                #expect(!manager.fileExists(atPath: file(first, in: destination).path))
            }
        }
    }

    @Test(arguments: [false, true])
    func closedFolderKeepsTheSelectedTIFFThroughCopyAndReplay(useBrowserSnapshot: Bool) async throws {
        try await withWorkspace { workspace, root in
            let source = try makeFolder("Source", in: root)
            let destination = try makeFolder("Destination", in: root)
            let stem = "SlugClosed-" + UUID().uuidString
            defer { removeTrashedFixtures(stem, in: source) }
            let raw = source.appending(path: stem + ".NEF")
            let tiff = destination.appending(path: stem + ".tif")
            try Data([1]).write(to: raw)
            try Data([2]).write(to: tiff)
            _ = workspace.access.authorize(root)
            workspace.addTab(FolderLease(destination))
            let tab = try #require(workspace.activeTab)
            while let scan = tab.scanTask { await scan.value }
            let original = try #require(tab.captures.first)
            tab.choose(original.id, extending: false, toggling: false)
            tab.reference = original.id
            tab.scope = .selected
            workspace.addTab(FolderLease(source))
            let input = try #require(workspace.activeTab)
            while let scan = input.scanTask { await scan.value }
            workspace.close(tab)
            let photo = try #require(input.captures.first)
            let selection = PhotoFileSelection([photo], lease: input.lease)
            let target = PhotoDropDestination(destination, workspace: workspace)
            try #require(workspace.receivePhotoDrop(selection, into: target, move: false))
            await workspace.dropTransferTask?.value
            for step in ["copy", "undo", "redo"] {
                if step != "copy" {
                    workspace.runReviewHistory(step == "undo" ? .undo : .redo)
                    await workspace.reviewUndoTask?.value
                }
                if !useBrowserSnapshot { workspace.browser.forgetFolders { $0.path == destination.path } }
                try #require((workspace.browser.snapshot(for: destination) != nil) == useBrowserSnapshot)
                workspace.addTab(FolderLease(destination))
                let reopened = try #require(workspace.activeTab)
                while let scan = reopened.scanTask { await scan.value }
                let current = try #require(reopened.captures.first { $0.filename == tiff.lastPathComponent })
                #expect(reopened.captures.count == (step == "undo" ? 1 : 2))
                #expect(reopened.selection == [current.id])
                #expect(reopened.reference == current.id)
                #expect(reopened.focus == current.id)
                #expect(reopened.visible.map(\.id) == [current.id])
                workspace.activate(input)
                workspace.close(reopened)
            }
        }
    }

    @Test func lateReceiptUpdatesOnlyTheTabStillShowingThePreviousTIFF() async throws {
        try await withWorkspace { workspace, root in
            let folder = try makeFolder("Photos", in: root)
            try Data([1]).write(to: folder.appending(path: "Frame.tif"))
            let before = try await scanTestCaptures(in: folder)
            let old = try #require(before.first)
            let parent = ReviewTab(lease: FolderLease(root), includesSubfolders: true)
            parent.replaceCaptures(before, complete: true, marks: [:], ratings: [:])
            parent.selection = [old.id]
            parent.reference = old.id
            workspace.folderTabs.append(parent)
            try Data([2]).write(to: folder.appending(path: "Frame.NEF"))
            let after = try await scanTestCaptures(in: folder)
            let tiff = try #require(after.first { $0.filename == "Frame.tif" })
            let raw = try #require(after.first { $0.filename == "Frame.NEF" })
            let child = ReviewTab(lease: FolderLease(folder))
            child.replaceCaptures(after, complete: true, marks: [:], ratings: [:])
            child.selection = [raw.id]
            child.reference = raw.id
            workspace.folderTabs.append(child)
            workspace.marksStore.setLocalMark(LocalMark(label: .blue), for: raw.id)
            workspace.marksStore.setLocalMark(LocalMark(picked: true), for: tiff.id)

            _ = try workspace.followRegroupedPhotos([old.id: tiff])

            #expect(workspace.marksStore.entry(for: raw.id).localMark?.label == .blue)
            #expect(workspace.marksStore.entry(for: tiff.id).localMark?.picked == true)
            #expect(child.selection == [raw.id] && child.reference == raw.id)
            #expect(parent.selection == [tiff.id] && parent.reference == tiff.id)
        }
    }

    @Test(arguments: [false, true])
    func finderMoveKeepsLocalMarksWithTheSurvivingImages(includesJPEG: Bool) async throws {
        try await withWorkspace { workspace, root in
            let source = try makeFolder("Source", in: root)
            let destination = try makeFolder("Destination", in: root)
            let stem = "SlugFinder-" + UUID().uuidString
            defer { removeTrashedFixtures(stem, in: source) }
            let raw = source.appending(path: stem + ".NEF")
            let tiff = source.appending(path: stem + ".tif")
            let jpeg = source.appending(path: stem + ".JPG")
            try Data([1]).write(to: raw)
            try Data([2]).write(to: tiff)
            if includesJPEG { try Data([3]).write(to: jpeg) }
            _ = workspace.access.authorize(root)
            workspace.openDroppedFolders([FolderLease(destination)])
            await workspace.historyTask?.value
            await workspace.activeTab?.scanTask?.value
            let before = try await scanTestCaptures(in: source)
            let camera = try #require(before.first { $0.primary.url.lastPathComponent == raw.lastPathComponent })
            let developed = try #require(before.first { $0.filename == tiff.lastPathComponent })
            workspace.marksStore.setLocalMark(LocalMark(label: .blue, usesStemID: true), for: camera.id)
            workspace.marksStore.setLocalMark(LocalMark(picked: true, usesStemID: false), for: developed.id)
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            try #require(board.writeObjects([raw as NSURL]))
            try #require(workspace.receivePhotoDrop(board, into: destination, opensFolders: false, move: true))
            await workspace.dropTransferTask?.value
            for step in ["move", "undo", "redo"] {
                if step != "move" {
                    workspace.runReviewHistory(step == "undo" ? .undo : .redo)
                    await workspace.reviewUndoTask?.value
                }
                let remaining = try await scanTestCaptures(in: source)
                let outputs = try await scanTestCaptures(in: destination)
                let photo = try #require(remaining.first { $0.filename == tiff.lastPathComponent })
                let pick = workspace.marksStore.entry(for: photo.id).localMark
                #expect(pick?.picked == true && pick?.label == LocalLabel.none)
                let moved = step != "undo"
                #expect(outputs.count == (moved ? 1 : 0))
                let owner = try #require((includesJPEG || !moved ? remaining : outputs).first { $0.id != photo.id })
                #expect(workspace.marksStore.entry(for: owner.id).localMark?.label == .blue)
                if moved && includesJPEG, let output = outputs.first {
                    #expect(workspace.marksStore.entry(for: output.id).localMark == nil)
                }
                #expect(try Data(contentsOf: tiff) == Data([2]))
                if includesJPEG { #expect(try Data(contentsOf: jpeg) == Data([3])) }
            }
        }
    }

    @Test(arguments: [false, true])
    func finderDropKeepsSeparateSourcesAndExistingCompanionsApart(existingSidecar: Bool) async throws {
        try await withWorkspace { workspace, root in
            let source = try makeFolder("Source", in: root)
            let other = try makeFolder("Other", in: root)
            let destination = try makeFolder("Destination", in: root)
            let image = source.appending(path: "Frame.NEF")
            let sidecar = other.appending(path: "Frame.xmp")
            let notes = source.appending(path: "Notes")
            try Data([1]).write(to: image)
            try Data([2]).write(to: sidecar)
            try Data([3]).write(to: notes)
            try Data([4]).write(to: destination.appending(path: "Notes"))
            let existing = destination.appending(path: "Frame.xmp")
            if existingSidecar { try Data([5]).write(to: existing) }
            let operations = try #require(workspace.operations)
            let preview = try await operations.previewPhotoTransfer(
                groups: [PhotoCopyGroup(files: [image]), PhotoCopyGroup(files: [sidecar]), PhotoCopyGroup(files: [notes])],
                destination: destination
            )
            let blocked = try #require(preview.conflicts.first { $0.id == (existingSidecar ? 0 : 1) })
            #expect(blocked.replacementBlock != nil)
            let job = try #require(try await operations.confirmPhotoTransfer(preview, choices: preview.keepBothChoices))
            let result = try await operations.run(jobID: job.id)
            try #require(result.isComplete)
            let names = result.items.map { $0.destination.lastPathComponent }
            #expect(names == (existingSidecar ? ["Frame copy.NEF", "Frame copy 2.xmp", "Notes copy"]
                                             : ["Frame.NEF", "Frame copy.xmp", "Notes copy"]))
            #expect(try Data(contentsOf: destination.appending(path: "Notes")) == Data([4]))
            if existingSidecar { #expect(try Data(contentsOf: existing) == Data([5])) }
        }
    }

    @Test(arguments: [false, true], ["tif", "NEF"])
    func moveAndHistoryPreserveIndependentPhotos(destinationOpen: Bool, movedType: String) async throws {
        try await withWorkspace { w, root in
            let source = try makeFolder("Source", in: root)
            let destination = try makeFolder("Destination", in: root)
            let stem = "SlugMove-" + UUID().uuidString
            defer { removeTrashedFixtures(stem, in: source) }
            let moved = source.appending(path: stem + "." + movedType)
            let other = destination.appending(path: stem + (movedType == "tif" ? ".NEF" : ".tif"))
            try Data([1]).write(to: moved)
            try Data([2]).write(to: other)
            let captioned = !destinationOpen && movedType == "tif"
            if captioned {
                w.preferences.metadataWriteMode = .sidecar
                _ = try await XMPStore().apply(.init(caption: .set("Earlier")), to: moved.appendingPathExtension("xmp"), expected: .missing)
            }
            _ = w.access.authorize(root)
            w.transferWorkflow.reservations = [:]
            w.openDroppedFolders([FolderLease(source)])
            let input = try #require(w.activeTab)
            while let scan = input.scanTask { await scan.value }
            let photo = try #require(input.captures.first)
            let neighbor = try #require(try await scanTestCaptures(in: destination).first)
            var open: ReviewTab?
            if destinationOpen {
                w.addTab(FolderLease(destination))
                let tab = try #require(w.activeTab)
                while let scan = tab.scanTask { await scan.value }
                await tab.allRatingsTask?.value
                tab.choose(neighbor.id, extending: false, toggling: false)
                tab.reference = neighbor.id
                open = tab
            }
            w.marksStore.setLocalMark(LocalMark(picked: true, usesStemID: true), for: photo.id)
            w.marksStore.setLocalMark(LocalMark(picked: false, label: .blue, usesStemID: true), for: neighbor.id)
            let selection = w.freezePhotoDrag([photo], lease: input.lease)
            if captioned {
                await w.focusedMetadataTask?.value
                w.updateInspectorMetadata(photo, in: input, surfaceMode: .grid) { $0.caption = "Ready at drop" }
                try #require(w.drafts[photo.id]?.isDirty == true)
            }
            try #require(w.receivePhotoDrop(selection, into: PhotoDropDestination(destination, workspace: w), move: true))
            await w.dropTransferTask?.value
            try #require(w.reviewUndoHistory.next(.undo)?.name == "photo move")
            for step in ["move", "undo", "redo"] {
                if step == "undo", destinationOpen, movedType == "tif" {
                    let arrival = destination.appending(path: stem + ".png")
                    try Data([3]).write(to: arrival)
                    if let open {
                        w.scan(open)
                        while let scan = open.scanTask { await scan.value }
                        let sibling = try #require(open.captures.first { $0.filename == arrival.lastPathComponent })
                        #expect(w.marksStore.entry(for: sibling.id).localMark == nil)
                    }
                }
                if step != "move" {
                    w.runReviewHistory(step == "undo" ? .undo : .redo)
                    await w.reviewUndoTask?.value
                }
                if let tab = open {
                    w.scan(tab)
                    while let scan = tab.scanTask { await scan.value }
                    await tab.allRatingsTask?.value
                }
                let files = try await scanTestCaptures(in: destination)
                let resident = try #require(files.first { $0.filename == other.lastPathComponent })
                let current = step == "undo" ? try await scanTestCaptures(in: source) : files
                let relocated = try #require(current.first { $0.filename == moved.lastPathComponent })
                #expect(w.marksStore.entry(for: relocated.id).localMark?.picked == true, "\(step)")
                #expect(w.marksStore.entry(for: resident.id).localMark?.label == .blue, "\(step)")
                #expect(w.marksStore.entry(for: resident.id).localMark?.picked != true, "\(step)")
                if let tab = open {
                    #expect(tab.reference == resident.id, "\(step)")
                    #expect(tab.selection == [resident.id], "\(step)")
                }
                if captioned {
                    let xmp = relocated.primary.url.appendingPathExtension("xmp")
                    #expect(relocated.reviewSidecar == xmp)
                    #expect(try await w.metadata.read(xmp).metadata.caption == "Ready at drop")
                    #expect(!FileManager.default.fileExists(atPath: resident.sidecar.path))
                }
                #expect(try Data(contentsOf: other) == Data([2]))
                #expect(try Data(contentsOf: relocated.primary.url) == Data([1]))
            }
        }
    }

    @Test(arguments: [false, true])
    func moveUndoResolvesAnArrivalInAnUnopenedFolder(openBeforeUndo: Bool) async throws {
        try await withWorkspace { w, root in
            let source = try makeFolder("Source", in: root)
            let destination = try makeFolder("Destination", in: root)
            let stem = "SlugMove-" + UUID().uuidString
            defer { removeTrashedFixtures(stem, in: source) }
            let raw = destination.appending(path: stem + ".NEF")
            try Data([1]).write(to: source.appending(path: stem + ".tif"))
            _ = w.access.authorize(root)
            w.transferWorkflow.reservations = [:]
            w.openDroppedFolders([FolderLease(source)])
            let tab = try #require(w.activeTab)
            while let scan = tab.scanTask { await scan.value }
            let tiff = try #require(tab.captures.first)
            w.marksStore.setLocalMark(LocalMark(picked: true, usesStemID: true), for: tiff.id)
            let selection = PhotoFileSelection([tiff], lease: tab.lease)
            try #require(w.receivePhotoDrop(selection, into: PhotoDropDestination(destination, workspace: w), move: true))
            await w.dropTransferTask?.value
            let moved = try #require(try await scanTestCaptures(in: destination).first)
            try #require(w.marksStore.entry(for: moved.id).localMark?.picked == true)
            try Data([2]).write(to: raw)
            if openBeforeUndo {
                w.addTab(FolderLease(destination))
                let opened = try #require(w.activeTab)
                while let scan = opened.scanTask { await scan.value }
                let current = try #require(opened.captures.first { $0.filename == tiff.filename })
                #expect(w.marksStore.entry(for: current.id).localMark?.picked == true)
                #expect(w.marksStore.entry(for: moved.id).localMark == nil)
            }
            for direction in [ReviewHistoryDirection.undo, .redo, .undo] {
                w.runReviewHistory(direction)
                await w.reviewUndoTask?.value
                let atDestination = try await scanTestCaptures(in: destination)
                let neighbor = try #require(atDestination.first { $0.filename == raw.lastPathComponent })
                let current = direction == .undo ? try await scanTestCaptures(in: source) : atDestination
                let photo = try #require(current.first { $0.filename == tiff.filename })
                #expect(w.marksStore.entry(for: photo.id).localMark?.picked == true)
                #expect(w.marksStore.entry(for: neighbor.id).localMark == nil)
                #expect(try Data(contentsOf: raw) == Data([2]))
            }
        }
    }

    private func removeTrashedFixtures(_ stem: String, in source: URL) {
        if let trash = try? FileManager.default.url(for: .trashDirectory, in: .userDomainMask,
                                                    appropriateFor: source, create: false),
           let files = try? FileManager.default.contentsOfDirectory(at: trash, includingPropertiesForKeys: nil) {
            for file in files where file.lastPathComponent.hasPrefix(stem) {
                try? FileManager.default.removeItem(at: file)
            }
        }
    }

    @Test(arguments: [ReviewHistoryDirection.undo, .redo])
    func stoppedMoveReplayFollowsOnlyRetiredPhotos(_ direction: ReviewHistoryDirection) async throws {
        try await withFixture { access, root in
            let root = PhotoLibrary.reviewDirectory(for: root)
            let source = try makeFolder("Source", in: root)
            let destination = try makeFolder("Destination", in: root)
            let stem = "SlugStoppedMove-" + UUID().uuidString
            defer { removeTrashedFixtures(stem, in: source) }
            for name in ["A.JPG", "B.JPG"] {
                try Data(name.utf8).write(to: source.appending(path: stem + name))
            }
            let stop = OSAllocatedUnfairLock(initialState: false)
            let workspace = testWorkspace(supportDirectory: root.appending(path: "Support"), transferFault: { _, checkpoint in
                guard case .afterSourceTrash = checkpoint, stop.withLock({ $0 }) else { return }
                withUnsafeCurrentTask { $0?.cancel() }
            }, folderAccess: access)
            defer { for tab in workspace.tabs { workspace.close(tab) } }
            _ = workspace.access.authorize(root)
            workspace.transferWorkflow.reservations = [:]
            workspace.openDroppedFolders([FolderLease(destination)])
            await workspace.activeTab?.scanTask?.value
            let photos = try await scanTestCaptures(in: source)
            try #require(photos.count == 2)
            let lease = FolderLease(source)
            let labels = workspace.beginReviewAction("labels", leases: [lease], targets: Set(photos.map(\.id)))
            workspace.prepareMetadataReviewAction(labels, captures: photos)
            let marks = [LocalMark(label: .blue, usesStemID: true), LocalMark(label: .green, usesStemID: true)]
            for (photo, mark) in zip(photos, marks) { workspace.marksStore.setLocalMark(mark, for: photo.id) }
            workspace.finishMetadataReviewAction(labels, succeeded: true)
            let selection = PhotoFileSelection(photos, lease: lease)
            let drop = PhotoDropDestination(destination, workspace: workspace)
            try #require(workspace.receivePhotoDrop(selection, into: drop, move: true))
            await workspace.dropTransferTask?.value
            let action = try #require(workspace.reviewUndoHistory.next(.undo))
            let moved = try await scanTestCaptures(in: destination)
            try #require(moved.count == 2)

            @MainActor func replay(_ step: ReviewHistoryDirection) async {
                workspace.runReviewHistory(step)
                await workspace.reviewUndoTask?.value
                while let scan = workspace.activeTab?.scanTask { await scan.value }
            }
            if direction == .redo { await replay(.undo) }
            let (from, to) = direction == .undo ? (moved, photos) : (photos, moved)
            let (origin, output) = direction == .undo ? (destination, source) : (source, destination)
            let inverse: ReviewHistoryDirection = direction == .undo ? .redo : .undo
            stop.withLock { $0 = true }
            await replay(direction)
            stop.withLock { $0 = false }

            // Both copies exist, but only the first photo lost its original.
            try #require(workspace.reviewUndoHistory.next(inverse) === action)
            #expect(action.name == "Completed Changes")
            #expect(action.targets == [from[0].id, to[0].id, to[1].id])
            #expect(action.expectedMarks == [from[0].id: nil, to[0].id: marks[0]])
            let returned = try await scanTestCaptures(in: output)
            #expect(returned.map(\.id) == to.map(\.id))
            if direction == .undo { #expect(labels.metadataCaptures.map(\.primary) == returned.map(\.primary)) }
            #expect(workspace.marksStore.entry(for: from[0].id).localMark == nil)
            #expect(workspace.marksStore.entry(for: to[0].id).localMark == marks[0])
            #expect(workspace.marksStore.entry(for: from[1].id).localMark == marks[1])
            #expect(workspace.marksStore.entry(for: to[1].id).localMark == nil)

            await replay(inverse)
            let restored = try await scanTestCaptures(in: origin)
            #expect(restored.map(\.id) == from.map(\.id))
            #expect(try await scanTestCaptures(in: output).isEmpty)
            for index in from.indices {
                #expect(workspace.marksStore.entry(for: from[index].id).localMark == marks[index])
                #expect(workspace.marksStore.entry(for: to[index].id).localMark == nil)
            }
        }
    }

    @Test(arguments: [false, true])
    func moveReplayKeepsCompanionsAndStopsAtAConflictingFile(_ hasConflict: Bool) async throws {
        try await withWorkspace { workspace, root in
            let source = try makeFolder("Source", in: root)
            let destination = try makeFolder("Destination", in: root)
            let stem = "FrameReviewUndo-" + UUID().uuidString
            defer { removeTrashedFixtures(stem, in: source) }
            let files = ["NEF", "JPG", "xmp"].map { source.appending(path: stem).appendingPathExtension($0) }
            for (index, file) in files.enumerated() { try Data([UInt8(index + 1)]).write(to: file) }
            _ = workspace.access.authorize(root)
            workspace.transferWorkflow.reservations = [:]
            workspace.openDroppedFolders([FolderLease(destination)])
            await workspace.activeTab?.scanTask?.value
            let photo = try #require(try PhotoLibrary.currentCapture(containing: files[1]))
            let selection = PhotoFileSelection([photo], lease: FolderLease(source))
            try #require(workspace.receivePhotoDrop(selection, into: PhotoDropDestination(destination, workspace: workspace), move: true))
            await workspace.dropTransferTask?.value
            let action = try #require(workspace.reviewUndoHistory.next(.undo))
            #expect(action.name == "photo move")
            #expect(files.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })

            if hasConflict {
                let foreign = files[0]
                try Data([9]).write(to: foreign)
                workspace.runReviewHistory(.undo)
                await workspace.reviewUndoTask?.value
                #expect(try Data(contentsOf: foreign) == Data([9]))
                #expect(workspace.reviewUndoHistory.next(.undo) == nil)
                #expect(workspace.reviewUndoHistory.next(.redo) == nil)
                #expect(files.allSatisfy { FileManager.default.fileExists(atPath: destination.appending(path: $0.lastPathComponent).path) })
                return
            }

            workspace.runReviewHistory(.undo)
            await workspace.reviewUndoTask?.value
            #expect(workspace.reviewStatusMessage.text == "Undid photo move")
            for (index, file) in files.enumerated() {
                #expect(try Data(contentsOf: file) == Data([UInt8(index + 1)]))
                #expect(!FileManager.default.fileExists(atPath: destination.appending(path: file.lastPathComponent).path))
            }
            workspace.runReviewHistory(.redo)
            await workspace.reviewUndoTask?.value
            #expect(workspace.reviewStatusMessage.text == "Redid photo move")
            for (index, file) in files.enumerated() {
                #expect(!FileManager.default.fileExists(atPath: file.path))
                #expect(try Data(contentsOf: destination.appending(path: file.lastPathComponent)) == Data([UInt8(index + 1)]))
            }
        }
    }

    @Test func folderUndoAndRedoPreserveItsContents() async throws {
        try await withWorkspace { workspace, root in
            let source = try makeFolder("Source", in: root)
            let destination = try makeFolder("Destination", in: root)
            let bytes = Data([6, 7])
            try bytes.write(to: source.appending(path: "Image.JPG"))
            _ = workspace.access.authorize(root)
            workspace.transferWorkflow.reservations = [:]
            let drop = try #require(workspace.previewFolderDrop([source], into: destination))
            #expect(workspace.transferDroppedFolders(drop))
            await workspace.dropTransferTask?.value
            let moved = destination.appending(path: "Source").appending(path: "Image.JPG")
            #expect(try Data(contentsOf: moved) == bytes)
            workspace.runReviewHistory(.undo)
            await workspace.reviewUndoTask?.value
            #expect(workspace.reviewStatusMessage.text == "Undid folder move")
            #expect(try Data(contentsOf: source.appending(path: "Image.JPG")) == bytes)
            #expect(!FileManager.default.fileExists(atPath: moved.path))
            workspace.runReviewHistory(.redo)
            await workspace.reviewUndoTask?.value
            #expect(workspace.reviewStatusMessage.text == "Redid folder move")
            #expect(try Data(contentsOf: moved) == bytes)
        }
    }

    @Test func outboundDragOffersEveryVisibleSelectedPairAndItsXMP() async throws {
        try await withWorkspace { workspace, root in
            let folder = try makeFolder("Photos", in: root)
            for name in ["Keep.NEF", "Keep.JPG", "Keep.xmp", "Hidden.JPG", "Companion.ARW", "Companion.HEIC", "Companion.xmp"] {
                try Data([0]).write(to: folder.appending(path: name))
            }
            workspace.openDroppedFolders([try #require(FolderLease.droppedFolder(folder))])
            let tab = try #require(workspace.activeTab)
            await tab.scanTask?.value
            tab.selection = Set(tab.captures.map(\.id))
            workspace.setFilenameQuery("Keep", in: tab)
            let capture = try #require(tab.visible.first)

            let photos = workspace.capturesForDragging(capture)
            #expect(photos.map(\.filename) == ["Keep.NEF"])
            let files = ReviewPhotoDrag.outboundFiles(for: photos)
            #expect(files.map(\.url.lastPathComponent) == ["Keep.NEF", "Keep.JPG", "Keep.xmp"])
            let single = ReviewPhotoDrag.previewLabels(filename: capture.filename, photoCount: photos.count, files: files)
            #expect(single.title == "Keep.NEF")
            #expect(single.detail == "NEF + JPG · XMP")

            workspace.setFilenameQuery("Companion", in: tab)
            let rawCapture = try #require(tab.visible.first { $0.filename == "Companion.ARW" })
            let rawPhotos = workspace.capturesForDragging(rawCapture)
            let raw = ReviewPhotoDrag.previewLabels(filename: rawCapture.filename, photoCount: rawPhotos.count,
                                                     files: ReviewPhotoDrag.outboundFiles(for: rawPhotos))
            #expect(raw.title == "Companion.ARW")
            #expect(raw.detail == "ARW · XMP")
            let developed = try #require(tab.visible.first { $0.filename == "Companion.HEIC" })
            #expect(ReviewPhotoDrag.outboundFiles(for: workspace.capturesForDragging(developed)).map(\.url) == [developed.primary.url])

            workspace.setFilenameQuery("", in: tab)
            #expect(tab.selection.isEmpty)
            workspace.selectAll()
            let batch = workspace.capturesForDragging(capture)
            let batchFiles = ReviewPhotoDrag.outboundFiles(for: batch)
            let multiple = ReviewPhotoDrag.previewLabels(filename: capture.filename, photoCount: batch.count, files: batchFiles)
            #expect(multiple.title == "\(4.formatted()) photos")
            let expected = "ARW, NEF, HEIC, \(2.formatted())\u{00A0}JPG, \(2.formatted())\u{00A0}XMP"
            #expect(multiple.detail == expected)
        }
    }

    private func withWorkspace(_ test: (Workspace, URL) async throws -> Void) async throws {
        try await withFixture { access, root in
            let workspace = makeWorkspace(access: access, root: root)
            defer { for tab in workspace.tabs { workspace.close(tab) } }
            try await test(workspace, root)
            await workspace.focusedMetadataTask?.value
            await workspace.historyTask?.value
        }
    }

    private func withFixture(_ test: (FolderAccess, URL) async throws -> Void) async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = testDefaultsDomain("FrameReview.FolderDropTests.\(UUID())")
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        try await test(FolderAccess(defaults: defaults), root)
    }

    private func makeWorkspace(access: FolderAccess, root: URL) -> Workspace {
        testWorkspace(
            supportDirectory: root.appendingPathComponent("Support", isDirectory: true),
            folderAccess: access
        )
    }

    private func openDropWindow(_ workspace: Workspace) -> NSWindow {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 30, y: 30, width: 480, height: 260), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        workspace.windowRouter.register(window, as: .contactSheet)
        window.orderFront(nil)
        return window
    }

    private func closeDropWindow(_ window: NSWindow, workspace: Workspace) {
        workspace.cancelPhotoTransferConflict()
        workspace.windowRouter.register(nil, as: .contactSheet)
        window.close()
    }

    private func eventually(timeout: Duration = .seconds(2), _ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while !condition(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    private func makeRoot() throws -> URL {
        try makeFolder("frame-review-drop-test-\(UUID())", in: testTemporaryDirectory)
    }

    private func makeFolder(_ name: String, in parent: URL) throws -> URL {
        let folder = parent.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        return folder
    }
}

private final class DeferredFileURLProvider {
    private typealias Completion = @Sendable (Data?, (any Error)?) -> Void
    private let completion = OSAllocatedUnfairLock<Completion?>(initialState: nil)
    let provider = NSItemProvider()

    init() {
        provider.registerDataRepresentation(
            forTypeIdentifier: UTType.fileURL.identifier, visibility: .all
        ) { [completion] handler in
            completion.withLock { $0 = handler }
            return nil
        }
    }

    var isWaiting: Bool { completion.withLock { $0 != nil } }

    func deliver(_ url: URL) -> Bool {
        let handler = completion.withLock { callback in
            let handler = callback
            callback = nil
            return handler
        }
        handler?(url.dataRepresentation, nil)
        return handler != nil
    }
}

extension FolderDropTests {
    @Test(arguments: [nil, .copy, .move] as [FileTransferAction?])
    func internalDropIncludesSidecarFromEarlierQueuedSave(folderAction: FileTransferAction?) async throws {
        try await withWorkspace { w, root in
            let source = try makeFolder("Source", in: root)
            let destination = try makeFolder("Dest", in: root)
            _ = w.access.authorize(root)
            let photo = source.appending(path: "Frame.JPG")
            try Data([1]).write(to: photo)
            w.openDroppedFolders([FolderLease(source)])
            let tab = try #require(w.activeTab)
            await tab.scanTask?.value
            await w.historyTask?.value
            let original = try #require(tab.captures.first)
            // Hold the metadata queue for this capture until after the drop is accepted.
            let gate = AsyncStream<Void>.makeStream()
            defer { gate.continuation.finish() }
            let waiting = w.enqueueMetadata(.save(UUID(), .sidecar), captures: [original]) { _ in
                for await _ in gate.stream { break }
                try? Data([5]).write(to: source.appending(path: "Frame.xmp"))
            }
            let output: URL
            if let folderAction {
                let drop = try #require(w.previewFolderDrop([source], into: destination, action: folderAction))
                try #require(w.transferDroppedFolders(drop))
                output = destination.appending(path: source.lastPathComponent)
            } else {
                try #require(w.receivePhotoDrop(PhotoFileSelection([original], lease: tab.lease),
                                                into: PhotoDropDestination(destination, workspace: w), move: false))
                output = destination
            }
            await Task.yield()
            try #require(w.dropTransferTask != nil)
            gate.continuation.finish()
            await waiting.value
            await w.dropTransferTask?.value
            #expect(try Data(contentsOf: output.appending(path: "Frame.JPG")) == Data([1]))
            #expect(try Data(contentsOf: output.appending(path: "Frame.xmp")) == Data([5]))
            #expect(FileManager.default.fileExists(atPath: source.path) == (folderAction != .move))
        }
    }
}

extension FolderDropTests {
    @Test(arguments: ["JPG", "HIF"])
    func finderPhotosResolvePairsWithoutImportingOrSelectingCompanions(_ suffix: String) async throws {
        try await withWorkspace { workspace, root in
            let folder = try makeFolder("One", in: root)
            let other = try makeFolder("Two", in: root)
            let files = ["A.JPG", "B.NEF", "B.\(suffix)", "B.xmp", "B.WAV", "B.acr", "C.JPG"].map { folder.appending(path: $0) }
            let last = other.appending(path: "C.JPG")
            for file in files + [last] { try Data([1]).write(to: file) }
            let request = FinderDocuments([files[2], files[1], files[3], files[2], last])
            #expect(request.groups.map(\.photos.count) == [2, 1])
            workspace.commandPalette = .startup
            await workspace.openFinderDocuments(request)
            let tab = try #require(workspace.activeTab)
            await tab.scanTask?.value
            #expect(workspace.commandPalette == nil)
            #expect(workspace.sidebarRoots.roots.map(\.path) == [folder.path, other.path])
            let pair = try #require(tab.focused)
            #expect(pair.isPair && tab.selection == [pair.id])
            let title = ReviewTitleDragTarget.photo(FrozenMenuTarget(workspace: workspace, tab: tab, capture: pair))
            let drag = try #require(title.displayedCapture())
            #expect(Set(ReviewPhotoDrag.outboundFiles(for: drag.captures).map { $0.url.resolvingSymlinksInPath().path })
                    == Set(files[1...5].map { $0.resolvingSymlinksInPath().path }))
            workspace.setFilenameQuery("A.JPG", in: tab)
            await workspace.openFinderDocuments(FinderDocuments([files[6], files[2]]))
            await tab.scanTask?.value
            #expect(tab.focused?.filename == "C.JPG")
            #expect(tab.selection.count == 2)
            #expect(title.displayedCapture() == nil)
            #expect(workspace.dropTransferTask == nil && workspace.dialog == nil)
            #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).count == files.count)
            workspace.openDroppedFolders([FolderLease(other)])
            let next = try #require(workspace.activeTab)
            await next.scanTask?.value
            #expect(next.focused?.primary.url.resolvingSymlinksInPath().path == last.resolvingSymlinksInPath().path)
            #expect(next.selection.count == 1)
        }
    }

    @Test func finderPreservesRequestOrderAcrossCaseVariants() async throws {
        try await withWorkspace { workspace, root in
            let folder = try makeFolder("Case", in: root)
            let sensitive = PhotoLibrary.caseSensitiveNames(at: folder)
            let names = sensitive ? ["A.JPG", "B.jpg", "B.JPG"] : ["A.JPG", "B.jpg"]
            for name in names { try Data([1]).write(to: folder.appending(path: name)) }
            let request = ["B.JPG", "A.JPG", "B.jpg"].map { folder.appending(path: $0) }
            await workspace.openFinderDocuments(FinderDocuments(request))
            let tab = try #require(workspace.activeTab)
            await tab.scanTask?.value
            #expect(tab.focused?.filename == (sensitive ? "B.JPG" : "B.jpg"))
            #expect(tab.selection.count == names.count)
            #expect(workspace.notice == nil)
        }
    }

    @Test func finderSelectionEndsAnExistingFilenameSearch() async throws {
        try await withWorkspace { workspace, root in
            let folder = try makeFolder("Search", in: root)
            let b = folder.appending(path: "B.JPG")
            try Data([1]).write(to: folder.appending(path: "A.JPG"))
            try Data([2]).write(to: b)
            workspace.openDroppedFolders([FolderLease(folder)])
            let tab = try #require(workspace.activeTab)
            await tab.scanTask?.value
            let window = openDropWindow(workspace)
            defer { closeDropWindow(window, workspace: workspace) }
            let field = FilenameFindTextField(frame: NSRect(x: 10, y: 10, width: 240, height: 24))
            window.contentView?.addSubview(field)
            field.stringValue = "A.JPG"
            workspace.setFilenameQuery(field.stringValue, in: tab)
            try #require(window.makeFirstResponder(field))
            try #require(window.firstResponder is NSTextView)

            await workspace.openFinderDocuments(FinderDocuments([b]))
            let opened = try #require(workspace.activeTab)
            await opened.scanTask?.value
            let photo = try #require(opened.captures.first { $0.filename == "B.JPG" })
            #expect(opened.filenameQuery.isEmpty)
            #expect(opened.focus == photo.id)
            #expect(opened.selection == [photo.id])
            #expect(workspace.notice == nil)
        }
    }

    @Test(arguments: [true, false])
    func finishFinderSelectionDoesNotHijackPendingEditOrModal(modal: Bool) async throws {
        try await withWorkspace { workspace, root in
            let folder = try makeFolder("Protect", in: root)
            let a = folder.appending(path: "A.JPG")
            let b = folder.appending(path: "B.JPG")
            try Data([1]).write(to: a)
            try Data([2]).write(to: b)
            workspace.openDroppedFolders([FolderLease(folder)])
            let tab = try #require(workspace.activeTab)
            await tab.scanTask?.value
            let first = try #require(tab.captures.first { $0.filename == "A.JPG" })
            tab.choose(first.id, extending: false, toggling: false)
            workspace.setFilenameQuery("A.JPG", in: tab)

            tab.pendingFinderPhotos = [b]
            let window = openDropWindow(workspace)
            defer { closeDropWindow(window, workspace: workspace) }
            if modal {
                workspace.folderRenameInProgress = true
            } else {
                let editor = NSTextView(frame: window.contentView!.bounds)
                window.contentView?.addSubview(editor)
                try #require(window.makeFirstResponder(editor))
            }
            workspace.finishFinderSelection(in: tab)
            #expect(tab.pendingFinderPhotos.isEmpty)
            #expect(workspace.notice?.contains("try Open With again") == true)
            if !modal { #expect(window.firstResponder is NSTextView) }
            #expect(tab.filenameQuery == "A.JPG")
            #expect(tab.focus == first.id)
            #expect(tab.selection == [first.id])
            workspace.folderRenameInProgress = false
        }
    }

    @Test func newerClipboardContentWinsWhilePhotoCopyWaitsForMetadata() async throws {
        try await withWorkspace { workspace, root in
            let folder = try makeFolder("Pending", in: root)
            try Data([1]).write(to: folder.appending(path: "Frame.JPG"))
            workspace.openDroppedFolders([FolderLease(folder)])
            let tab = try #require(workspace.activeTab)
            await tab.scanTask?.value
            await workspace.historyTask?.value
            let photo = try #require(tab.captures.first)
            let gate = AsyncStream<Void>.makeStream()
            defer { gate.continuation.finish() }
            let waiting = workspace.enqueueMetadata(.save(UUID(), .sidecar), captures: [photo]) { _ in
                for await _ in gate.stream { break }
            }
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            let copy = try #require(workspace.copyToClipboard([photo], board: board))
            await Task.yield()
            board.clearContents()
            board.setString("Newer text", forType: .string)
            gate.continuation.finish()
            await waiting.value
            #expect(await copy.value == false)
            #expect(board.string(forType: .string) == "Newer text")
        }
    }

    @Test func clipboardOffersAllFilesAndOnePrimaryNamePerCapture() async throws {
        try await withWorkspace { w, root in
            let folder = try makeFolder("Source", in: root)
            let names = ["São Paulo 1.JPG", "São Paulo 1.xmp", "東京.NEF", "東京.JPG", "東京.WAV"]
            for name in names where !name.hasSuffix(".xmp") { try Data([1]).write(to: folder.appending(path: name)) }
            let sidecar = folder.appending(path: names[1])
            let before = try await w.metadata.read(sidecar)
            _ = try await w.metadata.apply(XMPPatch(caption: .set("Clipboard test")), to: sidecar, expected: before.version)
            w.openDroppedFolders([FolderLease(folder)])
            let tab = try #require(w.activeTab)
            await tab.scanTask?.value
            await w.historyTask?.value
            w.selectAll(surfaceMode: .grid)
            let targets = w.fileTargets(in: .grid)
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            try Data("Outside edit".utf8).write(to: sidecar, options: .atomic)
            let added = folder.appending(path: "東京.XMP")
            try Data([4]).write(to: added)
            let copy = try #require(w.copyToClipboard(targets, board: board))
            w.clearSelection(surfaceMode: .grid)
            #expect(await copy.value, "Copy failed. \(w.notice ?? "No notice")")
            let urls = try #require(board.readObjects(forClasses: [NSURL.self]) as? [URL])
            #expect(Set(urls.map(\.lastPathComponent)) == Set(names + [added.lastPathComponent]))
            #expect(urls.first == targets.first?.primary.url)
            #expect(board.string(forType: .string) == targets.map(\.filename).joined(separator: "\n"))
            let unchanged = board.changeCount
            try Data([3, 4]).write(to: targets[0].primary.url, options: .atomic)
            let stale = try #require(w.copyToClipboard(targets, board: board))
            #expect(await stale.value == false)
            #expect(board.changeCount == unchanged)
        }
    }
}
