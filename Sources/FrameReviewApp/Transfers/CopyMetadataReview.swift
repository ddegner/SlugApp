import FrameReviewCore
import SwiftUI

struct CopyMetadataReviewField: Identifiable, Equatable {
    let id: MetadataTemplateField
    let value: String
    let outputCount: String?

    static func fields(in recipe: MetadataProjectionRecipe) -> [Self] {
        let patch = recipe.patch
        var values: [MetadataTemplateField: String] = [:]
        for field in patch.writtenTemplateFields {
            if case .iptc(let iptc) = field, case .set(let value)? = patch.iptc[iptc] {
                values[field] = describe(value, numbered: iptc == .supplementalCategories)
            } else if field == .common(.keywords), case .replace(let words) = patch.keywords {
                values[field] = describe(.list(words))
            } else if let value = patch.ingestDisplayValue(for: field) {
                values[field] = value.isEmpty ? "Clear" : value
            }
        }
        if let creators = recipe.creatorSequence {
            values[.common(.creator)] = describe(.list(creators))
        }
        if let rating = recipe.fractionalRating { values[.rating] = rating }
        for localized in recipe.localized ?? [] {
            let field: MetadataTemplateField = switch localized.field {
            case .caption: .common(.caption)
            case .copyright: .common(.copyright)
            case .editorial(let field): .iptc(field)
            }
            if localized.entries.count == 1, let entry = localized.entries.first, entry.language == "x-default" {
                values[field] = describe(.text(entry.value))
            } else {
                values[field] = describe(.list(localized.entries.map { entry in
                    let language = entry.language == "x-default" ? "Default" : entry.language
                    return "\(language) · \(describe(.text(entry.value)))"
                }))
            }
        }
        return MetadataTemplateField.allCases.compactMap { field in
            values[field].map { Self(id: field, value: $0, outputCount: nil) }
        }
    }

    static func summary(for items: [PhotoCopyItem]) -> [Self] {
        let writes = items.compactMap { $0.isAlreadyPresent ? nil : $0.metadataWrite }
        var values: [MetadataTemplateField: (first: String, count: Int, varies: Bool)] = [:]
        for write in writes {
            for field in fields(in: write) {
                let existing = values[field.id, default: (field.value, 0, false)]
                values[field.id] = (existing.first, existing.count + 1, existing.varies || existing.first != field.value)
            }
        }
        return MetadataTemplateField.allCases.compactMap { field in
            guard let value = values[field] else { return nil }
            return Self(id: field, value: value.varies ? "Varies by file" : value.first,
                        outputCount: value.count == writes.count ? nil : "\(value.count) of \(writes.count) metadata outputs")
        }
    }

    private static func describe(_ value: IPTCValue, numbered: Bool = false) -> String {
        switch value {
        case .text(let text):
            return text.isEmpty ? "Clear" : text
        case .list(let values):
            guard !values.isEmpty else { return "Clear" }
            if numbered {
                return values.enumerated().map { index, entry in
                    "\(index + 1). \(entry.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Empty" : entry)"
                }.joined(separator: "\n")
            }
            return values.joined(separator: "\n")
        case .records(let records):
            guard !records.isEmpty else { return "Clear" }
            return records.map { record in
                IPTCRecordField.allCases.compactMap { field in
                    record.fields[field].map { "\(field.title) · \(describe($0))" }
                }.joined(separator: "\n")
            }.joined(separator: "\n\n")
        }
    }
}

struct CopyMetadataReviewRows: View {
    let fields: [CopyMetadataReviewField]
    var compact = false

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(fields) { field in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(field.id.title)
                        .fontWeight(.medium)
                        .frame(width: 145, alignment: .leading)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: field.value)
                            .lineLimit(compact ? 3 : nil)
                            .textSelection(.enabled)
                            .help(field.value)
                        if let count = field.outputCount {
                            Text(count).foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .font(.caption)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
