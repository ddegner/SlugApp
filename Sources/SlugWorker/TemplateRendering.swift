import Foundation
import FrameReviewMetadata
import SlugWire

extension Directory {
    func templateFacts(_ photo: RemotePhoto, order: [String], captureDate: Bool, place: Bool, gps: Bool) throws -> RemoteTemplateFacts {
        guard let primary = photo.files.first, primary.kind.isImage, !photo.ambiguous,
              let priority = MetadataReadOrder(wire: order) else { throw XMPStoreError.invalidLocation }
        try validate(photo)
        let paired = photo.files.dropFirst().first { $0.kind == .raster }
        var camera: RemoteCameraFacts?
        var usedCompanion = false
        if captureDate {
            func readClock(_ file: RemoteFile) throws -> RemoteCameraFacts? {
                let input = HeaderInput(file: try openFile(file), length: UInt64(file.bytes))
                return try? RemoteCameraFacts.read(input, suffix: file.suffix)
            }
            camera = try readClock(primary)
            if camera?.clock == nil, let paired {
                camera = try readClock(paired)
                usedCompanion = true
            }
        }
        var report: CaptureGPSReport?
        if place {
            let reason = try sidecarReason(primary)
            let sidecar = photo.files.first { $0.kind == .xmp &&
                (reason != .contentCredentials || MediaFileKind.isDevelopedImageSidecar($0.name as NSString)) }
            report = .combining(
                primary: location(primary, gps: gps), paired: paired.map { location($0, gps: gps) },
                sidecar: sidecar.map { location($0, gps: gps) }, role: primary.kind.role,
                order: priority.resolved(requiresSidecar: reason != nil), ambiguous: photo.ambiguous)
        }
        try validate(photo)
        return RemoteTemplateFacts(camera: camera, usedCompanion: usedCompanion, place: report)
    }

    private func location(_ item: RemoteFile, gps: Bool) -> GPSMetadata {
        var result = GPSMetadata()
        do {
            if item.kind == .xmp {
                result.apply(try XMPPacket(contents(item, limit: 16 << 20)), includesGPS: gps)
                return result
            }
            let input = HeaderInput(file: try openFile(item), length: UInt64(item.bytes))
            if gps {
                do { result.gps = try StoredGPS.read(input, suffix: item.suffix) ?? .missing }
                catch { result.gps = .unavailable }
            }
            if ["heic", "heif", "hif", "avif"].contains(item.suffix) {
                let reader = BMFFCaptureReader(file: input)
                let boxes = try reader.boxes(in: 0..<reader.length)
                result.apply(try XMPPacket(HEIFCaptureMetadata.editorialPacket(in: reader, boxes: boxes)), includesGPS: gps)
            } else {
                let stored: (XMPPacket, XMPMetadata, [String])?
                do { stored = try header(item, importing: true) }
                catch {
                    result.locationReadable = false
                    stored = try header(item)
                }
                guard let (packet, legacy, _) = stored else { throw XMPStoreError.invalidPacket }
                for field in GPSMetadata.locationFields {
                    if case .text(let value)? = legacy.iptc[field] { result.legacyLocation[field] = value }
                }
                result.apply(packet, includesGPS: gps)
            }
        } catch {
            result.locationReadable = false
            if gps && result.gps == .missing { result.gps = .unavailable }
        }
        return result
    }

    func templateChanges(_ photo: RemotePhoto, template: RemoteBatchTemplate, at index: Int) throws -> [Change] {
        guard RemotePhotoVersion(photo) == template.entries[index].target else { throw XMPStoreError.sourceChanged }
        guard let patch = template.patch(at: index) else { return [] }
        let fields = try read(photo, order: template.order)
        if let problem = fields.problem { throw RemoteError(problem) }
        // Resolve once against the ordered capture. Every destination must see
        // the same literal result, including appends and clears.
        var literal = try MetadataRules.resolvingTemplateActions(
            in: MetadataRules.captureClears(in: patch), packet: XMPPacket(nil), before: fields.values, sourceImage: nil,
            fixedDateBirthClock: { nil }, variableCaptureDayFallback: { nil }, hasOrderedBase: true)
        if literal.creator != .unchanged {
            guard let creators = fields.creators else { throw XMPStoreError.unsupportedLegacyIPTC("creator") }
            if let byline = try MetadataRenderer.replacingFirstJPEGCreator(literal.creator, in: creators) {
                literal.creator = .unchanged
                return try changes(photo, policy: template.policy, patch: literal, order: template.order, pasteCreators: byline)
            }
        }
        return try changes(photo, policy: template.policy, patch: literal, order: template.order)
    }
}
