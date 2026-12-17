import Foundation
import Testing
@testable import FrameReviewApp

@MainActor struct WorkspaceDefaultsTests {
    @Test func shippingReviewDefaultsKeepCardIngestOptIn() {
        var preferences = ReviewPreferences()
        #expect(!preferences.opensIngestForMemoryCards)
        #expect(preferences.automaticLocationLookupEnabled)
        #expect(preferences.preferPairedJPEG)
        #expect(preferences.autoAdvance)
        #expect(InspectorLayout().expanded.isEmpty)
        preferences.opensIngestForMemoryCards = true
        preferences.autoAdvance = false
        #expect(preferences.opensIngestForMemoryCards && !preferences.autoAdvance)
    }

    @Test func independentWorkspacesDoNotSharePreferencesOrFolderHistory() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "FrameReview-Defaults-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let a = root.appending(path: "A"), b = root.appending(path: "B")
        let first = testWorkspace(supportDirectory: a)
        let second = testWorkspace(supportDirectory: b)
        first.preferences.metadataWriteMode = .sidecar
        first.setMetadataReadOrder(.jpegRAWSidecar)
        first.preferences.showInspector = true
        first.savePreferences()
        first.defaults.set(false, forKey: "reviewContactSheetShowsSources")
        #expect(second.preferences.showInspector == false)
        #expect(second.preferences.metadataWriteMode == .default)
        #expect(second.preferences.metadataReadOrder == .sidecarJPEGRAW)
        #expect(second.defaults.object(forKey: "reviewContactSheetShowsSources") == nil)
        let reopened = testWorkspace(supportDirectory: a)
        #expect(reopened.preferences.showInspector)
        #expect(reopened.preferences.metadataWriteMode == .sidecar)
        #expect(reopened.preferences.metadataReadOrder == .jpegRAWSidecar)
        #expect(reopened.defaults.bool(forKey: "reviewContactSheetShowsSources") == false)
    }
}
