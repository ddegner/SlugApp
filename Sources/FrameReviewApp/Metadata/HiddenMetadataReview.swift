import FrameReviewCore
import SwiftUI

/// Review is scoped to the actual hidden operations. Expanding a section, moving a
/// row or editing an unrelated visible value does not change what was approved.
struct HiddenMetadataChanges: Equatable {
    struct Item: Equatable, Identifiable {
        let id: MetadataTemplateField
        let action: String
    }
    let items: [Item]
    private let selection: SelectionMetadataScope?
    // Comparing formatted descriptions alone loses record keys and list boundaries.
    private let values: [IPTCField: XMPChange<IPTCValue>]
    private let appends: [IPTCField: IPTCValue]
    private let keywords: XMPKeywordsChange
    private let slots: [SupplementalCategorySlot: XMPChange<String>]

    init(layout: MetadataTemplateLayout, patch: XMPPatch, gps: Set<IPTCField> = [], selection: SelectionMetadataScope? = nil) {
        self.selection = selection
        let automatic = Set(gps.map(MetadataTemplateField.iptc))
        let hidden = patch.writtenTemplateFields.union(automatic).subtracting(layout.shown)
        values = patch.iptc.filter { hidden.contains(.iptc($0.key)) }
        appends = patch.iptcAppends.filter { hidden.contains(.iptc($0.key)) }
        keywords = hidden.contains(.common(.keywords)) ? patch.keywords : .unchanged
        slots = hidden.contains(.iptc(.supplementalCategories)) ? patch.supplementalCategoryEdits : [:]
        guard !hidden.isEmpty else { items = []; return }
        let clears = Set(CaptionTemplateSummary(patch).clearedTemplateFields)
        items = MetadataTemplateField.allCases.compactMap { field in
            guard hidden.contains(field) else { return nil }
            let value = patch.ingestDisplayValue(for: field) ?? ""
            let action: String
            if clears.contains(field) { action = "Will clear" }
            else if automatic.contains(field) { action = "Fill from GPS" }
            else if field == .common(.caption), let placement = patch.captionPlacement {
                action = placement == .prefix ? "Prefix with \(value)" : "Append \(value)"
            } else if field == .iptc(.dateCreated), let source = patch.dateCreatedSource {
                switch source {
                case .captureTime: action = "Use capture time"
                case .fixedDay(let day): action = "Set date to \(day)"
                case .today: action = "Use today’s date"
                }
            } else if field == .iptc(.supplementalCategories), !patch.supplementalCategoryEdits.isEmpty {
                action = SupplementalCategorySlot.allCases.compactMap { slot in
                    switch patch.supplementalCategoryEdits[slot] {
                    case .clear: "Clear slot \(slot.rawValue)"
                    case .set(let text): "Set slot \(slot.rawValue) to \(text)"
                    default: nil
                    }
                }.joined(separator: ", ")
            } else if case .iptc(let key) = field, patch.iptcAppends[key] != nil {
                action = "Append \(value)"
            } else if field == .common(.keywords), case .append = patch.keywords {
                action = "Append \(value)"
            } else {
                action = value.isEmpty ? "Set value" : "Set to \(value)"
            }
            return Item(id: field, action: action)
        }
    }

    func requiresReview(_ accepted: Self?) -> Bool { !items.isEmpty && accepted != self }
}

struct HiddenMetadataReview: View {
    let changes: HiddenMetadataChanges
    let accepted: HiddenMetadataChanges?
    let accept: () -> Void
    let omit: (MetadataTemplateField) -> Void
    @State private var expanded = false

    var body: some View {
        if !changes.items.isEmpty {
            let count = changes.items.count
            let pending = changes.requiresReview(accepted)
            VStack(alignment: .leading, spacing: 6) {
                Button {
                    expanded.toggle()
                } label: {
                    Text("\(pending ? "Review" : "Reviewed") \(count) hidden \(count == 1 ? "change" : "changes")")
                }
                .buttonStyle(.link)
                .focusable(true)
                .accessibilityIdentifier("review-hidden-metadata")
                if expanded {
                    ForEach(changes.items) { item in
                        HStack(alignment: .top) {
                            VStack(alignment: .leading) {
                                Text(item.id.displayTitle).fontWeight(.medium)
                                Text(verbatim: item.action).foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer()
                            Button("Omit") { omit(item.id) }
                                .focusable(true)
                                .accessibilityLabel("Omit \(item.id.displayTitle)")
                        }
                    }
                    if pending {
                        Button(count == 1 ? "Include This Change" : "Include Remaining Changes") {
                            accept()
                            expanded = false
                        }
                        .focusable(true)
                    }
                }
            }
            .font(.callout).controlSize(.small)
        }
    }
}

extension Workspace {
    func hiddenChanges(for draft: EditorialMetadataDraft) -> HiddenMetadataChanges {
        let layout = metadataLayout(for: draft.isPaste ? .paste : .batch)
        return HiddenMetadataChanges(layout: layout, patch: draft.patch)
    }

    func needsHiddenReview(_ draft: EditorialMetadataDraft) -> Bool {
        !draft.checked.isEmpty && hiddenChanges(for: draft).requiresReview(draft.acceptedHiddenChanges)
    }

    func hiddenIngestChanges(_ draft: IngestDraft) -> HiddenMetadataChanges {
        let preparation = ingestMetadataRules(for: draft).preparation
        let gps = draft.ingestGPSAvailability == .available ? preparation.gpsFields : preparation.requestedGPSFields
        return HiddenMetadataChanges(layout: metadataLayout(for: .ingest), patch: preparation.patch,
                                     gps: preferences.automaticLocationLookupEnabled ? gps : [])
    }
}
