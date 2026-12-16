import Foundation
import FrameReviewCore

/// The template last chosen from the Ingest metadata menu. Editing fields never changes it.
enum IngestTemplateChoice: Codable, Hashable {
    case current
    case named(UUID)
}

struct IngestOptions: Codable, Equatable {
    var primaryPath: String?
    var backupPath: String?
    var destinationPaths: [String] {
        get { [primaryPath, backupPath].compactMap { $0 } }
        set {
            primaryPath = newValue.first
            backupPath = newValue.dropFirst().first
        }
    }
    var folderPattern = ""
    var slug = ""
    var ingestNumber = 1
    var ingestNumberDigits = 3
    var filenamePattern = ""
    var sequenceStart = 1
    var sequenceDigits = 4
    /// Number each capture date separately, starting at one.
    var resetsSequenceDaily = false
    /// The next filename number for capture dates an earlier ingest numbered with daily sequence reset on.
    var dailySequences: [String: Int] = [:]
    var incremental = false
    var template: IngestTemplateChoice?
    var metadata = CaptionTemplate()
    var metadataLayout = MetadataTemplateLayout.standard

    /// Destination checks depend on routing and rendered names. A metadata edit must
    /// neither cancel an outstanding capacity check nor discard its result.
    var destinationOptions: Self {
        var options = self
        options.template = nil
        options.metadata = CaptionTemplate()
        options.metadataLayout = .standard
        return options
    }

    static var initialDefaults: Self {
        var options = Self(
            folderPattern: "{datesort}_{slug}", filenamePattern: "{datesort}_{slug}_{sequence}",
            sequenceDigits: 5, incremental: true
        )
        let freelance = IngestMetadataPresets.freelance
        options.load(freelance, choice: .named(freelance.id), defaultLayout: .standard)
        return options
    }

    /// Show a template's fields and fill them with its values.
    mutating func load(_ preset: CaptionTemplatePreset, choice: IngestTemplateChoice, defaultLayout: MetadataTemplateLayout) {
        template = choice
        metadata = preset.template
        metadataLayout = preset.ingestLayout ?? defaultLayout
    }

    private static let captureDateVariables = ["capturedate", "datesortdash", "dtsd", "datesort", "dats", "year4", "yr4", "month0", "mn0", "day0"]
    /// In a folder name, {sequence} is the Ingest Number too.
    private static let ingestNumberVariables = ["ingestsequence", "ingestseq", "iseq", "sequence"]
    private static let filenameSequenceVariables = ["sequence", "seqn"]

    var usesSlug: Bool { Self.uses(["slug"], in: folderPattern) || Self.uses(["slug"], in: filenamePattern) }
    var folderUsesCaptureDate: Bool { Self.uses(Self.captureDateVariables, in: folderPattern) }
    var usesIngestNumber: Bool { Self.uses(Self.ingestNumberVariables, in: folderPattern) }
    var usesFilenameSequence: Bool { Self.uses(Self.filenameSequenceVariables, in: filenamePattern) }
    var usesCaptureDate: Bool {
        folderUsesCaptureDate || Self.uses(Self.captureDateVariables, in: filenamePattern)
            || (resetsSequenceDaily && usesFilenameSequence)
    }

    func needsSlug(for metadataVariables: Set<String>) -> Bool {
        usesSlug || metadataVariables.contains("slug")
    }

    func usesSequence(for metadataVariables: Set<String>) -> Bool {
        usesFilenameSequence || metadataVariables.contains("sequence")
    }

    func needsCaptureDate(for metadataVariables: Set<String>) -> Bool {
        usesCaptureDate || !metadataVariables.isDisjoint(with: Self.captureDateVariables)
            || (resetsSequenceDaily && usesSequence(for: metadataVariables))
    }

    func usesIngestNumber(for metadataVariables: Set<String>) -> Bool {
        usesIngestNumber || metadataVariables.contains("ingestsequence")
    }

    var filenameSequenceValue: String { Self.formatSequence(IngestSequenceNumbers(self).next, digits: sequenceDigits) }

    func dailySequenceValue(on date: Date, timeZone: TimeZone = .current) -> String {
        Self.formatSequence(dailySequences[Self.day(date, in: timeZone)] ?? 1, digits: sequenceDigits)
    }

    static func formatSequence(_ number: Int, digits: Int) -> String {
        (try? FilenameSequence(start: number, digits: digits).number()) ?? String(number)
    }

    func folderComponents(on date: Date, timeZone: TimeZone = .current, captureDay: String? = nil) throws -> [String] {
        let pattern = folderPattern.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pattern.isEmpty else { return [] }
        if pattern.contains("{original}") { throw IngestPatternError.filenameVariableInFolder("original") }
        let naming = TransferNaming(slug: slug, sequenceStart: ingestNumber, sequenceDigits: ingestNumberDigits)
        return try pattern.split(separator: "/", omittingEmptySubsequences: false).map { component in
            let component = component.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !component.isEmpty else { throw IngestPatternError.invalidFolderPath }
            return try naming.render(component, for: .ingestFolder, on: date, timeZone: timeZone) {
                try additionalVariable($0, date: date, timeZone: timeZone, captureDay: captureDay, original: nil, sequence: nil)
            }
        }
    }

    func outputStem(
        original: String, on date: Date, sequence: Int, timeZone: TimeZone = .current, captureDay: String? = nil
    ) throws -> String? {
        let pattern = filenamePattern.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pattern.isEmpty else { return nil }
        let naming = TransferNaming(slug: slug, sequenceStart: sequence, sequenceDigits: sequenceDigits)
        return try naming.render(pattern, for: .filename(original: original, offset: 0), on: date, timeZone: timeZone) {
            try additionalVariable($0, date: date, timeZone: timeZone, captureDay: captureDay,
                                   original: original, sequence: sequence)
        }
    }

    static func day(_ date: Date, in timeZone: TimeZone) -> String {
        TransferNaming.day(date, in: timeZone)
    }

    private static func uses(_ variables: [String], in pattern: String) -> Bool {
        variables.contains { pattern.contains("{\($0)}") }
    }

    private func additionalVariable(
        _ name: String, date: Date, timeZone: TimeZone, captureDay: String?, original: String?, sequence: Int?
    ) throws -> String? {
        switch name {
        case "ingestdate":
            return Self.day(date, in: timeZone)
        case "todaysort", "tdys":
            return Self.day(date, in: timeZone).replacingOccurrences(of: "-", with: "")
        case "filenamebase", "fbas":
            guard let original else { throw IngestPatternError.filenameVariableInFolder(name) }
            return original
        case "seqn":
            guard let sequence else { throw IngestPatternError.filenameVariableInFolder(name) }
            return Self.formatSequence(sequence, digits: sequenceDigits)
        case "ingestsequence", "ingestseq", "iseq":
            guard sequence == nil else { throw IngestPatternError.folderVariableInFilename(name) }
            return Self.formatSequence(ingestNumber, digits: ingestNumberDigits)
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

/// Hands out filename numbers for one ingest and records where the next ingest continues.
struct IngestSequenceNumbers: Equatable, Sendable {
    private let maximum: Int
    private let resetsDaily: Bool
    private(set) var next: Int
    private(set) var daily: [String: Int]

    init(_ options: IngestOptions) {
        maximum = (0..<min(max(1, options.sequenceDigits), 12)).reduce(0) { value, _ in value * 10 + 9 }
        resetsDaily = options.resetsSequenceDaily
        next = (0...maximum).contains(options.sequenceStart) ? options.sequenceStart : 1
        daily = options.dailySequences
    }

    mutating func take(on captureDay: String?) throws -> Int {
        if resetsDaily, let captureDay {
            let number = daily[captureDay] ?? 1
            guard number <= maximum else { throw IngestSequenceError.exhausted(captureDay) }
            daily[captureDay] = number + 1
            return number
        }
        let number = next
        next = next == maximum ? 1 : next + 1
        return number
    }

    /// The options the next ingest starts from.
    func recorded(in options: IngestOptions) -> IngestOptions {
        var options = options
        if resetsDaily {
            options.dailySequences = daily
        } else {
            options.sequenceStart = next
        }
        return options
    }
}

enum IngestSequenceError: LocalizedError {
    case exhausted(String)

    var errorDescription: String? {
        switch self {
        case .exhausted(let day): "Sequence numbers for \(day) reached the digit limit. Increase Digits in Naming Options."
        }
    }
}

private enum IngestPatternError: LocalizedError {
    case invalidFolderPath
    case filenameVariableInFolder(String)
    case folderVariableInFilename(String)
    case missingCaptureDate

    var errorDescription: String? {
        switch self {
        case .invalidFolderPath: "Enter a name for each part of the relative folder path."
        case .filenameVariableInFolder(let name): "Use “{\(name)}” in File Names."
        case .folderVariableInFilename(let name): "Use “{\(name)}” in Folder Name."
        case .missingCaptureDate: "A capture date is needed to resolve this name."
        }
    }
}
