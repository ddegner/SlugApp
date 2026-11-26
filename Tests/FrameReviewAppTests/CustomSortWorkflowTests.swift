import Foundation
import FrameReviewCore
import Testing
@testable import FrameReviewApp

@MainActor
struct CustomSortWorkflowTests {
    @Test func reusesSavedCriteriaReverseAndSelectionAcrossFolderReopen() async throws {
        let (root, photos, support) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = Workspace(supportDirectory: support)
        workspace.addTab(FolderLease(photos))
        let tab = try #require(workspace.activeTab)
        await tab.scanTask?.value
        var presets = workspace.saved.reviewSortPresets
        let slot = 4
        presets[slot - 1].name = "  Small First  "
        presets[slot - 1].secondary = "{filename}"
        presets[slot - 1].reverseSecondary = true
        try workspace.saveCustomSorts(presets)
        workspace.selectCustomSort(workspace.saved.reviewSortPresets[slot - 1], in: tab)
        await tab.customSortTask?.value
        #expect(workspace.reviewSortTitle(for: tab) == "Small First")
        #expect(tab.visible.map(\.filename) == ["take C.jpg", "take B.jpg", "take A.jpg"])
        let chosen = try #require(tab.visible.first)
        workspace.select(chosen.id)
        tab.reverse = true
        workspace.changeFilters()
        #expect(tab.visible.map(\.filename) == ["take A.jpg", "take B.jpg", "take C.jpg"])
        #expect(tab.focused?.id == chosen.id)
        #expect(await workspace.flushPendingSaves()?.value == true)
        workspace.close(tab)

        let reopened = Workspace(supportDirectory: support)
        reopened.addTab(FolderLease(photos))
        let restored = try #require(reopened.activeTab)
        defer { reopened.close(restored) }
        await restored.scanTask?.value
        await restored.customSortTask?.value
        #expect(restored.sort == .custom)
        #expect(restored.customSortSlot == slot)
        #expect(restored.reverse)
        #expect(restored.focused?.id == chosen.id)
        #expect(reopened.reviewSortTitle(for: restored) == "Small First")
        #expect(restored.visible.map(\.filename) == ["take A.jpg", "take B.jpg", "take C.jpg"])
    }

    @Test func retagsAndCancelsObsoleteSortsWithoutRetargetingSelection() async throws {
        let (root, photos, support) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = Workspace(supportDirectory: support)
        workspace.addTab(FolderLease(photos))
        let tab = try #require(workspace.activeTab)
        defer { workspace.close(tab) }
        await tab.scanTask?.value
        let target = try #require(tab.visible.first)
        workspace.select(target.id)
        workspace.selectCustomSort(workspace.saved.reviewSortPresets[2], in: tab)
        await tab.customSortTask?.value
        #expect(tab.visible.map(\.filename) == ["take A.jpg", "take B.jpg", "take C.jpg"])
        workspace.togglePick(surfaceMode: .grid)
        await tab.customSortTask?.value
        #expect(tab.visible.map(\.filename) == ["take B.jpg", "take C.jpg", "take A.jpg"])
        #expect(workspace.currentSelection.map(\.id) == [target.id])

        tab.sort = .filename
        workspace.changeFilters()
        workspace.togglePick(surfaceMode: .grid)
        workspace.selectCustomSort(workspace.saved.reviewSortPresets[2], in: tab)
        await tab.customSortTask?.value
        #expect(tab.visible.map(\.filename) == ["take A.jpg", "take B.jpg", "take C.jpg"])

        workspace.selectCustomSort(workspace.saved.reviewSortPresets[5], in: tab)
        let oldTask = tab.customSortTask
        tab.sort = .filename
        workspace.changeFilters()
        await oldTask?.value
        #expect(!tab.customSortPending)
        #expect(tab.visible.map(\.filename) == ["take A.jpg", "take B.jpg", "take C.jpg"])
        #expect(tab.focused?.id == target.id)
    }

    private func fixture() throws -> (root: URL, photos: URL, support: URL) {
        let root = URL(filePath: "/private/tmp", directoryHint: .isDirectory)
            .appending(path: "frame-review-custom-sort-\(UUID())", directoryHint: .isDirectory)
        let photos = root.appending(path: "Photos", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 40).write(to: photos.appending(path: "take A.jpg"))
        try Data(repeating: 1, count: 3).write(to: photos.appending(path: "take B.jpg"))
        try Data(repeating: 1, count: 3).write(to: photos.appending(path: "take C.jpg"))
        return (root, photos, root.appending(path: "Support", directoryHint: .isDirectory))
    }
}
