import Foundation

package enum ImageMetadataReaderVersion: Int, Codable, Sendable {
    case original = 1
    case containerClocks
    case boundedJPEGAndHEIFXMP
    case primaryHEIFDescriptions
    case physicalEditorialDates
    case physicalContainerEditorial
    case expandedTemplateVariables
    case physicalJPEGLegacyFields
    case authoritativeJPEGFields
    case authoritativeSidecarFields
    case creatorIdentityTemplateAppend
    case supplementalCategoryPositions
    case qualifiedEditorialInheritance
    case protectedCreatorIdentityInheritance
    case captureMetadataWritePolicy
    case jpegLegacyIPTCWriting
    case frameReviewTemplateVariables
    case sharedCaptureTemplates

    package static let current = Self.sharedCaptureTemplates

    package var stripsHEIFPacketTerminator: Bool { rawValue >= Self.boundedJPEGAndHEIFXMP.rawValue }
    package var validatesPrimaryHEIFDescriptionsOnly: Bool { rawValue >= Self.primaryHEIFDescriptions.rawValue }
    package var usesPhysicalAVIF: Bool { rawValue >= Self.physicalEditorialDates.rawValue }
    package var readsTIFFEditorialDate: Bool { rawValue >= Self.physicalEditorialDates.rawValue }
    package var usesStoredContainerEditorial: Bool { rawValue >= Self.physicalContainerEditorial.rawValue }
    var expandsInstructionsVariables: Bool { rawValue >= Self.expandedTemplateVariables.rawValue }
    package var readsAllLegacyJPEGFields: Bool { rawValue >= Self.physicalJPEGLegacyFields.rawValue }
    package var usesAuthoritativeJPEGFields: Bool { rawValue >= Self.authoritativeJPEGFields.rawValue }
    package var usesAuthoritativeSidecarFields: Bool { rawValue >= Self.authoritativeSidecarFields.rawValue }
    package var deduplicatesCreatorIdentityAppend: Bool { rawValue >= Self.creatorIdentityTemplateAppend.rawValue }
    package var preservesSupplementalCategoryPositions: Bool { rawValue >= Self.supplementalCategoryPositions.rawValue }
    package var protectsInheritedEditorialAppends: Bool { rawValue >= Self.qualifiedEditorialInheritance.rawValue }
    package var protectsInheritedCreatorIdentityAppend: Bool { rawValue >= Self.protectedCreatorIdentityInheritance.rawValue }
    package var usesCaptureMetadataWritePolicy: Bool { rawValue >= Self.captureMetadataWritePolicy.rawValue }
    package var writesMissingJPEGLegacyFields: Bool { rawValue >= Self.jpegLegacyIPTCWriting.rawValue }
    var expandsFrameReviewTemplateVariables: Bool { rawValue >= Self.frameReviewTemplateVariables.rawValue }
    package var usesSharedCaptureTemplates: Bool { rawValue >= Self.sharedCaptureTemplates.rawValue }
}
