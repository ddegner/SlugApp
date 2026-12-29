import Foundation
import Testing
import FrameReviewMetadata
@testable import FrameReviewCore
@testable import FrameReviewApp

extension ServerSessionTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_SONY_ARW"] != nil))
    func bothReadersAgreeAfterEverySavePolicyAndReadPriority() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_SONY_ARW"])
        try await withServerFolders(count: 1) { root, state in
            let raw = root.appending(path: "A0.ARW")
            try FileManager.default.copyItem(at: URL(fileURLWithPath: path), to: raw)
            let session = try InProcessServer(root: root, state: state)
            _ = try await session.connect()
            let store = XMPStore()
            func capture() async throws -> PhotoCapture {
                for try await scan in PhotoLibrary.scan(root) where scan.isComplete {
                    return try #require(scan.captures.first)
                }
                throw RemoteError("No scanned photograph")
            }

            for policy in MetadataWritePolicy.allCases {
                let source = try await capture()
                let listing = try await session.list([])
                let id = try #require(listing.photos.first?.id)
                let patch = XMPPatch(rating: .set(4), label: .set("Red"), caption: .set("Caption café"))
                let localPlan = try await store.planCaptureWrite(patch, to: source, policy: policy)
                let command = RemoteCommand.save(job: UUID(), ids: [id], policy: policy, patch: patch,
                                                 order: MetadataReadOrder.default.wire)
                guard case .result(let saved) = try await session.command(command) else {
                    Issue.record("Missing save result")
                    return
                }
                #expect(saved.failures.isEmpty)
                #expect(Set(saved.saved) == Set(localPlan.destinationURLs.map(\.lastPathComponent)))
                let updated = try #require(saved.photos[id])
                let current = try await capture()
                for order in MetadataReadOrder.allCases {
                    let local = try await store.readReviewMetadata(for: current, readOrder: order)
                    let localMarks = try await store.readReviewMarks(for: [current], readOrder: order)
                    guard case .fields(let reply) = try await session.command(.fields(ids: [updated.id], order: order.wire))
                    else { Issue.record("Missing fields"); return }
                    let remote = try #require(reply[updated.id])
                    #expect(local.values.caption == remote.values.caption)
                    #expect(local.values.rating == remote.values.rating)
                    #expect(local.values.label == remote.values.label)
                    #expect(localMarks.first??.label == remote.portableLabel)
                }
                guard case .result(let undo) = try await session.command(.undo(job: UUID(), previous: saved.job))
                else { Issue.record("Missing Undo result"); return }
                #expect(undo.complete && undo.failures.isEmpty)
            }
        }
    }

    @Test func historyRefusesAnArrivingPhotoAtTheSamePath() async throws {
        for redo in [false, true] {
            try await fixture { root, workspace, _, server in
                let key = try #require(server.tab.focused?.id)
                try await eventually { server.fields[key] != nil }
                let image = root.appending(path: "A0.jpg")
                let xmp = image.appendingPathExtension("xmp")
                server.changeCaption("First photo only", keys: [key])
                server.applyMetadata()
                try await eventually { !server.busy && server.undo.count == 1 }
                if redo {
                    server.history(.undo)
                    try await eventually { !server.busy && server.redo.count == 1 }
                }
                let before = try? Data(contentsOf: xmp)
                let bytes = try Data(contentsOf: image)
                try bytes.write(to: image, options: .atomic)
                await server.checkFolder()
                try await eventually { server.rows[key] == nil && server.tab.visible.count == 1 }
                let next = try #require(server.tab.visible.first?.id)
                try await eventually { server.fields[next] != nil && !server.busy }
                server.history(redo ? .redo : .undo)
                try await eventually { !server.busy }
                #expect(try Data(contentsOf: image) == bytes)
                let after = try? Data(contentsOf: xmp)
                #expect(before == after)
                #expect(server.undo.isEmpty && server.redo.isEmpty)
                #expect(server.connected && server.pending == nil)
                #expect(server.message != nil)
            }
        }
    }
}
