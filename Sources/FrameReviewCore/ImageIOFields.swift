import Foundation
import FrameReviewMetadata
import ImageIO

extension IPTCField {
    var imageIOKey: String? {
        let key: CFString
        switch self {
        case .objectTitle: key = kCGImagePropertyIPTCObjectName
        case .captionWriter: key = kCGImagePropertyIPTCWriterEditor
        case .creatorJobTitle: key = kCGImagePropertyIPTCBylineTitle
        case .source: key = kCGImagePropertyIPTCSource
        case .jobIdentifier: key = kCGImagePropertyIPTCOriginalTransmissionReference
        case .instructions: key = kCGImagePropertyIPTCSpecialInstructions
        case .editStatus: key = kCGImagePropertyIPTCEditStatus
        case .category: key = kCGImagePropertyIPTCCategory
        case .supplementalCategories: key = kCGImagePropertyIPTCSupplementalCategory
        case .urgency: key = kCGImagePropertyIPTCUrgency
        case .sceneCodes: key = kCGImagePropertyIPTCScene
        case .subjectCodes: key = kCGImagePropertyIPTCSubjectReference
        case .intellectualGenre: key = kCGImagePropertyIPTCObjectAttributeReference
        case .dateCreated: key = kCGImagePropertyIPTCDateCreated
        case .city: key = kCGImagePropertyIPTCCity
        case .sublocation: key = kCGImagePropertyIPTCSubLocation
        case .stateOrProvince: key = kCGImagePropertyIPTCProvinceState
        case .country: key = kCGImagePropertyIPTCCountryPrimaryLocationName
        case .countryCode: key = kCGImagePropertyIPTCCountryPrimaryLocationCode
        case .contactAddress: key = kCGImagePropertyIPTCContactInfoAddress
        case .contactCity: key = kCGImagePropertyIPTCContactInfoCity
        case .contactStateOrProvince: key = kCGImagePropertyIPTCContactInfoStateProvince
        case .contactPostalCode: key = kCGImagePropertyIPTCContactInfoPostalCode
        case .contactCountry: key = kCGImagePropertyIPTCContactInfoCountry
        case .contactPhone: key = kCGImagePropertyIPTCContactInfoPhones
        case .contactEmail: key = kCGImagePropertyIPTCContactInfoEmails
        case .contactWebsite: key = kCGImagePropertyIPTCContactInfoWebURLs
        case .rightsUsageTerms: key = kCGImagePropertyIPTCRightsUsageTerms
        default: return nil
        }
        return key as String
    }

    static let imageIOFields: [(field: IPTCField, key: String, parentKey: String?, kind: IPTCFieldKind)] =
        allCases.compactMap { field in
            guard let key = field.imageIOKey else { return nil }
            let parent = field.group == .creatorContact ? kCGImagePropertyIPTCCreatorContactInfo as String : nil
            return (field, key, parent, field.descriptor.kind)
        }
}
