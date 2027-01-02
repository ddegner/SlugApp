import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

extension XMLNode {
    var xmpNamespaceURI: String? {
        guard kind == .attribute else { return uri }
        // Resolve a qualified attribute in its owning element. The default namespace
        // applies only to elements, and older Linux FoundationXML can crash on an attribute URI lookup.
        guard let name, name.contains(":") else { return nil }
        return (parent as? XMLElement)?.resolveNamespace(forName: name)?.stringValue
    }
}

package struct XMPProperty {
    package let prefix: String
    package let namespace: String
    package let name: String

    private static let dc = "http://purl.org/dc/elements/1.1/"
    private static let photoshop = "http://ns.adobe.com/photoshop/1.0/"

    package static let xmp = "http://ns.adobe.com/xap/1.0/"
    package static let rating = Self(prefix: "xmp", namespace: xmp, name: "Rating")
    package static let label = Self(prefix: "xmp", namespace: xmp, name: "Label")
    package static let photoMechanicColorClass = Self(IPTCField.photoMechanicColorClass.descriptor.property)
    package static let photoMechanicTag = Self(IPTCField.photoMechanicTag.descriptor.property)
    fileprivate static let photoMechanicPrefs = Self(prefix: photoMechanicTag.prefix,
                                                    namespace: photoMechanicTag.namespace, name: "Prefs")
    package static let caption = Self(prefix: "dc", namespace: dc, name: "description")
    package static let headline = Self(prefix: "photoshop", namespace: photoshop, name: "Headline")
    package static let keywords = Self(prefix: "dc", namespace: dc, name: "subject")
    package static let creator = Self(prefix: "dc", namespace: dc, name: "creator")
    package static let credit = Self(prefix: "photoshop", namespace: photoshop, name: "Credit")
    package static let copyright = Self(prefix: "dc", namespace: dc, name: "rights")
    package static let supplementalCategories = Self(IPTCField.supplementalCategories.descriptor.property)

    package var qualifiedName: String { "\(prefix):\(name)" }
    package var unsupported: XMPStoreError { .unsupportedProperty(qualifiedName) }

    package init(prefix: String, namespace: String, name: String) {
        self.prefix = prefix
        self.namespace = namespace
        self.name = name
    }
}

package enum PhotoMechanicReviewClass {
    static let labels = ["", "Red", "Orange", "Yellow", "Green", "Blue", "Pink", "Purple", "Trash"]

    package static func label(_ text: String?) -> String? {
        guard let text, let number = Int(text), labels.indices.contains(number) else { return nil }
        return labels[number]
    }

}

extension XMPProperty {
    package init(_ name: IPTCXMPName) {
        self.init(prefix: name.prefix, namespace: name.namespace, name: name.name)
    }
}

public struct SavedLanguageProperty: Codable, Equatable, Sendable {
    public enum Field: Codable, Equatable, Sendable {
        case caption
        case copyright
        case editorial(IPTCField)

        package var key: XMPProperty {
            switch self {
            case .caption: .caption
            case .copyright: .copyright
            case .editorial(let field): XMPProperty(field.descriptor.property)
            }
        }
    }

    public struct Text: Codable, Equatable, Sendable {
        public let language: String
        public let value: String

        package init(language: String, value: String) {
            self.language = language
            self.value = value
        }

        package var identifier: String { language.lowercased() }
    }

    public let field: Field
    public let entries: [Text]
    package let preservesDefault: Bool?

    package var defaultText: String? { entries.first { $0.identifier == "x-default" }?.value }

    package init(field: Field, entries: [Text], preservesDefault: Bool? = nil) {
        self.field = field
        self.entries = entries
        self.preservesDefault = preservesDefault
    }
}

package struct XMPPacket {
    private static let rdfNamespace = "http://www.w3.org/1999/02/22-rdf-syntax-ns#"
    private static let xmlNamespace = "http://www.w3.org/XML/1998/namespace"
    private static let maxSize = 16 * 1024 * 1024
    private static let editorialFieldsByRoot: [String: [String: [IPTCField]]] = {
        var fields: [String: [String: [IPTCField]]] = [:]
        for field in IPTCField.allCases {
            let descriptor = field.descriptor
            let root = descriptor.parent ?? descriptor.property
            fields[root.namespace, default: [:]][root.name, default: []].append(field)
        }
        return fields
    }()
    private static let embeddingLanguageFields: [SavedLanguageProperty.Field] = [.caption, .copyright] +
        IPTCField.allCases.filter { $0.kind == .localizedText }.map(SavedLanguageProperty.Field.editorial)
    private static let packetStart = "<?xpacket begin=\"\u{FEFF}\" id=\"W5M0MpCehiHzreSzNTczkc9d\"?>"
    private static let packetEnd = "<?xpacket end=\"w\"?>"

    private static let empty = Data("""
        \(packetStart)
        <x:xmpmeta xmlns:x="adobe:ns:meta/">
          <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
            <rdf:Description rdf:about=""/>
          </rdf:RDF>
        </x:xmpmeta>
        \(packetEnd)
        """.utf8)

    let document: XMLDocument

    package var preservedData: Data { document.xmlData(options: [.nodePreserveAll]) }

    package func prettyPrintedRoot() throws -> Data {
        guard let root = document.rootElement() else { throw XMPStoreError.invalidPacket }
        return Data(root.xmlString(options: [.nodePrettyPrint]).utf8)
    }

    // These queries stay internal to the packet and JPEG XML helpers.
    func extendedLinks() throws -> [XMLNode] {
        try document.nodes(forXPath: "//*[local-name()='HasExtendedXMP'] | //@*[local-name()='HasExtendedXMP']")
    }

    func rdfDescriptions() throws -> [XMLNode] {
        try document.nodes(forXPath: "//*[local-name()='RDF']/*[local-name()='Description']")
    }

    private let rdf: XMLElement
    private let preservesSupplementalCategoryPositions: Bool
    private let jpegSubjectPolicy: JPEGSubjectPolicy
    package let namedImageSubject: String?

    package enum JPEGSubjectPolicy {
        case ordinary
        case reportUnsupported
        case singleUUID
        case review
    }

    package init(_ bytes: Data?, metadataReaderVersion: ImageMetadataReaderVersion = .current,
         jpegSubjectPolicy: JPEGSubjectPolicy = .ordinary, readingDNG: Bool = false) throws {
        let bytes = bytes ?? Self.empty
        preservesSupplementalCategoryPositions = metadataReaderVersion.preservesSupplementalCategoryPositions
        self.jpegSubjectPolicy = jpegSubjectPolicy
        guard bytes.count <= Self.maxSize else { throw XMPStoreError.tooLarge }
        // Reject any declared document type before handing the packet to the XML parser.
        // The NUL-insensitive check also detects the marker in UTF-16 and UTF-32 packets.
        let doctype = Array("<!DOCTYPE".utf8)
        var matched = 0
        for byte in bytes where byte != 0 {
            matched = byte == doctype[matched] ? matched + 1 : (byte == doctype[0] ? 1 : 0)
            if matched == doctype.count { throw XMPStoreError.invalidPacket }
        }
        do {
            document = try XMLDocument(data: bytes, options: [.nodePreserveAll, .nodeLoadExternalEntitiesNever])
        } catch {
            throw XMPStoreError.invalidPacket
        }
        #if os(Linux)
        // FoundationXML 6.4.4 traps when reading dtd on a document without one.
        guard !(document.children ?? []).contains(where: { $0 is XMLDTD }) else { throw XMPStoreError.invalidPacket }
        #else
        guard document.dtd == nil else { throw XMPStoreError.invalidPacket }
        #endif
        guard let root = document.rootElement() else {
            throw XMPStoreError.invalidPacket
        }
        if Self.matches(root, name: "RDF", uri: Self.rdfNamespace) {
            rdf = root
        } else if root.uri == "adobe:ns:meta/", ["xmpmeta", "xapmeta"].contains(root.localName) {
            let packets = Self.elements(root).filter { Self.matches($0, name: "RDF", uri: Self.rdfNamespace) }
            guard packets.count == 1, let packet = packets.first else { throw XMPStoreError.invalidPacket }
            rdf = packet
        } else {
            throw XMPStoreError.invalidPacket
        }
        let rdfChildren = Self.elements(rdf)
        let imageSubjects = rdfChildren.compactMap {
            Self.imageSubjectURI($0, recognizesLegacyJPEGAbout: jpegSubjectPolicy != .ordinary)
        }
        let hasOrdinarySubject = imageSubjects.contains("")
        let hasNamedDescription = jpegSubjectPolicy != .ordinary && imageSubjects.contains { !$0.isEmpty }
        // DJI identifies its camera packet with a fixed RDF subject. Only the
        // DNG reader may use it. Sidecar and embedding policies stay strict.
        let djiSubject = "DJI Meta Data"
        if readingDNG, rdfChildren.contains(where: { Self.imageSubjectURI($0) == djiSubject }) {
            guard rdfChildren.count == 1 else { throw XMPStoreError.invalidPacket }
            namedImageSubject = djiSubject
            let make = XMPProperty(prefix: "tiff", namespace: "http://ns.adobe.com/tiff/1.0/", name: "Make")
            let version = XMPProperty(prefix: "drone-dji", namespace: "http://www.dji.com/drone-dji/1.0/", name: "Version")
            guard try literal(make) == "DJI", try literal(version)?.isEmpty == false else {
                throw XMPStoreError.invalidPacket
            }
        } else if (jpegSubjectPolicy == .singleUUID || jpegSubjectPolicy == .review),
                  !hasOrdinarySubject, hasNamedDescription {
            guard let subject = imageSubjects.first, imageSubjects.count == rdfChildren.count,
                  jpegSubjectPolicy == .review || imageSubjects.count == 1,
                  imageSubjects.allSatisfy({ $0 == subject }) else {
                throw XMPStoreError.ambiguousNamedJPEGXMPSubject
            }
            guard Self.isNamedImageUUID(subject) else { throw XMPStoreError.invalidNamedJPEGXMPSubject }
            if jpegSubjectPolicy == .singleUUID, Self.imageSubjectURI(rdfChildren[0]) != subject {
                throw XMPStoreError.unsupportedNamedJPEGXMPSubject
            }
            guard !bytes.contains(0), String(data: bytes, encoding: .utf8) != nil else { throw XMPStoreError.invalidPacket }
            namedImageSubject = subject
        } else {
            namedImageSubject = nil
        }
        guard rdfChildren.isEmpty || hasOrdinarySubject || namedImageSubject != nil else {
            if hasNamedDescription { throw XMPStoreError.unsupportedNamedJPEGXMPSubject }
            throw XMPStoreError.invalidPacket
        }
        document.characterEncoding = "UTF-8"
    }

    package static func jpegReviewPacket(
        _ bytes: Data?, metadataReaderVersion: ImageMetadataReaderVersion = .current
    ) throws -> Self? {
        guard let bytes else { return nil }
        let packet = try Self(bytes, metadataReaderVersion: metadataReaderVersion,
                              jpegSubjectPolicy: metadataReaderVersion == .current ? .review : .ordinary)
        return try packet.referencesExtendedJPEGPacket() ? nil : packet
    }

    package func reparsing(_ bytes: Data?, metadataReaderVersion: ImageMetadataReaderVersion) throws -> Self {
        let packet = try Self(bytes, metadataReaderVersion: metadataReaderVersion,
                              jpegSubjectPolicy: jpegSubjectPolicy)
        guard packet.namedImageSubject == namedImageSubject else { throw XMPStoreError.invalidPacket }
        return packet
    }

    package enum ImageRating {
        case whole(Int)
        case fractional(String)

        package var integer: Int? {
            guard case .whole(let value) = self else { return nil }
            return value
        }
    }

    package func imageRating() throws -> ImageRating? {
        guard let text = try literal(.rating) else { return nil }
        guard let rating = Self.parseRating(text) else { throw XMPProperty.rating.unsupported }
        return rating
    }

    package static func parseRating(_ text: String) -> ImageRating? {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let integer = Int(value) { return (-1...5).contains(integer) ? .whole(integer) : nil }
        guard let parts = value.wholeMatch(of: /([+-]?)([0-9]*)\.([0-9]+)/),
              let whole = parts.2.isEmpty ? 0 : Int(parts.2) else { return nil }
        let isNegative = parts.1 == "-"
        if parts.3.allSatisfy({ $0 == "0" }) {
            let integer = isNegative ? -whole : whole
            return (-1...5).contains(integer) ? .whole(integer) : nil
        }
        guard !isNegative, whole < 5 else { return nil }
        return .fractional(text)
    }

    package func labelText() throws -> String? { try literal(.label) }

    package func photoMechanicReviewLabel() -> String? {
        PhotoMechanicReviewClass.label(try? literal(.photoMechanicColorClass))
    }

    package func photoMechanicReviewTag() -> Bool? {
        if let value = try? literal(.photoMechanicTag) {
            return switch value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "true", "1": true
            case "false", "0": false
            default: nil
            }
        }
        guard !owns(.photoMechanicTag), let prefs = try? literal(.photoMechanicPrefs) else { return nil }
        for entry in prefs.split(separator: ",") {
            switch entry.trimmingCharacters(in: .whitespaces) {
            case "Tagged:1": return true
            case "Tagged:0": return false
            default: continue
            }
        }
        return nil
    }

    package func metadata(normalizesEmptyLabel: Bool = true, forEmbedding: Bool = false) throws -> XMPMetadata {
        let label = try labelText()
        let rating = try imageRating()
        if forEmbedding {
            for key in [XMPProperty.rating, .label, .headline, .credit] {
                if let node = try property(key) { try validateDetachableLiteral(node, key: key) }
            }
            if let node = try property(.keywords) {
                try validateReplaceableArray(node, key: .keywords, kind: .unorderedList, listUsesResources: false)
                guard try !values(.keywords, as: "Bag").contains(where: \.isEmpty) else {
                    throw XMPProperty.keywords.unsupported
                }
            }
        }
        var metadata = try XMPMetadata(
            rating: rating?.integer,
            label: normalizesEmptyLabel && label == "" ? nil : label,
            caption: languageDefault(.caption),
            headline: literal(.headline),
            keywords: values(.keywords, as: "Bag").filter { !$0.isEmpty },
            creator: creatorNames().first,
            credit: literal(.credit),
            copyright: languageDefault(.copyright),
            iptc: forEmbedding ? editorialMetadataForEmbedding() : editorialMetadata()
        )
        if case .fractional(let text) = rating { metadata.fractionalRating = text }
        return metadata
    }

    package static func containerMetadata(
        _ packet: Self?, attribution: ContainerAttribution
    ) -> XMPMetadata {
        var metadata: XMPMetadata
        if let parsed = try? packet?.metadata(normalizesEmptyLabel: false) {
            metadata = parsed
        } else {
            metadata = XMPMetadata(label: try? packet?.labelText())
            if let rating = try? packet?.imageRating() {
                metadata.rating = rating.integer
                if case .fractional(let text) = rating { metadata.fractionalRating = text }
            }
            metadata.iptc[.dateCreated] = try? packet?.editorialValue(.dateCreated)
        }
        func lacksXMP(_ key: XMPProperty) -> Bool {
            guard let packet else { return true }
            return (try? packet.property(key) == nil) == true
        }
        if metadata.caption == nil, lacksXMP(.caption) { metadata.caption = attribution.caption }
        if metadata.creator == nil, lacksXMP(.creator) { metadata.creator = attribution.creator }
        if metadata.copyright == nil, lacksXMP(.copyright) { metadata.copyright = attribution.copyright }
        return metadata
    }

    package func owns(_ key: XMPProperty, in owner: XMLElement? = nil) -> Bool {
        // A duplicate is still stored metadata, even though it cannot be read unambiguously.
        (try? property(key, in: owner) == nil) != true
    }

    package func ownsEditorialField(_ field: IPTCField) -> Bool {
        let descriptor = field.descriptor
        let key = XMPProperty(descriptor.property)
        guard let parent = descriptor.parent else { return owns(key) }
        let parentKey = XMPProperty(parent)
        do {
            guard let container = try property(parentKey) else { return false }
            return owns(key, in: try recordOwner(container, key: parentKey))
        } catch {
            return true
        }
    }

    package func validateJPEGInheritance(caption: Bool, keywords: Bool, editorial: Set<IPTCField>) throws {
        if caption { _ = try languageDefault(.caption) }
        if keywords { _ = try values(.keywords, as: "Bag") }
        for field in editorial { _ = try editorialValue(field) }
    }

    package func readableAuthoritativeFields() -> XMPMetadata {
        let rating = try? imageRating()
        var metadata = XMPMetadata(
            rating: rating?.integer, label: try? labelText(),
            caption: try? languageDefault(.caption), headline: try? literal(.headline),
            keywords: (try? values(.keywords, as: "Bag").filter { !$0.isEmpty }) ?? [],
            creator: try? creatorNames().first, credit: try? literal(.credit),
            copyright: try? languageDefault(.copyright), iptc: editorialMetadata()
        )
        if case .fractional(let text) = rating { metadata.fractionalRating = text }
        return metadata
    }

    package func overlay(_ snapshot: XMPSnapshot, on embedded: XMPMetadata) -> XMPMetadata {
        let sidecar = snapshot.metadata
        func text(_ key: XMPProperty, _ saved: String?, _ fallback: String?) -> String? {
            if let saved { return saved }
            return fallback.flatMap { owns(key) ? nil : $0 }
        }
        let inheritsRating = !sidecar.hasExplicitRating && embedded.hasExplicitRating && !owns(.rating)
        let label = snapshot.hasExplicitLabel ? sidecar.label : embedded.label
        var editorial = sidecar.iptc
        for (field, value) in embedded.iptc where editorial[field] == nil && !ownsEditorialField(field) {
            editorial[field] = value
        }
        var result = XMPMetadata(
            rating: inheritsRating ? embedded.rating : sidecar.rating,
            label: label.flatMap { $0.isEmpty ? nil : $0 },
            caption: text(.caption, sidecar.caption, embedded.caption),
            headline: text(.headline, sidecar.headline, embedded.headline),
            keywords: snapshot.hasExplicitKeywords ? sidecar.keywords : embedded.keywords,
            creator: text(.creator, sidecar.creator, embedded.creator),
            credit: text(.credit, sidecar.credit, embedded.credit),
            copyright: text(.copyright, sidecar.copyright, embedded.copyright),
            iptc: editorial.filter { entry in
                switch entry.value {
                case .text(let text): !text.isEmpty
                case .list(let items): !items.isEmpty
                case .records(let records): !records.isEmpty
                }
            }
        )
        result.fractionalRating = inheritsRating ? embedded.fractionalRating : sidecar.fractionalRating
        return result
    }

    package func hasCompleteSelectionEditorialMetadata(_ snapshot: XMPSnapshot) -> Bool {
        let values = snapshot.metadata
        // Check decoded values before empty fields are normalized away. The empty Creator
        // sequence is the exception because only its first entry is exposed in XMPMetadata.
        return snapshot.version.exists
            && values.caption != nil && values.headline != nil && values.credit != nil && values.copyright != nil
            && snapshot.hasExplicitKeywords && (try? hasExplicitCreator()) == true
            && EditorialMetadataSnapshot.fields.allSatisfy { values.iptc[$0] != nil }
    }

    package func editorialSnapshot(over fallback: EditorialMetadataSnapshot) throws -> EditorialMetadataSnapshot {
        var values = fallback.values
        if owns(.caption) { values.caption = try languageDefault(.caption) }
        if owns(.headline) { values.headline = try literal(.headline) }
        if owns(.credit) { values.credit = try literal(.credit) }
        if owns(.copyright) { values.copyright = try languageDefault(.copyright) }
        if let keywords = try property(.keywords) {
            try validateReplaceableArray(keywords, key: .keywords, kind: .unorderedList, listUsesResources: false)
            values.keywords = try self.values(.keywords, as: "Bag").filter { !$0.isEmpty }
        }
        let creators = try editorialCreators() ?? fallback.creators
        for field in EditorialMetadataSnapshot.fields where ownsEditorialField(field) {
            values.iptc[field] = try editorialValue(field, forEmbedding: true)
        }
        return EditorialMetadataSnapshot(values: values, creators: creators)
    }

    package func hasExplicitKeywords() throws -> Bool { try property(.keywords) != nil }
    package func hasExplicitLabel() throws -> Bool { try property(.label) != nil }
    package func hasExplicitCreator() throws -> Bool { try property(.creator) != nil }

    package func readableJPEGFields(from parsed: XMPMetadata?) -> (metadata: XMPMetadata, hasKeywords: Bool, hasCreator: Bool) {
        let hasKeywords = (try? hasExplicitKeywords()) == true
        let hasCreator = (try? property(.creator)) != nil
        if let parsed { return (parsed, hasKeywords, hasCreator) }

        // An unsupported rating or property can prevent a full XMP read. Keep independently valid fields.
        let keywords = hasKeywords ? (try? values(.keywords, as: "Bag").filter { !$0.isEmpty }) : nil
        let creators = hasCreator ? (try? creatorNames()) : nil
        let metadata = XMPMetadata(
            caption: try? languageDefault(.caption), headline: try? literal(.headline),
            keywords: keywords ?? [], creator: creators?.first,
            credit: try? literal(.credit), copyright: try? languageDefault(.copyright), iptc: editorialMetadata()
        )
        return (metadata, keywords != nil, creators != nil)
    }

    package func templateValues(_ key: XMPProperty, array kind: String? = nil, requiresArray: Bool = false,
                        in owner: XMLElement? = nil) throws -> [String]? {
        guard let node = try property(key, in: owner) else { return nil }
        func validate(_ node: XMLNode, language: Bool = false) throws {
            guard let element = node as? XMLElement else { return }
            let attributes = element.attributes ?? []
            if language {
                guard attributes.count == 1, let lang = attributes.first,
                      Self.matches(lang, name: "lang", uri: Self.xmlNamespace),
                      lang.stringValue?.caseInsensitiveCompare("x-default") == .orderedSame else {
                    throw key.unsupported
                }
            } else if !attributes.isEmpty {
                throw key.unsupported
            }
        }
        try validate(node)
        guard let kind, let list = try propertyArray(node, key: key, kind: kind) else {
            if requiresArray { throw key.unsupported }
            return [try value(node, key: key)]
        }
        try validate(list)
        let entries = Self.elements(list)
        if kind == "Alt", entries.count > 1 { throw key.unsupported }
        return try entries.map {
            try validate($0, language: kind == "Alt")
            return try value($0, key: key)
        }
    }

    package func setTemplateValues(_ key: XMPProperty, values: [String], array kind: String? = nil) {
        if let kind {
            let list = newArray(key, kind: kind)
            for value in values { list.addChild(kind == "Alt" ? languageItem(value) : item(value)) }
        } else {
            newProperty(key).stringValue = values.first ?? ""
        }
    }

    package func setTemplateLiteralAttribute(_ key: XMPProperty, value: String, in owner: XMLElement? = nil) throws {
        guard let description = owner ?? subjects.first else { throw XMPStoreError.invalidPacket }
        try property(key, in: description)?.detach()
        if description.namespace(forPrefix: key.prefix) == nil {
            description.addNamespace(XMLNode.namespace(withName: key.prefix, stringValue: key.namespace) as! XMLNode)
        }
        description.addAttribute(XMLNode.attribute(withName: key.qualifiedName, uri: key.namespace, stringValue: value) as! XMLNode)
    }

    package func templateFieldValues(_ field: IPTCField, array: String?) throws -> [String]? {
        let descriptor = field.descriptor
        var owner: XMLElement?
        if let parent = descriptor.parent {
            let key = XMPProperty(parent)
            guard let container = try property(key) else { return nil }
            owner = try recordOwner(container, key: key)
        }
        let key = XMPProperty(descriptor.property)
        if field.kind == .resource {
            guard let node = try property(key, in: owner) else { return nil }
            if let attributes = (node as? XMLElement)?.attributes, !attributes.isEmpty {
                guard attributes.count == 1, let attribute = attributes.first,
                      Self.matches(attribute, name: "resource", uri: Self.rdfNamespace) else {
                    throw key.unsupported
                }
                try validateTemplateContainer(node, key: key)
            }
            return [try resourceValue(node, key: key)]
        }
        return try templateValues(key, array: array, in: owner)
    }

    package func setTemplateContactValue(_ value: String, field: IPTCField) throws {
        _ = try setEditorialValue(.set(.text(value)), field: field)
    }

    package func templateRecords(_ field: IPTCField, forEmbedding: Bool = false) throws -> [IPTCRecord]? {
        let key = XMPProperty(field.descriptor.property)
        guard field.kind == .orderedRecords || field.kind == .unorderedRecords else { throw key.unsupported }
        guard let node = try property(key) else { return nil }
        let items = try recordItems(node, key: key)
        guard let array = Self.elements(node).first,
              ((node as? XMLElement)?.attributes ?? []).isEmpty, (array.attributes ?? []).isEmpty else {
            throw key.unsupported
        }
        try validateTemplateContainer(node, key: key)
        try validateTemplateContainer(array, key: key)
        var records: [IPTCRecord] = []
        for item in items {
            let owner = try recordOwner(item, key: key)
            try validateRemovedRecord(item, key: key, field: field)
            try validateTemplateContainer(item, key: key)
            if owner !== item {
                guard owner.attribute(forLocalName: "parseType", uri: Self.rdfNamespace) == nil else { throw key.unsupported }
                try validateTemplateContainer(owner, key: key)
            }
            for member in Self.elements(owner) {
                if let collection = Self.elements(member).first {
                    try validateTemplateContainer(member, key: key)
                    try validateTemplateContainer(collection, key: key)
                }
            }
            let decoded = try readRecord(item, key: key, field: field, forEmbedding: forEmbedding)
            let record = forEmbedding ? decoded : Self.populatedTemplateRecord(decoded)
            if forEmbedding, record.fields.isEmpty { throw key.unsupported }
            if !record.fields.isEmpty { records.append(record) }
        }
        guard records.count <= (field.maximumRecordCount ?? .max) else { throw key.unsupported }
        return records
    }

    package func setTemplateRecords(_ field: IPTCField, records: [IPTCRecord]) throws {
        let key = XMPProperty(field.descriptor.property)
        _ = try templateRecords(field)
        guard records.allSatisfy({ Set($0.fields.keys).isSubset(of: field.recordFields) }) else { throw key.unsupported }
        let populated = records.map(Self.populatedTemplateRecord).filter { !$0.fields.isEmpty }
        if field == .artworkOrObjects, !populated.isEmpty {
            // Standalone XMP batch templates use literal attributes and nested RDF descriptions for Artwork.
            try property(key)?.detach()
            let list = newArray(key, kind: "Bag")
            for record in populated {
                let row = rdfElement("li")
                let description = rdfElement("Description")
                row.addChild(description)
                list.addChild(row)
                for member in field.recordFields {
                    guard let value = record.fields[member] else { continue }
                    let memberKey = XMPProperty(member.property)
                    switch (member.kind, value) {
                    case (.text, .text(let text)), (.dateTime, .text(let text)), (.resource, .text(let text)):
                        try setTemplateLiteralAttribute(memberKey, value: text, in: description)
                    default:
                        try setScalar(value, key: memberKey, kind: member.kind, owner: description)
                    }
                }
            }
            return
        }
        try setRecords(populated, for: field, key: key)
        if populated.isEmpty {
            guard let node = try property(key), let array = Self.elements(node).first else { throw key.unsupported }
            let placeholder = rdfElement("li")
            markResource(placeholder)
            array.addChild(placeholder)
        }
    }

    private func validateTemplateContainer(_ node: XMLNode, key: XMPProperty) throws {
        guard (node.children ?? []).allSatisfy({
            $0 is XMLElement || ($0.kind == .text && ($0.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }) else { throw key.unsupported }
    }

    private static func populatedTemplateRecord(_ record: IPTCRecord) -> IPTCRecord {
        IPTCRecord(fields: record.fields.compactMapValues { value in
            switch value {
            case .text(let text): text.isEmpty ? nil : value
            case .list(let entries):
                entries.contains(where: { !$0.isEmpty }) ? .list(entries.filter { !$0.isEmpty }) : nil
            case .records: value
            }
        })
    }

    package func legacyJPEGFields(authoredBy patch: XMPPatch, creatorSequence: [String]?) throws -> [UInt8: JPEGIPTC.FieldEdit] {
        func text(_ value: String?) -> JPEGIPTC.FieldEdit {
            .values(value.flatMap { $0.isEmpty ? nil : [$0] } ?? [])
        }
        func datePart(_ projection: IPTCLegacyDate.Projection) -> JPEGIPTC.FieldEdit {
            switch projection {
            case .clear: .values([])
            case .set(let value): .values([value])
            case .unrepresentable: .unrepresentable
            }
        }
        var fields: [UInt8: JPEGIPTC.FieldEdit] = [:]
        if patch.keywords != .unchanged { fields[25] = .values(try values(.keywords, as: "Bag").filter { !$0.isEmpty }) }
        if let creatorSequence {
            fields[80] = .creatorSequence(creatorSequence)
        } else if patch.creator != .unchanged {
            let names = try creatorNames()
            fields[80] = .values(names.first == "" ? [] : names)
        }
        if patch.headline != .unchanged { fields[105] = try text(literal(.headline)) }
        if patch.credit != .unchanged { fields[110] = try text(literal(.credit)) }
        if patch.copyright != .unchanged { fields[116] = try text(languageDefault(.copyright)) }
        if patch.caption != .unchanged { fields[120] = try text(languageDefault(.caption)) }
        for field in Set(patch.iptc.keys).union(patch.iptcAppends.keys) {
            let descriptor = field.descriptor
            guard let legacy = descriptor.legacyDataset else { continue }
            if legacy.format == .date, let time = descriptor.secondaryLegacyDataset {
                let value = try editorialValue(field)
                let authored: String?
                switch value {
                case .text(let value): authored = value
                case nil: authored = nil
                default: throw XMPProperty(descriptor.property).unsupported
                }
                let projection = IPTCLegacyDate.project(authored)
                fields[legacy.dataset] = datePart(projection.date)
                fields[time.dataset] = datePart(projection.time)
                continue
            }
            switch try editorialValue(field) {
            case .text(let value):
                fields[legacy.dataset] = field == .captionWriter ? .captionWriters(value) : text(value)
            case .list(let values): fields[legacy.dataset] = .values(values)
            case nil: fields[legacy.dataset] = .values([])
            case .records: throw XMPProperty(descriptor.property).unsupported
            }
        }
        return fields
    }

    package func snapshot(version: XMPVersion, forEmbedding: Bool = false) throws -> XMPSnapshot {
        try XMPSnapshot(
            metadata: metadata(forEmbedding: forEmbedding), version: version,
            hasExplicitKeywords: hasExplicitKeywords(), hasExplicitLabel: hasExplicitLabel()
        )
    }

    package func referencesExtendedJPEGPacket() throws -> Bool {
        try referencesProperty("HasExtendedXMP", namespace: "http://ns.adobe.com/xmp/note/")
    }

    package func referencesC2PAManifest() throws -> Bool {
        try referencesProperty("provenance", namespace: "http://purl.org/dc/terms/")
    }

    private func referencesProperty(_ name: String, namespace: String) throws -> Bool {
        let property = "*[local-name()='\(name)']"
        return try document.nodes(forXPath: "//\(property) | //@\(property)").contains {
            $0.xmpNamespaceURI == namespace
        }
    }

    package func tiffData() -> Data {
        // TIFF readers look for the packet wrapper at byte zero. Serialize the XML nodes
        // separately so Foundation cannot prepend an XML declaration before the wrapper.
        let nodes = (document.children ?? []).filter { $0.kind != .processingInstruction || $0.name != "xpacket" }
        let content = nodes.map { $0.xmlString(options: [.nodePreserveAll]) }.joined(separator: "\n")
        return Data("\(Self.packetStart)\n\(content)\n\(Self.packetEnd)".utf8)
    }

    package func apply(
        _ patch: XMPPatch, to before: XMPMetadata, fractionalRating: String?,
        metadataReaderVersion: ImageMetadataReaderVersion = .current, preservesKeywordEntries: Bool = false
    ) throws -> XMPMetadata {
        var after = before
        if let fractionalRating {
            after.rating = nil
            after.fractionalRating = fractionalRating
        } else if patch.rating != .unchanged {
            after.rating = patch.rating.apply(to: before.rating)
            after.fractionalRating = nil
        }
        after.label = patch.label.apply(to: before.label).flatMap { $0.isEmpty ? nil : $0 }
        after.caption = patch.caption.apply(to: before.caption)
        after.headline = patch.headline.apply(to: before.headline)
        after.creator = patch.creator.apply(to: before.creator)
        after.credit = patch.credit.apply(to: before.credit)
        after.copyright = patch.copyright.apply(to: before.copyright)
        switch patch.keywords {
        case .unchanged: break
        case .clear: after.keywords = []
        case .replace(let list):
            after.keywords = list.filter { !$0.isEmpty }
            if !preservesKeywordEntries {
                var seen = Set<String>()
                after.keywords = after.keywords.filter { seen.insert($0).inserted }
            }
        case .append(let list):
            var seen = Set(before.keywords)
            after.keywords += list.filter { !$0.isEmpty && seen.insert($0).inserted }
        }

        if let rating = after.rating, !(-1...5).contains(rating) { throw XMPStoreError.invalidRating }
        for value in [after.label, after.caption, after.headline, after.creator, after.credit, after.copyright].compactMap({ $0 })
            + after.keywords {
            guard value.unicodeScalars.allSatisfy(Self.isXMLCharacter) else { throw XMPStoreError.invalidText }
        }

        if before.rating != after.rating || before.fractionalRating != after.fractionalRating {
            try setLiteral(.rating, after.ratingText)
        }
        if patch.label != .unchanged, try before.label != after.label || !hasExplicitLabel() {
            // A present empty label suppresses any label in the original image.
            try setLiteral(.label, after.label ?? "")
        }
        if before.caption != after.caption { try setLanguageDefault(.caption, after.caption) }
        if before.headline != after.headline { try setLiteral(.headline, after.headline) }
        if before.credit != after.credit { try setLiteral(.credit, after.credit) }
        if before.copyright != after.copyright { try setLanguageDefault(.copyright, after.copyright) }
        if before.creator != after.creator { try setCreator(after.creator) }
        switch patch.keywords {
        case .unchanged: break
        case .clear:
            try removeKeywords()
        case .replace:
            if try before.keywords != after.keywords || !hasExplicitKeywords() {
                try replaceKeywords(after.keywords)
            }
        case .append:
            if before.keywords != after.keywords {
                try appendKeywords(Array(after.keywords.dropFirst(before.keywords.count)))
            }
        }
        let iptcChanges = patch.iptc
        let iptcAppends = patch.iptcAppends
        if !iptcChanges.isEmpty || !iptcAppends.isEmpty {
            var editorial = before.iptc
            for field in IPTCField.allCases {
                if let addition = iptcAppends[field] {
                    editorial[field] = try appendEditorialValue(addition, field: field, metadataReaderVersion: metadataReaderVersion)
                } else if let change = iptcChanges[field] {
                    editorial[field] = try setEditorialValue(change, field: field, metadataReaderVersion: metadataReaderVersion)
                }
            }
            after.iptc = editorial
        }
        return after
    }

    private var subjects: [XMLElement] {
        Self.elements(rdf).filter {
            Self.imageSubjectURI($0, recognizesLegacyJPEGAbout: jpegSubjectPolicy != .ordinary) == (namedImageSubject ?? "")
        }
    }

    private static func imageSubjectURI(_ node: XMLElement, recognizesLegacyJPEGAbout: Bool = false) -> String? {
        guard matches(node, name: "Description", uri: rdfNamespace),
              node.attribute(forLocalName: "nodeID", uri: rdfNamespace) == nil,
              node.attribute(forLocalName: "ID", uri: rdfNamespace) == nil else { return nil }
        if let subject = node.attribute(forLocalName: "about", uri: rdfNamespace)?.stringValue { return subject }
        if recognizesLegacyJPEGAbout, let about = node.attributes?.first(where: { $0.name == "about" }) {
            return about.stringValue
        }
        return ""
    }

    private static func isNamedImageUUID(_ value: String) -> Bool {
        value.wholeMatch(of: /(?i:urn:uuid:|uuid:)[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}/) != nil
    }

    private static func elements(_ node: XMLNode) -> [XMLElement] {
        (node.children ?? []).compactMap { $0 as? XMLElement }
    }

    private static func matches(_ node: XMLNode, name: String, uri: String) -> Bool {
        node.localName == name && node.xmpNamespaceURI == uri
    }

    package static func isXMLCharacter(_ scalar: Unicode.Scalar) -> Bool {
        let code = scalar.value
        return code == 9 || code == 10 || code == 13
            || (0x20...0xD7FF).contains(code)
            || (0xE000...0xFFFD).contains(code)
            || (0x10000...0x10FFFF).contains(code)
    }

    private func storedEditorialCandidates() -> Set<IPTCField> {
        var candidates: Set<IPTCField> = []
        for subject in subjects {
            for node in (subject.attributes ?? []) + Self.elements(subject) {
                if let uri = node.xmpNamespaceURI, let name = node.localName, let fields = Self.editorialFieldsByRoot[uri]?[name] {
                    candidates.formUnion(fields)
                }
            }
        }
        return candidates
    }

    private func editorialMetadata() -> [IPTCField: IPTCValue] {
        var result: [IPTCField: IPTCValue] = [:]
        for field in storedEditorialCandidates() {
            result[field] = try? editorialValue(field)
        }
        return result
    }

    private func editorialMetadataForEmbedding() throws -> [IPTCField: IPTCValue] {
        let candidates = storedEditorialCandidates()
        var result: [IPTCField: IPTCValue] = [:]
        var validatedGroups: Set<String> = []
        for field in IPTCField.allCases where candidates.contains(field) {
            if let parent = field.descriptor.parent, validatedGroups.insert(parent.qualifiedName).inserted {
                try validateEditorialGroupForEmbedding(parent, fields: candidates)
            }
            result[field] = try editorialValue(field, forEmbedding: true)
        }
        return result
    }

    private func validateEditorialGroupForEmbedding(_ parent: IPTCXMPName, fields: Set<IPTCField>) throws {
        let key = XMPProperty(parent)
        guard let container = try property(key) else { return }
        let owner = try recordOwner(container, key: key)
        if container !== owner {
            try validateDetachableContainer(container, key: key)
            guard owner.attribute(forLocalName: "parseType", uri: Self.rdfNamespace) == nil else { throw key.unsupported }
        }
        try validateTemplateContainer(owner, key: key)
        let members = fields.map(\.descriptor).filter { $0.parent == parent }.map(\.property)
        for node in (owner.attributes ?? []) + Self.elements(owner) {
            if Self.matches(node, name: "parseType", uri: Self.rdfNamespace) { continue }
            guard members.contains(where: { Self.matches(node, name: $0.name, uri: $0.namespace) }) else {
                throw key.unsupported
            }
        }
    }

    package func editorialValue(_ field: IPTCField, forEmbedding: Bool = false) throws -> IPTCValue? {
        let descriptor = field.descriptor
        let key = XMPProperty(descriptor.property)
        var owner: XMLElement?
        if let parent = descriptor.parent {
            let parentKey = XMPProperty(parent)
            guard let container = try property(parentKey) else { return nil }
            owner = try recordOwner(container, key: parentKey)
        }
        guard let node = try property(key, in: owner) else { return nil }
        switch field.kind {
        case .orderedRecords, .unorderedRecords:
            if forEmbedding {
                // A typed record projects only its known members and default-language values.
                return try templateRecords(field, forEmbedding: true).map(IPTCValue.records)
            }
            let items = try recordItems(node, key: key)
            return .records(try items.map { try readRecord($0, key: key, field: field) })
        default:
            if forEmbedding {
                switch field.kind {
                case .localizedText:
                    break // Validated and merged with the full language alternatives.
                case .orderedList, .unorderedList:
                    try validateReplaceableArray(node, key: key, kind: field.kind, listUsesResources: false)
                case .resource:
                    try validateDetachableLiteral(node, key: key) {
                        Self.matches($0, name: "resource", uri: Self.rdfNamespace)
                    }
                default:
                    try validateDetachableLiteral(node, key: key)
                }
            }
            let decoded = try scalarValue(node, key: key, kind: field.kind)
            if forEmbedding, case .list(let entries) = decoded,
               entries.contains(where: { !Self.canKeepEditorialListEntry($0, field: field, allowsSupplementalBlanks: true) }) {
                throw key.unsupported
            }
            return decoded
        }
    }

    package func preserveSupplementalCategorySpaces() {
        let key = XMPProperty.supplementalCategories
        guard let node = try? property(key), let list = try? propertyArray(node, key: key, kind: "Bag") else { return }
        for (index, node) in (list.children ?? []).enumerated() {
            guard let member = node as? XMLElement, let name = member.name,
                  Self.isLiteralSupplementalCategorySpace(member) else { continue }
            // A fresh node avoids doubling Foundation's retained whitespace during serialization.
            let restored = XMLElement(name: name, stringValue: SupplementalCategorySlot.blank)
            restored.namespaces = member.namespaces?.compactMap { $0.copy() as? XMLNode }
            restored.attributes = member.attributes?.compactMap { $0.copy() as? XMLNode }
            list.replaceChild(at: index, with: restored)
        }
    }

    private static func isLiteralSupplementalCategorySpace(_ member: XMLNode) -> Bool {
        guard matches(member, name: "li", uri: rdfNamespace), let name = member.name,
              (member.children ?? []).isEmpty else { return false }
        // Foundation discards the text node but retains its original spacing for this serialization option.
        return member.xmlString(options: [.nodePreserveWhitespace]).hasSuffix("> </\(name)>")
    }

    private func scalarValue(_ node: XMLNode, key: XMPProperty, kind: IPTCFieldKind, listUsesResources: Bool = false) throws -> IPTCValue? {
        switch kind {
        case .localizedText:
            return try languageDefault(node, key: key).map(IPTCValue.text)
        case .resource:
            return .text(try resourceValue(node, key: key))
        case .orderedList, .unorderedList:
            let tag = kind == .orderedList ? "Seq" : "Bag"
            let items: [XMLNode]
            if let list = try propertyArray(node, key: key, kind: tag) { items = Self.elements(list) }
            else { items = [node] }
            let preservesSpaces = preservesSupplementalCategoryPositions
                && key.name == XMPProperty.supplementalCategories.name && key.namespace == XMPProperty.supplementalCategories.namespace
            return .list(try items.map {
                if listUsesResources { return try resourceValue($0, key: key) }
                let text = try value($0, key: key)
                if preservesSpaces, text.isEmpty, Self.isLiteralSupplementalCategorySpace($0) { return SupplementalCategorySlot.blank }
                return text
            })
        case .text, .multilineText, .dateTime, .integer:
            return .text(try value(node, key: key))
        case .orderedRecords, .unorderedRecords:
            throw key.unsupported
        }
    }

    private func resourceValue(_ node: XMLNode, key: XMPProperty) throws -> String {
        if let uri = (node as? XMLElement)?.attribute(forLocalName: "resource", uri: Self.rdfNamespace) {
            guard Self.elements(node).isEmpty, (node.stringValue ?? "").isEmpty else { throw key.unsupported }
            return uri.stringValue ?? ""
        }
        return try value(node, key: key)
    }

    package func creatorIdentity(beforeAppending addition: IPTCValue) throws -> IPTCValue? {
        let field = IPTCField.creatorIdentity
        let key = XMPProperty(field.descriptor.property)
        guard let node = try property(key) else { return nil }
        let existing = try scalarValue(node, key: key, kind: field.kind)
        // A duplicate-only append can leave the original qualified property where it is.
        if try Self.mergedEditorialAppend(addition, field: field, after: existing,
                                         metadataReaderVersion: .creatorIdentityTemplateAppend) != existing {
            try validateReplaceableArray(node, key: key, kind: field.kind, listUsesResources: false)
        }
        return existing
    }

    package func inheritedEditorialAppends(
        _ additions: [IPTCField: IPTCValue], version: ImageMetadataReaderVersion
    ) throws -> [IPTCField: IPTCValue] {
        var inherited: [IPTCField: IPTCValue] = [:]
        for (field, addition) in additions.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
            guard let existing = try editorialValue(field) else { continue }
            // A no-op can leave the original packet authoritative. Writing a new property must preserve its contents.
            if try Self.mergedEditorialAppend(addition, field: field, after: existing, metadataReaderVersion: version) != existing {
                _ = try editorialValue(field, forEmbedding: true)
            }
            inherited[field] = existing
        }
        return inherited
    }

    package static func mergedEditorialAppend(
        _ addition: IPTCValue, field: IPTCField, after existing: IPTCValue?, metadataReaderVersion: ImageMetadataReaderVersion
    ) throws -> IPTCValue? {
        let key = XMPProperty(field.descriptor.property)
        switch (field.kind, addition) {
        case (.text, .text(let text)) where field == .captionWriter:
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return existing }
            if let existing {
                guard case .text(let prior) = existing else { throw key.unsupported }
                if !prior.isEmpty { return .text(prior + "; " + text) }
            }
            return .text(text)
        case (.orderedList, .list(let entries)), (.unorderedList, .list(let entries)):
            let existingValues: [String]
            if let existing {
                guard case .list(let values) = existing else { throw key.unsupported }
                existingValues = values
            } else {
                existingValues = []
            }
            let populated = entries.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            if field == .creatorIdentity, metadataReaderVersion.deduplicatesCreatorIdentityAppend, !populated.isEmpty {
                var seen = Set<String>()
                return .list((existingValues + populated).filter { seen.insert($0).inserted })
            }
            var seen = Set(existingValues)
            let added = field.kind == .unorderedList ? populated.filter { seen.insert($0).inserted } : populated
            return added.isEmpty ? existing : .list(existingValues + added)
        case (.orderedRecords, .records(let rows)), (.unorderedRecords, .records(let rows)):
            let added = rows.filter { !$0.fields.isEmpty }
            guard !added.isEmpty else { return existing }
            if let existing {
                guard case .records(let prior) = existing else { throw key.unsupported }
                return .records(prior + added)
            }
            return .records(added)
        default:
            throw key.unsupported
        }
    }

    private func appendEditorialValue(
        _ addition: IPTCValue, field: IPTCField, metadataReaderVersion: ImageMetadataReaderVersion
    ) throws -> IPTCValue? {
        let current = try editorialValue(field)
        guard let merged = try Self.mergedEditorialAppend(
            addition, field: field, after: current, metadataReaderVersion: metadataReaderVersion
        ), merged != current else {
            return current
        }
        let descriptor = field.descriptor
        let key = XMPProperty(descriptor.property)
        // Append to a real array in place to preserve qualifiers and attributes on every original item.
        if descriptor.parent == nil, case .list(let values) = merged, case .list(let original)? = current,
           values.starts(with: original), let node = try property(key), let list = try propertyArray(node, key: key, kind: field.kind == .orderedList ? "Seq" : "Bag") {
            for entry in values.dropFirst(original.count) {
                try validateEditorialText(entry)
                list.addChild(item(entry))
            }
            guard try editorialValue(field) == merged else { throw key.unsupported }
            return merged
        }
        return try setEditorialValue(.set(merged), field: field, metadataReaderVersion: metadataReaderVersion)
    }

    private static func canKeepEditorialListEntry(_ value: String, field: IPTCField, allowsSupplementalBlanks: Bool) -> Bool {
        if field == .supplementalCategories, allowsSupplementalBlanks, value == SupplementalCategorySlot.blank { return true }
        return !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func setEditorialValue(
        _ change: XMPChange<IPTCValue>, field: IPTCField, metadataReaderVersion: ImageMetadataReaderVersion = .current
    ) throws -> IPTCValue? {
        let descriptor = field.descriptor
        let key = XMPProperty(descriptor.property)
        let current = try editorialValue(field)
        var replacement: IPTCValue
        switch change {
        case .unchanged: return current
        case .set(let value): replacement = value
        case .clear:
            switch field.kind {
            case .orderedList, .unorderedList: replacement = .list([])
            case .orderedRecords, .unorderedRecords: replacement = .records([])
            default: replacement = .text("")
            }
        }
        if case .list(let entries) = replacement {
            replacement = .list(entries.filter {
                Self.canKeepEditorialListEntry($0, field: field,
                                               allowsSupplementalBlanks: metadataReaderVersion.preservesSupplementalCategoryPositions)
            })
        }
        if case .records(let rows) = replacement {
            replacement = .records(rows.filter { !$0.fields.isEmpty })
        }
        if case .text(let text) = replacement, !text.isEmpty {
            if field == .photoMechanicColorClass, Int(text).map({ (0...8).contains($0) }) != true { throw key.unsupported }
            if field == .photoMechanicTag, !["true", "false"].contains(text.lowercased()) { throw key.unsupported }
        }
        let literalComparison = metadataReaderVersion.writesMissingJPEGLegacyFields
        guard literalComparison ? !field.hasSameLiteralValue(current, replacement) : current != replacement else { return current }
        var owner: XMLElement?
        if let parent = descriptor.parent {
            let parentKey = XMPProperty(parent)
            if let container = try property(parentKey) {
                owner = try recordOwner(container, key: parentKey, forWriting: true)
            } else {
                let container = newProperty(parentKey)
                markResource(container)
                owner = container
            }
        }
        switch field.kind {
        case .orderedRecords, .unorderedRecords:
            guard case .records(let records) = replacement else { throw key.unsupported }
            try setRecords(records, for: field, key: key)
        default:
            try setScalar(replacement, key: key, kind: field.kind, owner: owner)
        }
        guard let saved = try editorialValue(field),
              literalComparison ? field.hasSameLiteralValue(saved, replacement) : saved == replacement else { throw key.unsupported }
        return saved
    }

    private func setScalar(_ replacement: IPTCValue, key: XMPProperty, kind: IPTCFieldKind, owner: XMLElement?, listUsesResources: Bool = false) throws {
        let existing = try property(key, in: owner)
        switch (kind, replacement) {
        case (.orderedList, .list(let entries)), (.unorderedList, .list(let entries)):
            for entry in entries { try validateEditorialText(entry) }
            if let existing { try validateReplaceableArray(existing, key: key, kind: kind, listUsesResources: listUsesResources) }
            existing?.detach()
            let list = newArray(key, kind: kind == .orderedList ? "Seq" : "Bag", in: owner)
            for entry in entries {
                if listUsesResources {
                    let member = rdfElement("li")
                    addResource(entry, to: member)
                    list.addChild(member)
                } else {
                    list.addChild(item(entry))
                }
            }
        case (.localizedText, .text(let text)):
            try validateEditorialText(text)
            try setLanguageDefault(key, text, in: owner)
        case (.resource, .text(let text)):
            try validateEditorialText(text)
            if let existing = existing as? XMLElement,
               let uri = existing.attribute(forLocalName: "resource", uri: Self.rdfNamespace) {
                uri.stringValue = text
            } else if let existing {
                existing.stringValue = text
            } else {
                addResource(text, to: newProperty(key, in: owner))
            }
        case (.text, .text(let text)), (.multilineText, .text(let text)), (.dateTime, .text(let text)), (.integer, .text(let text)):
            try validateEditorialText(text)
            if kind == .integer, !text.isEmpty, Int(text) == nil { throw key.unsupported }
            (existing ?? newProperty(key, in: owner)).stringValue = text
        default:
            throw key.unsupported
        }
    }

    private func validateEditorialText(_ text: String) throws {
        guard text.unicodeScalars.allSatisfy(Self.isXMLCharacter) else { throw XMPStoreError.invalidText }
    }

    private func validateReplaceableArray(_ node: XMLNode, key: XMPProperty, kind: IPTCFieldKind, listUsesResources: Bool) throws {
        let tag = kind == .orderedList ? "Seq" : "Bag"
        let members: [XMLNode]
        if let list = try propertyArray(node, key: key, kind: tag) {
            try validateDetachableContainer(node, key: key)
            try validateDetachableContainer(list, key: key)
            members = Self.elements(list)
        } else {
            members = [node]
        }
        for member in members {
            try validateDetachableLiteral(member, key: key) {
                listUsesResources && Self.matches($0, name: "resource", uri: Self.rdfNamespace)
            }
        }
    }

    private func validateDetachableContainer(_ node: XMLNode, key: XMPProperty) throws {
        guard ((node as? XMLElement)?.attributes ?? []).isEmpty else { throw key.unsupported }
        try validateTemplateContainer(node, key: key)
    }

    private func validateDetachableLiteral(
        _ node: XMLNode, key: XMPProperty, allowingAttribute: (XMLNode) -> Bool = { _ in false }
    ) throws {
        guard ((node as? XMLElement)?.attributes ?? []).allSatisfy(allowingAttribute),
              (node.children ?? []).allSatisfy({ $0.kind == .text }) else { throw key.unsupported }
    }

    private func recordOwner(_ node: XMLNode, key: XMPProperty, forWriting: Bool = false) throws -> XMLElement {
        guard let element = node as? XMLElement else { throw key.unsupported }
        let children = Self.elements(element)
        if let resource = element.attribute(forLocalName: "parseType", uri: Self.rdfNamespace) {
            guard resource.stringValue == "Resource" else { throw key.unsupported }
            return element
        }
        if children.count == 1, let description = children.first,
           Self.matches(description, name: "Description", uri: Self.rdfNamespace) { return description }
        guard children.allSatisfy({ $0.uri != Self.rdfNamespace }) else { throw key.unsupported }
        guard forWriting else { return element }

        // Property attributes on an empty element describe an implicit resource. Adding
        // children requires an explicit resource so the original properties remain valid RDF.
        let attributes = element.attributes ?? []
        guard children.isEmpty, (element.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              attributes.allSatisfy({ attribute in
                  if attribute.xmpNamespaceURI == Self.rdfNamespace { return attribute.localName == "ID" }
                  return attribute.xmpNamespaceURI != nil
              }) else { throw key.unsupported }
        let description = rdfElement("Description")
        for attribute in attributes where attribute.xmpNamespaceURI != Self.xmlNamespace && attribute.xmpNamespaceURI != Self.rdfNamespace {
            attribute.detach()
            description.addAttribute(attribute)
        }
        element.addChild(description)
        return description
    }

    private func recordItems(_ node: XMLNode, key: XMPProperty) throws -> [XMLElement] {
        let children = Self.elements(node)
        guard let tag = children.first?.localName, ["Seq", "Bag"].contains(tag),
              let list = try propertyArray(node, key: key, kind: tag) else { throw key.unsupported }
        return Self.elements(list)
    }

    private func readRecord(
        _ node: XMLElement, key: XMPProperty, field: IPTCField, forEmbedding: Bool = false
    ) throws -> IPTCRecord {
        let owner = try recordOwner(node, key: key)
        var result = IPTCRecord()
        for member in field.recordFields {
            let memberKey = XMPProperty(member.property)
            if let value = try property(memberKey, in: owner) {
                if forEmbedding {
                    switch member.kind {
                    case .localizedText:
                        _ = try languageTexts(value, key: memberKey, isSource: true)
                    case .orderedList, .unorderedList:
                        break // Validated when checking the structure.
                    default:
                        try validateDetachableLiteral(value, key: memberKey) {
                            member.kind == .resource && Self.matches($0, name: "resource", uri: Self.rdfNamespace)
                        }
                    }
                }
                let decoded = try scalarValue(value, key: memberKey, kind: member.kind, listUsesResources: member.listContainsResources)
                if forEmbedding, member.kind == .localizedText, decoded == nil { throw memberKey.unsupported }
                result.fields[member] = decoded
            }
        }
        return result
    }

    private func setRecords(_ records: [IPTCRecord], for field: IPTCField, key: XMPProperty) throws {
        guard records.count <= (field.maximumRecordCount ?? .max),
              records.allSatisfy({ Set($0.fields.keys).isSubset(of: field.recordFields) }) else { throw key.unsupported }
        if field == .registryEntries {
            let requiredFields: [IPTCRecordField] = [.registryOrganizationID, .registryItemID]
            guard records.allSatisfy({ record in
                requiredFields.allSatisfy {
                    if case .text(let text) = record.fields[$0] { return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                    return false
                }
            }) else { throw key.unsupported }
        }
        let existing = try property(key)
        let oldList = existing.flatMap { Self.elements($0).first }
        guard ((existing as? XMLElement)?.attributes ?? []).isEmpty, (oldList?.attributes ?? []).isEmpty else {
            throw key.unsupported
        }
        let originals = try existing.map { try recordItems($0, key: key) } ?? []
        let values = try originals.map { try readRecord($0, key: key, field: field) }
        let matches = matchRecords(records, to: values)
        let retained = Set(matches.compactMap(\.self))
        for index in values.indices where !retained.contains(index) {
            try validateRemovedRecord(originals[index], key: key, field: field)
            // A removal cannot identify which indistinguishable row the editor selected.
            for duplicate in retained where values[duplicate] == values[index] {
                try validateRemovedRecord(originals[duplicate], key: key, field: field)
            }
        }
        let list = oldList ?? newArray(key, kind: field.kind == .orderedRecords ? "Seq" : "Bag")
        for original in originals { original.detach() }
        for (record, match) in zip(records, matches) {
            let node = match.map { originals[$0] } ?? rdfElement("li")
            if match == nil { markResource(node) }
            list.addChild(node)
            if let match, record == values[match] { continue }
            let owner = try recordOwner(node, key: key, forWriting: true)
            for member in field.recordFields {
                let previous = match.flatMap { values[$0].fields[member] }
                let replacement = record.fields[member]
                guard previous != replacement else { continue }
                let memberKey = XMPProperty(member.property)
                if let replacement {
                    try setScalar(replacement, key: memberKey, kind: member.kind, owner: owner, listUsesResources: member.listContainsResources)
                } else if let current = try property(memberKey, in: owner) {
                    try validateRemovedMember(current, key: memberKey, field: member)
                    current.detach()
                }
            }
        }
    }

    private func matchRecords(_ records: [IPTCRecord], to originals: [IPTCRecord]) -> [Int?] {
        var matches = records.indices.map { index -> Int? in
            originals.indices.contains(index) && originals[index] == records[index] ? index : nil
        }
        let sameIndex = Set(matches.compactMap(\.self))
        let otherOriginals = originals.indices.filter { !sameIndex.contains($0) }
        let otherRecords = records.indices.filter { matches[$0] == nil }
        for index in otherRecords {
            let candidates = otherOriginals.filter { originals[$0] == records[index] }
            if candidates.count == 1, otherRecords.count(where: { records[$0] == records[index] }) == 1 {
                matches[index] = candidates.first
            }
        }

        // A changed row may keep opaque RDF only when its position and a retained modeled
        // value still identify it. Avoid transferring qualifiers to a removed or new row.
        guard records.count == originals.count else { return matches }
        let moved = Set(matches.compactMap(\.self))
        let remainingOriginals = otherOriginals.filter { !moved.contains($0) }
        let remainingRecords = otherRecords.filter { matches[$0] == nil }
        for index in remainingRecords where remainingOriginals.contains(index) {
            let anchor = originals[index].fields.contains { member, value in
                guard records[index].fields[member] == value else { return false }
                switch value {
                case .text(let text): guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
                case .list(let list): guard !list.isEmpty else { return false }
                case .records: return false
                }
                return remainingOriginals.count(where: { originals[$0].fields[member] == value }) == 1
                    && remainingRecords.count(where: { records[$0].fields[member] == value }) == 1
            }
            if anchor { matches[index] = index }
        }
        return matches
    }

    private func validateRemovedRecord(_ node: XMLElement, key: XMPProperty, field: IPTCField) throws {
        let owner = try recordOwner(node, key: key)
        if owner !== node, !(node.attributes ?? []).isEmpty { throw key.unsupported }
        for element in (owner.attributes ?? []) + Self.elements(owner) {
            if Self.matches(element, name: "parseType", uri: Self.rdfNamespace) { continue }
            guard let member = field.recordFields.first(where: { Self.matches(element, name: $0.property.name, uri: $0.property.namespace) })
            else { throw key.unsupported }
            try validateRemovedMember(element, key: XMPProperty(member.property), field: member)
        }
    }

    private func validateRemovedMember(_ node: XMLNode, key: XMPProperty, field: IPTCRecordField) throws {
        let attributes = (node as? XMLElement)?.attributes ?? []
        guard attributes.allSatisfy({ field.kind == .resource && Self.matches($0, name: "resource", uri: Self.rdfNamespace) })
        else { throw key.unsupported }
        if field.kind == .localizedText, let alt = try propertyArray(node, key: key, kind: "Alt") {
            let original = try defaultEntry(in: alt, key: key)
            guard (alt.attributes ?? []).isEmpty,
                  Self.elements(alt).allSatisfy({ member in
                      original === member && (member.attributes ?? []).allSatisfy {
                          Self.matches($0, name: "lang", uri: Self.xmlNamespace)
                      }
                  }) else { throw key.unsupported }
        }
        if field.kind == .orderedList || field.kind == .unorderedList {
            try validateReplaceableArray(node, key: key, kind: field.kind, listUsesResources: field.listContainsResources)
        }
    }

    private func markResource(_ element: XMLElement) {
        element.addAttribute(XMLNode.attribute(withName: "rdf:parseType", stringValue: "Resource") as! XMLNode)
    }

    private func addResource(_ uri: String, to element: XMLElement) {
        element.addAttribute(XMLNode.attribute(withName: "rdf:resource", stringValue: uri) as! XMLNode)
    }

    private func property(_ key: XMPProperty, in owner: XMLElement? = nil) throws -> XMLNode? {
        let nodes = (owner.map { [$0] } ?? subjects).flatMap { description in
            (description.attributes ?? []).filter { Self.matches($0, name: key.name, uri: key.namespace) }
                + Self.elements(description).filter { Self.matches($0, name: key.name, uri: key.namespace) }
        }
        guard nodes.count <= 1 else { throw key.unsupported }
        return nodes.first
    }

    private func value(_ node: XMLNode, key: XMPProperty) throws -> String {
        guard Self.elements(node).isEmpty,
              (node as? XMLElement)?.attribute(forLocalName: "resource", uri: Self.rdfNamespace) == nil,
              (node as? XMLElement)?.attribute(forLocalName: "parseType", uri: Self.rdfNamespace) == nil else {
            throw key.unsupported
        }
        return node.stringValue ?? ""
    }

    private func literal(_ key: XMPProperty) throws -> String? {
        guard let node = try property(key) else { return nil }
        return try value(node, key: key)
    }

    private func setLiteral(_ key: XMPProperty, _ replacement: String?) throws {
        let current = try property(key)
        if let replacement {
            if let current {
                _ = try value(current, key: key)
                current.stringValue = replacement
            } else {
                newProperty(key).stringValue = replacement
            }
        } else if let current {
            try validateDetachableLiteral(current, key: key)
            current.detach()
        }
    }

    private func propertyArray(_ node: XMLNode, key: XMPProperty, kind: String) throws -> XMLElement? {
        let children = Self.elements(node)
        guard !children.isEmpty else { return nil }
        guard children.count == 1, let list = children.first,
              Self.matches(list, name: kind, uri: Self.rdfNamespace),
              Self.elements(list).allSatisfy({ Self.matches($0, name: "li", uri: Self.rdfNamespace) }) else {
            throw key.unsupported
        }
        return list
    }

    private func languageDefault(_ key: XMPProperty) throws -> String? {
        guard let node = try property(key) else { return nil }
        return try languageDefault(node, key: key)
    }

    private func languageDefault(_ node: XMLNode, key: XMPProperty) throws -> String? {
        guard let list = try propertyArray(node, key: key, kind: "Alt") else {
            return try value(node, key: key)
        }
        guard let entry = try defaultEntry(in: list, key: key) else { return nil }
        return try value(entry, key: key)
    }

    private func defaultEntry(in list: XMLElement, key: XMPProperty) throws -> XMLElement? {
        let entries = Self.elements(list).filter {
            let lang = $0.attribute(forLocalName: "lang", uri: Self.xmlNamespace) ?? $0.attribute(forName: "xml:lang")
            return lang?.stringValue?.caseInsensitiveCompare("x-default") == .orderedSame
        }
        guard entries.count <= 1 else { throw key.unsupported }
        return entries.first
    }

    package func languagesForEmbedding() throws -> [SavedLanguageProperty] {
        try Self.embeddingLanguageFields.compactMap { field in
            guard let node = try property(field.key) else { return nil }
            var entries = try languageTexts(node, key: field.key, isSource: true)
            if let defaultIndex = entries.firstIndex(where: { $0.identifier == "x-default" }) {
                let entry = entries.remove(at: defaultIndex)
                entries.insert(.init(language: "x-default", value: entry.value), at: 0)
            }
            return SavedLanguageProperty(field: field, entries: entries)
        }
    }

    package func verifyEmbeddingLanguages(_ expected: [SavedLanguageProperty]) throws {
        for item in expected {
            let key = item.field.key
            guard let stored = try property(key), try languageTexts(stored, key: key) == item.entries else {
                throw XMPStoreError.invalidPacket
            }
        }
    }

    package func mergeEmbeddingLanguages(
        _ saved: SavedLanguageProperty
    ) throws -> (property: SavedLanguageProperty, changed: Bool) {
        let key = saved.field.key
        var entries = saved.entries
        if let existing = try property(key) {
            if let list = try propertyArray(existing, key: key, kind: "Alt") {
                let result = try mergeEmbeddingLanguageList(list, entries: entries, key: key,
                                                            preservesDefault: saved.preservesDefault == true)
                return (SavedLanguageProperty(field: saved.field, entries: result.entries), result.changed)
            }
            let previous = try languageTexts(existing, key: key)
            if saved.preservesDefault == true, saved.defaultText == nil,
               let previousDefault = previous.first(where: { $0.identifier == "x-default" }) {
                entries.insert(previousDefault, at: 0)
            }
            if previous == entries { return (.init(field: saved.field, entries: entries), false) }
            try validateDetachableLiteral(existing, key: key)
            existing.detach()
        }
        let list = newArray(key, kind: "Alt")
        for entry in entries {
            list.addChild(languageItem(entry.value, language: entry.language))
        }
        return (.init(field: saved.field, entries: entries), true)
    }

    private func mergeEmbeddingLanguageList(
        _ list: XMLElement, entries: [SavedLanguageProperty.Text], key: XMPProperty, preservesDefault: Bool
    ) throws -> (entries: [SavedLanguageProperty.Text], changed: Bool) {
        let current = try languageNodes(in: list, key: key, isSource: false)
        var incoming = Dictionary(uniqueKeysWithValues: entries.map { ($0.identifier, $0.value) })
        var merged: [SavedLanguageProperty.Text] = []
        var existingDefault: XMLElement?
        var changed = false
        for (node, original) in current {
            if let value = incoming.removeValue(forKey: original.identifier) {
                if value != original.value {
                    try validateDetachableLiteral(node, key: key, allowingAttribute: Self.isLanguageAttribute)
                    node.stringValue = value
                    changed = true
                }
                merged.append(.init(language: original.language, value: value))
                if original.identifier == "x-default" { existingDefault = node }
            } else if original.identifier == "x-default" && !preservesDefault {
                try validateDetachableLiteral(node, key: key, allowingAttribute: Self.isLanguageAttribute)
                node.detach()
                changed = true
            } else {
                merged.append(original)
            }
        }
        for entry in entries where incoming[entry.identifier] != nil {
            let member = languageItem(entry.value, language: entry.language)
            if entry.identifier == "x-default" {
                list.insertChild(member, at: 0)
                merged.insert(entry, at: 0)
            } else {
                list.addChild(member)
                merged.append(entry)
            }
            changed = true
        }
        if let existingDefault, let index = merged.firstIndex(where: { $0.identifier == "x-default" }), index != 0 {
            existingDefault.detach()
            list.insertChild(existingDefault, at: 0)
            let entry = merged.remove(at: index)
            merged.insert(entry, at: 0)
            changed = true
        }
        return (merged, changed)
    }

    private func languageTexts(
        _ node: XMLNode, key: XMPProperty, isSource: Bool = false
    ) throws -> [SavedLanguageProperty.Text] {
        guard let list = try propertyArray(node, key: key, kind: "Alt") else {
            if isSource { try validateDetachableLiteral(node, key: key) }
            return [.init(language: "x-default", value: try value(node, key: key))]
        }
        if isSource {
            try validateDetachableContainer(node, key: key)
            try validateDetachableContainer(list, key: key)
        }
        return try languageNodes(in: list, key: key, isSource: isSource).map(\.1)
    }

    private func languageNodes(
        in list: XMLElement, key: XMPProperty, isSource: Bool
    ) throws -> [(XMLElement, SavedLanguageProperty.Text)] {
        var seen: Set<String> = []
        return try Self.elements(list).map { node in
            let attribute = node.attribute(forLocalName: "lang", uri: Self.xmlNamespace) ?? node.attribute(forName: "xml:lang")
            guard let language = attribute?.stringValue, !language.isEmpty,
                  !language.contains(where: \.isWhitespace), seen.insert(language.lowercased()).inserted else {
                throw key.unsupported
            }
            if isSource { try validateDetachableLiteral(node, key: key, allowingAttribute: Self.isLanguageAttribute) }
            return (node, .init(language: language, value: try value(node, key: key)))
        }
    }

    private static func isLanguageAttribute(_ attribute: XMLNode) -> Bool {
        Self.matches(attribute, name: "lang", uri: Self.xmlNamespace) || attribute.name == "xml:lang"
    }

    private func setLanguageDefault(_ key: XMPProperty, _ replacement: String?, in owner: XMLElement? = nil) throws {
        let existing = try property(key, in: owner)
        if let existing, let list = try propertyArray(existing, key: key, kind: "Alt") {
            let entry = try defaultEntry(in: list, key: key)
            if let replacement {
                if let entry {
                    _ = try value(entry, key: key)
                    entry.stringValue = replacement
                } else {
                    list.insertChild(languageItem(replacement), at: 0)
                }
            } else if let entry {
                try validateDetachableLiteral(entry, key: key) {
                    Self.matches($0, name: "lang", uri: Self.xmlNamespace) || $0.name == "xml:lang"
                }
                if Self.elements(list).count == 1 {
                    try validateDetachableContainer(existing, key: key)
                    try validateDetachableContainer(list, key: key)
                    existing.detach()
                } else {
                    entry.detach()
                }
            }
            return
        }
        if let existing {
            try validateDetachableLiteral(existing, key: key)
            existing.detach()
        }
        guard let replacement else { return }
        newArray(key, kind: "Alt", in: owner).addChild(languageItem(replacement))
    }

    private func values(_ key: XMPProperty, as kind: String) throws -> [String] {
        guard let node = try property(key) else { return [] }
        guard let list = try propertyArray(node, key: key, kind: kind) else {
            return [try value(node, key: key)]
        }
        return try Self.elements(list).map { try value($0, key: key) }
    }

    package func creatorNames() throws -> [String] {
        try values(.creator, as: "Seq")
    }

    /// Only an absent byline inherits from a lower-priority source.
    package func editorialCreators() throws -> [String]? {
        guard let node = try property(.creator) else { return nil }
        try validateReplaceableArray(node, key: .creator, kind: .orderedList, listUsesResources: false)
        return try creatorNames()
    }

    package func creatorSequenceForEmbedding() throws -> [String]? {
        // A single name edits the first entry without replacing later authors.
        guard let names = try editorialCreators(), names.count != 1 else { return nil }
        guard names.allSatisfy({ !$0.isEmpty }) else { throw XMPProperty.creator.unsupported }
        return names
    }

    package func replaceCreatorSequence(_ names: [String]) throws -> Bool {
        let original = try property(.creator)
        if let node = original {
            guard try creatorNames() != names else { return false }
            try validateReplaceableArray(node, key: .creator, kind: .orderedList, listUsesResources: false)
            node.detach()
        }
        setTemplateValues(.creator, values: names, array: "Seq")
        return true
    }

    private func setCreator(_ replacement: String?) throws {
        let existing = try property(.creator)
        let list = try existing.flatMap { try propertyArray($0, key: .creator, kind: "Seq") }
        let entries = list.map(Self.elements) ?? []
        if entries.count > 1, replacement?.isEmpty ?? true {
            throw XMPProperty.creator.unsupported
        }
        guard let replacement else {
            if let existing {
                try validateReplaceableArray(existing, key: .creator, kind: .orderedList, listUsesResources: false)
                existing.detach()
            }
            return
        }
        if let list {
            if let first = entries.first {
                first.stringValue = replacement
            } else {
                list.addChild(item(replacement))
            }
        } else {
            if let existing {
                try validateDetachableLiteral(existing, key: .creator)
                existing.detach()
            }
            newArray(.creator, kind: "Seq").addChild(item(replacement))
        }
    }

    private func removeKeywords() throws {
        guard let existing = try property(.keywords) else { return }
        try validateReplaceableArray(existing, key: .keywords, kind: .unorderedList, listUsesResources: false)
        existing.detach()
    }

    private func replaceKeywords(_ entries: [String]) throws {
        try removeKeywords()
        let list = newArray(.keywords, kind: "Bag")
        entries.forEach { list.addChild(item($0)) }
    }

    private func appendKeywords(_ entries: [String]) throws {
        if let existing = try property(.keywords),
           let list = try propertyArray(existing, key: .keywords, kind: "Bag") {
            entries.forEach { list.addChild(item($0)) }
        } else {
            try replaceKeywords(values(.keywords, as: "Bag").filter { !$0.isEmpty } + entries)
        }
    }

    private func newProperty(_ key: XMPProperty, in owner: XMLElement? = nil) -> XMLElement {
        let description: XMLElement
        if let owner {
            description = owner
        } else if let subject = subjects.first {
            description = subject
        } else {
            description = rdfElement("Description")
            description.addAttribute(XMLNode.attribute(withName: "rdf:about", stringValue: "") as! XMLNode)
            rdf.addChild(description)
        }
        let element = XMLElement(name: key.qualifiedName, uri: key.namespace)
        element.addNamespace(XMLNode.namespace(withName: key.prefix, stringValue: key.namespace) as! XMLNode)
        description.addChild(element)
        return element
    }

    private func newArray(_ key: XMPProperty, kind: String, in owner: XMLElement? = nil) -> XMLElement {
        let list = rdfElement(kind)
        newProperty(key, in: owner).addChild(list)
        return list
    }

    private func rdfElement(_ name: String) -> XMLElement {
        let element = XMLElement(name: "rdf:\(name)", uri: Self.rdfNamespace)
        element.addNamespace(XMLNode.namespace(withName: "rdf", stringValue: Self.rdfNamespace) as! XMLNode)
        return element
    }

    private func item(_ content: String) -> XMLElement {
        let element = rdfElement("li")
        element.stringValue = content
        return element
    }

    private func languageItem(_ content: String, language: String = "x-default") -> XMLElement {
        let element = item(content)
        element.addAttribute(XMLNode.attribute(withName: "xml:lang", stringValue: language) as! XMLNode)
        return element
    }
}


extension XMPPacket {
    package func cropState() throws -> Bool? {
        let cameraRaw = "http://ns.adobe.com/camera-raw-settings/1.0/"
        func value(_ name: String) throws -> String? {
            let key = XMPProperty(prefix: "crs", namespace: cameraRaw, name: name)
            guard let node = try property(key) else { return nil }
            guard node.children?.allSatisfy({ $0.kind == .text }) != false else { throw key.unsupported }
            return try self.value(node, key: key).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        switch try value("HasCrop")?.lowercased() {
        case nil: return nil
        case "false", "0": return false
        case "true", "1":
            guard let left = try value("CropLeft").flatMap(Double.init),
                  let top = try value("CropTop").flatMap(Double.init),
                  let right = try value("CropRight").flatMap(Double.init),
                  let bottom = try value("CropBottom").flatMap(Double.init),
                  left.isFinite, top.isFinite, right.isFinite, bottom.isFinite, left < right, top < bottom else {
                throw XMPStoreError.unsupportedProperty("crs:HasCrop")
            }
            return true
        default: throw XMPStoreError.unsupportedProperty("crs:HasCrop")
        }
    }
}

extension XMPPacket {
    package static func removingUTF8Padding(_ data: Data) -> Data {
        guard data.last == 0, let last = data.lastIndex(where: { $0 != 0 }) else { return data }
        let packet = data[...last]
        return packet.contains(0) ? data : packet
    }
}
