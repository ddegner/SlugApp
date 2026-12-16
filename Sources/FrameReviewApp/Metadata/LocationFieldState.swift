import Foundation
import FrameReviewCore

/// The same user choice drives both editors. Only an untouched field follows the editor's default.
/// A manual draft can stay behind an unchecked box or a globe without becoming a write.
enum LocationFieldState: Equatable, Sendable {
    case followDefault
    case unchanged(String = "")
    case automatic(String = "")
    case manual(String)
    case clear

    static let fields: [IPTCField] = [.city, .stateOrProvince, .country]

    enum Edit {
        case include(Bool), automatic(Bool), text(String), clear, keepIncoming
    }

    var text: String {
        switch self {
        case .unchanged(let text), .automatic(let text), .manual(let text): text
        case .followDefault, .clear: ""
        }
    }

    var inputText: String { requestsGPS ? "" : text }

    var requestsGPS: Bool {
        if case .automatic = self { return true }
        return false
    }

    var allowsGPS: Bool { self == .followDefault || requestsGPS }

    var change: XMPChange<String> {
        switch self {
        case .manual(let value): .set(value.trimmingCharacters(in: .whitespacesAndNewlines))
        case .clear: .clear
        case .followDefault, .unchanged, .automatic: .unchanged
        }
    }

    func editing(_ edit: Edit) -> Self {
        let blank = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        switch edit {
        case .automatic(true): return .automatic(text)
        case .automatic(false): return blank ? .unchanged() : .manual(text)
        case .include(true): return blank ? .automatic() : .manual(text)
        case .include(false), .keepIncoming: return .unchanged(text)
        case .text(let value):
            // A field editor can echo its displayed string when the prompt or focus changes.
            guard value != inputText else { return self }
            return value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? .unchanged(value) : .manual(value)
        case .clear: return .clear
        }
    }
}

struct TemplateLocations: Equatable, Sendable {
    private var states: [IPTCField: LocationFieldState] = [:]

    init(city: String = "", stateOrProvince: String = "", country: String = "") {
        update(.city, .text(city))
        update(.stateOrProvince, .text(stateOrProvince))
        update(.country, .text(country))
    }

    subscript(field: IPTCField) -> LocationFieldState {
        get { states[field] ?? .followDefault }
        set {
            guard LocationFieldState.fields.contains(field) else { return }
            states[field] = newValue == .followDefault ? nil : newValue
        }
    }

    /// Move the template's location rules into the draft, leaving one owner of each choice.
    static func extract(from template: inout CaptionTemplate) -> Self {
        var overrides = Self()
        for field in LocationFieldState.fields {
            overrides[field] = template.locationState(for: field)
            template.removeLocationValue(for: field)
        }
        return overrides
    }

    func storing(in assignment: CaptionTemplate) -> CaptionTemplate {
        var template = assignment
        for field in LocationFieldState.fields {
            // Ingest saves the active rules only. A suppressed draft belongs to this window.
            template.storeLocation(self[field], for: field, retainDraft: false)
        }
        return template
    }

    var trimmed: Self {
        var copy = self
        for (field, state) in states {
            if case .set(let value) = state.change { copy[field] = .manual(value) }
        }
        return copy
    }

    var requestedGPS: Set<IPTCField> { Set(states.compactMap { $1.requestsGPS ? $0 : nil }) }
    var gpsFields: Set<IPTCField> { Set(LocationFieldState.fields.filter { self[$0].allowsGPS }) }
    var explicitFields: Set<IPTCField> { Set(states.keys) }
    var authoredFields: Set<IPTCField> {
        Set(states.compactMap { $1.requestsGPS || $1.change != .unchanged ? $0 : nil })
    }

    func templatePatch(style: XMPTemplateVariableStyle?) -> XMPPatch {
        let values = states.compactMapValues { state -> XMPChange<IPTCValue>? in
            switch state.change {
            case .set(let text): .set(.text(text))
            case .clear: .clear
            case .unchanged: nil
            }
        }
        var patch = XMPPatch(iptc: values, templateVariableStyle: style == .photoMechanic ? .photoMechanicExtended : style ?? .frameReview)
        if !patch.hasTemplateVariables, (try? patch.validateTemplateVariables()) != nil { patch.templateVariableStyle = nil }
        return patch
    }

    mutating func update(_ field: IPTCField, _ action: LocationFieldState.Edit) {
        self[field] = self[field].editing(action)
    }
}
