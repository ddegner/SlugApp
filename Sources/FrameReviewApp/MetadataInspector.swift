import AppKit
import Combine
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
    var coalescesBackgroundPresentation = false
    var onReordering: (Bool) -> Void = { _ in }
    @State private var presentation = ContactSheetInspectorPresentation()
    @FocusState private var focusedField: FieldFocus?
    @FocusState private var focusedIPTC: IPTCEditTarget?
    @FocusState private var focusedKeyword: Int?
    @State private var rememberedField: (focus: FieldFocus, responder: ObjectIdentifier?)?
    @State private var focusRestoration: FocusRestoration?
    @State private var isReordering = false
    @State private var configuredSection: InspectorSection?
    @State private var captureInfo: (request: CaptureRead, info: CaptureInfo)?

    var body: some View {
        let snapshot = deferredSnapshot ?? InspectorPresentationSnapshot(workspace: workspace, tab: tab)
        Group {
            if let capture = snapshot.capture {
                content(capture, snapshot: snapshot)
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
        .onAppear(perform: synchronizePresentation)
        .onDisappear {
            presentation.resumeLiveUpdates()
            if isReordering { onReordering(false) }
        }
        .onReceive(windowKeyChanges) { _ in synchronizePresentation() }
        .onChange(of: coalescesBackgroundPresentation ? tab.mode : nil) { _, _ in synchronizePresentation() }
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
            guard let field else { return }
            if coalescesBackgroundPresentation {
                guard let capture = snapshot.capture, field.captureID == capture.id,
                      field.tabID == tab.id, permitsEditing(capture) else { return }
            }
            track(field)
        }
        .onChange(of: focusedIPTC) { _, field in
            guard let field, let capture = snapshot.capture, permitsEditing(capture) else { return }
            track(fieldFocus(.iptc(field), in: capture))
        }
        .onChange(of: focusedKeyword) { _, row in
            guard let row, let capture = snapshot.capture, permitsEditing(capture) else { return }
            track(fieldFocus(.keyword(row), in: capture))
        }
        .onChange(of: snapshot.capture?.id) { _, id in
            if let focusRestoration, id != focusRestoration.target.captureID { self.focusRestoration = nil }
        }
        .onChange(of: tab.id) { _, _ in
            synchronizePresentation()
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

    private var windowKeyChanges: AnyPublisher<Notification, Never> {
        guard coalescesBackgroundPresentation else { return Empty().eraseToAnyPublisher() }
        let center = NotificationCenter.default
        return center.publisher(for: NSWindow.didBecomeKeyNotification)
            .merge(with: center.publisher(for: NSWindow.didResignKeyNotification))
            .eraseToAnyPublisher()
    }

    private func synchronizePresentation() {
        guard coalescesBackgroundPresentation else { return }
        if tab.mode == .preview, workspace.activeTab === tab, workspace.previewWindow?.isKeyWindow == true {
            presentation.deferUpdates(for: tab.id) { [workspace, tab] in
                guard tab.mode == .preview, workspace.activeTab === tab,
                      workspace.previewWindow?.isKeyWindow == true else { return nil }
                return InspectorPresentationSnapshot(workspace: workspace, tab: tab)
            }
        } else {
            presentation.resumeLiveUpdates()
        }
    }

    private var deferredSnapshot: InspectorPresentationSnapshot? { presentation.snapshot(for: tab.id) }

    private var displayedCapture: PhotoCapture? {
        if let snapshot = deferredSnapshot { return snapshot.capture }
        return tab.focused
    }

    private func displayedDraft(for capture: PhotoCapture) -> MetadataDraft? {
        if let snapshot = deferredSnapshot { return snapshot.capture == capture ? snapshot.draft : nil }
        return workspace.drafts[capture.id]
    }

    private func permitsEditing(_ capture: PhotoCapture) -> Bool {
        guard coalescesBackgroundPresentation else { return true }
        guard workspace.activeTab === tab else { return false }
        // Inspector popovers and controls can legitimately own the key window while committing.
        return presentation.permitsEditing(capture, current: tab.focused, in: tab.id)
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
        guard !isReordering, let source = displayedCapture?.primary else { return nil }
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

    private func content(_ capture: PhotoCapture, snapshot: InspectorPresentationSnapshot) -> some View {
        let mark = snapshot.mark
        let label = snapshot.label
        let rating = snapshot.rating
        let pending = snapshot.pending
        let draft = snapshot.draft
        let transferBlock = snapshot.transferBlock
        let writeProblem = snapshot.sidecarWriteProblem
        let writable = tab.canWrite && !capture.hasAmbiguousCompanions && transferBlock == nil
            && writeProblem == nil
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
                        metadataErrors(capture, draft: draft, pending: pending,
                                       error: snapshot.metadataError, writeProblem: writeProblem)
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
                                                            writable: writable, pending: pending,
                                                            ratingWritePending: snapshot.ratingWritePending)
                                        case .metadata:
                                            metadataFields(capture, camera: camera, draft: draft, readOnly: writeProblem != nil,
                                                           writable: writable, pending: pending,
                                                           error: snapshot.metadataError)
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
            saveFooter(capture, draft: draft, writable: writable, pending: pending, checkpointError: snapshot.checkpointError)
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
                Button("Batch Template…", systemImage: "doc.on.doc") {
                    guard permitsEditing(capture) else { return }
                    workspace.showTemplateEditor = true
                }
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
    private func metadataErrors(
        _ capture: PhotoCapture, draft: MetadataDraft?, pending: Bool, error: String?, writeProblem: String?
    ) -> some View {
        if let error = error ?? writeProblem {
            VStack(alignment: .leading, spacing: 4) {
                Label(error, systemImage: "exclamationmark.circle").font(.caption).foregroundStyle(.orange)
                HStack {
                    Button(draft?.isDirty == true ? "Discard Draft & Reload" : "Reload") {
                        guard permitsEditing(capture) else { return }
                        workspace.reloadMetadata(capture)
                    }
                    if writeProblem == nil, let draft, draft.isDirty, draft.source == capture.primary {
                        Button("Keep Draft") {
                            guard permitsEditing(capture), workspace.sidecarWriteProblem(for: capture) == nil else { return }
                            workspace.recheckMetadataVersion(capture)
                        }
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
        _ capture: PhotoCapture, mark: LocalMark, label: String, rating: Int, writable: Bool,
        pending: Bool, ratingWritePending: Bool
    ) -> some View {
        HStack(spacing: 6) {
            Button(mark.picked ? "Untag Frame" : "Tag Frame", systemImage: mark.picked ? "tag.fill" : "tag") {
                guard permitsEditing(capture) else { return }
                workspace.togglePick(surfaceMode: surfaceMode)
            }
            .labelStyle(.iconOnly)
            .help(mark.picked ? "Untag the focused frame (T)" : "Tag the focused frame (T)")
            InspectorLabelPicker(current: label) {
                guard permitsEditing(capture) else { return }
                workspace.setLabel($0, surfaceMode: surfaceMode)
            }
                .disabled(!writable || pending)
            HStack(spacing: 2) {
                ForEach(1...5, id: \.self) { number in
                    let filled = number <= rating
                    Button {
                        guard permitsEditing(capture) else { return }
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
            .disabled(!writable || (pending && !ratingWritePending))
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
        _ capture: PhotoCapture, camera: CaptureInfo, draft: MetadataDraft?, readOnly: Bool,
        writable: Bool, pending: Bool, error: String?
    ) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(layout.metadataFields) { field in
                if case .capture = field {
                    readout(field, camera: camera, metadata: nil)
                        .padding(.horizontal, Self.chromeInset)
                } else if readOnly, let draft {
                    readout(field, camera: camera, metadata: draft.value)
                        .padding(.horizontal, Self.chromeInset)
                } else if draft != nil {
                    metadataEditor(field, in: capture)
                        .disabled(!writable || pending)
                }
            }
            if draft == nil, !pending, error == nil {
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
            IPTCFieldsEditor(value: { displayedDraft(for: capture)?.value.iptc[$0] }, edit: { field, value in
                guard permitsEditing(capture) else { return }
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

    private func saveFooter(
        _ capture: PhotoCapture, draft: MetadataDraft?, writable: Bool, pending: Bool, checkpointError: String?
    ) -> some View {
        let canSave = writable && !pending && draft?.isDirty == true && draft?.source == capture.primary
        return HStack(spacing: 6) {
            Button("Save") {
                guard permitsEditing(capture) else { return }
                workspace.saveMetadata(capture, surfaceMode: surfaceMode)
            }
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
                if let error = checkpointError {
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
                get: { displayedDraft(for: capture)?.value.keywords ?? [] },
                set: { values in
                    guard permitsEditing(capture) else { return }
                    if let focusedKeyword { remember(fieldFocus(.keyword(focusedKeyword), in: capture)) }
                    workspace.updateMetadata(capture) { $0.keywords = values }
                }
            ), showsEmptyEntry: true, focus: $focusedKeyword, splitsKeywordsOnComma: true, addButtonInset: Self.chromeInset)
            .id(capture.id)
        }
    }

    private func edit(_ capture: PhotoCapture, _ field: Field, _ path: WritableKeyPath<XMPMetadata, String?>) -> Binding<String> {
        Binding(
            get: { displayedDraft(for: capture)?.value[keyPath: path] ?? "" },
            set: { value in
                guard permitsEditing(capture), let draft = workspace.drafts[capture.id],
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
        if let capture = displayedCapture {
            if let focusedIPTC { return fieldFocus(.iptc(focusedIPTC), in: capture) }
            if let focusedKeyword { return fieldFocus(.keyword(focusedKeyword), in: capture) }
        }
        return focusedField
    }

    private func saveAndNext(_ capture: PhotoCapture) {
        guard permitsEditing(capture) else { return }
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
        guard deferredSnapshot == nil, let request = focusRestoration, workspace.activeID == request.target.tabID,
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
        if coalescesBackgroundPresentation {
            guard let capture = displayedCapture, capture.id == request.target.captureID,
                  permitsEditing(capture) else { return false }
        }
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

struct InspectorDisclosureStyle: DisclosureGroupStyle {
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
    private enum DraftOrigin {
        case current, named(UUID), detached(String)
    }

    private enum TemplateToLoad {
        case blank
        case current(CaptionTemplate)
        case named(CaptionTemplatePreset)
        case file(CaptionTemplate, filename: String)

        var template: CaptionTemplate {
            switch self {
            case .blank: CaptionTemplate()
            case .current(let template), .file(let template, _): template
            case .named(let preset): preset.template
            }
        }

        var name: String {
            switch self {
            case .blank: "Blank Template"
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
    @State private var preparation: Task<Void, Never>?
    @State private var execution: BatchTemplateExecution?
    @State private var applyError: String?
    @State private var prompt: Prompt?
    @State private var filePanel: NSSavePanel?
    @State private var fileStatus: String?
    @State private var templateFieldsID = UUID()
    @MetadataTemplateLayoutPreference private var fieldLayout

    init(workspace: Workspace) {
        self.workspace = workspace
        _editing = State(initialValue: CaptionTemplateEditSession(saved: workspace.saved.template))
    }

    var body: some View {
        editor
            .padding(20)
            .frame(width: 570)
            .disabled(filePanel != nil)
            .interactiveDismissDisabled(editing.hasChanges || filePanel != nil || isApplying || result != nil)
            .onDisappear { preparation?.cancel() }
            .onChange(of: result?.isSuccessful) { _, successful in
                if successful == true { dismiss() }
            }
            .alert(prompt?.title ?? "", isPresented: Binding(
                get: { prompt != nil },
                set: { if !$0 { prompt = nil } }
            ), presenting: prompt) { prompt in
                promptActions(prompt)
            } message: { prompt in
                promptMessage(prompt)
            }
    }

    private var result: BatchTemplateResult? { execution?.result }
    private var isApplying: Bool { preparation != nil || (execution != nil && result == nil) }
    private var canEdit: Bool { !isApplying && result == nil }

    private var editor: some View {
        let selected = workspace.currentSelection.count
        let hidden = (workspace.activeTab?.selection.count ?? selected) - selected
        let patch = editing.draft.xmpPatch
        let validationError = editing.draft.validationError
        return VStack(alignment: .leading, spacing: 12) {
            MetadataTemplateHeader(title: "Batch Template", layout: $fieldLayout)
                .disabled(!canEdit)
            if hidden > 0 {
                Text("\(hidden) selected outside view")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            MetadataTemplateForm(template: $editing.draft, layout: fieldLayout)
                .id(templateFieldsID)
                .disabled(!canEdit)
            if let message = validationError?.localizedDescription ?? applyError {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
            if let result, !isApplying, !result.isSuccessful {
                BatchTemplateIssuesView(result: result)
            }
            Divider()
            HStack {
                savedTemplatesMenu
                    .disabled(!canEdit)
                MetadataTemplateApplySummary(template: editing.draft, layout: fieldLayout)
                    .disabled(isApplying)
                Spacer(minLength: 0)
                if isApplying {
                    applyProgress
                } else if filePanel != nil {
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
                if let result {
                    Button("Done") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                        .disabled(isApplying)
                    let count = result.retryableIDs.count
                    if count > 0 {
                        Button(frameAction("Retry", count: count)) { startApply(retrying: result) }
                            .buttonStyle(.borderedProminent)
                            .disabled(isApplying)
                    }
                } else {
                    Button("Close", action: close)
                        .keyboardShortcut(.cancelAction)
                        .disabled(isApplying)
                    Button(selected == 0 ? "Apply" : frameAction("Apply to", count: selected)) { startApply() }
                        .keyboardShortcut(.defaultAction)
                        .buttonStyle(.borderedProminent)
                        .disabled(isApplying || validationError != nil || patch == XMPPatch() || selected == 0)
                }
            }
        }
    }

    private func frameAction(_ action: String, count: Int) -> String {
        "\(action) \(count.formatted()) \(count == 1 ? "Frame" : "Frames")"
    }

    private var applyProgress: some View {
        HStack(spacing: 6) {
            if let execution, preparation == nil {
                let writing = execution.checked == execution.total
                ProgressView(value: Double(writing ? execution.processed : execution.checked), total: Double(execution.total))
                    .frame(width: 48)
                Text(writing ? "Applying…" : "Checking Files…")
            } else {
                ProgressView().controlSize(.small)
                Text("Checking Files…")
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    @ViewBuilder
    private func promptActions(_ prompt: Prompt) -> some View {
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
    }

    @ViewBuilder
    private func promptMessage(_ prompt: Prompt) -> some View {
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

    private var savedTemplatesMenu: some View {
        let presets = workspace.saved.namedCaptionTemplates
        let valid = editing.draft.validationError == nil
        return MetadataTemplateSelector(name: draftName, edited: editing.hasChanges) {
            Button("Blank Template") { requestLoad(.blank) }
            Button("Current Template") { requestLoad(.current(workspace.saved.template)) }
            ForEach(presets, id: \.id) { preset in
                Button(preset.name) { requestLoad(.named(preset)) }
            }
            Divider()
            Button("Save as Current", action: saveCurrentTemplate)
                .help("Save the default used by Batch Template, Copy Photos, and Ingest")
                .disabled(!editing.differs(from: workspace.saved.template) || !valid)
            Button("Save As…") {
                if case .named(let id) = draftOrigin {
                    templateName = presets.first { $0.id == id }?.name ?? ""
                } else {
                    templateName = ""
                }
                prompt = .saveNamed
            }
            .disabled(!valid || !editing.draft.hasStoredValues)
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
            Divider()
            Button("Open XMP…", systemImage: "folder", action: openTemplateFile)
                .help("Load a Photo Mechanic XMP template")
            Button("Export XMP…", systemImage: "square.and.arrow.up", action: exportTemplateFile)
                .help("Export a Photo Mechanic XMP template")
                .disabled(!editing.draft.hasContent)
        }
    }

    private var draftName: String {
        switch draftOrigin {
        case .current: "Current Template"
        case .named(let id): workspace.saved.captionTemplateName(id: id)
        case .detached(let name): name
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
            if case .named(let id) = draftOrigin, id == preset.id { draftOrigin = .detached(preset.name) }
            fileStatus = "Deleted \(preset.name)"
        } catch {
            reportNamedTemplateError("Could Not Delete Template", error)
        }
    }

    private func reportNamedTemplateError(_ title: String, _ error: any Error) {
        let message = error.localizedDescription
        Task { @MainActor in prompt = .error(title: title, message: message) }
    }

    private func startApply(retrying prior: BatchTemplateResult? = nil) {
        guard !isApplying else { return }
        applyError = nil
        let template = prior?.review.template ?? editing.draft
        preparation = Task {
            defer { preparation = nil }
            do {
                execution = try await workspace.startBatchTemplate(template, retrying: prior)
            } catch is CancellationError {
                // Dismissing the editor cancels checks before any write is accepted.
            } catch {
                applyError = error.localizedDescription
            }
        }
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
        guard editing.draft.hasContent else { return }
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
        case .blank:
            editing = CaptionTemplateEditSession(saved: CaptionTemplate())
            draftOrigin = .detached(target.name)
        case .current(let template):
            editing = CaptionTemplateEditSession(saved: template)
            draftOrigin = .current
        case .named(let preset):
            editing = CaptionTemplateEditSession(saved: preset.template)
            draftOrigin = .named(preset.id)
        case .file(let template, _):
            editing = CaptionTemplateEditSession(saved: template)
            draftOrigin = .detached(target.name)
        }
        templateFieldsID = UUID()
        fileStatus = nil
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
