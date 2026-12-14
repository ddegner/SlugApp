import AppKit
import Combine
import FrameReviewCore
import SwiftUI
import UniformTypeIdentifiers

enum InspectorSelectionMark<Value: Equatable>: Equatable {
    case shared(Value)
    case mixed
    case loading

    init(_ values: some Sequence<Value?>) {
        var first: Value?
        var hasUnreadValue = false
        for value in values {
            guard let value else {
                hasUnreadValue = true
                continue
            }
            if let first, first != value {
                self = .mixed
                return
            }
            first = value
        }
        self = hasUnreadValue ? .loading : first.map(Self.shared) ?? .loading
    }

    var value: Value? {
        if case .shared(let value) = self { return value }
        return nil
    }

    func status(_ name: String) -> String? {
        switch self {
        case .shared: nil
        case .mixed: "Mixed \(name)"
        case .loading: "Reading \(name)"
        }
    }
}

private extension ReviewFieldIdentity {
    var inspectorField: InspectorField {
        switch self {
        case .metadata(let field): .metadata(field)
        case .iptc(let target): .iptc(target.field)
        }
    }
}

/// Keep live clipboard and shortcut eligibility independent of the deferred inspector content.
private struct InspectorShortcuts: View {
    let registration: () -> ReviewShortcutRegistration

    var body: some View {
        registration()
            .accessibilityHidden(true)
            .allowsHitTesting(false)
    }
}

struct MetadataInspector: View {
    private static let chromeInset: CGFloat = 8

    private struct FieldFocus: Hashable {
        let tabID: UUID
        let captureID: String
        let field: ReviewFieldIdentity
    }

    private struct KeywordEdit {
        let field: FieldFocus
        let source: PhotoFile
        let text: String
        let values: [String]
    }

    private struct FocusRestoration {
        let interaction = ReviewTrace.interaction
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

    private struct PhotoInfoValues: Equatable {
        var camera: CaptureInfo = .empty
        var metadata: XMPMetadata?
    }

    let workspace: Workspace
    let tab: ReviewTab
    var surfaceMode: ReviewMode? = nil
    var coalescesBackgroundPresentation = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.reviewPaneIsVisible) private var isPaneVisible
    @State private var presentation = ContactSheetInspectorPresentation()
    @FocusState private var focusedField: FieldFocus?
    @FocusState private var focusedIPTC: IPTCEditTarget?
    @FocusState private var focusedGroupField: InspectorField?
    @FocusState private var focusedGroupIPTC: IPTCEditTarget?
    @State private var revealsCaption = false
    @State private var keywordEdit: KeywordEdit?
    @State private var rememberedField: (focus: FieldFocus, responder: ObjectIdentifier?)?
    @State private var focusRestoration: FocusRestoration?
    @State private var sectionDrag = PaneDragController<InspectorSection>()
    @State private var configuredSection: InspectorSection?
    @State private var captureInfo: (request: CaptureRead, info: CaptureInfo)?
    @State private var previousDraft: MetadataDraft?
    @State private var previousPhotoInfo = PhotoInfoValues()

    var body: some View {
        let snapshot = deferredSnapshot ?? InspectorPresentationSnapshot(workspace: workspace, tab: tab)
        let scope = workspace.selectionMetadataScope
        let editingSelection = scope != nil
        let session = workspace.selectionMetadataSession(for: scope)
        let infoRequest = editingSelection ? nil : captureInfoRequest
        let currentPhotoInfo = editingSelection ? nil : readyPhotoInfo(snapshot, request: infoRequest)
        VStack(spacing: 0) {
            if let scope {
                if let session, session.scope == scope {
                    SelectionMetadataInspector(workspace: workspace, session: session, layout: layoutBinding,
                                               extendedMetadataExpanded: extendedMetadataExpanded,
                                               revealsCaption: revealsCaption,
                                               fieldFocus: $focusedGroupField, iptcFocus: $focusedGroupIPTC,
                                               marks: selectionMarks(scope)) {
                        configuredSection = .metadata
                    }
                }
            } else if let capture = snapshot.capture {
                content(capture, snapshot: snapshot, displayedInfo: currentPhotoInfo ?? previousPhotoInfo)
            }
        }
        .background {
            let acceptsShortcuts = isPaneVisible && (editingSelection
                ? focusedGroupField != nil || focusedGroupIPTC != nil
                : currentEditingField != nil)
            InspectorShortcuts {
                ReviewShortcutRegistration(
                    workspace: workspace, window: reviewWindow,
                    actions: metadataShortcutActions(snapshot, editingSelection: editingSelection, session: session),
                    acceptsTextEditingShortcuts: acceptsShortcuts
                )
            }
        }
        .sheet(item: $configuredSection) { section in
            InspectorFieldChooser(section: section, layout: layoutBinding)
                .modifier(ReviewWindowSurface())
        }
        .environment(\.reviewFocusCoordinator, workspace.focusCoordinator(for: reviewWindow))
        .onAppear(perform: synchronizePresentation)
        .task(id: isPaneVisible && editingSelection ? scope : nil) {
            if isPaneVisible { workspace.refreshSelectionMetadata() }
        }
        .task(id: isPaneVisible ? scope : nil, priority: .utility) {
            guard isPaneVisible, let scope, scope.tabID == tab.id,
                  scope.leaseID == ObjectIdentifier(tab.lease) else { return }
            let photos = scope.captureIDs.compactMap { tab.byID[$0] }
            await workspace.loadViewportReviewMarks(photos, in: tab)
        }
        .onChange(of: snapshot.availableDraft, initial: true) { _, draft in
            if let draft { previousDraft = draft }
        }
        .onChange(of: currentPhotoInfo, initial: true) { _, info in
            if let info { previousPhotoInfo = info }
        }
        .onChange(of: scope) { resetFieldFocus() }
        .onChange(of: workspace.captionFocusRequest?.token, initial: true) { _, _ in
            guard workspace.captionFocusRequest?.window == reviewWindow else { return }
            revealsCaption = true
        }
        .task(id: captionFocusReady) {
            guard let token = captionFocusReady else { return }
            await Task.yield()
            guard !Task.isCancelled, captionFocusReady == token, workspace.captionFocusRequest?.token == token,
                  NSApp.keyWindow === (reviewWindow == .contactSheet ? workspace.contactSheetWindow : workspace.previewWindow)
            else { return }
            if workspace.selectionMetadataScope != nil {
                focusedGroupField = .metadata(.caption)
            } else if let capture = displayedCapture {
                focusedField = fieldFocus(.metadata(.caption), in: capture)
            }
            workspace.captionFocusRequest = nil
        }
        .onChange(of: isPaneVisible) { _, visible in
            if !visible {
                resetFieldFocus()
                revealsCaption = false
                sectionDrag.cancel()
            }
            synchronizePresentation()
        }
        .onDisappear {
            if let field = currentEditingField {
                workspace.finishMetadataAutosave(for: field.captureID, in: field.tabID)
            }
            presentation.resumeLiveUpdates()
            sectionDrag.cancel()
        }
        .onReceive(windowKeyChanges) { _ in synchronizePresentation() }
        .onChange(of: coalescesBackgroundPresentation ? tab.mode : nil) { _, _ in synchronizePresentation() }
        .task(id: infoRequest, priority: .utility) {
            guard let request = infoRequest, captureInfo?.request.covers(request) != true else { return }
            do { try await Task.sleep(for: .milliseconds(65)) } catch { return }
            let lease = tab.lease
            let info = await CaptureInfo.read(for: request.source.url, includeImageFacts: request.includeImageFacts)
            withExtendedLifetime(lease) {}
            guard !Task.isCancelled, workspace.selectionMetadataScope == nil, captureInfoRequest == request else { return }
            captureInfo = (request, info)
        }
        .onChange(of: focusedField) { _, field in
            if field != keywordEdit?.field { keywordEdit = nil }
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
        .onChange(of: currentEditingField) { previous, _ in
            if let previous {
                workspace.finishMetadataAutosave(for: previous.captureID, in: previous.tabID)
            }
        }
        .onSubmit {
            if let field = currentEditingField {
                workspace.finishMetadataAutosave(for: field.captureID, in: field.tabID)
            }
        }
        .onChange(of: snapshot.capture?.id) { previous, id in
            if let previous { workspace.finishMetadataAutosave(for: previous, in: tab.id) }
            if keywordEdit?.field.captureID != id { keywordEdit = nil }
            sectionDrag.cancel()
            if let focusRestoration, id != focusRestoration.target.captureID { self.focusRestoration = nil }
        }
        .onChange(of: workspace.hasReviewModal || workspace.isQuitting || configuredSection != nil) { _, blocked in
            if blocked { sectionDrag.cancel() }
        }
        .onChange(of: tab.id) { _, _ in
            keywordEdit = nil
            previousDraft = nil
            previousPhotoInfo = PhotoInfoValues()
            revealsCaption = false
            synchronizePresentation()
            focusRestoration = nil
            sectionDrag.cancel()
            configuredSection = nil
        }
        .task(id: readyFocusRestoration?.token) {
            guard let request = readyFocusRestoration else { return }
            await Task.yield()
            guard !Task.isCancelled, readyFocusRestoration?.token == request.token else { return }
            focusRestoration = nil
            guard canRestoreFocus(request) else { return }
            ReviewTrace.record("metadata_focus_requested", id: request.interaction)
            switch request.target.field {
            case .iptc(let target):
                focusedIPTC = target
            default:
                focusedField = request.target
            }
        }
    }

    private var reviewWindow: ReviewWindow { surfaceMode == .grid ? .contactSheet : .preview }

    private func resetFieldFocus() {
        focusedField = nil
        focusedIPTC = nil
        focusedGroupField = nil
        focusedGroupIPTC = nil
        focusRestoration = nil
    }

    private var captionFocusReady: UUID? {
        guard isPaneVisible, revealsCaption, let request = workspace.captionFocusRequest,
              request.window == reviewWindow else { return nil }
        if workspace.selectionMetadataScope != nil {
            guard let session = workspace.selectionMetadataSession, !session.isLoading,
                  session.canEdit, tab.canWrite else { return nil }
        } else {
            guard let capture = displayedCapture, permitsEditing(capture),
                  workspace.inspectorDraft(for: capture) != nil,
                  workspace.canWriteMetadata(for: capture, in: tab), workspace.editorialPastes[capture.id] == nil else { return nil }
        }
        return request.token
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
        guard isPaneVisible else {
            presentation.resumeLiveUpdates()
            return
        }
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
        return tab.focused(in: surfaceMode ?? workspace.activeReviewMode)
    }

    private func displayedDraft(for capture: PhotoCapture) -> MetadataDraft? {
        if let snapshot = deferredSnapshot { return snapshot.capture == capture ? snapshot.availableDraft : nil }
        guard var draft = workspace.inspectorDraft(for: capture) else {
            return workspace.focusedMetadataRequest?.captureID == capture.id ? previousDraft : nil
        }
        if let paste = workspace.editorialPastes[capture.id] {
            draft.value = paste.preview(on: draft.value)
        }
        return draft
    }

    private func permitsEditing(_ capture: PhotoCapture) -> Bool {
        guard coalescesBackgroundPresentation else { return true }
        guard workspace.activeTab === tab, deferredSnapshot == nil else { return false }
        // Inspector popovers and controls can legitimately own the key window while committing.
        return presentation.permitsEditing(capture, current: tab.focused(in: surfaceMode ?? workspace.activeReviewMode), in: tab.id)
    }

    private func editableMetadataDraft(for capture: PhotoCapture) -> MetadataDraft? {
        guard deferredSnapshot == nil, let current = workspace.editableInspectorCapture(capture, in: tab) else { return nil }
        return workspace.inspectorDraft(for: current)
    }

    private var layout: InspectorLayout {
        var layout = workspace.preferences.inspectorLayout ?? InspectorLayout()
        if revealsCaption {
            layout.setShown(true, field: .metadata(.caption), section: .metadata)
            layout.setExpanded(true, section: .metadata)
        }
        return layout
    }

    private var layoutBinding: Binding<InspectorLayout> {
        Binding(get: { workspace.preferences.inspectorLayout ?? InspectorLayout() }, set: { value in
            guard value != workspace.preferences.inspectorLayout else { return }
            revealsCaption = false
            workspace.preferences.inspectorLayout = value
            workspace.savePreferences()
        })
    }

    private var captureInfoRequest: CaptureRead? {
        guard isPaneVisible, let source = displayedCapture?.primary else { return nil }
        var fields = layout.expanded.contains(.photoInfo) ? layout.photoInfoFields : layout.summaryFields
        if layout.expanded.contains(.metadata) { fields += visibleMetadataFields }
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

    private func readyPhotoInfo(_ snapshot: InspectorPresentationSnapshot, request: CaptureRead?) -> PhotoInfoValues? {
        guard snapshot.capture != nil, !snapshot.isLoadingDraft else { return nil }
        if let request {
            guard let captureInfo, captureInfo.request.covers(request) else { return nil }
            return PhotoInfoValues(camera: captureInfo.info, metadata: snapshot.availableDraft?.value)
        }
        return PhotoInfoValues(metadata: snapshot.availableDraft?.value)
    }

    private func content(
        _ capture: PhotoCapture, snapshot: InspectorPresentationSnapshot, displayedInfo: PhotoInfoValues
    ) -> some View {
        let mark = snapshot.mark
        let label = snapshot.label
        let rating = snapshot.rating
        let pending = snapshot.pending
        let autosaving = deferredSnapshot == nil && workspace.hasScheduledMetadataAutosave(for: capture)
        let draft = snapshot.draft
        let availableDraft = snapshot.availableDraft
        let paste = workspace.editorialPastes[capture.id]
        let transferBlock = snapshot.transferBlock
        let writeProblem = snapshot.sidecarWriteProblem
        let writable = tab.canWrite && !capture.hasAmbiguousCompanions && transferBlock == nil
            && writeProblem == nil
        let camera = displayedInfo.camera
        let order = layout.order
        let canReorder = deferredSnapshot == nil && permitsSectionMove(for: capture)

        return VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    frameWarnings(capture, transferBlock: transferBlock)
                    metadataErrors(capture, draft: draft, pending: pending,
                                   error: snapshot.metadataError, writeProblem: writeProblem)
                    if let paste {
                        EditorialPasteBanner(source: paste.clipboard.sourceName) {
                            workspace.discardEditorialPaste(for: capture)
                        }
                        .padding(Self.chromeInset)
                        .disabled(pending)
                    }
                    InspectorHistogramProvider(
                        capture: capture, media: workspace.media, lease: tab.lease,
                        preferPairedJPEG: workspace.preferences.preferPairedJPEG
                    ) { histogram in
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(order) { section in
                                InspectorSectionRow(
                                    section: section, isExpanded: expanded(section),
                                    configure: configureAction(section),
                                    allowsDisclosure: !workspace.hasReviewModal && !workspace.isQuitting,
                                    reorder: sectionReordering(section, for: capture, order: order, enabled: canReorder)
                                ) {
                                    sectionSummary(section, mark: mark, label: label, rating: rating,
                                                   info: displayedInfo, draft: availableDraft, histogram: histogram)
                                } content: {
                                    switch section {
                                    case .photoInfo:
                                        photoInfo(camera, metadata: displayedInfo.metadata)
                                    case .marks:
                                        markingControls(capture, mark: mark, label: label, rating: rating,
                                                        writable: writable, pending: pending,
                                                        reviewMarkWritePending: snapshot.reviewMarkWritePending)
                                    case .metadata:
                                        metadataFields(capture, camera: camera,
                                                       editable: writable && paste == nil
                                                           && snapshot.hasEditableDraft(autosaving: autosaving),
                                                       readOnlyValue: writeProblem == nil ? nil : availableDraft?.value)
                                    case .histogram:
                                        InspectorHistogramGraph(state: histogram, compact: false)
                                            .padding(.horizontal, Self.chromeInset)
                                    }
                                }
                            }
                        }
                    }
                    metadataActions(capture, snapshot: snapshot, writable: writable, autosaving: autosaving)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .paneDropContainer(sectionDrag)
        }
    }

    @ViewBuilder
    private func frameWarnings(_ capture: PhotoCapture, transferBlock: String?) -> some View {
        if capture.hasAmbiguousCompanions || transferBlock != nil {
            VStack(alignment: .leading, spacing: 5) {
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
                    if let interrupted = workspace.interruptedSidecarWrites[capture.id] {
                        Button("Check Result") { workspace.checkInterruptedSidecar(interrupted) }
                    }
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

    private func permitsSectionMove(for capture: PhotoCapture) -> Bool {
        !workspace.hasReviewModal && !workspace.isQuitting && configuredSection == nil
            && workspace.activeTab === tab && tab.focused(in: surfaceMode ?? workspace.activeReviewMode)?.id == capture.id && permitsEditing(capture)
    }

    private func sectionReordering(_ section: InspectorSection, for capture: PhotoCapture,
                                   order: [InspectorSection], enabled: Bool) -> PaneReordering<InspectorSection> {
        func step(_ offset: Int) {
            guard permitsSectionMove(for: capture) else { return }
            layoutBinding.wrappedValue.step(section, by: offset)
        }
        return PaneReordering(item: section, drag: sectionDrag, isEnabled: enabled,
                              moveUp: enabled && order.first != section ? { step(-1) } : nil,
                              moveDown: enabled && order.last != section ? { step(1) } : nil) { source, edge in
            moveSection(source, relativeTo: section, edge: edge, for: capture)
        }
    }

    private func moveSection(_ source: InspectorSection, relativeTo target: InspectorSection, edge: VerticalEdge,
                             for capture: PhotoCapture) {
        let order = layout.order
        guard permitsSectionMove(for: capture), source != target,
              let index = order.firstIndex(of: target) else { return }
        let insertion = edge == .top ? index : index + 1
        let before = order.indices.contains(insertion) ? order[insertion] : nil
        layoutBinding.wrappedValue.move([source], before: before)
    }

    @ViewBuilder
    private func sectionSummary(
        _ section: InspectorSection, mark: LocalMark, label: String, rating: Int,
        info: PhotoInfoValues, draft: MetadataDraft?, histogram: InspectorHistogramState
    ) -> some View {
        switch section {
        case .photoInfo:
            if !layout.summaryFields.isEmpty {
                let summary = layout.summary(captureInfo: info.camera, metadata: info.metadata)
                Text(summary.isEmpty ? " " : summary)
                    .lineLimit(2, reservesSpace: true)
                    .multilineTextAlignment(.trailing)
                    .monospacedDigit()
                    .accessibilityHidden(summary.isEmpty)
            }
        case .marks:
            marksSummary(rating: rating, label: label, tagged: mark.picked)
        case .metadata:
            if draft?.isDirty == true { Text("Draft") }
        case .histogram:
            InspectorHistogramGraph(state: histogram, compact: true)
        }
    }

    private func marksSummary(rating: Int?, label: String?, tagged: Bool, statuses: [String] = []) -> some View {
        HStack(spacing: 5) {
            if let rating, rating > 0 {
                HStack(spacing: 1) {
                    ForEach(0..<min(rating, 5), id: \.self) { _ in Image(systemName: "star.fill") }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(rating) stars")
            }
            if let rating, rating < 0 { Text("Rejected") }
            if let label, let color = LocalLabel.swatchColor(for: label) {
                InspectorSwatch(color: color, size: 8)
                    .accessibilityLabel("\(label) color label")
            }
            if tagged { Image(systemName: "tag.fill").accessibilityLabel("Tagged") }
            if !statuses.isEmpty {
                Text(statuses.contains(where: { $0.hasPrefix("Mixed") }) ? "Mixed" : "Reading")
                    .help(statuses.joined(separator: " · "))
                    .accessibilityLabel(statuses.joined(separator: ", "))
            }
        }
    }

    private func markingControls(
        _ capture: PhotoCapture, mark: LocalMark, label: String, rating: Int, writable: Bool,
        pending: Bool, reviewMarkWritePending: Bool
    ) -> some View {
        InspectorMarksSection(workspace: workspace, capture: capture, surfaceMode: surfaceMode,
            picked: mark.picked, label: label, rating: rating, writable: writable,
            pending: pending, reviewMarkWritePending: reviewMarkWritePending,
            permitsEditing: { permitsEditing(capture) })
    }

    private func selectionMarks(_ scope: SelectionMetadataScope) -> some View {
        let ids = scope.captureIDs
        let rating = InspectorSelectionMark(ids.lazy.map { workspace.requestedRating(for: $0) ?? workspace.marksStore.entry(for: $0).rating })
        let label = InspectorSelectionMark(ids.lazy.map { id -> String? in
            if let portable = workspace.marksStore.entry(for: id).portableLabel {
                guard let color = LocalLabel.matchingPortableLabel(portable) else { return portable }
                return color == .none ? "" : color.title
            }
            let local = workspace.marksStore.entry(for: id).localMark?.label ?? .none
            if local != .none { return local.title }
            return workspace.knownLabelIDs.contains(id) ? "" : nil
        })
        let tags = InspectorSelectionMark(ids.lazy.map { Optional(workspace.marksStore.entry(for: $0).localMark?.picked == true) })
        let statuses = [rating.status("ratings"), label.status("colors"), tags.status("tags")].compactMap { $0 }
        let tagged = tags.value == true
        let isExpanded = expanded(.marks)
        return DisclosureGroup(isExpanded: isExpanded) {
            HStack(spacing: 6) {
                ReviewMarkTagButton(picked: tagged, isSelection: true, isMixed: tags == .mixed) {
                    guard workspace.selectionMetadataScope == scope else { return }
                    workspace.setPickedForSelection(!tagged, surfaceMode: surfaceMode)
                }
                InspectorLabelPicker(current: label.value ?? "", status: label.status("color labels")) {
                    guard workspace.selectionMetadataScope == scope else { return }
                    workspace.setLabel($0, surfaceMode: surfaceMode)
                }
                .disabled(!tab.canWrite)
                ReviewMarkRatingButtons(workspace: workspace, rating: rating.value ?? 0,
                                        status: rating.status("ratings"), isSelection: true) {
                    guard workspace.selectionMetadataScope == scope else { return }
                    workspace.toggleRating($0, surfaceMode: surfaceMode)
                }
                .disabled(!tab.canWrite)
            }
            .controlSize(.small)
            if !statuses.isEmpty {
                Text(statuses.joined(separator: " · "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        } label: {
            HStack(spacing: 4) {
                Text("Marks").font(SidebarTypography.sectionHeading)
                Spacer(minLength: 0)
                if !isExpanded.wrappedValue {
                    marksSummary(rating: rating.value, label: label.value, tagged: tagged, statuses: statuses)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .disclosureGroupStyle(InspectorDisclosureStyle(labelInset: 0, skipsHeaderFocus: true))
        .accessibilityIdentifier("inspector-selection-marks")
    }

    private func photoInfo(_ camera: CaptureInfo, metadata: XMPMetadata?) -> some View {
        InspectorFieldGrid(fields: layout.photoInfoFields, minimumColumnWidth: 100,
                           isEnabled: permitsFieldReordering,
                           move: { moveFields($0, before: $1, in: .photoInfo) }) { field, title in
            VStack(alignment: .leading, spacing: 1) {
                title.foregroundStyle(.secondary)
                readout(field, camera: camera, metadata: metadata)
            }
        }
        .padding(.horizontal, Self.chromeInset)
    }

    private func readout(_ field: InspectorField, camera: CaptureInfo, metadata: XMPMetadata?) -> some View {
        InspectorReadout(value: InspectorReadoutValue(field: field,
            text: field.value(captureInfo: camera, metadata: metadata)), showsTitle: false).equatable()
    }

    private var permitsFieldReordering: Bool {
        deferredSnapshot == nil && !workspace.hasReviewModal && !workspace.isQuitting && configuredSection == nil
    }

    private func moveFields(_ fields: [InspectorField], before target: InspectorField?, in collection: InspectorFieldCollection) {
        guard permitsFieldReordering else { return }
        layoutBinding.wrappedValue.moveFields(fields, before: target, in: collection)
    }

    private var extendedMetadataExpanded: Binding<Bool> {
        Binding(
            get: { workspace.extendedMetadataWindows.contains(reviewWindow) },
            set: { workspace.setExtendedMetadataExpanded($0, in: reviewWindow) }
        )
    }

    private var visibleMetadataFields: [InspectorField] {
        layout.visibleMetadataFields(includingExtended: extendedMetadataExpanded.wrappedValue)
    }

    private func metadataFields(
        _ capture: PhotoCapture, camera: CaptureInfo, editable: Bool, readOnlyValue: XMPMetadata?
    ) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            metadataGrid(capture, fields: layout.metadataFields, collection: .metadata,
                         camera: camera, editable: editable, readOnlyValue: readOnlyValue)
            InspectorExtendedMetadata(isExpanded: extendedMetadataExpanded) {
                metadataGrid(capture, fields: layout.extendedMetadataFields, collection: .extendedMetadata,
                             camera: camera, editable: editable, readOnlyValue: readOnlyValue)
            }
        }
        .padding(.horizontal, Self.chromeInset)
        .font(SidebarTypography.item)
        .environment(\.reviewMetadataFieldOrder, visibleMetadataFields)
    }

    private func metadataGrid(
        _ capture: PhotoCapture, fields: [InspectorField], collection: InspectorFieldCollection,
        camera: CaptureInfo, editable: Bool, readOnlyValue: XMPMetadata?
    ) -> some View {
        InspectorFieldGrid(fields: fields, isEnabled: permitsFieldReordering,
                           move: { moveFields($0, before: $1, in: collection) }) { field, title in
            VStack(alignment: .leading, spacing: 3) {
                title
                if case .capture = field {
                    readout(field, camera: camera, metadata: nil)
                } else {
                    // Keep the editor mounted while the focused photo's draft is being read.
                    let editor = metadataEditor(field, in: capture).disabled(!editable)
                    if let readOnlyValue,
                       let value = field.value(captureInfo: camera, metadata: readOnlyValue), !value.isEmpty {
                        editor.contextMenu {
                            Button("Copy \(field.title)", systemImage: "doc.on.doc") { ReviewPasteboard.copy(value) }
                        }
                    } else {
                        editor
                    }
                }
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
            IPTCFieldsEditor(value: {
                _ = workspace.draftStore.session(for: capture.id).field(for: .iptc($0)).value
                return displayedDraft(for: capture)?.value.iptc[$0]
            }, edit: { field, value in
                guard deferredSnapshot == nil else { return }
                workspace.updateInspectorMetadata(capture, in: tab, surfaceMode: surfaceMode) { $0.iptc[field] = value }
            }, focus: $focusedIPTC, captureID: capture.id, visibleField: iptc,
                             showsFieldTitle: false, reservesInputSpace: true, labelFont: SidebarTypography.item)
            .disclosureGroupStyle(InspectorDisclosureStyle(labelInset: 0, skipsHeaderFocus: true))
        case .capture:
            EmptyView()
        }
    }

    private func caption(in capture: PhotoCapture) -> some View {
        let caption = edit(capture, .metadata(.caption), \.caption)
        let focus = fieldFocus(.metadata(.caption), in: capture)
        return InspectorLongText("Caption", text: caption, isFocused: focusedField == focus)
            .focused($focusedField, equals: focus)
            .reviewMetadataFocus(.metadata(.caption), scope: capture.id, isFocused: focusedField == focus) {
                focusedIPTC = nil
                focusedField = focus
            }
    }

    @ViewBuilder
    private func metadataActions(
        _ capture: PhotoCapture, snapshot: InspectorPresentationSnapshot, writable: Bool, autosaving: Bool
    ) -> some View {
        let draft = snapshot.availableDraft
        let invalidKeywords = hasInvalidKeywords(capture, draft: draft)
        let paste = workspace.editorialPastes[capture.id]
        let canApply = writable && !snapshot.pending && !invalidKeywords && !autosaving
            && (draft?.isDirty == true || paste != nil)
        if canApply || invalidKeywords || (!autosaving && draft?.isDirty == true) {
            HStack(spacing: 6) {
                if canApply {
                    Button(paste != nil ? "Apply Paste" : (snapshot.metadataError == nil ? "Apply Draft" : "Retry Save")) {
                        saveCurrentMetadata(capture)
                    }
                    .help(workspace.shortcutHelp("Save metadata", for: .saveMetadata))
                }
                if invalidKeywords {
                    Label("Check keyword quotes", systemImage: "exclamationmark.circle")
                        .font(.caption).foregroundStyle(.orange)
                        .help("Put a comma-containing keyword in matching double quotes.")
                } else if let error = snapshot.checkpointError {
                    Label("Draft error", systemImage: "exclamationmark.circle")
                        .font(.caption).foregroundStyle(.orange).help(error)
                }
            }
            .controlSize(.small)
            .padding(Self.chromeInset)
        }
    }

    private func keywords(in capture: PhotoCapture) -> some View {
        let field = fieldFocus(.metadata(.keywords), in: capture)
        let binding = Binding(
            get: {
                _ = workspace.draftStore.session(for: capture.id).field(for: .metadata(.keywords)).value
                guard let draft = displayedDraft(for: capture) else { return "" }
                if let input = draft.invalidKeywordInput { return input }
                let values = draft.value.keywords
                if let keywordEdit, keywordEdit.field == field, keywordEdit.source == capture.primary,
                   keywordEdit.values == values { return keywordEdit.text }
                return FlatKeywordInput.editorText(values)
            },
            set: { text in
                guard editableMetadataDraft(for: capture) != nil else { return }
                remember(field)
                keywordEdit = workspace.updateInspectorKeywords(text, in: capture, tab: tab, surfaceMode: surfaceMode).map { values in
                    KeywordEdit(field: field, source: capture.primary, text: text, values: values)
                }
            }
        )
        return textField(.keywords, in: capture, binding: binding, prompt: Text("Separate keywords with commas"))
            .help("Separate keywords with commas. Put a keyword in double quotes to include a comma.")
    }

    private func edit(_ capture: PhotoCapture, _ field: ReviewFieldIdentity,
                      _ path: WritableKeyPath<XMPMetadata, String?>) -> Binding<String> {
        Binding(
            get: {
                _ = workspace.draftStore.session(for: capture.id).field(for: field.inspectorField).value
                return displayedDraft(for: capture)?.value[keyPath: path] ?? ""
            },
            set: { value in
                guard let draft = editableMetadataDraft(for: capture),
                      (draft.value[keyPath: path] ?? "") != value else { return }
                remember(fieldFocus(field, in: capture))
                let original = draft.baseline[keyPath: path]
                workspace.updateInspectorMetadata(capture, in: tab, surfaceMode: surfaceMode) {
                    $0[keyPath: path] = value.isEmpty && original == nil ? nil : value
                }
            }
        )
    }

    private func textField(
        _ field: InspectorMetadataField, in capture: PhotoCapture, binding: Binding<String>, prompt: Text = Text("")
    ) -> some View {
        let wraps = field == .headline || field == .copyright || field == .keywords
        let focus = fieldFocus(.metadata(field), in: capture)
        return Group {
            if field == .headline {
                InspectorLongText(field.title, text: binding, isFocused: focusedField == focus)
                    .focused($focusedField, equals: focus)
            } else {
                TextField(field.title, text: binding, prompt: prompt, axis: wraps ? .vertical : .horizontal)
                    .foregroundStyle(ReviewTheme.text(in: colorScheme, selected: focusedField == focus))
                    .lineLimit(wraps ? 2 : 1, reservesSpace: true)
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .focusEffectDisabled()
                    .reviewInputOutline()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .metadataProofreading(field == .keywords ? .spelling : nil, text: binding.wrappedValue)
                    .accessibilityLabel(field.title)
                    .focused($focusedField, equals: focus)
            }
        }
        .reviewMetadataFocus(.metadata(field), scope: capture.id, isFocused: focusedField == focus) {
            focusedIPTC = nil
            focusedField = focus
        }
    }

    private func fieldFocus(_ field: ReviewFieldIdentity, in capture: PhotoCapture) -> FieldFocus {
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
        }
        return focusedField
    }

    private func hasInvalidKeywords(_ capture: PhotoCapture, draft: MetadataDraft?) -> Bool {
        draft?.source == capture.primary && draft?.invalidKeywordInput != nil
    }

    private func metadataShortcutActions(
        _ snapshot: InspectorPresentationSnapshot, editingSelection: Bool, session: SelectionMetadataSession?
    ) -> [ShortcutCommand: ReviewCommandAction] {
        guard isPaneVisible else { return [:] }
        var actions: [ShortcutCommand: ReviewCommandAction] = [
            .copyMetadata: .init(isEnabled: workspace.canCopyEditorialMetadata) {
                workspace.copyEditorialMetadata()
            },
            .pasteMetadata: .init(isEnabled: workspace.canPasteEditorialMetadata(
                editingSelection: editingSelection, session: session
            )) {
                workspace.pasteEditorialMetadata()
            }
        ]
        if editingSelection {
            actions[.saveMetadata] = .init(
                isEnabled: session?.canSave == true
            ) {
                guard let scope = session?.scope else { return }
                workspace.saveSelectionMetadata(in: scope)
            }
            return actions
        }
        guard let capture = snapshot.capture else { return actions }
        let draft = snapshot.availableDraft
        let autosaving = workspace.hasScheduledMetadataAutosave(for: capture)
        let canEdit = permitsEditing(capture) && tab.canWrite && !capture.hasAmbiguousCompanions
            && snapshot.transferBlock == nil && snapshot.sidecarWriteProblem == nil
            && (!snapshot.pending || autosaving) && !hasInvalidKeywords(capture, draft: draft)
        let canSave = canEdit && !snapshot.pending && (draft?.isDirty == true || workspace.editorialPastes[capture.id] != nil)
        let canNavigate = canEdit && draft != nil && snapshot.metadataError == nil
        actions[.saveMetadata] = .init(isEnabled: canSave) { saveCurrentMetadata(capture) }
        for (command, direction) in [(ShortcutCommand.saveAndNext, 1), (.saveAndPrevious, -1)] {
            actions[command] = .init(isEnabled: canSave || canNavigate) {
                saveAndNext(capture, direction: direction)
            }
        }
        return actions
    }

    private func saveCurrentMetadata(_ capture: PhotoCapture) {
        guard permitsEditing(capture),
              !hasInvalidKeywords(capture, draft: workspace.inspectorDraft(for: capture)) else { return }
        workspace.saveMetadata(capture, surfaceMode: surfaceMode)
    }

    private func saveAndNext(_ capture: PhotoCapture, direction: Int = 1) {
        guard permitsEditing(capture),
              !hasInvalidKeywords(capture, draft: workspace.inspectorDraft(for: capture)) else { return }
        ReviewTrace.record("metadata_save_shortcut")
        let request = restorationRequest(for: capture)
        focusRestoration = request
        workspace.saveMetadata(capture, advance: true, surfaceMode: surfaceMode, direction: direction) { destination in
            guard let request, var restoration = focusRestoration, restoration.token == request.token else { return }
            restoration.target = FieldFocus(tabID: tab.id, captureID: destination, field: request.source.field)
            focusRestoration = restoration
        }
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
              !sectionDrag.isDragging, configuredSection == nil, layout.expanded.contains(.metadata),
              visibleMetadataFields.contains(request.target.field.inspectorField),
              let capture = tab.focused(in: surfaceMode ?? workspace.activeReviewMode), capture.id == request.target.captureID,
              !workspace.marksStore.entry(for: capture.id).isPending, workspace.inspectorDraft(for: capture) != nil,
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
            guard case .records(let entries) = workspace.draftStore.session(for: request.target.captureID).draft?.value.iptc[target.field],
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
    var skipsHeaderFocus = false

    func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            let header = DisclosureGroup(isExpanded: configuration.$isExpanded) {
                EmptyView()
            } label: {
                configuration.label
            }
            .disclosureGroupStyle(.automatic)
            .padding(.leading, labelInset)

            if skipsHeaderFocus {
                header.focusable(false)
            } else {
                header
            }

            if configuration.isExpanded {
                configuration.content
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

