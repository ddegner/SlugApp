import AppKit
import Darwin
import Foundation
import FrameReviewCore
import Observation
import OSLog

struct SavedWorkspace: Codable {
    var marks: [String: LocalMark] = [:]
    var foldersIncludingSubfolders: Set<String>?
    var serverFoldersIncludingSubfolders: Set<String>?
    var renamePrefix = ""
    var renamePattern: String?
    var renameNumber: String?
    var renameTemplates: [RenameTemplate]?
    var template: CaptionTemplate = IngestMetadataPresets.freelance.template
    var captionTemplates: [CaptionTemplatePreset]?
    var copyPhotoOptions: CopyPhotoOptions?
    var copyPhotoPresets: [CopyPhotoPreset]?
    var downloadTemplates: [ServerDownloadTemplate]?
    var serverCopyTemplates: [ServerCopyTemplate]?
    var exportDestinations: ExportDestinations?
    var ingestOptions: IngestOptions?
    var creatorDefaults: CaptionTemplate?
    var creatorDefaultsOrder: [MetadataTemplateField]?
    var ingestDestinations: [IngestDestination] = []
    // Older workspaces kept bookmarks only for the last ingest.
    var lastIngestDestinations: [FolderReference]?
    var defaultIngestDestination: FolderReference?
    var externalEditorPath: String?
    var externalEditorBookmark: Data?
    var externalEditorPreferences: ExternalEditorPreferences?
    var customSortPresets: [ReviewCustomSortPreset]?

    var reviewSortPresets: [ReviewCustomSortPreset] {
        ReviewCustomSortPreset.defaults.map { standard in
            customSortPresets?.first { $0.slot == standard.slot } ?? standard
        }
    }

    var namedCaptionTemplates: [CaptionTemplatePreset] { captionTemplates ?? [] }

    func resolveCaptionTemplate(id: UUID?) throws -> CaptionTemplate {
        guard let id else { return template }
        guard let preset = namedCaptionTemplates.first(where: { $0.id == id }) else {
            throw CaptionTemplateLibraryError.missing
        }
        return preset.template
    }

    func captionTemplateName(id: UUID?) -> String {
        guard let id else { return "Current Template" }
        return namedCaptionTemplates.first(where: { $0.id == id })?.name ?? "Unavailable Template"
    }
}

extension SavedWorkspace {
    /// Ingest and Copy Photos settings that no longer decode are dropped, so marks, favorites and templates still load.
    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        marks = try container.decode([String: LocalMark].self, forKey: .marks)
        foldersIncludingSubfolders = try container.decodeIfPresent(Set<String>.self, forKey: .foldersIncludingSubfolders)
        serverFoldersIncludingSubfolders = try container.decodeIfPresent(Set<String>.self, forKey: .serverFoldersIncludingSubfolders)
        renamePattern = try container.decodeIfPresent(String.self, forKey: .renamePattern)
        renamePrefix = try container.decode(String.self, forKey: .renamePrefix)
        renameNumber = try? container.decodeIfPresent(String.self, forKey: .renameNumber)
        renameTemplates = try? container.decodeIfPresent([RenameTemplate].self, forKey: .renameTemplates)
        template = try container.decode(CaptionTemplate.self, forKey: .template)
        captionTemplates = try container.decodeIfPresent([CaptionTemplatePreset].self, forKey: .captionTemplates)
        copyPhotoOptions = try? container.decodeIfPresent(CopyPhotoOptions.self, forKey: .copyPhotoOptions)
        copyPhotoPresets = try? container.decodeIfPresent([CopyPhotoPreset].self, forKey: .copyPhotoPresets)
        downloadTemplates = try? container.decodeIfPresent([ServerDownloadTemplate].self, forKey: .downloadTemplates)
        exportDestinations = try? container.decodeIfPresent(ExportDestinations.self, forKey: .exportDestinations)
        ingestOptions = try? container.decodeIfPresent(IngestOptions.self, forKey: .ingestOptions)
        creatorDefaults = try container.decodeIfPresent(CaptionTemplate.self, forKey: .creatorDefaults)?.creatorDefaultValues
        creatorDefaultsOrder = try? container.decodeIfPresent([MetadataTemplateField].self, forKey: .creatorDefaultsOrder)
        ingestDestinations = (try? container.decodeIfPresent([IngestDestination].self, forKey: .ingestDestinations)) ?? []
        lastIngestDestinations = try container.decodeIfPresent([FolderReference].self, forKey: .lastIngestDestinations)
        defaultIngestDestination = try container.decodeIfPresent(FolderReference.self, forKey: .defaultIngestDestination)
        externalEditorPath = try container.decodeIfPresent(String.self, forKey: .externalEditorPath)
        externalEditorBookmark = try container.decodeIfPresent(Data.self, forKey: .externalEditorBookmark)
        externalEditorPreferences = try container.decodeIfPresent(ExternalEditorPreferences.self, forKey: .externalEditorPreferences)
        customSortPresets = try container.decodeIfPresent([ReviewCustomSortPreset].self, forKey: .customSortPresets)
    }
}
