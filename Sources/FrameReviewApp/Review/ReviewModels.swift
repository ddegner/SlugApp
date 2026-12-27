import AppKit
import Darwin
import Foundation
import FrameReviewCore
import Observation
import OSLog

enum ReviewSort: String, Codable, CaseIterable, Identifiable {
    case filename = "Filename"
    case captured = "Capture time"
    case modified = "Modification time"
    case colorClass = "Color Class"
    case rating = "Rating"
    case arrangement = "Arrangement"
    case custom = "Custom"
    static let builtInChoices = allCases.filter { $0 != .custom }
    var id: String { rawValue }
}

/// A missing entry is unread. A known label with no portable value allows
/// the older local color to show through. An empty string explicitly clears it.
struct KnownLabel: Equatable, Sendable {
    let portable: String?

    func matches(_ enabled: Set<LocalLabel>, local: LocalLabel) -> Bool {
        guard let portable else { return enabled.contains(local) }
        return LocalLabel.matchingPortableLabel(portable).map(enabled.contains) == true
    }
}

enum LocalLabel: String, Codable, CaseIterable, Identifiable, Sendable {
    case none = "None"
    case red = "Red"
    case orange = "Orange"
    case amber = "Amber"
    case green = "Green"
    case blue = "Blue"
    case pink = "Pink"
    case violet = "Violet"
    case trash = "Trash"

    private static let classOrder: [Self] = [.none, .red, .orange, .amber, .green, .blue, .pink, .violet, .trash]
    private static let portableLabels: [String: Self] = {
        var labels: [String: Self] = [:]
        labels[""] = Self.none
        for label in classOrder where label != .none {
            labels[label.title.lowercased()] = label
            labels[label.rawValue.lowercased()] = label
        }
        return labels
    }()

    var id: String { rawValue }
    var photoMechanicClass: Int { Self.classOrder.firstIndex(of: self) ?? 0 }

    init?(photoMechanicClass number: Int) {
        guard Self.classOrder.indices.contains(number) else { return nil }
        self = Self.classOrder[number]
    }

    var title: String {
        switch self {
        case .amber: "Yellow"
        case .violet: "Purple"
        case .trash: "Black"
        default: rawValue
        }
    }

    // Class 8 is called Black in the interface. Keep existing XMP workflows on “Trash”.
    var portableValue: String {
        switch self {
        case .none: ""
        case .trash: rawValue
        default: title
        }
    }
    var reviewLabel: KnownLabel { KnownLabel(portable: portableValue) }

    func matches(_ portable: String) -> Bool {
        if self == .none { return portable.isEmpty }
        return portable.caseInsensitiveCompare(title) == .orderedSame ||
            portable.caseInsensitiveCompare(rawValue) == .orderedSame
    }

    static func matchingPortableLabel(_ text: String) -> Self? {
        if let label = portableLabels[text.lowercased()] { return label }
        guard text.utf8.contains(where: { $0 >= 128 }) else { return nil }
        return classOrder.first { $0.matches(text) }
    }

    static func effectiveClass(portable: String?, local: Self) -> Self {
        guard let portable else { return local }
        return matchingPortableLabel(portable) ?? .none
    }

    static func capturesByClass(
        _ filenameOrder: [PhotoCapture], labels: [String: KnownLabel], marks: [String: LocalMark]
    ) -> [PhotoCapture] {
        var classes = Array(repeating: [PhotoCapture](), count: classOrder.count)
        for capture in filenameOrder {
            let label = effectiveClass(portable: labels[capture.id]?.portable, local: marks[capture.id]?.label ?? .none)
            classes[label.photoMechanicClass].append(capture)
        }
        // Each group retains filename order. The unclassified group follows the numbered classes.
        var result: [PhotoCapture] = []
        result.reserveCapacity(filenameOrder.count)
        for group in classes.dropFirst() { result.append(contentsOf: group) }
        result.append(contentsOf: classes[0])
        return result
    }

    var swatchColor: NSColor? {
        switch self {
        case .none: nil
        case .red: .systemRed
        case .orange: .systemOrange
        case .amber: .systemYellow
        case .green: .systemGreen
        case .blue: .systemBlue
        case .pink: .systemPink
        case .violet: .systemPurple
        case .trash: .black
        }
    }

    static func swatchColor(for label: String) -> NSColor? {
        guard !label.isEmpty else { return nil }
        return allCases.first(where: { $0.matches(label) })?.swatchColor ?? .systemGray
    }

    static func accessibilityDescription(for label: String) -> String {
        guard !label.isEmpty else { return "No color label" }
        if let builtIn = matchingPortableLabel(label), builtIn != .none {
            return "\(builtIn.title) label"
        }
        return "Custom label “\(label)”"
    }
}

struct LocalMark: Codable, Equatable, Sendable {
    var picked = false
    var label: LocalLabel = .none
    var usesStemID: Bool?
}

enum ReviewScope: String, Codable, CaseIterable, Identifiable {
    case all = "All frames"
    case selected = "Selected"
    case picks = "Picks"
    case untagged = "Untagged"

    var id: String { rawValue }
    var title: String { self == .all ? "All photos" : (self == .picks ? "Tagged" : rawValue) }
    var filtersByTag: Bool { self == .picks || self == .untagged }
}

enum ReviewFilterCommand: Equatable {
    case scope(ReviewScope)
    case rating(Int)
    case label(LocalLabel)
    case allRatings
    case allColors

    enum Operation {
        case toggle, toggleIsolation, setIncluded(Bool), allOn, allOff, allExcept, only

        func selection<Value: Hashable>(for value: Value, current: Set<Value>, all: Set<Value>) -> Set<Value> {
            switch self {
            case .toggle: current.symmetricDifference([value])
            case .toggleIsolation: current == [value] ? all : [value]
            case .setIncluded(let included): included ? current.union([value]) : current.subtracting([value])
            case .allOn: all
            case .allOff: []
            case .allExcept: all.subtracting([value])
            case .only: [value]
            }
        }
    }

    private static let scopes: [ReviewScope] = [.all, .selected, .picks, .untagged]
    private static let firstFunctionKey = Int(NSF1FunctionKey)

    init?(key: String?, modifiers: NSEvent.ModifierFlags) {
        guard let key, key.unicodeScalars.count == 1, let scalar = key.unicodeScalars.first else { return nil }
        let number = Int(scalar.value) - Self.firstFunctionKey + 1
        switch modifiers {
        case [] where (1...4).contains(number):
            self = .scope(Self.scopes[number - 1])
        case [.command, .shift] where (1...5).contains(number):
            self = .rating(number)
        case [.command, .control] where (1...9).contains(number):
            guard let label = LocalLabel(photoMechanicClass: number == 9 ? 0 : number) else { return nil }
            self = .label(label)
        default:
            return nil
        }
    }

    var title: String {
        switch self {
        case .scope(let scope): scope.title
        case .rating(0): "Unrated"
        case .rating(1): "1 Star"
        case .rating(let number): "\(number) Stars"
        case .label(.none): "No Color"
        case .label(let label): label.title
        case .allRatings: "All Ratings"
        case .allColors: "All Colors"
        }
    }

    var functionKey: Character? {
        let number: Int? = switch self {
        case .scope(let scope): Self.scopes.firstIndex(of: scope).map { $0 + 1 }
        case .rating(let rating): (1...5).contains(rating) ? rating : nil
        case .label(let label): label == .none ? 9 : label.photoMechanicClass
        case .allRatings, .allColors: nil
        }
        return number.flatMap { UnicodeScalar(Self.firstFunctionKey + $0 - 1) }.map(Character.init)
    }
}

enum ReviewMode: String, CaseIterable, Identifiable {
    case grid = "Grid"
    case preview = "Preview"
    case compare = "Compare"
    case survey = "Light Table"
    var id: String { rawValue }
    var window: ReviewWindow { self == .grid ? .contactSheet : .preview }

    /// Preview and Compare browse the sheet without managing its working set.
}

enum ReviewPreviewLayout: Equatable {
    case single
    case survey
    case horizontal
    case vertical
}

enum LightTableOrientation: String, CaseIterable, Sendable {
    case rows
    case columns

    var title: String { self == .rows ? "Rows" : "Columns" }

    // Column layouts use the same geometry as rows with the screen axes exchanged.
    func transpose(_ point: CGPoint) -> CGPoint {
        self == .rows ? point : CGPoint(x: point.y, y: point.x)
    }

    func transpose(_ size: CGSize) -> CGSize {
        self == .rows ? size : CGSize(width: size.height, height: size.width)
    }

    func transpose(_ rect: CGRect) -> CGRect {
        self == .rows ? rect : CGRect(origin: transpose(rect.origin), size: transpose(rect.size))
    }
}

struct ContactSheetRevealRequest: Equatable {
    let captureID: String
    let token = UUID()
}

enum MarkAdvance {
    case focusedFrame
    case removedSelection
}
