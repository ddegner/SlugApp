import AppKit
import FrameReviewCore
import SwiftUI
import UniformTypeIdentifiers

struct MetadataInspector: View {
    private static let chromeInset: CGFloat = 8

    private enum Field: Hashable {
        case metadata(InspectorMetadataField)
        case keyword(Int)
        case iptc(IPTCEditTarget)

        var inspectorField: InspectorField {
            switch self {
            case .metadata(let field): .metadata(field)
            case .keyword: .metadata(.keywords)
            case .iptc(let target): .iptc(target.field)
            }
        }
    }

    private struct FieldFocus: Hashable {
        let tabID: UUID
        let captureID: String
        let field: Field
    }

    private struct FocusRestoration {
        let token = UUID()
        let source: FieldFocus
        var target: FieldFocus
        let window: ObjectIdentifier
        let responder: ObjectIdentifier?
        let searchWasVisible: Bool
    }

    private struct CaptureRead: Equatable {
        let source: PhotoFile
        let includeImageFacts: Bool

        func covers(_ request: Self) -> Bool {
            source == request.source && (includeImageFacts || !request.includeImageFacts)
        }
    }

    let workspace: Workspace
    let tab: ReviewTab
    var surfaceMode: ReviewMode? = nil
    var showsTemplate = true
    var onReordering: (Bool) -> Void = { _ in }
    @FocusState private var focusedField: FieldFocus?
    @FocusState private var focusedIPTC: IPTCEditTarget?
    @FocusState private var focusedKeyword: Int?
    @State private var rememberedField: (focus: FieldFocus, responder: ObjectIdentifier?)?
    @State private var focusRestoration: FocusRestoration?
    @State private var isReordering = false
    @State private var configuredSection: InspectorSection?
    @State private var captureInfo: (request: CaptureRead, info: CaptureInfo)?

    var body: some View {
        Group {
            if let capture = tab.focused {
                content(capture)
            } else {
                Text("Select a frame to see its metadata.")
                    .font(.callout).foregroundStyle(.secondary)
                    .padding(Self.chromeInset)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
        .sheet(item: $configuredSection) { section in
            InspectorFieldChooser(section: section, layout: layoutBinding)
        }
        .onChange(of: isReordering) { _, active in onReordering(active) }
        .onDisappear { if isReordering { onReordering(false) } }
        .task(id: captureInfoRequest, priority: .utility) {
            guard let request = captureInfoRequest, captureInfo?.request.covers(request) != true else { return }
            do { try await Task.sleep(for: .milliseconds(65)) } catch { return }
            let lease = tab.lease
            let info = await CaptureInfo.read(for: request.source.url, includeImageFacts: request.includeImageFacts)
            withExtendedLifetime(lease) {}
            guard !Task.isCancelled, captureInfoRequest == request else { return }
            captureInfo = (request, info)
        }
        .onChange(of: focusedField) { _, field in
            if let field { track(field) }
        }
        .onChange(of: focusedIPTC) { _, field in
            if let field, let capture = tab.focused { track(fieldFocus(.iptc(field), in: capture)) }
        }
        .onChange(of: focusedKeyword) { _, row in
            if let row, let capture = tab.focused { track(fieldFocus(.keyword(row), in: capture)) }
        }
        .onChange(of: tab.focus) { _, id in
            if let focusRestoration, id != focusRestoration.target.captureID { self.focusRestoration = nil }
        }
        .onChange(of: tab.id) { _, _ in
            focusRestoration = nil
            isReordering = false
            configuredSection = nil
        }
        .task(id: readyFocusRestoration?.token) {
            guard let request = readyFocusRestoration else { return }
            await Task.yield()
            guard !Task.isCancelled, readyFocusRestoration?.token == request.token else { return }
            focusRestoration = nil
            guard canRestoreFocus(request) else { return }
            switch request.target.field {
            case .iptc(let target):
                focusedIPTC = target
            case .keyword(let row):
                let count = workspace.drafts[request.target.captureID]?.value.keywords.count ?? 0
                focusedKeyword = min(row, max(0, count - 1))
            default:
                focusedField = request.target
            }
        }
    }

    private var layout: InspectorLayout { workspace.preferences.inspectorLayout ?? InspectorLayout() }

    private var layoutBinding: Binding<InspectorLayout> {
        Binding(get: { layout }, set: { value in
            guard value != layout else { return }
            workspace.preferences.inspectorLayout = value
            workspace.savePreferences()
        })
    }

    private var captureInfoRequest: CaptureRead? {
        guard !isReordering, let source = tab.focused?.primary else { return nil }
        var fields = layout.expanded.contains(.photoInfo) ? layout.photoInfoFields : layout.summaryFields
        if layout.expanded.contains(.metadata) { fields += layout.metadataFields }
        let requested = fields.compactMap { field -> CaptureInfoField? in
            if case .capture(let fact) = field { return fact }
            return nil
        }
        guard !requested.isEmpty else { return nil }
        let includeImageFacts = requested.contains { field in
            field != .captureDate && field != .captureTime && field != .fileSize
        }
        return CaptureRead(source: source, includeImageFacts: includeImageFacts)
    }

    private func content(_ capture: PhotoCapture) -> some View {
        let id = capture.id
        let mark = workspace.saved.marks[id] ?? LocalMark()
        let label = workspace.portableLabels[id] ?? (mark.label == .none ? "" : mark.label.title)
        let rating = workspace.requestedRatings[id]?.number ?? workspace.ratings[id] ?? 0
        let pending = workspace.metadataPending.contains(id)
        let draft = workspace.drafts[id]
        let transferBlock = workspace.transferBlock(for: capture)
        let writable = tab.canWrite && !capture.hasAmbiguousCompanions && transferBlock == nil
        let camera = captureInfo?.request.source == capture.primary ? captureInfo?.info ?? .empty : .empty

        return VStack(spacing: 0) {
            header(capture)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if isReordering {
                        reorderRows
                    } else {
                        frameWarnings(capture, transferBlock: transferBlock)
                        metadataErrors(capture, draft: draft, pending: pending)
                        InspectorHistogramProvider(
                            capture: capture, media: workspace.media, lease: tab.lease,
                            preferPairedJPEG: workspace.preferences.preferPairedJPEG
                        ) { histogram in
                            VStack(alignment: .leading, spacing: 0) {
                                ForEach(layout.order) { section in
                                    InspectorSectionRow(section: section, isExpanded: expanded(section),
                                                        configure: configureAction(section)) {
                                        sectionSummary(section, mark: mark, label: label, rating: rating,
                                                       camera: camera, draft: draft, histogram: histogram)
                                    } content: {
                                        switch section {
                                        case .photoInfo:
                                            photoInfo(camera, metadata: draft?.value)
                                        case .marks:
                                            markingControls(capture, mark: mark, label: label, rating: rating,
                                                            writable: writable, pending: pending)
                                        case .metadata:
                                            metadataFields(capture, camera: camera, draft: draft,
                                                           writable: writable, pending: pending)
                                        case .histogram:
                                            InspectorHistogramGraph(state: histogram, compact: false)
                                                .padding(.horizontal, Self.chromeInset)
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            saveFooter(capture, draft: draft, writable: writable, pending: pending)
        }
    }

    private func header(_ capture: PhotoCapture) -> some View {
        HStack(spacing: 6) {
            Text(capture.filename)
                .font(.callout.weight(.semibold))
                .lineLimit(1)
                .truncationMode(.middle)
                .help(capture.primary.url.path)
                .accessibilityIdentifier("inspector-filename")
            Spacer(minLength: 2)
            if showsTemplate && !isReordering {
                Button("Batch Template…", systemImage: "doc.on.doc") { workspace.showTemplateEditor = true }
                    .labelStyle(.iconOnly)
                    .disabled(!tab.canWrite)
                    .help("Open a caption template for selected frames in view")
            }
            InspectorEditButton(title: isReordering ? "Finish Reordering Sections" : "Reorder Sections", isDone: isReordering) {
                isReordering.toggle()
                if isReordering { focusRestoration = nil }
            }
            .accessibilityIdentifier("inspector-reorder")
        }
        .controlSize(.small)
        .padding(.horizontal, Self.chromeInset)
        .frame(minHeight: 32)
    }

    @ViewBuilder
    private func frameWarnings(_ capture: PhotoCapture, transferBlock: String?) -> some View {
        if capture.isPair || capture.hasAmbiguousCompanions || transferBlock != nil {
            VStack(alignment: .leading, spacing: 5) {
                if capture.isPair {
                    Text("One capture · shared XMP").foregroundStyle(.secondary)
                }
                if capture.hasAmbiguousCompanions {
                    Label("Conflicting companion filenames", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                }
                if let transferBlock { Text(transferBlock).foregroundStyle(.secondary) }
            }
            .font(.caption)
            .padding(Self.chromeInset)
        }
    }

    @ViewBuilder
    private func metadataErrors(_ capture: PhotoCapture, draft: MetadataDraft?, pending: Bool) -> some View {
        if let error = workspace.metadataErrors[capture.id] {
            VStack(alignment: .leading, spacing: 4) {
                Label(error, systemImage: "exclamationmark.circle").font(.caption).foregroundStyle(.orange)
                HStack {
                    Button(draft?.isDirty == true ? "Discard Draft & Reload" : "Reload") { workspace.reloadMetadata(capture) }
                    if let draft, draft.isDirty, draft.source == capture.primary {
                        Button("Keep Draft") { workspace.recheckMetadataVersion(capture) }
                            .help("Reload the sidecar and retain only your edits as a new draft")
                    }
                }
                .controlSize(.small)
                .disabled(pending)
            }
            .padding(Self.chromeInset)
        }
    }

    private func expanded(_ section: InspectorSection) -> Binding<Bool> {
        Binding(get: { layout.expanded.contains(section) }, set: { isExpanded in
            layoutBinding.wrappedValue.setExpanded(isExpanded, section: section)
        })
    }

    private func configureAction(_ section: InspectorSection) -> (() -> Void)? {
        guard section.hasFieldPicker else { return nil }
        return { configuredSection = section }
    }

    private var reorderRows: some View {
        VStack(spacing: 0) {
            ForEach(layout.order) { section in
                VStack(spacing: 0) {
                    HStack(spacing: 8) {
                        Image(systemName: "line.3.horizontal")
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                        Text(section.title).font(.callout.weight(.semibold))
                        Spacer()
                        Button("Move \(section.title) Up", systemImage: "chevron.up") {
                            layoutBinding.wrappedValue.step(section, by: -1)
                        }
                        .disabled(layout.order.first == section)
                        .help("Move \(section.title) up")
                        Button("Move \(section.title) Down", systemImage: "chevron.down") {
                            layoutBinding.wrappedValue.step(section, by: 1)
                        }
                        .disabled(layout.order.last == section)
                        .help("Move \(section.title) down")
                    }
                    .controlSize(.small)
                    .labelStyle(.iconOnly)
                    .padding(.horizontal, Self.chromeInset)
                    .frame(minHeight: 29)
                    Divider()
                }
                .contentShape(Rectangle())
            }
            .reorderable()
        }
        .reorderContainer(for: InspectorSection.self) { difference in
            switch difference.destination.position {
            case .before(let target):
                layoutBinding.wrappedValue.move(difference.sources, before: target)
            case .end:
                layoutBinding.wrappedValue.move(difference.sources, before: nil)
            }
        }
    }

    @ViewBuilder
    private func sectionSummary(
        _ section: InspectorSection, mark: LocalMark, label: String, rating: Int,
        camera: CaptureInfo, draft: MetadataDraft?, histogram: InspectorHistogramState
    ) -> some View {
        switch section {
        case .photoInfo:
            Text(layout.summary(captureInfo: camera, metadata: draft?.value))
                .lineLimit(2)
                .multilineTextAlignment(.trailing)
                .monospacedDigit()
        case .marks:
            HStack(spacing: 5) {
                if rating > 0 { Label("\(rating)", systemImage: "star.fill") }
                if rating < 0 { Text("Rejected") }
                if mark.picked { Text("Tagged") }
                if let color = LocalLabel.swatchColor(for: label) {
                    InspectorSwatch(color: color, size: 8)
                        .accessibilityLabel("\(label) color label")
                }
            }
        case .metadata:
            if draft?.isDirty == true { Text("Draft") }
        case .histogram:
            InspectorHistogramGraph(state: histogram, compact: true)
        }
    }

    private func markingControls(
        _ capture: PhotoCapture, mark: LocalMark, label: String, rating: Int, writable: Bool, pending: Bool
    ) -> some View {
        HStack(spacing: 6) {
            Button(mark.picked ? "Untag Frame" : "Tag Frame", systemImage: mark.picked ? "tag.fill" : "tag") {
                workspace.togglePick(surfaceMode: surfaceMode)
            }
            .labelStyle(.iconOnly)
            .help(mark.picked ? "Untag the focused frame (T)" : "Tag the focused frame (T)")
            InspectorLabelPicker(current: label) { workspace.setLabel($0, surfaceMode: surfaceMode) }
                .disabled(!writable || pending)
            HStack(spacing: 2) {
                ForEach(1...5, id: \.self) { number in
                    let filled = number <= rating
                    Button {
                        workspace.toggleRating(number, surfaceMode: surfaceMode)
                    } label: {
                        Image(systemName: filled ? "star.fill" : "star")
                            .foregroundStyle(filled ? Color.accentColor : Color.secondary)
                            .frame(width: 22, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("\(number) star\(number == 1 ? "" : "s")")
                    .accessibilityAddTraits(number == rating ? .isSelected : [])
                    .help(number == rating ? "Remove this rating (0)" : "Set the focused frame’s rating (\(number))")
                }
            }
            .disabled(!writable || (pending && !workspace.isRatingWritePending(capture.id)))
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Star rating")
        }
        .controlSize(.small)
        .padding(.horizontal, Self.chromeInset)
    }

    private func photoInfo(_ camera: CaptureInfo, metadata: XMPMetadata?) -> some View {
        let rows = layout.photoInfoFields.reduce(into: [[InspectorField]]()) { rows, field in
            if !field.needsFullWidth, let row = rows.last, row.count == 1, row.first?.needsFullWidth == false {
                rows[rows.count - 1].append(field)
            } else {
                rows.append([field])
            }
        }
        return VStack(alignment: .leading, spacing: 3) {
            ForEach(rows, id: \.self) { row in
                HStack(alignment: .top, spacing: 10) {
                    ForEach(row) { field in
                        readout(field, camera: camera, metadata: metadata)
                    }
                    if row.count == 1 && row[0].needsFullWidth == false {
                        Spacer().frame(maxWidth: .infinity)
                    }
                }
            }
        }
        .padding(.horizontal, Self.chromeInset)
    }

    private func readout(_ field: InspectorField, camera: CaptureInfo, metadata: XMPMetadata?) -> some View {
        let value = field.value(captureInfo: camera, metadata: metadata)
        let display = value.flatMap { $0.isEmpty ? nil : $0 } ?? "—"
        return VStack(alignment: .leading, spacing: 1) {
            Text(field.title).font(.caption).foregroundStyle(.secondary)
            Text(display)
                .font(.callout)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(field.title)
        .accessibilityValue(display)
    }

    @ViewBuilder
    private func metadataFields(
        _ capture: PhotoCapture, camera: CaptureInfo, draft: MetadataDraft?, writable: Bool, pending: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(layout.metadataFields) { field in
                if case .capture = field {
                    readout(field, camera: camera, metadata: nil)
                        .padding(.horizontal, Self.chromeInset)
                } else if draft != nil {
                    metadataEditor(field, in: capture)
                        .disabled(!writable || pending)
                }
            }
            if draft == nil, !pending, workspace.metadataErrors[capture.id] == nil {
                ProgressView().controlSize(.small).accessibilityLabel("Reading metadata")
                    .padding(.horizontal, Self.chromeInset)
            }
        }
    }

    @ViewBuilder
    private func metadataEditor(_ field: InspectorField, in capture: PhotoCapture) -> some View {
        switch field {
        case .metadata(.caption):
            caption(in: capture)
        case .metadata(.keywords):
            keywords(in: capture)
        case .metadata(let metadataField):
            if let path = metadataField.textPath {
                textField(metadataField, in: capture, binding: edit(capture, .metadata(metadataField), path))
            }
        case .iptc(let iptc):
            IPTCFieldsEditor(value: { workspace.drafts[capture.id]?.value.iptc[$0] }, edit: { field, value in
                workspace.updateMetadata(capture) { $0.iptc[field] = value }
            }, focus: $focusedIPTC, captureID: capture.id, labelInset: Self.chromeInset, visibleField: iptc)
            .disclosureGroupStyle(InspectorDisclosureStyle(labelInset: Self.chromeInset))
        case .capture:
            EmptyView()
        }
    }

    private func caption(in capture: PhotoCapture) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("Caption").font(.caption.weight(.semibold))
                .padding(.horizontal, Self.chromeInset)
            TextEditor(text: edit(capture, .metadata(.caption), \.caption))
                .font(.body)
                .scrollContentBackground(.hidden)
                .frame(maxWidth: .infinity, minHeight: 50, idealHeight: 54)
                .padding(3)
                .background(.background, in: RoundedRectangle(cornerRadius: 6))
                .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(.quaternary) }
                .accessibilityLabel("Caption")
                .focused($focusedField, equals: fieldFocus(.metadata(.caption), in: capture))
        }
    }

    private func saveFooter(_ capture: PhotoCapture, draft: MetadataDraft?, writable: Bool, pending: Bool) -> some View {
        let canSave = writable && !pending && draft?.isDirty == true && draft?.source == capture.primary
        return HStack(spacing: 6) {
            Button("Save") { workspace.saveMetadata(capture, surfaceMode: surfaceMode) }
                .disabled(!canSave)
            Button("Save & Next") { saveAndNext(capture) }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(currentEditingField?.captureID == capture.id
                    ? KeyboardShortcut(.return, modifiers: .command) : nil)
                .help("Save and continue editing the same field (⌘↩)")
                .disabled(!canSave)
            Spacer(minLength: 0)
            if pending {
                ProgressView().controlSize(.small).accessibilityLabel("Saving XMP")
            } else if draft?.isDirty == true {
                if let error = workspace.draftCheckpointError {
                    Label("Draft error", systemImage: "exclamationmark.circle")
                        .font(.caption).foregroundStyle(.orange).help(error)
                } else {
                    Text("Local draft").font(.caption).foregroundStyle(.secondary)
                        .help("Save to write these edits to the XMP sidecar.")
                }
            } else if draft?.snapshot.version.exists == true {
                Text("XMP sidecar").font(.caption).foregroundStyle(.secondary)
            }
        }
        .controlSize(.small)
        .padding(.horizontal, Self.chromeInset)
        .padding(.vertical, 5)
    }

    private func keywords(in capture: PhotoCapture) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("Keywords").font(.caption.weight(.semibold))
                .padding(.horizontal, Self.chromeInset)
            IPTCListRows(entryName: "Keyword", prompt: "Separate keywords with commas", values: Binding(
                get: { workspace.drafts[capture.id]?.value.keywords ?? [] },
                set: { values in
                    if let focusedKeyword { remember(fieldFocus(.keyword(focusedKeyword), in: capture)) }
                    workspace.updateMetadata(capture) { $0.keywords = values }
                }
            ), showsEmptyEntry: true, focus: $focusedKeyword, splitsKeywordsOnComma: true, addButtonInset: Self.chromeInset)
            .id(capture.id)
        }
    }

    private func edit(_ capture: PhotoCapture, _ field: Field, _ path: WritableKeyPath<XMPMetadata, String?>) -> Binding<String> {
        Binding(
            get: { workspace.drafts[capture.id]?.value[keyPath: path] ?? "" },
            set: { value in
                guard let draft = workspace.drafts[capture.id],
                      (draft.value[keyPath: path] ?? "") != value else { return }
                remember(fieldFocus(field, in: capture))
                let original = draft.baseline[keyPath: path]
                workspace.updateMetadata(capture) { $0[keyPath: path] = value.isEmpty && original == nil ? nil : value }
            }
        )
    }

    private func textField(_ field: InspectorMetadataField, in capture: PhotoCapture, binding: Binding<String>) -> some View {
        let wraps = field == .headline || field == .copyright
        return VStack(alignment: .leading, spacing: 3) {
            Text(field.title).font(.caption.weight(.semibold))
                .padding(.horizontal, Self.chromeInset)
            TextField(field.title, text: binding, prompt: Text(""), axis: wraps ? .vertical : .horizontal)
                .lineLimit(wraps ? 1...3 : 1...1)
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityLabel(field.title)
                .focused($focusedField, equals: fieldFocus(.metadata(field), in: capture))
        }
    }

    private func fieldFocus(_ field: Field, in capture: PhotoCapture) -> FieldFocus {
        FieldFocus(tabID: tab.id, captureID: capture.id, field: field)
    }

    private func remember(_ field: FieldFocus) {
        rememberedField = (field, NSApp.keyWindow.flatMap(responderIdentity))
    }

    private func track(_ field: FieldFocus) {
        remember(field)
        if let focusRestoration, field != focusRestoration.source, field != focusRestoration.target {
            self.focusRestoration = nil
        }
    }

    private var currentEditingField: FieldFocus? {
        if let capture = tab.focused {
            if let focusedIPTC { return fieldFocus(.iptc(focusedIPTC), in: capture) }
            if let focusedKeyword { return fieldFocus(.keyword(focusedKeyword), in: capture) }
        }
        return focusedField
    }

    private func saveAndNext(_ capture: PhotoCapture) {
        let request = restorationRequest(for: capture)
        workspace.saveMetadata(capture, advance: true, surfaceMode: surfaceMode) { destination in
            guard let request, var restoration = focusRestoration, restoration.token == request.token else { return }
            restoration.target = FieldFocus(tabID: tab.id, captureID: destination, field: request.source.field)
            focusRestoration = restoration
        }
        if workspace.metadataPending.contains(capture.id) { focusRestoration = request }
    }

    private func restorationRequest(for capture: PhotoCapture) -> FocusRestoration? {
        guard let field = currentEditingField ?? rememberedField?.focus,
              field.tabID == tab.id, field.captureID == capture.id, let window = NSApp.keyWindow else { return nil }
        let responder = responderIdentity(window)
        if currentEditingField == nil, window.firstResponder is NSTextView, responder != rememberedField?.responder {
            return nil
        }
        return FocusRestoration(
            source: field, target: field, window: ObjectIdentifier(window),
            responder: responder, searchWasVisible: tab.showsFilenameFind
        )
    }

    private var readyFocusRestoration: FocusRestoration? {
        guard let request = focusRestoration, workspace.activeID == request.target.tabID,
              !isReordering, configuredSection == nil, layout.expanded.contains(.metadata),
              layout.metadataFields.contains(request.target.field.inspectorField),
              let capture = tab.focused, capture.id == request.target.captureID,
              !workspace.metadataPending.contains(request.source.captureID),
              !workspace.metadataPending.contains(capture.id), workspace.drafts[capture.id] != nil,
              workspace.canWriteMetadata(for: capture, in: tab) else { return nil }
        return request
    }

    private func canRestoreFocus(_ request: FocusRestoration) -> Bool {
        guard let window = NSApp.keyWindow, ObjectIdentifier(window) == request.window,
              workspace.permitsReviewInteraction(in: window),
              request.searchWasVisible || !tab.showsFilenameFind else { return false }
        if let field = currentEditingField, field != request.source, field != request.target { return false }
        if case .iptc(let target) = request.target.field, let row = target.row {
            guard case .records(let entries) = workspace.drafts[request.target.captureID]?.value.iptc[target.field],
                  entries.indices.contains(row) else { return false }
        }
        return window.firstResponder === window || window.firstResponder == nil
            || responderIdentity(window) == request.responder || currentEditingField == request.target
    }

    private func responderIdentity(_ window: NSWindow) -> ObjectIdentifier? {
        // The window's field editor can be shared by several text fields.
        if let editor = window.firstResponder as? NSTextView, editor.isFieldEditor, let owner = editor.delegate {
            return ObjectIdentifier(owner)
        }
        return window.firstResponder.map(ObjectIdentifier.init)
    }
}

private struct InspectorDisclosureStyle: DisclosureGroupStyle {
    let labelInset: CGFloat

    func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            DisclosureGroup(isExpanded: configuration.$isExpanded) {
                EmptyView()
            } label: {
                configuration.label
            }
            .disclosureGroupStyle(.automatic)
            .padding(.horizontal, labelInset)

            if configuration.isExpanded {
                configuration.content
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct TemplateEditor: View {
    private struct ApplicationScope {
        let tabID: UUID
        let captureIDs: Set<String>
        let template: CaptionTemplate
        let updateCurrentTemplate: Bool
    }

    private enum DraftOrigin {
        case current, named(UUID), detached

        var updatesCurrentTemplate: Bool {
            if case .current = self { return true }
            return false
        }
    }

    private enum TemplateToLoad {
        case current(CaptionTemplate)
        case named(CaptionTemplatePreset)
        case file(CaptionTemplate, filename: String)

        var template: CaptionTemplate {
            switch self {
            case .current(let template), .file(let template, _): template
            case .named(let preset): preset.template
            }
        }

        var name: String {
            switch self {
            case .current: "Current Template"
            case .named(let preset): preset.name
            case .file(_, let filename): filename
            }
        }
    }

    private enum Prompt {
        case replaceDraft(TemplateToLoad)
        case discardDraft
        case saveNamed
        case renameNamed(CaptionTemplatePreset)
        case deleteNamed(CaptionTemplatePreset)
        case error(title: String, message: String)

        var title: String {
            switch self {
            case .replaceDraft: "Replace Template Draft?"
            case .discardDraft: "Discard Template Changes?"
            case .saveNamed: "Save Named Template"
            case .renameNamed: "Rename Template"
            case .deleteNamed: "Delete Saved Template?"
            case .error(let title, _): title
            }
        }
    }

    @Bindable var workspace: Workspace
    @Environment(\.dismiss) private var dismiss
    @State private var editing: CaptionTemplateEditSession
    @State private var draftOrigin = DraftOrigin.current
    @State private var templateName = ""
    @State private var confirmation: ApplicationScope?
    @State private var prompt: Prompt?
    @State private var filePanel: NSSavePanel?
    @State private var fileStatus: String?
    @State private var templateFieldsID = UUID()

    init(workspace: Workspace) {
        self.workspace = workspace
        _editing = State(initialValue: CaptionTemplateEditSession(saved: workspace.saved.template))
    }

    var body: some View {
        let selected = workspace.currentSelection.count
        let hidden = (workspace.activeTab?.selection.count ?? selected) - selected
        let patch = editing.draft.xmpPatch
        let summary = CaptionTemplateSummary(patch)
        let validationError = editing.draft.validationError
        let valid = validationError == nil
        VStack(alignment: .leading, spacing: 12) {
            Text("Batch Template").font(.title2.bold())
            Text("Choose what to change on the selected frames in view.")
                .foregroundStyle(.secondary)
            if hidden > 0 {
                Text("\(hidden) selected outside view")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            HStack {
                savedTemplatesMenu
                Button("Open XMP…", systemImage: "folder", action: openTemplateFile)
                    .help("Load a Photo Mechanic XMP template into the form")
                Button("Export XMP…", systemImage: "square.and.arrow.up", action: exportTemplateFile)
                    .help("Export the form as a Photo Mechanic XMP template")
                    .disabled(!valid)
                if filePanel != nil {
                    ProgressView().controlSize(.small)
                        .accessibilityLabel("Template file operation")
                } else if let fileStatus {
                    Text(fileStatus)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(fileStatus)
                }
                Spacer()
            }
            Form {
                Group {
                    CaptionTemplateFields(template: $editing.draft, showsPhotoMechanicExportRules: true)
                    TemplateReviewMarks(template: $editing.draft, activeOperations: summary.reviewMarkCount)
                    IPTCTemplateFields(template: $editing.draft, activeOperations: summary.moreIPTCCount)
                }
                .id(templateFieldsID)
            }
            if case .invalidTemplateVariables(let message)? = validationError {
                Text(verbatim: message)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
            Divider()
            HStack {
                Button("Close", action: close)
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("Save as Current", action: saveCurrentTemplate)
                    .help("Save the template used by default in Batch Template, Copy Photos, and Ingest")
                    .disabled(!editing.differs(from: workspace.saved.template) || !valid)
                Button("Apply to \(selected) \(selected == 1 ? "Frame" : "Frames")") {
                    guard let tab = workspace.activeTab else { return }
                    let captureIDs = Set(workspace.currentSelection.map(\.id))
                    guard !captureIDs.isEmpty else { return }
                    confirmation = ApplicationScope(tabID: tab.id, captureIDs: captureIDs, template: editing.draft,
                                                    updateCurrentTemplate: draftOrigin.updatesCurrentTemplate)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!valid || patch == XMPPatch() || selected == 0)
            }
        }
        .padding(20)
        .frame(width: 490)
        .disabled(filePanel != nil)
        .interactiveDismissDisabled(editing.hasChanges || filePanel != nil)
        .confirmationDialog(
            "Apply Batch Template?", isPresented: Binding(
                get: { confirmation != nil },
                set: { if !$0 { confirmation = nil } }
            ), titleVisibility: .visible, presenting: confirmation
        ) { scope in
            Button("Apply Template") {
                applyTemplate(in: scope)
            }
        } message: { scope in
            let count = scope.captureIDs.count
            let selection = "Apply to \(count) selected \(count == 1 ? "frame" : "frames") in view."
            let details = CaptionTemplateSummary(scope.template.xmpPatch).confirmationDetails
            Text(verbatim: ([selection] + details).joined(separator: "\n\n"))
        }
        .alert(prompt?.title ?? "", isPresented: Binding(
            get: { prompt != nil },
            set: { if !$0 { prompt = nil } }
        ), presenting: prompt) { prompt in
            switch prompt {
            case .replaceDraft(let target):
                Button("Keep Editing", role: .cancel) {}
                Button("Load Template", role: .destructive) { stage(target) }
            case .discardDraft:
                Button("Keep Editing", role: .cancel) {}
                Button("Discard Changes", role: .destructive) {
                    editing.restoreSaved()
                    dismiss()
                }
            case .saveNamed:
                TextField("Template Name", text: $templateName)
                Button("Cancel", role: .cancel) {}
                Button(existingTemplateName ? "Replace" : "Save", action: saveNamedTemplate)
                    .disabled(trimmedTemplateName.isEmpty)
            case .renameNamed(let preset):
                TextField("Template Name", text: $templateName)
                Button("Cancel", role: .cancel) {}
                Button("Rename") { renameTemplate(preset) }
                    .disabled(trimmedTemplateName.isEmpty)
            case .deleteNamed(let preset):
                Button("Cancel", role: .cancel) {}
                Button("Delete Template", role: .destructive) { deleteTemplate(preset) }
            case .error:
                Button("OK", role: .cancel) {}
            }
        } message: { prompt in
            switch prompt {
            case .replaceDraft(let target):
                Text("Loading \(target.name) will replace the unsaved changes in this form.")
            case .discardDraft, .saveNamed, .renameNamed:
                EmptyView()
            case .deleteNamed(let preset):
                Text("Remove “\(preset.name)” from Saved Templates?")
            case .error(_, let message):
                Text(message)
            }
        }
    }

    private var savedTemplatesMenu: some View {
        let presets = workspace.saved.namedCaptionTemplates
        return Menu("Saved Templates") {
            Button("Load Current Template") { requestLoad(.current(workspace.saved.template)) }
            ForEach(presets, id: \.id) { preset in
                Button(preset.name) { requestLoad(.named(preset)) }
            }
            Divider()
            Button("Save As…") {
                if case .named(let id) = draftOrigin {
                    templateName = presets.first { $0.id == id }?.name ?? ""
                } else {
                    templateName = ""
                }
                prompt = .saveNamed
            }
            .disabled(editing.draft.validationError != nil || !editing.draft.hasContent)
            if !presets.isEmpty {
                Menu("Rename Template") {
                    ForEach(presets, id: \.id) { preset in
                        Button(preset.name) {
                            templateName = preset.name
                            prompt = .renameNamed(preset)
                        }
                    }
                }
                Menu("Delete Template") {
                    ForEach(presets, id: \.id) { preset in
                        Button(preset.name, role: .destructive) { prompt = .deleteNamed(preset) }
                    }
                }
            }
        }
    }

    private var trimmedTemplateName: String { templateName.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var existingTemplateName: Bool {
        workspace.saved.namedCaptionTemplates.contains {
            $0.name.caseInsensitiveCompare(trimmedTemplateName) == .orderedSame
        }
    }

    private func close() {
        if editing.hasChanges { prompt = .discardDraft }
        else { dismiss() }
    }

    private func saveCurrentTemplate() {
        guard editing.differs(from: workspace.saved.template), editing.draft.validationError == nil else { return }
        workspace.saved.template = editing.draft
        editing.didSave()
        draftOrigin = .current
        fileStatus = "Saved as Current Template"
        workspace.saveWorkspace()
    }

    private func saveNamedTemplate() {
        do {
            let preset = try workspace.saveNamedCaptionTemplate(editing.draft, named: trimmedTemplateName)
            editing.didSave()
            draftOrigin = .named(preset.id)
            fileStatus = "Saved \(preset.name)"
        } catch {
            reportNamedTemplateError("Could Not Save Template", error)
        }
    }

    private func renameTemplate(_ preset: CaptionTemplatePreset) {
        do {
            let renamed = try workspace.renameNamedCaptionTemplate(preset.id, to: trimmedTemplateName)
            fileStatus = "Renamed to \(renamed.name)"
        } catch {
            reportNamedTemplateError("Could Not Rename Template", error)
        }
    }

    private func deleteTemplate(_ preset: CaptionTemplatePreset) {
        do {
            try workspace.deleteNamedCaptionTemplate(preset.id)
            if case .named(let id) = draftOrigin, id == preset.id { draftOrigin = .detached }
            fileStatus = "Deleted \(preset.name)"
        } catch {
            reportNamedTemplateError("Could Not Delete Template", error)
        }
    }

    private func reportNamedTemplateError(_ title: String, _ error: any Error) {
        let message = error.localizedDescription
        Task { @MainActor in prompt = .error(title: title, message: message) }
    }

    private func applyTemplate(in scope: ApplicationScope) {
        let previousNotice = workspace.notice
        guard workspace.applyTemplate(expectedTabID: scope.tabID, expectedCaptureIDs: scope.captureIDs,
                                      stagedTemplate: scope.template, updateCurrentTemplate: scope.updateCurrentTemplate) else {
            let message = workspace.notice == previousNotice ? nil : workspace.notice
            if message != nil { workspace.notice = previousNotice }
            prompt = .error(title: "Could Not Apply Template",
                            message: message ?? "Review the selected frames and check that they can be edited.")
            return
        }
        dismiss()
    }

    private func openTemplateFile() {
        let panel = NSOpenPanel()
        panel.title = "Open Photo Mechanic XMP Template"
        panel.prompt = "Open Template"
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        chooseFile(panel) { url in
            do {
                let patch = try await Task.detached(priority: .userInitiated) {
                    try Self.withFileAccess(to: url) { try PhotoMechanicTemplate.read(from: url) }
                }.value
                let template = try CaptionTemplate(importing: patch)
                requestLoad(.file(template, filename: url.lastPathComponent))
            } catch {
                prompt = .error(title: "Could Not Open Template", message: error.localizedDescription)
            }
        }
    }

    private func exportTemplateFile() {
        guard editing.draft.validationError == nil else { return }
        let data: Data
        do {
            data = try PhotoMechanicTemplate.encode(editing.draft.interchangePatch)
        } catch {
            prompt = .error(title: "Could Not Export Template", message: error.localizedDescription)
            return
        }
        let panel = NSSavePanel()
        panel.title = "Export Photo Mechanic XMP Template"
        panel.prompt = "Export Template"
        panel.nameFieldStringValue = "Caption Template"
        panel.canCreateDirectories = true
        chooseFile(panel) { url in
            do {
                try await Task.detached(priority: .userInitiated) {
                    try Self.withFileAccess(to: url) { try data.write(to: url, options: .atomic) }
                }.value
                fileStatus = "Exported \(url.lastPathComponent)"
            } catch {
                prompt = .error(title: "Could Not Export Template", message: error.localizedDescription)
            }
        }
    }

    private func requestLoad(_ target: TemplateToLoad) {
        if editing.hasChanges, editing.differs(from: target.template) {
            prompt = .replaceDraft(target)
        } else {
            stage(target)
        }
    }

    private func stage(_ target: TemplateToLoad) {
        switch target {
        case .current(let template):
            editing = CaptionTemplateEditSession(saved: template)
            draftOrigin = .current
        case .named(let preset):
            editing = CaptionTemplateEditSession(saved: preset.template)
            draftOrigin = .named(preset.id)
        case .file(let template, _):
            editing = CaptionTemplateEditSession(saved: workspace.saved.template)
            editing.draft = template
            draftOrigin = .current
        }
        templateFieldsID = UUID()
        fileStatus = "Loaded \(target.name)"
    }

    private func chooseFile(_ panel: NSSavePanel, onChoice: @escaping @MainActor (URL) async -> Void) {
        guard filePanel == nil else { return }
        panel.allowedContentTypes = [UTType(filenameExtension: "xmp") ?? .data]
        filePanel = panel
        panel.begin { [weak panel] response in
            MainActor.assumeIsolated {
                guard response == .OK, let url = panel?.url else {
                    filePanel = nil
                    return
                }
                Task {
                    await onChoice(url)
                    filePanel = nil
                }
            }
        }
    }

    private nonisolated static func withFileAccess<Value>(to url: URL, operation: () throws -> Value) rethrows -> Value {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        return try operation()
    }
}

struct CaptionTemplateFields: View {
    @Binding var template: CaptionTemplate
    var showsPhotoMechanicExportRules = false

    var body: some View {
        ForEach(CaptionTemplateField.allCases) { field in
            let action = template.action(for: field)
            if field == .keywords {
                keywordFields(action: action)
                hierarchyFields
                if showsPhotoMechanicExportRules, needsBothKeywordActions(flat: action) {
                    Text("Photo Mechanic XMP export needs Replace or Clear for both keyword fields.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else {
                HStack(alignment: .firstTextBaseline) {
                    TextField(field.title, text: $template[dynamicMember: field.text], axis: field == .caption ? .vertical : .horizontal)
                        .lineLimit(field == .caption ? 2...4 : 1...1)
                        .disabled(action == .clear)
                        .accessibilityLabel(field.title)
                    actionMenu(field, action: action)
                }
            }
            if field == .caption, action == .prefix || action == .append {
                Text("Include any spaces or line breaks you want between the captions.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func actionMenu(_ field: CaptionTemplateField, action: CaptionTemplateAction) -> some View {
        Menu {
            ForEach(field.actions, id: \.self) { choice in
                Button(choice.rawValue) { template.setAction(choice, for: field) }
            }
        } label: {
            Text(action.rawValue)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .accessibilityLabel("Template action for \(field.title)")
        .accessibilityValue(action.rawValue)
    }

    private func keywordFields(action: CaptionTemplateAction) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text("Keywords")
                Spacer()
                actionMenu(.keywords, action: action)
            }
            if action != .clear {
                IPTCListRows(entryName: "Keyword", values: Binding(
                    get: { template.keywords }, set: { template.setKeywords($0) }
                ), splitsKeywordsOnComma: true)
            }
        }
    }

    private var hierarchyFields: some View {
        let field = IPTCField.hierarchicalKeywords
        let action = template.iptcAction(for: field)
        return VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(field.title)
                Spacer()
                IPTCTemplateActionMenu(field: field, operation: action) {
                    template.setIPTCAction($0, for: field)
                }
            }
            if action != .clear {
                IPTCListRows(entryName: "Keyword Path", prompt: "Parent|Child", values: Binding(get: {
                    if case .list(let paths) = template.iptcValue(for: field) { return paths }
                    return []
                }, set: { template.editIPTC(field, value: .list($0)) }))
            }
        }
    }

    private func needsBothKeywordActions(flat: CaptionTemplateAction) -> Bool {
        let hierarchy = template.iptcAction(for: .hierarchicalKeywords)
        let flatReplaces = flat == .replace || flat == .clear
        let hierarchyReplaces = hierarchy == .set || hierarchy == .clear
        return flatReplaces != hierarchyReplaces
    }
}
