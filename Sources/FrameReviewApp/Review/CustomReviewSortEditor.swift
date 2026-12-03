import SwiftUI

struct CustomReviewSortEditor: View {
    let workspace: Workspace
    @Environment(\.dismiss) private var dismiss
    @State private var presets: [ReviewCustomSortPreset]
    @State private var slot: Int
    @State private var error: String?

    init(workspace: Workspace) {
        self.workspace = workspace
        let presets = workspace.saved.reviewSortPresets
        let initial = workspace.activeTab?.customSortSlot ?? 1
        _presets = State(initialValue: presets)
        _slot = State(initialValue: presets.indices.contains(initial - 1) ? initial : 1)
    }

    var body: some View {
        let index = slot - 1
        Form {
            Picker("Slot", selection: $slot) {
                ForEach(presets) { preset in
                    Text("\(preset.slot)  \(preset.name)").tag(preset.slot)
                }
            }
            TextField("Name", text: $presets[index].name)
            TextField("Primary", text: $presets[index].primary, prompt: Text("{width}"))
            TextField("Secondary", text: $presets[index].secondary)
            Toggle("Reverse Secondary", isOn: $presets[index].reverseSecondary)
                .disabled(presets[index].secondary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            if let error { Text(error).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save", action: save).keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 460)
    }

    private func save() {
        do {
            try workspace.saveCustomSorts(presets)
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}
