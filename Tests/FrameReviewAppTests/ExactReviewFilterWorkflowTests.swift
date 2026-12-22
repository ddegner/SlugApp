import Foundation
import FrameReviewCore
import Testing
@testable import FrameReviewApp

@MainActor
struct ExactReviewFilterWorkflowTests {
    @Test func composableBucketsIsolateResetAndRestoreWithoutWritingPhotos() async throws {
        let (root, photos, support, workspace) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let originalFiles = try contents(of: photos)
        workspace.addTab(FolderLease(photos))
        let tab = try #require(workspace.activeTab)
        await tab.scanTask?.value
        #expect(names(tab) == Self.allNames)

        for rating in [0, 1, 2, 5] { workspace.applyReviewFilter(.rating(rating)) }
        await tab.allRatingsTask?.value
        #expect(names(tab) == ["D.jpg", "E.jpg", "F.jpg", "G.jpg", "H.jpg"])

        for label in LocalLabel.allCases where label != .red && label != .blue {
            workspace.applyReviewFilter(.label(label))
        }
        #expect(names(tab) == ["D.jpg", "F.jpg"])
        workspace.applyReviewFilter(.allRatings)
        #expect(names(tab) == ["B.jpg", "C.jpg", "D.jpg", "F.jpg"])
        workspace.applyReviewFilter(.label(.blue), isolate: true)
        #expect(names(tab) == ["C.jpg", "F.jpg"])
        workspace.applyReviewFilter(.label(.blue), isolate: true)
        #expect(names(tab) == Self.allNames)

        workspace.applyReviewFilter(.rating(4), isolate: true)
        #expect(names(tab) == ["F.jpg", "G.jpg", "H.jpg"])
        workspace.applyReviewFilter(.rating(4))
        #expect(tab.enabledRatings.isEmpty)
        #expect(names(tab).isEmpty)
        workspace.applyReviewFilter(.allRatings)
        workspace.applyReviewFilter(.scope(.untagged))
        workspace.setFilenameQuery("B", in: tab)
        workspace.clearReviewFilters(in: tab)
        #expect(tab.scope == .all)
        #expect(tab.filenameQuery.isEmpty)
        #expect(names(tab) == Self.allNames)

        workspace.applyReviewFilter(.label(.none), isolate: true)
        #expect(names(tab) == ["A.jpg", "H.jpg"])
        workspace.applyReviewFilter(.label(.none))
        #expect(tab.enabledColors.isEmpty)
        workspace.applyReviewFilter(.rating(5), isolate: true)
        #expect(names(tab).isEmpty)
        await workspace.flushReviewSessions()?.value
        workspace.close(tab)

        let reopened = testWorkspace(supportDirectory: support)
        reopened.addTab(FolderLease(photos))
        let restored = try #require(reopened.activeTab)
        defer { reopened.close(restored) }
        await restored.scanTask?.value
        await restored.allRatingsTask?.value
        #expect(restored.enabledRatings == [5])
        #expect(restored.enabledColors.isEmpty)
        #expect(names(restored).isEmpty)
        reopened.applyReviewFilter(.allColors)
        await restored.allRatingsTask?.value
        #expect(names(restored) == ["I.jpg"])
        #expect(try contents(of: photos) == originalFiles)
    }

    @Test func ratingWriteThatExcludesTheFocusedFrameAdvancesToTheNextMatch() async throws {
        let (root, photos, _, workspace) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        workspace.refreshHistory()
        await workspace.historyTask?.value
        workspace.preferences.autoAdvance = true
        workspace.addTab(FolderLease(photos))
        let tab = try #require(workspace.activeTab)
        defer { workspace.close(tab) }
        await tab.scanTask?.value
        for rating in [0, 1, 2, 5] { workspace.applyReviewFilter(.rating(rating)) }
        await tab.allRatingsTask?.value
        let current = try #require(tab.visible.first { $0.filename == "F.jpg" })
        workspace.select(current.id, surfaceMode: .preview)
        await workspace.focusedMetadataTask?.value
        workspace.rate(2, surfaceMode: .preview)
        let write = try #require(workspace.metadataSaves.write(for: current.id))
        await write.value
        #expect(tab.focused?.filename == "G.jpg")
        #expect(names(tab) == ["D.jpg", "E.jpg", "G.jpg", "H.jpg"])
        #expect(try await workspace.metadata.read(current.sidecar).metadata.rating == 2)
    }

    private static let allNames = (65...73).compactMap(UnicodeScalar.init).map { "\($0).jpg" }

    private func fixture() async throws -> (URL, URL, URL, Workspace) {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "frame-review-exact-filter-\(UUID())", directoryHint: .isDirectory)
        let photos = root.appending(path: "Photos", directoryHint: .isDirectory)
        let support = root.appending(path: "Support", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: true)
        let metadata: [(Int?, String?)] = [
            (nil, nil), (1, "Red"), (2, "Blue"), (3, "Red"), (3, "Green"),
            (4, "Blue"), (4, "Client Select"), (4, nil), (5, "Amber")
        ]
        for filename in Self.allNames { try Data([1]).write(to: photos.appending(path: filename)) }
        let workspace = testWorkspace(supportDirectory: support)
        workspace.preferences.metadataWriteMode = .sidecar
        for try await batch in PhotoLibrary.scan(photos) where batch.isComplete {
            for (capture, (rating, label)) in zip(batch.captures, metadata) {
                guard rating != nil || label != nil else { continue }
                let snapshot = try await workspace.metadata.read(capture.sidecar)
                _ = try await workspace.metadata.apply(
                    XMPPatch(rating: rating.map { .set($0) } ?? .unchanged, label: label.map { .set($0) } ?? .unchanged),
                    to: capture.sidecar, expected: snapshot.version, sourceFiles: [capture.primary]
                )
            }
        }
        return (root, photos, support, workspace)
    }

    private func names(_ tab: ReviewTab) -> [String] { tab.visible.map(\.filename) }

    private func contents(of directory: URL) throws -> [String: Data] {
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        return try Dictionary(uniqueKeysWithValues: files.map { ($0.lastPathComponent, try Data(contentsOf: $0)) })
    }
}
