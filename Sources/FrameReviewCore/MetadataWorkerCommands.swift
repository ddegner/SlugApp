import Foundation
import FrameReviewMetadata
import os

/// Holds a tag command's resolved intent across queued toggles so a failed
/// earlier publication never inverts a follow-up toggle's direction.
public final class TagIntentBox: Sendable {
    private let storage: OSAllocatedUnfairLock<Bool?>

    public init(_ resolved: Bool? = nil) {
        storage = OSAllocatedUnfairLock(initialState: resolved)
    }

    public var resolved: Bool? {
        get { storage.withLock { $0 } }
        set { storage.withLock { $0 = newValue } }
    }
}

/// Pure review mark request shared by Core worker execution and the Mac interface.
public enum MetadataMarkValue: Equatable, Sendable {
    case rating(Int)
    case label(String?)
    case tag(Bool)

    /// Mixed selections become tagged. An entirely tagged selection becomes untagged.
    public static func toggledTag(_ tags: [Bool]) -> Bool { tags.contains(false) }

    public var tag: Bool? {
        if case .tag(let value) = self { return value }
        return nil
    }

    public var patch: XMPPatch {
        switch self {
        case .rating(let value): XMPPatch(rating: .set(value))
        case .label(let value):
            if let value, !value.isEmpty { XMPPatch(label: .set(value)) }
            else { XMPPatch(label: .clear) }
        case .tag(let picked): XMPPatch(iptc: [.photoMechanicTag: .set(.text(picked ? "True" : "False"))])
        }
    }
}

public enum MetadataWorkerEvent: Sendable {
    case queued(jobID: UUID, captureIDs: [String])
    case preparing(jobID: UUID)
    case checking(jobID: UUID, completed: Int, total: Int)
    case writing(jobID: UUID)
    case sidecarCommitted(jobID: UUID, capture: PhotoCapture, result: CaptureMetadataSidecarResult)
    case imageProjected(jobID: UUID, capture: PhotoCapture, original: PhotoFile, updated: PhotoFile)
    case targetVerified(jobID: UUID, captureID: String, completed: Int, total: Int)
    case stopping(jobID: UUID)
    case finished(MetadataBatch.Result)
    case sidecarCheckStarted(jobID: UUID, captureID: String)
    case sidecarCheckFinished(jobID: UUID, captureID: String, verified: Bool, error: String?)
}

public struct VerifiedSidecarOutcome: Sendable {
    public let capture: PhotoCapture
    public let proof: XMPStore.VerifiedInterruptedSidecar
    public let remainingEmbedding: PendingMetadataEmbedding?
}

public struct MetadataPreparedEdit: Sendable {
    public let targets: [MetadataBatchTarget]
    public let warning: String?

    public init(targets: [MetadataBatchTarget], warning: String? = nil) {
        self.targets = targets
        self.warning = warning
    }
}

public struct EditorialPasteInput: Sendable {
    public let snapshot: EditorialMetadataSnapshot
    public let expectedSidecarVersion: XMPVersion

    public init(snapshot: EditorialMetadataSnapshot, expectedSidecarVersion: XMPVersion) {
        self.snapshot = snapshot
        self.expectedSidecarVersion = expectedSidecarVersion
    }
}

public struct InspectorSaveInput: Sendable {
    public let capture: PhotoCapture
    public let patch: XMPPatch
    public let baseline: XMPSnapshot
    public let writtenDraftValue: XMPMetadata?
    public let paste: EditorialPasteInput?
    public let policy: MetadataWritePolicy
    public let readOrder: MetadataReadOrder

    public init(
        capture: PhotoCapture,
        patch: XMPPatch,
        baseline: XMPSnapshot,
        writtenDraftValue: XMPMetadata? = nil,
        paste: EditorialPasteInput? = nil,
        policy: MetadataWritePolicy,
        readOrder: MetadataReadOrder = .default
    ) {
        self.capture = capture
        self.patch = patch
        self.baseline = baseline
        self.writtenDraftValue = writtenDraftValue
        self.paste = paste
        self.policy = policy
        self.readOrder = readOrder
    }
}

/// Optional lifecycle hooks that allow an interface layer (such as the Mac app)
/// to project progress and sync UI state without duplicating worker execution,
/// queue ordering, retry validation, or failure settlement.
public struct MetadataWriteHooks: Sendable {
    public var onWritingStart: (@Sendable () async -> Void)?
    public var onPreWrite: (@Sendable ([PhotoCapture]) async throws -> Void)?
    public var onMarkResolved: (@Sendable (MetadataMarkValue, [PhotoCapture]) async -> Void)?
    public var onInspectorBaseline: (@Sendable (XMPSnapshot) async -> Void)?
    public var onPrepared: (@Sendable ([MetadataBatchTarget], String?) async -> Void)?
    public var onSidecar: (@Sendable (PhotoCapture, CaptureMetadataSidecarResult) async -> Void)?
    public var onPreparingImages: (@Sendable () async -> Void)?
    public var onExchanging: (@Sendable (MetadataExchange) async -> Void)?
    public var onImageFinished: (@Sendable (MetadataExchange, PhotoCapture, PhotoFile, PhotoFile?, Bool) async -> Void)?
    public var onBatchProgress: (@Sendable (MetadataBatch.Progress, [MetadataBatchTarget]) async -> Void)?
    public var onEmbedVerified: (@Sendable (PhotoCapture, PhotoFile, PhotoFile) async -> Void)?
    public var onRetryRetained: (@Sendable (MetadataProjectionFailure) async -> Void)?
    public var onInterruptedSidecarRecorded: (@Sendable (InterruptedSidecarWrite) async -> Void)?
    public var readMarksOverride: (@Sendable ([PhotoCapture], MetadataReadOrder) async throws -> [XMPReviewMarks?])?
    public var onTagsRead: (@Sendable ([(PhotoCapture, XMPReviewMarks)]) async -> Void)?
    public var fallbackTag: (@Sendable (PhotoCapture) async -> Bool)?
    public var sidecarProblems: (@Sendable ([PhotoCapture]) async -> [String: String])?
    public var extraImageProblem: (@Sendable (PhotoCapture, PhotoFile) async -> String?)?
    public var onFinished: (@Sendable (MetadataBatch.Result, Set<String>, Bool) async -> Void)?

    public init(
        onWritingStart: (@Sendable () async -> Void)? = nil,
        onPreWrite: (@Sendable ([PhotoCapture]) async throws -> Void)? = nil,
        onMarkResolved: (@Sendable (MetadataMarkValue, [PhotoCapture]) async -> Void)? = nil,
        onInspectorBaseline: (@Sendable (XMPSnapshot) async -> Void)? = nil,
        onPrepared: (@Sendable ([MetadataBatchTarget], String?) async -> Void)? = nil,
        onSidecar: (@Sendable (PhotoCapture, CaptureMetadataSidecarResult) async -> Void)? = nil,
        onPreparingImages: (@Sendable () async -> Void)? = nil,
        onExchanging: (@Sendable (MetadataExchange) async -> Void)? = nil,
        onImageFinished: (@Sendable (MetadataExchange, PhotoCapture, PhotoFile, PhotoFile?, Bool) async -> Void)? = nil,
        onBatchProgress: (@Sendable (MetadataBatch.Progress, [MetadataBatchTarget]) async -> Void)? = nil,
        onEmbedVerified: (@Sendable (PhotoCapture, PhotoFile, PhotoFile) async -> Void)? = nil,
        onRetryRetained: (@Sendable (MetadataProjectionFailure) async -> Void)? = nil,
        onInterruptedSidecarRecorded: (@Sendable (InterruptedSidecarWrite) async -> Void)? = nil,
        readMarksOverride: (@Sendable ([PhotoCapture], MetadataReadOrder) async throws -> [XMPReviewMarks?])? = nil,
        onTagsRead: (@Sendable ([(PhotoCapture, XMPReviewMarks)]) async -> Void)? = nil,
        fallbackTag: (@Sendable (PhotoCapture) async -> Bool)? = nil,
        sidecarProblems: (@Sendable ([PhotoCapture]) async -> [String: String])? = nil,
        extraImageProblem: (@Sendable (PhotoCapture, PhotoFile) async -> String?)? = nil,
        onFinished: (@Sendable (MetadataBatch.Result, Set<String>, Bool) async -> Void)? = nil
    ) {
        self.onWritingStart = onWritingStart
        self.onPreWrite = onPreWrite
        self.onMarkResolved = onMarkResolved
        self.onInspectorBaseline = onInspectorBaseline
        self.onPrepared = onPrepared
        self.onSidecar = onSidecar
        self.onPreparingImages = onPreparingImages
        self.onExchanging = onExchanging
        self.onImageFinished = onImageFinished
        self.onBatchProgress = onBatchProgress
        self.onEmbedVerified = onEmbedVerified
        self.onRetryRetained = onRetryRetained
        self.onInterruptedSidecarRecorded = onInterruptedSidecarRecorded
        self.readMarksOverride = readMarksOverride
        self.onTagsRead = onTagsRead
        self.fallbackTag = fallbackTag
        self.sidecarProblems = sidecarProblems
        self.extraImageProblem = extraImageProblem
        self.onFinished = onFinished
    }
}

extension MetadataWorker {

    public func submitMark(
        jobID: UUID = UUID(),
        value: MetadataMarkValue?,
        captures: [PhotoCapture],
        folder: URL,
        policy: MetadataWritePolicy,
        readOrder: MetadataReadOrder = .default,
        clearingFolder: Bool = false,
        recorder: MetadataChangeRecorder? = nil,
        hooks: MetadataWriteHooks = .init()
    ) -> JobHandle {
        let isTagCommand = value == nil || value?.tag != nil
        let tagIntent = isTagCommand ? TagIntentBox(value?.tag) : nil
        return enqueue(
            id: jobID,
            captures: captures,
            writesImage: { image, capture in policy.requestsProjection(of: image, in: capture) },
            tagIntent: tagIntent,
            execute: { [self] (photos, _: Void?, predecessors, stopped) in
                do {
                    try await hooks.onPreWrite?(photos)
                    let resolvedMark: MetadataMarkValue
                    let targetsToEdit: [PhotoCapture]
                    if let value {
                        resolvedMark = value
                        if clearingFolder, value.tag != nil {
                            let tags = try await effectiveTags(for: photos, predecessors: [], readOrder: readOrder, hooks: hooks)
                            targetsToEdit = zip(photos, tags).compactMap { $0.1 ? $0.0 : nil }
                        } else {
                            targetsToEdit = photos
                        }
                    } else {
                        let tags = try await effectiveTags(for: photos, predecessors: predecessors, readOrder: readOrder, hooks: hooks)
                        let picked = MetadataMarkValue.toggledTag(tags)
                        tagIntent?.resolved = picked
                        resolvedMark = .tag(picked)
                        targetsToEdit = photos
                    }
                    await hooks.onMarkResolved?(resolvedMark, targetsToEdit)
                    guard !targetsToEdit.isEmpty else {
                        return MetadataBatch.Result(jobID: jobID, outcomes: [])
                    }
                    try await requireDestinationsAvailable(for: targetsToEdit, hooks: hooks) {
                        policy.requestsProjection(of: $0, in: $1)
                    }
                    let targets = try await store.planEdits(resolvedMark.patch, to: targetsToEdit, policy: policy, readOrder: readOrder)
                    return await runBatch(jobID: jobID, targets: targets, folder: folder, reviewed: false,
                                          recorder: recorder, stopped: stopped, batch: photos.count > 1,
                                          hooks: hooks)
                } catch {
                    let patch = value?.patch ?? XMPPatch()
                    let result = MetadataBatch.Result.rejected(error, jobID: jobID, captures: photos, policy: policy, patch: patch)
                    if !(error is CancellationError) {
                        var affected = photos[0]
                        if let failure = error as? XMPStore.PlanningFailure { affected = failure.capture }
                        if interruptedSidecar(for: affected.id) == nil {
                            recordRejectedEdit(patch, for: affected, policy: policy, reason: error.localizedDescription)
                        }
                    }
                    return result
                }
            },
            failedPreparation: { error, photos in
                MetadataBatch.Result.rejected(error, jobID: jobID, captures: photos, policy: policy, patch: value?.patch)
            },
            hooks: hooks
        )
    }

    public func submitInspectorSave(
        jobID: UUID = UUID(),
        input: InspectorSaveInput,
        folder: URL,
        recorder: MetadataChangeRecorder? = nil,
        aheadOfBarrier: UUID? = nil,
        hooks: MetadataWriteHooks = .init()
    ) -> JobHandle {
        enqueue(
            id: jobID,
            captures: [input.capture],
            writesImage: { image, photo in input.policy.requestsProjection(of: image, in: photo) },
            initialBaseline: input.baseline,
            initialPasteExpectedVersion: input.paste?.expectedSidecarVersion,
            aheadOfBarrier: aheadOfBarrier,
            execute: { [self] (photos, _: Void?, _, stopped) in
                let current = photos[0]
                do {
                    try await hooks.onPreWrite?(photos)
                    try await requireDestinationsAvailable(for: photos, hooks: hooks) {
                        input.policy.requestsProjection(of: $0, in: $1)
                    }
                    let (effectiveBaseline, effectivePasteExpected) = currentInspectorBaselines(
                        for: jobID, fallbackBaseline: input.baseline, fallbackPasteExpected: input.paste?.expectedSidecarVersion
                    )
                    await hooks.onInspectorBaseline?(effectiveBaseline)
                    let plan: CaptureMetadataWritePlan
                    if let paste = input.paste {
                        plan = try await store.planCaptureEditorialPaste(
                            paste.snapshot, fields: input.patch, to: current, policy: input.policy,
                            expectedSidecarVersion: effectivePasteExpected ?? paste.expectedSidecarVersion,
                            baseline: effectiveBaseline, readOrder: input.readOrder
                        )
                    } else {
                        plan = try await store.planCaptureWrite(
                            input.patch, to: current, policy: input.policy,
                            baseline: effectiveBaseline, readOrder: input.readOrder
                        )
                    }
                    let target = MetadataBatchTarget(capture: current, write: plan, patch: input.patch)
                    return await runBatch(jobID: jobID, targets: [target], folder: folder, reviewed: false,
                                          recorder: recorder, stopped: stopped, batch: false,
                                          writtenDraftValue: input.writtenDraftValue,
                                          hooks: hooks)
                } catch {
                    let result = MetadataBatch.Result.rejected(error, jobID: jobID, captures: photos, policy: input.policy, patch: input.patch)
                    if !(error is CancellationError), interruptedSidecar(for: current.id) == nil {
                        recordRejectedEdit(input.patch, for: current, policy: input.policy, reason: error.localizedDescription)
                    }
                    return result
                }
            },
            failedPreparation: { error, photos in
                MetadataBatch.Result.rejected(error, jobID: jobID, captures: photos, policy: input.policy, patch: input.patch)
            },
            hooks: hooks
        )
    }

    public func submitEdit(
        jobID: UUID = UUID(),
        captures: [PhotoCapture],
        folder: URL,
        policy: MetadataWritePolicy,
        readOrder: MetadataReadOrder = .default,
        edit: MetadataBatchEdit? = nil,
        locationResolver: MetadataLocationResolver? = nil,
        lookupAllowed: Bool = true,
        timeZone: TimeZone = .current,
        locale: Locale = .current,
        calendar: Calendar = .current,
        baseline: [String: MetadataBaselineTarget]? = nil,
        reviewed: [MetadataBatchTarget]? = nil,
        customPrepare: (@Sendable ([PhotoCapture], @escaping @Sendable () -> Bool) async throws -> MetadataPreparedEdit)? = nil,
        recorder: MetadataChangeRecorder? = nil,
        hooks: MetadataWriteHooks = .init()
    ) -> JobHandle {
        // Only independent GPS/location preparation runs outside the single-writer slot.
        // Plain templates and selection edits keep strict FIFO writer order so ready later marks cannot overtake them.
        let needsOutOfSlotGPS: Bool = {
            guard reviewed == nil, customPrepare == nil, case .template(let preparation, _, _) = edit else { return false }
            return preparation.needsPlace && locationResolver != nil
        }()
        let reviewedIndices = reviewed.map {
            Dictionary($0.enumerated().map { ($1.capture.id, $0) }, uniquingKeysWith: { first, _ in first })
        }
        let imageMatcher: @Sendable (PhotoFile, PhotoCapture) -> Bool = { image, capture in
            if let reviewed, let index = reviewedIndices?[capture.id] {
                return reviewed[index].write.destinationURLs.contains(image.url)
            }
            return policy.requestsProjection(of: image, in: capture)
        }
        let needsImage: @Sendable (PhotoFile, PhotoCapture) -> Bool = { image, capture in
            if imageMatcher(image, capture) { return true }
            guard let reviewed, let index = reviewedIndices?[capture.id],
                  reviewed[index].jpegImport != nil else { return false }
            return image == capture.pairedJPEGMetadataSource
        }
        let planTargets: @Sendable ([PhotoCapture], @escaping @Sendable () -> Bool) async throws -> MetadataPreparedEdit = { [self] photos, stopped in
            if stopped() { throw CancellationError() }
            try Task.checkCancellation()
            try await requireDestinationsAvailable(for: photos, hooks: hooks, writesImage: needsImage)
            if let customPrepare {
                return try await customPrepare(photos, stopped)
            }
            guard let edit else { throw MetadataPlanningError("Select photos and enable the fields to apply.") }
            var sequence: FilenameSequence?
            var places: MetadataTemplatePlaces?
            if case .template(let preparation, _, let start) = edit {
                if preparation.requiredVariables.contains("sequence") {
                    let (_, overflow) = start.addingReportingOverflow(photos.count - 1)
                    guard start >= 0, !overflow else { throw MetadataPlanningError("Enter a valid starting sequence.") }
                    sequence = FilenameSequence(start: start, digits: 5)
                }
                if let locationResolver {
                    places = try await preparation.resolvePlaces(
                        for: photos, readOrder: readOrder, lookupAllowed: lookupAllowed,
                        resolver: locationResolver, stop: stopped
                    )
                }
            }
            if stopped() { throw CancellationError() }
            try Task.checkCancellation()
            let planned = try await edit.plan(
                captures: photos, policy: policy, readOrder: readOrder,
                timeZone: timeZone, locale: locale, calendar: calendar,
                baseline: baseline, sequence: sequence, templatePlaces: places, stop: stopped
            )
            return MetadataPreparedEdit(targets: planned.targets, warning: planned.warning)
        }
        let prepareClosure: (@Sendable ([PhotoCapture], [TagIntentBox?], @escaping @Sendable () -> Bool) async throws -> MetadataPreparedEdit)?
        if needsOutOfSlotGPS {
            prepareClosure = { photos, _, stopped in
                try await planTargets(photos, stopped)
            }
        } else {
            prepareClosure = nil
        }
        return enqueue(
            id: jobID,
            captures: captures,
            writesImage: imageMatcher,
            prepare: prepareClosure,
            execute: { [self] photos, prepared, _, stopped in
                do {
                    if stopped() { throw CancellationError() }
                    let resolved: MetadataPreparedEdit
                    if let plan = prepared ?? reviewed.map({ MetadataPreparedEdit(targets: $0) }) {
                        try await requireDestinationsAvailable(for: photos, hooks: hooks, writesImage: needsImage)
                        resolved = plan
                    } else {
                        resolved = try await planTargets(photos, stopped)
                    }
                    try await hooks.onPreWrite?(photos)
                    await hooks.onPrepared?(resolved.targets, resolved.warning)
                    return await runBatch(jobID: jobID, targets: resolved.targets, folder: folder,
                                          reviewed: reviewed != nil, locationWarning: resolved.warning,
                                          recorder: recorder, stopped: stopped, batch: true,
                                          hooks: hooks)
                } catch {
                    return MetadataBatch.Result.rejected(error, jobID: jobID, captures: photos, policy: policy, reviewed: reviewed)
                }
            },
            failedPreparation: { error, photos in
                MetadataBatch.Result.rejected(error, jobID: jobID, captures: photos, policy: policy, reviewed: reviewed)
            },
            hooks: hooks
        )
    }

    public func submitEmbed(
        jobID: UUID = UUID(),
        captures: [PhotoCapture],
        folder: URL,
        format: MetadataEmbeddingFormat,
        recorder: MetadataChangeRecorder? = nil,
        hooks: MetadataWriteHooks = .init()
    ) -> JobHandle {
        enqueue(
            id: jobID,
            captures: captures,
            writesImage: { image, capture in format.member(of: capture) == image },
            embeddedSavedMetadata: true,
            execute: { [self] (photos, _: Void?, _, stopped) in
                do {
                    try await hooks.onPreWrite?(photos)
                } catch {
                    return MetadataBatch.Result.stoppedEmbedding(jobID: jobID, captures: photos, format: format)
                }
                let writer = makeWriter(folder: folder, jobID: jobID, recorder: recorder, hooks: hooks)
                var blocked = await hooks.sidecarProblems?(photos) ?? [:]
                for photo in photos {
                    if interruptedSidecar(for: photo.id) != nil {
                        blocked[photo.id] = InterruptedSidecarWrite.message
                    } else if blocked[photo.id] == nil, let file = format.member(of: photo),
                              failedWrites(for: photo.id)[file.url]?.publicationUncertain == true {
                        blocked[photo.id] = XMPStoreError.conflict.localizedDescription
                    }
                }
                return await writer.embedSavedMetadata(
                    photos, format: format, jobID: jobID, blocked: blocked, stopped: stopped
                ) { [self] capture, file, updated in
                    await hooks.onEmbedVerified?(capture, file, updated)
                    emit(.targetVerified(jobID: jobID, captureID: capture.id, completed: 1, total: photos.count))
                }
            },
            failedPreparation: { _, photos in
                MetadataBatch.Result.stoppedEmbedding(jobID: jobID, captures: photos, format: format)
            },
            hooks: hooks
        )
    }

    public func submitRetry(
        jobID: UUID = UUID(),
        record: PendingMetadataEmbedding,
        capture: PhotoCapture,
        folder: URL,
        recorder: MetadataChangeRecorder? = nil,
        hooks: MetadataWriteHooks = .init()
    ) -> JobHandle {
        enqueue(
            id: jobID,
            captures: [capture],
            writesImage: { image, _ in record.remaining.contains { $0.image.url == image.url } },
            execute: { [self] (photos, _: Void?, _, _) in
                let current = photos[0]
                do { try await hooks.onPreWrite?(photos) } catch {
                    return MetadataBatch.Result.rejected(error, jobID: jobID, captures: photos, policy: .sidecarAndJPEG)
                }
                let issues = failedWrites(for: current.id)
                let writer = makeWriter(folder: folder, jobID: jobID, recorder: recorder, hooks: hooks)
                return await writer.retry(record, for: current, jobID: jobID, issues: issues, allowed: true) { [self] failure in
                    retainRetry(failure)
                    await hooks.onRetryRetained?(failure)
                }
            },
            failedPreparation: { error, photos in
                MetadataBatch.Result.rejected(error, jobID: jobID, captures: photos, policy: .sidecarAndJPEG)
            },
            hooks: hooks
        )
    }

    /// A queued toggle follows the preceding decision even when that write
    /// failed. Only read the photos whose tag is still unknown.
    private func effectiveTags(
        for captures: [PhotoCapture], predecessors: [TagIntentBox?],
        readOrder: MetadataReadOrder, hooks: MetadataWriteHooks
    ) async throws -> [Bool] {
        var tags = Array(repeating: false, count: captures.count)
        var unread: [Int] = []
        for index in captures.indices {
            if predecessors.indices.contains(index), let picked = predecessors[index]?.resolved {
                tags[index] = picked
            } else {
                unread.append(index)
            }
        }
        guard !unread.isEmpty else { return tags }
        let photos = unread.map { captures[$0] }
        let marks: [XMPReviewMarks?]
        if let override = hooks.readMarksOverride {
            marks = try await override(photos, readOrder)
        } else {
            marks = try await store.readReviewMarks(for: photos, readOrder: readOrder, forEdit: true)
        }
        guard marks.count == photos.count else { throw XMPStoreError.sourceChanged }
        var pairs: [(PhotoCapture, XMPReviewMarks)] = []
        for (offset, index) in unread.enumerated() {
            let photo = captures[index]
            guard let read = marks[offset], !read.unreadable.contains(.tag) else {
                throw XMPStore.PlanningFailure(
                    capture: photo,
                    cause: MetadataPlanningError("Couldn’t read the tag on \(photo.filename). Refresh the folder and try again.")
                )
            }
            pairs.append((photo, read))
            if let picked = read.tagged {
                tags[index] = picked
            } else {
                tags[index] = await hooks.fallbackTag?(photo) ?? false
            }
        }
        await hooks.onTagsRead?(pairs)
        return tags
    }

    private func requireDestinationsAvailable(
        for captures: [PhotoCapture], hooks: MetadataWriteHooks,
        writesImage: @Sendable (PhotoFile, PhotoCapture) -> Bool
    ) async throws {
        let problems = await hooks.sidecarProblems?(captures) ?? [:]
        for capture in captures {
            if let problem = problems[capture.id] ?? destinationBlock(for: capture, writesImage: { writesImage($0, capture) }) {
                throw MetadataPlanningError(problem)
            }
            guard let check = hooks.extraImageProblem else { continue }
            for file in capture.files where file.kind.isImage && writesImage(file, capture) {
                if let extra = await check(capture, file) { throw MetadataPlanningError(extra) }
            }
        }
    }
}
