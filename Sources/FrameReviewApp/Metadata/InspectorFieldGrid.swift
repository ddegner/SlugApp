import SwiftUI

struct InspectorFieldGrid<FieldContent: View>: View {
    let fields: [InspectorField]
    var minimumColumnWidth = InspectorFieldLayout().minimumColumnWidth
    var isEnabled = true
    let move: ([InspectorField], InspectorField?) -> Void
    @ViewBuilder let content: (InspectorField, InspectorFieldTitle) -> FieldContent

    var body: some View {
        InspectorFieldLayout(minimumColumnWidth: minimumColumnWidth) {
            ForEach(fields) { field in
                content(field, InspectorFieldTitle(field: field, fields: fields, isEnabled: isEnabled, move: move))
            }
            .reorderable()
        }
        .reorderContainer(for: InspectorField.self, isEnabled: isEnabled) { difference in
            let target: InspectorField? = switch difference.destination.position {
            case .before(let field): field
            case .end: nil
            }
            move(difference.sources, target)
        }
    }
}
