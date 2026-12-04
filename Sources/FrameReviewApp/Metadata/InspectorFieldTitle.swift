import SwiftUI

struct InspectorFieldTitle: View {
    let field: InspectorField
    let fields: [InspectorField]
    let isEnabled: Bool
    let move: ([InspectorField], InspectorField?) -> Void

    var body: some View {
        Text(field.title)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .pointerStyle(isEnabled ? .grabIdle : .default)
            .help("Drag to reorder \(field.title)")
            .contextMenu { moveActions }
            .accessibilityActions { moveActions }
            .accessibilityIdentifier("inspector-field-title-\(field.title)")
    }

    @ViewBuilder private var moveActions: some View {
        if isEnabled, let index = fields.firstIndex(of: field) {
            if index > 0 {
                Button("Move Up", systemImage: "chevron.up") { move([field], fields[index - 1]) }
            }
            if index + 1 < fields.count {
                Button("Move Down", systemImage: "chevron.down") {
                    move([field], fields.indices.contains(index + 2) ? fields[index + 2] : nil)
                }
            }
        }
    }
}
