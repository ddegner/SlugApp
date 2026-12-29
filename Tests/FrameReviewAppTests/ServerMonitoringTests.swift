import Foundation
import FrameReviewCore
import Testing
@testable import FrameReviewApp

extension ServerSessionTests {
    @Test func heartbeatRestoresTaggingInPlaceOnlyAfterWriterLeaves() async throws {
        try await withServerFolders(count: 2) { root, state in
            var owner: InProcessServer? = try InProcessServer(root: root, state: state)
            try #require(try await owner?.connect().writable == true)
            let workspace = testWorkspace()
            let session = try InProcessServer(root: root, state: state)
            let server = try await attach(workspace, session)
            defer { server.stop() }
            let tab = server.tab
            let key = try #require(tab.focus)
            tab.selection = [key]
            let generation = server.generation
            await server.checkFolder()
            #expect(!server.writable && !server.canEdit)
            #expect(try await owner?.connect().writable == true)
            owner = nil
            try FileManager.default.copyItem(at: root.appending(path: "A0.jpg"), to: root.appending(path: "B.jpg"))
            try await eventually { server.canEdit && tab.visible.count == 3 }
            #expect(tab === server.tab && server.generation == generation)
            #expect(tab.focus == key && tab.selection == [key])
            #expect(await session.connections == 1)
            #expect(await session.saveCount == 0)
            let photo = try #require(tab.focused)
            await workspace.registerReviewMark(.tag(true), for: [photo], in: tab, mode: .grid)?.value
            try await eventually { !server.busy }
            let row = try #require(server.rows[key])
            #expect(try await session.value(row.id).tagged == true)
            #expect(await session.saveCount == 1)
        }
    }

    @Test func heartbeatFindsAnArrivalWhileCaptioningWithoutChangingTheTarget() async throws {
        try await fixture(count: 3) { root, workspace, session, server in
            let tab = server.tab
            try await eventually { server.fields.count == 3 }
            let photo = try #require(tab.focused)
            let key = photo.id
            let original = try #require(server.rows[key])
            let reads = await session.reads
            let token = server.generation
            tab.selection = [key]
            tab.reference = tab.visible[2].id
            let pinned = tab.reference
            server.changeCaption("Frame in progress", keys: [key])
            let draft = server.draft
            try FileManager.default.copyItem(at: root.appending(path: "A0.jpg"), to: root.appending(path: "000.jpg"))
            // Let the actual heartbeat fire. No explicit Refresh or simulated tick.
            try await eventually { tab.visible.count == 4 }
            #expect(await session.watchCount > 0)
            #expect(server.generation == token && !server.loading && tab === server.tab)
            #expect(tab.visible.first?.filename == "000.jpg")
            #expect(tab.focus == key && tab.selection == [key] && tab.reference == pinned)
            #expect(tab.visibleArrivals == [tab.visible[0].id])
            #expect(server.draft === draft && server.caption == "Frame in progress")
            #expect(server.canApplyDraft && !server.draftBlocked)
            #expect(await session.reads == reads)
            #expect(await session.saveCount == 0)
            server.applyMetadata()
            try await eventually { !server.busy }
            #expect(try await session.value(original.id).values.caption == "Frame in progress")
            let arrival = try #require(server.rows[tab.visible[0].id])
            #expect(try await session.value(arrival.id).values.caption == nil)
            workspace.reviewCommandAction(.jumpToNewest, surfaceMode: .grid).perform()
            #expect(tab.focused?.filename == "000.jpg")
            #expect(tab.selection == [key] && tab.arrivals.isEmpty)
        }
    }

    @Test func watchKeepsWarmFieldsAndPrefetchAndOnlyRebuildsWhenPhotosChange() async throws {
        try await withServerFolders(count: 24) { root, state in
            // Hold the actual lock. Changing a local flag on the writer would
            // let its next watch correctly confirm it still owns the lock.
            let owner = try InProcessServer(root: root, state: state)
            try #require(try await owner.connect().writable)
            let workspace = testWorkspace()
            let session = try InProcessServer(root: root, state: state)
            let server = try await attach(workspace, session)
            defer { server.stop() }
            try #require(!server.writable)
            let tab = server.tab
            try await eventually { server.fields.count == 12 }
            let all = tab.visible
            let neighbors = [all[14].id, all[16].id]
            server.prepareNeighbors(neighbors)
            try await eventually { server.preparedFields.count == 2 }
            let reads = await session.reads
            let generation = tab.captureGeneration
            await server.checkFolder()
            #expect(tab.captureGeneration == generation)
            try FileManager.default.createDirectory(at: root.appending(path: "Day Two"), withIntermediateDirectories: false)
            await server.checkFolder()
            #expect(server.folders[[]] == ["Day Two"])
            #expect(tab.captureGeneration == generation)
            #expect(await session.remembered?.children == ["Day Two"])
            try FileManager.default.copyItem(at: root.appending(path: "A0.jpg"), to: root.appending(path: "Z.jpg"))
            await server.checkFolder()
            #expect(tab.visible.count == 25 && tab.visible.last?.filename == "Z.jpg")
            #expect(await session.remembered?.photos.count == 25)
            #expect(server.preparedFields.count == 2 && server.fields.count == 12)
            server.requestFields(neighbors)
            #expect(server.preparedFields.isEmpty && server.fields.count == 14)
            #expect(await session.reads == reads)
            #expect(!server.canEdit && workspace.activeTab === tab)
            #expect(try await owner.connect().writable)
        }
    }

    @Test func arrivalDuringNeighborReadKeepsTheBatchAndRetriesOnlyARevisedRow() async throws {
        try await fixture(count: 24) { root, _, session, server in
            try await eventually { server.fields.count == 12 }
            let photos = server.tab.visible
            let left = photos[14], right = photos[16]
            let unchanged = try #require(server.rows[left.id])
            let revised = try #require(server.rows[right.id])
            await session.delayReads(true)
            server.prepareNeighbors([left.id, right.id])
            let deadline = ContinuousClock.now + .seconds(3)
            while await session.startedFields.count < 14 && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            try #require(await session.startedFields.count == 14)
            try FileManager.default.copyItem(at: root.appending(path: "A0.jpg"), to: root.appending(path: "000.jpg"))
            let data = Data("""
                <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
                <rdf:Description rdf:about="" xmlns:xmp="http://ns.adobe.com/xap/1.0/" xmp:Rating="5"/>
                </rdf:RDF>
                """.utf8)
            try data.write(to: root.appending(path: right.filename + ".xmp"))
            await server.checkFolder()
            await session.delayReads(false)
            try await eventually { server.preparedFields.count == 2 }
            #expect(server.tab.visible.count == 25 && server.fields.count == 12)
            #expect(await session.startedFields.filter { $0 == unchanged.id }.count == 1)
            #expect(await session.startedFields.filter { $0 == revised.id }.count == 2)
            #expect(server.preparedFields[right.id]?.values.rating == 5)
            server.requestFields([left.id, right.id])
            #expect(server.fields[right.id]?.values.rating == 5 && server.preparedFields.isEmpty)
            #expect(await session.startedFields.count == 15)
        }
    }

    @Test func delayedCheckCannotPublishAfterLeavingTheFolder() async throws {
        try await fixture { root, _, session, server in
            let child = root.appending(path: "Day Two")
            try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false)
            let image = root.appending(path: "A0.jpg")
            try FileManager.default.copyItem(at: image, to: child.appending(path: "Next.jpg"))
            try FileManager.default.copyItem(at: image, to: root.appending(path: "Last.jpg"))
            let old = server.tab
            await session.pauseWatch(true)
            let check = Task { await server.checkFolder() }
            for _ in 0..<100 where await !session.returningWatch { try await Task.sleep(for: .milliseconds(5)) }
            #expect(await session.returningWatch)
            server.open(["Day Two"])
            await session.pauseWatch(false)
            await check.value
            try await eventually { !server.loading }
            #expect(server.connected && server.tab !== old && server.path == ["Day Two"])
            #expect(server.tab.visible.map(\.filename) == ["Next.jpg"])
            #expect(server.tab.arrivals.isEmpty && old.visible.count == 1)
            #expect(await session.remembered == nil)
            await server.checkFolder()
            #expect(server.connected && server.rows.count == 1)
        }
    }

    @Test func checkDuringSaveWaitsForReceiptAndKeepsFilteredSelection() async throws {
        try await fixture(count: 3) { root, workspace, session, server in
            let tab = server.tab
            try await eventually { server.fields.count == 3 }
            let photo = tab.visible[1]
            await session.holdSaves(true)
            let write = try #require(workspace.registerReviewMark(.tag(true), for: [photo], in: tab, mode: .grid))
            for _ in 0..<100 where await session.saveCount == 0 { try await Task.sleep(for: .milliseconds(5)) }
            #expect(await session.saveCount == 1)
            try FileManager.default.copyItem(at: root.appending(path: "A0.jpg"), to: root.appending(path: "New.jpg"))
            await server.checkFolder()
            #expect(await session.pings == 1)
            #expect(await session.watchCount == 0)
            #expect(tab.visible.count == 3)
            await session.holdSaves(false)
            await write.value
            try #require(server.fields[photo.id]?.tagged == true && server.undo.count == 1)
            tab.scope = .picks
            workspace.updateVisible(in: tab)
            tab.inspect(photo.id, in: .grid)
            tab.selection = [photo.id]
            let reads = await session.reads
            await server.checkFolder()
            try await eventually { server.fields.count == 4 }
            #expect(tab.visible.map(\.id) == [photo.id] && tab.focus == photo.id && tab.selection == [photo.id])
            #expect(tab.arrivals.count == 1 && tab.visibleArrivals.isEmpty)
            #expect(server.undo.count == 1 && server.fields[photo.id]?.tagged == true)
            let newID = try #require(tab.arrivals.first.flatMap { server.rows[$0]?.id })
            #expect(await session.reads == reads + [newID])
        }
    }

    @Test func captionSortLoadsOnlyTheArrivalAndKeepsTheCurrentPhoto() async throws {
        try await fixture(count: 3) { root, workspace, session, server in
            let tab = server.tab
            try await eventually { server.fields.count == 3 }
            let key = try #require(tab.focus)
            let photo = root.appending(path: "A0.jpg")
            var presets = workspace.saved.reviewSortPresets
            presets[0].primary = "{caption}"
            try workspace.saveCustomSorts(presets)
            workspace.customSortAction(presets[0], in: tab).perform()
            try await eventually { tab.sort == .custom && !tab.customSortPending }
            let reads = await session.reads
            tab.selection = [key]
            try FileManager.default.copyItem(at: photo, to: root.appending(path: "Z.jpg"))
            let sidecar = Data("""
                <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
                <rdf:Description rdf:about="" xmlns:dc="http://purl.org/dc/elements/1.1/">
                <dc:description><rdf:Alt><rdf:li xml:lang="x-default">Arrival</rdf:li></rdf:Alt></dc:description>
                </rdf:Description></rdf:RDF>
                """.utf8)
            try sidecar.write(to: root.appending(path: "Z.jpg.xmp"))
            await server.checkFolder()
            try await eventually { !tab.customSortPending && server.fields.count == 4 }
            let arrival = try #require(tab.arrivals.first)
            #expect(server.fields[arrival]?.values.caption == "Arrival")
            #expect(tab.focus == key && tab.selection == [key])
            #expect(tab.customSortResult?.orderedIDs.last == arrival)
            #expect(tab.sort == .custom && tab.visible.count == 4)
            let newID = try #require(server.rows[arrival]?.id)
            #expect(await session.reads == reads + [newID])
        }
    }

    @Test func changedCompanionBlocksTheWaitingSaveAndRetainsTheDraftForCopying() async throws {
        try await fixture { root, _, session, server in
            let key = try #require(server.tab.focus)
            try await eventually { server.readyForEditing([key]) }
            server.changeCaption("Preserve this text")
            let companion = root.appending(path: "A0.jpg.xmp")
            let xmp = Data("""
                <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
                <rdf:Description rdf:about="" xmlns:photoshop="http://ns.adobe.com/photoshop/1.0/" photoshop:Headline="Incoming"/>
                </rdf:RDF>
                """.utf8)
            try xmp.write(to: companion)
            await session.pauseWatch(true)
            let check = Task { await server.checkFolder() }
            for _ in 0..<100 where await !session.returningWatch { try await Task.sleep(for: .milliseconds(5)) }
            #expect(await session.returningWatch)
            server.applyMetadata()
            #expect(server.queued == 1)
            await session.pauseWatch(false)
            await check.value
            try await eventually { !server.busy }
            #expect(await session.saveCount == 0)
            #expect(server.dirty && server.draftBlocked && !server.canApplyDraft)
            #expect(server.draftText.contains("Preserve this text"))
            #expect(try Data(contentsOf: companion) == xmp)
            server.discardDraft(refresh: false)
            try await eventually { server.fields[key]?.values.headline == "Incoming" }
            #expect(server.connected && server.readyForEditing([key]))
        }
    }

    @Test func watchDropsOnlyReplacedPhotosAndRefreshesLoadedCompanions() async throws {
        try await fixture(count: 4) { root, workspace, session, server in
            let tab = server.tab
            try await eventually { server.fields.count == 4 }
            let ids = tab.visible.map(\.id)
            tab.selection = [ids[0], ids[1]]
            tab.reference = ids[1]
            tab.inspect(ids[2], in: .grid)
            let active = try #require(server.rows[ids[2]])
            let loaded = await session.reads
            let sidecar = root.appending(path: "A2.jpg.xmp")
            let data = Data("""
                <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
                <rdf:Description rdf:about="" xmlns:xmp="http://ns.adobe.com/xap/1.0/" xmp:Rating="4"/>
                </rdf:RDF>
                """.utf8)
            try data.write(to: sidecar)
            try Data(contentsOf: root.appending(path: "A0.jpg")).write(to: root.appending(path: "A1.jpg"), options: .atomic)
            try FileManager.default.removeItem(at: root.appending(path: "A3.jpg"))
            await server.checkFolder()
            try await eventually { server.fields[ids[2]]?.values.rating == 4 }
            #expect(tab.focus == ids[2] && tab.selection == [ids[0]] && tab.reference == nil)
            #expect(tab.visible.map(\.filename) == ["A0.jpg", "A1.jpg", "A2.jpg"])
            #expect(tab.visible[1].id != ids[1])
            #expect(tab.arrivals.isEmpty)
            #expect(server.fields[ids[1]] == nil && server.fields[ids[3]] == nil)
            #expect(await session.reads == loaded + [active.id])
            #expect(workspace.ratings[ids[2]] == 4)

            let stream = try FileHandle(forWritingTo: sidecar)
            try stream.write(contentsOf: Data(String(decoding: data, as: UTF8.self)
                .replacingOccurrences(of: "Rating=\"4\"", with: "Rating=\"2\"").utf8))
            try stream.close()
            await server.checkFolder()
            try await eventually { workspace.ratings[ids[2]] == 2 }
            #expect(tab.focus == ids[2] && tab.selection == [ids[0]])
        }
    }
}
