import Foundation
import FrameReviewMetadata

public enum CaptionTemplateField: String, CaseIterable, Codable, CodingKeyRepresentable, Identifiable, Sendable {
    case caption, headline, keywords, creator, credit, copyright

    public var id: Self { self }
    public var title: String { rawValue.capitalized }
}

public enum MetadataTemplateField: Hashable, Codable, Identifiable, CaseIterable, Sendable {
    case common(CaptionTemplateField)
    case iptc(IPTCField)
    case rating, xmpLabel

    public static let allCases = CaptionTemplateField.allCases.map(Self.common)
        + IPTCField.allCases.map(Self.iptc) + [.rating, .xmpLabel]

    public var id: Self { self }

    public var title: String {
        switch self {
        case .common(let field): field.title
        case .iptc(let field) where field.group == .creatorContact: "Creator \(field.title)"
        case .iptc(let field): field.title
        case .rating: "Rating"
        case .xmpLabel: "XMP Label"
        }
    }
}

extension XMPPatch {
    public var writtenTemplateFields: Set<MetadataTemplateField> {
        let changes: [(CaptionTemplateField, XMPChange<String>)] = [
            (.caption, caption), (.headline, headline), (.creator, creator), (.credit, credit), (.copyright, copyright)
        ]
        var fields = Set(changes.compactMap { field, change in change == .unchanged ? nil : MetadataTemplateField.common(field) })
        if keywords != .unchanged { fields.insert(.common(.keywords)) }
        if rating != .unchanged { fields.insert(.rating) }
        if label != .unchanged { fields.insert(.xmpLabel) }
        if dateCreatedSource != nil { fields.insert(.iptc(.dateCreated)) }
        if !supplementalCategoryEdits.isEmpty { fields.insert(.iptc(.supplementalCategories)) }
        fields.formUnion(iptc.keys.map(MetadataTemplateField.iptc))
        fields.formUnion(iptcAppends.keys.map(MetadataTemplateField.iptc))
        return fields
    }

    /// The caller selects one source for each field before combining these changes.
    public func fillingTemplateFields(from inherited: XMPPatch) -> Self {
        var patch = self
        var inherited = inherited
        if patch.templateVariableStyle == .frameReview || inherited.templateVariableStyle == .frameReview {
            patch = patch.convertingPhotoMechanicDateAlias()
            inherited = inherited.convertingPhotoMechanicDateAlias()
        }
        func take<Value>(_ key: WritableKeyPath<XMPPatch, XMPChange<Value>>) {
            if patch[keyPath: key] == .unchanged { patch[keyPath: key] = inherited[keyPath: key] }
        }
        if patch.caption == .unchanged { patch.captionPlacement = inherited.captionPlacement }
        take(\.caption)
        take(\.headline)
        take(\.creator)
        take(\.credit)
        take(\.copyright)
        take(\.rating)
        take(\.label)
        if patch.keywords == .unchanged { patch.keywords = inherited.keywords }
        patch.iptc.merge(inherited.iptc) { assignment, _ in assignment }
        patch.iptcAppends.merge(inherited.iptcAppends) { assignment, _ in assignment }
        patch.dateCreatedSource = patch.dateCreatedSource ?? inherited.dateCreatedSource
        patch.templateVariableValues = patch.templateVariableValues ?? inherited.templateVariableValues
        patch.supplementalCategoryEdits.merge(inherited.supplementalCategoryEdits) { assignment, _ in assignment }
        if patch.templateVariableStyle == nil { patch.templateVariableStyle = inherited.templateVariableStyle }
        else if patch.templateVariableStyle == .photoMechanic, inherited.templateVariableStyle == .photoMechanicExtended {
            patch.templateVariableStyle = .photoMechanicExtended
        }
        return patch
    }
}

extension MetadataProjectionRecipe {
    /// Imported bylines, translations and fractional ratings travel outside the scalar patch.
    public var writtenTemplateFields: Set<MetadataTemplateField> {
        var fields = patch.writtenTemplateFields
        if creatorSequence != nil { fields.insert(.common(.creator)) }
        if fractionalRating != nil { fields.insert(.rating) }
        for property in localized ?? [] {
            switch property.field {
            case .caption: fields.insert(.common(.caption))
            case .copyright: fields.insert(.common(.copyright))
            case .editorial(let field): fields.insert(.iptc(field))
            }
        }
        return fields
    }
}

public struct MetadataWriteIssue: Equatable, Sendable {
    public var message: String
    public var publicationUncertain: Bool
    public var fields: Set<MetadataTemplateField>
    public var needsSavedEmbedding: Bool
    /// Only a verified embed or Undo of this XMP change settles a companion failure.
    public var sidecarEdits: [MetadataTemplateField: UUID]

    public init(
        message: String, publicationUncertain: Bool, fields: Set<MetadataTemplateField> = [],
        needsSavedEmbedding: Bool = false, sidecarEdits: [MetadataTemplateField: UUID] = [:]
    ) {
        self.message = message
        self.publicationUncertain = publicationUncertain
        self.fields = fields
        self.needsSavedEmbedding = needsSavedEmbedding
        self.sidecarEdits = sidecarEdits
    }
}

public struct InterruptedSidecarWrite: Sendable {
    public let id: UUID
    public let folder: URL
    public var capture: PhotoCapture
    public let intendedVersion: XMPVersion
    public let writtenDraftValue: XMPMetadata?
    public let fields: Set<MetadataTemplateField>
    public var batch: Bool
    public var embedding: PendingMetadataEmbedding?

    public static let message = "\(AppMetadata.displayName) couldn’t confirm this \(MetadataReadOrder.Source.sidecar.title) save. Check Result before writing again."

    public init(
        id: UUID, folder: URL, capture: PhotoCapture, intendedVersion: XMPVersion,
        writtenDraftValue: XMPMetadata?, fields: Set<MetadataTemplateField>,
        batch: Bool = false, embedding: PendingMetadataEmbedding? = nil
    ) {
        self.id = id
        self.folder = folder
        self.capture = capture
        self.intendedVersion = intendedVersion
        self.writtenDraftValue = writtenDraftValue
        self.fields = fields
        self.batch = batch
        self.embedding = embedding
    }
}

extension PendingMetadataEmbedding {
    /// A retry writes its whole recipe. Never replay a field already settled
    /// by a later command, even if another field on the image still failed.
    public func stillOwes(_ projection: CaptureMetadataProjection, in issues: [URL: MetadataWriteIssue]) -> Bool {
        guard let issue = issues[projection.image.url], !issue.publicationUncertain else { return false }
        let fields = (requestedEdit ?? projection.recipe).writtenTemplateFields
        return !fields.isEmpty && fields.allSatisfy { issue.sidecarEdits[$0] == id }
    }

    public func canRetry(
        for capture: PhotoCapture, sidecarVersion: XMPVersion?, in issues: [URL: MetadataWriteIssue]
    ) -> Bool {
        guard captureID == capture.id, !remaining.isEmpty,
              expectedImages == capture.files.filter({ $0.kind.isImage }) else { return false }
        return remaining.allSatisfy { projection in
            projection.sidecar == capture.reviewSidecar
                && (sidecarVersion == nil || projection.sidecarVersion == sidecarVersion)
                && stillOwes(projection, in: issues)
        }
    }
}

/// Captures what the file actually contains (or that readback failed) when a save conflicts or fails verification.
public struct MetadataConflictSnapshot: Equatable, Sendable {
    public enum FileState: Equatable, Sendable {
        case known(XMPMetadata)
        case unknown(String)
    }

    public struct Difference: Equatable, Sendable {
        public let field: MetadataTemplateField
        public let inFile: String?
        public let proposed: String?

        public init(field: MetadataTemplateField, inFile: String?, proposed: String?) {
            self.field = field
            self.inFile = inFile
            self.proposed = proposed
        }
    }

    public let fileState: FileState
    public let differences: [Difference]

    public init(fileState: FileState, differences: [Difference]) {
        self.fileState = fileState
        self.differences = differences
    }

    public var isKnown: Bool {
        if case .known = fileState { return true }
        return false
    }

    public var currentValues: XMPMetadata? {
        if case .known(let values) = fileState { return values }
        return nil
    }

    public var readError: String? {
        if case .unknown(let message) = fileState { return message }
        return nil
    }

    public static func unknown(_ reason: String) -> Self {
        Self(fileState: .unknown(reason), differences: [])
    }

    public static func comparing(
        review: XMPReviewMetadata, proposed: XMPMetadata, editedFields: Set<MetadataTemplateField>
    ) -> Self {
        if let sidecarError = review.sidecarWriteError {
            return .unknown(sidecarError.localizedDescription)
        }
        let fields = editedFields.isEmpty ? Set(MetadataTemplateField.allCases) : editedFields
        if (fields.contains(.rating) && review.marks.unreadable.contains(.rating))
            || (fields.contains(.xmpLabel) && review.marks.unreadable.contains(.label))
            || (fields.contains(.iptc(.photoMechanicTag)) && review.marks.unreadable.contains(.tag)) {
            return .unknown("Current file metadata could not be read reliably.")
        }
        return comparing(inFile: review.values, proposed: proposed, editedFields: editedFields)
    }

    public static func comparing(
        inFile: XMPMetadata, proposed: XMPMetadata, editedFields: Set<MetadataTemplateField>
    ) -> Self {
        let fields = editedFields.isEmpty ? Set(MetadataTemplateField.allCases) : editedFields
        var diffs: [Difference] = []
        for field in MetadataTemplateField.allCases where fields.contains(field) {
            let currentText = Self.displayText(for: field, in: inFile)
            let proposedText = Self.displayText(for: field, in: proposed)
            if currentText != proposedText {
                diffs.append(Difference(field: field, inFile: currentText, proposed: proposedText))
            }
        }
        return Self(fileState: .known(inFile), differences: diffs)
    }

    private static func displayText(for field: MetadataTemplateField, in metadata: XMPMetadata) -> String? {
        switch field {
        case .common(.caption): metadata.caption.flatMap { $0.isEmpty ? nil : $0 }
        case .common(.headline): metadata.headline.flatMap { $0.isEmpty ? nil : $0 }
        case .common(.creator): metadata.creator.flatMap { $0.isEmpty ? nil : $0 }
        case .common(.credit): metadata.credit.flatMap { $0.isEmpty ? nil : $0 }
        case .common(.copyright): metadata.copyright.flatMap { $0.isEmpty ? nil : $0 }
        case .common(.keywords): metadata.keywords.isEmpty ? nil : metadata.keywords.joined(separator: ", ")
        case .rating: metadata.rating.map(String.init)
        case .xmpLabel: metadata.label.flatMap { $0.isEmpty ? nil : $0 }
        case .iptc(let iptc):
            switch metadata.iptc[iptc] {
            case .text(let value): value.isEmpty ? nil : value
            case .list(let values): values.isEmpty ? nil : values.joined(separator: ", ")
            case .records(let records): records.isEmpty ? nil : "\(records.count) entries"
            case nil: nil
            }
        }
    }
}
