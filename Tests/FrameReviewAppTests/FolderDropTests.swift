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
            let lease = try #require(FolderLease.droppedFolder(folder))
            workspace.openDroppedFolders([lease])
            await workspace.activeTab?.scanTask?.value
            let provider = NSItemProvider(object: photo as NSURL)

            try #require(workspace.receivePhotoDrop([provider], into: folder, opensFolders: true, move: false))
            let copy = folder.appendingPathComponent(photo.lastPathComponent)
            try #require(await eventually(timeout: .seconds(6)) { workspace.jobOutcomes.contains { $0.headline == "Photos Copied" } })
            #expect(try Data(contentsOf: copy) == bytes)
            #expect(try Data(contentsOf: photo) == bytes)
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

    @Test func droppedPairsKeepOneStemWhenTheirDestinationNameCollides() async throws {
        try await withWorkspace { workspace, root in
            let destination = try makeFolder("Destination", in: root)
            let filenames = ["Capture.NEF", "Capture.JPG", "Capture.xmp"]
            let urls = try filenames.enumerated().map { index, name in
                let url = root.appending(path: name)
                try Data([UInt8(index + 1)]).write(to: url)
                return url
            }
            let existing = destination.appending(path: "Capture.JPG")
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

    @Test(arguments: [nil, .keepBoth, .skip] as [PhotoTransferConflictChoice?], [false, true])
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
                try bytes.write(to: destination.appending(path: original.lastPathComponent))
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
            if choice == .skip {
                let option = try #require(NSEvent.keyEvent(with: .flagsChanged, location: .zero, modifierFlags: .option,
                                                          timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: alert.window.windowNumber,
                                                          context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 58))
                NSApp.sendEvent(option)
                #expect(alert.buttons[0].title == "Keep Both")
            }
            if choice == nil || choice == .skip {
                alert.buttons[1].performClick(nil)
            } else {
                alert.suppressionButton?.state = .on
                alert.buttons[0].performClick(nil)
            }
            try #require(await eventually { workspace.dropTransferTask == nil })
            for (index, original) in originals.enumerated() {
                let bytes = Data([UInt8(index + 1)])
                #expect(try Data(contentsOf: destination.appending(path: original.lastPathComponent)) == bytes)
                let kept = destination.appending(path: stems[index] + " copy.JPG")
                if choice != .keepBoth {
                    #expect(try Data(contentsOf: original) == bytes)
                    #expect(!FileManager.default.fileExists(atPath: kept.path))
                } else {
                    #expect(FileManager.default.fileExists(atPath: original.path) != move)
                    #expect(try Data(contentsOf: kept) == bytes)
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
                workspace.duplicateSelectedPhotos([capture])
                await workspace.dropTransferTask?.value
                await workspace.activeTab?.scanTask?.value
            }
            let names = try FileManager.default.contentsOfDirectory(atPath: source.path)
            #expect(Set(names) == ["Frame.JPG", "Frame copy.JPG", "Frame copy 2.JPG"])
        }
    }

    @Test(arguments: [false, true])
    func moveReplayKeepsCompanionsAndStopsAtAConflictingFile(_ hasConflict: Bool) async throws {
        try await withWorkspace { workspace, root in
            let source = try makeFolder("Source", in: root)
            let destination = try makeFolder("Destination", in: root)
            let stem = "FrameReviewUndo-" + UUID().uuidString
            defer {
                if let trash = try? FileManager.default.url(for: .trashDirectory, in: .userDomainMask,
                                                            appropriateFor: source, create: false),
                   let files = try? FileManager.default.contentsOfDirectory(at: trash, includingPropertiesForKeys: nil) {
                    for file in files where file.lastPathComponent.hasPrefix(stem) {
                        try? FileManager.default.removeItem(at: file)
                    }
                }
            }
            let files = ["NEF", "JPG", "xmp"].map { source.appending(path: stem).appendingPathExtension($0) }
            for (index, file) in files.enumerated() { try Data([UInt8(index + 1)]).write(to: file) }
            _ = workspace.access.authorize(root)
            workspace.transferWorkflow.reservations = [:]
            workspace.openDroppedFolders([FolderLease(destination)])
            await workspace.activeTab?.scanTask?.value
            let pasteboard = NSPasteboard.withUniqueName()
            defer { pasteboard.releaseGlobally() }
            #expect(pasteboard.writeObjects([files[1] as NSURL]))
            try #require(workspace.receivePhotoDrop(pasteboard, into: destination, opensFolders: false, move: true))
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
            let heicCapture = try #require(tab.visible.first)
            let heicPhotos = workspace.capturesForDragging(heicCapture)
            let heic = ReviewPhotoDrag.previewLabels(filename: heicCapture.filename, photoCount: heicPhotos.count,
                                                     files: ReviewPhotoDrag.outboundFiles(for: heicPhotos))
            #expect(heic.title == "Companion.ARW")
            #expect(heic.detail == "ARW + HEIC · XMP")

            workspace.setFilenameQuery("", in: tab)
            #expect(tab.selection.isEmpty)
            workspace.selectAll()
            let batch = workspace.capturesForDragging(capture)
            let batchFiles = ReviewPhotoDrag.outboundFiles(for: batch)
            let multiple = ReviewPhotoDrag.previewLabels(filename: capture.filename, photoCount: batch.count, files: batchFiles)
            #expect(multiple.title == "\(3.formatted()) photos")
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
        let suite = "FrameReview.FolderDropTests.\(UUID())"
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
        try makeFolder("frame-review-drop-test-\(UUID())", in: FileManager.default.temporaryDirectory)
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
    @Test(arguments: [false, true])
    func internalDropRevalidatesFrozenFilesAfterWaitingForMetadata(replaced: Bool) async throws {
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
            let edit = PendingMetadataEdit([original], value: .rating(1), policy: .sidecar,
                                           order: .sidecarRAWJPEG, lease: tab.lease)
            let gate = AsyncStream<Void>.makeStream()
            defer { gate.continuation.finish() }
            let waiting = w.metadataSaves.enqueue(edit) {
                for await _ in gate.stream { break }
            } finished: { _ in }
            try #require(w.receivePhotoDrop(PhotoDropSelection([original], lease: tab.lease),
                                            into: PhotoDropDestination(destination, workspace: w), move: false))
            await Task.yield()
            try #require(w.dropTransferTask != nil)
            if replaced {
                try Data([7, 8, 9]).write(to: photo, options: .atomic)
                w.refresh()
                await tab.scanTask?.value
                let current = try #require(tab.captures.first)
                try #require(current.id == original.id && current.primary != original.primary)
            }
            gate.continuation.finish()
            await waiting.value
            await w.dropTransferTask?.value
            let output = try? Data(contentsOf: destination.appending(path: "Frame.JPG"))
            if replaced { #expect(output == nil) }
            else { #expect(output == Data([1])) }
        }
    }
}

extension FolderDropTests {
    @Test func finderPhotosResolvePairsWithoutImportingOrSelectingCompanions() async throws {
        try await withWorkspace { workspace, root in
            let folder = try makeFolder("One", in: root)
            let other = try makeFolder("Two", in: root)
            let files = ["A.JPG", "B.NEF", "B.JPG", "B.xmp", "B.WAV", "B.acr", "C.JPG"].map { folder.appending(path: $0) }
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

    @Test func newerClipboardContentWinsWhilePhotoCopyWaitsForMetadata() async throws {
        try await withWorkspace { workspace, root in
            let folder = try makeFolder("Pending", in: root)
            try Data([1]).write(to: folder.appending(path: "Frame.JPG"))
            workspace.openDroppedFolders([FolderLease(folder)])
            let tab = try #require(workspace.activeTab)
            await tab.scanTask?.value
            await workspace.historyTask?.value
            let photo = try #require(tab.captures.first)
            let edit = PendingMetadataEdit([photo], value: .rating(2), policy: .sidecar,
                                           order: .sidecarRAWJPEG, lease: tab.lease)
            let gate = AsyncStream<Void>.makeStream()
            defer { gate.continuation.finish() }
            let waiting = workspace.metadataSaves.enqueue(edit) {
                for await _ in gate.stream { break }
            } finished: { _ in }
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
            let targets = w.fileTargets(in: .grid, scope: .copyOrReveal)
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            let copy = try #require(w.copyToClipboard(targets, board: board))
            w.clearSelection(surfaceMode: .grid)
            #expect(await copy.value, "Copy failed. \(w.notice ?? "No notice")")
            let urls = try #require(board.readObjects(forClasses: [NSURL.self]) as? [URL])
            #expect(urls == ReviewPhotoDrag.outboundFiles(for: targets).map(\.url))
            #expect(Set(urls.map(\.lastPathComponent)) == Set(names))
            #expect(board.string(forType: .string) == targets.map(\.filename).joined(separator: "\n"))
            let unchanged = board.changeCount
            try Data([3, 4]).write(to: targets[0].primary.url, options: .atomic)
            let stale = try #require(w.copyToClipboard(targets, board: board))
            #expect(await stale.value == false)
            #expect(board.changeCount == unchanged)
        }
    }
}
