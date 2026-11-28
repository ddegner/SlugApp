import Foundation

enum PhotoMechanicTemplateVariables {
    enum EditorialDatePart: Hashable, Sendable {
        case date, day, dayPadded, month, monthPadded, monthName, monthNameShort, yearShort, year
    }

    enum Variable: Hashable, Sendable {
        case city, country, credit, event, state, sublocation, captureDay, captureMonth, captureYear
        case captureShortDate, filenameBase
        case editorialDate(EditorialDatePart)

        init?(spelling: Substring) {
            switch spelling {
            case "city": self = .city
            case "country", "cnty": self = .country
            case "credit": self = .credit
            case "event", "evnt": self = .event
            case "state", "stat", "province", "prov": self = .state
            case "location", "loc": self = .sublocation
            case "day0": self = .captureDay
            case "month0", "mn0": self = .captureMonth
            case "year4", "yr4": self = .captureYear
            case "date", "shot": self = .captureShortDate
            case "filenamebase", "fbas": self = .filenameBase
            case "iptcdate", "idat": self = .editorialDate(.date)
            case "iptcday", "iday": self = .editorialDate(.day)
            case "iptcday0", "idy0": self = .editorialDate(.dayPadded)
            case "iptcmonth", "imn": self = .editorialDate(.month)
            case "iptcmonth0", "imn0": self = .editorialDate(.monthPadded)
            case "iptcmonthname", "imnn": self = .editorialDate(.monthName)
            case "iptcmonthname3": self = .editorialDate(.monthNameShort)
            case "iptcyear2", "iyr2": self = .editorialDate(.yearShort)
            case "iptcyear4", "iyr4": self = .editorialDate(.year)
            default: return nil
            }
        }
    }

    private struct Expression {
        let range: Range<String.Index>
        let variable: Variable
        let modifier: PhotoMechanicVariableSubstring
    }

    static func references(in text: String, field: String) throws -> Set<Variable> {
        Set(try expressions(in: text, field: field).map { $0.variable })
    }

    static func expand(_ text: String, values: [Variable: String], field: String) throws -> String {
        let expressions = try expressions(in: text, field: field)
        guard !expressions.isEmpty else { return text }
        var result = ""
        var cursor = text.startIndex
        for expression in expressions {
            result.append(contentsOf: text[cursor..<expression.range.lowerBound])
            let value = values[expression.variable] ?? ""
            result += expression.modifier.applying(to: value)
            cursor = expression.range.upperBound
        }
        result.append(contentsOf: text[cursor...])
        return result
    }

    static func containsSyntax(in text: String) -> Bool {
        text.contains(/\{[^{}\r\n]+\}/) || hasCodeReplacement(in: text)
    }

    static func unsupported(_ field: String) -> PhotoMechanicTemplateError {
        .unsupported(["\(field) variables or code replacements"])
    }

    private static func expressions(in text: String, field: String) throws -> [Expression] {
        if hasCodeReplacement(in: text) { throw unsupported(field) }
        var result: [Expression] = []
        var hasUnbalancedBraces = false
        for match in text.matches(of: /\{([^{}\r\n]*)\}|[{}]/) {
            guard let spelling = match.1 else {
                hasUnbalancedBraces = true
                continue
            }
            if spelling.isEmpty { continue }
            let separator = spelling.firstIndex(of: ":") ?? spelling.endIndex
            guard let variable = Variable(spelling: spelling[..<separator]),
                  let modifier = PhotoMechanicVariableSubstring(suffix: spelling[separator...]) else { throw unsupported(field) }
            result.append(Expression(range: match.range, variable: variable, modifier: modifier))
        }
        if hasUnbalancedBraces && !result.isEmpty { throw unsupported(field) }
        return result
    }

    private static func hasCodeReplacement(in text: String) -> Bool {
        text.contains(/\\[^\r\n\\]+\\/)
    }
}

/// Numeric substring and case suffixes shared by templates and custom sort expressions.
public struct PhotoMechanicVariableSubstring: Sendable {
    private enum Conversion: String, Sendable {
        case uppercase = "UC"
        case lowercase = "lc"
        case properCase = "PC"

        func apply(to value: String) -> String {
            switch self {
            case .uppercase: value.uppercased()
            case .lowercase: value.lowercased()
            case .properCase: value.capitalized
            }
        }
    }

    private var index = 0
    private var count: Int?
    private var conversion: Conversion?

    public var isIdentity: Bool { index == 0 && count == nil && conversion == nil }

    public init?(suffix: Substring) {
        if suffix.isEmpty { return }
        guard suffix.first == ":" else { return nil }
        let parts = suffix.dropFirst().split(separator: ":", omittingEmptySubsequences: false)
        guard let first = parts.first, parts.count <= 2 else { return nil }
        // Photo Mechanic ignores case conversions supplied without a start index.
        if parts.count == 1, Conversion(rawValue: String(first)) != nil { return }
        let range = first.split(separator: ",", omittingEmptySubsequences: false)
        guard let start = range.first, range.count <= 2, let index = Int(start) else { return nil }
        self.index = index
        if range.count == 2 {
            guard let count = Int(range[1]) else { return nil }
            self.count = count
        }
        if parts.count == 2 {
            guard let conversion = Conversion(rawValue: String(parts[1])) else { return nil }
            self.conversion = conversion
        }
    }

    public func applying(to value: String) -> String {
        guard !isIdentity else { return value }
        let length = value.count
        let start = index >= 0 ? min(index, length) : max(0, length + index)
        let available = length - start
        let take = if let count {
            count >= 0 ? min(available, count) : max(0, available + count)
        } else {
            available
        }
        let substring = String(value.dropFirst(start).prefix(take))
        return conversion?.apply(to: substring) ?? substring
    }
}
