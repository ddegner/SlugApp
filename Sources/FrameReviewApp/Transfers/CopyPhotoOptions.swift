import Darwin
import Foundation
import FrameReviewCore

enum CopyPhotoDestination: String, Codable, CaseIterable {
    case sourceFolder = "Original folder"
    case sourceSubfolder = "Subfolder of original folder"
    case chosenFolder = "Choose a folder"
    case chooseEachTime = "Choose a folder each time"

    var usesFolderPicker: Bool {
        self == .chosenFolder || self == .chooseEachTime
    }
}

enum CopyPhotoComponents: String, Codable, CaseIterable {
    case both = "Both files"
    case rawOnly = "RAW only"
    case jpegOnly = "JPEG only"
}

enum CopyPhotoCompletion: String, Codable, CaseIterable {
    case none = "Stay in the current folder"
    case open = "Open in the Contact Sheet"
    case reveal = "Reveal in Finder"
}

enum CopyPhotoCollision: String, Codable, CaseIterable {
    case review = "Ask me to resolve conflicts"
    case skip = "Skip conflicting captures"
    case unique = "Choose unique names"
}

struct CopyPhotoOptions: Codable, Equatable {
    static let supportedMetadataNamingVariables: Set<String> = ["slug", "date", "original", "sequence", "todaysort"]

    var destination: CopyPhotoDestination = .chosenFolder
    var chosenFolderPath: String?
    var subfolderPattern = ""
    var filenamePattern = ""
    var slug = ""
    var sequenceStart = 1
    var sequenceDigits = 4
    var components: CopyPhotoComponents = .both
    var includeAudio = true
    var embedSavedXMP: Bool?
    var applyTemplate = false
    var captionTemplateID: UUID?
    var completion: CopyPhotoCompletion = .none
    var collision: CopyPhotoCollision = .review

    /// Only the settings exposed by Copy Photos may be restored from older presets.
    var copyOnly: Self {
        let current = !destination.usesFolderPicker
        let folder = destination == .sourceFolder ? "" : subfolderPattern
        return Self(
            destination: current ? .sourceSubfolder : destination,
            chosenFolderPath: destination == .chosenFolder ? chosenFolderPath : nil,
            subfolderPattern: folder.isEmpty ? "Edit" : folder,
            slug: slug, components: components, embedSavedXMP: false,
            completion: completion == .open ? .open : .none
        )
    }

    func includes(_ capture: PhotoCapture) -> Bool {
        switch components {
        case .both: true
        case .rawOnly: capture.primary.kind == .raw
        case .jpegOnly: PhotoFile.Kind.isJPEGExtension(capture.raster?.url.pathExtension ?? "")
        }
    }

    func deliversJPEG(_ capture: PhotoCapture) -> Bool {
        guard let raster = capture.raster, MetadataEmbeddingFormat(image: raster) == .jpeg else { return false }
        return !capture.isPair || components == .jpegOnly
    }

    var trimmedSlug: String { slug.trimmingCharacters(in: .whitespacesAndNewlines) }

    func destinationSubfolder(on date: Date, timeZone: TimeZone = .current) throws -> String? {
        guard destination != .sourceFolder else { return nil }
        let pattern = subfolderPattern.trimmingCharacters(in: .whitespacesAndNewlines)
        if pattern.isEmpty {
            if destination == .sourceSubfolder { throw CopyPhotoPatternError.missingSubfolder }
            return nil
        }
        return try render(pattern, on: date, original: nil, offset: nil, timeZone: timeZone)
    }

    /// Batch Rename resolves the same variables as the destination folder, before adding a number.
    func expandedPrefix(_ prefix: String, on date: Date, in timeZone: TimeZone) throws -> String {
        guard !prefix.isEmpty else { return "" }
        return try render(prefix, on: date, original: nil, offset: nil, timeZone: timeZone)
    }

    func outputStem(
        original: String, on date: Date, offset: Int, timeZone: TimeZone = .current,
        additionalVariable: (String) throws -> String? = { _ in nil }
    ) throws -> String? {
        let pattern = filenamePattern.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pattern.isEmpty else { return nil }
        return try render(pattern, on: date, original: original, offset: offset, timeZone: timeZone,
                          additionalVariable: additionalVariable)
    }

    func sequenceValue(at offset: Int) throws -> String {
        let recipe = RenameRecipe(prefix: "", start: sequenceStart, padding: sequenceDigits)
        guard let number = try? recipe.filename(groupOffset: offset, extension: "") else { throw CopyPhotoPatternError.invalidSequence }
        return number
    }

    private func render(
        _ pattern: String, on date: Date, original: String?, offset: Int?, timeZone: TimeZone = .current,
        additionalVariable: (String) throws -> String? = { _ in nil }
    ) throws -> String {
        var remainder = pattern[...]
        var result = ""
        while let opening = remainder.firstIndex(where: { $0 == "{" || $0 == "}" }) {
            guard remainder[opening] == "{",
                  let closing = remainder[opening...].firstIndex(of: "}") else {
                throw CopyPhotoPatternError.unbalancedBraces
            }
            result += remainder[..<opening]
            let name = String(remainder[remainder.index(after: opening)..<closing])
            guard let value = try namingValue(name, on: date, original: original, offset: offset, timeZone: timeZone)
                ?? additionalVariable(name) else {
                throw CopyPhotoPatternError.unknownVariable(name)
            }
            result += value
            remainder = remainder[remainder.index(after: closing)...]
        }
        result += remainder
        guard !result.isEmpty, result != ".", result != "..", !result.contains("/"), !result.contains(":"),
              result.rangeOfCharacter(from: .controlCharacters) == nil, result.utf8.count <= Int(NAME_MAX) else {
            throw CopyPhotoPatternError.invalidName
        }
        return result
    }

    private func namingValue(
        _ name: String, on date: Date, original: String?, offset: Int?, timeZone: TimeZone
    ) throws -> String? {
        switch name {
        case "slug":
            guard !trimmedSlug.isEmpty else { throw CopyPhotoPatternError.missingSlug }
            return trimmedSlug
        case "date":
            let day = Self.dateValue(date, in: timeZone)
            return original == nil ? day.replacingOccurrences(of: "-", with: "") : day
        case "original":
            guard let original else { throw CopyPhotoPatternError.filenameVariableInSubfolder(name) }
            return original
        case "sequence":
            guard let offset else { throw CopyPhotoPatternError.filenameVariableInSubfolder(name) }
            return try sequenceValue(at: offset)
        default:
            return nil
        }
    }

    private static func dateValue(_ date: Date, in timeZone: TimeZone) -> String {
        Date.ISO8601FormatStyle(timeZone: timeZone).year().month().day().dateSeparator(.dash).format(date)
    }
}

struct CopyPhotoPreset: Codable, Equatable, Identifiable {
    var id = UUID()
    var name: String
    var options: CopyPhotoOptions
}

enum CopyPhotoPatternError: LocalizedError {
    case missingSubfolder
    case unbalancedBraces
    case unknownVariable(String)
    case filenameVariableInSubfolder(String)
    case missingSlug
    case invalidSequence
    case invalidName

    var errorDescription: String? {
        switch self {
        case .missingSubfolder:
            "Enter a name for the destination subfolder."
        case .unbalancedBraces:
            "Put matching braces around each name variable."
        case .unknownVariable(let name):
            "“{\(name)}” is an unknown name variable."
        case .filenameVariableInSubfolder(let name):
            "“{\(name)}” can only be used in filenames."
        case .missingSlug:
            "Enter a slug to use “{slug}”."
        case .invalidSequence:
            "Use a nonnegative sequence start and between 1 and 12 digits."
        case .invalidName:
            "The pattern must make a valid single filename or folder name."
        }
    }
}
