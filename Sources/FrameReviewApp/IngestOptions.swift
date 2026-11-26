import Foundation
import FrameReviewCore

enum IngestFolderLayout: String, Codable, CaseIterable, Sendable {
    case flatten = "Flatten into destination"
    case sourceFolder = "Keep source folder name"
    case preserveHierarchy = "Preserve source directory structure"
}

enum IngestFileFilter: String, Codable, CaseIterable, Sendable {
    case all = "RAW and non-RAW"
    case rawOnly = "RAW only"
    case nonRAWOnly = "Non-RAW only"

    func files(in capture: PhotoCapture) -> [PhotoFile] {
        let files = capture.files.filter { file in
            switch (self, file.kind) {
            case (.rawOnly, .raster), (.nonRAWOnly, .raw), (.nonRAWOnly, .adjustment):
                false
            default:
                true
            }
        }
        return files.contains { $0.kind.isImage } ? files : []
    }
}

enum IngestLockFilter: String, Codable, CaseIterable, Sendable {
    case all = "Locked and unlocked"
    case locked = "Locked only"
    case unlocked = "Unlocked only"

    func includes(_ isLocked: Bool) -> Bool {
        switch self {
        case .all: true
        case .locked: isLocked
        case .unlocked: !isLocked
        }
    }
}

enum IngestMetadataChoice: String, Codable, CaseIterable, Sendable {
    case none = "Keep existing metadata"
    case saved = "Apply saved caption template"
    case job = "Apply a template for this ingest"
}

enum IngestCompletion: String, Codable, CaseIterable, Sendable {
    case firstVerified = "Open when the first capture verifies"
    case finished = "Open after ingest completes"
    case closed = "Keep the destination closed"
}

struct IngestOptions: Codable, Equatable {
    var primaryPath: String?
    var backupPath: String?
    var layout: IngestFolderLayout = .flatten
    var separateSources = false
    var jobFolderPattern = ""
    var jobName = ""
    var jobSequence = 1
    var jobSequenceDigits = 3
    var filenamePattern = ""
    var sequenceStart = 1
    var sequenceDigits = 4
    var fileFilter: IngestFileFilter = .all
    var lockFilter: IngestLockFilter = .all
    var incremental = false
    var metadata: IngestMetadataChoice = .none
    var captionTemplateID: UUID?
    var jobTemplate = CaptionTemplate()
    var completion: IngestCompletion = .firstVerified
    var openInBackground = false
    var ejectWhenComplete = false

    func jobFolder(on date: Date) throws -> String? {
        if jobFolderPattern.contains("{original}") {
            throw IngestPatternError.originalNameInJobFolder
        }
        return try CopyPhotoOptions(
            filenamePattern: jobFolderPattern, jobName: jobName,
            sequenceStart: jobSequence, sequenceDigits: jobSequenceDigits
        ).outputStem(original: "", on: date, offset: 0)
    }

    func outputStem(original: String, on date: Date, offset: Int) throws -> String? {
        try CopyPhotoOptions(
            filenamePattern: filenamePattern, jobName: jobName,
            sequenceStart: sequenceStart, sequenceDigits: sequenceDigits
        ).outputStem(original: original, on: date, offset: offset)
    }
}

struct IngestPreset: Codable, Equatable, Identifiable {
    var id = UUID()
    var name: String
    var options: IngestOptions
}

private enum IngestPatternError: LocalizedError {
    case originalNameInJobFolder

    var errorDescription: String? {
        "Use “{original}” in filenames. A job folder has one name for the whole ingest."
    }
}
