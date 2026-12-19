import Foundation

package enum MetadataImageKind: Codable, Equatable, Sendable {
    case sidecar
    case jpeg
    case dng
    case arw
    case cr3
    case nef
    case qualifiedRAW(QualifiedRAWXMPLayout.Format)

    package init(_ format: MetadataEmbeddingFormat) {
        self = switch format {
        case .jpeg: .jpeg
        case .dng: .dng
        case .arw: .arw
        case .cr3: .cr3
        case .nef: .nef
        case .cr2: .qualifiedRAW(.cr2)
        case .orf: .qualifiedRAW(.orf)
        case .pef: .qualifiedRAW(.pef)
        }
    }

    package var writesRAWPacket: Bool { imageKind == .raw }

    package var imageKind: MediaFileKind? {
        switch self {
        case .sidecar: nil
        case .jpeg: .raster
        case .dng, .arw, .cr3, .nef, .qualifiedRAW: .raw
        }
    }

    package var formatError: XMPStoreError {
        switch self {
        case .sidecar: .invalidLocation
        case .jpeg: .unsupportedJPEG
        case .dng: .unsupportedDNG
        case .arw: .unsupportedARW
        case .cr3: .unsupportedCR3
        case .nef: .unsupportedNEF
        case .qualifiedRAW(let format): format.unsupported
        }
    }

    package var limit: Int {
        switch self {
        case .sidecar: 16 * 1024 * 1024
        case .jpeg: JPEGXMPLayout.fileLimit
        case .dng: DNGXMPLayout.fileLimit
        case .arw: SonyARWXMPLayout.fileLimit
        case .cr3: TIFFXMPDirectory.fileLimit
        case .nef: NikonRAWXMPLayout.fileLimit
        case .qualifiedRAW: QualifiedRAWXMPLayout.fileLimit
        }
    }

    package var sizeError: XMPStoreError {
        switch self {
        case .sidecar: .tooLarge
        case .jpeg: .jpegTooLarge
        case .dng: .dngTooLarge
        case .arw: .arwTooLarge
        case .cr3: .cr3TooLarge
        case .nef: .nefTooLarge
        case .qualifiedRAW(let format): format.fileTooLarge
        }
    }
}

package enum ImageXMPLayout {
    case jpeg(JPEGXMPLayout)
    case dng(DNGXMPLayout)
    case arw(SonyARWXMPLayout)
    case cr3(CanonRAWXMPLayout)
    case nef(NikonRAWXMPLayout)
    case qualifiedRAW(QualifiedRAWXMPLayout)

    var fixedPacketRange: Range<Int>? {
        switch self {
        case .cr3(let layout): layout.packetRange
        case .nef(let layout): layout.packetRange
        default: nil
        }
    }
}

package struct SavedEmbeddingFields {
    package let fractionalRating: String?
    package let creatorSequence: [String]?
    package let localized: [SavedLanguageProperty]
    package init(fractionalRating: String?, creatorSequence: [String]?, localized: [SavedLanguageProperty]) {
        self.fractionalRating = fractionalRating
        self.creatorSequence = creatorSequence
        self.localized = localized
    }
}

/// Shared rendering and verification for in-place saves and transfers.
package enum MetadataRenderer {
    package static func parse(
        _ data: Data, fileExtension: String, kind: MetadataImageKind,
        readerVersion: ImageMetadataReaderVersion, checksManifestReferences: Bool
    ) throws -> (Data, XMPPacket, ImageXMPLayout) {
        let layout: ImageXMPLayout
        let embeddedPacket: Data?
        switch kind {
        case .jpeg:
            guard MediaFileKind.isJPEGExtension(fileExtension) else { throw XMPStoreError.unsupportedJPEG }
            let jpeg = try JPEGXMPLayout(data)
            layout = .jpeg(jpeg)
            embeddedPacket = jpeg.packet(in: data)
        case .dng:
            let dng = try DNGXMPLayout(data)
            layout = .dng(dng)
            embeddedPacket = dng.packet(in: data)
        case .arw:
            let arw = try SonyARWXMPLayout(data)
            layout = .arw(arw)
            embeddedPacket = arw.packet(in: data)
        case .cr3:
            let cr3 = try CanonRAWXMPLayout(data)
            layout = .cr3(cr3)
            embeddedPacket = cr3.packet(in: data)
        case .nef:
            let nef = try NikonRAWXMPLayout(data)
            layout = .nef(nef)
            embeddedPacket = nef.packet(in: data)
        case .qualifiedRAW(let format):
            let raw = try QualifiedRAWXMPLayout(data, as: format)
            layout = .qualifiedRAW(raw)
            embeddedPacket = raw.packet(in: data)
        case .sidecar:
            throw XMPStoreError.invalidLocation
        }
        let packet = try imageXMPPacket(embeddedPacket, layout: layout, kind: kind, readerVersion: readerVersion,
                                        checksManifestReferences: checksManifestReferences)
        return (data, packet, layout)
    }

    package static func readsNamedJPEGSubjects(_ version: ImageMetadataReaderVersion) -> Bool {
        version == .current && JPEGXMPLayout.QualifiedWrites.enabled.contains(.namedFixedPositionMPF)
    }

    package static func replacingFirstJPEGCreator(_ change: XMPChange<String>, in authors: [String]) throws -> [String]? {
        guard authors.count > 1, authors.allSatisfy({ !$0.isEmpty && $0.unicodeScalars.allSatisfy(XMPPacket.isXMLCharacter) }) else {
            return nil
        }
        guard case .set(let first) = change, !first.isEmpty else {
            throw XMPStoreError.unsupportedLegacyIPTC("creator")
        }
        guard first.unicodeScalars.allSatisfy(XMPPacket.isXMLCharacter) else { throw XMPStoreError.invalidText }
        return [first] + authors.dropFirst()
    }

    package static func imageXMPPacket(
        _ embeddedPacket: Data?, layout: ImageXMPLayout, kind: MetadataImageKind,
        readerVersion: ImageMetadataReaderVersion, checksManifestReferences: Bool
    ) throws -> XMPPacket {
        let packet: XMPPacket
        let subjectPolicy: XMPPacket.JPEGSubjectPolicy
        if case .jpeg = layout {
            subjectPolicy = MetadataRenderer.readsNamedJPEGSubjects(readerVersion) ? .singleUUID : .reportUnsupported
        } else {
            subjectPolicy = .ordinary
        }
        do {
            packet = try XMPPacket(embeddedPacket, metadataReaderVersion: readerVersion,
                                   jpegSubjectPolicy: subjectPolicy)
        } catch XMPStoreError.invalidPacket where kind == .jpeg {
            throw XMPStoreError.invalidStandardJPEGXMP
        } catch {
            if case .qualifiedRAW(let format) = kind { throw format.unsupported }
            throw error
        }
        if case .jpeg(let jpeg) = layout, packet.namedImageSubject != nil, !jpeg.allowsNamedFixedPositionWrite {
            throw XMPStoreError.unsupportedNamedJPEGXMPSubject
        }
        guard try !packet.referencesExtendedJPEGPacket() else { throw kind.formatError }
        if kind == .jpeg, try packet.referencesC2PAManifest() { throw XMPStoreError.protectedJPEG }
        if kind.writesRAWPacket || checksManifestReferences, try packet.referencesC2PAManifest() { throw kind.formatError }
        return packet
    }

    package static func renderImageXMP(
        _ patch: XMPPatch, data: Data, packet: XMPPacket, layout: ImageXMPLayout, before: XMPSnapshot,
        kind: MetadataImageKind, inheritsJPEGCreators: Bool, savedFields: SavedEmbeddingFields?,
        metadataReaderVersion: ImageMetadataReaderVersion, preservesKeywordEntries: Bool
    ) throws -> (data: Data?, packet: XMPPacket, verifiesStagedJPEG: Bool) {
        var creatorSequence = savedFields?.creatorSequence
        if case .jpeg(let jpeg) = layout, creatorSequence == nil, patch.creator != .unchanged,
           inheritsJPEGCreators, try !packet.hasExplicitCreator() {
            creatorSequence = try MetadataRenderer.replacingFirstJPEGCreator(patch.creator, in: jpeg.legacyCreators(in: data))
        }
        var legacyCreatorSequence = creatorSequence
        if case .jpeg = layout, let creatorSequence, !creatorSequence.isEmpty {
            let recorded = try packet.creatorNames()
            if recorded.count == creatorSequence.count, recorded.dropFirst().elementsEqual(creatorSequence.dropFirst()) {
                // A preserved XMP tail leaves independently stored legacy coauthors and titles in place.
                legacyCreatorSequence = nil
            }
        }
        let updatedXMP = try replacementPacket(
            patch, packet: packet, before: before, forTIFF: kind.writesRAWPacket,
            fractionalRating: savedFields?.fractionalRating, creatorSequence: creatorSequence,
            localized: savedFields?.localized ?? [], metadataReaderVersion: metadataReaderVersion,
            preservesKeywordEntries: preservesKeywordEntries
        )
        let replacement = updatedXMP?.data
        let output: Data?
        var verifiesStagedJPEG = false
        switch layout {
        case .jpeg(let jpeg):
            let legacyFields = try packet.legacyJPEGFields(authoredBy: patch, creatorSequence: legacyCreatorSequence)
            let reconcilesStoredFields = savedFields != nil || !legacyFields.isEmpty
                || (replacement != nil && !jpeg.containsMultiplePictures)
            let storedFields: [UInt8: JPEGIPTC.FieldEdit]?
            if !metadataReaderVersion.writesMissingJPEGLegacyFields {
                storedFields = nil
            } else if packet.namedImageSubject == nil, reconcilesStoredFields {
                let stored = (updatedXMP?.snapshot ?? before).embeddingPatch
                let creators = try packet.creatorNames()
                storedFields = try packet.legacyJPEGFields(authoredBy: stored, creatorSequence: creators.isEmpty ? nil : creators)
            } else {
                storedFields = [:]
            }
            output = try jpeg.replacingMetadata(replacement, legacyFields: legacyFields, storedLegacyFields: storedFields, in: data,
                                                namedImageSubject: packet.namedImageSubject)
            verifiesStagedJPEG = packet.namedImageSubject != nil || jpeg.requiresStagedVerification(replacingWith: replacement)
        case .dng(let dng):
            output = try replacement.map { try dng.replacingPacket($0, in: data) }
        case .arw(let arw):
            output = try replacement.map { try arw.replacingPacket($0, in: data) }
        case .cr3(let cr3):
            output = try replacement.map { try cr3.replacingPacket($0, in: data) }
        case .nef(let nef):
            output = try replacement.map { try nef.replacingPacket($0, in: data) }
        case .qualifiedRAW(let raw):
            output = try replacement.map { try raw.replacingPacket($0, in: data) }
        }
        let renderedPacket = try replacement.map { try packet.reparsing($0, metadataReaderVersion: metadataReaderVersion) } ?? packet
        return (output, renderedPacket, verifiesStagedJPEG)
    }

    package static func replacementPacket(
        _ patch: XMPPatch, packet: XMPPacket, before: XMPSnapshot, forTIFF: Bool = false,
        fractionalRating: String? = nil, creatorSequence: [String]? = nil, localized: [SavedLanguageProperty] = [],
        metadataReaderVersion: ImageMetadataReaderVersion = .current, preservesKeywordEntries: Bool = false
    ) throws -> XMPPacketReplacement? {
        var edits = patch
        if creatorSequence != nil { edits.creator = .unchanged }
        for property in localized {
            switch property.field {
            case .caption: edits.caption = .unchanged
            case .copyright: edits.copyright = .unchanged
            case .editorial(let field): edits.iptc.removeValue(forKey: field)
            }
        }
        var after = try packet.apply(
            edits, to: before.metadata, fractionalRating: fractionalRating,
            metadataReaderVersion: metadataReaderVersion, preservesKeywordEntries: preservesKeywordEntries
        )
        let changedByline: Bool
        if let creatorSequence {
            changedByline = try packet.replaceCreatorSequence(creatorSequence)
            after.creator = creatorSequence.first
        } else {
            changedByline = false
        }
        var changedLanguages = false
        var expectedLanguages: [SavedLanguageProperty] = []
        for property in localized {
            let result = try packet.mergeEmbeddingLanguages(property)
            changedLanguages = changedLanguages || result.changed
            expectedLanguages.append(result.property)
            switch property.field {
            case .caption: after.caption = result.property.defaultText
            case .copyright: after.copyright = result.property.defaultText
            case .editorial(let field): after.iptc[field] = result.property.defaultText.map(IPTCValue.text)
            }
        }
        let intended = try XMPSnapshot(
            metadata: after, version: before.version,
            hasExplicitKeywords: packet.hasExplicitKeywords(), hasExplicitLabel: packet.hasExplicitLabel()
        )
        let routingFields = metadataReaderVersion.writesMissingJPEGLegacyFields ? IPTCField.jpegRoutingIdentifiers : []
        func matchesRoutingIdentifiers(_ snapshot: XMPSnapshot) -> Bool {
            routingFields.allSatisfy { $0.hasSameLiteralValue(snapshot.metadata.iptc[$0], after.iptc[$0]) }
        }
        guard before != intended || changedByline || changedLanguages || !matchesRoutingIdentifiers(before) else { return nil }
        if metadataReaderVersion.preservesSupplementalCategoryPositions,
           case .list(let categories) = after.iptc[.supplementalCategories], categories.contains(SupplementalCategorySlot.blank) {
            packet.preserveSupplementalCategorySpaces()
        }
        let data = forTIFF ? packet.tiffData() : packet.preservedData
        let verified = try packet.reparsing(data, metadataReaderVersion: metadataReaderVersion)
        let readback = try verified.snapshot(version: before.version)
        guard readback == intended, matchesRoutingIdentifiers(readback) else {
            throw XMPStoreError.invalidPacket
        }
        if packet.namedImageSubject != nil, try !JPEGExtendedXMP.equivalent(packet, verified) {
            throw XMPStoreError.jpegXMPRepackagingChangesMetadata
        }
        if let creatorSequence {
            guard try verified.hasExplicitCreator(), try verified.creatorNames() == creatorSequence else {
                throw XMPStoreError.invalidPacket
            }
        }
        try verified.verifyEmbeddingLanguages(expectedLanguages)
        return XMPPacketReplacement(data: data, snapshot: intended)
    }

    package static func stagedVerification(
        layout: ImageXMPLayout, kind: MetadataImageKind, original data: Data, packet: XMPPacket,
        verifiesStagedJPEG: Bool, fileExtension: String, readerVersion: ImageMetadataReaderVersion
    ) -> ((Data) throws -> Void)? {
        let verifyStaged: ((Data) throws -> Void)?
        if let range = layout.fixedPacketRange {
            verifyStaged = { staged in
                guard staged.count == data.count,
                      staged[..<range.lowerBound] == data[..<range.lowerBound],
                      staged[range.upperBound...] == data[range.upperBound...] else { throw XMPStoreError.conflict }
                let (_, actual, parsed) = try parse(staged, fileExtension: fileExtension, kind: kind,
                                                    readerVersion: readerVersion, checksManifestReferences: true)
                guard parsed.fixedPacketRange == range,
                      try actual.snapshot(version: .missing) == packet.snapshot(version: .missing) else {
                    throw XMPStoreError.invalidPacket
                }
            }
        } else if case .qualifiedRAW(let format) = kind {
            verifyStaged = { staged in
                let verifiedLayout = try QualifiedRAWXMPLayout(staged, as: format)
                let verifiedPacket = try XMPPacket(verifiedLayout.packet(in: staged), metadataReaderVersion: readerVersion)
                guard try verifiedPacket.snapshot(version: .missing) == packet.snapshot(version: .missing) else {
                    throw XMPStoreError.invalidPacket
                }
            }
        } else if case .jpeg(let jpeg) = layout,
                  verifiesStagedJPEG || !["jpg", "jpeg"].contains(fileExtension.lowercased()) {
            verifyStaged = { staged in
                let verifiedLayout = try JPEGXMPLayout(staged)
                let verifiedPacket = try packet.reparsing(verifiedLayout.packet(in: staged), metadataReaderVersion: readerVersion)
                if verifiedPacket.namedImageSubject != nil {
                    try jpeg.verifyNamedFixedPositionRewrite(in: staged, replacing: data, layout: verifiedLayout)
                }
                guard try verifiedPacket.snapshot(version: .missing) == packet.snapshot(version: .missing),
                      try JPEGExtendedXMP.equivalent(verifiedPacket, packet) else {
                    throw XMPStoreError.invalidPacket
                }
            }
        } else {
            verifyStaged = nil
        }
        return verifyStaged
    }
}
