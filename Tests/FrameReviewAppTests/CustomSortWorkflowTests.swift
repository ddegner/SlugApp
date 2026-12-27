import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
@testable import FrameReviewCore
import Testing
@testable import FrameReviewApp

@MainActor
struct CustomSortWorkflowTests {
    @Test func reusesSavedCriteriaReverseAndSelectionAcrossFolderReopen() async throws {
        let (root, photos, support) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = testWorkspace(supportDirectory: support)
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

        let reopened = testWorkspace(supportDirectory: support)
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
        let workspace = testWorkspace(supportDirectory: support)
        workspace.preferences.metadataWriteMode = .sidecar
        workspace.preferences.metadataReadOrder = .sidecarRAWJPEG
        workspace.transferWorkflow.reservations = [:]
        workspace.addTab(FolderLease(photos))
        let tab = try #require(workspace.activeTab)
        defer { workspace.close(tab) }
        await tab.scanTask?.value
        let target = try #require(tab.visible.first)
        workspace.select(target.id)
        workspace.selectCustomSort(workspace.saved.reviewSortPresets[2], in: tab)
        await tab.customSortTask?.value
        #expect(tab.visible.map(\.filename) == ["take A.jpg", "take B.jpg", "take C.jpg"])
        workspace.toggleReviewTag(surfaceMode: .grid)
        await workspace.metadataSaves.drainWrites()
        await tab.customSortTask?.value
        #expect(tab.visible.map(\.filename) == ["take B.jpg", "take C.jpg", "take A.jpg"])
        #expect(workspace.currentSelection.map(\.id) == [target.id])

        tab.sort = .filename
        workspace.changeFilters()
        workspace.toggleReviewTag(surfaceMode: .grid)
        await workspace.metadataSaves.drainWrites()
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

    @Test func aPendingCustomSortUsesOnlyAnOrderForItsOwnPreset() async throws {
        let (root, photos, support) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = testWorkspace(supportDirectory: support)
        workspace.addTab(FolderLease(photos))
        let tab = try #require(workspace.activeTab)
        defer { workspace.close(tab) }
        await tab.scanTask?.value

        let filenameOrder = ["take A.jpg", "take B.jpg", "take C.jpg"]
        let sizeOrder = ["take B.jpg", "take C.jpg", "take A.jpg"]
        let reverseTieOrder = ["take C.jpg", "take B.jpg", "take A.jpg"]
        var presets = workspace.saved.reviewSortPresets
        let fileSize = presets[3]
        let customSlot = 4
        presets[customSlot].name = "Size with Reversed Ties"
        presets[customSlot].primary = "{filesize}"
        presets[customSlot].secondary = "{filename}"
        presets[customSlot].reverseSecondary = true
        let reversedTies = presets[customSlot]
        try workspace.saveCustomSorts(presets)
        workspace.selectCustomSort(fileSize, in: tab)
        await tab.customSortTask?.value
        #expect(tab.visible.map(\.filename) == sizeOrder)
        let target = try #require(tab.visible.last)
        workspace.select(target.id)

        tab.sort = .filename
        workspace.changeFilters()
        #expect(tab.visible.map(\.filename) == filenameOrder)
        // These checks hold the MainActor until both requests are in place.
        workspace.selectCustomSort(fileSize, in: tab)
        workspace.synchronizeCustomSort(in: tab, forceRefresh: true)
        let earlier = try #require(tab.customSortTask)
        #expect(tab.customSortPending)
        #expect(tab.visible.map(\.filename) == sizeOrder)
        workspace.selectCustomSort(reversedTies, in: tab)
        let selected = try #require(tab.customSortTask)
        #expect(tab.customSortResult?.preset == fileSize)
        #expect(tab.customSortPending)
        #expect(tab.visible.map(\.filename) == filenameOrder)

        await earlier.value
        await selected.value
        #expect(!tab.customSortPending)
        #expect(tab.visible.map(\.filename) == reverseTieOrder)

        presets[customSlot].reverseSecondary = false
        try workspace.saveCustomSorts(presets)
        let edited = try #require(tab.customSortTask)
        #expect(tab.customSortResult?.preset == reversedTies)
        #expect(tab.customSortPending)
        #expect(tab.visible.map(\.filename) == filenameOrder)
        await edited.value
        #expect(!tab.customSortPending)
        #expect(tab.visible.map(\.filename) == sizeOrder)
        let requestBeforeRename = try #require(tab.customSortRequest)
        presets[customSlot].name = "Size with Normal Ties"
        try workspace.saveCustomSorts(presets)
        #expect(tab.customSortRequest == requestBeforeRename)
        #expect(tab.customSortTask == nil)
        #expect(!tab.customSortPending)
        #expect(tab.visible.map(\.filename) == sizeOrder)
        #expect(workspace.reviewSortTitle(for: tab) == "Size with Normal Ties")
        #expect(tab.focused?.id == target.id)
        #expect(workspace.currentSelection.map(\.id) == [target.id])
    }

    @Test func warmFileSizeReusesTheOrderUntilTheFilesChange() async throws {
        let (root, photos, support) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = testWorkspace(supportDirectory: support)
        workspace.addTab(FolderLease(photos))
        let tab = try #require(workspace.activeTab)
        defer { workspace.close(tab) }
        await tab.scanTask?.value

        let fileSize = workspace.saved.reviewSortPresets[3]
        workspace.selectCustomSort(fileSize, in: tab)
        let first = try #require(tab.customSortTask)
        await first.value
        #expect(tab.visible.map(\.filename) == ["take B.jpg", "take C.jpg", "take A.jpg"])
        let target = try #require(tab.visible.first)
        workspace.select(target.id)

        tab.sort = .filename
        tab.reverse = true
        workspace.changeFilters()
        workspace.setMetadataReadOrder(.jpegSidecarRAW)
        workspace.selectCustomSort(fileSize, in: tab)
        #expect(tab.customSortTask == nil)
        #expect(!tab.customSortPending)
        #expect(tab.customSortRequest != nil)
        #expect(tab.visible.map(\.filename) == ["take A.jpg", "take C.jpg", "take B.jpg"])
        workspace.setFilenameQuery("take B", in: tab)
        #expect(tab.visible.map(\.id) == [target.id])
        #expect(tab.focus == target.id)
        #expect(tab.selection == [target.id])
        workspace.setFilenameQuery("", in: tab)

        workspace.marksStore.beginWrite(target.id)
        tab.reverse = false
        workspace.changeFilters()
        #expect(tab.customSortTask == nil)
        #expect(tab.visible.map(\.filename) == ["take B.jpg", "take C.jpg", "take A.jpg"])
        workspace.marksStore.endWrite(target.id)
        let releasedWrite = try #require(tab.customSortTask)
        await releasedWrite.value

        tab.sort = .filename
        workspace.changeFilters()
        let captureRevision = tab.captureGeneration
        try Data([1]).write(to: photos.appending(path: "take A.jpg"), options: .atomic)
        workspace.refresh()
        await tab.scanTask?.value
        #expect(tab.captures.count == 3)
        try #require(tab.captureGeneration != captureRevision)

        workspace.selectCustomSort(fileSize, in: tab)
        let refreshed = try #require(tab.customSortTask)
        await refreshed.value
        #expect(tab.visible.map(\.filename) == ["take A.jpg", "take B.jpg", "take C.jpg"])
        #expect(tab.focus == target.id)
        #expect(tab.selection == [target.id])
    }

    @Test func warmFileSizeInvalidatesWhenOnlyThePairedJPEGChanges() async throws {
        let (root, photos, support) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let raw = photos.appending(path: "Pair.ARW")
        let jpeg = photos.appending(path: "Pair.JPG")
        try Data(count: 80).write(to: raw)
        try Data(count: 5).write(to: jpeg)

        let workspace = testWorkspace(supportDirectory: support)
        workspace.addTab(FolderLease(photos))
        let tab = try #require(workspace.activeTab)
        defer { workspace.close(tab) }
        await tab.scanTask?.value
        let pair = try #require(tab.captures.first { $0.isPair })
        workspace.selectCustomSort(.fileSize, in: tab)
        await tab.customSortTask?.value
        #expect(tab.visible.map(\.filename) == ["take B.jpg", "take C.jpg", "Pair.ARW", "take A.jpg"])
        #expect(tab.customSortResult?.completeFileSizeCacheKey != nil)

        tab.sort = .filename
        workspace.changeFilters()
        let revision = tab.captureGeneration
        try Data(count: 60).write(to: jpeg, options: .atomic)
        workspace.refresh()
        await tab.scanTask?.value
        #expect(tab.byID[pair.id]?.primary == pair.primary)
        #expect(tab.byID[pair.id]?.raster?.bytes == 60)
        try #require(tab.captureGeneration != revision)

        workspace.selectCustomSort(.fileSize, in: tab)
        let worker = try #require(tab.customSortTask)
        await worker.value
        #expect(tab.visible.map(\.filename) == ["take B.jpg", "take C.jpg", "take A.jpg", "Pair.ARW"])
    }

    @Test func unreadableRatingUsesLastKnownMarkWithoutCachingIt() async throws {
        try await withMetadataFrames(count: 3, paired: false, writer: XMPStore()) { workspace, tab, frames, _ in
            let invalid = """
            <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
              <rdf:Description rdf:about="" xmlns:xmp="http://ns.adobe.com/xap/1.0/" xmp:Rating="bad"/>
            </rdf:RDF>
            """
            try Data(invalid.utf8).write(to: frames[0].sidecar)
            try Data(invalid.utf8).write(to: frames[2].sidecar)
            workspace.marksStore.setRating(4, for: frames[0].id)
            var presets = workspace.saved.reviewSortPresets
            presets[0].primary = "{rating}"
            try workspace.saveCustomSorts(presets)
            workspace.selectCustomSort(presets[0], in: tab)
            await tab.customSortTask?.value
            // Missing sort key, verified zero, last readable rating.
            #expect(tab.visible.map(\.id) == [frames[2].id, frames[1].id, frames[0].id])
            #expect(tab.customSortResult?.entries.count == 1)
            #expect(tab.customSortResult?.entries[frames[1].id] != nil)
        }
    }

    @Test(arguments: ["{rating}", "{colorclassval}"])
    func sortFollowsDisplayedMarkWhileWriteIsPending(_ variable: String) async throws {
        let gate = EmbeddingGate(pauses: 1)
        try await withMetadataFrames(count: 3, paired: false, writer: XMPStore(),
                                     sidecars: XMPStore(beforePublish: gate.pause)) { workspace, tab, frames, _ in
            defer { gate.resumeAll() }
            workspace.preferences.metadataWriteMode = .sidecar
            var presets = workspace.saved.reviewSortPresets
            presets[0].primary = variable
            try workspace.saveCustomSorts(presets)
            workspace.selectCustomSort(presets[0], in: tab)
            await tab.customSortTask?.value
            let target = frames[0]
            tab.choose(target.id, extending: false, toggling: false)
            let mark: ReviewMarkValue = variable == "{rating}" ? .rating(4) : .label(.red)
            let task = try #require(workspace.registerReviewMark(mark, for: [target], in: tab, mode: .grid))
            try await gate.wait(for: 1)
            await tab.customSortTask?.value
            #expect(tab.visible.last?.id == target.id)
            #expect(tab.customSortResult?.entries[target.id] == nil)
            gate.resume()
            await task.value
            await tab.customSortTask?.value
            #expect(tab.visible.last?.id == target.id)
            #expect(tab.customSortResult?.entries[target.id] != nil)
        }
    }

    @Test func fileSizeResolvesAgainForPendingWritesAndAnIncompleteOrder() async throws {
        let (root, photos, support) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = testWorkspace(supportDirectory: support)
        workspace.addTab(FolderLease(photos))
        let tab = try #require(workspace.activeTab)
        defer { workspace.close(tab) }
        await tab.scanTask?.value
        let fileSize = workspace.saved.reviewSortPresets[3]
        let writing = try #require(tab.captures.first?.id)
        let captureRevision = tab.captureGeneration

        workspace.marksStore.beginWrite(writing)
        workspace.selectCustomSort(fileSize, in: tab)
        let partial = try #require(tab.customSortTask)
        await partial.value
        #expect(tab.customSortResult?.orderedIDs.count == 3)
        #expect(tab.customSortResult?.entries[writing] == nil)
        #expect(tab.customSortResult?.completeFileSizeCacheKey == nil)

        tab.sort = .filename
        workspace.changeFilters()
        workspace.marksStore.endWrite(writing)
        #expect(tab.captureGeneration == captureRevision)
        workspace.selectCustomSort(fileSize, in: tab)
        let complete = try #require(tab.customSortTask)
        await complete.value
        #expect(tab.customSortResult?.orderedIDs.count == 3)

        tab.sort = .filename
        workspace.changeFilters()
        workspace.marksStore.beginWrite(writing)
        workspace.metadataSaves.advance(writing)
        workspace.selectCustomSort(fileSize, in: tab)
        let pendingWrite = try #require(tab.customSortTask)
        await pendingWrite.value
        #expect(tab.customSortResult?.orderedIDs.count == 3)
        #expect(tab.customSortResult?.completeFileSizeCacheKey == nil)

        tab.sort = .filename
        workspace.changeFilters()
        workspace.marksStore.endWrite(writing)
        #expect(tab.customSortTask == nil)
        workspace.selectCustomSort(fileSize, in: tab)
        let releasedWrite = try #require(tab.customSortTask)
        await releasedWrite.value
        #expect(tab.captureGeneration == captureRevision)
        #expect(tab.customSortResult?.orderedIDs.count == 3)
        #expect(tab.customSortResult?.entries[writing]?.writeGeneration == workspace.metadataSaves.generations[writing])

        workspace.synchronizeCustomSort(in: tab, forceRefresh: true)
        let sortingWhenWriteStarts = try #require(tab.customSortTask)
        workspace.marksStore.beginWrite(writing)
        await sortingWhenWriteStarts.value
        #expect(tab.customSortResult?.orderedIDs.count == 3)
        #expect(tab.customSortResult?.completeFileSizeCacheKey == nil)
        workspace.marksStore.endWrite(writing)
        let releaseRefresh = try #require(tab.customSortTask)
        await releaseRefresh.value
        #expect(tab.customSortResult?.completeFileSizeCacheKey != nil)
    }

    @Test func aFileSizeOrderFromAnotherLocaleIsResolvedAgain() async throws {
        let (root, photos, support) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = testWorkspace(supportDirectory: support)
        workspace.addTab(FolderLease(photos))
        let tab = try #require(workspace.activeTab)
        defer { workspace.close(tab) }
        await tab.scanTask?.value

        workspace.selectCustomSort(.fileSize, in: tab)
        await tab.customSortTask?.value
        let cached = try #require(tab.customSortResult)
        let key = try #require(cached.completeFileSizeCacheKey)
        let otherLocale = Locale(identifier: key.locale.language.languageCode?.identifier == "en" ? "sv_SE" : "en_US")
        let mismatchedResult = CustomSortResult(
            preset: cached.preset, entries: cached.entries, orderedIDs: cached.orderedIDs,
            completeFileSizeCacheKey: .init(captureRevision: key.captureRevision, locale: otherLocale)
        )
        tab.customSortResult = mismatchedResult
        tab.customSortRequest = CustomSortRequest(
            preset: cached.preset, captureRevision: key.captureRevision, fileSizeLocale: otherLocale
        )
        tab.reverse = true
        workspace.changeFilters()
        let activeRefresh = try #require(tab.customSortTask)
        await activeRefresh.value
        #expect(tab.customSortRequest?.fileSizeLocale == key.locale)
        #expect(tab.customSortResult?.completeFileSizeCacheKey == key)

        tab.sort = .filename
        workspace.changeFilters()
        tab.customSortResult = mismatchedResult
        workspace.selectCustomSort(.fileSize, in: tab)
        let refreshed = try #require(tab.customSortTask)
        await refreshed.value
        #expect(tab.customSortResult?.completeFileSizeCacheKey == key)
    }

    @Test func aBackgroundProjectionRejectsAnEditedCustomSortOrder() async throws {
        let (root, photos, support) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let otherFolder = root.appending(path: "Other", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: otherFolder, withIntermediateDirectories: false)
        let workspace = testWorkspace(supportDirectory: support)
        workspace.addTab(FolderLease(photos))
        let inactive = try #require(workspace.activeTab)
        defer { workspace.close(inactive) }
        await inactive.scanTask?.value

        var presets = workspace.saved.reviewSortPresets
        let slotIndex = 3
        let fileSize = presets[slotIndex]
        workspace.selectCustomSort(fileSize, in: inactive)
        await inactive.customSortTask?.value
        #expect(inactive.visible.map(\.filename) == ["take B.jpg", "take C.jpg", "take A.jpg"])
        let target = try #require(inactive.visible.first)
        workspace.select(target.id)

        workspace.addTab(FolderLease(otherFolder))
        let active = try #require(workspace.activeTab)
        defer { workspace.close(active) }
        await active.scanTask?.value
        #expect(active !== inactive)
        #expect(inactive.customSortRequest == nil)

        presets[slotIndex].secondary = "{filename}"
        presets[slotIndex].reverseSecondary = true
        try workspace.saveCustomSorts(presets)
        // A background folder publication rebuilds visibility without starting a custom sort worker.
        inactive.replaceCaptures(inactive.captures, complete: true, marks: [:], ratings: [:])
        #expect(workspace.activeTab === active)
        #expect(inactive.customSortTask == nil)
        #expect(inactive.visible.map(\.filename) == ["take A.jpg", "take B.jpg", "take C.jpg"])
        #expect(inactive.focus == target.id)
        #expect(inactive.selection == [target.id])

        workspace.activate(inactive)
        await inactive.customSortTask?.value
        #expect(inactive.visible.map(\.filename) == ["take C.jpg", "take B.jpg", "take A.jpg"])
        #expect(inactive.focus == target.id)
        #expect(inactive.selection == [target.id])
    }

    @Test func activatingARevertedFileSizePresetProjectsTheCachedOrder() async throws {
        let (root, photos, support) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let otherFolder = root.appending(path: "Other", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: otherFolder, withIntermediateDirectories: false)
        let workspace = testWorkspace(supportDirectory: support)
        workspace.addTab(FolderLease(photos))
        let tab = try #require(workspace.activeTab)
        defer { workspace.close(tab) }
        await tab.scanTask?.value
        workspace.addTab(FolderLease(otherFolder), activateTab: false)
        let other = try #require(workspace.tabs.last)
        defer { workspace.close(other) }
        await other.scanTask?.value

        let sizeOrder = ["take B.jpg", "take C.jpg", "take A.jpg"]
        workspace.selectCustomSort(.fileSize, in: tab)
        await tab.customSortTask?.value
        #expect(tab.visible.map(\.filename) == sizeOrder)
        let target = try #require(tab.visible.first)
        workspace.select(target.id)

        var presets = workspace.saved.reviewSortPresets
        presets[3].primary = "{width}"
        try workspace.saveCustomSorts(presets)
        let edited = try #require(tab.customSortTask)
        #expect(tab.visible.map(\.filename) == ["take A.jpg", "take B.jpg", "take C.jpg"])
        workspace.activate(other)
        presets[3] = .fileSize
        try workspace.saveCustomSorts(presets)
        workspace.activate(tab)

        #expect(tab.customSortTask == nil)
        #expect(!tab.customSortPending)
        #expect(tab.visible.map(\.filename) == sizeOrder)
        #expect(tab.focus == target.id)
        #expect(tab.selection == [target.id])
        await edited.value
        #expect(tab.visible.map(\.filename) == sizeOrder)
    }

    @Test func returningToCaptionSortUsesTheNewMetadataReadOrder() async throws {
        let (root, photos, support) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let data = NSMutableData()
        let encoder = try #require(CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
        let context = try #require(CGContext(data: nil, width: 32, height: 32, bitsPerComponent: 8,
                                             bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        CGImageDestinationAddImage(encoder, try #require(context.makeImage()), nil)
        try #require(CGImageDestinationFinalize(encoder))
        let writer = XMPStore()
        let filenames = ["take A.jpg", "take B.jpg", "take C.jpg"]
        let captions = ["Alpha", "Middle", "Zulu"]
        for (index, name) in filenames.enumerated() {
            let url = photos.appending(path: name)
            try (data as Data).write(to: url, options: .atomic)
            let capture = try #require(try PhotoLibrary.currentCapture(containing: url))
            let jpeg = try await writer.readJPEG(capture.primary)
            _ = try await writer.embedJPEG(XMPPatch(caption: .set(captions[index])),
                                           in: capture.primary, expected: jpeg.version)
            _ = try await writer.apply(XMPPatch(caption: .set(captions[captions.count - 1 - index])),
                                       to: capture.sidecar, expected: .missing)
        }

        let workspace = testWorkspace(supportDirectory: support)
        workspace.preferences.metadataReadOrder = .sidecarRAWJPEG
        workspace.addTab(FolderLease(photos))
        let tab = try #require(workspace.activeTab)
        defer { workspace.close(tab) }
        await tab.scanTask?.value
        var presets = workspace.saved.reviewSortPresets
        presets[1].primary = "{caption}"
        try workspace.saveCustomSorts(presets)
        workspace.selectCustomSort(presets[1], in: tab)
        await tab.customSortTask?.value
        try #require(tab.visible.map(\.filename) == Array(filenames.reversed()))
        let selected = try #require(tab.visible.first)
        workspace.select(selected.id)

        tab.sort = .filename
        workspace.changeFilters()
        workspace.setMetadataReadOrder(.jpegSidecarRAW)
        workspace.selectCustomSort(presets[1], in: tab)
        await tab.customSortTask?.value

        #expect(tab.visible.map(\.filename) == filenames)
        #expect(tab.focus == selected.id)
        #expect(tab.selection == [selected.id])
    }

    private func fixture() throws -> (root: URL, photos: URL, support: URL) {
        let root = testPrivateDirectory
            .appending(path: "frame-review-custom-sort-\(UUID())", directoryHint: .isDirectory)
        let photos = root.appending(path: "Photos", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 40).write(to: photos.appending(path: "take A.jpg"))
        try Data(repeating: 1, count: 3).write(to: photos.appending(path: "take B.jpg"))
        try Data(repeating: 1, count: 3).write(to: photos.appending(path: "take C.jpg"))
        return (root, photos, root.appending(path: "Support", directoryHint: .isDirectory))
    }
}
