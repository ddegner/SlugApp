import AppKit
import Darwin
import Foundation
import FrameReviewCore
import Observation
import OSLog

enum FlatKeywordInput {
    static func split(_ text: String, preservingVariables: Bool = false) -> [String] {
        var inVariable = false
        return text.split { character in
            if preservingVariables {
                if character == "{" { inVariable = true }
                if character == "}" { inVariable = false }
            }
            return character == "," && !inVariable
        }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    static func editorText(_ keywords: [String]) -> String {
        keywords.map { keyword in
            let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
            guard keyword.isEmpty || keyword != trimmed || keyword.contains(where: { $0 == "," || $0 == "\"" || $0.isNewline })
            else { return keyword }
            return "\"" + keyword.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }.joined(separator: ", ")
    }

    /// Quoted terms preserve literal commas. A partly entered quote does not change the draft.
    static func parseEditorText(_ text: String) -> [String]? {
        guard text.contains("\"") else { return split(text) }
        var keywords: [String] = []
        var remaining = text[...]
        while !remaining.isEmpty {
            remaining = remaining.drop(while: \.isWhitespace)
            if remaining.first == "\"" {
                remaining = remaining.dropFirst()
                guard let keyword = takeQuotedKeyword(from: &remaining) else { return nil }
                remaining = remaining.drop(while: \.isWhitespace)
                guard remaining.isEmpty || remaining.first == "," else { return nil }
                keywords.append(keyword)
            } else {
                let end = remaining.firstIndex(of: ",") ?? remaining.endIndex
                let keyword = remaining[..<end].trimmingCharacters(in: .whitespacesAndNewlines)
                if !keyword.isEmpty { keywords.append(keyword) }
                remaining = remaining[end...]
            }
            remaining = remaining.dropFirst()
        }
        return keywords
    }

    private static func takeQuotedKeyword(from remaining: inout Substring) -> String? {
        var keyword = ""
        while let quote = remaining.firstIndex(of: "\"") {
            keyword.append(contentsOf: remaining[..<quote])
            remaining = remaining[remaining.index(after: quote)...]
            guard remaining.first == "\"" else { return keyword }
            keyword.append("\"")
            remaining = remaining.dropFirst()
        }
        return nil
    }
}
