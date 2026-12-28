import AppKit
import Combine
import FrameReviewCore
import SwiftUI
import UniformTypeIdentifiers

private extension ReviewFieldIdentity {
    var inspectorField: InspectorField {
        switch self {
        case .metadata(let field): .metadata(field)
        case .iptc(let target): .iptc(target.field)
        }
    }
}

extension CreatorSuggestion {
    @MainActor init?(_ field: InspectorField, server: ServerReview, photoID: String) {
        // An explicit clear looks empty, even while its save is in flight.
        guard let workspace = server.workspace, server.readyForEditing([photoID]),
              !server.draft.isPaste, server.draft.edits[field] == nil, server.draftSent?[field] == nil else { return nil }
        self.init(field, state: server.value(for: field, keys: [photoID]), defaults: workspace.ingestCreatorDefaults)
    }

    @MainActor func apply(to server: ServerReview, photoID: String, mode: ReviewMode) {
        guard Self(field, server: server, photoID: photoID) == self else { return }
        server.editFromDetails(field, value: value, keys: [photoID], mode: mode)
    }
}

struct MetadataInspector: View {
    private static let chromeInset: CGFloat = 8

    private struct FieldFocus: Hashable {
        let tabID: UUID
        let captureID: String
        let field: ReviewFieldIdentity
    }

    private struct NeighborRequest: Equatable {
        let id: String
        let mode: ReviewMode
        let editingCaption: Bool
        let layout: Int
        let selection: Set<String>
        let reference: String?
    }

    private struct KeywordEdit {
        let field: FieldFocus
        let source: PhotoCapture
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

    private typealias CaptureRead = MetadataReadCache.CameraRequest

    let workspace: Workspace
    let tab: ReviewTab
    var surfaceMode: ReviewMode? = nil
    var coalescesBackgroundPresentation = false
    @Environment(\.reviewPaneIsVisible) private var isPaneVisible
    @State private var presentation = ContactSheetInspectorPresentation()
    @FocusState private var focusedField: FieldFocus?
    @FocusState private var focusedIPTC: IPTCEditTarget?
    @FocusState private var focusedGroupField: InspectorField?
    @FocusState private var focusedGroupIPTC: IPTCEditTarget?
    @State private var revealsCaption = false
    @State private var guidedSection: InspectorSection?
    @State private var keywordEdit: KeywordEdit?
    @State private var rememberedField: (focus: FieldFocus, responder: ObjectIdentifier?)?
    @State private var focusRestoration: FocusRestoration?
    @State private var sectionDrag = PaneDragController<InspectorSection>()
    @State private var configuredSection: InspectorSection?
    @State private var captureInfo: (request: CaptureRead, info: CaptureInfo)?

    var body: some View {
        let snapshot = deferredSnapshot ?? InspectorPresentationSnapshot(workspace: workspace, tab: tab, mode: surfaceMode)
        let scope = workspace.selectionMetadataScope(in: editorMode)
        let editingSelection = scope != nil
        let session = workspace.selectionMetadataSession(for: scope)
        let editor = remotePaste ?? (editingSelection ? session?.draft : snapshot.capture.flatMap { workspace.editorialPastes[$0.id]?.draft })
        let showsPhotoInfo = !editingSelection && editor == nil
        let fields = showsPhotoInfo && sections.expanded.contains(.metadata) ? layout : sections
        let infoRequest = showsPhotoInfo ? captureInfoRequest(in: fields) : nil
        let neighbors = neighborRequest(snapshot, visible: showsPhotoInfo && fields.expanded.contains(.metadata))
        let inspector = inspectorContent(snapshot, scope: scope, session: session, editor: editor,
                                         fields: fields, request: infoRequest)
        trackingFieldFocus(in: inspector, snapshot: snapshot)
        .onAppear(perform: synchronizePresentation)
        .task(id: isPaneVisible && scope == workspace.selectionMetadataScope ? scope : nil) {
            if isPaneVisible, scope == workspace.selectionMetadataScope { workspace.refreshSelectionMetadata() }
        }
        .onChange(of: neighbors, initial: true) { previous, request in
            guard let request else {
                if let previous, workspace.activeReviewMode == previous.mode, workspace.serverReview?.tab === tab {
                    workspace.serverReview?.clearNeighbors()
                }
                return
            }
            workspace.prepareMetadataNeighbors(in: tab, from: request.id, surfaceMode: request.mode, editingCaption: request.editingCaption)
        }
        .onChange(of: scope) { resetFieldFocus() }
        .onChange(of: editor?.isPaste) { resetFieldFocus() }
        .onChange(of: workspace.captionFocusRequest?.token, initial: true) { _, _ in
            guard workspace.captionFocusRequest?.window == reviewWindow else { return }
            revealsCaption = true
        }
        .onChange(of: captionFocusReady, initial: true) { _, token in
            guard let token, workspace.captionFocusRequest?.token == token,
                  NSApp.keyWindow === (reviewWindow == .contactSheet ? workspace.contactSheetWindow : workspace.previewWindow)
            else { return }
            if tab.isRemote {
                focusedGroupField = .metadata(.caption)
            } else if workspace.selectionMetadataScope(in: editorMode) != nil {
                focusedGroupField = .metadata(.caption)
            } else if let capture = displayedCapture {
                focusedField = fieldFocus(.metadata(.caption), in: capture)
            }
            workspace.captionFocusRequest = nil
        }
        .onChange(of: isPaneVisible) { _, visible in
            if !visible {
                if let captureID = currentEditingField?.captureID ?? displayedCapture?.id {
                    workspace.finishMetadataAutosaveIfDeparting(
                        for: captureID, in: currentEditingField?.tabID ?? tab.id,
                        surfaceMode: editorMode, detailsVisible: false
                    )
                }
                resetFieldFocus()
                revealsCaption = false
                sectionDrag.cancel()
            }
            synchronizePresentation()
        }
        .onDisappear {
            if let captureID = currentEditingField?.captureID ?? displayedCapture?.id {
                workspace.finishMetadataAutosaveIfDeparting(
                    for: captureID, in: currentEditingField?.tabID ?? tab.id,
                    surfaceMode: editorMode, detailsVisible: isPaneVisible
                )
            }
            presentation.resumeLiveUpdates()
            sectionDrag.cancel()
        }
        .onReceive(windowKeyChanges) { _ in synchronizePresentation() }
        .onChange(of: coalescesBackgroundPresentation ? tab.mode : nil) { _, _ in synchronizePresentation() }
        .task(id: infoRequest, priority: .utility) {
            guard let request = infoRequest else { return }
            let info: CaptureInfo
            if tab.isRemote {
                guard let server = workspace.serverReview, server.tab === tab else { return }
                info = await server.cameraInfo(for: request)
            } else {
                info = await workspace.metadataReads.cameraInfo(for: request, lease: tab.lease)
            }
            guard !Task.isCancelled, workspace.selectionMetadataScope(in: editorMode) == nil,
                  captureInfoRequest(in: fields) == request else { return }
            captureInfo = (request, info)
        }
    }

    private func trackingFieldFocus(in inspector: some View, snapshot: InspectorPresentationSnapshot) -> some View {
        inspector
        .onChange(of: focusedGroupField != nil || focusedGroupIPTC != nil) { hadFocus, hasFocus in
            if hadFocus, !hasFocus, let server = workspace.serverReview, server.tab === tab {
                server.endMetadataEditing()
            }
        }
        .onChange(of: focusedField) { _, field in
            if tab.isRemote { return }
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
        .onChange(of: currentEditingField) { previous, field in
            if tab.isRemote {
                if let field { track(field) }
                return
            }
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
            if let previous, previous != id {
                workspace.finishMetadataAutosaveIfDeparting(
                    for: previous, in: tab.id, surfaceMode: editorMode, detailsVisible: isPaneVisible
                )
            }
            if keywordEdit?.field.captureID != id { keywordEdit = nil }
            sectionDrag.cancel()
            if let focusRestoration, id != focusRestoration.target.captureID { self.focusRestoration = nil }
        }
        .onChange(of: workspace.hasReviewModal || workspace.isQuitting || configuredSection != nil) { _, blocked in
            if blocked { sectionDrag.cancel() }
        }
        .onChange(of: tab.id) { _, _ in
            keywordEdit = nil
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
            restoreField(request.target)
        }
    }

    private func inspectorContent(
        _ snapshot: InspectorPresentationSnapshot, scope: SelectionMetadataScope?, session: SelectionMetadataSession?,
        editor: EditorialMetadataDraft?, fields: InspectorLayout, request: CaptureRead?
    ) -> some View {
        let editingSelection = scope != nil
        return VStack(spacing: 0) {
            if let server = workspace.serverReview, server.tab === tab {
                ServerUnfinishedEdits(server: server)
            }
            if tab.isRemote, case .group(let ids) = tab.editingTarget(in: editorMode) {
                Self.targetHeading("\(ids.count.formatted()) selected photos")
            } else if let count = scope?.captureIDs.count {
                Self.targetHeading("\(count.formatted()) selected photos")
            } else if let capture = snapshot.capture {
                Self.targetHeading(capture.filename)
            }
            if let server = workspace.serverReview, server.tab === tab,
               let photo = tab.editingTargets(in: editorMode).first {
                let keys = tab.editingTargets(in: editorMode).map(\.id)
                if keys.count > 1 || remotePaste != nil {
                    remoteBatch(server, keys: keys)
                        .id(remotePaste.map(ObjectIdentifier.init))
                } else {
                    let camera: CaptureInfo = if let request, request.source == photo.primary,
                                                  let captureInfo, captureInfo.info != .empty, captureInfo.request.covers(request) {
                        captureInfo.info
                    } else { .remote(photo.primary.bytes) }
                    content(photo, snapshot: snapshot, layout: fields, camera: camera)
                }
            } else if let editor {
                editorialInspector(editor, session: session, snapshot: snapshot)
            } else if !editingSelection, let capture = snapshot.capture {
                let camera: CaptureInfo = if let request, let captureInfo, captureInfo.request.covers(request) {
                    captureInfo.info
                } else { .empty }
                content(capture, snapshot: snapshot, layout: fields, camera: camera)
            }
        }
        .background {
            let acceptsShortcuts = isPaneVisible && (editor != nil || tab.isRemote
                ? focusedGroupField != nil || focusedGroupIPTC != nil
                : currentEditingField != nil)
            // Copy, Paste and Save resolve the current photo even before Details redraws.
            // Only save-and-advance needs this inspector to restore the editing field.
            ReviewShortcutRegistration(
                workspace: workspace, window: reviewWindow,
                actions: isPaneVisible && !editingSelection && deferredSnapshot != nil ? [.saveMetadata: .unavailable] : [:],
                acceptsTextEditingShortcuts: acceptsShortcuts,
                advance: isPaneVisible ? metadataAdvanceAction : nil
            )
            .accessibilityHidden(true)
            .allowsHitTesting(false)
        }
        .sheet(item: $configuredSection) { section in
            if section == .metadata {
                MetadataFieldsLayoutSheet(workspace: workspace, location: editorLocation)
                    .modifier(ReviewWindowSurface())
                    .onDisappear { revealsCaption = false }
            } else {
                InspectorFieldChooser(layout: layoutBinding).modifier(ReviewWindowSurface())
            }
        }
        .environment(\.reviewFocusCoordinator, workspace.focusCoordinator(for: reviewWindow))
    }

    static func targetHeading(_ title: String) -> some View {
        Text(verbatim: title)
            .font(SidebarTypography.sectionHeading)
            .lineLimit(1)
            .truncationMode(.middle)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Self.chromeInset)
            .padding(.vertical, 4)
            .accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier("metadata-editing-target")
    }

    private func editorialInspector(
        _ draft: EditorialMetadataDraft, session: SelectionMetadataSession?, snapshot: InspectorPresentationSnapshot
    ) -> some View {
        let waitingForMark = snapshot.capture.flatMap { workspace.editorialPastes[$0.id] }?.canFollowMark(in: workspace.marksStore) == true
        let isSaving = session?.isSaving ?? (snapshot.pending && !waitingForMark)
        let canEdit: Bool
        if let session {
            canEdit = session.canEdit && tab.canWrite
        } else if let capture = snapshot.capture {
            canEdit = permitsEditing(capture) && !isSaving && snapshot.writeProblem == nil
        } else {
            canEdit = false
        }
        let mode = editorMode
        let save: ReviewCommandAction
        if let session {
            save = workspace.selectionMetadataScope(in: mode) == session.scope
                ? workspace.metadataSaveAction(in: mode) : .unavailable
        } else if let photo = snapshot.capture, permitsEditing(photo) {
            save = workspace.metadataSaveAction(in: mode, displayed: photo)
        } else { save = .unavailable }
        return EditorialMetadataInspector(
            workspace: workspace, mode: mode, session: session, draft: draft, layout: layout,
            extendedMetadataExpanded: extendedMetadataExpanded,
            fieldFocus: $focusedGroupField, iptcFocus: $focusedGroupIPTC,
            canEdit: canEdit, canReorder: permitsFieldReordering, isSaving: isSaving,
            apply: save, discard: {
                if let session { workspace.discardSelectionMetadataEdits(in: session.scope) }
                else if let capture = snapshot.capture { workspace.discardEditorialPaste(for: capture) }
            }, configure: { configuredSection = .metadata }, move: moveFields
        ) {
            if let session {
                selectionStatus(session)
            } else if let capture = snapshot.capture {
                frameWarnings(snapshot)
                metadataErrors(capture, snapshot: snapshot)
            }
        }
        .id(draft.isPaste ? ObjectIdentifier(draft) : nil)
    }

    @ViewBuilder private func selectionStatus(_ session: SelectionMetadataSession) -> some View {
        if let message = session.message {
            Text(message).font(.callout).foregroundStyle(.secondary)
                .accessibilityIdentifier("selection-metadata-message")
        }
        if let execution = session.execution, let result = execution.result, !result.isSuccessful {
            BatchTemplateIssuesView(result: result)
        }
        if (session.message != nil || session.execution?.result?.isSuccessful == false), !session.isSaving {
            Button("Reload") { workspace.reloadSelectionMetadata(in: session.scope) }
        }
    }

    private var editorMode: ReviewMode { surfaceMode ?? workspace.activeReviewMode }
    private var reviewWindow: ReviewWindow { editorMode.window }
    private var currentPhoto: PhotoCapture? { tab.editingTarget(in: editorMode).photo }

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
        if tab.isRemote {
            let keys = tab.editingTargets(in: editorMode).map(\.id)
            return workspace.serverReview?.readyForEditing(keys) == true ? request.token : nil
        }
        if let scope = workspace.selectionMetadataScope(in: editorMode) {
            guard let session = workspace.selectionMetadataSession(for: scope), session.canEdit, tab.canWrite else { return nil }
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
                return InspectorPresentationSnapshot(workspace: workspace, tab: tab, mode: .grid)
            }
        } else {
            presentation.resumeLiveUpdates()
        }
    }

    private var deferredSnapshot: InspectorPresentationSnapshot? { presentation.snapshot(for: tab.id) }

    private var displayedCapture: PhotoCapture? {
        if let snapshot = deferredSnapshot { return snapshot.capture }
        return currentPhoto
    }

    private func displayedDraft(for capture: PhotoCapture) -> MetadataDraft? {
        if let snapshot = deferredSnapshot { return snapshot.capture == capture ? snapshot.availableDraft : nil }
        return workspace.inspectorDraft(for: capture)
    }

    private func permitsEditing(_ capture: PhotoCapture) -> Bool {
        if tab.isRemote { return workspace.activeTab === tab && tab.editingTargets(in: editorMode).contains(capture) }
        guard coalescesBackgroundPresentation else { return true }
        guard workspace.activeTab === tab, deferredSnapshot == nil else { return false }
        // Inspector popovers and controls can legitimately own the key window while committing.
        return presentation.permitsEditing(capture, current: currentPhoto, in: tab.id)
    }

    private func editableMetadataDraft(for capture: PhotoCapture) -> MetadataDraft? {
        guard deferredSnapshot == nil,
              let current = workspace.editableInspectorCapture(capture, in: tab, surfaceMode: surfaceMode) else { return nil }
        return workspace.inspectorDraft(for: current)
    }

    private var remotePaste: EditorialMetadataDraft? {
        guard let server = workspace.serverReview, server.tab === tab, server.draft.isPaste,
              server.matchesDraft(tab.editingTargets(in: editorMode).map(\.id)) else { return nil }
        return server.draft
    }

    private var editorLocation: MetadataLocation {
        if remotePaste != nil { return .paste }
        if tab.isRemote, case .group = tab.editingTarget(in: editorMode) { return .batch }
        if let scope = workspace.selectionMetadataScope(in: editorMode) {
            return workspace.selectionMetadataSession(for: scope)?.draft.isPaste == true ? .paste : .batch
        }
        if let capture = displayedCapture, workspace.editorialPastes[capture.id] != nil { return .paste }
        return .details
    }

    private var sections: InspectorLayout {
        var layout = workspace.preferences.inspectorLayout ?? InspectorLayout()
        if let guidedSection { layout.setExpanded(true, section: guidedSection) }
        if revealsCaption { layout.setExpanded(true, section: .metadata) }
        return layout
    }

    private var layout: InspectorLayout {
        var layout = sections.displaying(workspace.metadataLayout(for: editorLocation))
        if revealsCaption {
            layout.setShown(true, field: .metadata(.caption), section: .metadata)
        }
        return layout
    }

    private var layoutBinding: Binding<InspectorLayout> {
        Binding(get: { workspace.preferences.inspectorLayout ?? InspectorLayout() }, set: { value in
            let saved = workspace.preferences.inspectorLayout ?? InspectorLayout()
            guard value != saved else { return }
            workspace.preferences.inspectorLayout = value
            workspace.savePreferences()
        })
    }

    // Background work waits for Fit to settle. Marks, drafts, shortcuts and
    // focus restoration continue to resolve against the current selection.
    var defersPhotoAnalysis: Bool {
        surfaceMode == .preview && workspace.previewSession?.isRepeatingFit == true
    }

    var preparesPreviewNeighbors: Bool {
        surfaceMode == .preview && workspace.previewSession?.magnification == .fit && !defersPhotoAnalysis
    }

    private func neighborRequest(_ snapshot: InspectorPresentationSnapshot, visible: Bool) -> NeighborRequest? {
        guard visible, isPaneVisible, let capture = snapshot.capture, workspace.activeReviewMode == editorMode else { return nil }
        let editingCaption = currentEditingField == fieldFocus(.metadata(.caption), in: capture)
        guard editingCaption || (currentEditingField == nil && preparesPreviewNeighbors) else { return nil }
        if let server = workspace.serverReview, server.tab === tab {
            guard server.connected, !server.loading, server.fields[capture.id] != nil,
                  server.fields[capture.id]?.problem == nil, !server.draft.isPaste else { return nil }
        } else if !editingCaption && snapshot.availableDraft == nil { return nil }
        return NeighborRequest(id: capture.id, mode: editorMode, editingCaption: editingCaption,
                               layout: editorMode == .survey ? tab.survey.layoutGeneration : tab.layoutGeneration,
                               selection: editingCaption ? tab.selection : [], reference: tab.reference)
    }

    private func histogram(for capture: PhotoCapture, compact: Bool) -> some View {
        InspectorHistogramView(
            request: defersPhotoAnalysis ? nil : PreviewRequestPlan.quickRequest(
                for: capture, pairedJPEG: workspace.preferences.preferPairedJPEG),
            media: workspace.media, lease: tab.lease, compact: compact)
    }

    private func captureInfoRequest(in layout: InspectorLayout) -> CaptureRead? {
        guard isPaneVisible, !defersPhotoAnalysis, let source = displayedCapture?.primary else { return nil }
        var fields = layout.expanded.contains(.photoInfo) ? layout.photoInfoFields : layout.summaryFields
        if layout.expanded.contains(.metadata) {
            fields += layout.visibleMetadataFields(includingExtended: extendedMetadataExpanded.wrappedValue)
        }
        let requested = fields.compactMap { field -> CaptureInfoField? in
            if case .capture(let fact) = field { return fact }
            return nil
        }
        guard !requested.isEmpty else { return nil }
        if tab.isRemote {
            guard let server = workspace.serverReview, server.tab === tab, server.connected, !server.loading,
                  server.supportsCameraInfo, requested.contains(where: { $0 != .fileSize }) else { return nil }
        }
        let includeImageFacts = requested.contains { field in
            field != .captureDate && field != .captureTime && field != .fileSize
        }
        return CaptureRead(source: source, includeImageFacts: includeImageFacts, leaseID: ObjectIdentifier(tab.lease))
    }

    private func content(
        _ capture: PhotoCapture, snapshot: InspectorPresentationSnapshot, layout: InspectorLayout, camera: CaptureInfo
    ) -> some View {
        let mark = snapshot.mark
        let label = snapshot.label
        let rating = snapshot.rating
        let autosaving = deferredSnapshot == nil && workspace.hasScheduledMetadataAutosave(for: capture)
        let availableDraft = snapshot.availableDraft
        let writable = snapshot.writeProblem == nil
        let order = layout.order
        let canReorder = deferredSnapshot == nil && permitsSectionMove(for: capture)

        return VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if let server = workspace.serverReview, server.tab === tab {
                        ServerSaveNotice(server: server)
                        if let issue = server.fields[capture.id]?.problem {
                            Text(issue).font(.caption).foregroundStyle(.secondary).padding(Self.chromeInset)
                        }
                    } else {
                        frameWarnings(snapshot)
                        metadataErrors(capture, snapshot: snapshot)
                    }
                    ForEach(order) { section in
                        InspectorSectionRow(
                            section: section, isExpanded: expanded(section),
                            configure: configureAction(section),
                            allowsDisclosure: !workspace.hasReviewModal && !workspace.isQuitting,
                            reorder: sectionReordering(section, for: capture, order: order, enabled: canReorder)
                        ) {
                            sectionSummary(section, mark: mark, label: label, rating: rating,
                                           camera: camera, draft: availableDraft, capture: capture)
                        } content: {
                            switch section {
                            case .photoInfo:
                                photoInfo(camera, metadata: workspace.serverReview?.fields[capture.id]?.values ?? availableDraft?.value)
                            case .marks:
                                markingControls(capture, mark: mark, label: label, rating: rating)
                            case .metadata:
                                metadataFields(capture, layout: layout, camera: camera,
                                               editable: writable && availableDraft != nil,
                                               readOnlyValue: writable ? nil : availableDraft?.value)
                            case .histogram:
                                histogram(for: capture, compact: false)
                                    .padding(.horizontal, Self.chromeInset)
                            }
                        }
                        .commandOption(.details(section))
                    }
                    if !tab.isRemote { metadataActions(capture, snapshot: snapshot, autosaving: autosaving) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .paneDropContainer(sectionDrag)
            .commandOptionHost(workspace.commandGuide, in: reviewWindow)
            .onChange(of: workspace.commandGuide.request?.id, initial: true) {
                guard let request = workspace.commandGuide.request, request.origin == reviewWindow,
                      let section = InspectorSection.allCases.first(where: { .details($0) == request.option }) else { return }
                guidedSection = section
            }
        }
    }

    @ViewBuilder
    private func frameWarnings(_ snapshot: InspectorPresentationSnapshot) -> some View {
        if let problem = snapshot.writeProblem, problem != snapshot.save?.sidecarWriteProblem {
            Label(problem, systemImage: "exclamationmark.triangle")
                .foregroundStyle(.secondary).font(.caption)
                .padding(Self.chromeInset)
        }
    }

    @ViewBuilder
    private func metadataErrors(_ capture: PhotoCapture, snapshot: InspectorPresentationSnapshot) -> some View {
        if let save = snapshot.save, let warning = save.warning {
            VStack(alignment: .leading, spacing: 4) {
                Label(warning, systemImage: "exclamationmark.circle")
                    .font(.caption).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("metadata-save-warning")
                // An embedding warning alone must never offer to discard or reload a draft.
                if save.metadataError != nil || save.sidecarWriteProblem != nil {
                    HStack {
                        if let interrupted = workspace.metadataSaves.interruptedSidecars[capture.id] {
                            Button("Check Result") { workspace.checkInterruptedSidecar(interrupted) }
                        }
                        Button(snapshot.draft?.isDirty == true ? "Discard Draft & Reload" : "Reload") {
                            guard permitsEditing(capture) else { return }
                            workspace.reloadMetadata(capture)
                        }
                        if save.sidecarWriteProblem == nil, let draft = snapshot.draft, draft.isDirty, draft.matches(capture) {
                            Button("Keep Draft") {
                                guard permitsEditing(capture), workspace.sidecarWriteProblem(for: capture) == nil else { return }
                                workspace.recheckMetadataVersion(capture)
                            }
                                .help("Reload the sidecar and retain only your edits as a new draft")
                        }
                    }
                    .controlSize(.small)
                    .disabled(snapshot.pending)
                }
            }
            .padding(Self.chromeInset)
        }
    }

    private func expanded(_ section: InspectorSection) -> Binding<Bool> {
        Binding(get: { sections.expanded.contains(section) }, set: { isExpanded in
            if guidedSection == section { guidedSection = nil }
            if section == .metadata { revealsCaption = false }
            layoutBinding.wrappedValue.setExpanded(isExpanded, section: section)
        })
    }

    private func configureAction(_ section: InspectorSection) -> (() -> Void)? {
        guard section.hasFieldPicker else { return nil }
        return { configuredSection = section }
    }

    private func permitsSectionMove(for capture: PhotoCapture) -> Bool {
        !workspace.hasReviewModal && !workspace.isQuitting && configuredSection == nil
            && workspace.activeTab === tab && currentPhoto?.id == capture.id && permitsEditing(capture)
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
        let order = sections.order
        guard permitsSectionMove(for: capture), source != target,
              let index = order.firstIndex(of: target) else { return }
        let insertion = edge == .top ? index : index + 1
        let before = order.indices.contains(insertion) ? order[insertion] : nil
        layoutBinding.wrappedValue.move([source], before: before)
    }

    @ViewBuilder
    private func sectionSummary(
        _ section: InspectorSection, mark: LocalMark, label: String, rating: Int,
        camera: CaptureInfo, draft: MetadataDraft?, capture: PhotoCapture
    ) -> some View {
        switch section {
        case .photoInfo:
            let layout = sections
            if !layout.summaryFields.isEmpty {
                let summary = layout.summary(captureInfo: camera, metadata: draft?.value)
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
            histogram(for: capture, compact: true)
        }
    }

    private func marksSummary(rating: Int, label: String, tagged: Bool) -> some View {
        HStack(spacing: 5) {
            if rating > 0 {
                HStack(spacing: 1) {
                    ForEach(0..<min(rating, 5), id: \.self) { _ in Image(systemName: "star.fill") }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(rating) stars")
            }
            if rating < 0 { Text("Rejected") }
            if let color = LocalLabel.swatchColor(for: label) {
                InspectorSwatch(color: color, size: 8)
                    .accessibilityLabel("\(label) color label")
            }
            if tagged { Image(systemName: "tag.fill").accessibilityLabel("Tagged") }
        }
    }

    private func markingControls(
        _ capture: PhotoCapture, mark: LocalMark, label: String, rating: Int
    ) -> some View {
        InspectorMarksSection(workspace: workspace, capture: capture, surfaceMode: surfaceMode,
            picked: mark.picked, label: label, rating: rating,
            permitsEditing: { permitsEditing(capture) })
    }

    private func photoInfo(_ camera: CaptureInfo, metadata: XMPMetadata?) -> some View {
        InspectorFieldGrid(fields: sections.photoInfoFields, minimumColumnWidth: 100,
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
        if collection == .photoInfo {
            layoutBinding.wrappedValue.moveFields(fields, before: target, in: collection)
        } else {
            workspace.moveMetadataRows(fields, before: target, section: collection == .metadata ? .assignment : .savedDefaults,
                                       location: editorLocation)
        }
    }

    private var extendedMetadataExpanded: Binding<Bool> {
        Binding(
            get: { workspace.metadataExpanded(editorLocation, in: reviewWindow) },
            set: { workspace.expandMetadata($0, at: editorLocation, in: reviewWindow) }
        )
    }

    private var visibleMetadataFields: [InspectorField] {
        layout.visibleMetadataFields(includingExtended: extendedMetadataExpanded.wrappedValue)
    }

    private func metadataFields(
        _ capture: PhotoCapture, layout: InspectorLayout, camera: CaptureInfo, editable: Bool, readOnlyValue: XMPMetadata?
    ) -> some View {
        InspectorMetadataFields(layout: layout, isExtendedExpanded: extendedMetadataExpanded,
                                canReorder: permitsFieldReordering, move: moveFields) { field, title in
            VStack(alignment: .leading, spacing: 3) {
                title
                if let server = workspace.serverReview, server.tab === tab {
                    remoteField(field, capture: capture, camera: camera, server: server)
                } else if case .capture = field {
                    readout(field, camera: camera, metadata: nil)
                } else {
                    // Keep the editor mounted while the next draft is being read.
                    let editor = metadataEditor(field, in: capture).disabled(!editable)
                    if let readOnlyValue,
                       let value = field.value(captureInfo: camera, metadata: readOnlyValue), !value.isEmpty {
                        editor.contextMenu {
                            Button("Copy \(field.title)", systemImage: "doc.on.doc") { ReviewPasteboard.copy(value) }
                        }
                    } else {
                        editor
                    }
                    if editable, let draft = editableMetadataDraft(for: capture),
                       field.selectionValue(in: draft.baseline) == nil, field.selectionValue(in: draft.value) == nil,
                       let suggestion = CreatorSuggestion(field, state: .empty, defaults: workspace.ingestCreatorDefaults) {
                        suggestion.button {
                            guard deferredSnapshot == nil, editableMetadataDraft(for: capture) != nil else { return }
                            workspace.updateInspectorMetadata(capture, in: tab, surfaceMode: surfaceMode) {
                                suggestion.apply(to: &$0)
                            }
                        }
                    }
                }
            }
        }
        .padding(.horizontal, Self.chromeInset)
    }

    @ViewBuilder
    private func remoteField(_ field: InspectorField, capture: PhotoCapture, camera: CaptureInfo, server: ServerReview) -> some View {
        let keys = [capture.id]
        if field.isEditorialSnapshotField || field == .metadata(.label) {
            EditorialFieldEditor(field: field, fieldFocus: $focusedGroupField, iptcFocus: $focusedGroupIPTC,
                valueFor: { server.value(for: $0, keys: keys) },
                set: { server.editFromDetails($0, value: $1, keys: keys, mode: editorMode) },
                keywordInput: server.draftTargets == keys ? server.draft.keywordInput : nil,
                editKeywords: { server.editFromDetails(.metadata(.keywords), value: .text($0), keys: keys, mode: editorMode) })
                .disabled(!server.readyForEditing(keys))
            if let suggestion = CreatorSuggestion(field, server: server, photoID: capture.id) {
                suggestion.button {
                    suggestion.apply(to: server, photoID: capture.id, mode: editorMode)
                }
            }
        } else {
            readout(field, camera: camera, metadata: server.fields[capture.id]?.values)
        }
    }

    @ViewBuilder
    private func remoteBatch(_ server: ServerReview, keys: [String]) -> some View {
        if (server.dirty || server.draft.isPaste) && !server.matchesDraft(keys) {
            ServerSaveNotice(server: server)
            Text("Finish the edit in the other selection.").font(.callout).foregroundStyle(.secondary)
        } else {
            EditorialMetadataInspector(
                workspace: workspace, mode: editorMode, session: nil, draft: server.draft, layout: layout,
                extendedMetadataExpanded: extendedMetadataExpanded,
                fieldFocus: $focusedGroupField, iptcFocus: $focusedGroupIPTC,
                canEdit: server.readyForEditing(keys), canReorder: permitsFieldReordering,
                isSaving: server.draftSent != nil, apply: server.applyAction,
                discard: { server.discardDraft() }, configure: { configuredSection = .metadata }, move: moveFields,
                remote: server, remoteKeys: keys
            ) {
                ServerSaveNotice(server: server)
                if let problem = keys.lazy.compactMap({ server.fields[$0]?.problem }).first {
                    Text(problem).foregroundStyle(.secondary)
                } else if keys.contains(where: { server.fields[$0] == nil }) {
                    ProgressView("Reading metadata…").controlSize(.small)
                }
            }
            .task(id: keys) { server.requestFields(keys) }
        }
    }

    @ViewBuilder
    private func metadataEditor(_ field: InspectorField, in capture: PhotoCapture) -> some View {
        switch field {
        case .metadata(.keywords):
            textField(.keywords, in: capture, binding: keywordBinding(in: capture))
        case .metadata(let metadataField):
            if let path = metadataField.textPath {
                textField(metadataField, in: capture, binding: edit(capture, .metadata(metadataField), path))
            }
        case .iptc(let iptc):
            InspectorIPTCInput(field: iptc, focus: $focusedIPTC, captureID: capture.id, value: {
                _ = workspace.draftStore.session(for: capture.id).field(for: .iptc($0)).value
                return displayedDraft(for: capture)?.value.iptc[$0]
            }, edit: { field, value in
                guard deferredSnapshot == nil else { return }
                workspace.updateInspectorMetadata(capture, in: tab, surfaceMode: surfaceMode) { $0.iptc[field] = value }
            })
        case .capture:
            EmptyView()
        }
    }

    @ViewBuilder
    private func metadataActions(
        _ capture: PhotoCapture, snapshot: InspectorPresentationSnapshot, autosaving: Bool
    ) -> some View {
        let keywordWarning = snapshot.save?.keywordWarning
        let canApply = !autosaving && workspace.metadataSaveAction(
            in: editorMode, displayed: capture
        ).isEnabled
        if canApply || keywordWarning != nil {
            HStack(spacing: 6) {
                if canApply {
                    Button("Apply Draft") {
                        saveCurrentMetadata(capture)
                    }
                    .help(workspace.shortcutHelp("Save metadata", for: .saveMetadata))
                }
                if let keywordWarning {
                    Label(keywordWarning, systemImage: "exclamationmark.circle")
                        .font(.caption).foregroundStyle(.orange)
                        .help("Put a comma-containing keyword in matching double quotes.")
                }
            }
            .controlSize(.small)
            .padding(Self.chromeInset)
        }
    }

    private func keywordBinding(in capture: PhotoCapture) -> Binding<String> {
        let field = fieldFocus(.metadata(.keywords), in: capture)
        return Binding(
            get: {
                _ = workspace.draftStore.session(for: capture.id).field(for: .metadata(.keywords)).value
                guard let draft = displayedDraft(for: capture) else { return "" }
                if let input = draft.invalidKeywordInput { return input }
                let values = draft.value.keywords
                if let keywordEdit, keywordEdit.field == field, keywordEdit.source.matchesEditTarget(capture),
                   keywordEdit.values == values { return keywordEdit.text }
                return FlatKeywordInput.editorText(values)
            },
            set: { text in
                guard editableMetadataDraft(for: capture) != nil else { return }
                remember(field)
                keywordEdit = workspace.updateInspectorKeywords(text, in: capture, tab: tab, surfaceMode: surfaceMode).map { values in
                    KeywordEdit(field: field, source: capture, text: text, values: values)
                }
            }
        )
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
        _ field: InspectorMetadataField, in capture: PhotoCapture, binding: @autoclosure () -> Binding<String>
    ) -> some View {
        let focus = fieldFocus(.metadata(field), in: capture)
        // While the draft is unavailable the mounted editor is disabled and always empty.
        // Bind it to the photo only once it has a draft to display.
        let text: Binding<String> = displayedDraft(for: capture) == nil ? .constant("") : binding()
        return InspectorMetadataInput(field: field, text: text, isFocused: focusedField == focus)
            .focused($focusedField, equals: focus)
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
        if tab.isRemote {
            guard let capture = currentPhoto else { return nil }
            if let focusedGroupIPTC { return fieldFocus(.iptc(focusedGroupIPTC), in: capture) }
            if case .metadata(let field) = focusedGroupField { return fieldFocus(.metadata(field), in: capture) }
            return nil
        }
        if let capture = displayedCapture {
            if let focusedIPTC { return fieldFocus(.iptc(focusedIPTC), in: capture) }
        }
        return focusedField
    }

    private func restoreField(_ focus: FieldFocus) {
        if tab.isRemote {
            switch focus.field {
            case .iptc(let target): focusedGroupIPTC = target
            case .metadata(let field): focusedGroupField = .metadata(field)
            }
        } else if case .iptc(let target) = focus.field {
            focusedIPTC = target
        } else { focusedField = focus }
    }

    private func metadataAdvanceAction(in mode: ReviewMode, direction: Int) -> ReviewCommandAction {
        guard workspace.activeTab === tab, mode == editorMode,
              let capture = currentPhoto, permitsEditing(capture) else { return .unavailable }
        return workspace.metadataSaveAction(in: mode, displayed: capture) {
            saveAndNext(capture, direction: direction)
        }
    }

    private func saveCurrentMetadata(_ capture: PhotoCapture) {
        guard permitsEditing(capture) else { return }
        workspace.metadataSaveAction(in: editorMode, displayed: capture).perform()
    }

    private func saveAndNext(_ capture: PhotoCapture, direction: Int = 1) {
        guard permitsEditing(capture) else { return }
        ReviewTrace.record("metadata_save_shortcut")
        let request = restorationRequest(for: capture)
        focusRestoration = request
        workspace.saveMetadata(capture, advance: true, surfaceMode: editorMode, direction: direction) { destination in
            guard let request, var restoration = focusRestoration, restoration.token == request.token else { return }
            restoration.target = FieldFocus(tabID: tab.id, captureID: destination, field: request.source.field)
            focusRestoration = restoration
            // Keep a ready caption in the same focus update as navigation. If the
            // destination is still loading, the usual guarded restoration task takes over.
            if case .metadata(.caption) = restoration.target.field,
               let ready = readyFocusRestoration, canRestoreFocus(ready) {
                focusRestoration = nil
                ReviewTrace.record("metadata_focus_requested", id: ready.interaction)
                restoreField(ready.target)
            }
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
              !sectionDrag.isDragging, configuredSection == nil, sections.expanded.contains(.metadata),
              visibleMetadataFields.contains(request.target.field.inspectorField),
              let capture = currentPhoto, capture.id == request.target.captureID else { return nil }
        if let server = workspace.serverReview, server.tab === tab {
            return server.readyForEditing([capture.id]) ? request : nil
        }
        guard !workspace.marksStore.entry(for: capture.id).isPending, workspace.inspectorDraft(for: capture) != nil,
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
            let value = tab.isRemote ? workspace.serverReview?.fields[request.target.captureID]?.values
                : workspace.draftStore.session(for: request.target.captureID).draft?.value
            guard case .records(let entries) = value?.iptc[target.field],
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

