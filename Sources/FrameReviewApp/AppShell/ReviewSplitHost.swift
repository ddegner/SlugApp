import SwiftUI

enum ReviewResizablePane: String, Hashable {
    case folders, details, filmstripBottom, filmstripLeft

    var limits: ClosedRange<CGFloat> {
        switch self {
        case .folders: 160...400
        case .details: 220...520
        case .filmstripBottom: 72...260
        case .filmstripLeft: 88...300
        }
    }

    var defaultSize: CGFloat {
        switch self {
        case .folders: 220
        case .details: 240
        case .filmstripBottom: 112
        case .filmstripLeft: 144
        }
    }

    func clamped(_ size: CGFloat) -> CGFloat {
        guard size.isFinite else { return defaultSize }
        return min(limits.upperBound, max(limits.lowerBound, size))
    }
}

struct ReviewPaneSizes: DynamicProperty {
    @AppStorage private var folders: Double
    @AppStorage private var details: Double
    @AppStorage("reviewLayout.preview.filmstripBottom") private var filmstripBottom = 112.0
    @AppStorage("reviewLayout.preview.filmstripLeft") private var filmstripLeft = 144.0

    init(window: ReviewWindow, defaults: UserDefaults? = nil) {
        _folders = AppStorage(wrappedValue: 220, "reviewLayout.\(window.rawValue).folders", store: defaults)
        _details = AppStorage(wrappedValue: Double(ReviewResizablePane.details.defaultSize),
                              "reviewLayout.\(window.rawValue).details", store: defaults)
        _filmstripBottom = AppStorage(wrappedValue: 112, "reviewLayout.preview.filmstripBottom", store: defaults)
        _filmstripLeft = AppStorage(wrappedValue: 144, "reviewLayout.preview.filmstripLeft", store: defaults)
    }

    subscript(pane: ReviewResizablePane) -> CGFloat {
        get {
            let size = switch pane {
            case .folders: folders
            case .details: details
            case .filmstripBottom: filmstripBottom
            case .filmstripLeft: filmstripLeft
            }
            return pane.clamped(size)
        }
        nonmutating set {
            let size = pane.clamped(newValue)
            switch pane {
            case .folders: folders = size
            case .details: details = size
            case .filmstripBottom: filmstripBottom = size
            case .filmstripLeft: filmstripLeft = size
            }
        }
    }
}

struct ReviewSplitConfiguration: Equatable {
    var folders: CGFloat?
    var details: CGFloat?
    var filmstrip: CGFloat? = nil
    var position: FilmstripPosition = .bottom
    var isPreview = false

    var canvasMinimumWidth: CGFloat { isPreview ? 380 : 440 }
    var canvasMinimumHeight: CGFloat { 320 }
    var filmstripPane: ReviewResizablePane { position == .bottom ? .filmstripBottom : .filmstripLeft }

    mutating func setRequestedExtent(_ value: CGFloat, for pane: ReviewResizablePane) {
        switch pane {
        case .folders: folders = value
        case .details: details = value
        case .filmstripBottom, .filmstripLeft: filmstrip = value
        }
    }

    func resolvedExtent(for pane: ReviewResizablePane, requested: CGFloat, in size: CGSize, divider: CGFloat) -> CGFloat {
        var candidate = self
        candidate.setRequestedExtent(requested, for: pane)
        return candidate.resolve(in: size, divider: divider)[pane] ?? pane.clamped(requested)
    }

    func resolve(in size: CGSize, divider: CGFloat) -> [ReviewResizablePane: CGFloat] {
        let horizontal: [ReviewResizablePane] = [.folders, .filmstripLeft, .details]
        var shown: [ReviewResizablePane: CGFloat] = [:]
        shown[.folders] = folders.map(ReviewResizablePane.folders.clamped)
        shown[.details] = details.map(ReviewResizablePane.details.clamped)
        if position == .left { shown[.filmstripLeft] = filmstrip.map(ReviewResizablePane.filmstripLeft.clamped) }

        var available = max(0, size.width - canvasMinimumWidth)
        for pane in horizontal where shown[pane] != nil {
            let required = shown.keys.reduce(CGFloat(0)) { $0 + $1.limits.lowerBound + divider }
            if required <= available { break }
            shown[pane] = nil
        }
        available -= CGFloat(shown.count) * divider
        var excess = shown.values.reduce(0, +) - available
        for pane in horizontal {
            guard excess > 0, let width = shown[pane] else { continue }
            let reduction = min(excess, width - pane.limits.lowerBound)
            shown[pane] = width - reduction
            excess -= reduction
        }

        let stripHeight = size.height - canvasMinimumHeight - divider
        if position == .bottom, let filmstrip, stripHeight >= ReviewResizablePane.filmstripBottom.limits.lowerBound {
            shown[.filmstripBottom] = min(stripHeight, ReviewResizablePane.filmstripBottom.clamped(filmstrip))
        }
        return shown
    }
}

@MainActor @Observable
final class ReviewSplitPresentation {
    var visible: Set<ReviewResizablePane> = []
    var isResizing = false
}

extension EnvironmentValues {
    @Entry var reviewPaneIsVisible = true
    @Entry var reviewSplitIsResizing = false
}
