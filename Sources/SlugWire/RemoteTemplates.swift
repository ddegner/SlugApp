import Foundation
import FrameReviewMetadata

public struct RemoteTemplateFacts: Codable, Sendable {
    package let camera: RemoteCameraFacts?
    package let usedCompanion: Bool
    public let place: CaptureGPSReport?

    package init(camera: RemoteCameraFacts?, usedCompanion: Bool, place: CaptureGPSReport?) {
        self.camera = camera
        self.usedCompanion = usedCompanion
        self.place = place
    }
}

/// Keep the shared text once, even for a large selection. Only the values
/// frozen by the photographer's Mac vary from one capture to the next.
public struct RemoteBatchTemplate: Codable, Sendable {
    package struct Entry: Codable, Sendable {
        package let target: RemotePhotoVersion
        let variables: [String: String]?
        let context: CaptureTemplateContext?
        let skipped: Bool
    }

    package let entries: [Entry]
    package let policy: MetadataWritePolicy
    package let order: [String]
    private let authored: XMPPatch

    public init(policy: MetadataWritePolicy, order: [String], prepared: [(RemotePhotoVersion, XMPPatch?)]) throws {
        self.policy = policy
        self.order = order
        var shared: XMPPatch?
        entries = try prepared.map { target, patch in
            let entry = Entry(target: target, variables: patch?.templateVariableValues,
                              context: patch?.captureTemplateContext, skipped: patch == nil)
            if var base = patch {
                base.templateVariableValues = nil
                base.captureTemplateContext = nil
                guard shared == nil || shared == base else { throw RemoteError("The template changed during preparation.") }
                shared = base
            }
            return entry
        }
        authored = shared ?? XMPPatch()
    }

    package func patch(at index: Int) -> XMPPatch? {
        let entry = entries[index]
        guard !entry.skipped else { return nil }
        var patch = authored
        patch.templateVariableValues = entry.variables
        patch.captureTemplateContext = entry.context
        return patch
    }
}

public struct RemoteMetadataProgress: Codable, Sendable, Equatable {
    public let job: UUID
    public package(set) var checked = 0
    public package(set) var verified = 0

    package init(job: UUID) { self.job = job }
}
