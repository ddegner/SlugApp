import AppKit
import Foundation
import SwiftUI
import Testing
@testable import FrameReviewApp

struct ReviewStatusBarTests {
    @MainActor @Test func temporaryWarningCannotDismissOrReclassifyNewerFeedback() {
        let status = ReviewStatusMessage()
        let old = status.post("Template unavailable", warning: true)
        #expect(status.warning == "Template unavailable")
        status.post("Saved template")
        status.dismiss(old)
        #expect(status.text == "Saved template" && status.warning == nil)
    }

    @Test func contactSheetAndPreviewStoreTheirOwnAlignmentOrderAndVisibility() throws {
        let suite = testDefaultsDomain("FrameReview.StatusBar.\(UUID().uuidString)")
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
    func addingFiltersPreservesOldLayoutsAndEachGroupsPosition(window: ReviewWindow) {
        let previous = Data("""
        {
          "order": ["folderPath", "alignmentDivider", "progress", "statusMessages", "log"],
          "hidden": ["statusMessages", "log"]
        }
        """.utf8)
        var layout = ReviewStatusBarLayout(window: window, data: previous)
        #expect(layout.visibleItems == [.folderPath, .alignmentDivider, .progress])
        layout.setVisible(true, for: .ratingFilter)
        layout.move([.ratingFilter], before: .alignmentDivider)
        #expect(!layout.showsAllFilters)
        layout.showsAllFilters = true
        #expect(layout.visibleItems == [.folderPath, .ratingFilter, .alignmentDivider, .progress, .tagFilter, .colorFilter])
        #expect(layout.items(showWarning: true, showIssues: true) == [
            .folderPath, .ratingFilter, .alignmentDivider, .progress, .statusMessages, .tagFilter, .colorFilter, .log
        ])
        layout.showsAllFilters = false
        var restored = ReviewStatusBarLayout(window: window, data: layout.data)
        #expect(restored.visibleItems == [.folderPath, .alignmentDivider, .progress])
        restored.setVisible(true, for: .ratingFilter)
        #expect(restored.visibleItems == [.folderPath, .ratingFilter, .alignmentDivider, .progress])
        #expect(ReviewStatusBarLayout(window: window, data: restored.data) == restored)
    }

    @Test(arguments: [ReviewWindow.contactSheet, .preview])
    func restoringDefaultsShowsTwoControlsOnEachSide(window: ReviewWindow) {
        let restored = ReviewStatusBarLayout(window: window)
        #expect(restored.visibleItems == [.progress, .folderPath, .alignmentDivider, .statusMessages, .log])
        #expect(ReviewStatusBarLayout(window: window, data: restored.data) == restored)
    }

    @Test(arguments: [ReviewWindow.contactSheet, .preview])
    func aWarningTemporarilyRevealsStatusTextWithoutChangingTheLayout(window: ReviewWindow) {
        var layout = ReviewStatusBarLayout(window: window)
        layout.move([.statusMessages], before: .progress)
        layout.setVisible(false, for: .statusMessages)
        layout.setVisible(false, for: .log)
        let saved = layout
        #expect(layout.items(showWarning: true, showIssues: true) == [
            .statusMessages, .progress, .folderPath, .alignmentDivider, .log
        ])
        #expect(layout.items(showWarning: false, showIssues: false) == [.progress, .folderPath, .alignmentDivider])
        #expect(layout == saved)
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
            .tagFilter, .ratingFilter, .colorFilter, .log, .progress, .folderPath, .alignmentDivider,
            .statusMessages, .thumbnailSize, .photoCount
        ])
        #expect(!layout.visibleItems.contains(.thumbnailSize))
        #expect(ReviewStatusBarLayout(window: .preview, data: Data([0])) == ReviewStatusBarLayout(window: .preview))
    }

    @MainActor @Test func reviewFooterCachesInitialLayoutAndUpdatesWhenDefaultsChange() async throws {
        let root = testTemporaryDirectory.appending(path: "FrameReview-StatusBar-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let suite = testDefaultsDomain("FrameReview.StatusBar.Host.\(UUID().uuidString)")
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        var initial = ReviewStatusBarLayout(window: .contactSheet)
        initial.setVisible(true, for: .thumbnailSize)
        defaults.set(initial.data, forKey: ReviewWindow.contactSheet.statusBarLayoutKey)

        let workspace = testWorkspace(supportDirectory: root, defaults: defaults)
        var rendered: [ReviewStatusBarItem] = []
        let footer = ReviewFooter(workspace: workspace, window: .contactSheet, height: 34) { item in
            Color.clear.frame(width: 1, height: 1).onAppear { rendered.append(item) }
        }
        let host = NSHostingView(rootView: footer)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 40),
            styleMask: [.titled], backing: .buffered, defer: true
        )
        window.contentView = host
        defer { window.orderOut(nil); window.contentView = nil }

        func waitFor(_ predicate: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(2)
            while !predicate(), ContinuousClock.now < deadline {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(predicate())
        }

        try await waitFor { rendered.contains(.thumbnailSize) }
        #expect(!rendered.contains(.photoCount))

        var updated = initial
        updated.setVisible(true, for: .photoCount)
        defaults.set(updated.data, forKey: ReviewWindow.contactSheet.statusBarLayoutKey)
        try await waitFor { rendered.contains(.photoCount) }
    }
}
