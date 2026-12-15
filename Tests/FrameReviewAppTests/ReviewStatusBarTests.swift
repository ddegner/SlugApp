import Foundation
import Testing
@testable import FrameReviewApp

struct ReviewStatusBarTests {
    @Test func contactSheetAndPreviewStoreTheirOwnAlignmentOrderAndVisibility() throws {
        let suite = "FrameReview.StatusBar.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        var contactSheet = ReviewStatusBarLayout(window: .contactSheet)
        contactSheet.move([.log], before: .progress)
        contactSheet.setVisible(true, for: .thumbnailSize)
        contactSheet.move([.thumbnailSize], before: .alignmentDivider)

        var preview = ReviewStatusBarLayout(window: .preview)
        preview.move([.folderPath], before: nil)
        preview.setVisible(true, for: .previewZoom)

        defaults.set(contactSheet.data, forKey: ReviewWindow.contactSheet.statusBarLayoutKey)
        defaults.set(preview.data, forKey: ReviewWindow.preview.statusBarLayoutKey)
        func read(_ window: ReviewWindow) throws -> ReviewStatusBarLayout {
            let data = try #require(defaults.data(forKey: window.statusBarLayoutKey))
            return ReviewStatusBarLayout(window: window, data: data)
        }

        let reopenedContactSheet = try read(.contactSheet)
        #expect(reopenedContactSheet == contactSheet)
        #expect(reopenedContactSheet.visibleItems == [
            .log, .progress, .folderPath, .thumbnailSize, .alignmentDivider, .statusMessages
        ])

        let reopenedPreview = try read(.preview)
        #expect(reopenedPreview == preview)
        #expect(reopenedPreview.visibleItems == [
            .progress, .alignmentDivider, .statusMessages, .previewZoom, .log, .folderPath
        ])
    }

    @Test func controlsCanBeHiddenAndShownAgainAroundTheDivider() {
        var layout = ReviewStatusBarLayout(window: .contactSheet)
        layout.move([.log], before: .folderPath)
        for item in layout.order { layout.setVisible(false, for: item) }

        var reopened = ReviewStatusBarLayout(window: .contactSheet, data: layout.data)
        #expect(reopened.visibleItems == [.alignmentDivider])

        reopened.setVisible(true, for: .folderPath)
        reopened.setVisible(true, for: .log)
        #expect(reopened.visibleItems == [.log, .folderPath, .alignmentDivider])
    }

    @Test(arguments: [ReviewWindow.contactSheet, .preview])
    func restoringDefaultsShowsTwoControlsOnEachSide(window: ReviewWindow) {
        let restored = ReviewStatusBarLayout(window: window)
        #expect(restored.visibleItems == [.progress, .folderPath, .alignmentDivider, .statusMessages, .log])
        #expect(ReviewStatusBarLayout(window: window, data: restored.data) == restored)
    }

    @Test func movingTheDividerChangesWhichEdgeControlsAlignTo() {
        var layout = ReviewStatusBarLayout(window: .preview)
        layout.move([.alignmentDivider], before: .progress)
        #expect(ReviewStatusBarLayout(window: .preview, data: layout.data).visibleItems.first == .alignmentDivider)
        layout.move([.alignmentDivider], before: nil)
        #expect(ReviewStatusBarLayout(window: .preview, data: layout.data).visibleItems.last == .alignmentDivider)
    }

    @Test func aSavedPreviousDefaultAdoptsTheNewDefault() {
        let data = Data("""
        {
          "order": ["progress", "statusMessages", "folderPath", "findMatches", "browseOnly", "thumbnailSize", "photoCount", "log"],
          "hidden": []
        }
        """.utf8)
        #expect(ReviewStatusBarLayout(window: .contactSheet, data: data) == ReviewStatusBarLayout(window: .contactSheet))
    }

    @Test func aLegacyFourControlLayoutGainsTheDividerAfterFolderPath() {
        let data = Data("""
        {
          "order": ["progress", "folderPath", "statusMessages", "log", "thumbnailSize", "photoCount"],
          "hidden": ["thumbnailSize", "photoCount"]
        }
        """.utf8)
        let layout = ReviewStatusBarLayout(window: .contactSheet, data: data)
        #expect(layout.visibleItems == [.progress, .folderPath, .alignmentDivider, .statusMessages, .log])
    }

    @Test func loadingALayoutKeepsOnlySupportedUniqueItemsAndAddsMissingDefaults() {
        let data = Data("""
        {
          "order": ["log", "findMatches", "previewZoom", "log", "browseOnly", "progress"],
          "hidden": ["thumbnailSize", "previewZoom", "findMatches", "browseOnly"]
        }
        """.utf8)
        let layout = ReviewStatusBarLayout(window: .contactSheet, data: data)
        #expect(layout.order == [
            .log, .progress, .folderPath, .alignmentDivider, .statusMessages, .thumbnailSize, .photoCount
        ])
        #expect(!layout.visibleItems.contains(.thumbnailSize))
        #expect(ReviewStatusBarLayout(window: .preview, data: Data([0])) == ReviewStatusBarLayout(window: .preview))
    }
}
