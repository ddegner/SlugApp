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
    var destination: CopyPhotoDestination = .chosenFolder
    var chosenFolderPath: String?
    var subfolderPattern = ""
    var filenamePattern = ""
    var jobName = ""
    var sequenceStart = 1
    var sequenceDigits = 4
    var components: CopyPhotoComponents = .both
    var includeAudio = true
    var embedSavedXMP: Bool?
    var applyTemplate = false
    var captionTemplateID: UUID?
    var completion: CopyPhotoCompletion = .none
    var collision: CopyPhotoCollision = .review

    func deliversJPEG(_ capture: PhotoCapture) -> Bool {
        guard let raster = capture.raster, MetadataEmbeddingFormat(image: raster) == .jpeg else { return false }
        return !capture.isPair || components == .jpegOnly
    }

    func destinationSubfolder(on date: Date) throws -> String? {
        guard destination != .sourceFolder else { return nil }
        let pattern = subfolderPattern.trimmingCharacters(in: .whitespacesAndNewlines)
        if pattern.isEmpty {
            if destination == .sourceSubfolder { throw CopyPhotoPatternError.missingSubfolder }
            return nil
        }
        return try render(pattern, on: date, original: nil, offset: nil)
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
            switch name {
            case "job":
                let name = jobName.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty else { throw CopyPhotoPatternError.missingJobName }
                result += name
            case "date":
                result += Date.ISO8601FormatStyle(timeZone: timeZone)
                    .year().month().day().dateSeparator(.dash).format(date)
            case "original":
                guard let original else { throw CopyPhotoPatternError.filenameVariableInSubfolder(name) }
                result += original
            case "sequence":
                guard let offset else { throw CopyPhotoPatternError.filenameVariableInSubfolder(name) }
                let recipe = RenameRecipe(prefix: "", start: sequenceStart, padding: sequenceDigits)
                guard let number = try? recipe.filename(groupOffset: offset, extension: "") else {
                    throw CopyPhotoPatternError.invalidSequence
                }
                result += number
            default:
                guard let value = try additionalVariable(name) else { throw CopyPhotoPatternError.unknownVariable(name) }
                result += value
            }
            remainder = remainder[remainder.index(after: closing)...]
        }
        result += remainder
        guard !result.isEmpty, result != ".", result != "..", !result.contains("/"), !result.contains(":"),
              result.rangeOfCharacter(from: .controlCharacters) == nil, result.utf8.count <= Int(NAME_MAX) else {
            throw CopyPhotoPatternError.invalidName
        }
        return result
    }
}

struct CopyPhotoPreset: Codable, Equatable, Identifiable {
    var id = UUID()
    var name: String
    var options: CopyPhotoOptions
}

private enum CopyPhotoPatternError: LocalizedError {
    case missingSubfolder
    case unbalancedBraces
    case unknownVariable(String)
    case filenameVariableInSubfolder(String)
    case missingJobName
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
        case .missingJobName:
            "Enter a job name to use “{job}”."
        case .invalidSequence:
            "Use a nonnegative sequence start and between 1 and 12 digits."
        case .invalidName:
            "The pattern must make a valid single filename or folder name."
        }
    }
}
