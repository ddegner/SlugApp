import Foundation

enum PhotoMechanicTemplateVariables {
    enum EditorialDatePart: Hashable, Sendable {
        case date, day, dayPadded, month, monthPadded, monthName, monthNameShort, yearShort, year
    }

    enum Variable: Hashable, Sendable {
        case city, country, event, state, sublocation, captureDay, captureMonth, captureYear
        case captureShortDate, filenameBase
        case editorialDate(EditorialDatePart)

        init?(spelling: Substring) {
            switch spelling {
            case "city": self = .city
            case "country", "cnty": self = .country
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

    fileprivate enum Modifier {
        case unchanged, uppercase, lowercase, properCase

        init?(suffix: Substring) {
            switch suffix {
            // Photo Mechanic resolves the variable without converting it when this index is omitted.
            case "", ":UC": self = .unchanged
            case ":0:UC": self = .uppercase
            case ":0:lc": self = .lowercase
            case ":0:PC": self = .properCase
            default: return nil
            }
        }

        func apply(to value: String) -> String {
            switch self {
            case .unchanged: value
            case .uppercase: value.uppercased()
            case .lowercase: value.lowercased()
            case .properCase: value.capitalized
            }
        }
    }

    private struct Expression {
        let range: Range<String.Index>
        let variable: Variable
        let modifier: Modifier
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
            result += expression.modifier.apply(to: value)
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
                  let modifier = Modifier(suffix: spelling[separator...]) else { throw unsupported(field) }
            result.append(Expression(range: match.range, variable: variable, modifier: modifier))
        }
        if hasUnbalancedBraces && !result.isEmpty { throw unsupported(field) }
        return result
    }

    private static func hasCodeReplacement(in text: String) -> Bool {
        text.contains(/\\[^\r\n\\]+\\/)
    }
}
