import Foundation

extension CaptureGroup {
    /// A pathname locates a candidate. Only the original members, or versions
    /// the writer proved it restored, can own an earlier edit.
    package static func matchesHistory(_ expected: [Member], _ actual: [Member],
                                       sameVersion: (Member, Member) -> Bool) -> Bool {
        guard expected.count == actual.count else { return false }
        var remaining = actual
        for file in expected {
            guard let i = remaining.firstIndex(where: { $0.name == file.name && $0.kind == file.kind }),
                  sameVersion(file, remaining.remove(at: i)) else { return false }
        }
        return true
    }

    package static func ownsSidecar(_ member: Member, reason: MetadataWritePolicy.SidecarReason?) -> Bool {
        member.kind == .xmp && (reason != .contentCredentials ||
            MediaFileKind.isDevelopedImageSidecar(member.name as NSString))
    }

    package static func sidecarName(for primary: Member, existing: Member?) -> String {
        if let existing { return existing.name }
        let base = primary.kind == .raw ? (primary.name as NSString).deletingPathExtension : primary.name
        return base + ".xmp"
    }

    package static func canOwn(_ name: String, primary: Member) -> Bool {
        primary.kind != .raw || !MediaFileKind.isDevelopedImageSidecar(name as NSString)
    }
}

/// Decide the actual destinations once, before either writer opens a target.
/// The host supplies already grouped files and checks writability and identity.
package struct MetadataDestinations<Member: CaptureMember> {
    package let policy: MetadataWritePolicy
    package let order: MetadataReadOrder
    package let sidecar: Member?
    package let images: [Member]
    package let sidecarName: String
    package let unsupported: Member?

    package init(primary: Member, files: [Member], reason: MetadataWritePolicy.SidecarReason?,
                 policy requested: MetadataWritePolicy, order: MetadataReadOrder,
                 sidecarIsCurrent: @autoclosure () -> Bool) {
        let owned = files.first { CaptureGroup<Member>.ownsSidecar($0, reason: reason) }
        self.sidecar = owned
        sidecarName = CaptureGroup<Member>.sidecarName(for: primary, existing: owned)
        let policy = requested.resolved(primary: primary.kind, requiresSidecar: reason != nil,
                                        hasSidecar: owned != nil, sidecarIsCurrent: sidecarIsCurrent())
        self.policy = policy
        self.order = order.resolved(requiresSidecar: reason != nil)
        let targets = files.filter { file in
            file.kind.isImage && policy.requestsProjection(of: file.kind, extension: (file.name as NSString).pathExtension)
        }
        unsupported = targets.first {
            MetadataEmbeddingFormat(fileExtension: ($0.name as NSString).pathExtension, kind: $0.kind) == nil
        }
        images = targets.filter { $0.kind == .raw } + targets.filter { $0.kind != .raw }
    }

    package var checksAuthority: Bool { !policy.writesSidecar || order.sources.first != .sidecar }

    package func validate() throws {
        if let unsupported { throw XMPStoreError.unsupportedMetadataProjection((unsupported.name as NSString).pathExtension) }
    }
}

extension MetadataRules {
    /// Stop at the first provider of this edit. Ordinary saves can refresh
    /// the displayed value. A reviewed import must keep its promised value.
    @discardableResult
    package static func validatePriority<Image: Hashable>(
        _ recipe: MetadataProjectionRecipe, order: MetadataReadOrder, primaryExtension: String,
        image: (MetadataReadOrder.Source) -> Image?, targets: Set<Image>, writesSidecar: Bool,
        onOverride: ((MetadataReadOrder.Source) -> Void)? = nil,
        sidecar: () throws -> XMPPacket, embedded: (Image) throws -> (XMPPacket, XMPMetadata)
    ) throws -> Image? {
        guard !recipe.isEmpty else { return nil }
        for source in order.sources {
            if source == .sidecar {
                if writesSidecar { return nil }
                if ownsEditedFields(recipe, packet: try sidecar()) {
                    guard let onOverride else { throw XMPStoreError.sidecarOverridesEmbeddedMetadata }
                    onOverride(source)
                }
            } else if let item = image(source) {
                if targets.contains(item) { return item }
                let (packet, values) = try embedded(item)
                if ownsEditedFields(recipe, packet: packet, values: values) {
                    guard let onOverride else { throw XMPStoreError.metadataSourceOverridesSave(source.rawValue) }
                    onOverride(source)
                }
            }
        }
        throw XMPStoreError.requiresAuthoritativeEmbedding(primaryExtension)
    }
}
