import CryptoKit
import Foundation

/// JPEG's standard XMP packet may point to a larger packet split across APP1 segments.
enum JPEGExtendedXMP {
    static let identifier = Data("http://ns.adobe.com/xmp/extension/\0".utf8)
    static let packetLimit = 16 * 1024 * 1024
    static let maximumChunkCount = 1024
    private static let linkNamespace = "http://ns.adobe.com/xmp/note/"
    private static let rdf = "http://www.w3.org/1999/02/22-rdf-syntax-ns#"
    private static let xml = "http://www.w3.org/XML/1998/namespace"
    private static let chunkHeaderSize = 40

    static func merge(standard: Data?, payloads: [Data]) throws -> Data? {
        guard let standard else {
            guard payloads.isEmpty else { throw XMPStoreError.invalidExtendedJPEGXMP }
            return nil
        }
        // Most JPEGs never need the XML parser here. A non-UTF-8 packet can still carry the link.
        let link = Data("HasExtendedXMP".utf8)
        if payloads.isEmpty, !standard.prefix(4).contains(0), standard.range(of: link) == nil { return standard }
        do {
            let source = try XMPPacket(standard)
            let links = try Self.links(in: source)
            if payloads.isEmpty, links.isEmpty { return standard }
            let (_, assembled) = try assemble(payloads, links: links, standardLength: standard.count)
            let extended = try XMPPacket(assembled)
            guard try Self.links(in: extended).isEmpty else { throw XMPStoreError.invalidExtendedJPEGXMP }
            let ordinaryProperties = try Self.properties(in: source)
            let extendedProperties = try Self.properties(in: extended)
            guard ordinaryProperties.keys.allSatisfy({ extendedProperties[$0] == nil }) else {
                throw XMPStoreError.invalidExtendedJPEGXMP
            }
            let combined = try AdobeJPEGXMP.merge(standard: standard, extended: assembled)
            guard try Self.links(in: XMPPacket(combined)).isEmpty,
                  try Self.properties(in: XMPPacket(combined)) == ordinaryProperties.merging(extendedProperties, uniquingKeysWith: { first, _ in first })
            else { throw XMPStoreError.invalidExtendedJPEGXMP }
            return combined
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw XMPStoreError.invalidExtendedJPEGXMP
        }
    }

    /// Some camera files use private data in the extension. Keep those chunks where the camera put them.
    static func replacingStandard(_ standard: Data, payloads: [Data], with edited: Data) throws -> Data {
        let (digest, extensionBytes) = try assemble(payloads, links: links(in: XMPPacket(standard)), standardLength: standard.count)
        let extensionProperties = try properties(in: XMPPacket(extensionBytes))
        let packet = try XMPPacket(edited)
        let editedProperties = try properties(in: packet)
        guard extensionProperties.allSatisfy({ editedProperties[$0.key] == $0.value }) else {
            throw XMPStoreError.multiPictureJPEGFixedOffsets
        }
        for description in try descriptions(in: packet) {
            let subject = description.attribute(forLocalName: "about", uri: rdf)?.stringValue ?? ""
            for node in (description.attributes ?? []) + (description.children ?? []).filter({ $0.kind == .element }) {
                if extensionProperties[Property(subject: subject, name: Name(node))] != nil { node.detach() }
            }
        }
        let link = XMPProperty(prefix: "xmpNote", namespace: linkNamespace, name: "HasExtendedXMP")
        try packet.setTemplateLiteralAttribute(link, value: digest)
        return try AdobeJPEGXMP.compact(packet.document.xmlData(options: [.nodePreserveAll]))
    }

    private static func assemble(_ payloads: [Data], links: [XMLNode], standardLength: Int) throws -> (String, Data) {
        guard links.count == 1, let name = links.first?.stringValue, isDigest(name), !payloads.isEmpty,
              payloads.count <= maximumChunkCount else { throw XMPStoreError.invalidExtendedJPEGXMP }
        let expected = name.uppercased()
        let chunks = try payloads.map(Chunk.init)
        guard let total = chunks.first?.total, total > 0, total <= packetLimit - standardLength,
              chunks.allSatisfy({ $0.digest == expected && $0.total == total })
        else { throw XMPStoreError.invalidExtendedJPEGXMP }
        var assembled = Data()
        assembled.reserveCapacity(total)
        for chunk in chunks.sorted(by: { $0.offset < $1.offset }) {
            try Task.checkCancellation()
            guard chunk.offset == assembled.count else { throw XMPStoreError.invalidExtendedJPEGXMP }
            assembled.append(chunk.bytes)
        }
        guard assembled.count == total, digest(assembled) == expected else {
            throw XMPStoreError.invalidExtendedJPEGXMP
        }
        return (expected, assembled)
    }

    static func payloads(extended: Data, linkDigest: String) throws -> [Data] {
        guard !extended.isEmpty, extended.count <= packetLimit, isDigest(linkDigest),
              digest(extended) == linkDigest.uppercased()
        else { throw XMPStoreError.invalidExtendedJPEGXMP }
        let chunkCapacity = Int(UInt16.max) - 2 - identifier.count - chunkHeaderSize
        return stride(from: 0, to: extended.count, by: chunkCapacity).map { offset in
            var chunk = identifier
            chunk.append(contentsOf: linkDigest.uppercased().utf8)
            chunk.append(contentsOf: TIFFByteOrder.big.bytes(UInt32(extended.count)))
            chunk.append(contentsOf: TIFFByteOrder.big.bytes(UInt32(offset)))
            chunk.append(extended[offset..<min(offset + chunkCapacity, extended.count)])
            return chunk
        }
    }

    static func equivalent(_ first: Data, _ second: Data) throws -> Bool {
        try equivalent(XMPPacket(first), XMPPacket(second))
    }

    static func equivalent(_ first: XMPPacket, _ second: XMPPacket) throws -> Bool {
        try properties(in: first) == properties(in: second)
    }

    private static func isDigest(_ digest: String) -> Bool {
        digest.utf8.count == 32 && digest.utf8.allSatisfy { (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }
    }

    private static func digest(_ data: Data) -> String {
        Insecure.MD5.hash(data: data).map { String(format: "%02X", $0) }.joined()
    }

    private static func links(in packet: XMPPacket) throws -> [XMLNode] {
        try packet.document.nodes(forXPath: "//*[local-name()='HasExtendedXMP'] | //@*[local-name()='HasExtendedXMP']")
            .filter { $0.uri == linkNamespace }
    }

    private struct Chunk {
        let digest: String
        let total: Int
        let offset: Int
        let bytes: Data

        init(_ payload: Data) throws {
            let start = JPEGExtendedXMP.identifier.count
            guard payload.starts(with: JPEGExtendedXMP.identifier), payload.count > start + chunkHeaderSize,
                  let hash = String(data: payload[start..<(start + 32)], encoding: .ascii), isDigest(hash)
            else { throw XMPStoreError.invalidExtendedJPEGXMP }
            let (total, offset) = payload.withUnsafeBytes {
                (Int(TIFFByteOrder.big.uint32($0, at: start + 32)), Int(TIFFByteOrder.big.uint32($0, at: start + 36)))
            }
            let length = payload.count - start - chunkHeaderSize
            guard offset <= total, length <= total - offset else { throw XMPStoreError.invalidExtendedJPEGXMP }
            self.digest = hash.uppercased()
            self.total = total
            self.offset = offset
            bytes = Data(payload.dropFirst(start + chunkHeaderSize))
        }
    }

    private struct Name: Hashable, Comparable {
        let uri: String
        let local: String

        init(_ node: XMLNode) {
            uri = node.uri ?? ""
            local = node.localName ?? node.name ?? ""
        }

        static func < (lhs: Self, rhs: Self) -> Bool {
            (lhs.uri, lhs.local) < (rhs.uri, rhs.local)
        }
    }

    private struct Attribute: Equatable {
        let name: Name
        let value: String

        init(_ node: XMLNode) {
            name = Name(node)
            let text = node.stringValue ?? ""
            value = name.uri == xml && name.local == "lang" ? text.lowercased() : text
        }
    }

    private struct Property: Hashable {
        let subject: String
        let name: Name
    }

    private struct Value: Equatable {
        var attributes: [Attribute] = []
        var children: [Child] = []
        let text: String
    }

    private struct Child: Equatable {
        let name: Name
        let value: Value
    }

    private static func properties(in packet: XMPPacket) throws -> [Property: Value] {
        var result: [Property: Value] = [:]
        for node in try descriptions(in: packet) {
            let subject = node.attribute(forLocalName: "about", uri: rdf)?.stringValue ?? ""
            let attributes = (node.attributes ?? []).filter { $0.uri != rdf }
            for attribute in attributes {
                let name = Name(attribute)
                if name.uri == linkNamespace, name.local == "HasExtendedXMP" { continue }
                let key = Property(subject: subject, name: name)
                guard result.updateValue(Value(text: attribute.stringValue ?? ""), forKey: key) == nil
                else { throw XMPStoreError.invalidExtendedJPEGXMP }
            }
            for child in (node.children ?? []).compactMap({ $0 as? XMLElement }) {
                let name = Name(child)
                if name.uri == linkNamespace, name.local == "HasExtendedXMP" { continue }
                let key = Property(subject: subject, name: name)
                guard try result.updateValue(value(of: child, depth: 0), forKey: key) == nil
                else { throw XMPStoreError.invalidExtendedJPEGXMP }
            }
        }
        return result
    }

    private static func descriptions(in packet: XMPPacket) throws -> [XMLElement] {
        try packet.document.nodes(forXPath: "//*[local-name()='RDF']/*[local-name()='Description']")
            .compactMap { $0 as? XMLElement }.filter { $0.uri == rdf }
    }

    private static func value(of element: XMLElement, depth: Int) throws -> Value {
        guard depth < 64 else { throw XMPStoreError.invalidExtendedJPEGXMP }
        let attributes = (element.attributes ?? []).map(Attribute.init)
        let childElements = (element.children ?? []).compactMap { $0 as? XMLElement }
        let directText = (element.children ?? []).filter { $0.kind == .text }.compactMap(\.stringValue).joined()
        let noText = directText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let wrapper = childElements.count == 1 ? childElements.first : nil
        let structure = wrapper.flatMap { noText && $0.uri == rdf && $0.localName == "Description" ? $0 : nil }
        let resource = attributes.contains { $0.name.uri == rdf && $0.name.local == "parseType" && $0.value == "Resource" }
        let compact = attributes.contains { $0.name.uri != rdf && $0.name.uri != xml }
        if (resource || compact || structure != nil) && noText {
            let normalized = try structure.map { try value(of: $0, depth: depth + 1) }
            let fields = attributes.filter { $0.name.uri != rdf && $0.name.uri != xml }
                .map { Child(name: $0.name, value: Value(text: $0.value)) }
            let qualifiers = attributes.filter { attribute in
                attribute.name.uri == xml || (attribute.name.uri == rdf && attribute.name.local != "parseType")
            }
            let fieldElements = structure == nil ? childElements : []
            let children = try fields + fieldElements.map { try Child(name: Name($0), value: value(of: $0, depth: depth + 1)) }
                + (normalized?.children ?? [])
            guard Set(children.map(\.name)).count == children.count else { throw XMPStoreError.invalidExtendedJPEGXMP }
            return Value(attributes: (qualifiers + (normalized?.attributes ?? [])).sorted { $0.name < $1.name },
                         children: children.sorted { $0.name < $1.name }, text: "")
        }
        let children = try childElements.map { try Child(name: Name($0), value: value(of: $0, depth: depth + 1)) }
        let normalized = element.uri == rdf && element.localName == "Alt" && noText ? languageAlternatives(children) : children
        return Value(attributes: attributes.sorted { $0.name < $1.name }, children: normalized,
                     text: children.isEmpty || !noText ? directText : "")
    }

    private static func languageAlternatives(_ children: [Child]) -> [Child] {
        let languages = children.compactMap { child -> String? in
            guard child.name.uri == rdf, child.name.local == "li", child.value.children.isEmpty else { return nil }
            return child.value.attributes.first { $0.name.uri == xml && $0.name.local == "lang" }?.value
        }
        guard languages.count == children.count, Set(languages).count == children.count else { return children }
        return zip(languages, children).sorted { $0.0 < $1.0 }.map { $0.1 }
    }
}
