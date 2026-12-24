import CryptoKit
import Foundation
import FrameReviewCore

@main
struct FixtureMatrix {
    static func main() async throws {
        var arguments = Array(CommandLine.arguments.dropFirst())
        let sidecarOnly = arguments.first == "--sidecar-only"
        if sidecarOnly { arguments.removeFirst() }
        guard arguments.count >= 2 else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        let scratch = arguments[0] == "--temporary-output"
            ? FileManager.default.temporaryDirectory.appendingPathComponent("frame-review-matrix-\(UUID())", isDirectory: true)
            : URL(fileURLWithPath: arguments[0], isDirectory: true)
        FileHandle.standardError.write(Data("Disposable outputs at \(scratch.path)\n".utf8))
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)
        let ingestRoot = scratch.appendingPathComponent("Ingest", isDirectory: true)
        try FileManager.default.createDirectory(at: ingestRoot, withIntermediateDirectories: false)
        let operations = try FileOperations(journalURL: scratch.appendingPathComponent("Matrix.sqlite"))
        let store = XMPStore()
        let pipeline = MediaPipeline()
        for (index, path) in arguments.dropFirst().enumerated() {
            let original = URL(fileURLWithPath: path)
            let folder = scratch.appendingPathComponent(String(index), isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            let image = folder.appendingPathComponent(original.lastPathComponent)
            try FileManager.default.copyItem(at: original, to: image)
            let originalSidecar = original.deletingPathExtension().appendingPathExtension("xmp")
            let copiedSidecar = image.deletingPathExtension().appendingPathExtension("xmp")
            let hasFixtureSidecar = FileManager.default.fileExists(atPath: originalSidecar.path)
            if hasFixtureSidecar { try FileManager.default.copyItem(at: originalSidecar, to: copiedSidecar) }
            var row: [String: Any] = ["fixture": original.lastPathComponent, "sha256Before": try digest(image)]
            if sidecarOnly { row["savePolicy"] = "sidecar" }
            let flat = try await scan(folder, recursive: false)
            row["discovery"] = flat?.primary.kind == .raw ? "raw" : flat == nil ? "absent" : "raster"
            row["ingestDiscovery"] = try await scan(folder, recursive: true) != nil
            if let capture = flat {
                await check(capture, store: store, pipeline: pipeline, hasFixtureSidecar: hasFixtureSidecar,
                            sidecarOnly: sidecarOnly, row: &row)
            }
            row["sha256After"] = try digest(image)
            if FileManager.default.fileExists(atPath: copiedSidecar.path) {
                row["sha256Sidecar"] = try digest(copiedSidecar)
            }
            if row["ingestDiscovery"] as? Bool == true {
                let target = ingestRoot.appendingPathComponent(String(index), isDirectory: true)
                do {
                    let files = try await verifyIngest(from: folder, to: target, using: operations)
                    row["verifiedIngest"] = files
                } catch {
                    row["ingestError"] = error.localizedDescription
                }
            }
            print(String(decoding: try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]), as: UTF8.self))
        }
    }

    private static func scan(_ folder: URL, recursive: Bool) async throws -> PhotoCapture? {
        for try await batch in PhotoLibrary.scan(folder, recursive: recursive) where batch.isComplete {
            return batch.captures.first
        }
        return nil
    }

    private static func digest(_ file: URL) throws -> String {
        try SHA256.hash(data: Data(contentsOf: file, options: .mappedIfSafe))
            .map { String(format: "%02x", $0) }.joined()
    }

    private static func verifyIngest(from source: URL, to target: URL, using operations: FileOperations) async throws -> [String: String] {
        guard let capture = try await scan(source, recursive: true) else { throw CocoaError(.fileReadNoSuchFile) }
        let originals = try Dictionary(uniqueKeysWithValues: capture.files.map { file in
            (file.url.lastPathComponent, try digest(file.url))
        })
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        let group = IngestGroup(files: capture.files.map(\.url), sourceRoot: source, reviewedCapture: capture)
        let preview = try await operations.previewIngest(groups: [group], primary: target)
        let accepted = try await operations.confirmIngest(preview)
        let completed = try await operations.run(jobID: accepted.id)
        guard completed.isComplete, completed.items.count == originals.count else {
            throw MatrixError.incompleteIngest
        }
        let published = try FileManager.default.contentsOfDirectory(at: target, includingPropertiesForKeys: nil)
        let readback = try Dictionary(uniqueKeysWithValues: published.map { file in
            (file.lastPathComponent, try digest(file))
        })
        guard readback == originals, try capture.files.allSatisfy({ file in
            try originals[file.url.lastPathComponent] == digest(file.url)
        }) else { throw MatrixError.ingestMismatch }
        return readback
    }

    private enum MatrixError: LocalizedError {
        case incompleteIngest
        case ingestMismatch
        case unexpectedSidecarOnlyProjection

        var errorDescription: String? {
            switch self {
            case .incompleteIngest: "Ingest did not complete every source file."
            case .ingestMismatch: "Ingest source and destination names or SHA-256 hashes differed."
            case .unexpectedSidecarOnlyProjection: "The sidecar-only save requested an image change."
            }
        }
    }

    // The human message may change with branding or localization. Test the reason itself.
    private static func recordRefusal(_ error: Error, in row: inout [String: Any]) {
        row["embeddingRefusal"] = error.localizedDescription
        let cause = (error as? MetadataProjectionWriteFailure)?.underlyingError ?? error
        guard let refusal = cause as? XMPStoreError else { return }
        let code: String
        switch refusal {
        case .unsupportedHDRJPEG: code = "unsupportedHDRJPEG"
        case .unsupportedNamedJPEGXMPSubject: code = "unsupportedNamedJPEGXMPSubject"
        case .unsupportedJPEG: code = "unsupportedJPEG"
        case .protectedJPEG: code = "protectedJPEG"
        case .malformedJPEG: code = "malformedJPEG"
        case .ambiguousJPEGXMP: code = "ambiguousJPEGXMP"
        case .invalidStandardJPEGXMP: code = "invalidStandardJPEGXMP"
        case .unindexedJPEGTrailingData: code = "unindexedJPEGTrailingData"
        case .multiPictureJPEGFixedOffsets: code = "multiPictureJPEGFixedOffsets"
        case .unsupportedLegacyIPTC("the JPEG character encoding"): code = "unsupportedIPTCEncoding"
        default: return
        }
        row["embeddingRefusalCode"] = code
    }

    private static func check(_ capture: PhotoCapture, store: XMPStore, pipeline: MediaPipeline,
                              hasFixtureSidecar: Bool, sidecarOnly: Bool, row: inout [String: Any]) async {
        let primary = capture.primary
        let raw = primary.kind == .raw
        if sidecarOnly, raw {
            row["rawEmbeddingFormat"] = MetadataEmbeddingFormat(image: primary)?.rawValue ?? "unavailable"
        }
        for (representation, pixels) in [(ReviewImageRepresentation.thumbnail, 384), (.fit, 1600), (.detail, 2048)]
            where representation != .detail || raw {
            let request = ReviewImageRequest(url: primary.url, revision: primary.revision, isRAW: raw,
                                             representation: representation, maximumPixelSize: pixels)
            do {
                let rendered = try await pipeline.image(for: request, priority: representation == .thumbnail ? .visible : .preview)
                row[representation.rawValue] = "\(rendered.source.rawValue) \(rendered.pixelWidth)×\(rendered.pixelHeight)"
            } catch {
                row[representation.rawValue] = error.localizedDescription
            }
        }
        do {
            let values = try await store.readEmbedded(primary.url)
            row["metadata"] = ["caption": values.caption as Any? ?? NSNull(), "keywords": values.keywords,
                               "rating": values.rating as Any? ?? NSNull()] as [String: Any]
        } catch {
            row["metadataError"] = error.localizedDescription
        }
        if let facts = await XMPStore.loadCameraFacts(for: primary.url) {
            let dimensions = facts.orientedPixelDimensions
            row["camera"] = ["make": facts.make ?? "", "model": facts.model ?? "",
                             "width": dimensions?.width as Any? ?? NSNull(),
                             "height": dimensions?.height as Any? ?? NSNull(),
                             "iso": facts.positiveISO as Any? ?? NSNull(),
                             "aperture": facts.aperture?.double as Any? ?? NSNull(),
                             "exposureSeconds": facts.exposureTime?.double as Any? ?? NSNull(),
                             "focalLengthMM": facts.focalLength?.double as Any? ?? NSNull()]
        }
        row["captureDate"] = PhotoLibrary.captureDateCreatedText(for: primary.url)
        if hasFixtureSidecar && !sidecarOnly {
            do {
                let before = try digest(capture.sidecar)
                let published = try await store.embedSavedMetadata(to: primary, capture: capture).image
                row["fixtureSidecar"] = try digest(capture.sidecar) == before
                row["embedding"] = published.revision != primary.revision
            } catch {
                recordRefusal(error, in: &row)
            }
            await pipeline.discardDecodedImages()
            return
        }
        let caption = "Frame Review compatibility receipt"
        let patch = XMPPatch(rating: .set(4), caption: .set(caption), keywords: .replace([]))
        func matchesEdit(_ values: XMPMetadata) -> Bool {
            values.rating == 4 && values.caption == caption && values.keywords.isEmpty
        }
        do {
            let policy: MetadataWritePolicy = sidecarOnly ? .sidecar : .sidecarRAWAndJPEG
            let plan: CaptureMetadataWritePlan
            do {
                plan = try await store.planCaptureWrite(patch, to: capture, policy: policy)
            } catch let refusal as XMPStoreError where !sidecarOnly && !raw && !hasFixtureSidecar {
                // Embedding can be refused before the sidecar is written. Record that
                // result first and test a separate, explicitly sidecar-only command.
                guard try digest(primary.url) == row["sha256Before"] as? String,
                      !FileManager.default.fileExists(atPath: capture.sidecar.path) else {
                    throw refusal
                }
                recordRefusal(refusal, in: &row)
                row["refusedBeforePublication"] = true
                plan = try await store.planCaptureWrite(patch, to: capture, policy: .sidecar)
            }
            let saved = try await store.applyCaptureSidecar(plan)
            let sidecar = try await store.read(capture.sidecar)
            row["sidecar"] = matchesEdit(sidecar.metadata)
            if sidecarOnly || row["refusedBeforePublication"] != nil, !saved.projections.isEmpty { throw MatrixError.unexpectedSidecarOnlyProjection }
            if let projection = saved.projections.first {
                do {
                    let updated = try await store.applyCaptureProjection(projection, capture: capture)
                    let values = try await store.readEmbedded(updated.url)
                    row["embedding"] = updated.revision != primary.revision && matchesEdit(values)
                } catch {
                    recordRefusal(error, in: &row)
                }
            } else if row["embeddingRefusal"] == nil {
                row["embedding"] = "sidecar only"
            }
        } catch {
            row["saveError"] = error.localizedDescription
        }
        await pipeline.discardDecodedImages()
    }
}
