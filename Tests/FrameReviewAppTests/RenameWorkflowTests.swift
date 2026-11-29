import Foundation
import FrameReviewCore
import Testing
@testable import FrameReviewApp

@MainActor
struct RenameWorkflowTests {
    @Test func setupUsesVisibleSelectionAndRealExtensionsBeforeCheckingCompanions() async throws {
        let fixture = try RenameFixture()
        defer { fixture.remove() }
        let raw = try fixture.photo("Keep_01.NEF")
        let raster = try fixture.photo("Keep_01.jPeG")
        let next = try fixture.photo("Keep_02.HeIc")
        let hidden = try fixture.photo("Other.JPG")
        let tab = await fixture.open()
        tab.selection = Set(tab.captures.map(\.id))
        tab.filenameQuery = "Keep_"
        tab.updateVisible(marks: [:], ratings: [:])

        fixture.workspace.beginRename()
        let draft = try #require(fixture.workspace.dialog)
        #expect(!draft.preparing)
        #expect(draft.plan == nil)
        #expect(draft.renameCaptures.map(\.filename) == [raw.lastPathComponent, next.lastPathComponent])
        draft.prefix = "Desk_"
        draft.start = 7
        draft.padding = 2
        #expect(draft.renameExamples.map(\.source.lastPathComponent) ==
                [raw.lastPathComponent, raster.lastPathComponent, next.lastPathComponent])
        #expect(draft.renameExamples.map(\.destination) == ["Desk_07.NEF", "Desk_07.jPeG", "Desk_08.HeIc"])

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

    @Test func inlineRenameKeepsBothImagesAndTheSidecarUnderAnExactStem() async throws {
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
        let request = try #require(fixture.workspace.renamePhotoInline(capture, name: "A new name.NEF", in: tab))
        await request.value
        await fixture.workspace.transferTask?.value
        await tab.scanTask?.value
        #expect(fixture.workspace.currentJob?.isComplete == true)
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.source.path).sorted()
            == ["A new name.JPG", "A new name.NEF", "A new name.xmp"])
        #expect(tab.focused?.filename == "A new name.NEF")
        #expect(fixture.workspace.currentSelection.map(\.filename) == ["A new name.NEF"])
    }

    @Test func changedOptionsAndDismissedDraftCannotPublishOrCommitAnOldPlan() async throws {
        let fixture = try RenameFixture()
        defer { fixture.remove() }
        let photo = try fixture.photo("Original.JpG")
        let tab = await fixture.open()
        tab.selection = Set(tab.captures.map(\.id))
        fixture.workspace.beginRename()
        let first = try #require(fixture.workspace.dialog)
        first.prefix = "Old_"
        let checking = try #require(fixture.workspace.previewTransfer(first))
        first.prefix = "New_"
        await checking.value
        #expect(first.plan == nil)

        let settled = try #require(fixture.workspace.previewTransfer(first))
        await settled.value
        #expect(first.plan?.items.first?.destination.lastPathComponent == "New_0001.JpG")
        first.start = 12
        #expect(fixture.workspace.commitTransfer(first) == nil)
        first.start = 1

        fixture.workspace.cancelTransferDraft(first)
        fixture.workspace.beginRename()
        #expect(fixture.workspace.dialog !== first)
        #expect(fixture.workspace.commitTransfer(first) == nil)
        #expect(!fixture.workspace.runningTransfer)
        #expect(try Data(contentsOf: photo) == Data([1]))
    }

    @Test(arguments: ["Original.JPG", "Original.xmp"])
    func atomicReplacementBeforeReviewCannotBecomeARenamePlan(_ name: String) async throws {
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
        let draft = try #require(fixture.workspace.dialog)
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

    @Test func sidecarArrivingAfterReviewBlocksTheRenameBeforeAnyPersistence() async throws {
        let fixture = try RenameFixture()
        defer { fixture.remove() }
        let raw = try fixture.photo("Original.NEF")
        let raster = try fixture.photo("Original.JPG")
        let tab = await fixture.open()
        tab.selection = Set(tab.captures.map(\.id))
        fixture.workspace.beginRename()
        let draft = try #require(fixture.workspace.dialog)
        draft.prefix = "Renamed_"
        let checking = try #require(fixture.workspace.previewTransfer(draft))
        await checking.value
        let plan = try #require(draft.plan)
        #expect(plan.items.count == 2)

        let sidecar = try fixture.photo("Original.xmp")
        let confirmation = try #require(fixture.workspace.commitTransfer(draft))
        await confirmation.value
        #expect(fixture.workspace.dialog === draft)
        #expect(draft.plan == nil)
        #expect(draft.error?.contains(sidecar.lastPathComponent) == true)
        #expect(fixture.workspace.currentJob == nil)
        #expect(fixture.workspace.transferReservations?[plan.id] == nil)
        let jobs = try await fixture.workspace.operations?.jobs()
        #expect(jobs?.isEmpty == true)
        for original in [raw, raster, sidecar] {
            #expect(try Data(contentsOf: original) == Data([1]))
        }
        for item in plan.items {
            #expect(!FileManager.default.fileExists(atPath: item.destination.path))
        }
        await fixture.workspace.historyTask?.value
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
        workspace.setPickedForSelection(true)

        workspace.addTab(FolderLease(childB), activateTab: false)
        let childTab = try #require(workspace.tabs.last)
        defer { workspace.close(childTab) }
        await childTab.scanTask?.value
        childTab.choose(originalB.id, extending: false, toggling: false)

        workspace.beginRename()
        let draft = try #require(workspace.dialog)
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
        #expect(childTab.focused?.id == renamedB.id)
        #expect(workspace.saved.marks[renamedA.id]?.picked == true)
        #expect(workspace.saved.marks[renamedB.id]?.picked == true)
        #expect(!tab.isRenaming)
        #expect(!childTab.isRenaming)
        await workspace.writeTask?.value
        await workspace.historyTask?.value
    }

    @MainActor private struct RenameFixture {
        let workspace: Workspace
        let source: URL
        let root: URL

        init() throws {
            root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
            source = root.appending(path: "Source", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
            workspace = Workspace(supportDirectory: root.appending(path: "Support"))
        }

        func photo(_ name: String) throws -> URL {
            let url = source.appending(path: name)
            try Data([1]).write(to: url)
            return url
        }

        func open() async -> ReviewTab {
            let tab = ReviewTab(lease: FolderLease(source))
            workspace.tabs = [tab]
            workspace.activeID = tab.id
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
