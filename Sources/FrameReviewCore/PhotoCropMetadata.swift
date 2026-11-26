import Foundation
import ImageIO

/// Reads the non-destructive crop used by Camera Raw and current Photo Mechanic files.
public enum PhotoCropMetadata {
    private static let cameraRaw = "http://ns.adobe.com/camera-raw-settings/1.0/"
    private static let rdf = "http://www.w3.org/1999/02/22-rdf-syntax-ns#"

    /// An explicit sidecar value takes precedence over the original and its paired rendition.
    /// An invalid or unreadable crop packet returns nil.
    public static func hasCrop(for capture: PhotoCapture) -> Bool? {
        do {
            try Task.checkCancellation()
            if let sidecar = capture.reviewSidecar, let data = try XMPPacket.readFile(sidecar),
               let state = try state(in: XMPPacket(data)) {
                return state
            }
            if let state = try embeddedState(capture.primary) { return state }
            if capture.isPair, let raster = capture.raster,
               let state = try embeddedState(raster) { return state }
            return false
        } catch {
            return nil
        }
    }

    private static func embeddedState(_ file: PhotoFile) throws -> Bool? {
        guard file.isCurrent() else { throw XMPStoreError.sourceChanged }
        let image = file.url
        let packet: Data?
        if JPEGXMPLayout.hasJPEGExtension(image) {
            packet = try JPEGXMPLayout.readHeaderPacket(image)
        } else if let container = BMFFCaptureMetadata(image: image) {
            packet = container.editorialPacket(from: image)
        } else {
            packet = TIFFCaptureMetadata.readEditorialPacket(from: image) ?? imageIOPacket(image)
        }
        try Task.checkCancellation()
        guard file.isCurrent() else { throw XMPStoreError.sourceChanged }
        guard let packet else { return nil }
        return try state(in: XMPPacket(packet))
    }

    private static func imageIOPacket(_ image: URL) -> Data? {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(image as CFURL, options),
              CGImageSourceGetCount(source) > 0,
              let metadata = CGImageSourceCopyMetadataAtIndex(source, CGImageSourceGetPrimaryImageIndex(source), options),
              let bytes = CGImageMetadataCreateXMPData(metadata, nil) else { return nil }
        return bytes as Data
    }

    private static func state(in packet: XMPPacket) throws -> Bool? {
        guard let root = packet.document.rootElement() else { return nil }
        let node = root.uri == rdf ? root : root.elements(forLocalName: "RDF", uri: rdf).first
        let subjects = node?.children?.compactMap { $0 as? XMLElement } ?? []
        func value(_ name: String) throws -> String? {
            let nodes = subjects.flatMap { subject in
                let children: [XMLNode] = subject.elements(forLocalName: name, uri: cameraRaw)
                let attribute = subject.attribute(forLocalName: name, uri: cameraRaw)
                return children + (attribute.map { [$0] } ?? [])
            }
            guard nodes.count <= 1,
                  nodes.allSatisfy({ $0.children?.allSatisfy { $0.kind == .text } ?? true }) else {
                throw XMPStoreError.unsupportedProperty("crs:\(name)")
            }
            return nodes.first?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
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
