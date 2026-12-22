import FrameReviewCore
import SwiftUI

extension ExportMetadataField {
    var title: String {
        switch self {
        case .presetName: "Preset name"
        case .slug: "Ingest slug"
        case .templateName: "Ingest template name"
        case .folder: "Folder name"
        case .parentfolder: "Parent folder"
        case .folderPath: "Source folder path"
        case .originalPaths: "Original file paths"
        case .original: "Original filename stem"
        case .capturedate: "Capture date"
        case .jobid: "Job ID"
        case .gps: "GPS coordinates"
        case .label: "Color label"
        default: rawValue.capitalized
        }
    }
}

struct ExportPatternField: View {
    let title: String
    @Binding var text: String
    var placeholder = ""
    var filename = false

    var body: some View {
        LabeledContent(title) {
            TextField(title, text: $text, prompt: Text(placeholder)).labelsHidden()
            Menu {
                ForEach((filename ? ExportNaming.fileOnly : []) + ExportNaming.common, id: \.self) { token in
                    Button("{\(token)}") { text += "{\(token)}" }
                }
            } label: { Label("Insert Variable", systemImage: "curlybraces") }
            .labelStyle(.iconOnly).menuStyle(.borderlessButton).fixedSize()
            .help("Insert Variable")
        }
    }
}

struct ExportValueSheet: View {
    let prompt: ExportValuePrompt
    let perform: (ExportResolution) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var answers: [String: String] = [:]
    @State private var split = false

    private var separate: Bool { prompt.separate || split }
    private var fields: [String] { separate ? prompt.missing : prompt.keys }
    private var replacements: [String: String] {
        Dictionary(uniqueKeysWithValues: fields.map { ($0, (answers[$0] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)) })
    }

    private var missingDetails: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(prompt.missing, id: \.self) { key in
                if let files = prompt.missingFiles[key], let purpose = prompt.purposes[key] {
                    let field = ExportMetadataField(rawValue: key)?.title ?? key
                    Text(verbatim: "\(files.joined(separator: ", ")) \(files.count == 1 ? "needs" : "need") \(field) to \(purpose).")
                        .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                }
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(prompt.mixed.isEmpty ? "Missing values" : "Different values in this selection").font(.headline)
            if !prompt.missing.isEmpty {
                ViewThatFits(in: .vertical) {
                    missingDetails
                    ScrollView { missingDetails }
                }
                .frame(maxHeight: 130)
            }
            if !prompt.separate && !prompt.mixed.isEmpty {
                Picker("Use", selection: $split) {
                    Text("One Destination").tag(false)
                    Text("Separate Destinations").tag(true)
                }.labelsHidden().pickerStyle(.segmented)
            }
            if !fields.isEmpty {
                Grid(alignment: .trailing, verticalSpacing: 8) {
                    ForEach(fields, id: \.self) { key in
                        GridRow {
                            Text(ExportMetadataField(rawValue: key)?.title ?? key)
                            TextField("{\(key)}", text: Binding(get: { answers[key] ?? "" }, set: { answers[key] = $0 }),
                                      prompt: Text(separate ? "For missing values" : "Use for this export"))
                        }
                    }
                }
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Continue") {
                    let value = ExportResolution(replacements: replacements, separate: separate)
                    dismiss()
                    perform(value)
                }
                .disabled(replacements.values.contains(where: \.isEmpty)).keyboardShortcut(.defaultAction)
            }
        }.frame(width: 380).padding(20)
    }
}
