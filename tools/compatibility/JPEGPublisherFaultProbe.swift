import CryptoKit
import Darwin
import Foundation
import os
@testable import FrameReviewCore
@testable import FrameReviewMetadata

/// Link against a testing-enabled core with all JPEG qualification flags. Run from a signed test app
/// with a standard replacement JPEG followed by qualified JPEG fixture URLs as arguments.
@main
struct JPEGPublisherFaultProbe {
    enum Fault: String, CaseIterable {
        case deniedStaging, cancelledAfterStaging, replacedBeforeExchange, replacedAfterExchange
    }

    struct ProbeError: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    struct Receipt: Encodable {
        let fixture: String
        let fault: Fault.RawValue
        let publication: String
        let originalSHA256: String
        let currentSHA256: String
        let sidecarSHA256: String
        let recoverySHA256: String?
        let stagedVersionRecorded: Bool
    }

    static func main() async throws {
        let paths = CommandLine.arguments.dropFirst().map { URL(fileURLWithPath: $0) }
        guard let replacement = paths.first, paths.count > 1,
              JPEGXMPLayout.QualifiedWrites.enabled.isSuperset(of: [.extendedXMP, .relocatedMPF, .hdrGainMap])
        else { throw ProbeError("Provide a standard replacement JPEG and fixtures to a build with all JPEG qualification flags") }
        let replacementBytes = try Data(contentsOf: replacement)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("JPEG-publisher-fault-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        for source in paths.dropFirst() {
            for fault in Fault.allCases {
                let receipt = try await probe(fault, source: source, replacement: replacementBytes, root: root)
                print(String(decoding: try encoder.encode(receipt), as: UTF8.self))
            }
        }
    }

    static func probe(_ fault: Fault, source: URL, replacement: Data, root: URL) async throws -> Receipt {
        let folder = root.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let image = folder.appendingPathComponent(source.lastPathComponent)
        let original = try Data(contentsOf: source)
        try original.write(to: image)
        let clean = XMPStore()
        let initial = try await capture(in: folder)
        let plan = try await clean.planCaptureWrite(XMPPatch(rating: .set(4)), to: initial, policy: .sidecarAndJPEG)
        let saved = try await clean.applyCaptureSidecar(plan)
        guard let projection = saved.projections.first, saved.snapshot.metadata.rating == 4,
              original != replacement else { throw ProbeError("Expected a distinct replacement and a sidecar-first projection") }
        let selected = try await capture(in: folder)
        let sidecar = try Data(contentsOf: selected.sidecar)
        let intended = OSAllocatedUnfairLock(initialState: Optional<XMPVersion>.none)
        let record: @Sendable (XMPVersion) throws -> Void = { version in intended.withLock { $0 = version } }
        let injectionError = OSAllocatedUnfairLock(initialState: Optional<String>.none)
        let replace: @Sendable () -> Void = {
            do { try replacement.write(to: image, options: .atomic) }
            catch { injectionError.withLock { $0 = error.localizedDescription } }
        }
        var failure: MetadataProjectionWriteFailure?
        defer { if fault == .deniedStaging { _ = chmod(folder.path, 0o700) } }
        do {
            switch fault {
            case .deniedStaging:
                guard chmod(folder.path, 0o500) == 0 else { throw ProbeError("Could not deny writes in the disposable folder") }
                _ = try await clean.applyCaptureProjection(projection, capture: selected, recordIntendedImageVersion: record)
            case .cancelledAfterStaging:
                try await cancelAfterStaging(clean, projection: projection, selected: selected, record: record)
            case .replacedBeforeExchange:
                _ = try await clean.applyCaptureProjection(projection, capture: selected, willExchange: { _ in replace() },
                                                           recordIntendedImageVersion: record)
            case .replacedAfterExchange:
                let writer = XMPStore(beforePublish: {}, afterExchange: replace)
                _ = try await writer.applyCaptureProjection(projection, capture: selected, recordIntendedImageVersion: record)
            }
        } catch let error as MetadataProjectionWriteFailure {
            failure = error
        }
        guard let failure, injectionError.withLock({ $0 }) == nil,
              try Data(contentsOf: selected.sidecar) == sidecar else {
            throw ProbeError("The injected fault must preserve the saved sidecar")
        }
        let current = try Data(contentsOf: image)
        let expectedImage = (fault == .deniedStaging || fault == .cancelledAfterStaging) ? original : replacement
        let recorded = intended.withLock { $0 }
        guard current == expectedImage, (recorded != nil) == (fault != .deniedStaging) else {
            throw ProbeError("The live bytes or staging checkpoint differed from the expected outcome")
        }

        var recovery: Data?
        switch fault {
        case .deniedStaging:
            guard failure.publication == .notPublished,
                  case .io(_, let code) = failure.underlyingError as? XMPStoreError, [EACCES, EPERM].contains(code)
            else { throw failure }
        case .cancelledAfterStaging:
            guard failure.publication == .notPublished, failure.underlyingError is CancellationError else { throw failure }
        case .replacedBeforeExchange:
            guard failure.publication == .notPublished, failure.underlyingError as? XMPStoreError == .conflict else { throw failure }
        case .replacedAfterExchange:
            guard failure.publication == .uncertain, let recorded,
                  case .recoveryCopy(let recoveryURL) = failure.underlyingError as? XMPStoreError,
                  recoveryURL.deletingLastPathComponent().standardizedFileURL.path == folder.standardizedFileURL.path
            else { throw failure }
            recovery = try Data(contentsOf: recoveryURL)
            guard recovery == original else { throw ProbeError("The saved recovery copy differed from the displaced original") }
            let live = try await capture(in: folder)
            do {
                try await clean.verifyInterruptedImageProjection(projection, published: live.primary, expected: recorded, in: live)
                throw ProbeError("Interruption verification accepted the concurrent replacement as the staged write")
            } catch XMPStoreError.sourceChanged {}
        }
        let stages = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasPrefix(".frame-review-xmp-") }
        guard stages.count == (recovery == nil ? 0 : 1) else { throw ProbeError("Unexpected staging residue after the failure") }
        return Receipt(fixture: source.lastPathComponent, fault: fault.rawValue,
                       publication: failure.publication == .notPublished ? "notPublished" : "uncertain",
                       originalSHA256: digest(original), currentSHA256: digest(current), sidecarSHA256: digest(sidecar),
                       recoverySHA256: recovery.map(digest), stagedVersionRecorded: recorded != nil)
    }

    static func cancelAfterStaging(_ store: XMPStore, projection: CaptureMetadataProjection,
                                   selected: PhotoCapture, record: @escaping @Sendable (XMPVersion) throws -> Void) async throws {
        let reachedStage = OSAllocatedUnfairLock(initialState: false)
        let permit = DispatchSemaphore(value: 0)
        let worker = Task {
            try await store.applyCaptureProjection(projection, capture: selected, recordIntendedImageVersion: { version in
                try record(version)
                reachedStage.withLock { $0 = true }
                guard permit.wait(timeout: .now() + .seconds(10)) == .success else { throw ProbeError("Timed out waiting to cancel the staged write") }
            })
        }
        for _ in 0..<1_000 {
            if reachedStage.withLock({ $0 }) { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        worker.cancel()
        permit.signal()
        _ = try await worker.value
    }

    static func capture(in folder: URL) async throws -> PhotoCapture {
        for try await batch in PhotoLibrary.scan(folder) where batch.isComplete {
            if batch.captures.count == 1, let only = batch.captures.first { return only }
        }
        throw ProbeError("Expected one disposable capture")
    }

    static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
