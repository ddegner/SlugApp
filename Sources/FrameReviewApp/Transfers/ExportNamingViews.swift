import FrameReviewCore
import SwiftUI

extension ExportMetadataField {
    var title: String {
        switch self {
        case .presetName: "Preset name"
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

/// Static folder names appear immediately. Resolve photo metadata only for
/// the highlighted row, after arrow-key navigation has settled.
struct ExportTargetLabel: View {
    let item: ExportDestination
    let draft: ExportDraft
    let fallback: String
    let selected: Bool
    @State private var resolved: String?

    private var preview: ExportNaming? {
        guard selected, fallback.contains("{"),
              item.movesOriginals || item.catalogBehavior != nil || item.plugin?.descriptor.protocolVersion == 2 else { return nil }
        var naming = draft.exportNaming(for: item)
        naming.filename = ""
        naming.textKeys = Set([naming.subfolderKey].compactMap { $0 })
        return naming.canGroup ? naming : nil
    }

    var body: some View {
        let text = resolved ?? fallback
        let input = preview
        Text(verbatim: text).lineLimit(1).truncationMode(.middle)
            .foregroundStyle(selected ? Color.white : Color.secondary).help(text)
            .task(id: input) {
                resolved = nil
                guard let input else { return }
                do {
                    try await Task.sleep(for: .milliseconds(160))
                    let groups = try await input.groups(draft.captures, preview: true)
                    try Task.checkCancellation()
                    if groups.count > 1 {
                        resolved = input.isCatalog ? "\(groups.count) catalogs" : "\(groups.count) destinations"
                    } else if let key = input.subfolderKey, case let .text(name) = groups.first?.options[key] {
                        resolved = name
                    } else if let value = groups.first?.destination {
                        resolved = value.split(separator: "/").last.map(String.init) ?? value
                    }
                } catch let prompt as ExportValuePrompt {
                    if !Task.isCancelled, prompt.missing.isEmpty { resolved = "Multiple values" }
                } catch { /* Only the final metadata read can authorize a delivery. */ }
            }
    }
}

struct ExportNamingSample: View {
    let naming: ExportNaming
    let capture: PhotoCapture
    var filenameOnly = false
    @State private var sample = ""

    var body: some View {
        Text(verbatim: sample).font(.callout).foregroundStyle(.secondary).lineLimit(1)
            .truncationMode(.middle).help(sample)
            .task(id: naming) {
                sample = ""
                do {
                    try await Task.sleep(for: .milliseconds(100))
                    guard let group = try await naming.groups([capture], preview: true).first else { return }
                    try Task.checkCancellation()
                    var parts: [String] = []
                    if !filenameOnly {
                        let name = group.destination.split(separator: "/").last.map(String.init) ?? group.destination
                        if !name.isEmpty { parts.append(name) }
                        for key in naming.textKeys.sorted() {
                            if case let .text(text) = group.options[key] { parts.append(text) }
                        }
                    }
                    if let stem = group.stems[capture.id],
                       let image = capture.files.first(where: { naming.fileTypes.contains(ExportFileType($0)) }) {
                        parts.append(stem + "." + image.url.pathExtension)
                    }
                    sample = parts.joined(separator: "  ·  ")
                } catch { /* Incomplete patterns are checked on Save. */ }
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

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(prompt.mixed.isEmpty ? "Missing values" : "Different values in this selection").font(.headline)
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
