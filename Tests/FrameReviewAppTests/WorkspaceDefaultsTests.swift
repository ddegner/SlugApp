import Foundation
import Testing
@testable import FrameReviewApp

@MainActor struct WorkspaceDefaultsTests {
    @Test func independentWorkspacesDoNotSharePreferencesOrFolderHistory() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "FrameReview-Defaults-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let a = root.appending(path: "A"), b = root.appending(path: "B")
        let first = testWorkspace(supportDirectory: a)
        let second = testWorkspace(supportDirectory: b)
        first.preferences.metadataWriteMode = .sidecar
        first.preferences.showInspector = true
        first.savePreferences()
        first.defaults.set(false, forKey: "reviewContactSheetShowsSources")
        #expect(second.preferences.showInspector == false)
        #expect(second.preferences.metadataWriteMode == .default)
        #expect(second.defaults.object(forKey: "reviewContactSheetShowsSources") == nil)
        let reopened = testWorkspace(supportDirectory: a)
        #expect(reopened.preferences.showInspector)
        #expect(reopened.preferences.metadataWriteMode == .sidecar)
        #expect(reopened.defaults.bool(forKey: "reviewContactSheetShowsSources") == false)
    }
}
