import CoreGraphics
import Foundation
import ImageIO
import os
import Testing
import UniformTypeIdentifiers
@testable import FrameReviewCore
@testable import FrameReviewMetadata

struct MetadataWorkerTests {
    private final class PauseGate: @unchecked Sendable {
        private let lock = OSAllocatedUnfairLock(initialState: State())
        private let failingCalls: Set<Int>
        private let pausedCalls: Set<Int>

        private struct State {
            var calls = 0
            var paused = Set<Int>()
            var waiters: [Int: [CheckedContinuation<Void, Never>]] = [:]
            var enteredWaiters: [Int: [CheckedContinuation<Void, Never>]] = [:]
        }

        init(pauses: Set<Int> = [], failingCalls: Set<Int> = []) {
            pausedCalls = pauses
            self.failingCalls = failingCalls
        }

        func hook() throws {
            let call = lock.withLock { state -> Int in
                state.calls += 1
                return state.calls
            }
            if pausedCalls.contains(call) {
                let sem = DispatchSemaphore(value: 0)
                let entered: [CheckedContinuation<Void, Never>] = lock.withLock { state in
                    state.paused.insert(call)
                    return state.enteredWaiters.removeValue(forKey: call) ?? []
                }
                for w in entered { w.resume() }
                // Wait synchronously on the XMPStore background thread using an async-signaled semaphore.
                _ = waitOnSignal(call: call, semaphore: sem)
            }
            if failingCalls.contains(call) {
                throw CocoaError(.fileWriteUnknown)
            }
        }

        private let semLock = OSAllocatedUnfairLock(initialState: [Int: DispatchSemaphore]())
        private let released = OSAllocatedUnfairLock(initialState: Set<Int>())

        private func waitOnSignal(call: Int, semaphore: DispatchSemaphore) -> DispatchTimeoutResult {
            let alreadyReleased = released.withLock { $0.contains(call) }
            if alreadyReleased { return .success }
            semLock.withLock { $0[call] = semaphore }
            if released.withLock({ $0.contains(call) }) { return .success }
            return semaphore.wait(timeout: .now() + .seconds(10))
        }

        func waitUntilPaused(_ call: Int) async throws {
            let deadline = ContinuousClock.now + .seconds(6)
            while !lock.withLock({ $0.paused.contains(call) }), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            try #require(lock.withLock { $0.paused.contains(call) })
        }

        func release(_ call: Int) {
            _ = released.withLock { $0.insert(call) }
            let sem = semLock.withLock { $0.removeValue(forKey: call) }
            sem?.signal()
        }

        func releaseAll() {
            let sems = semLock.withLock { map -> [DispatchSemaphore] in
                let values = Array(map.values)
                map.removeAll()
                return values
            }
            released.withLock { set in
                for call in pausedCalls { set.insert(call) }
            }
            for s in sems { s.signal() }
        }
    }

    private func makeFolder() throws -> URL {
        let dir = testTemporaryDirectory.appending(path: "MetadataWorkerTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeJPEGBytes() throws -> Data {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil),
              let ctx = CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 32,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let image = ctx.makeImage() else {
            throw CocoaError(.fileWriteUnknown)
        }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else { throw CocoaError(.fileWriteUnknown) }
        return data as Data
    }

    private func makePairedRAW(_ name: String, in folder: URL) throws -> PhotoCapture {
        let raw = folder.appending(path: "\(name).ARW")
        let jpg = folder.appending(path: "\(name).JPG")
        try Data("RAW-\(name)".utf8).write(to: raw)
        try makeJPEGBytes().write(to: jpg)
        return try #require(try PhotoLibrary.currentCapture(containing: raw))
    }

    @Test func chainedToggleTagAndRapidRatingsExecuteInAcceptanceOrderWithUndo() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let photo = try makePairedRAW("A", in: folder)

        // Fail only the first sidecar publication on an untagged photo; second toggle must leave untagged.
        let failFirst = PauseGate(failingCalls: [1])
        let worker = MetadataWorker(store: XMPStore(beforePublish: failFirst.hook), images: XMPStore())
        let t1 = worker.submitMark(value: nil, captures: [photo], folder: folder, policy: .sidecar)
        let t2 = worker.submitMark(value: nil, captures: [photo], folder: folder, policy: .sidecar)
        let r1 = await t1.wait()
        let r2 = await t2.wait()
        #expect(!r1.isSuccessful)
        #expect(r2.isSuccessful)
        let refreshed = try #require(try PhotoLibrary.currentCapture(containing: photo.primary.url))
        let marksAfterToggles = try await XMPStore().readReviewMarks(for: [refreshed]).first ?? nil
        #expect(marksAfterToggles?.tagged == false)

        // Rapid ratings 4 -> 5 with recorder: final disk is 5, Undo of step 2 restores 4.
        let plainWorker = MetadataWorker()
        let recorder1 = MetadataChangeRecorder()
        let recorder2 = MetadataChangeRecorder()
        let h4 = plainWorker.submitMark(value: .rating(4), captures: [refreshed], folder: folder,
                                        policy: .sidecarAndJPEG, recorder: recorder1)
        let h5 = plainWorker.submitMark(value: .rating(5), captures: [refreshed], folder: folder,
                                        policy: .sidecarAndJPEG, recorder: recorder2)
        #expect(await h4.wait().isSuccessful)
        #expect(await h5.wait().isSuccessful)
        let after5 = try #require(try PhotoLibrary.currentCapture(containing: photo.primary.url))
        #expect(try await XMPStore().readReviewMetadata(for: after5).values.rating == 5)
        let changes2 = recorder2.changes
        #expect(!changes2.isEmpty)
        _ = try await XMPStore().replayHistory(changes2, captures: [after5], direction: .undo)
        let afterUndo = try #require(try PhotoLibrary.currentCapture(containing: photo.primary.url))
        #expect(try await XMPStore().readReviewMetadata(for: afterUndo).values.rating == 4)
    }

    @Test func blockedReadOnAWithBatchABHoldsBWhileCProceeds() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let a = try makePairedRAW("A", in: folder)
        let b = try makePairedRAW("B", in: folder)
        let c = try makePairedRAW("C", in: folder)
        let worker = MetadataWorker()

        // 1. Hold a read barrier on A.
        let barrierA = worker.acceptFileBarrier(captures: [a], access: .read)
        // 2. Enqueue batch A+B (blocked by barrierA).
        let batchAB = worker.submitMark(value: .rating(2), captures: [a, b], folder: folder, policy: .sidecar)
        // 3. Enqueue B (transitively blocked behind batch A+B!).
        let editB = worker.submitMark(value: .rating(5), captures: [b], folder: folder, policy: .sidecar)
        // 4. Enqueue C (completely independent -> must finish immediately while barrierA is still held!).
        let editC = worker.submitMark(value: .rating(3), captures: [c], folder: folder, policy: .sidecar)

        let resC = await editC.wait()
        #expect(resC.isSuccessful)
        #expect(try await XMPStore().read(c.sidecar).metadata.rating == 3)
        // A and B must NOT have written yet while barrierA is open!
        #expect(batchAB.result == nil)
        #expect(editB.result == nil)
        #expect(!FileManager.default.fileExists(atPath: a.sidecar.path))
        #expect(!FileManager.default.fileExists(atPath: b.sidecar.path))

        // 5. Release barrierA -> A+B writes 2, then B writes 5.
        worker.finishFileBarrier(barrierA)
        #expect(await batchAB.wait().isSuccessful)
        #expect(await editB.wait().isSuccessful)
        #expect(try await XMPStore().read(a.sidecar).metadata.rating == 2)
        #expect(try await XMPStore().read(b.sidecar).metadata.rating == 5)
    }

    @Test func outOfSlotSlowGPSPreparationOnABHoldsBWhileCProceedsAndSupportsStop() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let a = try makePairedRAW("A", in: folder)
        let b = try makePairedRAW("B", in: folder)
        let c = try makePairedRAW("C", in: folder)
        let worker = MetadataWorker()

        let lookupEntered = OSAllocatedUnfairLock(initialState: false)
        let resolver = MetadataLocationResolver(
            readGPSReport: { _, _, _ in
                CaptureGPSReport(
                    availability: .embedded,
                    coordinate: GPSCoordinate(latitude: 40.7128, longitude: -74.0060),
                    hasExistingLocation: false,
                    hasExistingCity: false,
                    existingLocationCreated: nil,
                    existingLegacyLocation: [:],
                    hasConflictingLocations: false,
                    canReadExistingLocation: true
                )
            },
            offlinePlaces: { _, stop in
                lookupEntered.withLock { $0 = true }
                while !stop() && !Task.isCancelled {
                    try await Task.sleep(for: .milliseconds(10))
                }
                throw CancellationError()
            },
            onlineCities: { _, _ in nil }
        )

        var locations = TemplateLocations()
        locations.update(.city, .automatic(true))
        let prep = MetadataTemplatePreparation(
            patch: XMPPatch(caption: .set("Batch template")),
            locationOverrides: locations,
            gpsFields: [.city],
            requestedGPSFields: [.city]
        )
        let edit = MetadataBatchEdit.template(prep, MetadataTemplateRun(slug: "test"), sequenceStart: 1)

        // Batch on A+B enters slow out-of-slot GPS lookup with policy .sidecarAndJPEG.
        let batchAB = worker.submitEdit(
            captures: [a, b], folder: folder, policy: .sidecarAndJPEG,
            edit: edit, locationResolver: resolver, lookupAllowed: true
        )
        let deadline = ContinuousClock.now + .seconds(5)
        while !lookupEntered.withLock({ $0 }), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(lookupEntered.withLock { $0 })

        // Overlapping edit on B must wait behind A+B; independent edit on C must complete immediately!
        let editB = worker.submitMark(value: .rating(4), captures: [b], folder: folder, policy: .sidecar)
        let editC = worker.submitMark(value: .rating(1), captures: [c], folder: folder, policy: .sidecar)
        #expect(await editC.wait().isSuccessful)
        #expect(try await XMPStore().read(c.sidecar).metadata.rating == 1)
        #expect(editB.result == nil)

        // Stop A+B while preparing -> stops immediately preserving accepted .sidecarAndJPEG destinations,
        // and B unblocks and completes!
        batchAB.requestStop()
        let stoppedResult = await batchAB.wait()
        #expect(stoppedResult.stopped)
        #expect(stoppedResult.outcomes.count == 2)
        // Accepted destinations (.sidecarAndJPEG -> both XMP and paired JPG) must be preserved on stopped prep!
        for outcome in stoppedResult.outcomes {
            #expect(outcome.files.count == 2)
            #expect(outcome.files.allSatisfy { $0.outcome == OperationOutcome.unattempted })
        }
        #expect(await editB.wait().isSuccessful)
        #expect(try await XMPStore().read(b.sidecar).metadata.rating == 4)
        #expect(!FileManager.default.fileExists(atPath: a.sidecar.path))
    }

    @Test func rate2ThenCopyBarrierThenRate5Yields2OnCopyAnd5OnSource() async throws {
        let folder = try makeFolder()
        let copyDir = try makeFolder()
        defer {
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: copyDir)
        }
        let photo = try makePairedRAW("A", in: folder)
        let worker = MetadataWorker()

        // Reserve Rate 2 -> Copy barrier -> Rate 5 synchronously before awaiting!
        let rate2 = worker.submitMark(value: .rating(2), captures: [photo], folder: folder, policy: .sidecarAndJPEG)
        let copyBarrier = worker.acceptFileBarrier(captures: [photo], access: .read)
        let rate5 = worker.submitMark(value: .rating(5), captures: [photo], folder: folder, policy: .sidecarAndJPEG)

        // Copy waits for Rate 2, copies sidecar + JPEG while Rate 5 is held back, then finishes barrier.
        try await worker.awaitFileBarrier(copyBarrier)
        let copiedSidecar = copyDir.appending(path: photo.sidecar.lastPathComponent)
        let copiedJPEG = copyDir.appending(path: try #require(photo.raster?.url.lastPathComponent))
        try FileManager.default.copyItem(at: photo.sidecar, to: copiedSidecar)
        try FileManager.default.copyItem(at: try #require(photo.raster?.url), to: copiedJPEG)
        #expect(rate5.result == nil)
        worker.finishFileBarrier(copyBarrier)

        #expect(await rate2.wait().isSuccessful)
        #expect(await rate5.wait().isSuccessful)
        #expect(try await XMPStore().read(copiedSidecar).metadata.rating == 2)
        #expect(try await XMPStore().readEmbedded(copiedJPEG).rating == 2)
        #expect(try await XMPStore().read(photo.sidecar).metadata.rating == 5)
        #expect(try await XMPStore().readEmbedded(try #require(photo.raster?.url)).rating == 5)
    }

    @Test func writerRemainsBusyThroughHistoryRecordingAfterPhotoRelease() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let photo = try makePairedRAW("A", in: folder)
        let worker = MetadataWorker()
        let (started, notify) = AsyncStream<Void>.makeStream()
        let (hold, finish) = AsyncStream<Void>.makeStream()
        let hooks = MetadataWriteHooks(onFinished: { _, _, _ in
            notify.finish()
            for await _ in hold {}
        })
        let edit = worker.submitMark(value: .rating(3), captures: [photo], folder: folder, policy: .sidecar, hooks: hooks)
        for await _ in started {}
        #expect(!worker.hasAdmission(for: photo.id))
        #expect(worker.hasWork)
        #expect(worker.executingWriterID == edit.id)
        #expect(edit.result == nil)
        finish.finish()
        await worker.drainWrites()
        #expect(await edit.wait().isSuccessful)
        #expect(!worker.hasWork)
    }

    @Test func outOfOrderQueuedCancellationRestoresEarlierAdmission() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let photo = try makePairedRAW("A", in: folder)
        let gate = PauseGate(pauses: [1])
        defer { gate.releaseAll() }
        let worker = MetadataWorker(store: XMPStore(beforePublish: gate.hook), images: XMPStore())

        let first = worker.submitMark(value: .rating(3), captures: [photo], folder: folder, policy: .sidecar)
        try await gate.waitUntilPaused(1)
        let second = worker.submitEdit(
            captures: [photo], folder: folder, policy: .sidecarAndJPEG,
            edit: .fields(XMPPatch(caption: .set("Queued edit")))
        )
        #expect(worker.hasAdmission(for: photo.id))

        second.requestStop()
        let secondResult = await second.wait()
        #expect(secondResult.stopped)
        // First is STILL running — admission MUST stay live!
        #expect(worker.hasAdmission(for: photo.id))
        #expect(worker.executingWriterID == first.id)

        gate.release(1)
        #expect(await first.wait().isSuccessful)
        #expect(!worker.hasAdmission(for: photo.id))
        #expect(worker.executingWriterID == nil)
        #expect(try await XMPStore().read(photo.sidecar).metadata.rating == 3)
        #expect(try await XMPStore().read(photo.sidecar).metadata.caption == nil)
    }

    @Test func imageBarrierOnlyDependsOnWritersForThatPhotoAndImage() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let a = try makePairedRAW("A", in: folder)
        let b = try makePairedRAW("B", in: folder)
        let gate = PauseGate(pauses: [1])
        defer { gate.releaseAll() }
        let worker = MetadataWorker(store: XMPStore(beforePublish: gate.hook))
        let write = worker.submitMark(value: .rating(4), captures: [a], folder: folder, policy: .sidecarAndJPEG)
        try await gate.waitUntilPaused(1)

        let other = worker.acceptFileBarrier(captures: [b], access: .image(pairedJPEG: true))
        let raw = worker.acceptFileBarrier(captures: [a], access: .image(pairedJPEG: false))
        #expect(!other.hasEarlierDependencies)
        #expect(!raw.hasEarlierDependencies)
        worker.finishFileBarrier(other)
        worker.finishFileBarrier(raw)
        let jpeg = worker.acceptFileBarrier(captures: [a], access: .image(pairedJPEG: true))
        defer { worker.finishFileBarrier(jpeg) }
        #expect(jpeg.hasEarlierDependencies)
        gate.release(1)
        #expect(await write.wait().isSuccessful)
        try await worker.awaitFileBarrier(jpeg)
        let image = try #require(jpeg.captures.first?.raster)
        #expect(try await XMPStore().readEmbedded(image.url).rating == 4)
    }

    @Test func holdingOneJPEGLeavesAnotherPhotoAvailableForWriting() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let a = try makePairedRAW("A", in: folder)
        let b = try makePairedRAW("B", in: folder)
        let gate = PauseGate(pauses: [1])
        defer { gate.releaseAll() }
        let worker = MetadataWorker(store: XMPStore(beforePublish: gate.hook))
        let reading = worker.acceptFileBarrier(captures: [a], access: .image(pairedJPEG: true))
        let blocked = worker.submitMark(value: .rating(5), captures: [a], folder: folder, policy: .sidecarAndJPEG)
        let independent = worker.submitMark(value: .rating(2), captures: [b], folder: folder, policy: .sidecarAndJPEG)
        // The first publication is paused, so the writer cannot finish before this assertion.
        #expect(worker.executingWriterID == independent.id)
        #expect(blocked.result == nil)
        worker.finishFileBarrier(reading)
        gate.release(1)
        #expect(await independent.wait().isSuccessful)
        #expect(await blocked.wait().isSuccessful)
    }

    @Test func queuedEditsFollowTheVerifiedRenameAndReleaseOnlyTheirNewIDs() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let photo = try makePairedRAW("Original", in: folder)
        let worker = MetadataWorker()
        let rename = worker.acceptFileBarrier(captures: [photo], access: .journal)
        let first = worker.submitMark(value: .rating(3), captures: [photo], folder: folder, policy: .sidecar)
        let last = worker.submitMark(value: .rating(5), captures: [photo], folder: folder, policy: .sidecar)
        let raw = folder.appending(path: "Renamed.ARW")
        let jpeg = try #require(photo.raster)
        try FileManager.default.moveItem(at: photo.primary.url, to: raw)
        try FileManager.default.moveItem(at: jpeg.url, to: folder.appending(path: "Renamed.JPG"))
        let moved = try #require(try PhotoLibrary.currentCapture(containing: raw))
        worker.followRename([photo.id: moved], excludingBarrier: rename.id)
        #expect(first.captures == [moved])
        #expect(last.captures == [moved])
        #expect(worker.latestJobID(for: photo.id) == nil)
        #expect(worker.latestJobID(for: moved.id) == last.id)
        last.requestStop()
        #expect(await last.wait().stopped)
        #expect(worker.latestJobID(for: moved.id) == first.id)
        worker.finishFileBarrier(rename)
        #expect(await first.wait().isSuccessful)
        #expect(!worker.hasAdmission(for: moved.id))
        #expect(!FileManager.default.fileExists(atPath: photo.sidecar.path))
        #expect(try await XMPStore().read(moved.sidecar).metadata.rating == 3)
    }

    @Test func fileBarrierEnforcesExplicitFilesRootsImageRoleAndFollowRename() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let a = try makePairedRAW("A", in: folder)
        let worker = MetadataWorker()

        // 1. Folder root barrier blocks new edits inside that folder.
        let rootBarrier = worker.acceptFileBarrier(captures: [], access: .removal, roots: [folder])
        let blockedEdit = worker.submitMark(value: .rating(4), captures: [a], folder: folder, policy: .sidecar)
        try await Task.sleep(for: .milliseconds(30))
        #expect(blockedEdit.result == nil)
        worker.finishFileBarrier(rootBarrier)
        #expect(await blockedEdit.wait().isSuccessful)

        // 2. .image(pairedJPEG: true) catches an externally modified JPEG, while .image(pairedJPEG: false) checks RAW.
        let currentA = try #require(try PhotoLibrary.currentCapture(containing: a.primary.url))
        let jpgBarrier = worker.acceptFileBarrier(captures: [currentA], access: .image(pairedJPEG: true))
        let jpgURL = try #require(currentA.raster?.url)
        try (try Data(contentsOf: jpgURL) + Data([0])).write(to: jpgURL, options: .atomic)
        await #expect(throws: FileOperationError.self) {
            try await worker.awaitFileBarrier(jpgBarrier)
        }
        worker.finishFileBarrier(jpgBarrier)
        let rawBarrier = worker.acceptFileBarrier(captures: [currentA], access: .image(pairedJPEG: false))
        try await worker.awaitFileBarrier(rawBarrier)
        worker.finishFileBarrier(rawBarrier)

        // 3. explicitFiles rejects a moved primary file after followRename.
        let renamedBase = try makePairedRAW("B", in: folder)
        let explicitBarrier = worker.acceptFileBarrier(captures: [renamedBase], access: .read, explicitFiles: true)
        let movedRAW = folder.appending(path: "B_renamed.ARW")
        let movedJPG = folder.appending(path: "B_renamed.JPG")
        try FileManager.default.moveItem(at: renamedBase.primary.url, to: movedRAW)
        try FileManager.default.moveItem(at: try #require(renamedBase.raster?.url), to: movedJPG)
        let renamedCapture = try #require(try PhotoLibrary.currentCapture(containing: movedRAW))
        worker.followRename([renamedBase.id: renamedCapture])
        await #expect(throws: MetadataPlanningError.self) {
            try await worker.awaitFileBarrier(explicitBarrier)
        }
        worker.finishFileBarrier(explicitBarrier)
    }

    @Test func verifyInterruptedSidecarIsReadOnlyRespectsBarriersAndRejectsSupersededRecord() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let photo = try makePairedRAW("A", in: folder)

        // Trigger an uncertain sidecar write (sidecar exchanged on disk, then folder briefly loses access in afterExchange).
        let afterExchangeFail = XMPStore(beforePublish: {}, afterExchange: {
            _ = chmod(folder.path, 0o000)
        })
        defer { _ = chmod(folder.path, 0o755) }
        let worker = MetadataWorker(store: afterExchangeFail, images: XMPStore())
        let failed = worker.submitMark(value: .rating(4), captures: [photo], folder: folder, policy: .sidecarAndJPEG)
        let failedResult = await failed.wait()
        _ = chmod(folder.path, 0o755)
        #expect(!failedResult.isSuccessful)
        let interrupted = try #require(worker.interruptedSidecar(for: photo.id))
        let sidecarBytesBeforeCheck = try Data(contentsOf: photo.sidecar)

        // Hold a barrier on A before calling verifyInterruptedSidecar -> check must respect barrier!
        let barrier = worker.acceptFileBarrier(captures: [photo], access: .read)
        let checkTask = worker.verifyInterruptedSidecar(interrupted)
        #expect(worker.hasSidecarCheck(for: photo.id))
        // Duplicate check for the same photo while one is active must be rejected cleanly without clobbering active reservation.
        let duplicate = await worker.verifyInterruptedSidecar(interrupted).value
        if case .success = duplicate { Issue.record("Duplicate check should fail cleanly") }
        #expect(worker.hasSidecarCheck(for: photo.id))

        worker.finishFileBarrier(barrier)
        let outcome = try await checkTask.value.get()
        #expect(outcome.proof.review.values.rating == 4)
        #expect(try Data(contentsOf: photo.sidecar) == sidecarBytesBeforeCheck) // Strictly read-only!
        #expect(worker.interruptedSidecar(for: photo.id) == nil)
        #expect(!worker.hasSidecarCheck(for: photo.id))
        // Remaining JPEG embedding must be retryable via Core stillOwes + exact version!
        let retryRecord = try #require(outcome.remainingEmbedding)
        let refreshed = try #require(try PhotoLibrary.currentCapture(containing: photo.primary.url))
        #expect(worker.retryableEmbedding(for: refreshed)?.id == retryRecord.id)

        // Explicit retry finishes the JPEG and clears pendingEmbeddings!
        let retryHandle = worker.submitRetry(record: retryRecord, capture: refreshed, folder: folder)
        #expect(await retryHandle.wait().isSuccessful)
        #expect(worker.retryableEmbedding(for: refreshed) == nil)
        #expect(try await XMPStore().readEmbedded(try #require(photo.raster?.url)).rating == 4)

        // Verify a stale/superseded record ID is rejected without reporting success.
        let staleResult = await worker.verifyInterruptedSidecar(interrupted).value
        if case .success = staleResult { Issue.record("Stale interrupted sidecar check must not succeed") }
    }

    @Test func missingAndSlowObserversDoNotDelayCompletionOrReservationRelease() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let a = try makePairedRAW("A", in: folder)
        let b = try makePairedRAW("B", in: folder)
        let worker = MetadataWorker()

        // 1. No observer attached.
        #expect(await worker.submitMark(value: .rating(2), captures: [a], folder: folder, policy: .sidecar).wait().isSuccessful)
        #expect(!worker.hasWork)
        #expect(!worker.hasAdmission(for: a.id))

        // 2. Observer created and intentionally never consumed while writes complete.
        let slowStream = worker.events()
        #expect(await worker.submitMark(value: .rating(5), captures: [b], folder: folder, policy: .sidecar).wait().isSuccessful)
        #expect(!worker.hasWork)
        #expect(!worker.hasAdmission(for: b.id))
        #expect(try await XMPStore().read(b.sidecar).metadata.rating == 5)
        var received: [MetadataWorkerEvent] = []
        var iterator = slowStream.makeAsyncIterator()
        while let event = await iterator.next() {
            received.append(event)
            if case .finished = event { break }
        }
        #expect(received.contains { if case .finished = $0 { return true }; return false })
    }

    @Test func queuedCaptionCorrectionAndPasteAfterMarkUseProductionSubmitInspectorSave() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let a = try makePairedRAW("A", in: folder)
        let b = try makePairedRAW("B", in: folder)
        let sourceURL = folder.appending(path: "Source.JPG")
        try makeJPEGBytes().write(to: sourceURL)
        let source = try #require(try PhotoLibrary.currentCapture(containing: sourceURL))

        // Prepare a source photo with editorial metadata to copy into an EditorialMetadataSnapshot.
        let store = XMPStore()
        _ = try await store.apply(
            XMPPatch(caption: .set("Pasted caption"), headline: .set("Pasted headline")),
            to: source.sidecar, expected: .missing, sourceFiles: [source.primary]
        )
        let refreshedSource = try #require(try PhotoLibrary.currentCapture(containing: source.primary.url))
        let clipboardSnapshot = try await store.readEditorialMetadataSnapshot(for: refreshedSource)

        // 1. Photo A: Queue mark (rating 4), then queued caption correction #1, then queued caption correction #2 —
        // all submitted synchronously from the initial baseline v0 before awaiting!
        let gate = PauseGate(pauses: [1])
        defer { gate.releaseAll() }
        let worker = MetadataWorker(store: XMPStore(beforePublish: gate.hook), images: XMPStore())
        let baselineA = try await store.readReviewMetadata(for: a).snapshot
        let markA = worker.submitMark(value: .rating(4), captures: [a], folder: folder, policy: .sidecarAndJPEG)
        try await gate.waitUntilPaused(1)
        let caption1 = worker.submitInspectorSave(
            input: InspectorSaveInput(
                capture: a,
                patch: XMPPatch(caption: .set("First caption")),
                baseline: baselineA,
                policy: .sidecarAndJPEG
            ),
            folder: folder
        )
        let caption2 = worker.submitInspectorSave(
            input: InspectorSaveInput(
                capture: a,
                patch: XMPPatch(caption: .set("Corrected caption")),
                baseline: baselineA,
                policy: .sidecarAndJPEG
            ),
            folder: folder
        )
        gate.release(1)
        #expect(await markA.wait().isSuccessful)
        #expect(await caption1.wait().isSuccessful)
        #expect(await caption2.wait().isSuccessful)
        let finalA = try #require(try PhotoLibrary.currentCapture(containing: a.primary.url))
        let readA = try await store.readReviewMetadata(for: finalA)
        #expect(readA.values.rating == 4)
        #expect(readA.values.caption == "Corrected caption")
        #expect(try await store.readEmbedded(try #require(finalA.raster?.url)).caption == "Corrected caption")
        #expect(try await store.readEmbedded(try #require(finalA.raster?.url)).rating == 4)

        // 2. Photo B: Queue mark (rating 3) followed by queued editorial paste from baseline v0 -> both succeed!
        let plainWorker = MetadataWorker()
        let baselineB = try await store.readReviewMetadata(for: b).snapshot
        let pastePatch = XMPPatch(caption: .set("Pasted caption"), headline: .set("Pasted headline"))
        let markB = plainWorker.submitMark(value: .rating(3), captures: [b], folder: folder, policy: .sidecar)
        let pasteB = plainWorker.submitInspectorSave(
            input: InspectorSaveInput(
                capture: b,
                patch: pastePatch,
                baseline: baselineB,
                paste: EditorialPasteInput(snapshot: clipboardSnapshot, expectedSidecarVersion: baselineB.version),
                policy: .sidecar
            ),
            folder: folder
        )
        #expect(await markB.wait().isSuccessful)
        #expect(await pasteB.wait().isSuccessful)
        let finalB = try #require(try PhotoLibrary.currentCapture(containing: b.primary.url))
        let readB = try await store.readReviewMetadata(for: finalB)
        #expect(readB.values.rating == 3)
        #expect(readB.values.caption == "Pasted caption")
        #expect(readB.values.headline == "Pasted headline")

        // 3. Outside edit before a queued editorial paste must still conflict even if a rating mark ran in between!
        let c = try makePairedRAW("C", in: folder)
        let baselineC = try await store.readReviewMetadata(for: c).snapshot
        _ = try await store.apply(XMPPatch(credit: .set("Outside editor")), to: c.sidecar, expected: baselineC.version, sourceFiles: [c.primary])
        let refreshedC = try #require(try PhotoLibrary.currentCapture(containing: c.primary.url))
        let markC = plainWorker.submitMark(value: .rating(5), captures: [refreshedC], folder: folder, policy: .sidecar)
        let pasteC = plainWorker.submitInspectorSave(
            input: InspectorSaveInput(
                capture: refreshedC,
                patch: pastePatch,
                baseline: baselineC,
                paste: EditorialPasteInput(snapshot: clipboardSnapshot, expectedSidecarVersion: baselineC.version),
                policy: .sidecar
            ),
            folder: folder
        )
        #expect(await markC.wait().isSuccessful)
        let pasteCResult = await pasteC.wait()
        #expect(!pasteCResult.isSuccessful)
        #expect(pasteCResult.preparationError == XMPStoreError.conflict.localizedDescription)
    }

    @Test func freshCaptionSaveAfterUndoRemovingSidecarDoesNotRebaseOntoUndoneVersion() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let photo = try makePairedRAW("UndoRebase", in: folder)
        let store = XMPStore()
        let worker = MetadataWorker()

        // 1. First caption save from .missing creates sidecar v1.
        let initialBaseline = try await store.readReviewMetadata(for: photo).snapshot
        #expect(!initialBaseline.version.exists)
        let recorder = MetadataChangeRecorder()
        let firstSave = worker.submitInspectorSave(
            input: InspectorSaveInput(
                capture: photo,
                patch: XMPPatch(caption: .set("First saved caption")),
                baseline: initialBaseline,
                policy: .sidecar
            ),
            folder: folder,
            recorder: recorder
        )
        #expect(await firstSave.wait().isSuccessful)
        #expect(FileManager.default.fileExists(atPath: photo.sidecar.path))

        // 2. Undo removes the sidecar back to .missing.
        let afterFirst = try #require(try PhotoLibrary.currentCapture(containing: photo.primary.url))
        _ = try await store.replayHistory(recorder.changes, captures: [afterFirst], direction: .undo)
        #expect(!FileManager.default.fileExists(atPath: photo.sidecar.path))

        // 3. Fresh caption save from .missing MUST NOT rebase onto the undone v1 and MUST succeed!
        let afterUndo = try #require(try PhotoLibrary.currentCapture(containing: photo.primary.url))
        let freshBaseline = try await store.readReviewMetadata(for: afterUndo).snapshot
        #expect(!freshBaseline.version.exists)
        let secondSave = worker.submitInspectorSave(
            input: InspectorSaveInput(
                capture: afterUndo,
                patch: XMPPatch(caption: .set("Fresh after undo")),
                baseline: freshBaseline,
                policy: .sidecar
            ),
            folder: folder
        )
        let secondResult = await secondSave.wait()
        #expect(secondResult.isSuccessful)
        #expect(try await store.read(photo.sidecar).metadata.caption == "Fresh after undo")
    }

    @Test(.timeLimit(.minutes(1)))
    func narrowingProvisionalBarrierReleasesUnrelatedBWaiterWhileHoldingAAndFlushingPreBarrierSaveWithoutDeadlock() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let a = try makePairedRAW("A", in: folder)
        let b = try makePairedRAW("B", in: folder)
        let store = XMPStore()
        let worker = MetadataWorker()

        // 1. Provisional barrier F covers both A and B.
        let barrierF = worker.acceptFileBarrier(captures: [a, b], access: .read, explicitFiles: true)
        // 2. Later edits arrive on BOTH B and A while F is still provisional (both park on F.wait).
        let laterB = worker.submitMark(value: .rating(3), captures: [b], folder: folder, policy: .sidecar)
        let laterA = worker.submitMark(value: .rating(5), captures: [a], folder: folder, policy: .sidecar)
        try await Task.sleep(for: .milliseconds(25))
        #expect(laterB.result == nil)
        #expect(laterA.result == nil)

        // 3. Narrow F to [A] ONLY -> laterB MUST wake and complete immediately while F stays open and laterA stays blocked!
        worker.narrowFileBarrier(barrierF, to: [a], problem: nil)
        // A queued task can first reach the barrier after the drop has narrowed.
        await barrierF.wait(for: [b.id])
        let bResult = await laterB.wait()
        #expect(bResult.isSuccessful)
        #expect(try await store.read(b.sidecar).metadata.rating == 3)
        #expect(laterA.result == nil)

        // 4. Flush pending typing S on A atomically ahead of F (even with laterA already queued behind F!) ->
        // ZERO deadlock: S completes BEFORE awaitFileBarrier(F) returns, and laterA waits until finishFileBarrier(F)!
        let baselineA = try await store.readReviewMetadata(for: a).snapshot
        let preBarrierSave = worker.submitInspectorSave(
            input: InspectorSaveInput(
                capture: a,
                patch: XMPPatch(caption: .set("Flushed ahead of drop")),
                baseline: baselineA,
                policy: .sidecar
            ),
            folder: folder,
            aheadOfBarrier: barrierF.id
        )
        try await worker.awaitFileBarrier(barrierF)
        #expect(preBarrierSave.result?.isSuccessful == true)
        #expect(try await store.read(a.sidecar).metadata.caption == "Flushed ahead of drop")
        #expect(try await store.read(a.sidecar).metadata.rating == nil)
        #expect(laterA.result == nil)

        // 5. Finish F -> laterA now runs and writes rating 5 on top of the flushed caption!
        worker.finishFileBarrier(barrierF)
        #expect(await laterA.wait().isSuccessful)
        let finalA = try await store.read(a.sidecar).metadata
        #expect(finalA.caption == "Flushed ahead of drop")
        #expect(finalA.rating == 5)
    }
}
