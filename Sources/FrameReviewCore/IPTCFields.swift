import Foundation

extension IPTCField {
    public var capturePlaceMember: IPTCRecordField? {
        switch self {
        case .city: .locationCity
        case .stateOrProvince: .locationStateOrProvince
        case .country: .locationCountry
        case .countryCode: .locationCountryCode
        default: nil
        }
    }
}

extension IPTCValue {
    public func capturePlaceText(_ field: IPTCRecordField) -> String? {
        guard case .records(let records) = self, records.count == 1,
              case .text(let text) = records.first?.fields[field],
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return text
    }
}
import ImageIO

public enum IPTCFieldGroup: String, CaseIterable, Sendable {
    case editorial, location, creatorContact, accessibility, peopleAndArtwork, rightsAndLicensing, media, gettyImages, review

    public var title: String {
        switch self {
        case .editorial: "Editorial"
        case .location: "Event and Location"
        case .creatorContact: "Creator Contact"
        case .accessibility: "Accessibility"
        case .peopleAndArtwork: "People and Artwork"
        case .rightsAndLicensing: "Rights and Licensing"
        case .media: "Image and Source"
        case .gettyImages: "Getty Images"
        case .review: "Review Marks"
        }
    }
}

public enum IPTCFieldKind: Equatable, Sendable {
    case text, multilineText, localizedText, dateTime, integer, resource
    case orderedList, unorderedList
    case orderedRecords, unorderedRecords
}

public struct IPTCControlledValue: Identifiable, Equatable, Sendable {
    public let label: String
    public let uri: String
    public var id: String { uri }
}

public enum IPTCValue: Codable, Equatable, Sendable {
    case text(String)
    case list([String])
    case records([IPTCRecord])

    /// Removes blank collection entries without changing literal text or the template operation.
    public func removingBlankTemplateEntries() -> Self {
        switch self {
        case .text:
            return self
        case .list(let entries):
            return .list(entries.filter { !Self.isBlankTemplateEntry($0) })
        case .records(let records):
            return .records(records.compactMap { record in
                let fields = record.fields.compactMapValues { member -> IPTCValue? in
                    switch member {
                    case .text(let text):
                        return Self.isBlankTemplateEntry(text) ? nil : member
                    case .list:
                        let populated = member.removingBlankTemplateEntries()
                        return populated == .list([]) ? nil : populated
                    case .records:
                        return member
                    }
                }
                return fields.isEmpty ? nil : IPTCRecord(fields: fields)
            })
        }
    }

    private static func isBlankTemplateEntry(_ text: String) -> Bool {
        text.unicodeScalars.allSatisfy {
            CharacterSet.whitespacesAndNewlines.contains($0) && XMPPacket.isXMLCharacter($0)
        }
    }
}

public struct IPTCRecord: Codable, Equatable, Sendable {
    public var fields: [IPTCRecordField: IPTCValue]

    public init(fields: [IPTCRecordField: IPTCValue] = [:]) {
        self.fields = fields
    }
}

/// The IPTC fields beyond the dedicated caption, headline, keyword, creator, credit and copyright properties.
public enum IPTCField: String, CaseIterable, Codable, CodingKeyRepresentable, Sendable {
    case objectTitle, captionWriter, creatorJobTitle, creatorIdentity, source
    case jobIdentifier, instructions, editStatus, category, supplementalCategories, urgency
    case sceneCodes, subjectCodes, intellectualGenre
    case event, dateCreated, city, sublocation, stateOrProvince, country, countryCode
    case locationCreated, locationsShown, locationAttribution
    case contactAddress, contactCity, contactStateOrProvince, contactPostalCode, contactCountry
    case contactPhone, contactEmail, contactWebsite
    case altText, extendedDescription
    case personsShown, featuredOrganizationNames, featuredOrganizationCodes
    case modelAges, additionalModelInformation, minorModelAgeDisclosure, modelReleaseStatus, modelReleaseIDs
    case propertyReleaseStatus, propertyReleaseIDs, artworkOrObjects
    case copyrightURL, rightsUsageTerms, otherConstraints, dataMining
    case imageCreators, copyrightOwners, imageSupplier, imageSupplierImageID, licensors, registryEntries
    case digitalSourceType, maxAvailableWidth, maxAvailableHeight
    case personality, routingDestinations, routingExclusions, imageRank, composition, callForImage, exclusiveCoverage
    case hierarchicalKeywords, photoMechanicColorClass, photoMechanicTag

    public var title: String { descriptor.title }
    public var group: IPTCFieldGroup { descriptor.group }
    public var kind: IPTCFieldKind { descriptor.kind }
    public var recordFields: [IPTCRecordField] { descriptor.recordFields }
    public var maximumRecordCount: Int? { descriptor.maximumRecordCount }
    public var controlledValues: [IPTCControlledValue] { Self.controlledValuesByField[self] ?? [] }
    public var supportsTemplateAppend: Bool {
        switch self {
        case .captionWriter, .creatorIdentity, .personsShown, .hierarchicalKeywords, .licensors, .artworkOrObjects: true
        default: false
        }
    }

    private static let descriptors = Dictionary(uniqueKeysWithValues: allCases.map { ($0, $0.makeDescriptor()) })
    private static let fieldsByGroup = Dictionary(grouping: allCases, by: \.group)

    // PLUS License Data Format XMP Reference: https://ns.useplus.org/LDF/ldf-XMPSpecification
    // Digital Source Type codes by IPTC, CC BY 4.0: https://cv.iptc.org/newscodes/digitalsourcetype
    // Menu labels are shortened. Only current terms are offered for new Digital Source Type entries.
    private static let controlledValuesByField: [IPTCField: [IPTCControlledValue]] = [
        .minorModelAgeDisclosure: controlledValues(in: plusVocabulary, [
            ("AG-UNK", "Age unknown"),
            ("AG-A25", "Age 25 or older")
        ] + (15...24).reversed().map { ("AG-A\($0)", "Age \($0)") } + [
            ("AG-U14", "Age 14 or younger")
        ]),
        .modelReleaseStatus: controlledValues(in: plusVocabulary, [
            ("MR-NON", "None"),
            ("MR-NAP", "Does not apply"),
            ("MR-UMR", "Unlimited model releases"),
            ("MR-LMR", "Limited or incomplete releases")
        ]),
        .propertyReleaseStatus: controlledValues(in: plusVocabulary, [
            ("PR-NON", "None"),
            ("PR-NAP", "Does not apply"),
            ("PR-UPR", "Unlimited property releases"),
            ("PR-LPR", "Limited or incomplete releases")
        ]),
        .dataMining: controlledValues(in: plusVocabulary, [
            ("DMI-UNSPECIFIED", "Unspecified"),
            ("DMI-ALLOWED", "Allowed"),
            ("DMI-PROHIBITED-AIMLTRAINING", "Prohibited for AI or ML training"),
            ("DMI-PROHIBITED-GENAIMLTRAINING", "Prohibited for generative-model training"),
            ("DMI-PROHIBITED-EXCEPTSEARCHENGINEINDEXING", "Prohibited except for public search indexing"),
            ("DMI-PROHIBITED", "Prohibited"),
            ("DMI-PROHIBITED-SEECONSTRAINT", "Prohibited, see Other Constraints"),
            ("DMI-PROHIBITED-SEEEMBEDDEDRIGHTSEXPR", "Prohibited, see embedded rights expression"),
            ("DMI-PROHIBITED-SEELINKEDRIGHTSEXPR", "Prohibited, see linked rights expression")
        ]),
        .digitalSourceType: controlledValues(in: "http://cv.iptc.org/newscodes/digitalsourcetype/", [
            ("digitalCapture", "Digital capture from real life"),
            ("computationalCapture", "Multi-frame computational capture"),
            ("negativeFilm", "Scanned transparent negative"),
            ("positiveFilm", "Scanned transparent positive"),
            ("print", "Scanned print or opaque original"),
            ("humanEdits", "Human-edited media"),
            ("compositeWithTrainedAlgorithmicMedia", "Edited with generative AI"),
            ("algorithmicallyEnhanced", "Algorithmically altered media"),
            ("digitalCreation", "Created with non-generative digital tools"),
            ("dataDrivenMedia", "Data-driven media"),
            ("trainedAlgorithmicMedia", "Created with generative AI"),
            ("algorithmicMedia", "Purely algorithmic media"),
            ("screenCapture", "Screen capture"),
            ("virtualRecording", "Virtual event recording"),
            ("composite", "Composite"),
            ("compositeCapture", "Composite of real-life captures"),
            ("compositeSynthetic", "Composite with generative AI elements")
        ])
    ]

    private static let plusVocabulary = "http://ns.useplus.org/ldf/vocab/"

    private static func controlledValues(in vocabulary: String, _ entries: [(code: String, label: String)]) -> [IPTCControlledValue] {
        entries.map { IPTCControlledValue(label: $0.label, uri: vocabulary + $0.code) }
    }

    public static func fields(in group: IPTCFieldGroup) -> [IPTCField] {
        fieldsByGroup[group] ?? []
    }

    static let imageIOFields: [(field: IPTCField, key: String, parentKey: String?, kind: IPTCFieldKind)] =
        allCases.compactMap { field in
            let descriptor = field.descriptor
            guard let key = descriptor.imageIOKey else { return nil }
            return (field, key, descriptor.imageIOParentKey, descriptor.kind)
        }

    // The catalog is initialized from every case before the first lookup.
    var descriptor: IPTCFieldDescriptor { Self.descriptors[self]! }

    static let jpegRoutingIdentifiers: [Self] = [.source, .jobIdentifier]

    func hasSameLiteralValue(_ lhs: IPTCValue?, _ rhs: IPTCValue?) -> Bool {
        if Self.jpegRoutingIdentifiers.contains(self), case .text(let left)? = lhs, case .text(let right)? = rhs {
            return left.utf8.elementsEqual(right.utf8)
        }
        return lhs == rhs
    }

    private func makeDescriptor() -> IPTCFieldDescriptor {
        switch self {
        case .objectTitle:
            .init("Title", .editorial, .localizedText, .dc, "title",
                  iim: .init(5, 64), imageIO: kCGImagePropertyIPTCObjectName)
        case .captionWriter:
            .init("Caption Writer", .editorial, .text, .photoshop, "CaptionWriter",
                  iim: .init(122, 32), imageIO: kCGImagePropertyIPTCWriterEditor)
        case .creatorJobTitle:
            .init("Creator Job Title", .editorial, .text, .photoshop, "AuthorsPosition",
                  iim: .init(85, 32), imageIO: kCGImagePropertyIPTCBylineTitle)
        case .creatorIdentity:
            .init("Creator Identity", .editorial, .orderedList, .photoMechanic, "CreatorIdentity")
        case .source:
            .init("Source", .editorial, .text, .photoshop, "Source",
                  iim: .init(115, 32), imageIO: kCGImagePropertyIPTCSource)
        case .jobIdentifier:
            .init("Job Identifier", .editorial, .text, .photoshop, "TransmissionReference",
                  iim: .init(103, 32), imageIO: kCGImagePropertyIPTCOriginalTransmissionReference)
        case .instructions:
            .init("Instructions", .editorial, .multilineText, .photoshop, "Instructions",
                  iim: .init(40, 256), imageIO: kCGImagePropertyIPTCSpecialInstructions)
        case .editStatus:
            .init("Edit Status", .editorial, .text, .photoMechanic, "EditStatus",
                  iim: .init(7, 64), imageIO: kCGImagePropertyIPTCEditStatus)
        case .category:
            .init("Category", .editorial, .text, .photoshop, "Category",
                  iim: .init(15, 3), imageIO: kCGImagePropertyIPTCCategory)
        case .supplementalCategories:
            .init("Supplemental Categories", .editorial, .unorderedList, .photoshop, "SupplementalCategories",
                  iim: .init(20, 32), imageIO: kCGImagePropertyIPTCSupplementalCategory)
        case .urgency:
            .init("Urgency", .editorial, .integer, .photoshop, "Urgency",
                  iim: .init(10, 1), imageIO: kCGImagePropertyIPTCUrgency)
        case .sceneCodes:
            .init("IPTC Scene Codes", .editorial, .unorderedList, .core, "Scene", imageIO: kCGImagePropertyIPTCScene)
        case .subjectCodes:
            .init("IPTC Subject Codes", .editorial, .unorderedList, .core, "SubjectCode",
                  iim: .init(12, 236, format: .subjectReference), imageIO: kCGImagePropertyIPTCSubjectReference)
        case .intellectualGenre:
            .init("Intellectual Genre", .editorial, .text, .core, "IntellectualGenre",
                  iim: .init(4, 68, format: .objectAttribute), imageIO: kCGImagePropertyIPTCObjectAttributeReference)
        case .event:
            .init("Event", .location, .localizedText, .extensionSchema, "Event")
        case .dateCreated:
            .init("Date Created", .location, .dateTime, .photoshop, "DateCreated",
                  iim: .init(55, 8, format: .date), secondIIM: .init(60, 11, format: .time),
                  imageIO: kCGImagePropertyIPTCDateCreated)
        case .city:
            .init("City", .location, .text, .photoshop, "City",
                  iim: .init(90, 32), imageIO: kCGImagePropertyIPTCCity)
        case .sublocation:
            .init("Sublocation", .location, .text, .core, "Location",
                  iim: .init(92, 32), imageIO: kCGImagePropertyIPTCSubLocation)
        case .stateOrProvince:
            .init("State or Province", .location, .text, .photoshop, "State",
                  iim: .init(95, 32), imageIO: kCGImagePropertyIPTCProvinceState)
        case .country:
            .init("Country", .location, .text, .photoshop, "Country",
                  iim: .init(101, 64), imageIO: kCGImagePropertyIPTCCountryPrimaryLocationName)
        case .countryCode:
            .init("Country Code", .location, .text, .core, "CountryCode",
                  iim: .init(100, 3), imageIO: kCGImagePropertyIPTCCountryPrimaryLocationCode)
        case .locationCreated:
            .init("Location Created", .location, .unorderedRecords, .extensionSchema, "LocationCreated",
                  fields: .location, limit: 1)
        case .locationsShown:
            .init("Locations Shown", .location, .unorderedRecords, .extensionSchema, "LocationShown", fields: .location)
        case .locationAttribution:
            .init("Location Data Attribution", .location, .text, .frameReview, "LocationAttribution")
        case .contactAddress: .contact("Address", .multilineText, "CiAdrExtadr", kCGImagePropertyIPTCContactInfoAddress)
        case .contactCity: .contact("City", .text, "CiAdrCity", kCGImagePropertyIPTCContactInfoCity)
        case .contactStateOrProvince:
            .contact("State or Province", .text, "CiAdrRegion", kCGImagePropertyIPTCContactInfoStateProvince)
        case .contactPostalCode: .contact("Postal Code", .text, "CiAdrPcode", kCGImagePropertyIPTCContactInfoPostalCode)
        case .contactCountry: .contact("Country", .text, "CiAdrCtry", kCGImagePropertyIPTCContactInfoCountry)
        case .contactPhone: .contact("Phones", .text, "CiTelWork", kCGImagePropertyIPTCContactInfoPhones)
        case .contactEmail: .contact("Emails", .text, "CiEmailWork", kCGImagePropertyIPTCContactInfoEmails)
        case .contactWebsite: .contact("Websites", .text, "CiUrlWork", kCGImagePropertyIPTCContactInfoWebURLs)
        case .altText: .init("Alt Text", .accessibility, .localizedText, .core, "AltTextAccessibility")
        case .extendedDescription:
            .init("Extended Description", .accessibility, .localizedText, .core, "ExtDescrAccessibility")
        case .personsShown:
            .init("People Shown", .peopleAndArtwork, .unorderedList, .extensionSchema, "PersonInImage")
        case .featuredOrganizationNames:
            .init("Featured Organizations", .peopleAndArtwork, .unorderedList, .extensionSchema, "OrganisationInImageName")
        case .featuredOrganizationCodes:
            .init("Featured Organization Codes", .peopleAndArtwork, .unorderedList, .extensionSchema, "OrganisationInImageCode")
        case .modelAges:
            .init("Model Ages", .peopleAndArtwork, .unorderedList, .extensionSchema, "ModelAge")
        case .additionalModelInformation:
            .init("Additional Model Information", .peopleAndArtwork, .multilineText, .extensionSchema, "AddlModelInfo")
        case .minorModelAgeDisclosure:
            .init("Minor Model Age Disclosure", .peopleAndArtwork, .resource, .plus, "MinorModelAgeDisclosure")
        case .modelReleaseStatus:
            .init("Model Release Status", .rightsAndLicensing, .resource, .plus, "ModelReleaseStatus")
        case .modelReleaseIDs:
            .init("Model Release IDs", .rightsAndLicensing, .unorderedList, .plus, "ModelReleaseID")
        case .propertyReleaseStatus:
            .init("Property Release Status", .rightsAndLicensing, .resource, .plus, "PropertyReleaseStatus")
        case .propertyReleaseIDs:
            .init("Property Release IDs", .rightsAndLicensing, .unorderedList, .plus, "PropertyReleaseID")
        case .artworkOrObjects:
            .init("Artwork or Objects", .peopleAndArtwork, .unorderedRecords, .extensionSchema, "ArtworkOrObject",
                  fields: .artwork)
        case .copyrightURL: .init("Copyright URL", .rightsAndLicensing, .resource, .xmpRights, "WebStatement")
        case .rightsUsageTerms:
            .init("Rights Usage Terms", .rightsAndLicensing, .localizedText, .xmpRights, "UsageTerms",
                  imageIO: kCGImagePropertyIPTCRightsUsageTerms)
        case .otherConstraints: .init("Other Constraints", .rightsAndLicensing, .localizedText, .plus, "OtherConstraints")
        case .dataMining: .init("Data Mining", .rightsAndLicensing, .resource, .plus, "DataMining")
        case .imageCreators:
            .init("Image Creators", .rightsAndLicensing, .orderedRecords, .plus, "ImageCreator",
                  fields: [.imageCreatorName, .imageCreatorID], limit: 3)
        case .copyrightOwners:
            .init("Copyright Owners", .rightsAndLicensing, .orderedRecords, .plus, "CopyrightOwner",
                  fields: [.copyrightOwnerName, .copyrightOwnerID], limit: 3)
        case .imageSupplier:
            .init("Image Supplier", .rightsAndLicensing, .orderedRecords, .plus, "ImageSupplier",
                  fields: [.imageSupplierName, .imageSupplierID], limit: 1)
        case .imageSupplierImageID:
            .init("Supplier Image ID", .rightsAndLicensing, .text, .plus, "ImageSupplierImageID")
        case .licensors:
            // PLUS uses Seq. The IPTC overview describes a Bag, which readers should also accept.
            .init("Licensors", .rightsAndLicensing, .orderedRecords, .plus, "Licensor", fields: .licensor, limit: 3)
        case .registryEntries:
            .init("Registry Entries", .rightsAndLicensing, .unorderedRecords, .extensionSchema, "RegistryId",
                  fields: [.registryOrganizationID, .registryItemID, .registryEntryRole])
        case .digitalSourceType: .init("Digital Source Type", .media, .resource, .extensionSchema, "DigitalSourceType")
        case .maxAvailableWidth: .init("Maximum Available Width", .media, .integer, .extensionSchema, "MaxAvailWidth")
        case .maxAvailableHeight: .init("Maximum Available Height", .media, .integer, .extensionSchema, "MaxAvailHeight")
        case .personality: .init("Personality", .gettyImages, .unorderedList, .getty, "Personality")
        case .routingDestinations: .init("Routing Destinations", .gettyImages, .unorderedList, .getty, "RoutingDestinations")
        case .routingExclusions: .init("Routing Exclusions", .gettyImages, .unorderedList, .getty, "RoutingExclusions")
        case .imageRank: .init("Image Rank", .gettyImages, .text, .getty, "ImageRank")
        case .composition: .init("Composition", .gettyImages, .text, .getty, "Composition")
        case .callForImage: .init("Call for Image", .gettyImages, .text, .getty, "CallForImage")
        case .exclusiveCoverage: .init("Exclusive Coverage", .gettyImages, .text, .getty, "ExclusiveCoverage")
        case .hierarchicalKeywords:
            .init("Hierarchical Keywords", .editorial, .unorderedList, .lightroom, "hierarchicalSubject")
        case .photoMechanicColorClass:
            .init("Photo Mechanic Color Class", .review, .integer, .photoMechanic, "ColorClass")
        case .photoMechanicTag:
            .init("Photo Mechanic Tag", .review, .text, .photoMechanic, "Tagged")
        }
    }
}

public enum IPTCRecordField: String, CaseIterable, Codable, CodingKeyRepresentable, Sendable {
    case locationName, locationSublocation, locationCity, locationStateOrProvince, locationCountry, locationCountryCode
    case locationWorldRegion, locationIDs
    case artworkTitle, artworkCreators, artworkDateCreated, artworkCircaDateCreated, artworkCopyrightNotice
    case artworkCreatorIDs, artworkContentDescription, artworkSource, artworkInventoryNumber, artworkInventoryURL
    case artworkPhysicalDescription, artworkStylePeriods, artworkContributionDescription, artworkCurrentCopyrightOwnerName
    case artworkCurrentCopyrightOwnerID, artworkCurrentLicensorName, artworkCurrentLicensorID
    case imageCreatorName, imageCreatorID, copyrightOwnerName, copyrightOwnerID, imageSupplierName, imageSupplierID
    case licensorName, licensorID, licensorStreetAddress, licensorExtendedAddress, licensorCity, licensorStateOrProvince
    case licensorPostalCode, licensorCountry, licensorPhoneType, licensorPhone, licensorAlternatePhoneType
    case licensorAlternatePhone, licensorEmail, licensorWebsite
    case registryOrganizationID, registryItemID, registryEntryRole

    public var title: String { descriptor.title }
    public var kind: IPTCFieldKind { descriptor.kind }
    var property: IPTCXMPName { descriptor.property }
    var listContainsResources: Bool { self == .locationIDs || self == .artworkCreatorIDs }

    private typealias Descriptor = (title: String, property: IPTCXMPName, kind: IPTCFieldKind)
    private static let descriptors = Dictionary(uniqueKeysWithValues: allCases.map { ($0, $0.makeDescriptor()) })
    private var descriptor: Descriptor { Self.descriptors[self]! }

    private func makeDescriptor() -> Descriptor {
        switch self {
        case .locationName: ("Name", .init(.extensionSchema, "LocationName"), .localizedText)
        case .locationSublocation: ("Sublocation", .init(.extensionSchema, "Sublocation"), .text)
        case .locationCity: ("City", .init(.extensionSchema, "City"), .text)
        case .locationStateOrProvince: ("State or Province", .init(.extensionSchema, "ProvinceState"), .text)
        case .locationCountry: ("Country", .init(.extensionSchema, "CountryName"), .text)
        case .locationCountryCode: ("Country Code", .init(.extensionSchema, "CountryCode"), .text)
        case .locationWorldRegion: ("World Region", .init(.extensionSchema, "WorldRegion"), .text)
        case .locationIDs: ("Location IDs", .init(.extensionSchema, "LocationId"), .unorderedList)
        case .artworkTitle: ("Title", .init(.extensionSchema, "AOTitle"), .localizedText)
        case .artworkCreators: ("Creators", .init(.extensionSchema, "AOCreator"), .orderedList)
        case .artworkCreatorIDs: ("Creator IDs", .init(.extensionSchema, "AOCreatorId"), .orderedList)
        case .artworkDateCreated: ("Date Created", .init(.extensionSchema, "AODateCreated"), .dateTime)
        case .artworkCircaDateCreated: ("Approximate Creation Date", .init(.extensionSchema, "AOCircaDateCreated"), .text)
        case .artworkCopyrightNotice: ("Copyright Notice", .init(.extensionSchema, "AOCopyrightNotice"), .text)
        case .artworkContentDescription: ("Content Description", .init(.extensionSchema, "AOContentDescription"), .localizedText)
        case .artworkSource: ("Source", .init(.extensionSchema, "AOSource"), .text)
        case .artworkInventoryNumber: ("Inventory Number", .init(.extensionSchema, "AOSourceInvNo"), .text)
        case .artworkInventoryURL: ("Inventory URL", .init(.extensionSchema, "AOSourceInvURL"), .resource)
        case .artworkPhysicalDescription:
            ("Physical Description", .init(.extensionSchema, "AOPhysicalDescription"), .localizedText)
        case .artworkStylePeriods: ("Style Periods", .init(.extensionSchema, "AOStylePeriod"), .unorderedList)
        case .artworkContributionDescription:
            ("Contribution Description", .init(.extensionSchema, "AOContributionDescription"), .localizedText)
        case .artworkCurrentCopyrightOwnerName:
            ("Copyright Owner Name", .init(.extensionSchema, "AOCurrentCopyrightOwnerName"), .text)
        case .artworkCurrentCopyrightOwnerID:
            ("Copyright Owner ID", .init(.extensionSchema, "AOCurrentCopyrightOwnerId"), .resource)
        case .artworkCurrentLicensorName: ("Licensor Name", .init(.extensionSchema, "AOCurrentLicensorName"), .text)
        case .artworkCurrentLicensorID: ("Licensor ID", .init(.extensionSchema, "AOCurrentLicensorId"), .resource)
        case .imageCreatorName: ("Name", .init(.plus, "ImageCreatorName"), .text)
        case .imageCreatorID: ("ID", .init(.plus, "ImageCreatorID"), .text)
        case .copyrightOwnerName: ("Name", .init(.plus, "CopyrightOwnerName"), .text)
        case .copyrightOwnerID: ("ID", .init(.plus, "CopyrightOwnerID"), .text)
        case .imageSupplierName: ("Name", .init(.plus, "ImageSupplierName"), .text)
        case .imageSupplierID: ("ID", .init(.plus, "ImageSupplierID"), .text)
        case .licensorName: ("Name", .init(.plus, "LicensorName"), .text)
        case .licensorID: ("ID", .init(.plus, "LicensorID"), .text)
        case .licensorStreetAddress: ("Street Address", .init(.plus, "LicensorStreetAddress"), .text)
        case .licensorExtendedAddress: ("Extended Address", .init(.plus, "LicensorExtendedAddress"), .text)
        case .licensorCity: ("City", .init(.plus, "LicensorCity"), .text)
        case .licensorStateOrProvince: ("State or Province", .init(.plus, "LicensorRegion"), .text)
        case .licensorPostalCode: ("Postal Code", .init(.plus, "LicensorPostalCode"), .text)
        case .licensorCountry: ("Country", .init(.plus, "LicensorCountry"), .text)
        case .licensorPhoneType: ("Phone Type", .init(.plus, "LicensorTelephoneType1"), .resource)
        case .licensorPhone: ("Phone", .init(.plus, "LicensorTelephone1"), .text)
        case .licensorAlternatePhoneType: ("Second Phone Type", .init(.plus, "LicensorTelephoneType2"), .resource)
        case .licensorAlternatePhone: ("Second Phone", .init(.plus, "LicensorTelephone2"), .text)
        case .licensorEmail: ("Email", .init(.plus, "LicensorEmail"), .text)
        case .licensorWebsite: ("Website", .init(.plus, "LicensorURL"), .resource)
        case .registryOrganizationID: ("Organization ID", .init(.extensionSchema, "RegOrgId"), .text)
        case .registryItemID: ("Item ID", .init(.extensionSchema, "RegItemId"), .text)
        case .registryEntryRole: ("Role", .init(.extensionSchema, "RegEntryRole"), .text)
        }
    }
}

private extension Array where Element == IPTCRecordField {
    static let location: Self = [
        .locationName, .locationSublocation, .locationCity, .locationStateOrProvince,
        .locationCountry, .locationCountryCode, .locationWorldRegion, .locationIDs
    ]
    static let artwork: Self = [
        .artworkTitle, .artworkCreators, .artworkCreatorIDs, .artworkDateCreated, .artworkCircaDateCreated,
        .artworkContentDescription,
        .artworkPhysicalDescription, .artworkStylePeriods, .artworkContributionDescription, .artworkCopyrightNotice,
        .artworkSource, .artworkInventoryNumber, .artworkInventoryURL, .artworkCurrentCopyrightOwnerName,
        .artworkCurrentCopyrightOwnerID, .artworkCurrentLicensorName, .artworkCurrentLicensorID
    ]
    static let licensor: Self = [
        .licensorName, .licensorID, .licensorStreetAddress, .licensorExtendedAddress, .licensorCity,
        .licensorStateOrProvince, .licensorPostalCode, .licensorCountry, .licensorPhoneType, .licensorPhone,
        .licensorAlternatePhoneType, .licensorAlternatePhone, .licensorEmail, .licensorWebsite
    ]
}

enum IPTCXMPNamespace {
    case dc, photoshop, core, extensionSchema, plus, xmpRights, photoMechanic, getty, lightroom, frameReview

    var declaration: (prefix: String, uri: String) {
        switch self {
        case .dc: ("dc", "http://purl.org/dc/elements/1.1/")
        case .photoshop: ("photoshop", "http://ns.adobe.com/photoshop/1.0/")
        case .core: ("Iptc4xmpCore", "http://iptc.org/std/Iptc4xmpCore/1.0/xmlns/")
        case .extensionSchema: ("Iptc4xmpExt", "http://iptc.org/std/Iptc4xmpExt/2008-02-29/")
        case .plus: ("plus", "http://ns.useplus.org/ldf/xmp/1.0/")
        case .xmpRights: ("xmpRights", "http://ns.adobe.com/xap/1.0/rights/")
        case .photoMechanic: ("photomechanic", "http://ns.camerabits.com/photomechanic/1.0/")
        case .getty: ("GettyImagesGIFT", "http://xmp.gettyimages.com/gift/1.0/")
        case .lightroom: ("lr", "http://ns.adobe.com/lightroom/1.0/")
        case .frameReview: ("fr", "https://daviddegner.com/ns/framereview/1.0/")
        }
    }
}

struct IPTCXMPName: Equatable, Sendable {
    let prefix: String
    let namespace: String
    let name: String

    init(_ namespace: IPTCXMPNamespace, _ name: String) {
        let declaration = namespace.declaration
        prefix = declaration.prefix
        self.namespace = declaration.uri
        self.name = name
    }

    var qualifiedName: String { "\(prefix):\(name)" }
}

struct IPTCLegacyDataset: Sendable {
    enum Format: Sendable {
        case text, date, time, subjectReference, objectAttribute
    }

    let record: UInt8 = 2
    let dataset: UInt8
    let maximumBytes: Int
    let format: Format

    init(_ dataset: UInt8, _ maximumBytes: Int, format: Format = .text) {
        self.dataset = dataset
        self.maximumBytes = maximumBytes
        self.format = format
    }
}

struct IPTCFieldDescriptor: Sendable {
    let title: String
    let group: IPTCFieldGroup
    let kind: IPTCFieldKind
    let property: IPTCXMPName
    let parent: IPTCXMPName?
    let legacyDataset: IPTCLegacyDataset?
    let secondaryLegacyDataset: IPTCLegacyDataset?
    let imageIOKey: String?
    let imageIOParentKey: String?
    let recordFields: [IPTCRecordField]
    let maximumRecordCount: Int?

    init(
        _ title: String, _ group: IPTCFieldGroup, _ kind: IPTCFieldKind, _ namespace: IPTCXMPNamespace, _ name: String,
        parent: IPTCXMPName? = nil, iim: IPTCLegacyDataset? = nil, secondIIM: IPTCLegacyDataset? = nil,
        imageIO: CFString? = nil, imageIOParent: CFString? = nil, fields: [IPTCRecordField] = [], limit: Int? = nil
    ) {
        self.title = title
        self.group = group
        self.kind = kind
        property = IPTCXMPName(namespace, name)
        self.parent = parent
        legacyDataset = iim
        secondaryLegacyDataset = secondIIM
        imageIOKey = imageIO.map { $0 as String }
        imageIOParentKey = imageIOParent.map { $0 as String }
        recordFields = fields
        maximumRecordCount = limit
    }

    static func contact(_ title: String, _ kind: IPTCFieldKind, _ name: String, _ imageIOKey: CFString) -> Self {
        Self(title, .creatorContact, kind, .core, name, parent: .init(.core, "CreatorContactInfo"),
             imageIO: imageIOKey, imageIOParent: kCGImagePropertyIPTCCreatorContactInfo)
    }
}
