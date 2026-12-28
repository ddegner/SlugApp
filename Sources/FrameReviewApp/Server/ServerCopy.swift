import Foundation
import FrameReviewCore
import Observation

/// A server preset belongs to one authenticated archive and shortcut. No Mac
/// bookmark or absolute path is sent to the worker.
struct ServerCopyTemplate: Codable, Equatable {
    let scope: String
    let parent: [String]
    let options: CopyPhotoOptions
    let primaryOnly: Bool
    let sidecars: Bool
    let keepSubfolders: Bool

    var title: String {
        "/" + (parent + [options.subfolderPattern].filter { !$0.isEmpty }).joined(separator: "/")
    }
}

extension ServerReview {
    func copyAction(in mode: ReviewMode) -> ReviewCommandAction {
        let reason: String
        if !connected { reason = "Reconnect to the server." }
        else if !supportsCopyPhotos { reason = "Update Slug Server to copy within the share." }
        else if !writable { reason = "Copy on Server requires write access." }
        else if !canNavigate || !canEdit { reason = "Finish the current operation first." }
        else { reason = "Select up to 2,000 photos to copy." }
        let photos = supportsCopyPhotos && canEdit && canNavigate ? workspace?.fileTargets(in: mode) ?? [] : []
        return .init(isEnabled: (1...2000).contains(photos.count), reason: reason) {
            [weak self, generation] in
            guard let self, let workspace, workspace.serverReview === self, canNavigate, canEdit,
                  supportsCopyPhotos, self.generation == generation, let scope = copyScope,
                  workspace.serverCopyDraft == nil else { return }
            let selected = photos.compactMap { tab.byID[$0.id] == $0 ? rows[$0.id] : nil }
            guard selected.count == photos.count, !selected.contains(where: \.ambiguous) else {
                message = "Check the selection and its \(MetadataReadOrder.Source.sidecar.title) files before copying."
                return
            }
            let draft = ServerCopyDraft(server: self, scope: scope, keys: photos.map(\.id), photos: selected)
            if mode.window == .preview { workspace.showGrid() }
            workspace.serverCopyDraft = draft
        }
    }

    func stopCopy(_ id: UUID? = nil) {
        if let id, let index = waitingTrash.firstIndex(where: { $0.id == id }) {
            waitingTrash[index].phase = .stopping
            waitingTrash[index].canStop = false
            return
        }
        guard id == nil || id == copyStatus?.id, copyStatus?.canStop == true else { return }
        copyStatus?.canStop = false
        copyStatus?.phase = .stopping
    }

    func finishCopy(_ result: RemoteResult, action: History) {
        guard let summary = result.copy else { return }
        let count = result.saved.count
        let destination = "/" + summary.destination.joined(separator: "/")
        let verb: String = switch summary.kind {
        case .rename, .folderRename: "Renamed"
        case .folderMove: "Moved"
        case .folderDuplicate: summary.removed ? "Removed" : (action == .redo ? "Restored" : "Duplicated")
        case .folderTrash, .folderRestore: summary.removed ? "Moved" : "Restored"
        case .trash, .restore: summary.removed ? "Moved" : "Restored"
        case .upload: summary.removed ? "Removed" : (action == .redo ? "Restored" : "Uploaded")
        case .copy, .duplicate: summary.removed ? "Removed" : (action == .redo ? "Restored" : "Copied")
        }
        let unit = summary.kind.isFolder ? (count == 1 ? "folder" : "folders") : (count == 1 ? "file" : "files")
        let trash = summary.kind.usesTrash || summary.kind == .folderTrash || summary.kind == .folderRestore
        let suffix = trash ? (summary.removed ? " to Server Trash" : " from Server Trash") : ""
        var details = ["\(verb) \(count) \(unit)\(suffix)."]
        let phase: JobStatus.Phase
        if !result.complete || result.uncertain != nil {
            phase = .needsAttention
            let warning = "Check the unconfirmed change at \(result.uncertain ?? destination) before continuing."
            unresolved = warning
            details.append(warning)
        } else if !result.failures.isEmpty { phase = .failed }
        else if result.stopped == true { phase = .stopped }
        else { phase = .done }
        if result.stopped == true {
            if summary.kind == .upload { details.append("Stopped. Unfinished files were left out.") }
            else { details.append(summary.kind.isFolder ? "Stopped before changing the folder." : "Stopped before the next photo.") }
        }
        details += result.failures
        let text = details.joined(separator: " ")
        if phase == .done { workspace?.postReviewStatus(text) }
        else { message = text }
        let status = JobStatus(id: result.job, workflow: .application, phase: phase,
                               failedCount: result.failures.count, destination: destination,
                               message: text, titleOverride: summary.kind.title(for: action))
        workspace?.showJobOutcome(status)
    }
}

@MainActor @Observable
final class ServerCopyDraft: Identifiable {
    let server: ServerReview
    let keys: [String]
    let photos: [RemotePhoto]
    let scope: String
    let generation: UUID
    let defaultSlug: String
    let date: Date
    let timeZone: TimeZone
    let nested: Bool
    private let counts: [CopyPhotoComponents: Int]
    var path: [String]
    var parent: RemoteCopyParent?
    var options: CopyPhotoOptions
    var primaryOnly: Bool
    var sidecars: Bool
    var keepSubfolders: Bool
    var saveTemplate = false
    var issue: String?
    var browsing = UUID()

    init(server: ServerReview, scope: String, keys: [String], photos: [RemotePhoto],
         date: Date = Date(), timeZone: TimeZone = .current) {
        self.server = server
        self.keys = keys
        self.photos = photos
        self.scope = scope
        generation = server.generation
        self.date = date
        self.timeZone = timeZone
        path = server.path
        defaultSlug = CopyPhotoOptions.folderSlug(server.path.last ?? server.shareName)
        options = CopyPhotoOptions(destination: .chooseEachTime, subfolderPattern: "Edit", slug: defaultSlug)
        primaryOnly = !server.includeCompanions
        sidecars = server.includeCompanions
        nested = photos.contains { !$0.relativeFolder.isEmpty }
        keepSubfolders = nested
        // Sidecar and naming choices never change how many photos match.
        // Keep typing in the folder name independent of selection size.
        counts = Dictionary(uniqueKeysWithValues: CopyPhotoComponents.allCases.map { choice in
            let selection = ServerFileSelection(choice, sidecars: false)
            return (choice, photos.count { selection.transfer($0) != nil })
        })
    }

    func count(_ choice: CopyPhotoComponents?) -> Int {
        choice.flatMap { counts[$0] } ?? photos.count
    }

    var current: Bool {
        server.workspace?.serverReview === server && server.copyScope == scope && server.generation == generation &&
        server.supportsCopyPhotos && server.canEdit && server.canNavigate &&
        zip(keys, photos).allSatisfy { server.rows[$0.0] == $0.1 }
    }

    var choice: CopyPhotoComponents? {
        get { primaryOnly ? nil : options.components }
        set { primaryOnly = newValue == nil; options.components = newValue ?? .both }
    }

    func items(_ choice: CopyPhotoComponents?) -> [(String, RemoteCopyPlan.Item)] {
        let selection = ServerFileSelection(choice, sidecars: sidecars)
        return zip(keys, photos).compactMap { key, row in
            guard let match = selection.transfer(row) else { return nil }
            return (key, RemoteCopyPlan.Item(row, names: match.files.map(\.name)))
        }
    }

    func folderName() throws -> String? {
        let name = try options.destinationSubfolder(on: date, timeZone: timeZone)
        guard name.map(SlugWire.isLeaf) != false else { throw RemoteError("Enter one visible folder name.") }
        return name
    }

    var problem: String? {
        if !current { return "The source changed. Close this sheet and check the selection." }
        if count(choice) == 0 { return "No matching photos. Choose other files to copy." }
        do {
            if try folderName() == nil && server.path == path {
                return "Choose another folder or enter a new folder name."
            }
        } catch { return error.localizedDescription }
        return issue
    }

    var templates: [ServerCopyTemplate] {
        (server.workspace?.saved.serverCopyTemplates ?? []).filter { $0.scope == scope && $0.parent.starts(with: server.basePath) }
    }

    var localTemplates: [CopyPhotoOptions] {
        CopyPhotoOptions.templates(server.workspace?.saved.copyPhotoPresets ?? [], slug: defaultSlug, includeDefaults: true)
    }

    func apply(_ template: ServerCopyTemplate) {
        guard template.scope == scope, template.parent.starts(with: server.basePath) else { return }
        path = template.parent
        options = template.options
        if options.slug.isEmpty { options.slug = defaultSlug }
        primaryOnly = template.primaryOnly
        sidecars = template.sidecars
        keepSubfolders = nested && template.keepSubfolders
    }

    func apply(_ template: CopyPhotoOptions) {
        options = CopyPhotoOptions(destination: .chooseEachTime, subfolderPattern: template.subfolderPattern,
                                   slug: template.slug, components: template.components, completion: template.completion)
        primaryOnly = false
        sidecars = true
    }

    func remove(_ template: ServerCopyTemplate) {
        guard let workspace = server.workspace, template.scope == scope else { return }
        workspace.saved.serverCopyTemplates?.removeAll { $0 == template }
        workspace.saveWorkspace()
    }

    @discardableResult
    func submit() -> Task<Void, Never>? {
        guard let workspace = server.workspace, workspace.serverCopyDraft === self,
              let parent, parent.path == path, problem == nil else { return nil }
        let folder: String?
        do { folder = try folderName() }
        catch { issue = error.localizedDescription; return nil }
        let selected = items(choice)
        let plan = RemoteCopyPlan(parent: parent, subfolder: folder, keepSubfolders: keepSubfolders,
                                  items: selected.map(\.1))
        guard let work = server.enqueue(.edit, patch: XMPPatch(), keys: selected.map(\.0), files: .copy(plan),
                                        openCopies: options.completion == .open) else { return nil }
        if saveTemplate {
            var settings = options
            if settings.slug == defaultSlug { settings.slug = "" }
            var stored = workspace.saved.serverCopyTemplates ?? []
            stored.removeAll { $0.scope == scope && $0.parent == path && $0.options.subfolderPattern == settings.subfolderPattern }
            stored.insert(.init(scope: scope, parent: path, options: settings, primaryOnly: primaryOnly,
                                sidecars: sidecars, keepSubfolders: keepSubfolders), at: 0)
            workspace.saved.serverCopyTemplates = stored
            workspace.saveWorkspace()
        }
        server.message = nil
        workspace.serverCopyDraft = nil
        return work
    }
}

/// Copy and Move must use the same worker-issued destination and stay
/// underneath the current shortcut even when a saved path goes stale.
@MainActor
protocol ServerDestination: AnyObject, Observable {
    var server: ServerReview { get }
    var current: Bool { get }
    var path: [String] { get set }
    var parent: RemoteCopyParent? { get set }
    var issue: String? { get set }
    var browsing: UUID { get set }
    var excluded: [String]? { get }
}

extension ServerCopyDraft: ServerDestination {
    var excluded: [String]? { nil }
}

extension ServerDestination {
    func browse(_ target: [String]) async {
        let attempt = UUID()
        browsing = attempt
        parent = nil
        issue = nil
        do {
            guard target.starts(with: server.basePath), current else {
                throw RemoteError("Choose a destination again from the current folder.")
            }
            let response = try await server.client.command(.copyParent(path: target))
            guard attempt == browsing, !Task.isCancelled else { return }
            guard case .copyParent(let result) = response, result.path == target,
                  result.children.allSatisfy(SlugWire.isLeaf) else { throw RemoteError("Check the destination folder.") }
            parent = result
        } catch {
            if browsing == attempt && !Task.isCancelled { issue = error.localizedDescription }
        }
    }
}
