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
    var metadataLayout: MetadataTemplateLayout?
    var usesPausedJobTemplate: Bool?
    var completion: IngestCompletion = .firstVerified
    var openInBackground = false
    var ejectWhenComplete = false

    static let initialManualDefaults = Self(
        jobFolderPattern: "{datesort}_{job}", filenamePattern: "{datesort}_{job}_{sequence}",
        sequenceDigits: 5, incremental: true, captionTemplateID: IngestMetadataPresets.freelanceID
    )

    var forManualIngest: Self {
        keepingLegacyTransferSettings(from: Self())
    }

    // Preserve transfer settings recorded by older versions when updating a preset.
    func keepingLegacyTransferSettings(from settings: Self) -> Self {
        var options = self
        options.layout = settings.layout
        options.separateSources = settings.separateSources
        options.fileFilter = settings.fileFilter
        options.lockFilter = settings.lockFilter
        options.completion = settings.completion
        options.openInBackground = settings.openInBackground
        options.ejectWhenComplete = settings.ejectWhenComplete
        return options
    }

    var appliesMetadata: Bool {
        get { metadata != .none }
        set {
            guard newValue != appliesMetadata else { return }
            if newValue {
                metadata = selectedMetadataTemplate
                usesPausedJobTemplate = nil
            } else {
                usesPausedJobTemplate = metadata == .job ? true : nil
                metadata = .none
            }
        }
    }

    var selectedMetadataTemplate: IngestMetadataChoice {
        get { metadata == .none ? (usesPausedJobTemplate == true ? .job : .saved) : metadata }
        set {
            if metadata == .none {
                usesPausedJobTemplate = newValue == .job ? true : nil
            } else {
                metadata = newValue
            }
        }
    }

    private static let captureDateVariables = ["capturedate", "datesortdash", "dtsd", "datesort", "dats", "year4", "yr4", "month0", "mn0", "day0"]
    private static let jobSequenceVariables = ["sequence", "ingestsequence", "ingestseq", "iseq"]
    private static let filenameSequenceVariables = ["sequence", "seqn"]

    var jobFolderUsesCaptureDate: Bool { Self.uses(Self.captureDateVariables, in: jobFolderPattern) }
    var usesCaptureDate: Bool { jobFolderUsesCaptureDate || Self.uses(Self.captureDateVariables, in: filenamePattern) }
    var usesJobSequence: Bool { Self.uses(Self.jobSequenceVariables, in: jobFolderPattern) }
    var usesFilenameSequence: Bool { Self.uses(Self.filenameSequenceVariables, in: filenamePattern) }

    var filenameSequenceValue: String {
        (try? RenameRecipe(prefix: "", start: sequenceStart, padding: sequenceDigits)
            .filename(groupOffset: 0, extension: "")) ?? String(sequenceStart)
    }

    static func parseFilenameSequence(_ value: String) -> (start: Int, digits: Int)? {
        let digits = value.utf8.count
        guard (1...19).contains(digits), value.utf8.allSatisfy({ (48...57).contains($0) }),
              let start = Int(value), digits <= 12 || value == String(start) else { return nil }
        return (start, min(digits, 12))
    }

    func jobFolderComponents(on date: Date, timeZone: TimeZone = .current, captureDay: String? = nil) throws -> [String] {
        let pattern = jobFolderPattern.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pattern.isEmpty else { return [] }
        if pattern.contains("{original}") { throw IngestPatternError.filenameVariableInJobFolder("original") }
        return try pattern.split(separator: "/", omittingEmptySubsequences: false).map { component in
            let renderer = CopyPhotoOptions(
                filenamePattern: String(component), jobName: jobName,
                sequenceStart: jobSequence, sequenceDigits: jobSequenceDigits
            )
            guard let name = try renderer.outputStem(original: "", on: date, offset: 0, timeZone: timeZone, additionalVariable: {
                try additionalVariable($0, date: date, timeZone: timeZone, captureDay: captureDay, original: nil, offset: nil)
            }) else { throw IngestPatternError.invalidFolderPath }
            return name
        }
    }

    func outputStem(
        original: String, on date: Date, offset: Int, timeZone: TimeZone = .current, captureDay: String? = nil,
        jobFolder: [String]? = nil
    ) throws -> String? {
        try CopyPhotoOptions(
            filenamePattern: filenamePattern, jobName: jobName,
            sequenceStart: sequenceStart, sequenceDigits: sequenceDigits
        ).outputStem(original: original, on: date, offset: offset, timeZone: timeZone) {
            try additionalVariable($0, date: date, timeZone: timeZone, captureDay: captureDay,
                                   original: original, offset: offset, jobFolder: jobFolder)
        }
    }

    static func day(_ date: Date, in timeZone: TimeZone) -> String {
        Date.ISO8601FormatStyle(timeZone: timeZone).year().month().day().dateSeparator(.dash).format(date)
    }

    private static func uses(_ variables: [String], in pattern: String) -> Bool {
        variables.contains { pattern.contains("{\($0)}") }
    }

    private func additionalVariable(
        _ name: String, date: Date, timeZone: TimeZone, captureDay: String?, original: String?, offset: Int?,
        jobFolder: [String]? = nil
    ) throws -> String? {
        switch name {
        case "ingestdate":
            return Self.day(date, in: timeZone)
        case "todaysort", "tdys":
            return Self.day(date, in: timeZone).replacingOccurrences(of: "-", with: "")
        case "folderslug":
            guard offset != nil else { throw IngestPatternError.filenameVariableInJobFolder(name) }
            let components = try jobFolder ?? jobFolderComponents(on: date, timeZone: timeZone, captureDay: captureDay)
            guard let folder = components.last else { throw IngestPatternError.missingFolderSlug }
            // The YYYY placeholders occur in the setup example before the capture date is read.
            let prefix = folder.prefixMatch(of: /(?:[0-9]{8}|[0-9]{4}-[0-9]{2}-[0-9]{2}|YYYYMMDD|YYYY-MM-DD)(?:_|$)|_/)
            let slug = folder[(prefix?.range.upperBound ?? folder.startIndex)...]
            guard !slug.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw IngestPatternError.missingFolderSlug }
            return String(slug)
        case "filenamebase", "fbas":
            guard let original else { throw IngestPatternError.filenameVariableInJobFolder(name) }
            return original
        case "seqn":
            guard let offset else { throw IngestPatternError.filenameVariableInJobFolder(name) }
            return try RenameRecipe(prefix: "", start: sequenceStart, padding: sequenceDigits)
                .filename(groupOffset: offset, extension: "")
        case "ingestsequence", "ingestseq", "iseq":
            guard offset == nil else { throw IngestPatternError.jobVariableInFilename(name) }
            return try RenameRecipe(prefix: "", start: jobSequence, padding: jobSequenceDigits)
                .filename(groupOffset: 0, extension: "")
        case "capturedate", "datesortdash", "dtsd", "datesort", "dats", "year4", "yr4", "month0", "mn0", "day0":
            guard let captureDay else { throw IngestPatternError.missingCaptureDate }
            switch name {
            case "datesort", "dats": return captureDay.replacingOccurrences(of: "-", with: "")
            case "year4", "yr4": return String(captureDay.prefix(4))
            case "month0", "mn0": return String(captureDay.dropFirst(5).prefix(2))
            case "day0": return String(captureDay.suffix(2))
            default: return captureDay
            }
        default:
            return nil
        }
    }
}

struct IngestPreset: Codable, Equatable, Identifiable {
    var id = UUID()
    var name: String
    var options: IngestOptions
}

private enum IngestPatternError: LocalizedError {
    case invalidFolderPath
    case filenameVariableInJobFolder(String)
    case jobVariableInFilename(String)
    case missingCaptureDate
    case missingFolderSlug

    var errorDescription: String? {
        switch self {
        case .invalidFolderPath: "Enter a name for each part of the relative folder path."
        case .filenameVariableInJobFolder(let name): "Use “{\(name)}” in filenames."
        case .jobVariableInFilename(let name): "Use “{\(name)}” in Folder Name."
        case .missingCaptureDate: "A capture date is needed to resolve this name."
        case .missingFolderSlug: "Add a slug to Folder Name to use “{folderslug}”."
        }
    }
}
