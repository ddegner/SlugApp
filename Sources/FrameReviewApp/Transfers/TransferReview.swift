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
    let template: ReviewedTemplate
    let gpsFields: Set<IPTCField>
    let locationWarning: String?

    var blockingIssue: (message: String, destination: URL)? {
        if let conflict = preview.nameConflicts.first {
            return (conflict.reason.localizedDescription, conflict.proposedDestinations.first ?? preview.destination)
        }
        if !preview.skippedGroups.isEmpty { return ("A filename conflicts with an existing file.", preview.destination) }
        for item in preview.items {
            if let failure = item.metadataIssue {
                return ("\(item.source.lastPathComponent) · \(failure.reason)", preview.destination)
            }
        }
        return preview.items.isEmpty ? ("No files to copy.", preview.destination) : nil
    }

    var canCommit: Bool { blockingIssue == nil }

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
    let overrides: TemplateLocations
    let template: ReviewedTemplate
    let metadataVariables: Set<String>
    let locations: IngestLocationSummary

    @MainActor func matches(_ draft: IngestDraft) -> Bool {
        draft.primary === primary && draft.backup === backup && draft.ingestOptions == options
            && draft.ingestLocationOverrides.trimmed == overrides
    }
}
