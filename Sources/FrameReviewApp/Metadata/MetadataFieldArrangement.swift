import FrameReviewCore
import SwiftUI

struct MetadataFieldArrangementRow<Content: View>: View {
    let field: MetadataTemplateField
    let fields: [MetadataTemplateField]
    let scope: UUID
    let remove: () -> Void
    let reorder: ([MetadataTemplateField]) -> Void
    @ViewBuilder let content: () -> Content
    @State private var targeted = false

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "line.3.horizontal")
                .foregroundStyle(.secondary)
                .frame(width: 20, height: 20)
                .contentShape(.rect)
                .draggable(dragValue(field))
                .accessibilityLabel("Reorder \(field.title)")
                .accessibilityAction(named: "Move Up") { move(by: -1) }
                .accessibilityAction(named: "Move Down") { move(by: 1) }
            content()
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Remove \(field.title)", systemImage: "minus.circle", action: remove)
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help("Remove \(field.title)")
        }
        .background(targeted ? Color.accentColor.opacity(0.12) : .clear, in: .rect(cornerRadius: 5))
        .dropDestination(for: String.self) { values, _ in
            guard let token = values.first, let source = fields.first(where: { dragValue($0) == token }),
                  let target = fields.firstIndex(of: field) else { return false }
            return move(source, to: target)
        } isTargeted: { targeted = $0 }
    }

    private func dragValue(_ field: MetadataTemplateField) -> String {
        "\(scope.uuidString)/\(MetadataTemplateField.allCases.firstIndex(of: field) ?? -1)"
    }

    private func move(by offset: Int) {
        guard let index = fields.firstIndex(of: field) else { return }
        _ = move(field, to: index + offset)
    }

    private func move(_ source: MetadataTemplateField, to target: Int) -> Bool {
        guard let sourceIndex = fields.firstIndex(of: source), fields.indices.contains(target), sourceIndex != target else {
            return false
        }
        var order = fields
        order.remove(at: sourceIndex)
        order.insert(source, at: target)
        reorder(order)
        return true
    }
}

struct MetadataAddFieldButton: View {
    let available: [MetadataTemplateField]
    let add: (MetadataTemplateField) -> Void
    @State private var choosing = false
    @State private var search = ""

    var body: some View {
        Button("Add Field", systemImage: "plus") {
            search = ""
            choosing = true
        }
        .disabled(available.isEmpty)
        .popover(isPresented: $choosing, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 8) {
                TextField("Search metadata fields", text: $search)
                    .textFieldStyle(.roundedBorder)
                List {
                    ForEach(IPTCFieldGroup.allCases, id: \.self) { group in
                        let fields = available.filter {
                            $0.catalogGroup == group && (search.isEmpty || $0.searchText.localizedStandardContains(search))
                        }
                        if !fields.isEmpty {
                            Section(group.title) {
                                ForEach(fields) { field in
                                    Button(field.title) {
                                        add(field)
                                        choosing = false
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }
                }
                .listStyle(.inset)
            }
            .padding(12)
            .frame(width: 310, height: 320)
        }
    }
}
