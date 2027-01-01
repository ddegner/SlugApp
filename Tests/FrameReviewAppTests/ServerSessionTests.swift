import Foundation
@testable import FrameReviewCore
import ImageIO
import Testing
@testable import FrameReviewApp
@testable import SlugWorker

/// Exercise the actual client state machine and worker without keys, a network
/// or an app profile. A lost response occurs after the real publication.
actor InProcessServer: ServerSession {
    let peerID: String
    private let parent: InProcessServer?
    private var visit: UUID?
    func anotherVisit() -> any ServerSession { InProcessServer(parent: parent ?? self) }
    func releaseVisit() async {
        _ = try? await (parent ?? self).command(.releaseVisit(id: visit))
    }

    private init(parent: InProcessServer) {
        self.parent = parent
        visit = UUID()
        peerID = parent.peerID
        worker = nil
    }

    let worker: SlugWorker!
    var dropReply = false
    var refuseSave = false
    var saveCount = 0
    var jpegReviewCounts = [Int]()
    var templateFacts = [(count: Int, date: Bool, place: Bool, gps: Bool)]()
    var uploadChunks = [Int]()
    private var pauseUpload = false
    func holdUpload(_ value: Bool) { pauseUpload = value }
    var copyPublications = 0
    private var pauseCopy = false
    func holdCopy(_ held: Bool) { pauseCopy = held }
    var templatePublications = 0
    private var pauseTemplate = false
    func holdTemplate(_ held: Bool) { pauseTemplate = held }
    var receiptRequests = [UUID]()
    var infoRequests = 0
    private var pauseInfo = false
    func holdInfo(_ value: Bool) { pauseInfo = value }
    var stoppedInfo = 0
    private var pauseTree = false
    private var refuseTree = false
    private(set) var treePages = 0
    func slowTree(refuse: Bool) {
        refuseTree = refuse
        pauseTree = !refuse
    }
    var reads = [String]()
    var fieldBatches = [[String]]()
    private var reader: InProcessServer?
    func usePreviewReader(_ reader: InProcessServer) { self.reader = reader }
    private(set) var readerAttempts = 0
    func previewReader(path: [String], revision: String, primaryWritable: Bool) async -> InProcessServer? {
        readerAttempts += 1
        return reader
    }
    private var previewFailure = false
    func failNextPreview() { previewFailure = true }
    var previews = [Int]()
    private var heldPreviewSizes = Set<Int>()
    private var omittedPreviewID: String?
    func omitPreview(_ id: String) { omittedPreviewID = id }
    private var usePreviewCache = false
    func holdPreviews(_ sizes: Set<Int>) { heldPreviewSizes = sizes }
    var previewGroups = [[String]]()
    var tinyGroups = [[String]]()
    var preferredPrimary = [Bool]()
    var downloads = [[String]]()
    var downloadedFiles = [[RemoteFile]]()
    var downloadFolders = [URL]()
    private var delayDownloadAfter: Int?
    func holdDownloads(_ value: Bool, after count: Int = 0) { delayDownloadAfter = value ? count : nil }
    var previewMedia: MediaPipeline?
    private(set) var cacheChecks = 0
    private var pauseCache = false
    private var heldLookup: CheckedContinuation<Void, Never>?
    func holdCache(_ hold: Bool) {
        pauseCache = hold
        if !hold { heldLookup?.resume(); heldLookup = nil }
    }
    var cachePaused: Bool { heldLookup != nil }
    var cameraBatches = [[String]]()
    var watchCount = 0
    var watchPaused = false
    var returningWatch = false
    var remembered: RemoteFolder?
    var pings = 0
    var connections = 0
    var disconnects = 0
    var folderReads = [[String]]()
    func pauseWatch(_ value: Bool) { watchPaused = value }
    func rememberListing(_ folder: RemoteFolder) async { remembered = folder }
    var delayCamera = false
    func holdCamera(_ value: Bool) { delayCamera = value }
    var delayFields = false
    var holdSaveResponse = false
    var startedFields = [String]()

    init(root: URL, state: URL, peer: String = "test-client") throws {
        parent = nil
        peerID = peer
        worker = try SlugWorker(root: root, expected: Directory.identifier(root), state: state)
    }

    func dropNextReply() { dropReply = true }
    func refuseNextSave() { refuseSave = true }
    func delayReads(_ value: Bool) { delayFields = value }
    func holdSaves(_ value: Bool) { holdSaveResponse = value }
    func renderPreviews(using media: MediaPipeline, withCache: Bool = false) {
        previewMedia = media
        usePreviewCache = withCache
    }

    private var appVersion = SlugWire.version

    func changeAppPatch() {
        let parts = SlugWire.version.split(separator: ".")
        appVersion = "\(parts[0]).\(parts[1]).\(parts[2] == "0" ? 1 : 0)"
    }

    func connect() async throws -> RemoteHello {
        if let parent { visit = nil; return try await parent.connect() }
        connections += 1
        guard case .hello(let hello) = try worker.execute(.hello(version: appVersion)) else {
            throw RemoteError("Missing greeting")
        }
        return hello
    }

    func disconnect() { disconnects += 1 }

    func command(_ command: RemoteCommand) async throws -> RemoteReply {
        if let parent { return try await parent.command(visit.map { .visit(id: $0, request: command) } ?? command) }
        if case .folderChildren(let path) = command { folderReads.append(path) }
        if case .outcome(let job) = command { receiptRequests.append(job) }
        if case .camera(let ids, _) = command {
            cameraBatches.append(ids)
            while delayCamera { try await Task.sleep(for: .milliseconds(5)) }
        }
        if case .fields(let ids, _) = command {
            fieldBatches.append(ids)
            startedFields += ids
            while delayFields { try await Task.sleep(for: .milliseconds(5)) }
            reads += ids
        }
        if case .folderInfo(_, _, let stop) = command {
            if stop { stoppedInfo += 1 }
            else { infoRequests += 1 }
        }
        if case .reviewJPEG(let targets, _) = command { jpegReviewCounts.append(targets.count) }
        if case .templateFacts(let targets, _, let date, let place, let gps) = command {
            templateFacts.append((targets.count, date, place, gps))
        }
        let writesMetadata: Bool
        switch command {
        case .save, .writeMetadata, .beginTemplate: writesMetadata = true
        default: writesMetadata = false
        }
        if writesMetadata {
            saveCount += 1
            if refuseSave {
                refuseSave = false
                throw SlugRefusal(reason: "Refused")
            }
        }
        let reply: RemoteReply
        do { reply = try worker.execute(command) }
        catch { throw SlugRefusal(reason: error.localizedDescription) }
        if case .folderInfo(_, _, false) = command {
            while pauseInfo { try await Task.sleep(for: .milliseconds(5)) }
        }
        if case .listTree = command {
            treePages += 1
            if refuseTree { throw SlugRefusal(reason: "Cannot open this child.") }
            while pauseTree { try await Task.sleep(for: .milliseconds(5)) }
        }
        if case .watch = command {
            watchCount += 1
            returningWatch = true
            while watchPaused && !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)) }
            returningWatch = false
        }
        if case .ping = command { pings += 1 }
        if writesMetadata {
            while holdSaveResponse { try await Task.sleep(for: .milliseconds(5)) }
        }
        var canDrop = writesMetadata
        if case .beginTemplate = command { canDrop = false }
        if case .continueTemplate(let cursor, false) = command {
            if case .templateProgress(let next) = reply {
                canDrop = next.verified > cursor.verified
            } else { canDrop = true }
            if canDrop {
                templatePublications += 1
                while pauseTemplate { try await Task.sleep(for: .milliseconds(5)) }
            }
        }
        if case .uploadChunk(_, _, _, let data, _) = command {
            uploadChunks.append(data.count)
            while pauseUpload { try await Task.sleep(for: .milliseconds(5)) }
        }
        if case .continueCopy(_, false) = command {
            copyPublications += 1
            canDrop = true
            while pauseCopy { try await Task.sleep(for: .milliseconds(5)) }
        }
        if canDrop, dropReply {
            dropReply = false
            throw RemoteError("Lost the reply")
        }
        return reply
    }

    private var pauseListing = false
    func holdListings(_ value: Bool) { pauseListing = value }
    private(set) var listings = [[String]]()
    private var deliveredListing: [String]?

    func waitForListing(_ path: [String], delivered: Bool = false) async throws {
        let end = ContinuousClock.now + .seconds(5)
        while (delivered ? deliveredListing : listings.last) != path && ContinuousClock.now < end {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require((delivered ? deliveredListing : listings.last) == path)
    }

    private func startListing(_ path: [String]) async throws {
        listings.append(path)
        while pauseListing { try await Task.sleep(for: .milliseconds(5)) }
    }

    func list(_ path: [String]) async throws -> RemoteFolder {
        try await (parent ?? self).startListing(path)
        guard case .folder(let folder) = try await command(.list(path: path, known: nil)) else {
            throw RemoteError("Missing listing")
        }
        deliveredListing = path
        return folder
    }

    func cachedPreview(_ photo: RemotePhoto, size: Int, preferPrimary: Bool) async -> ReviewImage? {
        guard usePreviewCache, let previewMedia else { return nil }
        let image = await previewMedia.serverImage(photo, namespace: peerID, size: size, preferPrimary: preferPrimary)
        cacheChecks += 1
        if pauseCache { await withCheckedContinuation { heldLookup = $0 } }
        return image
    }

    func images(_ photos: [RemotePhoto], size: Int, preferPrimary: Bool, allowEmbedded: Bool = false) async throws -> [String: ReviewImage] {
        var result = [String: ReviewImage]()
        var missing = photos
        if usePreviewCache, let previewMedia {
            let batch = try await previewMedia.cachedServerPreviews(photos, namespace: peerID, size: size,
                                                                   preferPrimary: preferPrimary)
            result = batch.images
            missing = batch.missing
            if missing.isEmpty { return result }
        }
        if allowEmbedded {
            tinyGroups.append(missing.map(\.id))
            let revisions = Dictionary(uniqueKeysWithValues: missing.map { ($0.id, $0.revision) })
            guard case .thumbnails(let tiny) = try await command(.previews(ids: missing.map(\.id), size: size,
                preferPrimary: preferPrimary, revisions: revisions, allowEmbedded: true)) else { throw RemoteError("No thumbnails") }
            return result.merging(tiny.compactMapValues(CameraPreview.tiny)) { first, _ in first }
        }
        previews.append(size)
        previewGroups.append(missing.map(\.id))
        preferredPrimary.append(preferPrimary)
        if previewFailure { previewFailure = false; throw RemoteError("Lost preview connection") }
        if heldPreviewSizes.contains(size) {
            let deadline = ContinuousClock.now + .seconds(10)
            while heldPreviewSizes.contains(size), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(2))
            }
            try #require(!heldPreviewSizes.contains(size))
        }
        try await Task.sleep(for: .milliseconds(30))
        let revisions = Dictionary(missing.map { ($0.id, $0.revision) }, uniquingKeysWith: { first, _ in first })
        guard let previewMedia,
              case .previews(let data) = try await command(.previews(ids: missing.map(\.id), size: size,
                  preferPrimary: preferPrimary, revisions: revisions)) else { return [:] }
        for photo in missing where photo.id != omittedPreviewID {
            if let bytes = data[photo.id] {
                result[photo.id] = await previewMedia.serverImage(photo, namespace: peerID, size: size, preferPrimary: preferPrimary, received: bytes)
            }
        }
        return result
    }

    func downloadCopies(_ photos: [RemoteDownload], to folder: URL,
                        expected: IngestDirectorySnapshot?, progress: (@Sendable (Int) async -> Void)?) async throws -> [PhotoFile] {
        downloads.append(photos.map(\.id))
        downloadedFiles.append(photos.flatMap(\.files))
        downloadFolders.append(folder)
        while let delayDownloadAfter, downloads.count > delayDownloadAfter { try await Task.sleep(for: .milliseconds(5)) }
        return try await RemoteDownload.write(photos, to: folder, expected: expected, progress: progress) { requests in
            var replies = [RemoteReply]()
            for request in requests { replies.append(try await command(request)) }
            return replies
        }
    }

    func value(_ id: String) async throws -> RemoteFields {
        guard case .fields(let fields) = try await command(.fields(ids: [id], order: MetadataReadOrder.default.wire)),
              let value = fields[id] else { throw RemoteError("Missing fields") }
        return value
    }
}

@MainActor
struct ServerSessionTests {
    func eventually(_ ready: () -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(5)
        while !ready() && ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(5)) }
        try #require(ready())
    }

    func attach(_ workspace: Workspace, _ session: InProcessServer) async throws -> ServerReview {
        let server = ServerReview(workspace: workspace, session: session)
        server.policy = .sidecar
        workspace.serverReview = server
        server.attach()
        server.open([])
        try await eventually { !server.loading }
        try #require(server.connected, "\(server.problem ?? "connection failed")")
        return server
    }

    func withServerFolders(count: Int, _ test: (URL, URL) async throws -> Void) async throws {
        let dir = testTemporaryDirectory.appendingPathComponent(UUID().uuidString)
        let photos = dir.appendingPathComponent("Photos"), state = dir.appendingPathComponent("State")
        defer { try? FileManager.default.removeItem(at: dir) }
        for folder in [photos, state] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        }
        let context = try #require(CGContext(data: nil, width: 32, height: 24, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let image = try #require(context.makeImage())
        let bytes = NSMutableData()
        let encoder = try #require(CGImageDestinationCreateWithData(bytes, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(encoder, image, nil)
        try #require(CGImageDestinationFinalize(encoder))
        for i in 0..<count { try (bytes as Data).write(to: photos.appendingPathComponent("A\(i).jpg")) }
        try await test(photos, state)
    }

    func fixture(count: Int = 1, seed: XMPPatch? = nil,
                         _ test: (URL, Workspace, InProcessServer, ServerReview) async throws -> Void) async throws {
        try await withServerFolders(count: count) { photos, state in
            let workspace = testWorkspace()
            let session = try InProcessServer(root: photos, state: state)
            if let seed {
                _ = try await session.connect()
                let id = try #require(try await session.list([]).photos.first?.id)
                _ = try await session.command(.save(job: UUID(), ids: [id], policy: .sidecar, patch: seed,
                                                      order: MetadataReadOrder.default.wire))
            }
            let server = try await attach(workspace, session)
            defer { workspace.serverReview?.stop() }
            try await test(photos, workspace, session, server)
        }
    }

    @Test(arguments: [ReviewMode.preview, .compare, .survey])
    func downloadUsesTheDisplayedPhotoEvenWithNoSelectionAndKeepsItThroughSetup(mode: ReviewMode) async throws {
        try await fixture(count: 3) { root, workspace, session, server in
            let tab = server.tab
            if mode == .survey {
                await workspace.registerReviewMark(.tag(true), for: tab.visible, in: tab, mode: .grid)?.value
                workspace.surveyHasFocus = true
            }
            let photos = tab.visible
            let expected = try #require(server.rows[photos[2].id]?.id)
            tab.selection = Set(photos.prefix(2).map(\.id))
            tab.mode = mode
            if mode == .survey {
                workspace.refreshSurvey(in: tab)
                tab.survey.focus = photos[2].id
                tab.survey.isInspecting = true
            } else {
                if mode == .compare { tab.reference = photos[0].id }
                tab.inspect(photos[2].id, in: mode)
            }
            server.writable = false
            let action = server.downloadAction(in: mode) { _ in
                tab.inspect(photos[1].id, in: mode)
                return root.deletingLastPathComponent()
            }
            tab.selection = []
            #expect(!workspace.reviewCommandAction(.copyPhotos, surfaceMode: .grid).isEnabled)
            #expect(workspace.reviewCommandAction(.copyPhotos, surfaceMode: mode).isEnabled)
            #expect(!workspace.reviewCommandAction(.copyOnServer, surfaceMode: mode).isEnabled)
            action.perform()
            try await eventually { !server.busy }
            #expect(await session.downloads == [[expected]])
            #expect(tab.selection.isEmpty)
        }
    }

    @Test func downloadKeepsTheAcceptedOrderAndCompanionsAcrossPresentation() async throws {
        try await fixture(count: 3) { root, workspace, session, server in
            let tab = server.tab
            server.writable = false
            let photos = tab.visible
            let expected = try photos.prefix(2).map { photo in try #require(server.rows[photo.id]?.id) }
            tab.selection = Set(photos.prefix(2).map(\.id))
            tab.inspect(photos[2].id, in: .preview)
            server.includeCompanions = true
            let action = server.downloadAction { picker in
                #expect(picker.components == .both)
                #expect(picker.includesSidecars)
                return root.deletingLastPathComponent()
            }
            try #require(action.isEnabled)
            tab.selection = [photos[2].id]
            server.includeCompanions = false
            action.perform()
            #expect(workspace.reviewCommandAction(.copyPhotos, surfaceMode: .preview).isEnabled)
            try await eventually { !server.busy }
            #expect(await session.downloads == [expected])
            #expect(await session.downloadedFiles.first?.map(\.name) == photos.prefix(2).map(\.filename))
            #expect(tab.selection == [photos[2].id])

            let stale = server.downloadAction { _ in Issue.record("An old command reopened the picker"); return nil }
            server.open([])
            try await eventually { !server.loading }
            stale.perform()
            #expect(await session.downloads == [expected])
        }
    }

    @Test func filteredLightTablePhotoIsADownloadTargetOnlyInItsOwnView() async throws {
        try await fixture(count: 2, seed: ReviewMarkValue.tag(true).patch) { _, workspace, session, server in
            try await eventually { server.fields.count == 2 }
            await session.renderPreviews(using: workspace.media)
            let tab = server.tab
            workspace.reviewCommandAction(.showUntagged, surfaceMode: .grid).perform()
            try await eventually { tab.visible.count == 1 }
            let sheet = try #require(tab.visible.first)
            tab.mode = .survey
            workspace.refreshSurvey(in: tab)
            let tagged = try #require(tab.survey.frames.first)
            try #require(tab.position[tagged.id] == nil)
            tab.choose(tagged.id, in: .survey, gesture: .toggle)
            #expect(tab.hasSelection(in: .survey))
            #expect(!server.downloadAction(in: .grid).isEnabled)
            let download = workspace.reviewCommandAction(.copyPhotos, surfaceMode: .survey)
            #expect(download.isEnabled)
            #expect(download.title == "Download Selected…")
            let thumbnail = await server.image(tagged.id, size: 384)
            let preview = await server.image(tagged.id, size: 2048, priority: .preview)
            #expect(thumbnail != nil && preview != nil)
            #expect(tab.visible == [sheet])
            #expect(tab.selection == [tagged.id])
            tab.mode = .grid
            #expect(await server.image(tagged.id, size: 384) == nil)
            #expect(await session.previews == [384, 2048])
        }
    }

    @Test func removeFromLightTableOnlyUntagsTheNamedPhotoAndCanBeUndone() async throws {
        try await fixture(count: 2) { _, workspace, session, server in
            let tab = server.tab
            await workspace.registerReviewMark(.tag(true), for: tab.captures, in: tab, mode: .grid)?.value
            try await eventually { server.fields.count == 2 }
            tab.mode = .survey
            workspace.refreshSurvey(in: tab)
            try #require(tab.survey.frames.count == 2)
            let ids = tab.survey.frames.map(\.id)
            tab.survey.focus = ids[0]
            tab.selection = Set(ids)
            server.writable = false
            #expect(!workspace.reviewCommandAction(.removeFromSurvey, surfaceMode: .survey).isEnabled)
            server.writable = true
            let remove = workspace.reviewCommandAction(.removeFromSurvey, surfaceMode: .survey)
            try #require(remove.isEnabled)
            remove.perform()
            try await eventually { !server.busy }
            let removed = try #require(server.rows[ids[0]])
            let kept = try #require(server.rows[ids[1]])
            #expect(try await session.value(removed.id).tagged == false)
            #expect(try await session.value(kept.id).tagged == true)
            #expect(tab.survey.frames.map(\.id) == [ids[1]])
            server.history(.undo)
            try await eventually { !server.busy && tab.survey.frames.count == 2 }
            let restored = try #require(server.rows[ids[0]])
            #expect(try await session.value(restored.id).tagged == true)
        }
    }

    @Test func jumpToNewestAfterRefreshKeepsTheExistingSelection() async throws {
        try await fixture { root, workspace, _, server in
            let tab = server.tab
            let first = try #require(tab.focused)
            tab.choose(first.id, in: .grid, gesture: .toggle)
            #expect(!workspace.reviewCommandAction(.jumpToNewest, surfaceMode: .grid).isEnabled)
            try FileManager.default.copyItem(at: root.appendingPathComponent("A0.jpg"), to: root.appendingPathComponent("A1.jpg"))
            server.open([])
            try await eventually { !server.loading && tab.visible.count == 2 }
            #expect(tab.focused?.id == first.id)
            let jump = workspace.reviewCommandAction(.jumpToNewest, surfaceMode: .grid)
            try #require(jump.isEnabled)
            jump.perform()
            #expect(tab.focused?.filename == "A1.jpg")
            #expect(tab.selection == [first.id])
            #expect(!workspace.reviewCommandAction(.jumpToNewest, surfaceMode: .grid).isEnabled)
        }
    }

    @Test func captionSortFollowsVerifiedSaveAndUndoWithoutLosingSelection() async throws {
        try await fixture(count: 2) { _, workspace, _, server in
            let tab = server.tab
            var presets = workspace.saved.reviewSortPresets
            presets[0].primary = "{caption}"
            presets[0].secondary = ""
            try workspace.saveCustomSorts(presets)
            workspace.customSortAction(presets[0], in: tab).perform()
            try await eventually { !tab.customSortPending && server.fields.count == 2 }
            let original = tab.visible.map(\.id)
            tab.selection = [original[0]]
            server.changeCaption("Zulu", keys: [original[0]])
            server.applyMetadata()
            try await eventually { !server.busy && !tab.customSortPending }
            #expect(tab.visible.map(\.id) == Array(original.reversed()))
            #expect(tab.selection == [original[0]])
            server.history(.undo)
            try await eventually { !server.busy && !tab.customSortPending }
            #expect(tab.visible.map(\.id) == original)
            #expect(tab.selection == [original[0]])
        }
    }

    @Test func rejectedDraftCannotMoveToReplacement() async throws {
        try await fixture { root, _, session, server in
            let key = try #require(server.tab.focused?.id)
            server.changeCaption("For the original", keys: [key])
            let url = root.appendingPathComponent("A0.jpg")
            try Data(contentsOf: url).write(to: url, options: .atomic)
            server.applyMetadata()
            try await eventually { !server.busy }
            #expect(server.dirty && server.draftBlocked && !server.canApplyDraft)
            #expect(server.caption == "For the original")
            server.applyMetadata()
            #expect(await session.saveCount == 1)
            #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("A0.jpg.xmp").path))
        }
    }

    @Test func missingReceiptCannotAttachSavedTextOrSelectionToAReplacementOnRelaunch() async throws {
        try await fixture { root, workspace, session, server in
            let id = try #require(server.tab.focused?.id)
            let row = try #require(server.rows[id])
            server.tab.scope = .selected
            server.tab.selection = [id]
            server.tab.reference = id
            workspace.updateVisible(in: server.tab)
            try #require(workspace.leaveSlugServer())
            await workspace.flushReviewSessions()?.value
            let saved = try PendingServerSave(peer: session.peerID, root: Directory.identifier(root),
                path: [], job: UUID(), action: .edit, targets: [.init(row)], caption: "Before the interruption", previous: nil)
            try saved.store(at: workspace.pendingServerSave)
            let url = root.appending(path: row.name)
            try Data(contentsOf: url).write(to: url, options: .atomic)
            let reopened = testWorkspace(supportDirectory: workspace.pendingServerSave.deletingLastPathComponent())
            let review = try await attach(reopened, session)
            defer { review.stop() }
            #expect(review.tab.scope == .selected && review.tab.selection.isEmpty && review.tab.reference == nil)
            #expect(review.dirty && review.draftBlocked && !review.canApplyDraft)
            #expect(review.draftText.contains("Before the interruption"))
            #expect(review.undo.isEmpty && review.pending == nil && review.unresolved != nil)
            #expect(await session.saveCount == 0)
        }
    }

    @Test func lostReplyAllowsDepartureAndRestoresUndoAfterAnAppPatch() async throws {
        try await fixture { root, workspace, session, server in
            let key = try #require(server.tab.focused?.id)
            await session.dropNextReply()
            server.changeCaption("Committed once", keys: [key])
            server.applyMetadata()
            #expect(await server.readyToQuit())
            let job = try #require(server.pending)
            #expect(!server.connected && workspace.leaveSlugServer())
            #expect(try PendingServerSave.read(at: workspace.pendingServerSave)?.job == job)
            await session.changeAppPatch()
            let reopened = testWorkspace(supportDirectory: workspace.pendingServerSave.deletingLastPathComponent())
            let review = try await attach(reopened, session)
            defer { review.stop() }
            #expect(await session.saveCount == 1)
            #expect(review.undo == [job] && !review.dirty)
            #expect(try PendingServerSave.read(at: workspace.pendingServerSave) == nil)
            review.history(.undo)
            try await eventually { !review.busy }
            #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("A0.jpg.xmp").path))
        }
    }

    @Test func earlyToggleReadsAuthoritativeTagWithoutInventingACaption() async throws {
        try await fixture(seed: ReviewMarkValue.tag(true).patch) { _, workspace, session, server in
            let photo = try #require(server.tab.focused)
            let remote = try #require(server.rows[photo.id])
            try #require(try await session.value(remote.id).tagged == true)
            server.fields[photo.id] = nil
            let task = workspace.registerReviewMark(nil, for: [photo], in: server.tab, mode: .grid)
            #expect(server.fields[photo.id] == nil)
            await task?.value
            #expect(try await session.value(remote.id).tagged == false)
            #expect(!workspace.marksStore.entry(for: photo.id).displayedTag)
        }
    }

    @Test func developedOnlyTagShowsThePreferredValueAndCanBeUndone() async throws {
        try await fixture(seed: ReviewMarkValue.tag(false).patch) { root, workspace, _, server in
            let photo = try #require(server.tab.focused)
            let image = root.appending(path: photo.filename)
            let sidecar = image.appendingPathExtension("xmp")
            let before = try Data(contentsOf: image)
            let untouched = try Data(contentsOf: sidecar)
            server.policy = .jpeg
            let job = workspace.registerReviewMark(nil, for: [photo], in: server.tab, mode: .grid)
            await job?.value
            try await eventually { server.fields[photo.id]?.tagged == false && server.undo.count == 1 }
            #expect(!workspace.marksStore.entry(for: photo.id).displayedTag)
            #expect(try Data(contentsOf: image) != before)
            #expect(try Data(contentsOf: sidecar) == untouched)
            workspace.setMetadataReadOrder(.jpegSidecarRAW)
            try await eventually { server.fields[photo.id]?.tagged == true }
            #expect(workspace.marksStore.entry(for: photo.id).displayedTag)
            server.history(.undo)
            try await eventually { !server.busy }
            #expect(try Data(contentsOf: image) == before)
            #expect(try Data(contentsOf: sidecar) == untouched)
        }
    }

    @Test func rapidRatingsFollowVerifiedRevisionsAndUndo() async throws {
        try await fixture { _, workspace, session, server in
            let photo = try #require(server.tab.focused)
            server.policy = .jpeg
            workspace.registerReviewMark(.rating(4), for: [photo], in: server.tab, mode: .grid)
            let last = workspace.registerReviewMark(.rating(5), for: [photo], in: server.tab, mode: .grid)
            #expect(workspace.marksStore.entry(for: photo.id).displayedRating == 5)
            await last?.value
            let current = try #require(server.rows[photo.id])
            #expect(try await session.value(current.id).values.rating == 5)
            #expect(server.undo.count == 2)
            server.history(.undo)
            try await eventually { !server.busy }
            let restored = try #require(server.rows[photo.id])
            #expect(try await session.value(restored.id).values.rating == 4)
        }
    }

    @Test func captionTypedDuringARatingFollowsOnlyTheVerifiedRewrite() async throws {
        try await fixture { _, workspace, session, server in
            server.policy = .jpeg
            let photo = try #require(server.tab.focused)
            try await eventually { server.fields[photo.id] != nil }
            let first = try #require(server.rows[photo.id])
            workspace.registerReviewMark(.rating(3), for: [photo], in: server.tab, mode: .grid)
            server.changeCaption("Typed while rating", keys: [photo.id])
            server.endMetadataEditing()
            #expect(await server.readyToQuit())
            let latest = try #require(server.rows[photo.id])
            let values = try await session.value(latest.id).values
            #expect(first.id != latest.id)
            #expect(values.caption == "Typed while rating" && values.rating == 3)
            #expect(await session.saveCount == 2)
        }
    }

    @Test func aMarkResumesInterruptedReadsForOtherVisiblePhotos() async throws {
        try await fixture(count: 30) { _, workspace, session, server in
            try await eventually { server.fields.count >= 12 }
            await session.delayReads(true)
            let photo = try #require(server.tab.focused)
            let other = try #require(server.tab.captures.last)
            let remote = try #require(server.rows[other.id])
            server.requestFields([other.id])
            let deadline = ContinuousClock.now + .seconds(3)
            while !(await session.startedFields.contains(remote.id)) && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            try #require(await session.startedFields.contains(remote.id))
            let task = workspace.registerReviewMark(.rating(2), for: [photo], in: server.tab, mode: .grid)
            await task?.value
            await session.delayReads(false)
            try await eventually { server.fields[other.id] != nil }
            #expect(await session.reads.filter { $0 == remote.id }.count == 1)
        }
    }

    @Test func refusalLeavesTheSessionOnline() async throws {
        try await fixture { _, workspace, session, server in
            await session.refuseNextSave()
            let photo = try #require(server.tab.focused)
            let task = workspace.registerReviewMark(.rating(2), for: [photo], in: server.tab, mode: .grid)
            await task?.value
            #expect(server.connected && server.pending == nil && server.unresolved != nil)
            server.acknowledge()
            #expect(server.canEdit && server.undo.isEmpty)
        }
    }

    @Test func aLongSaveCanStopWithoutLosingItsPlaceOrSplittingUndo() async throws {
        try await fixture(count: 40) { root, workspace, session, server in
            let target = Array(server.tab.captures.dropLast())
            let other = try #require(server.tab.captures.last)
            let focus = server.tab.focused?.id
            let selection = server.tab.selection
            await session.holdSaves(true)
            defer { Task { await session.holdSaves(false) } }
            let task = workspace.registerReviewMark(.rating(4), for: target, in: server.tab, mode: .grid)
            try await eventually { server.saveStatus != nil }
            let status = try #require(server.saveStatus)
            server.requestViewportFields([other.id])
            try await eventually { server.fields[other.id] != nil }
            workspace.stopJob(status)
            #expect(server.saveStatus?.phase == .stopping)
            await session.holdSaves(false)
            await task?.value
            #expect(server.saveStatus == nil && server.pending == nil)
            #expect(server.message?.contains("stopped") == true)
            #expect(server.tab.focused?.id == focus && server.tab.selection == selection)
            let files = try FileManager.default.contentsOfDirectory(atPath: root.path)
            #expect((1...32).contains(files.filter { $0.hasSuffix(".xmp") }.count))
            #expect(server.undo.count == 1)
            server.history(.undo)
            try await eventually { !server.busy }
            #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).count == 40)
        }
    }

    @Test func realBatchNamesUnattemptedPhotos() async throws {
        try await fixture(count: 3) { root, workspace, session, server in
            await session.delayReads(true)
            try Data("bad sidecar".utf8).write(to: root.appendingPathComponent("A1.jpg.xmp"))
            server.open([])
            try await eventually { !server.loading }
            let task = workspace.registerReviewMark(.rating(4), for: server.tab.captures, in: server.tab, mode: .grid)
            await task?.value
            #expect(server.message?.contains("1 saved (A0.jpg)") == true)
            #expect(server.message?.contains("1 failed (A1.jpg)") == true)
            #expect(server.message?.contains("1 not attempted (A2.jpg)") == true)
            #expect(server.undo.count == 1)
        }
    }

    @Test func visibleFieldsLeadBulkSelectionAndEachPhotoLoadsOnce() async throws {
        try await fixture(count: 1063) { _, workspace, session, server in
            try await eventually { server.fields.count == 12 }
            let captures = server.tab.visible
            let visible = Array(captures.suffix(12))
            let expected = try visible.map { try #require(server.rows[$0.id]?.id) }
            server.requestFields(captures.map(\.id))
            await workspace.loadViewportReviewMarks(visible, in: server.tab)
            try await eventually { server.fields.count == captures.count }
            let batches = await session.fieldBatches
            #expect(batches.first?.count == 12)
            #expect(batches.dropFirst().first == expected)
            #expect(batches.count == 35)
            #expect(batches.allSatisfy { $0.count <= 32 })
            #expect(batches.joined().count == captures.count)
            #expect(Set(batches.joined()) == Set(server.rows.values.map(\.id)))
        }
    }

    @Test func fieldsFollowTheViewAndFilteringCompletesTheFolder() async throws {
        try await fixture(count: 60) { _, workspace, session, server in
            try await eventually { server.fields.count >= 12 }
            #expect(await session.reads.count < 60)
            let last = try #require(server.tab.captures.last)
            server.requestFields([last.id])
            try await eventually { server.fields[last.id] != nil }
            server.tab.scope = .picks
            server.requestFields()
            try await eventually { server.filterRemaining == 0 }
            let hidden = try #require(server.tab.captures.first { server.fields[$0.id] == nil })
            #expect(server.fields.count < 60)
            #expect(workspace.knownTagCount(in: server.tab) == 0)
            #expect(!server.readyForEditing([hidden.id]))
            server.requestFields([hidden.id])
            try await eventually { server.fields[hidden.id] != nil }
            #expect(server.filterRemaining == 0)
            server.untagFolder(in: .grid)
            try await eventually { !server.busy && server.fields.count == 60 }
            #expect(await session.saveCount == 0)
        }
    }

    @Test func directRatingDoesNotEnableAnEmptyCaption() async throws {
        try await fixture(seed: .init(caption: .set("Already captioned"))) { _, workspace, session, server in
            await session.delayReads(true)
            let photo = try #require(server.tab.focused)
            server.fields[photo.id] = nil
            let task = workspace.registerReviewMark(.rating(4), for: [photo], in: server.tab, mode: .grid)
            #expect(server.fields[photo.id] == nil)
            await task?.value
            #expect(server.fields[photo.id] == nil)
            await session.delayReads(false)
            try await eventually { server.fields[photo.id]?.values.caption == "Already captioned" }
        }
    }

    @Test func previewPrecedesSpeculationAndCancelledTilesLeaveTheQueue() async throws {
        try await fixture(count: 3) { _, _, session, server in
            let ids = server.tab.visible.map(\.id)
            let first = Task { await server.image(ids[0], size: 384, priority: .visible) }
            let deadline = ContinuousClock.now + .seconds(3)
            while await session.previews.isEmpty && ContinuousClock.now < deadline { await Task.yield() }
            let stale = Task { await server.image(ids[1], size: 512, priority: .prefetch) }
            let fit = Task { await server.image(ids[2], size: 2048, priority: .preview) }
            stale.cancel()
            _ = await first.value
            _ = await fit.value
            _ = await stale.value
            #expect(await session.previews == [384, 2048])
        }
    }

    @Test func singlePhotoUsesTheSharedFieldEditsAndAutosavesOnDeparture() async throws {
        try await fixture { _, workspace, session, server in
            let key = try #require(server.tab.focused?.id)
            try await eventually { server.readyForEditing([key]) }
            server.editFromDetails(.metadata(.caption), value: .text("Caption"), keys: [key], mode: .grid)
            server.editFromDetails(.metadata(.headline), value: .text("A new headline"), keys: [key], mode: .grid)
            server.editFromDetails(.metadata(.keywords), value: .text("red, green"), keys: [key], mode: .grid)
            server.editFromDetails(.iptc(.city), value: .text("Boston"), keys: [key], mode: .grid)
            var resumed = false
            if !workspace.deferSelectionMetadataDeparture(resume: { resumed = true }) { resumed = true }
            #expect(resumed && workspace.selectionMetadataState.departure == nil)
            try await eventually { !server.busy }
            #expect(!server.dirty && server.undo.count == 1)
            let id = try #require(server.rows[key]?.id)
            let values = try await session.value(id).values
            #expect(values.caption == "Caption" && values.headline == "A new headline")
            #expect(values.iptc[.city] == .text("Boston"))
            #expect(values.keywords == ["red", "green"])
            #expect(await session.saveCount == 1)
        }
    }

    @Test func aRatingAfterTypingFollowsASingleVerifiedJPEGRewrite() async throws {
        try await fixture { _, workspace, session, server in
            server.policy = .jpeg
            let original = try #require(server.tab.focused)
            try await eventually { server.readyForEditing([original.id]) }
            server.editFromDetails(.metadata(.headline), value: .text("Track this photo"), keys: [original.id], mode: .grid)
            workspace.registerReviewMark(.rating(5), for: [original], in: server.tab, mode: .grid)
            try await eventually { !server.busy && workspace.selectionMetadataState.departure == nil }
            let current = try #require(server.rows[original.id])
            let fields = try await session.value(current.id)
            #expect(fields.values.headline == "Track this photo" && fields.values.rating == 5)
            #expect(await session.saveCount == 2)
        }
    }

    @Test func quietIntervalSavesWithoutLeavingTheFieldAndRetainsNewTyping() async throws {
        try await fixture(seed: .init(caption: .set("Original"))) { _, _, session, server in
            let key = try #require(server.tab.focused?.id)
            try await eventually { server.readyForEditing([key]) }
            await session.holdSaves(true)
            server.editFromDetails(.metadata(.caption), value: .text("First edit"), keys: [key], mode: .grid)
            #expect(!server.busy)
            try await eventually { server.pending != nil }
            #expect(server.readyForEditing([key]))
            server.editFromDetails(.metadata(.caption), value: .text("Original"), keys: [key], mode: .grid)
            server.editFromDetails(.metadata(.credit), value: .text("Second edit"), keys: [key], mode: .grid)
            await session.holdSaves(false)
            try await eventually { !server.busy && !server.dirty }
            let id = try #require(server.rows[key]?.id)
            let values = try await session.value(id).values
            #expect(values.caption == "Original" && values.credit == "Second edit")
            #expect(server.undo.count == 2)
        }
    }

    @Test func failedBatchRetainsChecksWithoutTakingOverTheNextPhoto() async throws {
        try await fixture(count: 3) { _, workspace, session, server in
            let tab = server.tab
            let keys = tab.captures.prefix(2).map(\.id)
            let next = tab.captures[2].id
            tab.selection = Set(keys)
            try await eventually { server.fields.count == 3 }
            server.changeCaption("First two", keys: keys)
            await session.refuseNextSave()
            workspace.select(next)
            let prompt = try #require(workspace.selectionMetadataState.departure)
            workspace.resolveSelectionMetadataDeparture(prompt, decision: .save)
            #expect(tab.selection == [next] && !workspace.hasReviewModal)
            server.changeCaption("Keep typing", keys: [next])
            try await eventually { !server.busy }
            let failed = try #require(server.unfinishedEdits.first)
            #expect(failed.keys == Set(keys) && failed.values[.metadata(.caption)] == .set(.text("First two")))
            #expect(tab.selection == [next] && tab.focus == next && server.caption == "Keep typing")
            server.acknowledge()
            #expect(!server.canReview(failed))
            server.discardDraft()
            tab.selection = Set(keys)
            try #require(server.canReview(failed))
            server.reviewUnfinishedEdit(failed)
            #expect(server.draft.checked == [.metadata(.caption)] && server.caption == "First two")
            #expect(await session.saveCount == 1)
        }
    }

    @Test func remoteSelectionUsesTheSameApplyDiscardAndUncheckedFieldRules() async throws {
        try await fixture(count: 3) { _, workspace, session, server in
            let keys = server.tab.captures.prefix(2).map(\.id)
            server.tab.selection = Set(keys)
            try await eventually { server.readyForEditing(keys) }
            server.editFromDetails(.metadata(.headline), value: .text("Batch"), keys: keys, mode: .grid)
            server.editFromDetails(.metadata(.credit), value: .text("Skipped"), keys: keys, mode: .grid)
            server.draft.setChecked(false, for: .metadata(.credit))
            var resumed = false
            #expect(workspace.deferSelectionMetadataDeparture { resumed = true })
            let prompt = try #require(workspace.selectionMetadataState.departure)
            #expect(prompt.applyTitle == "Apply to 2 Photos")
            #expect(workspace.departureApplyAction(prompt).isEnabled)
            await session.holdSaves(true)
            workspace.resolveSelectionMetadataDeparture(prompt, decision: .save)
            #expect(resumed && !server.dirty && server.busy)
            #expect(server.readyForEditing([server.tab.captures[2].id]))
            await session.holdSaves(false)
            try await eventually { !server.busy }
            for key in server.tab.captures.map(\.id) {
                let id = try #require(server.rows[key]?.id)
                let values = try await session.value(id).values
                #expect(values.headline == (keys.contains(key) ? "Batch" : nil))
                #expect(values.credit == nil)
            }
            server.editFromDetails(.metadata(.caption), value: .text("Discard me"), keys: keys, mode: .grid)
            resumed = false
            #expect(workspace.deferSelectionMetadataDeparture { resumed = true })
            let second = try #require(workspace.selectionMetadataState.departure)
            workspace.resolveSelectionMetadataDeparture(second, decision: .discard)
            #expect(!server.dirty && resumed)
            #expect(await session.saveCount == 1)
        }
    }

    @Test func forgettingRequiresDisconnectAndRemovesOnlyThatAccountsShortcuts() async throws {
        try await fixture { root, workspace, _, _ in
            let primary = try JSONDecoder().decode(SlugProfile.self, from: Data(#"{"host":"studio","user":"editor","hostKey":"test"}"#.utf8))
            let other = try JSONDecoder().decode(SlugProfile.self, from: Data(
                #"{"profileID":"\#(UUID())","host":"desk","user":"editor","hostKey":"test"}"#.utf8))
            let folder = try workspace.serverFolders.add(ServerFolder(profile: primary, root: "a", path: []))
            let child = try workspace.serverFolders.add(ServerFolder(profile: primary, root: "a", path: ["day"]))
            let retained = try workspace.serverFolders.add(ServerFolder(profile: other, root: "b", path: []))
            workspace.serverFolders.setExpanded(true, for: child.sidebarRoot)
            await #expect(throws: RemoteError.self) { try await workspace.forgetServer(primary) }
            #expect(workspace.serverFolders.items.contains(folder))
            try workspace.serverFolders.removeShortcuts(for: primary)
            #expect(workspace.serverFolders.items == [retained])
            #expect(!workspace.serverFolders.isExpanded(child.sidebarRoot))
            #expect(FileManager.default.fileExists(atPath: root.appending(path: "A0.jpg").path))
        }
    }

    @Test func switchingAccountsKeepsConnectionsAndDisconnectTargetsOnlyItsOwnServer() async throws {
        try await fixture { root, workspace, _, previous in
            previous.stop()
            @MainActor func connect(_ name: String) async throws -> (ServerFolder, InProcessServer, ServerReview) {
                let profile = try JSONDecoder().decode(SlugProfile.self, from: Data(
                    #"{"profileID":"\#(UUID())","host":"\#(name)","user":"editor","hostKey":"test"}"#.utf8))
                let state = root.deletingLastPathComponent().appending(path: name)
                try FileManager.default.createDirectory(at: state, withIntermediateDirectories: false,
                                                        attributes: [.posixPermissions: 0o700])
                let session = try InProcessServer(root: root, state: state, peer: profile.namespace)
                let shortcut = try workspace.serverFolders.add(ServerFolder(profile: profile, root: Directory.identifier(root), path: []))
                let server = ServerReview(workspace: workspace, session: session, location: shortcut)
                workspace.serverReview = server
                server.attach()
                server.open([])
                try await eventually { server.connected && !server.loading }
                return (shortcut, session, server)
            }
            let (first, session, one) = try await connect("studio")
            defer { one.stop() }
            try #require(workspace.leaveSlugServer(keepingConnection: true))
            let (second, other, two) = try await connect("desk")
            defer { two.stop() }
            workspace.openServerFolder(first)
            try await eventually { workspace.serverReview === one && !one.loading }
            #expect(workspace.serverConnection(for: second) === two)
            #expect(one.canEdit && !two.canEdit && two.connected)
            #expect(await session.connections == 1)
            #expect(await other.disconnects == 0)
            workspace.disconnectServer(two)
            #expect(workspace.serverConnection(for: second) == nil && !two.connected)
            #expect(workspace.activeTab === one.tab && one.canEdit)
            #expect(await workspace.prepareToQuit().value)
            #expect(!one.connected)
        }
    }

    @Test func namedRemoteFolderReopensAtItsOwnRootAndCannotGoAboveIt() async throws {
        try await fixture { root, workspace, _, previous in
            previous.stop()
            let subfolder = root.appending(path: "Camera Originals")
            try FileManager.default.createDirectory(at: subfolder, withIntermediateDirectories: false)
            try FileManager.default.copyItem(at: root.appending(path: "A0.jpg"), to: subfolder.appending(path: "Nested.jpg"))
            let profile = try JSONDecoder().decode(SlugProfile.self, from: Data(#"{"host":"studio","user":"editor","hostKey":"test"}"#.utf8))
            let state = root.deletingLastPathComponent().appending(path: "OtherState")
            try FileManager.default.createDirectory(at: state, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let session = try InProcessServer(root: root, state: state, peer: profile.namespace)
            let rootID = try Directory.identifier(root)
            let folder = ServerFolder(profile: profile, root: rootID, path: ["Camera Originals"], name: "Field work")
            let top = ServerFolder(profile: profile, root: rootID, path: [])
            try workspace.serverFolders.add(top)
            try workspace.serverFolders.add(folder)
            let existing = try workspace.serverFolders.add(folder)
            #expect(existing.id == folder.id && workspace.serverFolders.items.count == 2)
            let reopened = testWorkspace(supportDirectory: workspace.pendingServerSave.deletingLastPathComponent())
            #expect(reopened.serverFolders.items == [top, folder])
            let review = ServerReview(workspace: workspace, session: session, location: top)
            workspace.serverReview = review
            review.attach()
            review.open([])
            try await eventually { !review.loading }
            workspace.serverFolders.setExpanded(true, for: top.sidebarRoot.child("Camera Originals"))
            workspace.openServerFolder(folder)
            try await eventually { !review.loading }
            #expect(review.connected && review.currentRow?.parent == nil)
            #expect(review.folders[[]] == ["Camera Originals"])
            #expect(workspace.serverConnection(for: top) === review)
            workspace.serverFolders.setExpanded(false, for: folder.sidebarRoot)
            #expect(workspace.serverFolders.isExpanded(top.sidebarRoot.child("Camera Originals")))
            #expect(workspace.serverName == "Field work" && review.tab.captures.map(\.filename) == ["Nested.jpg"])
            #expect(review.sharedPath(for: review.tab.lease.url) == ["Camera Originals"])
            let drawer = ContactSheetFolderDrawerView(workspace: workspace, tab: review.tab)
            review.tab.folderDrawer.show(in: review.tab, workspace: workspace)
            #expect(drawer.shelf.parent == nil)
            drawer.shelf.open(.remote([]))
            #expect(!review.loading && review.path == folder.path && review.tab.folderDrawer.isOpen)
            drawer.shelf.close()
            let day = review.tab.lease.url.appendingPathComponent("Day #2 %", isDirectory: true)
            let nested = review.sharedPath(for: day)
            #expect(nested == ["Camera Originals", "Day #2 %"])
            var copied = ""
            let copy = ServerFolder.copyPathAction(nested) { copied = $0 }
            #expect(workspace.reviewCommandAction(.copyFolderPath, surfaceMode: .grid).isEnabled)
            #expect(!workspace.reviewCommandAction(.openFolderInFinder, surfaceMode: .grid).isEnabled)
            review.open([])
            #expect(!review.loading && review.path == folder.path)
            #expect(!workspace.reviewCommandAction(.openParentFolder, surfaceMode: .grid).isEnabled)
            let sharedKey = try #require(review.tab.serverFolderKey)
            review.tab.reverse = true
            workspace.openServerFolder(top)
            try await eventually { !review.loading }
            #expect(await session.connections == 1)
            #expect(review.folders[folder.path] == [] && !workspace.serverFolders.isExpanded(folder.sidebarRoot))
            #expect(review.path.isEmpty && review.tab.captures.map(\.filename) == ["A0.jpg"])
            #expect(!review.tab.reverse && review.tab.serverFolderKey != sharedKey)
            review.open(folder.path)
            try await eventually { !review.loading }
            #expect(review.tab.reverse && review.tab.serverFolderKey == sharedKey)
            #expect(review.tab.lease.url.lastPathComponent == "Camera Originals")
            workspace.removeServerFolder(folder)
            #expect(workspace.serverFolders.items == [top] && FileManager.default.fileExists(atPath: subfolder.path))
            #expect(workspace.serverFolders.isExpanded(top.sidebarRoot.child("Camera Originals")))
            #expect(throws: RemoteError.self) { try ServerFolder.components("../Other") }
            #expect(try ServerFolder.components("/Trip/Day 1/") == ["Trip", "Day 1"])
            copy.perform()
            #expect(copied == "/Camera Originals/Day #2 %")
            #expect(try ServerFolder.components(copied) == nested)
            ServerFolder.copyPathAction([]) { copied = $0 }.perform()
            #expect(copied == "/" && ServerFolder.pathText([]) == copied)
            #expect(!folder.accepts(peer: "another", root: rootID))
            #expect(!folder.accepts(peer: profile.namespace, root: "replaced"))
        }
    }

    @Test func acceptingACreatorSuggestionAutosavesOnlyTheInspectedPhotoAndCanBeUndone() async throws {
        try await fixture(count: 2) { _, workspace, session, server in
            workspace.saved.creatorDefaults = CaptionTemplate(creator: "Photographer", credit: "Studio")
            let selected = try #require(server.tab.captures.first?.id)
            let inspected = try #require(server.tab.captures.last?.id)
            server.tab.selection = [selected]
            server.tab.inspect(inspected, in: .grid)
            try await eventually { server.readyForEditing([inspected]) }
            let credit = InspectorField.metadata(.credit)
            let suggestion = try #require(CreatorSuggestion(credit, server: server, photoID: inspected))
            #expect(!server.dirty)
            suggestion.apply(to: server, photoID: inspected, mode: .preview)
            try await eventually { !server.dirty && !server.busy && server.undo.count == 1 }
            let saved = try #require(server.rows[inspected]?.id)
            let other = try #require(server.rows[selected]?.id)
            let values = try await session.value(saved).values
            #expect(values.credit == "Studio" && values.creator == nil)
            #expect(try await session.value(other).values.credit == nil)
            #expect(await session.saveCount == 1)
            server.history(.undo)
            try await eventually { !server.busy && server.redo.count == 1 }
            let restored = try #require(server.rows[inspected]?.id)
            #expect(try await session.value(restored).values.credit == nil)
            #expect(server.tab.selection == [selected])
        }
    }
}
