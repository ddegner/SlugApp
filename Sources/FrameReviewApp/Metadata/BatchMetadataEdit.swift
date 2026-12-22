import Foundation
import FrameReviewCore

enum BatchMetadataEdit: Sendable {
    case template(MetadataTemplatePreparation, MetadataTemplateRun, sequenceStart: Int)
    case fields(XMPPatch)
    case editorialPaste(EditorialMetadataSnapshot, fields: XMPPatch)
    case pairedJPEGImport(PairedJPEGMetadataImportMode)

    var hasChanges: Bool {
        switch self {
        case .pairedJPEGImport: true
        case .template(let preparation, _, _): preparation.hasWork
        case .fields(let patch), .editorialPaste(_, let patch): patch != XMPPatch()
        }
    }
}

typealias BatchTemplateResult = MetadataBatch.Result

extension MetadataBatch.Outcome.Status {
    var title: String {
        switch self {
        case .saved: "Saved"
        case .unchanged: "Unchanged"
        case .conflict: "Conflict"
        case .failed: "Failed"
        case .unwritten: "Unwritten"
        case .uncertain: "Verify Manually"
        case .partial: "Sidecar Saved"
        }
    }
}

extension BatchMetadataEdit {
    func plan(
        captures: [PhotoCapture], policy: MetadataWritePolicy,
        readOrder: MetadataReadOrder, timeZone: TimeZone, locale: Locale, calendar: Calendar,
        baseline: [String: SelectionMetadataBaseline.Target]?, sequence: FilenameSequence?,
        templatePlaces: MetadataTemplatePlaces?, stop: @Sendable () -> Bool
    ) async throws -> (targets: [MetadataBatchTarget], warning: String?) {
        let planner = XMPStore(qos: .utility)
        var targets: [MetadataBatchTarget] = []
        var locationSummary = IngestLocationSummary()
        var locationWarnings = TemplateLocationWarnings()
        targets.reserveCapacity(captures.count)
        for (offset, capture) in captures.enumerated() {
            try Task.checkCancellation()
            if stop() { throw CancellationError() }
            do {
                let expected = baseline?[capture.id]?.snapshot
                if baseline != nil, expected == nil { throw XMPStoreError.sourceChanged }
                let patch: XMPPatch
                switch self {
                case .editorialPaste(let snapshot, let fields):
                    let write = try await planner.planCaptureEditorialPaste(
                        snapshot, fields: fields, to: capture, policy: policy, baseline: expected, readOrder: readOrder
                    )
                    targets.append(.init(capture: capture, write: write, patch: fields))
                    continue
                case .pairedJPEGImport(let mode):
                    let result = try await planner.planPairedJPEGMetadataImport(mode, to: capture, policy: policy)
                    targets.append(.init(capture: capture, write: result.write, patch: result.patch, jpegImport: result))
                    continue
                case .template(var preparation, let run, _):
                    preparation.readOrder = readOrder
                    let prepared = try preparation.prepare(capture, run: run, sequence: sequence?.number(at: offset),
                                                           report: templatePlaces?.reports[capture.id], locations: templatePlaces?.results,
                                                           summary: &locationSummary)
                    patch = prepared.patch ?? XMPPatch()
                    locationWarnings.record(prepared.unresolved)
                case .fields(let fields):
                    patch = fields
                }
                let write = try await planner.planCaptureWrite(
                    patch, to: capture, policy: policy, fixedDateTimeZone: timeZone,
                    locale: locale, calendar: calendar, baseline: expected, readOrder: readOrder
                )
                targets.append(.init(capture: capture, write: write, patch: patch))
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw BatchTemplateReviewError("\(capture.filename). \(error.localizedDescription)")
            }
        }
        try Task.checkCancellation()
        return (targets, locationWarnings.message(lookupAllowed: templatePlaces?.lookupAllowed == true,
                                                  results: templatePlaces?.results))
    }
}
