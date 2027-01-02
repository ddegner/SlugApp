import Foundation
import Synchronization
import SlugWire
import FrameReviewMetadata
import CSlugPlatform
#if os(macOS)
import ImageIO
import UniformTypeIdentifiers
#endif

/// The first contact sheet needs only metadata ranges, even for a 60 MB camera original.
struct HeaderInput: RandomAccessByteSource {
    let file: FileHandle
    let length: UInt64
    func read(_ bounds: Range<UInt64>) throws -> Data {
        guard bounds.upperBound <= length, bounds.count <= 16 << 20 else { throw XMPStoreError.tooLarge }
        try file.seek(toOffset: bounds.lowerBound)
        let data = try file.read(upToCount: bounds.count) ?? Data()
        guard data.count == bounds.count else { throw XMPStoreError.sourceChanged }
        return data
    }
}

struct StoredMetadataHeader {
    let packet: XMPPacket
    let legacy: XMPMetadata
    let creators: [String]
    let hasUnreadableIPTC: Bool
}

extension DirectoryReading {
    func camera(_ photo: RemotePhoto, preferJPEG: Bool) throws -> RemoteCameraFacts {
        guard let primary = photo.files.first else { throw XMPStoreError.sourceChanged }
        let paired = photo.files.first { $0.kind == .raster && MediaFileKind.isJPEGExtension($0.suffix) }
        let item = preferJPEG && primary.kind == .raw ? paired ?? primary : primary
        let source = HeaderInput(file: try openFile(item), length: UInt64(item.bytes))
        // Missing or malformed EXIF leaves individual keys unknown. A stale listing invalidates the entire row.
        let facts = (try? RemoteCameraFacts.read(source, suffix: item.suffix)) ?? RemoteCameraFacts()
        guard try info(item.name)?.revision == item.revision else { throw XMPStoreError.sourceChanged }
        return facts
    }

    func header(_ item: RemoteFile, importing: Bool = false) throws -> StoredMetadataHeader? {
        // A paired JPEG import can write just a sidecar beside a TIFF-based
        // RAW even when the worker has no safe embedding writer for that RAW.
        guard ["arw", "dng", "nef", "tif", "tiff", "cr3"].contains(item.suffix)
                || (importing && item.kind == .raw) || MediaFileKind.isJPEGExtension(item.suffix) else { return nil }
        let input = HeaderInput(file: try openFile(item), length: UInt64(item.bytes))
        let packet: XMPPacket
        var legacy = XMPMetadata()
        var byline = [String]()
        var hasUnreadableIPTC = false
        if item.suffix == "cr3" {
            let boxes = try MetadataBoxes.readBoxes(in: 0..<input.length, reading: input.read)
            guard let first = boxes.first, first.type == MetadataBoxes.code("ftyp"),
                  first.payload.count >= 4,
                  try input.read(first.payload.prefix(4)) == Data("crx ".utf8) else { throw XMPStoreError.invalidPacket }
            let packets = boxes.filter { $0.userType == MetadataBoxes.adobeXMPID }
            guard packets.count <= 1 else { throw XMPStoreError.invalidPacket }
            packet = try XMPPacket(packets.first.map { try input.read($0.payload) })
        } else if !MediaFileKind.isJPEGExtension(item.suffix) {
            // An editor can relocate IFD0 in an ARW. Only embedding needs the
            // qualified camera layout. A zero-filled Sony slot has no XMP yet.
            let bytes = try TIFFEditorial.read(input, credentials: false, allowsOlympusMagic: item.suffix == "orf").packet
            if item.suffix == "arw", let bytes, SonyARWXMPLayout.isReservedPacket(bytes) {
                packet = try XMPPacket(nil)
            } else {
                packet = try XMPPacket(bytes, readingDNG: item.suffix == "dng")
            }
        } else {
            guard let header = try JPEGXMPLayout.readHeaderMetadata(input, includesAllLegacyFields: true,
                usesAuthoritativeLegacyFields: true, preservesSupplementalCategoryPositions: true,
                requiresUnambiguousMetadata: true, forReview: !importing) else { return nil }
            if importing {
                guard !header.hasUnreadableLegacyMetadata, header.legacyUnreadableDatasets.isEmpty else {
                    throw XMPStoreError.unsupportedJPEG
                }
                packet = try XMPPacket(header.packet, jpegSubjectPolicy: MetadataRenderer.jpegEmbeddingSubjectPolicy(.current))
                if try packet.referencesExtendedJPEGPacket() { return nil }
            } else if let bytes = header.packet {
                guard let review = try XMPPacket.jpegReviewPacket(bytes) else { return nil }
                packet = review
            } else {
                packet = try XMPPacket(nil)
            }
            legacy = header.legacy
            byline = header.legacyCreators
            hasUnreadableIPTC = header.hasUnreadableLegacyMetadata
        }
        guard try info(item.name)?.revision == item.revision else { throw XMPStoreError.sourceChanged }
        return StoredMetadataHeader(packet: packet, legacy: legacy, creators: byline, hasUnreadableIPTC: hasUnreadableIPTC)
    }

    func tinyThumbnail(_ item: RemoteFile) throws -> CameraThumbnail? {
        guard item.kind == .raster, item.bytes > 0, item.bytes <= SlugWire.maximumPreviewSourceBytes else { return nil }
        let source = HeaderInput(file: try openFile(item), length: UInt64(item.bytes))
        let tiny = try CameraThumbnail.read(source, suffix: item.suffix)
        guard try info(item.name)?.revision == item.revision else { return nil }
        return tiny
    }

    func preview(_ candidates: [RemoteFile], size rendition: ServerPreviewSize, heavy: borrowing Mutex<Void>) -> Data? {
        let size = rendition.rawValue
        let quality = rendition.isThumbnail ? 78 : 88
        for file in candidates where file.bytes > 0 && file.bytes <= SlugWire.maximumPreviewSourceBytes {
            // Share the two preview slots for small camera images. Keep
            // large inputs, full HIF previews and RAW fallback serialized.
            #if os(Linux)
            if file.suffix == "hif", let handle = try? openFile(file) {
                let source = HeaderInput(file: handle, length: UInt64(file.bytes))
                if let camera = try? CameraHeader.read(source, suffix: file.suffix),
                   camera.make == "SONY", camera.model == "ILCE-7RM5" {
                    func render(_ header: Data) -> Data? {
                        let image = encodedPreview { output, count in
                            header.withUnsafeBytes {
                                slug_hif_preview(handle.fileDescriptor, file.bytes, $0.baseAddress, $0.count,
                                                 Int32(size), Int32(quality), output, count)
                            }
                        }
                        guard (try? info(file.name)?.revision) == file.revision else { return nil }
                        return image
                    }
                    if rendition != .largeFit, let header = try? HEIFCaptureMetadata.sonyPreviewHeader(in: source),
                       let image = render(header) { return image }
                    if let image = heavy.withLock({ _ in render(Data()) }) { return image }
                }
            }
            let hifTile = false // Only a validated linked preview may overlap on Linux.
            #else
            let hifTile = rendition.isThumbnail && file.suffix == "hif"
            #endif
            let canOverlap = file.bytes <= 32 << 20 && (hifTile || MediaFileKind.isJPEGExtension(file.suffix))
            let image = canOverlap ? renderFile(file) : heavy.withLock { _ in renderFile(file) }
            if let image { return image }
        }
        return nil

        func renderFile(_ file: RemoteFile) -> Data? {
            guard let input = try? contents(file, limit: SlugWire.maximumPreviewSourceBytes) else { return nil }
            #if os(macOS)
            // A byte stream loses the extension that ImageIO uses to select
            // its RAW reader. Sony ARW can otherwise appear as a zero-frame TIFF.
            var hint: CFDictionary?
            if file.kind == .raw, let type = UTType(filenameExtension: file.suffix) {
                hint = [kCGImageSourceTypeIdentifierHint: type.identifier] as CFDictionary
            }
            let output = NSMutableData()
            guard let source = CGImageSourceCreateWithData(input as CFData, hint),
                  let image = CameraImageIO.render(source, index: CGImageSourceGetPrimaryImageIndex(source),
                                                  isRAW: file.kind == .raw, maximum: size, developMissingRAW: true),
                  file.suffix != "hif" || image.dataProvider?.data != nil,
                  let destination = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil)
            else { return nil }
            CGImageDestinationAddImage(destination, image,
                [kCGImageDestinationLossyCompressionQuality: Double(quality) / 100] as CFDictionary)
            if CGImageDestinationFinalize(destination) { return output as Data }
            #else
            func render(_ range: Range<Int>, orientation: Int = 0) -> Data? {
                encodedPreview { output, count in
                    input.withUnsafeBytes { bytes in
                        slug_preview(bytes.baseAddress?.advanced(by: range.lowerBound), range.count,
                                     file.kind == .raw ? 1 : 0, Int32(orientation), Int32(size), Int32(quality), output, count)
                    }
                }
            }
            if let image = render(input.indices) { return image }
            if file.suffix == "arw", let jpeg = SonyARWXMPLayout.cameraJPEG(in: input),
               let image = render(jpeg.range, orientation: jpeg.orientation) { return image }
            #endif
            return nil
        }
    }

    #if os(Linux)
    private func encodedPreview(_ render: (UnsafeMutablePointer<UnsafeMutableRawPointer?>, UnsafeMutablePointer<Int>) -> Int32) -> Data? {
        var output: UnsafeMutableRawPointer?
        var count = 0
        let status = render(&output, &count)
        defer { if let output { slug_free(output) } }
        guard status == 0, let output, (1...8 << 20).contains(count) else { return nil }
        return Data(bytes: output, count: count)
    }
    #endif

    fileprivate func parsed(_ item: RemoteFile, bytes: Data) throws -> (XMPPacket, ImageXMPLayout?) {
        if item.kind == .xmp { return (try XMPPacket(bytes), nil) }
        guard let format = MetadataEmbeddingFormat(fileExtension: item.suffix, kind: item.kind) else {
            throw RemoteError("No supported metadata reader for \(item.name).")
        }
        let (_, packet, layout) = try MetadataRenderer.parse(bytes, fileExtension: item.suffix,
            kind: MetadataImageKind(format), readerVersion: .current, checksManifestReferences: true)
        return (packet, layout)
    }

    func sidecarReason(_ item: RemoteFile) throws -> MetadataWritePolicy.SidecarReason? {
        try MetadataWritePolicy.sidecarReason(kind: item.kind, suffix: item.suffix, bytes: item.bytes) {
            if try hasManifest(item.name) { return true }
            let source = HeaderInput(file: try openFile(item), length: UInt64(item.bytes))
            return (try? TIFFEditorial.read(source, credentials: true).protected) == true
        }
    }

    fileprivate func fields(_ photo: RemotePhoto, order: [String], replacements: [String: Data],
                        reason: MetadataWritePolicy.SidecarReason?) throws -> RemoteFields {
        var fields = RemoteFields()
        fields.creators = []
        fields.hasCrop = false
        guard let priority = MetadataReadOrder(wire: order) else { throw RemoteError("Unknown read order.") }
        var members = photo.files
        if reason == .contentCredentials {
            members.removeAll { $0.kind == .xmp && !CaptureGroup.ownsSidecar($0, reason: reason) }
        }
        if let name = replacements.keys.first(where: { $0.lowercased().hasSuffix(".xmp") }),
           !members.contains(where: { $0.name == name }) {
            members.append(RemoteFile(name: name, kind: .xmp, revision: "", bytes: 0, modified: .distantPast))
        }
        var layers = [(XMPPacket, XMPSnapshot)]()
        var marks = [ReviewMarks]()
        for source in priority.resolved(requiresSidecar: reason != nil).sources.reversed() {
            let kind: MediaFileKind = switch source {
            case .sidecar: .xmp
            case .developedImage: .raster
            case .raw: .raw
            }
            guard let item = members.first(where: { $0.kind == kind }) else { continue }
            if kind != .xmp, MetadataEmbeddingFormat(fileExtension: item.suffix, kind: kind) == nil {
                fields.hasCrop = nil
                continue
            }
            do {
                let packet: XMPPacket
                if replacements[item.name] == nil, let stored = try header(item) {
                    packet = stored.packet
                    if stored.hasUnreadableIPTC {
                        guard replacements.isEmpty else { throw XMPStoreError.unsupportedJPEG }
                        fields.problem = "Could not read legacy IPTC in \(item.name)."
                    }
                    let legacy = stored.legacy
                    let fallback = try XMPPacket(nil)
                    let inherited = XMPSnapshot(metadata: legacy, version: .missing,
                                                hasExplicitKeywords: !legacy.keywords.isEmpty, hasExplicitLabel: legacy.label != nil)
                    layers.insert((fallback, inherited), at: 0)
                    marks.insert(ReviewMarks(rating: legacy.rating.map(XMPPacket.ImageRating.whole),
                                             label: legacy.label), at: 0)
                    if !stored.creators.isEmpty { fields.creators = stored.creators }
                } else {
                    let bytes = try replacements[item.name] ?? contents(item, limit: kind == .xmp ? 16 << 20 : 512 << 20)
                    packet = try parsed(item, bytes: bytes).0
                }
                // Overlay from lowest to highest priority. A malformed crop is
                // unknown and must not make unrelated caption fields unreadable.
                do {
                    if let crop = try packet.cropState() { fields.hasCrop = crop }
                } catch { fields.hasCrop = nil }
                let (snapshot, problem) = try packet.reviewSnapshot(version: .missing)
                if let problem {
                    if !replacements.isEmpty { throw problem }
                    fields.problem = "Could not read all metadata in \(item.name)."
                }
                layers.insert((packet, snapshot), at: 0)
                marks.insert(try ReviewMarks(packet, allowPartial: true), at: 0)
                if packet.owns(.creator) { fields.creators = try? packet.editorialCreators() }
            } catch {
                fields.hasCrop = nil
                if kind == .xmp || replacements[item.name] != nil { throw error }
                if reason != nil { continue }
                fields.problem = "Could not read embedded metadata in \(item.name)."
                marks.insert(ReviewMarks(blocksLabelFallback: true, blocksRatingFallback: true,
                                         blocksTagFallback: true), at: 0)
            }
        }
        var resolved = ReviewMarks()
        for mark in marks { resolved.inherit(mark) }
        fields.values = MetadataRules.orderedValues(layers)
        resolved.apply(to: &fields.values)
        fields.tagged = resolved.tagged
        if !resolved.blocksLabelFallback { fields.fallbackLabel = resolved.classLabel }
        let unreadable = resolved.result.unreadable
        if fields.problem != nil || !unreadable.isEmpty { fields.unreadable = unreadable }
        return fields
    }

    func read(_ photo: RemotePhoto, order: [String]) throws -> RemoteFields {
        guard let primary = photo.files.first else { throw XMPStoreError.invalidLocation }
        return try fields(photo, order: order, replacements: [:], reason: sidecarReason(primary))
    }

}

extension Directory {
    struct Change {
        let name: String
        let file: RemoteFile?
        let before: Data?
        let after: Data?
        var restoresRevision: String? = nil
        var verify: (Data) throws -> Void = { _ in }
    }

    // Render every requested destination before publishing the first one.
    func changes(_ photo: RemotePhoto, policy: MetadataWritePolicy, patch: XMPPatch, order: [String],
                 pasteCreators: [String]? = nil) throws -> [Change] {
        let literal = MetadataRules.captureClears(in: patch)
        if let pasteCreators {
            guard patch.creator == .unchanged, pasteCreators.allSatisfy({ !$0.isEmpty }) else {
                throw XMPStoreError.invalidPacket
            }
        }
        let recipe = MetadataProjectionRecipe(patch: literal, creatorSequence: pasteCreators, readerVersion: .current)
        return try changes(photo, policy: policy, recipe: recipe, order: order, importing: false)
    }

    private func changes(_ photo: RemotePhoto, policy: MetadataWritePolicy, recipe: MetadataProjectionRecipe,
                         order: [String], importing: Bool) throws -> [Change] {
        guard !photo.ambiguous, let primary = photo.files.first, primary.kind.isImage else { throw XMPStoreError.sourceChanged }
        try MetadataRules.validateLiteralRecipe(recipe)
        guard !recipe.isEmpty else { return [] }
        let savedFields = importing || recipe.creatorSequence != nil
            ? SavedEmbeddingFields(fractionalRating: recipe.fractionalRating, creatorSequence: recipe.creatorSequence,
                                   localized: recipe.localized ?? []) : nil
        let reason = try sidecarReason(primary)
        guard let priority = MetadataReadOrder(wire: order) else { throw RemoteError("Unknown read order.") }
        let plan = MetadataDestinations(primary: primary, files: photo.files, reason: reason, policy: policy,
                                        order: priority, sidecarIsCurrent: true)
        try plan.validate()
        let xmp = plan.sidecar
        let sidecar = try xmp.map { try contents($0, limit: 16 << 20) }
        let sidePacket = try XMPPacket(sidecar)
        let resolved = plan.policy
        var edits = [Change]()
        var expected = [XMPMetadata]()
        if resolved.writesSidecar {
            let name = plan.sidecarName
            guard SlugWire.isLeaf(name), CaptureGroup.canOwn(name, primary: primary),
                  try info(name)?.revision == xmp?.revision else { throw XMPStoreError.invalidLocation }
            let before = try sidePacket.snapshot(version: .missing)
            let replacement = try MetadataRenderer.replacementPacket(
                recipe.patch, packet: sidePacket, before: before, fractionalRating: recipe.fractionalRating,
                creatorSequence: recipe.creatorSequence, localized: recipe.localized ?? [], preservesKeywordEntries: importing)
            if let replacement {
                edits.append(Change(name: name, file: xmp, before: sidecar, after: replacement.data))
            }
            // The renderer verified this snapshot against the serialized bytes. A newly
            // created xml:lang node may not resolve in the mutable FoundationXML tree.
            expected.append((replacement?.snapshot ?? before).metadata)
        }
        for item in plan.images {
            guard let format = MetadataEmbeddingFormat(fileExtension: item.suffix, kind: item.kind) else {
                throw RemoteError("This \(MetadataReadOrder.Source.raw.title) file format does not support embedding.")
            }
            let output = try imageChange(item, format: format, patch: recipe.patch,
                                         fields: savedFields, preservingKeywords: importing)
            expected.append(output.metadata)
            if let change = output.change { edits.append(change) }
        }
        guard !expected.isEmpty else {
            throw RemoteError("This photo has no selected destination. Select \(MetadataReadOrder.Source.sidecar.title) in Metadata settings.")
        }
        let outputs = Dictionary(uniqueKeysWithValues: edits.compactMap { change in change.after.map { (change.name, $0) } })
        // Verify the requested files. A value in an unselected file controls
        // display only. Reviewed imports still include their source JPEG.
        let destinations = plan.images + (resolved.writesSidecar ? [xmp].compactMap { $0 } : [])
        let verification = importing ? photo : RemotePhoto(id: photo.id, files: destinations, ambiguous: false)
        let effective = try fields(verification, order: plan.order.wire, replacements: outputs, reason: reason)
        if let creators = recipe.creatorSequence, effective.creators != creators {
            throw XMPStoreError.sidecarOverridesEmbeddedMetadata
        }
        for values in expected {
            try MetadataRules.verifyEffectiveEmbedding(recipe, embedded: values, effective: effective.values)
        }
        return edits
    }
}

extension Directory {
    private func imageChange(_ item: RemoteFile, format: MetadataEmbeddingFormat, patch: XMPPatch,
                             fields: SavedEmbeddingFields?, preservingKeywords: Bool) throws
        -> (metadata: XMPMetadata, change: Change?) {
        let kind = MetadataImageKind(format)
        if try hasManifest(item.name) { throw kind.protectedFileError }
        let data = try contents(item, limit: min(kind.limit, 512 << 20))
        let (packet, layout) = try parsed(item, bytes: data)
        guard let layout else { throw XMPStoreError.invalidLocation }
        let rendered = try MetadataRenderer.renderImageXMP(patch, data: data, packet: packet, layout: layout,
            before: packet.snapshot(version: .missing, forEmbedding: true), kind: kind, inheritsJPEGCreators: true,
            savedFields: fields, metadataReaderVersion: .current, preservesKeywordEntries: preservingKeywords)
        let expected = try rendered.packet.snapshot(version: .missing).metadata
        guard let updated = rendered.data, updated != data else { return (expected, nil) }
        let check = MetadataRenderer.stagedVerification(layout: layout, kind: kind, original: data,
            packet: rendered.packet, verifiesStagedJPEG: rendered.verifiesStagedJPEG,
            fileExtension: item.suffix, readerVersion: .current)
        return (expected, Change(name: item.name, file: item, before: data, after: updated, verify: check ?? { _ in }))
    }

    /// Manual embedding projects the owned sidecar into just the chosen
    /// member. The sidecar and every other image remain sources.
    func embedSaved(_ photo: RemotePhoto, format: MetadataEmbeddingFormat) throws -> [Change] {
        guard !photo.ambiguous, let image = photo.files.first(where: {
            MetadataEmbeddingFormat(fileExtension: $0.suffix, kind: $0.kind) == format
        }) else { throw XMPStoreError.invalidLocation }
        guard let xmp = photo.files.first(where: { $0.kind == .xmp }),
              let (patch, fields) = try MetadataRenderer.savedEmbedding(contents(xmp, limit: 16 << 20)) else { return [] }
        let output = try imageChange(image, format: format, patch: patch, fields: fields, preservingKeywords: true)
        return output.change.map { [$0] } ?? []
    }

    func pairedJPEGImport(_ photo: RemotePhoto, options: RemoteJPEGImport) throws
        -> (changes: [PairedJPEGMetadataChange], edits: [Change]) {
        guard !photo.ambiguous, let primary = photo.files.first, primary.kind == .raw,
              let jpeg = photo.files.first(where: { $0.kind == .raster && MediaFileKind.isJPEGExtension($0.suffix) }),
              let priority = MetadataReadOrder(wire: options.order) else { throw XMPStoreError.invalidLocation }
        guard options.policy.writesSidecar || options.policy.embedsRAW else {
            throw RemoteError(PairedJPEGMetadataImportMode.destinationWarning)
        }
        guard let imported = try header(jpeg, importing: true) else { throw XMPStoreError.unsupportedJPEG }
        let (source, legacy, byline) = (imported.packet, imported.legacy, imported.creators)
        let stored = try source.metadata(normalizesEmptyLabel: false, forEmbedding: true)
        let creators = try (source.editorialCreators() ?? byline).filter { !$0.isEmpty }
        let sidecar = try photo.files.first { $0.kind == .xmp }.map { try contents($0, limit: 16 << 20) }
        let destination = try XMPPacket(sidecar)
        guard let rawPacket = try header(primary, importing: true)?.packet else {
            throw RemoteError("Cannot read metadata from the \(MetadataReadOrder.Source.raw.title) file \(primary.name).")
        }
        let raw = try rawPacket.snapshot(version: .missing)
        let label = try ReviewMarks(rawPacket, rating: false, tag: false, allowPartial: true).portableLabel
        let policy = MetadataWritePolicy(embedsDevelopedImage: false, embedsRAW: options.policy.embedsRAW,
                                         writesSidecar: options.policy.writesSidecar)
        let embedsRAW = policy.requestsProjection(of: .raw, extension: primary.suffix)
        let (recipe, differences) = try MetadataRules.pairedJPEGImport(
            options.mode, source: source, stored: stored, legacy: legacy, imageCreators: creators,
            destination: destination, sidecar: destination.snapshot(version: .missing), rawPacket: rawPacket,
            raw: raw, rawValues: raw.metadata, portableLabel: label,
            rawFirst: priority.sources.first { $0 != .developedImage } == .raw,
            writesSidecar: policy.writesSidecar, embedsRAW: embedsRAW
        )
        // The JPEG supplies the reviewed values without becoming a destination.
        try MetadataRules.validatePriority(
            recipe, order: priority, primaryExtension: primary.suffix,
            image: { $0 == .raw ? primary.name : jpeg.name },
            targets: embedsRAW ? [primary.name, jpeg.name] : [jpeg.name], writesSidecar: policy.writesSidecar,
            sidecar: { destination }, embedded: { _ in (rawPacket, raw.metadata) }
        )
        let edits = try changes(photo, policy: policy, recipe: recipe, order: options.order, importing: true)
        return (differences, edits)
    }
}
