import FrameReviewCore
import SwiftUI

struct BatchTemplateReviewView: View {
    let review: BatchTemplateReview
    let back: () -> Void
    let apply: () -> Void

    var body: some View {
        let clears = CaptionTemplateSummary(review.patch).clearedFields
        let examples = review.targets.filter { $0.write.preview != nil }
        return VStack(alignment: .leading, spacing: 12) {
            Text("Review Template Changes").font(.title2.bold())
            Text("\(review.targets.count) \(review.targets.count == 1 ? "frame" : "frames") · \(review.lease.url.lastPathComponent)")
                .foregroundStyle(.secondary)
            if !clears.isEmpty {
                let names = clears.prefix(4).joined(separator: ", ")
                let rest = clears.count > 4 ? " and \(clears.count - 4) more" : ""
                Text("Clear \(names + rest)").font(.callout)
                    .help(clears.joined(separator: ", "))
            }
            if examples.count < review.targets.count {
                Text("Examples").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(examples, id: \.capture.id) { target in
                        if let preview = target.write.preview {
                            example(target.capture, preview: preview)
                        }
                    }
                }
            }
            .frame(height: 365)
            Divider()
            HStack {
                Button("Back", action: back).keyboardShortcut(.cancelAction)
                Spacer()
                Button("Apply to \(review.targets.count) \(review.targets.count == 1 ? "Frame" : "Frames")", action: apply)
                    .buttonStyle(.borderedProminent)
            }
        }
    }

    private func example(_ capture: PhotoCapture, preview: XMPSidecarWritePreview) -> some View {
        let rows = review.template.appliedFields.map { BatchTemplateFieldExample(field: $0, preview: preview) }
        return GroupBox {
            if rows.allSatisfy({ $0.before == $0.after }) {
                Text(preview.willWrite ? "Sidecar update. Displayed values match." : "Already matches")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 7) {
                    GridRow {
                        Color.clear.frame(width: 120, height: 1)
                        Text("Before").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Text("After").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    ForEach(rows.filter { $0.before != $0.after }, id: \.field) { row in
                        GridRow(alignment: .top) {
                            Text(row.field.title).font(.callout.weight(.semibold))
                                .frame(width: 120, alignment: .leading)
                            value(row.before?.display)
                            VStack(alignment: .leading, spacing: 3) {
                                value(row.after?.display)
                                if row.exposesEmbeddedValue {
                                    Text("Embedded value").font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
            }
        } label: {
            Text(verbatim: capture.filename)
                .font(.headline)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func value(_ text: String?) -> some View {
        Text(verbatim: text ?? "—")
            .font(.callout)
            .foregroundStyle(text == nil ? .secondary : .primary)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct BatchTemplateFieldExample {
    enum Value: Equatable {
        case text(String)
        case keywords([String])
        case editorial(IPTCValue)

        var display: String {
            switch self {
            case .text(let text):
                return text
            case .keywords(let keywords):
                return keywords.map { keyword in
                    if keyword.contains(",") || keyword.contains("\"") {
                        return "\"" + keyword.replacingOccurrences(of: "\"", with: "\"\"") + "\""
                    }
                    return keyword
                }.joined(separator: ", ")
            case .editorial(let value):
                return BatchTemplateFieldExample.editorialValue(value)
            }
        }
    }

    let field: MetadataTemplateField
    let before: Value?
    let after: Value?
    let exposesEmbeddedValue: Bool

    init(field: MetadataTemplateField, preview: XMPSidecarWritePreview) {
        self.field = field
        before = Self.value(field, in: preview.before)
        after = Self.value(field, in: preview.after)
        let storedBefore = Self.value(field, in: preview.sidecarBefore.metadata)
        let storedAfter = Self.value(field, in: preview.sidecarAfter.metadata)
        let embedded = preview.embedded.flatMap { Self.value(field, in: $0) }
        exposesEmbeddedValue = storedBefore != nil && storedAfter == nil && after != nil && after == embedded
    }

    private static func value(_ field: MetadataTemplateField, in metadata: XMPMetadata) -> Value? {
        let value: Value? = switch field {
        case .common(.caption): metadata.caption.map(Value.text)
        case .common(.headline): metadata.headline.map(Value.text)
        case .common(.keywords): metadata.keywords.isEmpty ? nil : .keywords(metadata.keywords)
        case .common(.creator): metadata.creator.map(Value.text)
        case .common(.credit): metadata.credit.map(Value.text)
        case .common(.copyright): metadata.copyright.map(Value.text)
        case .iptc(let iptc): metadata.iptc[iptc].map(Value.editorial)
        case .rating: metadata.ratingText.map { .text($0 == "0" ? "Unrated" : $0) }
        case .xmpLabel: metadata.label.map(Value.text)
        }
        return value.flatMap { $0.display.isEmpty ? nil : $0 }
    }

    private static func editorialValue(_ value: IPTCValue) -> String {
        switch value {
        case .text(let text): return text
        case .list(let items): return items.joined(separator: "\n")
        case .records(let records):
            return records.map { record in
                record.fields.sorted { $0.key.title < $1.key.title }
                    .map { "\($0.key.title)  \(editorialValue($0.value))" }
                    .joined(separator: "\n")
            }.joined(separator: "\n\n")
        }
    }
}

struct BatchTemplateResultView: View {
    let result: BatchTemplateResult
    let close: () -> Void
    let retry: () -> Void

    var body: some View {
        let counts = Dictionary(grouping: result.outcomes, by: \.status).mapValues(\.count)
        VStack(alignment: .leading, spacing: 12) {
            Text("Template Results").font(.title2.bold())
            Text(summary(counts)).foregroundStyle(.secondary)
            List(result.outcomes) { outcome in
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text(verbatim: outcome.filename).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Text(outcome.status.rawValue)
                            .foregroundStyle(.secondary)
                    }
                    if let detail = outcome.detail {
                        Text(verbatim: detail).font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 3)
            }
            .listStyle(.inset)
            .frame(height: 365)
            Divider()
            HStack {
                Spacer()
                if !result.retryableIDs.isEmpty {
                    Button("Review Unwritten", action: retry)
                }
                Button("Done", action: close).keyboardShortcut(.cancelAction)
            }
        }
    }

    private func summary(_ counts: [BatchTemplateResult.Outcome.Status: Int]) -> String {
        BatchTemplateResult.Outcome.Status.allCases.compactMap { status in
            counts[status].map { "\($0) \(status.rawValue.lowercased())" }
        }.joined(separator: " · ")
    }
}
