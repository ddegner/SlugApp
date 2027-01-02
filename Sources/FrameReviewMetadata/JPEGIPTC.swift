import Foundation

package enum JPEGIPTC {
    package enum FieldEdit {
        case values([String])
        case creatorSequence([String])
        case captionWriters(String)
        case unrepresentable
    }

    package static func subjectCode(from reference: String) -> String? {
        guard let field = Field.byID[12] else { return nil }
        return try? subjectCode(Data(reference.utf8), field: field)
    }

    package static func intellectualGenre(from reference: String) -> String? {
        guard reference.utf8.starts(with: "000:".utf8), reference.utf8.count > 4, let field = Field.byID[4],
              (try? field.bytes(for: reference)) != nil else { return nil }
        return String(decoding: reference.utf8.dropFirst(4), as: UTF8.self)
    }

    package static let photoshopIdentifier = Array("Photoshop 3.0\0".utf8)
    private static let resourceSignature = Array("8BIM".utf8)
    private static let metadataResource: UInt16 = 0x0404
    private static let xmpResource: UInt16 = 0x0424
    private static let digestResource: UInt16 = 0x0425
    private static let emptyDigest = JPEGDigest.md5(Data())
    private static let utf8Designation = Data([0x1b, 0x25, 0x47])
    private static let asciiDesignation = Data([0x1b, 0x28, 0x42])
    private static let latin1Designation = Data([0x1b, 0x2d, 0x41])

    package static func editorialFields(in payloads: [Data]) throws -> [IPTCField: IPTCValue] {
        try metadata(in: payloads, includesAllMappedFields: false).fields.iptc
    }

    package static func containsPhotoshopXMP(in payloads: [Data]) throws -> Bool {
        try payloads.enumerated().contains { index, payload in
            try readResources(payload, segmentIndex: index).contains { $0.id == xmpResource }
        }
    }

    package struct Metadata {
        package let fields: XMPMetadata
        package var creators: [String] = []
        package var hasPhotoshopXMP = false
        package var isUnreadable = false
        package var ownedDatasets: Set<UInt8> = []
        package var unreadableDatasets: Set<UInt8> = []
        package var imageIORecordCounts: [UInt8: Int] = [:]
    }

    package static func metadata(
        in payloads: [Data], includesAllMappedFields: Bool, usesAuthoritativeLegacyFields: Bool = false,
        preservesSupplementalCategoryPositions: Bool = false, forReview: Bool = false
    ) throws -> Metadata {
        var iim: Data?
        var hasPhotoshopXMP = false
        var isUnreadable = false
        for (segmentIndex, payload) in payloads.enumerated() {
            let scan = scanResources(payload, segmentIndex: segmentIndex)
            if !scan.complete {
                guard forReview else { throw XMPStoreError.unsupportedJPEG }
                isUnreadable = true
            }
            for resource in scan.resources {
                if resource.id == xmpResource { hasPhotoshopXMP = true }
                if resource.id == metadataResource, !resource.value.isEmpty {
                    if iim != nil {
                        guard forReview else { throw XMPStoreError.unsupportedJPEG }
                        isUnreadable = true
                    } else {
                        iim = payload.subdata(in: resource.value)
                    }
                }
            }
        }
        var result = Metadata(fields: XMPMetadata(), hasPhotoshopXMP: hasPhotoshopXMP, isUnreadable: isUnreadable)
        guard let iim, !isUnreadable else { return result }
        do {
            // Some older writers include the alignment byte in the declared IPTC resource length.
            let padding = forReview && iim.count.isMultiple(of: 2) ? 1 : 0
            result = try metadata(inIIM: iim, includesAllMappedFields: includesAllMappedFields, trailingZeroPadding: padding,
                                  usesAuthoritativeLegacyFields: usesAuthoritativeLegacyFields,
                                  preservesSupplementalCategoryPositions: preservesSupplementalCategoryPositions)
            result.hasPhotoshopXMP = hasPhotoshopXMP
        } catch where forReview {
            result.isUnreadable = true
        }
        return result
    }

    package static func editorialFields(inIIM iim: Data, wordPadding: Bool = false) throws -> [IPTCField: IPTCValue] {
        try metadata(inIIM: iim, includesAllMappedFields: false, trailingZeroPadding: wordPadding ? 3 : 0).fields.iptc
    }

    package static func metadata(
        inIIM iim: Data, includesAllMappedFields: Bool, trailingZeroPadding: Int = 0,
        usesAuthoritativeLegacyFields: Bool = false, preservesSupplementalCategoryPositions: Bool = false
    ) throws -> Metadata {
        let datasets = try readDatasets(iim, trailingZeroPadding: trailingZeroPadding)
        let application = Dictionary(grouping: datasets.filter { $0.record == 2 }, by: \.id)
        let charsets = datasets.filter(\.designatesCharset)
        // Older transfer recipes used exactly one designation. The new reader also accepts identical duplicates.
        let designations = usesAuthoritativeLegacyFields ? Set(charsets.map { iim[$0.value] }) : []
        let charset = usesAuthoritativeLegacyFields
            ? (designations.count == 1 ? designations.first : nil)
            : (charsets.count == 1 ? iim[charsets[0].value] : nil)
        func value(for dataset: Dataset) -> Data {
            let bytes = iim[dataset.value]
            guard usesAuthoritativeLegacyFields, bytes.last == 0 else { return bytes }
            let end = bytes.lastIndex(where: { $0 != 0 }).map { bytes.index(after: $0) } ?? bytes.startIndex
            return bytes[..<end]
        }
        func values(_ id: UInt8) -> [Data] { (application[id] ?? []).map(value(for:)) }
        func compatibleText(_ bytes: Data) -> Bool {
            charset == utf8Designation || ((charsets.isEmpty || charset == asciiDesignation) && isUnmarkedASCII(bytes))
        }
        // The standalone ISO-IR 100 designation adds ISO-8859-1's right-hand characters.
        // Decode its printable text without guessing encodings for unmarked data or interpreting shifts.
        let readsLatin1 = usesAuthoritativeLegacyFields && charset == latin1Designation
        func decodeText(_ bytes: Data) -> String? {
            if readsLatin1 {
                guard bytes.allSatisfy({ (0x20...0x7e).contains($0) || $0 >= 0xa0 || $0 == 9 || $0 == 10 || $0 == 13 })
                else { return nil }
                return String(data: bytes, encoding: .isoLatin1)
            }
            return compatibleText(bytes) ? String(data: bytes, encoding: .utf8) : nil
        }
        var unreadableDatasets: Set<UInt8> = []
        func preservesPosition(_ id: UInt8) -> Bool {
            id == 80 || id == 85 || (id == 20 && preservesSupplementalCategoryPositions)
        }
        func decodedValues(_ id: UInt8) -> [String] {
            let stored = values(id)
            let decoded = stored.compactMap(decodeText)
            let canRead = decoded.count == stored.count
                && (!usesAuthoritativeLegacyFields || decoded.allSatisfy { $0.unicodeScalars.allSatisfy(XMPPacket.isXMLCharacter) })
            guard canRead else {
                if usesAuthoritativeLegacyFields, stored.contains(where: { !$0.isEmpty }) { unreadableDatasets.insert(id) }
                return []
            }
            if id == 20, preservesSupplementalCategoryPositions {
                return decoded.map { $0.isEmpty ? SupplementalCategorySlot.blank : $0 }
            }
            // Byline titles are tied to the author in the same position, including empty slots.
            if usesAuthoritativeLegacyFields, !preservesPosition(id) { return decoded.filter { !$0.isEmpty } }
            return decoded
        }
        func calendarValue(_ id: UInt8) -> String? {
            let stored = values(id)
            let ascii = stored.filter(isASCII)
            if usesAuthoritativeLegacyFields {
                guard stored.count == ascii.count else { return nil }
                return uniqueText(ascii.filter { !$0.isEmpty })
            }
            return uniqueText(ascii)
        }

        var fields: [IPTCField: IPTCValue] = [:]
        if let date = calendarValue(55), let value = IPTCLegacyDate.read(date: date, time: calendarValue(60)) {
            fields[.dateCreated] = .text(value)
        }
        if let subject = Field.byID[12] {
            var seen: Set<String> = []
            let codes = values(12).compactMap { try? subjectCode($0, field: subject) }.filter { seen.insert($0).inserted }
            if !codes.isEmpty { fields[.subjectCodes] = .list(codes) }
        }
        let genreReferences = usesAuthoritativeLegacyFields ? decodedValues(4)
            : values(4).filter(compatibleText).compactMap { String(data: $0, encoding: .utf8) }
        let genres = Set(genreReferences.compactMap(intellectualGenre(from:)))
        if genres.count == 1, let value = genres.first { fields[.intellectualGenre] = .text(value) }
        let writers = decodedValues(122)
        if !writers.isEmpty { fields[.captionWriter] = .text(writers.joined(separator: "; ")) }
        guard includesAllMappedFields || usesAuthoritativeLegacyFields else { return Metadata(fields: XMPMetadata(iptc: fields)) }

        for field in IPTCField.allCases where fields[field] == nil && field != .captionWriter {
            guard let dataset = field.descriptor.legacyDataset, dataset.format == .text else { continue }
            let strings = decodedValues(dataset.dataset)
            guard let first = strings.first else { continue }
            switch field.kind {
            case .orderedList, .unorderedList: fields[field] = .list(strings)
            case .integer where usesAuthoritativeLegacyFields && Int(first) == nil: unreadableDatasets.insert(dataset.dataset)
            default: fields[field] = .text(first)
            }
        }
        let creators = decodedValues(80)
        let metadata = XMPMetadata(
            caption: decodedValues(120).first, headline: decodedValues(105).first,
            keywords: decodedValues(25).filter { !$0.isEmpty }, creator: creators.first,
            credit: decodedValues(110).first, copyright: decodedValues(116).first, iptc: fields
        )
        var result = Metadata(fields: metadata, creators: creators)
        if usesAuthoritativeLegacyFields {
            for (id, entries) in application {
                guard let field = Field.byID[id] else { continue }
                // ImageIO can supply an encoding for unmarked short text. Never let it supply a partial list,
                // reinterpret a declared encoding, or recover an incomplete subset of mixed length records.
                if charsets.isEmpty, field.format == .text, entries.allSatisfy({ !$0.usesExtendedLength }) {
                    let stored = entries.map(value(for:))
                    if stored.contains(where: { !isASCII($0) }),
                       !preservesPosition(id) || stored.allSatisfy({ !$0.isEmpty }),
                       stored.allSatisfy({ $0.allSatisfy { $0 >= 0x20 || $0 == 9 || $0 == 10 || $0 == 13 } }) {
                        result.imageIORecordCounts[id] = stored.count(where: { !$0.isEmpty })
                        continue
                    }
                }
                result.ownedDatasets.insert(id)
            }
            result.unreadableDatasets = unreadableDatasets.intersection(result.ownedDatasets)
        }
        return result
    }

    private static func uniqueText(_ values: [Data]) -> String? {
        let distinct = Set(values)
        guard distinct.count == 1, let value = distinct.first else { return nil }
        return String(data: value, encoding: .utf8)
    }

    struct Reconciliation {
        var existing: [Int: Data] = [:]
        var added: Data?
    }

    /// Check for competing XMP and reconcile one IPTC resource across complete Photoshop APP13 segments.
    static func replacing(
        _ fields: [UInt8: FieldEdit], writesMissingFields: Bool, in payloads: [Data]
    ) throws -> Reconciliation {
        if fields.isEmpty {
            guard try !containsPhotoshopXMP(in: payloads) else { throw XMPStoreError.unsupportedJPEG }
            return Reconciliation()
        }
        var iptc: Resource?
        var placeholder: Resource?
        var placeholderDigests: [Resource] = []
        var digest: Resource?
        for (segmentIndex, payload) in payloads.enumerated() {
            let resources = try readResources(payload, segmentIndex: segmentIndex)
            let containsEmptyPlaceholder = resources.contains { $0.id == metadataResource && $0.value.isEmpty }
                && !resources.contains { $0.id == metadataResource && !$0.value.isEmpty }
            if containsEmptyPlaceholder, placeholder == nil {
                placeholder = resources.first { $0.id == metadataResource && $0.value.isEmpty }
                placeholderDigests = resources.filter { $0.id == digestResource && payload[$0.value] == emptyDigest }
            }
            for resource in resources {
                guard resource.id != xmpResource else { throw XMPStoreError.unsupportedJPEG }
                switch resource.id {
                case metadataResource:
                    guard !resource.value.isEmpty else { continue }
                    guard iptc == nil else { throw XMPStoreError.unsupportedJPEG }
                    iptc = resource
                case digestResource:
                    // ImageIO can emit a separate empty IPTC resource with its own empty digest.
                    if containsEmptyPlaceholder, payload[resource.value] == emptyDigest { continue }
                    guard digest == nil else { throw XMPStoreError.unsupportedJPEG }
                    digest = resource
                default: break
                }
            }
        }
        guard iptc != nil || writesMissingFields else { return Reconciliation() }
        let target = iptc ?? placeholder
        let original = target.map { payloads[$0.segmentIndex].subdata(in: $0.value) } ?? Data()
        guard let updated = try replacingDatasets(fields, writesMissingFields: writesMissingFields, in: original) else {
            return Reconciliation()
        }

        var result = Reconciliation()
        if iptc == nil, placeholderDigests.count + (digest == nil ? 0 : 1) > 1 {
            // Once the placeholder becomes active, its digest can no longer be ignored.
            throw XMPStoreError.unsupportedJPEG
        }
        if let digest = iptc == nil ? placeholderDigests.first ?? digest : digest {
            guard digest.value.count == 16 else { throw XMPStoreError.unsupportedJPEG }
            let digestPayload = payloads[digest.segmentIndex]
            let oldDigest = JPEGDigest.md5(original)
            // A digest that already disagrees may represent third-party IPTC edits.
            // Keep that reconciliation signal for fields outside this write.
            if digestPayload[digest.value] == oldDigest {
                var editedDigest = digestPayload
                editedDigest.replaceSubrange(digest.value, with: JPEGDigest.md5(updated))
                result.existing[digest.segmentIndex] = editedDigest
            }
        }
        var body = Data()
        appendInteger(UInt32(updated.count), to: &body)
        body.append(updated)
        if !updated.count.isMultiple(of: 2) { body.append(0) }
        let maximumPayload = Int(UInt16.max) - 2
        if let target {
            // The digest write is length-preserving, so the IPTC resource's offsets are still valid.
            var edited = result.existing[target.segmentIndex] ?? payloads[target.segmentIndex]
            edited.replaceSubrange(target.lengthOffset..<target.end, with: body)
            guard edited.count <= maximumPayload else { throw XMPStoreError.unsupportedLegacyIPTC("the JPEG metadata segment") }
            result.existing[target.segmentIndex] = edited
        } else {
            var resource = Data(resourceSignature)
            appendInteger(metadataResource, to: &resource)
            resource.append(contentsOf: [0, 0]) // Empty Pascal name with alignment byte.
            resource.append(body)
            if let index = payloads.indices.last(where: { payloads[$0].count + resource.count <= maximumPayload }) {
                result.existing[index] = (result.existing[index] ?? payloads[index]) + resource
            } else {
                let payload = Data(photoshopIdentifier) + resource
                guard payload.count <= maximumPayload else { throw XMPStoreError.unsupportedLegacyIPTC("the JPEG metadata segment") }
                result.added = payload
            }
        }
        return result
    }

    private struct Resource {
        let id: UInt16
        let segmentIndex: Int
        let lengthOffset: Int
        let value: Range<Int>
        let end: Int
    }

    private static func readResources(_ data: Data, segmentIndex: Int) throws -> [Resource] {
        let scan = scanResources(data, segmentIndex: segmentIndex)
        guard scan.complete else { throw XMPStoreError.unsupportedJPEG }
        return scan.resources
    }

    private static func scanResources(_ data: Data, segmentIndex: Int) -> (resources: [Resource], complete: Bool) {
        guard data.starts(with: photoshopIdentifier) else { return ([], false) }
        var offset = photoshopIdentifier.count
        var resources: [Resource] = []
        while offset < data.count {
            guard data.count - offset >= 12, data[offset...].starts(with: resourceSignature) else {
                return (resources, false)
            }
            let id = UInt16(bigEndianValue(data, at: offset + 4, count: 2))
            let nameSize = Int(data[offset + 6]) + 1
            offset += 6 + nameSize + nameSize % 2
            guard data.count - offset >= 4 else { return (resources, false) }
            let lengthOffset = offset
            let length = Int(bigEndianValue(data, at: offset, count: 4))
            offset += 4
            guard length + length % 2 <= data.count - offset else { return (resources, false) }
            let value = offset..<(offset + length)
            offset = value.upperBound + length % 2
            resources.append(Resource(id: id, segmentIndex: segmentIndex, lengthOffset: lengthOffset, value: value, end: offset))
        }
        return (resources, true)
    }

    private struct Field {
        let title: String
        let byteLimit: Int
        var format: IPTCLegacyDataset.Format = .text
        var allowsLineBreaks = false
        var addsMultilineSupport = false
        var keepsLaterValues = false
        var isRoutingIdentifier = false

        static let byID: [UInt8: Self] = {
            var fields: [UInt8: Self] = [
                25: Field(title: "keywords", byteLimit: 64),
                80: Field(title: "creator", byteLimit: 32, keepsLaterValues: true),
                105: Field(title: "headline", byteLimit: 256),
                110: Field(title: "credit", byteLimit: 32),
                116: Field(title: "copyright", byteLimit: 128),
                120: Field(title: "caption", byteLimit: 2_000, allowsLineBreaks: true)
            ]
            for field in IPTCField.allCases {
                let descriptor = field.descriptor
                for legacy in [descriptor.legacyDataset, descriptor.secondaryLegacyDataset].compactMap({ $0 }) {
                    let title = legacy.format == .time ? "Time Created" : descriptor.title
                    fields[legacy.dataset] = Field(title: title, byteLimit: legacy.maximumBytes, format: legacy.format,
                                                   addsMultilineSupport: field == .instructions,
                                                   keepsLaterValues: field == .creatorJobTitle,
                                                   isRoutingIdentifier: IPTCField.jpegRoutingIdentifiers.contains(field))
                }
            }
            return fields
        }()

        func bytes(for value: String, writesMissingFields: Bool = false) throws -> Data {
            let bytes = Data(value.utf8)
            if writesMissingFields, isRoutingIdentifier, bytes.count > byteLimit {
                throw XMPStoreError.legacyIPTCRoutingFieldTooLong(title, limit: byteLimit)
            }
            guard bytes.count <= byteLimit, value.unicodeScalars.allSatisfy({ scalar in
                switch scalar.value {
                case 10, 13: allowsLineBreaks || (writesMissingFields && addsMultilineSupport)
                case 0...31, 127...159: false
                default: true
                }
            }) else { throw XMPStoreError.unsupportedLegacyIPTC(title) }
            return bytes
        }
    }

    private struct Dataset {
        let record: UInt8
        let id: UInt8
        let whole: Range<Int>
        let value: Range<Int>

        var designatesCharset: Bool { record == 1 && id == 90 }
        var usesExtendedLength: Bool { value.lowerBound - whole.lowerBound > 5 }
    }

    private struct DatasetEdit {
        var replacement: [Data]?
        var appended: [(id: UInt8, value: Data)] = []

        var values: [Data] { (replacement ?? []) + appended.map(\.value) }
    }

    private static func readDatasets(_ data: Data, trailingZeroPadding: Int = 0) throws -> [Dataset] {
        var offset = 0
        var datasets: [Dataset] = []
        while offset < data.count {
            let start = offset
            if data.count - offset <= trailingZeroPadding, data[offset...].allSatisfy({ $0 == 0 }) { break }
            guard data.count - offset >= 5, data[offset] == 0x1c else { throw XMPStoreError.unsupportedJPEG }
            let record = data[offset + 1]
            let id = data[offset + 2]
            let headerLength = Int(bigEndianValue(data, at: offset + 3, count: 2))
            offset += 5
            let length: Int
            if headerLength & 0x8000 == 0 {
                length = headerLength
            } else {
                let size = headerLength & 0x7fff
                guard (1...4).contains(size), data.count - offset >= size else { throw XMPStoreError.unsupportedJPEG }
                length = Int(bigEndianValue(data, at: offset, count: size))
                offset += size
            }
            guard length <= data.count - offset else { throw XMPStoreError.unsupportedJPEG }
            let value = offset..<(offset + length)
            offset = value.upperBound
            datasets.append(Dataset(record: record, id: id, whole: start..<offset, value: value))
        }
        return datasets
    }

    private static func replacingDatasets(
        _ fields: [UInt8: FieldEdit], writesMissingFields: Bool, in data: Data
    ) throws -> Data? {
        let datasets = try readDatasets(data)
        let application = Dictionary(grouping: datasets.filter { $0.record == 2 }, by: \.id)
        let charsets = datasets.filter(\.designatesCharset)
        let charset = charsets.count == 1 ? data[charsets[0].value] : nil
        var updates: [Range<Int>: DatasetEdit] = [:]
        var additions: [(id: UInt8, value: Data)] = []
        for (id, edit) in fields.sorted(by: { $0.key < $1.key }) {
            guard let field = Field.byID[id] else { continue }
            var oldDatasets = application[id] ?? []
            if !writesMissingFields, oldDatasets.isEmpty {
                if let sibling = temporalSibling(of: field.format), fields[sibling] != nil,
                   let anchor = application[sibling]?.last, case .values(let requested) = edit, !requested.isEmpty {
                    guard requested.count == 1 else { throw XMPStoreError.unsupportedLegacyIPTC(field.title) }
                    let value = try field.bytes(for: requested[0])
                    updates[anchor.whole, default: DatasetEdit()].appended.append((id, value))
                }
                continue
            }
            if field.format == .subjectReference, !oldDatasets.isEmpty {
                if try updateSubjectReferences(edit, field: field, datasets: oldDatasets, in: data, updates: &updates) { continue }
                if !writesMissingFields { continue }
                oldDatasets = []
            } else if field.format == .objectAttribute {
                oldDatasets = try genreDatasets(oldDatasets, field: field, in: data)
                if !writesMissingFields, oldDatasets.isEmpty { continue }
            }
            // Keep unrepresentable new optional values in XMP.
            // An identifier must round-trip unchanged even if it is the first value in the IIM record.
            let allowsOmission = writesMissingFields && !field.isRoutingIdentifier && oldDatasets.isEmpty
            let requested: [String]
            var keepsLaterValues = field.keepsLaterValues
            switch edit {
            case .values(let values):
                // Only a new byline needs the full XMP list. Preserve existing coauthors and their titles.
                requested = keepsLaterValues && !oldDatasets.isEmpty ? Array(values.prefix(1)) : values
            case .creatorSequence(let names):
                guard id == 80 else { throw XMPStoreError.unsupportedLegacyIPTC(field.title) }
                requested = names
                keepsLaterValues = false
            case .captionWriters(let literal):
                requested = captionWriters(literal, matching: oldDatasets.map { data[$0.value] })
            case .unrepresentable:
                if allowsOmission { continue }
                throw XMPStoreError.unsupportedLegacyIPTC(field.title)
            }
            if keepsLaterValues, requested.isEmpty, oldDatasets.count > 1 {
                throw XMPStoreError.unsupportedLegacyIPTC(field.title)
            }
            let representsSingleValue = field.format != .text
            if representsSingleValue, field.format != .subjectReference {
                guard requested.count <= 1, oldDatasets.isEmpty || Set(oldDatasets.map { data[$0.value] }).count == 1 else {
                    if allowsOmission { continue }
                    throw XMPStoreError.unsupportedLegacyIPTC(field.title)
                }
            }
            let wireValues: [String]
            switch field.format {
            case .objectAttribute: wireValues = requested.map { "000:\($0)" }
            case .subjectReference:
                guard requested.allSatisfy({ isSubjectCode($0.utf8) }) else {
                    throw XMPStoreError.unsupportedLegacyIPTC(field.title)
                }
                var seen = Set<String>()
                wireValues = requested.filter { seen.insert($0).inserted }.map { "IPTC:\($0)" }
            default: wireValues = requested
            }
            let replacement: [Data]
            do {
                replacement = try wireValues.map { try field.bytes(for: $0, writesMissingFields: writesMissingFields) }
            } catch let error as XMPStoreError {
                if allowsOmission { continue }
                throw error
            }
            if oldDatasets.isEmpty {
                guard !replacement.isEmpty else { continue }
                let newDatasets = replacement.map { (id: id, value: $0) }
                if let sibling = temporalSibling(of: field.format), let anchor = application[sibling]?.last {
                    updates[anchor.whole, default: DatasetEdit()].appended += newDatasets
                } else {
                    additions += newDatasets
                }
                continue
            }
            if case .creatorSequence = edit, let firstByline = oldDatasets.first {
                let existing = oldDatasets.map { data.subdata(in: $0.value) }
                let trustworthyByline = charset == utf8Designation
                    || ((charsets.isEmpty || charset == asciiDesignation) && existing.allSatisfy(isASCII))
                if trustworthyByline, let first = replacement.first, replacement.count == existing.count,
                   replacement.dropFirst().elementsEqual(existing.dropFirst()) {
                    // A first-author edit keeps each later author and title at its recorded position.
                    if first != existing[0] {
                        updates[firstByline.whole, default: DatasetEdit()].replacement = [first]
                    }
                    continue
                }
                if let lastTitle = application[85]?.last, let lastByline = oldDatasets.last {
                    guard trustworthyByline, replacement.starts(with: existing) else {
                        throw XMPStoreError.unsupportedLegacyIPTC("creator and by-line titles")
                    }
                    // Each title follows its author. Append only after all existing author and title records.
                    let anchor = lastTitle.whole.lowerBound > lastByline.whole.lowerBound ? lastTitle : lastByline
                    let appended = replacement.dropFirst(existing.count).map { (id, $0) }
                    if !appended.isEmpty { updates[anchor.whole, default: DatasetEdit()].appended += appended }
                    continue
                }
            }
            let replaced = keepsLaterValues && !replacement.isEmpty ? oldDatasets.prefix(1) : oldDatasets[...]
            let existing = replaced.map { data.subdata(in: $0.value) }
            let trustworthyBytes = charset == utf8Designation
                || ((charsets.isEmpty || charset == asciiDesignation) && replacement.allSatisfy(isASCII))
            let sameValue = replacement == existing
                || (representsSingleValue && replacement.count == 1 && existing.allSatisfy({ $0 == replacement[0] }))
            guard let first = replaced.first, !sameValue || (!replacement.isEmpty && !trustworthyBytes) else {
                continue
            }
            updates[first.whole, default: DatasetEdit()].replacement = replacement
            for dataset in replaced.dropFirst() { updates[dataset.whole, default: DatasetEdit()].replacement = [] }
        }
        guard !updates.isEmpty || !additions.isEmpty else { return nil }

        // Keep new application datasets before the later IIM records, retaining their original data and order.
        if !additions.isEmpty, let anchor = datasets.last(where: { $0.record <= 2 }) {
            updates[anchor.whole, default: DatasetEdit()].appended += additions
            additions.removeAll()
        }
        let writtenValues = updates.values.flatMap(\.values) + additions.map(\.value)
        let insertUTF8 = try needsUTF8Designation(writtenValues, updates: updates, charset: charset, hasDesignation: !charsets.isEmpty,
                                                 datasets: datasets, in: data)
        var output = Data()
        if insertUTF8 || data.isEmpty {
            appendDataset(record: 1, id: 90, value: utf8Designation, to: &output)
        }
        if data.isEmpty {
            appendDataset(record: 2, id: 0, value: Data([0, 4]), to: &output)
        }
        for addition in additions { appendDataset(record: 2, id: addition.id, value: addition.value, to: &output) }
        for dataset in datasets {
            let edit = updates[dataset.whole]
            if let replacement = edit?.replacement {
                for value in replacement { appendDataset(record: dataset.record, id: dataset.id, value: value, to: &output) }
            } else {
                output.append(data[dataset.whole])
            }
            if let edit {
                for addition in edit.appended { appendDataset(record: 2, id: addition.id, value: addition.value, to: &output) }
            }
        }
        return output
    }

    private static func captionWriters(_ literal: String, matching existing: [Data]) -> [String] {
        let oldWriters = existing.compactMap { String(data: $0, encoding: .utf8) }
        func semicolonList(_ value: Substring) -> [String] {
            value.split(separator: ";")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        }
        if oldWriters.count == existing.count {
            for separator in ["; ", ";", ", ", ","] {
                let joined = oldWriters.joined(separator: separator)
                if literal == joined { return oldWriters }
                // Preserve a proved grouping of older comma-joined IIM writers when a
                // semicolon explicitly separates new names from that exact prefix.
                if oldWriters.count > 1,
                   let prefix = literal.range(of: joined + ";", options: [.anchored, .literal]) {
                    return oldWriters + semicolonList(literal[prefix.upperBound...])
                }
            }
        }
        // A semicolon separates authors while allowing a comma inside a name.
        guard literal.contains(";") else { return literal.isEmpty ? [] : [literal] }
        return semicolonList(literal[...])
    }

    private static func temporalSibling(of format: IPTCLegacyDataset.Format) -> UInt8? {
        switch format {
        case .date: 60
        case .time: 55
        default: nil
        }
    }

    private static func updateSubjectReferences(
        _ edit: FieldEdit, field: Field, datasets: [Dataset], in data: Data, updates: inout [Range<Int>: DatasetEdit]
    ) throws -> Bool {
        let managed = try datasets.compactMap { dataset -> (dataset: Dataset, code: String)? in
            try subjectCode(data[dataset.value], field: field).map { (dataset, $0) }
        }
        guard let last = managed.last else { return false }
        guard case .values(let requested) = edit, requested.allSatisfy({ isSubjectCode($0.utf8) }) else {
            throw XMPStoreError.unsupportedLegacyIPTC(field.title)
        }
        var pending = Set(requested)
        let wanted = pending
        var removed: [Dataset] = []
        for (dataset, code) in managed {
            if wanted.contains(code) {
                pending.remove(code)
            } else {
                removed.append(dataset)
                updates[dataset.whole, default: DatasetEdit()].replacement = []
            }
        }
        let added = try requested.compactMap { code in
            try pending.remove(code).map { try field.bytes(for: "IPTC:\($0)") }
        }
        guard !added.isEmpty else { return true }
        // Preserve every byte of a retained entry, including its optional subject names and length encoding.
        if let firstRemoved = removed.first {
            updates[firstRemoved.whole, default: DatasetEdit()].replacement = added
        } else {
            updates[last.dataset.whole, default: DatasetEdit()].appended = added.map { (last.dataset.id, $0) }
        }
        return true
    }

    private static func subjectCode(_ value: Data, field: Field) throws -> String? {
        guard let divider = value.firstIndex(of: 0x3a) else { throw XMPStoreError.unsupportedLegacyIPTC(field.title) }
        let provider = value[..<divider]
        guard (1...32).contains(provider.count), provider.allSatisfy({ $0 >= 0x21 && $0 != 0x7f && $0 != 0x2a && $0 != 0x3f }) else {
            throw XMPStoreError.unsupportedLegacyIPTC(field.title)
        }
        let uppercase = provider.map { (0x61...0x7a).contains($0) ? $0 - 0x20 : $0 }
        guard uppercase.elementsEqual("IPTC".utf8) else { return nil }
        let parts = value[(divider + 1)...].split(separator: 0x3a, omittingEmptySubsequences: false)
        guard (1...4).contains(parts.count), value.count <= field.byteLimit,
              parts.dropFirst().allSatisfy({ $0.count <= 64 }), let code = parts.first, isSubjectCode(code) else {
            throw XMPStoreError.unsupportedLegacyIPTC(field.title)
        }
        return String(decoding: code, as: UTF8.self)
    }

    private static func isSubjectCode(_ value: some Collection<UInt8>) -> Bool {
        guard value.count == 8, value.allSatisfy(isDigit), let first = value.first else { return false }
        let second = value[value.index(after: value.startIndex)]
        return (first == 0x30 && second > 0x30) || (first == 0x31 && second <= 0x37)
    }

    private static func isDigit(_ byte: UInt8) -> Bool { (0x30...0x39).contains(byte) }

    private static func genreDatasets(_ datasets: [Dataset], field: Field, in data: Data) throws -> [Dataset] {
        try datasets.filter { dataset in
            let value = data[dataset.value]
            guard value.count >= 4, value.prefix(3).allSatisfy(isDigit), value[value.startIndex + 3] == 0x3a else {
                throw XMPStoreError.unsupportedLegacyIPTC(field.title)
            }
            let isGenre = value.starts(with: "000:".utf8)
            if isGenre, value.count > field.byteLimit { throw XMPStoreError.unsupportedLegacyIPTC(field.title) }
            return isGenre
        }
    }

    private static func needsUTF8Designation(
        _ values: [Data], updates: [Range<Int>: DatasetEdit], charset: Data?, hasDesignation: Bool, datasets: [Dataset], in data: Data
    ) throws -> Bool {
        guard !values.isEmpty else { return false }
        let needsUTF8 = values.contains { !isASCII($0) }
        if charset == utf8Designation || (charset == asciiDesignation && !needsUTF8) { return false }
        if !hasDesignation {
            guard needsUTF8 else { return false }
            // A new charset must not reinterpret any retained values, including opaque datasets.
            if datasets.allSatisfy({ dataset in
                updates[dataset.whole]?.replacement != nil || isUnmarkedASCII(data[dataset.value])
            }) { return true }
        }
        throw XMPStoreError.unsupportedLegacyIPTC("the JPEG character encoding")
    }

    private static func isASCII(_ value: Data) -> Bool { value.allSatisfy { $0 < 0x80 } }

    private static func isUnmarkedASCII(_ value: Data) -> Bool {
        // ESC may introduce a legacy character-set shift even when every byte is below 0x80.
        value.allSatisfy { $0 < 0x80 && $0 != 0x1b }
    }

    private static func appendDataset(record: UInt8, id: UInt8, value: Data, to data: inout Data) {
        data.append(contentsOf: [0x1c, record, id])
        appendInteger(UInt16(value.count), to: &data)
        data.append(value)
    }

    private static func bigEndianValue(_ data: Data, at offset: Int, count: Int) -> UInt32 {
        data[offset..<(offset + count)].reduce(0) { ($0 << 8) | UInt32($1) }
    }

    private static func appendInteger<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) }
    }
}
