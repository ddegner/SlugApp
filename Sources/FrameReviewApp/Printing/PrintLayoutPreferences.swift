import Foundation
import FrameReviewCore

enum PrintLengthUnit: String, CaseIterable, Codable {
    case millimeters, inches

    var label: String { self == .millimeters ? "mm" : "in" }
    var points: CGFloat { self == .millimeters ? PhotoPrintLayout.pointsPerMillimeter : 72 }
    var step: CGFloat { self == .millimeters ? points : points / 16 }

    func text(_ points: CGFloat) -> String {
        Double(points / self.points).formatted(.number.grouping(.never).precision(.fractionLength(0...(self == .millimeters ? 2 : 4))))
    }

    func dimension(_ size: CGSize) -> String {
        "\(text(size.width)) × \(text(size.height)) \(label)"
    }

    func parse(_ text: String, locale: Locale = .current) -> CGFloat? {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = value.replacingOccurrences(of: locale.decimalSeparator ?? ".", with: ".")
            .replacingOccurrences(of: "⁄", with: "/")
        let numbers = normalized.split(whereSeparator: \.isWhitespace)
        guard let last = numbers.last, numbers.count <= 2 else { return nil }
        let amount: Double
        if last.contains("/") {
            let fraction = last.split(separator: "/", omittingEmptySubsequences: false)
            guard self == .inches, fraction.count == 2, let numerator = Double(fraction[0]),
                  let denominator = Double(fraction[1]), numerator >= 0, denominator > 0 else { return nil }
            let whole = numbers.count == 2 ? Double(numbers[0]) : 0
            guard let whole, whole >= 0 else { return nil }
            amount = whole + numerator / denominator
        } else {
            guard numbers.count == 1, let decimal = Double(last) else { return nil }
            amount = decimal
        }
        guard amount.isFinite, amount >= 0 else { return nil }
        return CGFloat(amount) * points
    }

    static var localDefault: Self { Locale.current.measurementSystem == .us ? .inches : .millimeters }
}

struct PrintPrinterReference: Codable, Equatable, Identifiable {
    let id: String
    let name: String
}

struct PrintPageSettings: Codable, Equatable {
    var printer: PrintPrinterReference?
    var paperID: String?
    var customPaper: PrintPaper?
    var landscape = false
    var units = PrintLengthUnit.localDefault
    var layout: PhotoPrintLayout.Options
    var customSize = CGSize(width: 4 * 72, height: 6 * 72)
    var usesCustomSize = false

    init(type: PhotoPrintLayout.PageType) {
        layout = .init(for: type)
        if type == .strip { units = .millimeters }
    }
}

struct PrintLayoutPreferences: Codable, Equatable {
    private static let key = "photoPrintLayoutPreferences"
    var lastPageType = PhotoPrintLayout.PageType.prints
    var pages: [PhotoPrintLayout.PageType: PrintPageSettings] = [:]

    static func load(from defaults: UserDefaults) -> Self {
        guard let data = defaults.data(forKey: key),
              let value = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
        return value
    }

    func save(in defaults: UserDefaults) {
        if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: Self.key) }
    }
}
