import CryptoKit
import Foundation
import FrameReviewCore

/// Run against one writable-format JPEG followed by RAW originals, including sidecar-only formats.
/// Every operation uses a new disposable capture. Originals are read only.
@main
struct MetadataModeMatrix {
    enum Failure: Error { case arguments, missingCapture, wrongPlan, wrongReadback, changedBystander }

    static func main() async throws {
        let inputs = CommandLine.arguments.dropFirst().map { URL(filePath: $0) }
        guard let jpeg = inputs.first, PhotoFile.Kind.isJPEGExtension(jpeg.pathExtension), inputs.count > 1,
              inputs.dropFirst().allSatisfy({ PhotoFile.Kind.from(extension: $0.pathExtension) == .raw }),
              MetadataWritePolicy.allCases.count == 7 else { throw Failure.arguments }
        let hashes = try inputs.map(digest)
        for files in [[jpeg]] + inputs.dropFirst().flatMap({ [[$0], [$0, jpeg]] }) {
            for policy in MetadataWritePolicy.allCases {
                let outcome = try await check(files, policy: policy)
                print(files.map(\.pathExtension).joined(separator: "+"), policy.rawValue, outcome)
            }
        }
        guard try inputs.map(digest) == hashes else { throw Failure.changedBystander }
    }

    private static func digest(_ url: URL) throws -> String {
        SHA256.hash(data: try Data(contentsOf: url, options: .mappedIfSafe)).map { String(format: "%02x", $0) }.joined()
    }

    private static func check(_ originals: [URL], policy: MetadataWritePolicy) async throws -> String {
        let manager = FileManager.default
        let folder = manager.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try manager.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: folder) }
        for original in originals {
            try manager.copyItem(at: original, to: folder.appending(path: "Frame." + original.pathExtension))
        }
        let sidecar = folder.appending(path: "Frame.xmp")
        let store = XMPStore()
        let title = "Projection check"
        let patch = XMPPatch(headline: .set(title))
        let seed = Data("""
            <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
            <rdf:Description rdf:about="" xmlns:photoshop="http://ns.adobe.com/photoshop/1.0/" photoshop:Credit="Untouched"/>
            </rdf:RDF>
            """.utf8)
        try seed.write(to: sidecar)
        for try await scan in PhotoLibrary.scan(folder) where scan.isComplete {
            guard scan.captures.count == 1, let capture = scan.captures.first,
                  capture.isPair == (originals.count == 2) else { throw Failure.missingCapture }
            let requested = capture.files.filter {
                ($0.kind == .raw && policy.embedsRAW) || ($0.kind == .raster && policy.embedsJPEG)
            }.sorted { $0.kind == .raw && $1.kind == .raster }
            let targets = requested.filter { MetadataEmbeddingFormat(image: $0) != nil }
            let unsupported = !policy.writesSidecar && targets.count != requested.count
            let noDestination = !policy.writesSidecar && requested.isEmpty
            let plan: CaptureMetadataWritePlan
            do {
                plan = try await store.planCaptureWrite(patch, to: capture, policy: policy, readOrder: .sidecarJPEGRAW)
            } catch XMPStoreError.requiresAuthoritativeEmbedding where noDestination,
                    XMPStoreError.unsupportedMetadataProjection where unsupported {
                guard try Data(contentsOf: sidecar) == seed else { throw Failure.changedBystander }
                for input in originals {
                    guard try digest(input) == digest(folder.appending(path: "Frame." + input.pathExtension)) else {
                        throw Failure.changedBystander
                    }
                }
                return "refused"
            }
            guard !noDestination && !unsupported else { throw Failure.wrongPlan }
            try await store.validate(plan)
            let projections: [CaptureMetadataProjection]
            switch plan.mode {
            case .sidecar where policy.writesSidecar:
                projections = try await store.applyCaptureSidecar(plan).projections
            case .embedImages(let images) where !policy.writesSidecar:
                projections = images
            default: throw Failure.wrongPlan
            }
            guard projections.map(\.image) == targets else { throw Failure.wrongPlan }
            var current = capture
            for image in projections {
                let replacement = try await store.applyCaptureProjection(image, capture: current)
                current = current.replacingFile(image.image, with: replacement)
                guard try await store.readEmbedded(replacement.url).headline == title else { throw Failure.wrongReadback }
            }
            if !policy.writesSidecar {
                guard try Data(contentsOf: sidecar) == seed,
                      try await store.readVerifiedImageOnlySave(plan, capture: current, original: capture)
                        .snapshot.metadata.headline == title else { throw Failure.wrongReadback }
            }
            let saved = try await store.read(sidecar)
            guard saved.metadata.credit == "Untouched", saved.metadata.headline == (policy.writesSidecar ? title : nil)
            else { throw Failure.wrongReadback }
            for file in capture.files where file.kind.isImage && !targets.contains(file) {
                guard let original = originals.first(where: { $0.pathExtension == file.url.pathExtension }),
                      try digest(original) == digest(file.url) else { throw Failure.changedBystander }
            }
            return try ([sidecar] + targets.map(\.url)).map(digest).joined(separator: " ")
        }
        throw Failure.missingCapture
    }
}
