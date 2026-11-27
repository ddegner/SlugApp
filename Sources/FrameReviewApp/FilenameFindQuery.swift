import Foundation
import FrameReviewCore

private enum FilenameFindReference: Hashable {
    case name(String)
    case number(String)

    static func numberToken(_ token: Substring) -> Self? {
        let digits = token.first == "#" ? token.dropFirst() : token
        guard !digits.isEmpty, digits.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        let unpadded = digits.drop(while: { $0 == "0" })
        return .number(unpadded.isEmpty ? "0" : String(unpadded))
    }
}

struct FilenameFindNames {
    private static let locale = Locale(identifier: "en_US_POSIX")
    private static let date = try! NSRegularExpression(
        pattern: #"(?<![0-9])([0-9]{1,4})([-./_])([0-9]{1,2})\2([0-9]{1,4})(?![0-9])"#
    )
    private static let cameraPrefix = try! NSRegularExpression(
        pattern: #"(?<![a-z0-9])(?:[a-z]{1,2}|gfx)[1-9][0-9]{0,2}[a-z]*(?=[-_ .])"#
    )

    private let filenames: [String]
    private let stems: [String]
    private var indexedNumbers: [FilenameFindReference]?

    var exactNames: [String] { filenames + stems }

    init(primary: String, companion: String?) {
        filenames = [primary, companion].compactMap { $0.map(Self.fold) }
        stems = filenames.map { name in
            guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return name }
            return String(name[..<dot])
        }
    }

    fileprivate func contains(_ query: String) -> Bool {
        filenames.contains { $0.range(of: query, options: .literal) != nil }
    }

    mutating func indexFrameNumbers() {
        if indexedNumbers == nil { indexedNumbers = Set(stems).flatMap(Self.frameNumbers) }
    }

    fileprivate func referenceIndices(in references: [FilenameFindReference: Int], hasNumbers: Bool) -> [Int] {
        var indices = exactNames.compactMap { references[.name($0)] }
        if hasNumbers {
            let frameNumbers = indexedNumbers ?? Set(stems).flatMap(Self.frameNumbers)
            indices.append(contentsOf: frameNumbers.compactMap { references[$0] })
        }
        guard indices.count > 1 else { return indices }
        return indices.sorted().reduce(into: []) { unique, index in
            if index != unique.last { unique.append(index) }
        }
    }

    private static func frameNumbers(in stem: String) -> [FilenameFindReference] {
        let digitRuns = stem.utf8.split { !(48...57).contains($0) }
        guard digitRuns.count > 1 else { return digitRuns.map(normalizedRun) }
        var content = stem
        let range = NSRange(stem.startIndex..., in: stem)
        if stem.contains(where: { "-./_".contains($0) }) {
            let calendarDates: [Range<String.Index>] = date.matches(in: stem, range: range).compactMap { match in
                guard let first = Range(match.range(at: 1), in: stem),
                      let middle = Range(match.range(at: 3), in: stem),
                      let last = Range(match.range(at: 4), in: stem),
                      let a = Int(stem[first]), let b = Int(stem[middle]), let c = Int(stem[last]) else { return nil }
                let valid = validDate(year: a, month: b, day: c)
                    || validDate(year: c, month: a, day: b) || validDate(year: c, month: b, day: a)
                return valid ? Range(match.range, in: stem) : nil
            }
            for removed in calendarDates.reversed() { content.replaceSubrange(removed, with: " ") }
        }
        for match in cameraPrefix.matches(in: content, range: NSRange(content.startIndex..., in: content)).reversed() {
            if let prefix = Range(match.range, in: content),
               content[prefix.upperBound...].utf8.contains(where: { (48...57).contains($0) }) {
                content.replaceSubrange(prefix, with: " ")
            }
        }
        return content.utf8.split { !(48...57).contains($0) }.map(normalizedRun)
    }

    private static func normalizedRun(_ digits: String.UTF8View.SubSequence) -> FilenameFindReference {
        let unpadded = digits.drop(while: { $0 == 48 })
        return .number(unpadded.isEmpty ? "0" : String(decoding: unpadded, as: UTF8.self))
    }

    private static func validDate(year: Int, month: Int, day: Int) -> Bool {
        guard (1900...2199).contains(year), (1...12).contains(month), day > 0 else { return false }
        let leapYear = year.isMultiple(of: 4) && (!year.isMultiple(of: 100) || year.isMultiple(of: 400))
        let days = [31, leapYear ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
        return day <= days[month - 1]
    }

    fileprivate static func fold(_ name: String) -> String {
        if name.utf8.allSatisfy({ $0 < 128 }) { return name.lowercased() }
        return name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: locale)
    }
}

struct FilenameFindQuery {
    private static let entrySeparators = CharacterSet(charactersIn: ",;").union(.newlines)
    private static let whitespace = CharacterSet.whitespacesAndNewlines
    private static let marker = try! NSRegularExpression(pattern: #"^(?:[0-9]{1,3}[.)]|[-*•])\s+"#)
    private static let writtenDate = try! NSRegularExpression(
        pattern: #"\b(?:jan(?:uary)?|feb(?:ruary)?|mar(?:ch)?|apr(?:il)?|may|jun(?:e)?|jul(?:y)?|aug(?:ust)?|sep(?:t(?:ember)?)?|oct(?:ober)?|nov(?:ember)?|dec(?:ember)?)\.?\s+[0-9]{1,2},\s*[0-9]{4}\b"#
    )
    private static let introductions = [
        "here are our picks:", "client picks:", "client selects:", "filenames:", "files:", "picks:", "selects:",
        "please use ", "please send ", "we’d like ", "we'd like ", "we would like ", "we want ",
    ]
    private static let numberIntroductions = [
        "photo numbers ", "image numbers ", "frame numbers ", "photo number ", "image number ", "frame number ",
    ]
    private static let pluralIntroductions = ["photos ", "images ", "frames "]
    private static let singularIntroductions = ["photo ", "image ", "frame "]
    private static let greetings = ["hi ", "hello ", "hey ", "dear "]
    private static let closings: Set<String> = [
        "thanks", "thanks so much", "thanks again", "thank you", "thank you so much", "thank you again",
        "many thanks", "please", "cheers", "best", "best regards", "regards",
    ]

    private let literal: String
    private let references: [FilenameFindReference: Int]
    private let hasNumbers: Bool
    private let filenameSuffix: String?

    var isEmpty: Bool { literal.isEmpty }
    var referenceCount: Int { references.count }
    var usesFrameNumbers: Bool { hasNumbers }

    init(_ text: String, containsExactName: (String) -> Bool = { _ in false }) {
        literal = FilenameFindNames.fold(text.trimmingCharacters(in: Self.whitespace))
        let wholeName = Self.cleanEntry(literal)
        let parsed = Self.parseReferences(literal, wholeName: wholeName, containsExactName: containsExactName)
        if parsed == [.name(wholeName)], Self.hasImageExtension(wholeName), !containsExactName(wholeName) {
            filenameSuffix = wholeName
        } else {
            filenameSuffix = nil
        }
        var indices: [FilenameFindReference: Int] = [:]
        var numbers = false
        for reference in parsed where indices[reference] == nil {
            indices[reference] = indices.count
            if case .number = reference { numbers = true }
        }
        references = indices
        hasNumbers = numbers
    }

    func retainsDeselections(from previous: Self) -> Bool {
        guard !isEmpty, !previous.isEmpty else { return false }
        if literal.hasPrefix(previous.literal) || previous.literal.hasPrefix(literal) { return true }
        return !previous.references.isEmpty && previous.references.keys.allSatisfy { references[$0] != nil }
    }

    func matches(_ filenames: FilenameFindNames) -> Bool {
        if isEmpty { return true }
        if references.isEmpty { return filenames.contains(literal) }
        return !matchingReferenceIndices(filenames).isEmpty
    }

    func matchingReferenceIndices(_ filenames: FilenameFindNames) -> [Int] {
        guard !references.isEmpty else { return [] }
        if let filenameSuffix { return filenames.contains(filenameSuffix) ? [0] : [] }
        return filenames.referenceIndices(in: references, hasNumbers: hasNumbers)
    }

    private static func parseReferences(
        _ text: String,
        wholeName: String,
        containsExactName: (String) -> Bool
    ) -> [FilenameFindReference] {
        if hasImageExtension(wholeName), containsExactName(wholeName) { return [.name(wholeName)] }
        let dates = writtenDate.matches(in: text, range: NSRange(text.startIndex..., in: text))
        var listText = text
        for date in dates.reversed() {
            if let range = Range(date.range, in: text) { listText.replaceSubrange(range, with: " ") }
        }
        let entries = listText.components(separatedBy: entrySeparators).filter {
            !$0.trimmingCharacters(in: whitespace).isEmpty
        }
        var result: [FilenameFindReference] = []
        var confident = 0
        var explicitList = false
        var hasFilenameReference = false
        var hasNumberList = false
        var hasUnresolvedNumberedText = false
        let hasLineBreaks = text.contains(where: \.isNewline)
        let continuesWithNumbers = entries.dropFirst().contains { numericList(cleanEntry($0)) != nil }
        for (index, original) in entries.enumerated() {
            var entry = cleanEntry(original)
            if !dates.isEmpty, entry.first == ":" {
                entry = cleanEntry(String(entry.dropFirst()))
            }
            if let match = marker.firstMatch(in: entry, range: NSRange(entry.startIndex..., in: entry)),
               let range = Range(match.range, in: entry) {
                entry.removeSubrange(range)
                explicitList = true
            }
            if entries.count > 1 {
                entry = removingPrefix(["and ", "& "], from: entry) ?? entry
            }
            let introduced = removingPrefix(introductions, from: entry)
            if let introduced { entry = introduced }
            let permitsStem = entries.count > 1 || introduced != nil || explicitList
            let knownName = permitsStem && containsExactName(entry)
            if !knownName, entries.count > 1 {
                if index == 0, greetings.contains(where: entry.hasPrefix), !hasImageExtension(entry) { continue }
                if index == entries.count - 1, closings.contains(entry) { continue }
            }
            let explicitNumbers = removingPrefix(numberIntroductions, from: entry)
                ?? (introduced == nil ? nil : removingPrefix(singularIntroductions, from: entry))
            if let explicitNumbers, let numbers = numericList(explicitNumbers) {
                result += numbers
                confident += numbers.count
                explicitList = true
            } else if let plural = removingPrefix(pluralIntroductions, from: entry), let numbers = numericList(plural),
                      introduced != nil || explicitList || numbers.count > 1 || continuesWithNumbers {
                result += numbers
                confident += numbers.count
                explicitList = true
            } else if let numbers = numericList(entry) {
                result += numbers
                confident += numbers.count
                hasNumberList = hasNumberList || numbers.count > 1 || entry.hasPrefix("0") || entry.hasPrefix("#")
                explicitList = explicitList || introduced != nil
            } else if knownName {
                result.append(.name(entry))
                confident += 1
                explicitList = explicitList || introduced != nil
                hasFilenameReference = hasFilenameReference || hasImageExtension(entry)
            } else if let named = namedReferences(entry, permitsStem: permitsStem) {
                result += named
                confident += named.count
                explicitList = explicitList || introduced != nil
                hasFilenameReference = true
            } else if introduced == nil, !entry.isEmpty, dates.isEmpty {
                result.append(.name(entry))
                hasUnresolvedNumberedText = hasUnresolvedNumberedText || entry.utf8.contains { (48...57).contains($0) }
            }
        }

        if !dates.isEmpty, !explicitList { return [] }
        if entries.count == 1 {
            return confident > 0 || explicitList ? result : []
        }
        if explicitList || confident == result.count || hasFilenameReference || (hasNumberList && !hasUnresolvedNumberedText)
            || (hasLineBreaks && confident > 0) { return result }
        return []
    }

    private static func numericList(_ entry: String) -> [FilenameFindReference]? {
        let words = entry.split(whereSeparator: \.isWhitespace).filter { $0 != "and" && $0 != "&" }
        let numbers = words.compactMap(FilenameFindReference.numberToken)
        return !words.isEmpty && numbers.count == words.count ? numbers : nil
    }

    private static func namedReferences(_ entry: String, permitsStem: Bool) -> [FilenameFindReference]? {
        let words = entry.split(whereSeparator: \.isWhitespace).map(String.init)
        let tokens = words.filter { $0 != "and" && $0 != "&" }
        let names = tokens.filter { hasImageExtension($0) || looksLikeStem($0) }
        let numbers = tokens.compactMap { FilenameFindReference.numberToken($0[...]) }
        if !names.isEmpty, names.count + numbers.count == tokens.count, tokens.count > 1 {
            return tokens.map { FilenameFindReference.numberToken($0[...]) ?? .name($0) }
        }

        var namesWithSpaces: [FilenameFindReference] = []
        var wordsBeforeExtension: [String] = []
        for word in words {
            if wordsBeforeExtension.isEmpty, word == "and" || word == "&" { continue }
            wordsBeforeExtension.append(word)
            if hasImageExtension(word) {
                namesWithSpaces.append(.name(wordsBeforeExtension.joined(separator: " ")))
                wordsBeforeExtension.removeAll(keepingCapacity: true)
            }
        }
        if namesWithSpaces.count == 1, wordsBeforeExtension.isEmpty {
            return [.name(entry)]
        }
        if !namesWithSpaces.isEmpty {
            let tail = wordsBeforeExtension.compactMap { word -> FilenameFindReference? in
                if looksLikeStem(word) { return .name(word) }
                return FilenameFindReference.numberToken(word[...])
            }
            if tail.count == wordsBeforeExtension.count { return namesWithSpaces + tail }
        }
        return permitsStem && looksLikeStem(entry) ? [.name(entry)] : nil
    }

    private static func hasImageExtension(_ name: String) -> Bool {
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return false }
        return PhotoFile.Kind.from(extension: String(name[name.index(after: dot)...]))?.isImage == true
    }

    private static func looksLikeStem(_ name: String) -> Bool {
        guard name.utf8.contains(where: { (97...122).contains($0) }) else { return false }
        if let end = name.last, end == ")" || end == "]" {
            let beforeClosing = name.dropLast()
            let opening: Character = end == ")" ? "(" : "["
            guard let index = beforeClosing.lastIndex(of: opening) else { return false }
            let digits = beforeClosing[beforeClosing.index(after: index)...]
            return !digits.isEmpty && digits.utf8.allSatisfy { (48...57).contains($0) }
        }
        let digits = name.utf8.reversed().prefix { (48...57).contains($0) }
        guard digits.count >= 3, let separator = name.dropLast(digits.count).last else { return false }
        return !separator.isWhitespace || digits.last == 48
    }

    private static func removingPrefix(_ options: [String], from entry: String) -> String? {
        options.first(where: entry.hasPrefix).map { cleanEntry(String(entry.dropFirst($0.count))) }
    }

    private static func cleanEntry(_ text: String) -> String {
        var entry = text.trimmingCharacters(in: whitespace)
            .trimmingCharacters(in: CharacterSet(charactersIn: ".!?"))
        let pairs: [Character: Character] = ["(": ")", "[": "]", "<": ">", "\"": "\"", "“": "”", "‘": "’", "'": "'"]
        if let first = entry.first, entry.count > 1, pairs[first] == entry.last {
            entry = String(entry.dropFirst().dropLast()).trimmingCharacters(in: whitespace)
        }
        return entry
    }
}
