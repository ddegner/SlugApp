import SwiftUI
import FrameReviewCore

struct ServerCopySheet: View {
    @Bindable var draft: ServerCopyDraft

    private var templates: some View {
        Menu("Templates") {
            let saved = draft.templates
            if !saved.isEmpty {
                Section("On this server") {
                    ForEach(saved.indices, id: \.self) { index in
                        Button(saved[index].title) { draft.apply(saved[index]) }
                    }
                }
                Divider()
            }
            let local = draft.localTemplates
            Section("Copy Photos patterns") {
                ForEach(local.indices, id: \.self) { index in
                    let option = local[index]
                    Button("\(option.subfolderPattern) · \(option.components.title)") { draft.apply(option) }
                }
            }
            if !saved.isEmpty {
                Menu("Delete Template") {
                    ForEach(saved.indices, id: \.self) { index in
                        Button(saved[index].title, role: .destructive) { draft.remove(saved[index]) }
                    }
                }
            }
        }
        .fixedSize()
    }

    private var options: some View {
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 10) {
            GridRow {
                Text("Folder name").gridColumnAlignment(.trailing)
                HStack {
                    TextField("Leave blank to copy here", text: $draft.options.subfolderPattern)
                        .accessibilityLabel("Folder name")
                    Menu("Insert") {
                        Button("Date") { draft.options.subfolderPattern += "{date}" }
                        Button("Slug") { draft.options.subfolderPattern += "{slug}" }
                    }
                    .fixedSize()
                }
                .frame(width: 334, alignment: .leading)
            }
            if draft.options.subfolderPattern.lowercased().contains("{slug}") {
                GridRow {
                    Text("Slug")
                    TextField("Slug", text: $draft.options.slug)
                }
            }
            GridRow {
                Text("Files to copy")
                Picker("Files to copy", selection: $draft.choice) {
                    ForEach(ServerFileSelection.choices, id: \.self) { choice in
                        let count = draft.count(choice)
                        Text("\(choice?.title ?? "Primary file") (\(count))")
                            .tag(choice).disabled(count == 0)
                    }
                }
                .labelsHidden().fixedSize()
            }
            GridRow {
                Color.clear.gridCellUnsizedAxes([.vertical, .horizontal])
                VStack(alignment: .leading, spacing: 7) {
                    Toggle(ServerFileSelection.companionsTitle, isOn: $draft.sidecars)
                    if draft.nested { Toggle("Keep subfolders", isOn: $draft.keepSubfolders) }
                    Toggle("Save as server template", isOn: $draft.saveTemplate)
                    Toggle("Open destination in Contact Sheet", isOn: Binding(
                        get: { draft.options.completion == .open },
                        set: { draft.options.completion = $0 ? .open : .none }))
                    if draft.options.completion == .open {
                        Text("Leaving this folder clears its Undo history.")
                            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label(RemoteFileJobKind.copy.title, systemImage: "server.rack").font(.title2.bold())
                Spacer()
                templates
            }
            ServerDestinationBrowser(draft: draft, height: 112)
            options
            Divider()
            let issue = draft.problem
            let destination = draft.path + ((try? draft.folderName()).map { [$0] } ?? [])
            if let issue {
                Text(issue).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            } else {
                Text("/" + destination.joined(separator: "/")).lineLimit(1).truncationMode(.middle)
                    .foregroundStyle(.secondary).help("/" + destination.joined(separator: "/"))
            }
            HStack {
                let count = draft.count(draft.choice)
                Text(count == 1 ? "1 photo" : "\(count) photos").foregroundStyle(.secondary)
                Spacer()
                Button("Cancel") { draft.server.workspace?.serverCopyDraft = nil }.keyboardShortcut(.cancelAction)
                Button("Copy") { _ = draft.submit() }.keyboardShortcut(.defaultAction)
                    .disabled(issue != nil || draft.parent?.path != draft.path)
            }
        }
        .padding(22)
        .frame(width: 488)
        .modifier(ReviewWindowSurface(panel: true))
    }
}

struct ServerDestinationBrowser<Draft: ServerDestination>: View {
    @Bindable var draft: Draft
    @Environment(\.reviewPalette) private var palette
    let height: CGFloat

    private var folder: some View {
        HStack(spacing: 6) {
            Menu {
                ForEach((0...draft.path.count).dropFirst(draft.server.basePath.count).reversed(), id: \.self) { depth in
                    let ancestor = Array(draft.path.prefix(depth))
                    Button("/" + ancestor.joined(separator: "/")) { draft.path = ancestor }
                }
            } label: {
                Label("/" + draft.path.joined(separator: "/"), systemImage: "folder")
                    .lineLimit(1).truncationMode(.middle)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityLabel("Parent folder")
            Button {
                draft.path.removeLast()
            } label: {
                Image(systemName: "arrow.up")
            }
            .disabled(draft.path.count <= draft.server.basePath.count)
            .help("Up one folder")
        }
    }

    @ViewBuilder
    private var browser: some View {
        if let parent = draft.parent, parent.path == draft.path {
            if parent.children.isEmpty {
                Text("No subfolders").foregroundStyle(.secondary)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(parent.children, id: \.self) { name in
                            Button { draft.path.append(name) } label: {
                                HStack {
                                    Image(systemName: "folder.fill").foregroundStyle(Color.accentColor)
                                    Text(verbatim: name).lineLimit(1).truncationMode(.middle)
                                    Spacer()
                                    Image(systemName: "chevron.right").foregroundStyle(.secondary)
                                }
                                .padding(.horizontal, 10).frame(height: 28).contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(draft.excluded == draft.path + [name])
                        }
                    }
                }
                .id(parent.path)
            }
        } else if draft.issue != nil {
            Button("Try Again") { Task { await draft.browse(draft.path) } }
        } else {
            ProgressView().controlSize(.small)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(draft.server.shareName).font(.headline).lineLimit(1)
            folder
            browser.frame(maxWidth: .infinity).frame(height: height)
                .background(palette.input, in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(.separator))
        }
        .task(id: draft.path) {
            if draft.parent?.path != draft.path { await draft.browse(draft.path) }
        }
    }
}
