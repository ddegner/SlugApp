import Foundation
import FrameReviewCore
import Testing
@testable import FrameReviewApp

/// A sort may use the listing or request fields. It never needs an original or a preview.
private actor SortSession: ServerSession {
    enum Behavior: Sendable {
        case normal
        case refuseFirstBatch
        case holdSecondBatch(jpegFirst: [String: RemoteFields])
    }

    let peerID = "sort-test"
    let fields: [String: RemoteFields]
    let behavior: Behavior
    private(set) var reads = [String]()
    private(set) var refused = Set<String>()
    private(set) var jpegReads = [String]()
    private var batch = 0
    private var held: CheckedContinuation<Void, Never>?
    var holdingBatch: Bool { held != nil }

    init(_ fields: [String: RemoteFields], behavior: Behavior = .normal) {
        self.fields = fields
        self.behavior = behavior
    }

    func releaseBatch() {
        held?.resume()
        held = nil
    }

    func command(_ command: RemoteCommand) async throws -> RemoteReply {
        guard case .fields(let ids, let order) = command else { throw RemoteError("Unexpected command") }
        batch += 1
        reads += ids
        switch behavior {
        case .refuseFirstBatch where batch == 1:
            refused = Set(ids)
            throw SlugRefusal(reason: "Field batch refused.")
        case .holdSecondBatch(let jpegFirst):
            if order == MetadataReadOrder.jpegSidecarRAW.wire {
                jpegReads += ids
                return .fields(jpegFirst.filter { ids.contains($0.key) })
            }
            // Deliver the original reply even if the client cancels the request.
            if batch == 2 { await withCheckedContinuation { held = $0 } }
        default: break
        }
        return .fields(fields.filter { ids.contains($0.key) })
    }
    func connect() throws -> RemoteHello { throw RemoteError("Unexpected connection") }
    func anotherVisit() throws -> any ServerSession { throw RemoteError("Unexpected visit") }
    func releaseVisit() {}
    func disconnect() { releaseBatch() }
    func list(_ path: [String]) throws -> RemoteFolder { throw RemoteError("Unexpected listing") }
    func images(_ photos: [RemotePhoto], size: Int, preferPrimary: Bool) throws -> [String: ReviewImage] { throw RemoteError("Unexpected image") }
    func downloadCopies(_ photos: [RemoteDownload], to folder: URL,
                        expected: IngestDirectorySnapshot?, progress: (@Sendable (Int) async -> Void)?) throws -> [PhotoFile] {
        throw RemoteError("Unexpected download")
    }
}

@MainActor
struct ServerSortTests {
    private func file(_ name: String, _ bytes: Int64, _ kind: PhotoFile.Kind = .raster) -> RemoteFile {
        RemoteFile(name: name, kind: kind, revision: "\(name)-\(bytes)", bytes: bytes,
                   modified: Date(timeIntervalSince1970: Double(bytes) * 86_400))
    }

    private func listing(jpegBytes: Int64 = 100) -> RemoteFolder {
        let photos = [
            RemotePhoto(id: "A", files: [file("A.arw", 300, .raw), file("A.jpg", jpegBytes), file("A.wav", 1, .audio)], ambiguous: false),
            RemotePhoto(id: "B", files: [file("B.tif", 200)], ambiguous: false),
            RemotePhoto(id: "C", files: [file("C.dng", 20, .raw)], ambiguous: false)
        ]
        return RemoteFolder(path: [], children: [], photos: photos, revision: "\(jpegBytes)")
    }

    private func captionListing() -> RemoteFolder {
        let photos = (0..<36).map { index in
            let id = String(format: "%02d", index)
            return RemotePhoto(id: id, files: [file("A\(id).jpg", 10)], ambiguous: false)
        }
        return RemoteFolder(path: [], children: [], photos: photos, revision: "captions")
    }

    private func startCaptionSort(_ workspace: Workspace, in tab: ReviewTab) throws {
        var presets = workspace.saved.reviewSortPresets
        presets[0].primary = "{caption}"
        try workspace.saveCustomSorts(presets)
        workspace.customSortAction(presets[0], in: tab).perform()
        try #require(tab.customSortPending)
    }

    private func waitUntil(_ ready: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !(await ready()), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(await ready())
    }

    @Test func refusedFieldBatchSortsAsUnknownAndTheRemainingPhotosStillLoad() async throws {
        let folder = captionListing()
        let values = Dictionary(uniqueKeysWithValues: zip(folder.photos, folder.photos.reversed()).map {
            ($0.id, RemoteFields(values: .init(caption: $1.id)))
        })
        let session = SortSession(values, behavior: .refuseFirstBatch)
        let workspace = testWorkspace()
        let server = ServerReview(workspace: workspace, session: session)
        workspace.serverReview = server
        defer { server.stop() }
        server.display(folder)
        try startCaptionSort(workspace, in: server.tab)
        try await waitUntil { !server.tab.customSortPending }

        let refused = await session.refused
        try #require(!refused.isEmpty && refused.count < folder.photos.count)
        #expect(server.connected && server.filterRemaining == 0)
        #expect(await session.reads.sorted() == folder.photos.map(\.id).sorted())
        for (key, photo) in server.rows {
            let field = try #require(server.fields[key])
            #expect((field.problem != nil) == refused.contains(photo.id))
        }
        let unknown = folder.photos.filter { refused.contains($0.id) }
        let known = folder.photos.reversed().filter { !refused.contains($0.id) }
        #expect(server.tab.visible.map(\.filename) == (unknown + known).map(\.name))
    }

    @Test func stoppingWhileWaitingForFieldsClearsThePendingSort() throws {
        let workspace = testWorkspace()
        let server = ServerReview(workspace: workspace, session: SortSession([:]))
        workspace.serverReview = server
        let tab = server.tab
        do {
            defer { server.stop() }
            server.display(captionListing())
            try startCaptionSort(workspace, in: tab)
            #expect(tab.customSortRequest?.needsRemoteFields == true)
        }
        #expect(!tab.customSortPending && tab.customSortRequest == nil && tab.customSortTask == nil)
        #expect(server.filterRemaining == 0)
    }

    @Test func changingReadOrderRefreshesLoadedAndPendingFieldsWithoutMovingSelection() async throws {
        let folder = captionListing()
        let initial = Dictionary(uniqueKeysWithValues: folder.photos.map {
            ($0.id, RemoteFields(values: .init(caption: "Sidecar " + $0.id)))
        })
        let jpeg = Dictionary(uniqueKeysWithValues: zip(folder.photos, folder.photos.reversed()).map {
            ($0.id, RemoteFields(values: .init(caption: "JPEG " + $1.id)))
        })
        let session = SortSession(initial, behavior: .holdSecondBatch(jpegFirst: jpeg))
        let workspace = testWorkspace()
        let server = ServerReview(workspace: workspace, session: session)
        workspace.serverReview = server
        defer { server.stop() }
        server.display(folder)
        let tab = server.tab
        let first = try #require(tab.focused)
        tab.choose(first.id, in: .grid, gesture: .toggle)
        try startCaptionSort(workspace, in: tab)
        try await waitUntil { await session.holdingBatch }
        try #require(!server.fields.isEmpty && server.fields.count < folder.photos.count)
        for (key, field) in server.fields {
            let photo = try #require(server.rows[key])
            #expect(field.values.caption == initial[photo.id]?.values.caption)
        }

        workspace.setMetadataReadOrder(.jpegSidecarRAW)
        await session.releaseBatch()
        try await waitUntil { !tab.customSortPending && server.fields.count == folder.photos.count }
        #expect(await session.jpegReads.sorted() == folder.photos.map(\.id).sorted())
        for (key, photo) in server.rows {
            #expect(server.fields[key]?.values.caption == jpeg[photo.id]?.values.caption)
        }
        #expect(tab.visible.map(\.filename) == folder.photos.reversed().map(\.name))
        #expect(tab.focused?.id == first.id && tab.selection == [first.id])

        workspace.setMetadataReadOrder(.default)
        try await waitUntil { !tab.customSortPending && server.fields.count == folder.photos.count }
        #expect(tab.visible.map(\.filename) == folder.photos.map(\.name))
        #expect(tab.focused?.id == first.id && tab.selection == [first.id])
    }

    @Test func listingSortsFollowThePairedJPEGAndRefreshWithoutMovingSelection() async throws {
        let workspace = testWorkspace()
        let server = ServerReview(workspace: workspace, session: SortSession([:]))
        workspace.serverReview = server
        defer { server.stop() }
        server.display(listing())
        let tab = server.tab
        let a = try #require(tab.focused)
        tab.choose(a.id, in: .grid, gesture: .toggle)
        let presets = workspace.saved.reviewSortPresets
        for (preset, expected) in [(presets[0], ["C.dng", "A.arw", "B.tif"]),
                                   (presets[4], ["B.tif", "C.dng", "A.arw"]),
                                   (presets[3], ["C.dng", "A.arw", "B.tif"])] {
            let action = workspace.customSortAction(preset, in: tab)
            try #require(action.isEnabled)
            action.perform()
            await tab.customSortTask?.value
            #expect(tab.visible.map(\.filename) == expected)
            #expect(workspace.customSortAction(preset, in: tab).isChecked)
        }
        server.display(listing(jpegBytes: 250))
        await tab.customSortTask?.value
        #expect(tab.visible.map(\.filename) == ["C.dng", "B.tif", "A.arw"])
        workspace.reviewCommandAction(.reverseSort, surfaceMode: .grid).perform()
        #expect(tab.visible.map(\.filename) == ["A.arw", "B.tif", "C.dng"])
        #expect(tab.focused?.id == a.id && tab.selection == [a.id])
    }

    @Test func remoteMarksAndEditorialSortsWaitForUnseenPhotosAndKeepFailedReadsUnknown() async throws {
        let photos = (0..<16).map { index in
            RemotePhoto(id: "\(index)", files: [file("A\(index).jpg", 10)], ambiguous: false)
        }
        var fields = Dictionary(uniqueKeysWithValues: photos.map { ($0.id, RemoteFields(values: .init(caption: "Middle"))) })
        fields["0"] = RemoteFields(values: .init(rating: 3, label: "Red", caption: "Zulu"), tagged: true)
        fields["14"] = RemoteFields(values: .init(rating: 2, label: "Blue", caption: "Alpha"), tagged: true)
        fields.removeValue(forKey: "15")
        let session = SortSession(fields)
        let workspace = testWorkspace()
        let server = ServerReview(workspace: workspace, session: session)
        workspace.serverReview = server
        defer { server.stop() }
        server.display(RemoteFolder(path: [], children: [], photos: photos, revision: "one"))
        let tab = server.tab
        let preset = workspace.saved.reviewSortPresets[2]
        workspace.customSortAction(preset, in: tab).perform()
        #expect(tab.customSortPending && tab.customSortTask == nil)
        let deadline = ContinuousClock.now + .seconds(3)
        while tab.customSortPending && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(!tab.customSortPending)
        #expect(await session.reads.sorted() == photos.map(\.id).sorted())
        #expect(tab.visible.first?.filename == "A15.jpg")
        #expect(tab.visible.suffix(2).map(\.filename) == ["A14.jpg", "A0.jpg"])

        var presets = workspace.saved.reviewSortPresets
        presets[2].primary = "{caption}"
        presets[2].secondary = "{filenamebase}"
        presets[2].reverseSecondary = true
        try workspace.saveCustomSorts(presets)
        await tab.customSortTask?.value
        #expect(tab.visible.prefix(3).map(\.filename) == ["A15.jpg", "A14.jpg", "A13.jpg"])
        #expect(tab.visible.last?.filename == "A0.jpg")

        presets[2].primary = "{rating}"
        presets[2].secondary = ""
        try workspace.saveCustomSorts(presets)
        await tab.customSortTask?.value
        #expect(tab.visible.first?.filename == "A15.jpg")
        let last = try #require(tab.visible.last)
        #expect(last.filename == "A0.jpg")
        let job = UUID()
        workspace.presentMark(.rating(1), command: job, targets: [last], tab: tab, mode: .grid,
                              clearingFolder: false, inspecting: false, holdFrame: false)
        await tab.customSortTask?.value
        #expect(tab.visible.suffix(2).map(\.filename) == ["A0.jpg", "A14.jpg"])
        _ = workspace.marksStore.finishQueuedMark(job, for: last.id)
        workspace.synchronizeCustomSort(in: tab, forceRefresh: true)
        await tab.customSortTask?.value
        #expect(tab.visible.last?.filename == "A0.jpg")
        #expect(await session.reads.count == photos.count)
    }

    @Test func serverSortPathsUseTheShareAndNeverTheTemporaryDisplayKey() async throws {
        let workspace = testWorkspace()
        let server = ServerReview(workspace: workspace, session: SortSession([:]))
        workspace.serverReview = server
        defer { server.stop() }
        let path = ["2026", "Day #2"]
        let photos = listing().photos
        server.display(RemoteFolder(path: path, children: [], photos: photos, revision: "nested"))
        let tab = server.tab
        let photo = try #require(tab.visible.first)
        var presets = workspace.saved.reviewSortPresets
        presets[0].primary = "{folder}|{folderpath}"
        presets[0].secondary = "{path}"
        presets[0].reverseSecondary = true
        let sort = try presets[0].compiled()
        let combined = try ReviewCustomSortPreset(slot: 1, name: "Paths", primary: "{fldr}|{fpth}|{path}").compiled()
        for (components, prefix) in [(path, "Day #2|/2026/Day #2|/2026/Day #2/"), ([], "/|/|/")] {
            let expected = try ReviewCustomSortPreset(slot: 1, name: "Expected", primary: prefix + "{filename}").compiled()
            #expect(combined.inServerFolder(components).keys(for: photo) == expected.keys(for: photo))
        }
        try workspace.saveCustomSorts(presets)
        let action = workspace.customSortAction(presets[0], in: tab)
        try #require(action.isEnabled && !sort.needsCameraFacts && !sort.needsEditorialMetadata)
        action.perform()
        await tab.customSortTask?.value
        #expect(tab.sort == .custom)
        #expect(tab.visible.map(\.filename) == ["C.dng", "B.tif", "A.arw"])
        #expect(tab.focus == photo.id)
        server.display(RemoteFolder(path: path, children: [], photos: photos, revision: "refreshed"))
        await tab.customSortTask?.value
        #expect(tab.visible.map(\.filename) == ["C.dng", "B.tif", "A.arw"])
    }

    @Test func unsupportedSecondaryKeysDisableOnlyTheAffectedRemoteSort() async throws {
        let workspace = testWorkspace()
        let server = ServerReview(workspace: workspace, session: SortSession([:]))
        workspace.serverReview = server
        defer { server.stop() }
        server.display(listing())
        let tab = server.tab
        var presets = workspace.saved.reviewSortPresets
        presets[0].primary = "{moddate}"
        presets[0].secondary = "{filename}"
        try workspace.saveCustomSorts(presets)
        workspace.customSortAction(presets[0], in: tab).perform()
        await tab.customSortTask?.value
        #expect(tab.visible.map(\.filename) == ["C.dng", "B.tif", "A.arw"])
        // A server without a camera capability must never receive a new wire command.
        #expect(!workspace.reviewCommandAction(.sortCaptureTime, surfaceMode: .grid).isEnabled)
        for variable in ["{iso}", "{width}", "{hascrop}", "{time}", "{date}"] {
            presets[0].secondary = variable
            let action = workspace.customSortAction(presets[0], in: tab)
            #expect(!action.isEnabled && !action.isChecked)
            #expect(action.disabledReason?.contains("Slug Server") == true)
            action.perform()
            #expect(tab.sort == .custom)
        }
        try workspace.saveCustomSorts(presets)
        #expect(tab.sort == .filename)
        #expect(workspace.notice?.contains("filename") == true)
        #expect(tab.visible.map(\.filename) == ["A.arw", "B.tif", "C.dng"])
    }
}
