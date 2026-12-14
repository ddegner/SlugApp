import Foundation
import Testing
@testable import FrameReviewApp

struct ReviewStatusBarTests {
    @Test func contactSheetAndPreviewStoreTheirOwnOrderAndVisibility() throws {
        let suite = "FrameReview.StatusBar.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        var contactSheet = ReviewStatusBarLayout(window: .contactSheet)
        contactSheet.move([.log], before: .progress)
        contactSheet.setVisible(false, for: .thumbnailSize)

        var preview = ReviewStatusBarLayout(window: .preview)
        preview.move([.folderPath], before: nil)
        preview.setVisible(false, for: .linkZoom)

        defaults.set(contactSheet.data, forKey: ReviewWindow.contactSheet.statusBarLayoutKey)
        defaults.set(preview.data, forKey: ReviewWindow.preview.statusBarLayoutKey)
        func read(_ window: ReviewWindow) throws -> ReviewStatusBarLayout {
            let data = try #require(defaults.data(forKey: window.statusBarLayoutKey))
            return ReviewStatusBarLayout(window: window, data: data)
        }

        let reopenedContactSheet = try read(.contactSheet)
        #expect(reopenedContactSheet == contactSheet)
        #expect(reopenedContactSheet.visibleItems.first == .log)
        #expect(!reopenedContactSheet.visibleItems.contains(.thumbnailSize))

        let reopenedPreview = try read(.preview)
        #expect(reopenedPreview == preview)
        #expect(reopenedPreview.visibleItems.last == .folderPath)
        #expect(!reopenedPreview.visibleItems.contains(.linkZoom))
    }

    @Test func everyItemCanBeHiddenAndShownAgainInSavedOrder() {
        var layout = ReviewStatusBarLayout(window: .contactSheet)
        layout.move([.log], before: .folderPath)
        for item in layout.order { layout.setVisible(false, for: item) }

        var reopened = ReviewStatusBarLayout(window: .contactSheet, data: layout.data)
        #expect(reopened.visibleItems.isEmpty)

        reopened.setVisible(true, for: .folderPath)
        reopened.setVisible(true, for: .log)
        #expect(reopened.visibleItems == [.log, .folderPath])
    }

    @Test(arguments: [ReviewWindow.contactSheet, .preview])
    func restoringDefaultsUsesTheStandardStatusBarGroups(window: ReviewWindow) {
        var customized = ReviewStatusBarLayout(window: window)
        #expect(customized.isDefault(for: window))
        customized.setVisible(false, for: .log)
        #expect(!customized.isDefault(for: window))
        customized.setVisible(true, for: .log)
        customized.move([.log], before: .progress)
        #expect(!customized.isDefault(for: window))

        let restored = ReviewStatusBarLayout(window: window)
        #expect(ReviewStatusBarLayout(window: window, data: restored.data).isDefault(for: window))
    }

    @Test func loadingALayoutKeepsOnlySupportedUniqueItemsAndAddsMissingDefaults() {
        let data = Data("""
        {
          "order": ["log", "retired", "previewZoom", "log", "progress"],
          "hidden": ["thumbnailSize", "previewZoom"]
        }
        """.utf8)
        let layout = ReviewStatusBarLayout(window: .contactSheet, data: data)
        #expect(layout.order == [
            .log, .progress, .statusMessages, .folderPath, .findMatches, .browseOnly, .thumbnailSize, .photoCount
        ])
        #expect(!layout.visibleItems.contains(.thumbnailSize))
        #expect(ReviewStatusBarLayout(window: .preview, data: Data([0])) == ReviewStatusBarLayout(window: .preview))
    }
}
