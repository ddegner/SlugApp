import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

/// The Android Ultra HDR JPEG profile ties a primary JPEG to one complete gain-map JPEG.
struct JPEGHDRMetadata: Equatable {
    static let isoIdentifier = Data("urn:iso:std:iso:ts:21496:-1\0".utf8)
    private static let gainMap = "http://ns.adobe.com/hdr-gain-map/1.0/"
    private static let appleGainMap = "http://ns.apple.com/HDRGainMap/1.0/"
    private static let applePixelData = "http://ns.apple.com/pixeldatainfo/1.0/"
    private static let appleAuxiliaryType = "urn:com:apple:photo:2020:aux:hdrgainmap"
    private static let container = "http://ns.google.com/photos/1.0/container/"
    private static let item = "http://ns.google.com/photos/1.0/container/item/"
    private static let rdf = "http://www.w3.org/1999/02/22-rdf-syntax-ns#"
    private static let unsupported = XMPStoreError.unsupportedHDRJPEG

    let primaryItem: [String: String]
    let gainMapItem: [String: String]

    static func hasSignal(in packet: Data?) -> Bool {
        guard let packet else { return false }
        let hasMarker = packet.range(of: Data(gainMap.utf8)) != nil
        guard hasMarker || packet.prefix(4).contains(0) else { return false }
        guard let xml = try? XMPPacket(packet) else { return hasMarker }
        return (try? properties(in: xml, namespace: gainMap).isEmpty) != true
    }

    static func hasAppleLegacySignal(in packet: Data?) -> Bool {
        guard let packet else { return false }
        let hasMarker = [appleGainMap, appleAuxiliaryType].contains { packet.range(of: Data($0.utf8)) != nil }
        guard hasMarker || packet.prefix(4).contains(0) else { return false }
        guard let xml = try? XMPPacket(packet) else { return hasMarker }
        do {
            if try !properties(in: xml, namespace: appleGainMap).isEmpty { return true }
            let pixelData = try properties(in: xml, namespace: applePixelData)
            return try text(pixelData["AuxiliaryImageType"]) == appleAuxiliaryType
        } catch {
            return true
        }
    }

    init(primary: Data, auxiliary: Data, auxiliaryLength: Int, primaryISO: Data?, auxiliaryISO: Data?) throws {
        let primary = try Self.packet(primary)
        let auxiliary = try Self.packet(auxiliary)
        let primaryGainMap = try Self.properties(in: primary, namespace: Self.gainMap)
        guard primaryGainMap.count == 1, try Self.text(primaryGainMap["Version"]) == "1.0" else {
            throw Self.unsupported
        }
        let containers = try Self.properties(in: primary, namespace: Self.container)
        guard containers.count == 1, let directory = containers["Directory"] as? XMLElement,
              let sequence = Self.onlyChild(of: directory, name: "Seq", namespace: Self.rdf),
              sequence.attributes?.isEmpty != false else { throw Self.unsupported }
        let entries = Self.elements(in: sequence)
        guard entries.count == 2 else { throw Self.unsupported }
        primaryItem = try Self.containerItem(entries[0], semantic: "Primary", length: nil)
        gainMapItem = try Self.containerItem(entries[1], semantic: "GainMap", length: auxiliaryLength)

        let gainMapProperties = try Self.properties(in: auxiliary, namespace: Self.gainMap)
        let decodedXMP = try Self.xmpValues(gainMapProperties)
        switch (primaryISO, auxiliaryISO) {
        case (nil, nil):
            break
        case let (version?, iso?):
            guard version == Data([0, 0, 0, 0]), try Self.isoValues(iso).matches(decodedXMP) else {
                throw Self.unsupported
            }
        default:
            throw Self.unsupported
        }
    }

    private static func packet(_ data: Data) throws -> XMPPacket {
        do {
            return try XMPPacket(data)
        } catch {
            throw unsupported
        }
    }

    private static func elements(in parent: XMLElement) -> [XMLElement] {
        (parent.children ?? []).compactMap { $0 as? XMLElement }
    }

    private static func onlyChild(of parent: XMLElement, name: String, namespace: String) -> XMLElement? {
        let children = elements(in: parent)
        guard children.count == 1, let child = children.first, child.uri == namespace, child.localName == name,
              (parent.children ?? []).filter({ $0.kind == .text }).allSatisfy({ $0.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false })
        else { return nil }
        return child
    }

    private static func properties(in packet: XMPPacket, namespace: String) throws -> [String: XMLNode] {
        let descriptions = try packet.rdfDescriptions()
        var result: [String: XMLNode] = [:]
        for parent in descriptions.compactMap({ $0 as? XMLElement }) where parent.uri == rdf {
            let properties = (parent.attributes ?? []) + elements(in: parent)
            for property in properties where property.xmpNamespaceURI == namespace {
                guard let name = property.localName, result.updateValue(property, forKey: name) == nil else { throw unsupported }
            }
        }
        return result
    }

    private static func text(_ node: XMLNode?) throws -> String? {
        guard let node else { return nil }
        if let element = node as? XMLElement {
            guard elements(in: element).isEmpty, element.attributes?.isEmpty != false else { throw unsupported }
        }
        return node.stringValue
    }

    private static func containerItem(_ entry: XMLElement, semantic: String, length: Int?) throws -> [String: String] {
        guard entry.uri == rdf, entry.localName == "li",
              entry.attributes?.count == 1, entry.attribute(forLocalName: "parseType", uri: rdf)?.stringValue == "Resource",
              let element = onlyChild(of: entry, name: "Item", namespace: container)
        else { throw unsupported }
        var properties: [String: String] = [:]
        let attributes = (element.attributes ?? []).filter { attribute in
            !(attribute.xmpNamespaceURI == rdf && attribute.localName == "parseType" && attribute.stringValue == "Resource")
        }
        for property in attributes + elements(in: element) {
            guard property.xmpNamespaceURI == item, let name = property.localName, let value = try text(property),
                  properties.updateValue(value, forKey: name) == nil
            else { throw unsupported }
        }
        guard properties["Semantic"] == semantic, properties["Mime"] == "image/jpeg",
              Set(properties.keys).isSubset(of: ["Semantic", "Mime", "Padding", "Length"]),
              properties["Padding"].map({ $0 == "0" }) != false
        else { throw unsupported }
        if let length {
            guard let stored = properties["Length"], !stored.isEmpty,
                  stored.utf8.allSatisfy({ (48...57).contains($0) }), Int(stored) == length else { throw unsupported }
        } else if properties["Length"] != nil {
            throw unsupported
        }
        return properties
    }

    private struct GainValues {
        // Capacities and gain ranges are represented in log2 space in both encodings.
        let capacities: [Double]
        let channels: [[Double]]

        func matches(_ other: GainValues) -> Bool {
            let first = capacities + channels.flatMap { $0 }
            let second = other.capacities + other.channels.flatMap { $0 }
            return first.count == second.count && zip(first, second).allSatisfy { a, b in
                abs(a - b) <= max(0.000_01, abs(a) * 0.000_01)
            }
        }
    }

    private static func xmpValues(_ properties: [String: XMLNode]) throws -> GainValues {
        let known = Set(["Version", "GainMapMin", "GainMapMax", "Gamma", "OffsetSDR", "OffsetHDR",
                         "HDRCapacityMin", "HDRCapacityMax", "BaseRenditionIsHDR"])
        guard Set(properties.keys).isSubset(of: known), try text(properties["Version"]) == "1.0",
              try text(properties["BaseRenditionIsHDR"]).map({ $0.lowercased() == "false" }) != false
        else { throw unsupported }

        func values(_ name: String, default fallback: Double? = nil, allowsChannels: Bool = true) throws -> [Double] {
            guard let node = properties[name] else {
                guard let fallback else { throw unsupported }
                return [fallback]
            }
            let items: [XMLNode]
            if allowsChannels, let element = node as? XMLElement, element.attributes?.isEmpty != false,
               let sequence = onlyChild(of: element, name: "Seq", namespace: rdf), sequence.attributes?.isEmpty != false {
                let entries = elements(in: sequence)
                guard entries.count == 3, entries.allSatisfy({ $0.uri == rdf && $0.localName == "li" }) else {
                    throw unsupported
                }
                items = entries
            } else {
                items = [node]
            }
            return try items.map { node in
                guard let value = try text(node).flatMap(Double.init), value.isFinite else { throw unsupported }
                return value
            }
        }

        let base = try values("HDRCapacityMin", default: 0, allowsChannels: false)[0]
        let alternate = try values("HDRCapacityMax", allowsChannels: false)[0]
        let minimum = try values("GainMapMin", default: 0)
        let maximum = try values("GainMapMax")
        let gamma = try values("Gamma", default: 1)
        let sdr = try values("OffsetSDR", default: 1.0 / 64)
        let hdr = try values("OffsetHDR", default: 1.0 / 64)
        let channels = (0..<3).map { index in
            [minimum, maximum, gamma, sdr, hdr].map { $0[$0.count == 1 ? 0 : index] }
        }
        guard base >= 0, alternate >= base, exp2(alternate).isFinite,
              channels.allSatisfy({ $0[0] <= $0[1] && exp2($0[0]) > 0 && exp2($0[1]).isFinite && $0[2] > 0 && $0[3] >= 0 && $0[4] >= 0 })
        else { throw unsupported }
        return GainValues(capacities: [base, alternate], channels: channels)
    }

    /// Version-zero forward ISO 21496-1 data must agree with the paired Adobe XMP values.
    private static func isoValues(_ data: Data) throws -> GainValues {
        guard data.count >= 5, data.prefix(4) == Data([0, 0, 0, 0]) else { throw unsupported }
        let flags = data[4]
        guard flags & ~UInt8(0xc8) == 0, flags & 0x40 != 0 else { throw unsupported }
        let channelCount = flags & 0x80 == 0 ? 1 : 3
        let usesCommonDenominator = flags & 0x08 != 0
        let valueCount = 2 + channelCount * 5
        let expectedCount = usesCommonDenominator ? 5 + 4 * (1 + valueCount) : 5 + 8 * valueCount
        guard data.count == expectedCount else { throw unsupported }
        return try data.withUnsafeBytes { bytes in
            var offset = 5
            func word() -> UInt32 {
                let value = TIFFByteOrder.big.uint32(bytes, at: offset)
                offset += 4
                return value
            }
            let common = usesCommonDenominator ? word() : nil
            func ratio(signed: Bool) throws -> Double {
                let numerator = word()
                let divisor = common ?? word()
                guard divisor != 0 else { throw unsupported }
                let value = signed ? Double(Int32(bitPattern: numerator)) : Double(numerator)
                return value / Double(divisor)
            }
            let capacities = try [ratio(signed: false), ratio(signed: false)]
            let channels = try (0..<channelCount).map { _ in
                try [ratio(signed: true), ratio(signed: true), ratio(signed: false), ratio(signed: true), ratio(signed: true)]
            }
            return GainValues(capacities: capacities, channels: channelCount == 1 ? Array(repeating: channels[0], count: 3) : channels)
        }
    }
}
