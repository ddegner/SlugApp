import Foundation
import Testing
@testable import FrameReviewCore
@testable import FrameReviewApp

extension ServerSessionTests {
    @Test func continuationsRequireForwardProgressForTheAcceptedCommand() {
        let job = UUID()
        var cursor = RemoteMetadataProgress(job: job)
        #expect(!cursor.advances(job: job, after: nil, total: 3))
        cursor.checked = 2
        #expect(cursor.advances(job: job, after: nil, total: 3))
        #expect(!cursor.advances(job: UUID(), after: nil, total: 3))
        #expect(!cursor.advances(job: job, after: cursor, total: 3))
        let first = cursor
        cursor.verified = 1
        #expect(cursor.advances(job: job, after: first, total: 3))
        cursor.checked = 1
        #expect(!cursor.advances(job: job, after: first, total: 3))
        cursor.checked = 4
        #expect(!cursor.advances(job: job, after: first, total: 3))
        cursor.checked = 3
        cursor.verified = 3
        #expect(!cursor.advances(job: job, after: first, total: 3))
    }

    @Test func onlyVerifiedTargetsAdvanceEvenWhenTheReceiptHasOtherFailures() throws {
        let job = UUID()
        var result = RemoteResult(job: job)
        result.complete = true
        #expect(result.acceptsMetadata(for: "photo"))
        result.failures = ["A different photo changed."]
        #expect(!result.acceptsMetadata(for: "photo"))
        let reply = RemoteReply.result(result)
        #expect(throws: RemoteError.self) { try reply.result(for: UUID()) }
        #expect(try reply.result(for: job).job == job)
        for state in [RemoteTarget.State.saved, .unchanged, .partial, .failed, .unattempted, .uncertain] {
            var target = RemoteTarget("Photo.jpg")
            target.state = state
            result.targets = ["photo": target]
            #expect(result.acceptsMetadata(for: "photo") == (state == .saved || state == .unchanged))
            #expect(!result.acceptsMetadata(for: "unlisted"))
        }
        result.failures.removeAll()
        #expect(!result.acceptsMetadata(for: "unlisted"))
    }

    @Test func serverBatchesCoverEveryIndexOnceAndKeepTheLastPartialRequest() {
        for size in [SlugWire.factsBatch, SlugWire.fieldBatch, SlugWire.historyBatch] {
            for count in [0, 1, size, size + 1, 2 * size + 3] {
                let inputs = Array(0..<count)
                let batches = Array(SlugWire.batches(inputs, size: size))
                #expect(batches.allSatisfy { !$0.isEmpty && $0.count <= size })
                #expect(batches.flatMap { $0.indices } == inputs)
                #expect(batches.flatMap { $0 } == inputs)
            }
        }
    }

    @Test func heldCorrectionsAndCaptionsKeepTheirOrderAndIndividualUndo() async throws {
        try await fixture(count: 3) { _, workspace, session, server in
            let tab = server.tab
            let photos = tab.visible
            let first = photos[0], second = photos[1]
            try await eventually { server.fields.count == 3 }
            await session.holdSaves(true)
            defer { Task { await session.holdSaves(false) } }
            for value in [1, 5, 2] {
                try #require(workspace.registerReviewMark(.rating(value), for: [first], in: tab, mode: .grid) != nil)
                #expect(workspace.marksStore.entry(for: first.id).displayedRating == value)
            }
            try await eventually { server.pending != nil }
            for text in ["First", "Final", "First"] {
                server.changeCaption(text, keys: [first.id])
                server.applyMetadata()
                #expect(server.value(for: .metadata(.caption), keys: [first.id]) == .shared(.text(text)))
            }
            tab.inspect(second.id, in: .grid)
            tab.selection = [second.id]
            server.changeCaption("Still typing", keys: [second.id])
            #expect(server.queued == 6 && server.commands.dropFirst().allSatisfy { $0.status.isQueued })
            #expect(await session.saveCount == 1)
            await session.holdSaves(false)
            try await eventually { !server.busy }
            #expect(server.caption == "Still typing" && tab.focus == second.id && tab.selection == [second.id])
            #expect(server.undo.count == 6)
            #expect(await session.saveCount == 6)
            server.discardDraft()
            let id = try #require(server.rows[first.id]?.id)
            for caption in ["Final", "First", nil] {
                server.history(.undo)
                try await eventually { !server.busy }
                #expect(try await session.value(id).values.caption == caption)
            }
            for rating in [5, 1] {
                server.history(.undo)
                try await eventually { !server.busy }
                #expect(try await session.value(id).values.rating == rating)
            }
            for _ in 0..<5 {
                server.history(.redo)
                try await eventually { !server.busy }
            }
            let final = try await session.value(id).values
            #expect(final.rating == 2 && final.caption == "First")
            #expect(tab.focus == second.id && tab.selection == [second.id])
        }
    }

    @Test func heldCaptionRenameAndExportReadExactlyTheirTurn() async throws {
        try await fixture(count: 2) { root, workspace, session, server in
            let tab = server.tab
            let photo = tab.visible[0]
            try await eventually { server.readyForEditing([photo.id]) }
            await session.holdSaves(true)
            defer { Task { await session.holdSaves(false) } }
            server.changeCaption("Approved", keys: [photo.id])
            server.applyMetadata()
            try await eventually { server.pending != nil }
            _ = try #require(workspace.renamePhotoInline(photo, name: "Ready.jpg", in: tab))
            #expect(workspace.displayFilename(for: photo) == "Ready.jpg")
            let inputs = PhotoFileSelection([photo], lease: tab.lease)
            let source = ServerExportSource(server: server, inputs: inputs)
            source.reserve(inputs)
            defer { source.release() }
            server.changeCaption("Next edition", keys: [photo.id])
            server.applyMetadata()
            #expect(server.queued == 3 && server.reads.count == 1)
            #expect(server.caption == "Next edition")
            await session.holdSaves(false)
            let staged = try await source.prepare(inputs, use: .delivery(Set(ExportFileType.allCases), embed: false)) { _ in }
            defer { staged.stage.remove() }
            try await eventually { !server.busy }
            let stagedPhoto = try #require(staged.captures.first)
            #expect(stagedPhoto.filename == "Ready.jpg")
            let xmp = try #require(stagedPhoto.reviewSidecar)
            #expect(try await XMPStore().read(xmp).metadata.caption == "Approved")
            #expect(try await XMPStore().read(root.appending(path: "Ready.jpg.xmp")).metadata.caption == "Next edition")
            #expect(server.undo.count == 3 && server.unfinishedEdits.isEmpty)
            #expect(!FileManager.default.fileExists(atPath: root.appending(path: photo.filename).path))
        }
    }

    @Test(arguments: [false, true])
    func applyingWhileClosingAServerFolderLeavesImmediatelyAndFinishesOnce(disconnect: Bool) async throws {
        try await fixture(count: 2) { root, workspace, session, server in
            let keys = server.tab.visible.map(\.id)
            server.tab.selection = Set(keys)
            try await eventually { server.readyForEditing(keys) }
            await session.holdSaves(true)
            defer { server.stop(); Task { await session.holdSaves(false) } }
            server.changeCaption("Both originals", keys: keys)
            if disconnect { workspace.disconnectServer() }
            else { workspace.reviewCommandAction(.closeFolder, surfaceMode: .grid).perform() }
            let prompt = try #require(workspace.selectionMetadataState.departure)
            workspace.resolveSelectionMetadataDeparture(prompt, decision: .save)
            #expect(workspace.serverReview == nil && !workspace.hasReviewModal)
            #expect(server.busy && server.connected)
            try await eventually { server.pending != nil }
            await session.holdSaves(false)
            try await eventually { !server.busy && server.connected != disconnect }
            #expect(await session.saveCount == 1)
            let sidecars = server.tab.visible.map { root.appending(path: $0.filename + ".xmp") }
            try #require(sidecars.count == 2)
            for sidecar in sidecars {
                #expect(try await XMPStore().read(sidecar).metadata.caption == "Both originals")
            }
            let undo = workspace.workspaceHistoryAction(.undo)
            #expect(undo.isEnabled == !disconnect)
            if !disconnect {
                undo.perform()
                try await eventually { !server.busy }
                #expect(sidecars.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
                #expect(workspace.serverReview == nil)
            }
        }
    }

    @Test(arguments: [false, true])
    func heldFolderChangeKeepsCommandsAndLostReceiptsInTheirOriginalFolder(loseReply: Bool) async throws {
        try await fixture(count: 2) { root, workspace, session, server in
            let child = root.appending(path: "Child")
            try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false)
            let photo = server.tab.visible[0]
            try FileManager.default.copyItem(at: root.appending(path: photo.filename), to: child.appending(path: photo.filename))
            try await eventually { server.readyForEditing([photo.id]) }
            await session.holdSaves(true)
            defer { Task { await session.holdSaves(false) } }
            if loseReply { await session.dropNextReply() }
            server.changeCaption("Root", keys: [photo.id])
            server.applyMetadata()
            try await eventually { server.pending != nil }
            let job = try #require(server.pending)
            server.open(["Child"])
            try await eventually { workspace.serverReview?.path == ["Child"] && workspace.serverReview?.fields.count == 1 }
            let next = try #require(workspace.serverReview)
            let other = try #require(next.tab.focused)
            #expect(next !== server && next.canEdit && next.canNavigate)
            #expect(workspace.finishingServers.first === server)
            next.changeCaption("Child", keys: [other.id])
            next.applyMetadata()
            #expect(next.commands.first?.status.isQueued == true)
            #expect(!workspace.leaveSlugServer())
            let sidecar = photo.filename + ".xmp"
            #expect(!FileManager.default.fileExists(atPath: child.appending(path: sidecar).path))
            await session.holdSaves(false)
            try await eventually { workspace.finishingServers.isEmpty && !next.busy }
            #expect(next.path == ["Child"] && next.tab.focus == other.id)
            #expect(try await XMPStore().read(root.appending(path: sidecar)).metadata.caption == "Root")
            if loseReply {
                #expect(!next.connected && next.unfinishedEdits.first?.text.contains("Child") == true)
                #expect(!FileManager.default.fileExists(atPath: child.appending(path: sidecar).path))
                #expect(try PendingServerSave.read(at: workspace.pendingServerSave)?.job == job)
                next.open(["Child"])
                try await eventually { next.connected && !next.loading }
                #expect(next.pending == nil && next.undo.count == 1)
                #expect(next.path == ["Child"] && next.tab.focus == other.id)
                #expect(await session.receiptRequests == [job])
                #expect(await session.saveCount == 1)
            } else {
                #expect(try await XMPStore().read(child.appending(path: sidecar)).metadata.caption == "Child")
                #expect(next.undo.count == 2)
                next.history(.undo)
                try await eventually { !next.busy }
                #expect(!FileManager.default.fileExists(atPath: child.appending(path: sidecar).path))
                #expect(try await XMPStore().read(root.appending(path: sidecar)).metadata.caption == "Root")
            }
        }
    }

    @Test func stoppingOneQueuedCommandLeavesItsNeighborsAlone() async throws {
        try await fixture(count: 3) { _, workspace, session, server in
            let photos = server.tab.visible
            await session.holdSaves(true)
            defer { Task { await session.holdSaves(false) } }
            for (index, photo) in photos.enumerated() {
                _ = try #require(workspace.registerReviewMark(.rating(index + 1), for: [photo], in: server.tab, mode: .grid))
            }
            try await eventually { server.pending != nil }
            let queued = server.commands[1].status
            workspace.stopJob(queued)
            #expect(server.commands[1].stopping && !server.commands[2].stopping)
            await session.holdSaves(false)
            try await eventually { !server.busy }
            for (photo, expected) in zip(photos, [1, nil, 3]) {
                let row = try #require(server.rows[photo.id])
                #expect(try await session.value(row.id).values.rating == expected)
            }
            #expect(await session.saveCount == 2)
            #expect(server.undo.count == 2)
        }
    }

    @Test(arguments: [false, true])
    func undoIssuedDuringSaveCannotUndoAnOlderCommand(stop: Bool) async throws {
        try await fixture(count: 2) { _, workspace, session, server in
            let tab = server.tab
            let first = tab.visible[0], second = tab.visible[1]
            await workspace.registerReviewMark(.rating(2), for: [first], in: tab, mode: .grid)?.value
            await session.holdSaves(true)
            defer { Task { await session.holdSaves(false) } }
            _ = try #require(workspace.registerReviewMark(.rating(5), for: [second], in: tab, mode: .grid))
            try await eventually { server.pending != nil }
            if stop {
                _ = try #require(workspace.registerReviewMark(.rating(1), for: [second], in: tab, mode: .grid))
                workspace.stopJob(try #require(server.commands.last?.status))
            }
            let undo = workspace.reviewCommandAction(.undoReview, surfaceMode: .grid)
            try #require(undo.isEnabled)
            undo.perform()
            #expect(server.commands.last?.action == .undo)
            #expect(!workspace.reviewCommandAction(.undoReview, surfaceMode: .grid).isEnabled)
            await session.holdSaves(false)
            try await eventually { !server.busy }
            let one = try #require(server.rows[first.id]?.id), two = try #require(server.rows[second.id]?.id)
            #expect(try await session.value(one).values.rating == 2)
            #expect(try await session.value(two).values.rating == (stop ? 5 : nil))
            #expect(server.redo.count == (stop ? 0 : 1))
            if !stop {
                server.history(.redo)
                try await eventually { !server.busy }
                #expect(try await session.value(two).values.rating == 5)
            }
        }
    }

    @Test func heldCopyPreservesTwoDestinationsAndEarlierSidecars() async throws {
        try await fixture(count: 2) { root, workspace, session, server in
            let photo = server.tab.visible[0]
            server.tab.selection = [photo.id]
            try await eventually { server.readyForEditing([photo.id]) }
            await session.holdSaves(true)
            defer { Task { await session.holdSaves(false) } }
            server.changeCaption("Copy with this caption", keys: [photo.id])
            server.applyMetadata()
            try await eventually { server.pending != nil }
            for name in ["Press", "Client"] {
                server.copyAction(in: .grid).perform()
                let draft = try #require(workspace.serverCopyDraft)
                await draft.browse([])
                draft.sidecars = true
                draft.options.subfolderPattern = name
                try #require(draft.submit() != nil)
            }
            server.tab.selection = [server.tab.visible[1].id]
            await session.holdSaves(false)
            try await eventually { !server.busy }
            for name in ["Press", "Client"] {
                let sidecar = root.appending(path: name).appending(path: photo.filename + ".xmp")
                #expect(try await XMPStore().read(sidecar).metadata.caption == "Copy with this caption")
            }
            #expect(server.undo.count == 3)
        }
    }

    @Test func heldSidecarCanBeEmbeddedAndQuitWaitsForBothCommands() async throws {
        try await fixture { root, workspace, session, server in
            let photo = try #require(server.tab.focused)
            let image = root.appending(path: photo.filename)
            let original = try Data(contentsOf: image)
            try await eventually { server.readyForEditing([photo.id]) }
            await session.holdSaves(true)
            defer { Task { await session.holdSaves(false) } }
            server.changeCaption("Preserve both", keys: [photo.id])
            server.applyMetadata()
            try await eventually { server.pending != nil }
            let embed = workspace.reviewCommandAction(.embedJPEG, surfaceMode: .grid)
            try #require(embed.isEnabled)
            embed.perform()
            #expect(server.queued == 2)
            var finished = false
            let quitting = Task {
                let ready = await server.readyToQuit()
                finished = true
                return ready
            }
            await Task.yield()
            #expect(!finished)
            await session.holdSaves(false)
            #expect(await quitting.value)
            #expect(server.undo.count == 2)
            #expect(try await XMPStore().readEmbedded(image).caption == "Preserve both")
            server.history(.undo)
            try await eventually { !server.busy }
            #expect(try Data(contentsOf: image) == original)
            #expect(try await XMPStore().read(image.appendingPathExtension("xmp")).metadata.caption == "Preserve both")
        }
    }

    @Test func failedNavigationDuringSaveKeepsTheCurrentVisitAndHistory() async throws {
        try await fixture { _, workspace, session, server in
            let photo = try #require(server.tab.focused)
            await session.holdSaves(true)
            defer { Task { await session.holdSaves(false) } }
            let save = try #require(workspace.registerReviewMark(.rating(3), for: [photo], in: server.tab, mode: .grid))
            try await eventually { server.pending != nil }
            server.open(["Missing"])
            try await eventually { !server.loading }
            #expect(workspace.serverReview === server && server.connected && server.tab.focus == photo.id)
            #expect(server.navigation.back.isEmpty && server.navigation.forward.isEmpty)
            await session.holdSaves(false)
            await save.value
            #expect(server.undo.count == 1 && server.pending == nil)
        }
    }

    @Test func heldMarksAllowAutoAdvanceCameraReadsAndBothCaptionDirections() async throws {
        try await fixture(count: 18) { _, workspace, session, server in
            let tab = server.tab
            let photos = tab.visible
            try await eventually { server.fields.count == 12 }
            tab.mode = .preview
            workspace.preferences.autoAdvance = true
            tab.selection = [photos[0].id, photos[5].id]
            let selection = tab.selection
            await session.renderPreviews(using: workspace.media)
            await session.holdSaves(true)
            defer { Task { await session.holdSaves(false) } }
            _ = try #require(workspace.rate(4, surfaceMode: .preview))
            try await eventually { server.pending != nil }
            #expect(tab.focus == photos[1].id)
            _ = try #require(workspace.setLabel(.red, surfaceMode: .preview))
            #expect(tab.focus == photos[1].id)
            tab.inspect(photos[2].id, in: .preview)
            _ = try #require(workspace.registerReviewMark(.tag(true), for: [photos[2]], in: tab, mode: .preview))
            #expect(tab.focus == photos[3].id)
            let next = photos[16]
            tab.inspect(next.id, in: .preview)
            server.requestViewportFields([next.id, photos[17].id])
            let camera = MetadataReadCache.CameraRequest(source: next.primary, includeImageFacts: true,
                                                        leaseID: ObjectIdentifier(tab.lease))
            #expect(await server.cameraInfo(for: camera)[.dimensions] == "32 × 24")
            #expect(await server.image(next.id, size: 384) != nil)
            #expect(await server.image(next.id, size: 1280) != nil)
            try await eventually { server.readyForEditing([next.id]) && server.readyForEditing([photos[17].id]) }
            server.changeCaption("Sixteen", keys: [next.id])
            workspace.saveMetadata(next, advance: true, surfaceMode: .preview)
            try #require(tab.focus == photos[17].id)
            server.changeCaption("Seventeen", keys: [photos[17].id])
            workspace.saveMetadata(photos[17], advance: true, surfaceMode: .preview, direction: -1)
            #expect(tab.focus == next.id && tab.selection == selection && server.queued == 5)
            #expect(await session.saveCount == 1)
            await session.holdSaves(false)
            try await eventually { !server.busy }
            #expect(tab.focus == next.id && tab.selection == selection && server.undo.count == 5)
            for index in [0, 1, 2, 16, 17] {
                let row = try #require(server.rows[photos[index].id])
                let fields = try await session.value(row.id)
                switch index {
                case 0: #expect(fields.values.rating == 4)
                case 1: #expect(fields.values.label == LocalLabel.red.portableValue)
                case 2: #expect(fields.tagged == true)
                case 16: #expect(fields.values.caption == "Sixteen")
                default: #expect(fields.values.caption == "Seventeen")
                }
            }
        }
    }

    @Test func returningBeforeTheOldSaveReplyKeepsTheNewReviewsMarksAndText() async throws {
        try await fixture { root, workspace, session, server in
            try FileManager.default.createDirectory(at: root.appending(path: "Child"), withIntermediateDirectories: false)
            let first = try #require(server.tab.focused)
            server.tab.selection = [first.id]
            server.tab.scope = .selected
            workspace.updateVisible(in: server.tab)
            await session.holdSaves(true)
            defer { Task { await session.holdSaves(false) } }
            _ = try #require(workspace.registerReviewMark(.rating(5), for: [first], in: server.tab, mode: .grid))
            try await eventually { server.pending != nil }
            server.open(["Child"])
            try await eventually { workspace.serverReview?.path == ["Child"] }
            let back = try #require(workspace.serverReview)
            back.open([], history: .back)
            try await eventually { back.path.isEmpty && !back.loading && back.fields.count == 1 }
            let current = try #require(back.tab.focused)
            try #require(back.fields[current.id]?.values.rating == 5)
            #expect(back.tab.selection == [current.id])
            back.changeCaption("New visit", keys: [current.id])
            await session.holdSaves(false)
            try await eventually { workspace.finishingServers.isEmpty && !back.busy }
            #expect(workspace.marksStore.entry(for: current.id).displayedRating == 5)
            #expect(back.caption == "New visit" && back.tab.selection == [current.id])
            back.applyMetadata()
            try await eventually { !back.busy }
            let saved = try await XMPStore().read(root.appending(path: "A0.jpg.xmp")).metadata
            #expect(saved.caption == "New visit" && saved.rating == 5)
        }
    }

    /// Controller latency with the same 500 ms delay for each independently
    /// measured action. This opt-in probe does not measure screen presentation.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["SLUG_MEASURE_SERVER"] == "1"))
    func heldSaveMeasurements() async throws {
        for action in ["view", "command", "caption", "open", "stop"] {
            try await fixture(count: 41) { root, workspace, session, server in
                let tab = server.tab
                let first = tab.captures[0], next = try #require(tab.captures.last)
                let other = root.appendingPathComponent("Next")
                try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false)
                try FileManager.default.copyItem(at: root.appendingPathComponent("A0.jpg"), to: other.appendingPathComponent("A0.jpg"))
                await session.renderPreviews(using: workspace.media)
                try await eventually { server.fields[first.id] != nil }
                await session.holdSaves(true)
                defer { Task { await session.holdSaves(false) } }
                let mark = workspace.registerReviewMark(.rating(4), for: Array(tab.captures.dropLast()), in: tab, mode: .grid)
                let saving = try #require(mark)
                try await eventually { server.pending != nil }
                let release = Task {
                    try? await Task.sleep(for: .milliseconds(500))
                    await session.holdSaves(false)
                }
                let start = ContinuousClock.now
                switch action {
                case "view":
                    tab.inspect(next.id, in: .grid)
                    let image = await server.image(next.id, size: 1280)
                    try #require(image != nil)
                case "command":
                    try await eventually { tab.byID[first.id].map { server.fileProblem([$0], for: .duplicate) == nil } == true }
                    try #require(server.enqueue(.files(.duplicate), keys: [first.id]) != nil)
                case "caption":
                    tab.inspect(next.id, in: .grid)
                    server.requestViewportFields([next.id])
                    try await eventually { server.readyForEditing([next.id]) }
                    server.editFromDetails(.metadata(.caption), value: .text("B"), keys: [next.id], mode: .grid)
                    try #require(server.caption == "B")
                case "open":
                    try await eventually { server.canNavigate }
                    server.open(["Next"])
                    try await eventually { workspace.serverReview?.path == ["Next"] && workspace.serverReview?.loading == false }
                default:
                    workspace.stopJob(try #require(server.saveStatus))
                    print("BENCH stop feedback", start.duration(to: .now))
                    await saving.value
                }
                print("BENCH", action, start.duration(to: .now))
                await release.value
                await saving.value
                try await eventually { !server.busy }
                server.discardDraft()
            }
        }
    }
}
