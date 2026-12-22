import Darwin
import Foundation

/// Shared token parser for previews, ingest, export and planned paths.
public struct TransferNaming: Sendable {
    public enum Target {
        case folderOrPrefix
        case ingestFolder
        case filename(original: String, offset: Int)
    }

    public let slug: String
    public var sequenceStart = 1
    public var sequenceDigits = 4

    public init(slug: String, sequenceStart: Int = 1, sequenceDigits: Int = 4) {
        self.slug = slug
        self.sequenceStart = sequenceStart
        self.sequenceDigits = sequenceDigits
    }

    public func sequenceValue(at offset: Int) throws -> String {
        do {
            return try FilenameSequence(start: sequenceStart, digits: sequenceDigits).number(at: offset)
        } catch {
            throw TransferNamingError.invalidSequence
        }
    }

    public func render(
        _ pattern: String, for target: Target, on date: Date, timeZone: TimeZone,
        additionalVariable: (String) throws -> String? = { _ in nil }
    ) throws -> String {
        let result = try Self.expand(pattern) { name in
            try namingValue(name, on: date, target: target, timeZone: timeZone) ?? additionalVariable(name)
        }
        try Self.validateComponent(result)
        return result
    }

    public static func expand(_ pattern: String, value: (String) throws -> String?) throws -> String {
        var result = ""
        try parse(pattern, literal: { result += $0 }) { name in
            guard let replacement = try value(name) else { throw TransferNamingError.unknownVariable(name) }
            result += replacement
        }
        return result
    }

    public static func parse(_ pattern: String, literal: (Substring) -> Void, variable: (String) throws -> Void) throws {
        var remainder = pattern[...]
        while let opening = remainder.firstIndex(where: { $0 == "{" || $0 == "}" }) {
            guard remainder[opening] == "{",
                  let closing = remainder[opening...].firstIndex(of: "}") else {
                throw TransferNamingError.unbalancedBraces
            }
            literal(remainder[..<opening])
            let name = String(remainder[remainder.index(after: opening)..<closing])
            try variable(name)
            remainder = remainder[remainder.index(after: closing)...]
        }
        literal(remainder)
    }

    public static func validateComponent(_ result: String) throws {
        guard !result.isEmpty, result != ".", result != "..", !result.utf8.contains(47), !result.utf8.contains(58),
              result.rangeOfCharacter(from: .controlCharacters) == nil, result.utf8.count <= Int(NAME_MAX) else {
            throw TransferNamingError.invalidName
        }
    }

    public func namingValue(
        _ name: String, on date: Date, target: Target, timeZone: TimeZone
    ) throws -> String? {
        switch name {
        case "slug":
            let trimmedSlug = slug.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedSlug.isEmpty else { throw TransferNamingError.missingSlug }
            return trimmedSlug
        case "date":
            let day = Self.day(date, in: timeZone)
            // Existing Copy folders and Rename prefixes use a compact date.
            if case .folderOrPrefix = target { return day.replacingOccurrences(of: "-", with: "") }
            return day
        case "original":
            guard case .filename(let original, _) = target else {
                throw TransferNamingError.filenameVariableInSubfolder(name)
            }
            return original
        case "sequence":
            switch target {
            case .folderOrPrefix: throw TransferNamingError.filenameVariableInSubfolder(name)
            case .ingestFolder: return try sequenceValue(at: 0)
            case .filename(_, let offset): return try sequenceValue(at: offset)
            }
        default:
            return nil
        }
    }

    public static func day(_ date: Date, in timeZone: TimeZone) -> String {
        Date.ISO8601FormatStyle(timeZone: timeZone).year().month().day().dateSeparator(.dash).format(date)
    }
}

public enum TransferNamingError: LocalizedError {
    case missingSubfolder
    case unbalancedBraces
    case unknownVariable(String)
    case filenameVariableInSubfolder(String)
    case missingSlug
    case invalidSequence
    case invalidName

    public var errorDescription: String? {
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
