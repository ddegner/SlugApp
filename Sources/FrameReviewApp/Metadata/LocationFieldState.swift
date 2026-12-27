import Foundation
import FrameReviewCore

extension TemplateLocations {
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
}
