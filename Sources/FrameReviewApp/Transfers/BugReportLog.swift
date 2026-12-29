import Foundation
import FrameReviewCore

/// Only the copy made for GitHub passes through here. The Log keeps its original JSON lines.
enum BugReportLog {
    private static let placeholder = "[path]"

    @concurrent static func redactingPaths(in report: String) async throws -> String {
        var output = Data()
        for line in report.utf8.split(separator: 0x0a) {
            try Task.checkCancellation()
            guard let row = try JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] else {
                throw CocoaError(.coderReadCorrupt)
            }
            if !output.isEmpty { output.append(0x0a) }
            output.append(try JSONSerialization.data(withJSONObject: redact(row), options: [.sortedKeys, .withoutEscapingSlashes]))
        }
        if report.hasSuffix("\n") { output.append(0x0a) }
        return String(decoding: output, as: UTF8.self)
    }

    private static func redact(_ row: [String: Any]) -> Any {
        // Path fields can also contain a relative name or a single folder. A message
        // may repeat just the filename, even when it refers to a different field.
        var paths = Set<String>()
        let masked = mapStrings(row) { key, value in
            guard key.hasSuffix("Path") || key.hasSuffix("Paths") else { return value }
            paths.insert(value)
            paths.insert(((value.removingPercentEncoding ?? value) as NSString).lastPathComponent)
            return placeholder
        }
        let names = paths.filter { !$0.isEmpty && $0 != "/" }.sorted { $0.utf8.count > $1.utf8.count }
        return mapStrings(masked) { key, value in
            guard value != placeholder else { return value }
            var text = value
            if key == "message" || key == "step" || key == "action" {
                for name in names where text.contains(name) {
                    let literal = NSRegularExpression.escapedPattern(for: name)
                    text = text.replacingOccurrences(of: #"(?<![\p{L}\p{N}_])\#(literal)(?![\p{L}\p{N}_])"#,
                                                     with: placeholder, options: .regularExpression)
                }
                // An exporter may mention a photo by name without recording its path.
                if text.matches(of: /\.([a-zA-Z0-9]+)\b/).contains(where: { MediaFileKind.from(extension: String($0.1)) != nil }) {
                    return placeholder
                }
            }
            // Some messages contain paths with no corresponding path field. With
            // spaces and punctuation in a filename, guessing its end can leak part of it.
            if text.contains("/") || text.contains("\\") || text.contains("%") {
                let check = text.replacing(/\b(?:I\/O|\d+ *\/ *\d+)\b/, with: "")
                if check.contains(/[\/\\]|%(?:2[fF]|5[cC])/) { return placeholder }
            }
            return text
        }
    }

    private static func mapStrings(_ value: Any, key: String = "", _ transform: (String, String) -> String) -> Any {
        if let dictionary = value as? [String: Any] {
            return dictionary.reduce(into: [String: Any]()) { result, element in
                result[element.key] = mapStrings(element.value, key: element.key, transform)
            }
        }
        if let array = value as? [Any] {
            return array.map { mapStrings($0, key: key, transform) }
        }
        if let text = value as? String { return transform(key, text) }
        return value
    }
}
