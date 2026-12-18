import Foundation
import FrameReviewCore

/// A plan and the values used to produce it are published and discarded together.
struct ReviewedRename {
    let job: FileJob
    let recipe: RenameRecipe
}

struct ReviewedTemplate {
    let name: String?
    let hasChanges: Bool
}

struct ReviewedCopy {
    let preview: PhotoCopyPreview
    let captures: [PhotoCapture]
    let root: FolderLease
    let options: CopyPhotoOptions
    let writePolicy: MetadataWritePolicy
    var readOrder: MetadataReadOrder = .default
    let template: ReviewedTemplate
    let gpsFields: Set<IPTCField>
    let locationWarning: String?

    var canCommit: Bool {
        !preview.items.isEmpty && preview.nameConflicts.isEmpty && preview.skippedGroups.isEmpty
            && !preview.items.contains { $0.metadataIssue != nil }
    }

    @MainActor func matches(_ draft: CopyDraft) -> Bool {
        draft.copyDestinationRoot === root && draft.copyOptions == options && draft.enteredCopyPath == nil
    }
}

struct ReviewedIngest {
    let preview: IngestPreview
    let sequences: IngestSequenceNumbers
    let primary: FolderLease
    let backup: FolderLease?
    let options: IngestOptions
    let writePolicy: MetadataWritePolicy
    var readOrder: MetadataReadOrder = .default
    let overrides: TemplateLocations
    let template: ReviewedTemplate
    let metadataVariables: Set<String>
    let locations: IngestLocationSummary

    @MainActor func matches(_ draft: IngestDraft, policy: MetadataWritePolicy, order: MetadataReadOrder = .default) -> Bool {
        draft.primary === primary && draft.backup === backup && draft.ingestOptions == options
            && draft.ingestLocationOverrides.trimmed == overrides && writePolicy == policy && readOrder == order
    }
}
