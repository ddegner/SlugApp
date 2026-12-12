import AppKit
import FrameReviewCore

/// A panel and its owning transfer stay paired through dismissal and delayed callbacks.
struct FolderPicker {
    let panel: NSOpenPanel
    let draftID: UUID?

    init(panel: NSOpenPanel, draftID: UUID? = nil) {
        self.panel = panel
        self.draftID = draftID
    }
}

extension Workspace {
    func registerTransferPicker(_ picker: NSOpenPanel, for draft: TransferDraft) -> NSWindow? {
        guard folderPicker == nil, externalEditorPicker == nil, canEditTransferDraft(draft), let window = transferWindow(for: draft),
              window.isVisible, window.attachedSheet == nil else { return nil }
        folderPicker = FolderPicker(panel: picker, draftID: draft.id)
        return window
    }

    func finishFolderPicker(_ picker: NSOpenPanel, for draft: TransferDraft?) -> Bool {
        guard folderPicker?.panel === picker, folderPicker?.draftID == draft?.id else { return false }
        folderPicker = nil
        return draft.map(canEditTransferDraft) ?? true
    }

    func pickFolder(
        _ title: String, prompt: String = "Choose Folder", profile: FolderOpenProfile? = nil,
        transferDraft: TransferDraft? = nil,
        onChoice: @escaping @MainActor (URL) -> Void
    ) {
        pickFolders(title, prompt: prompt, profile: profile, transferDraft: transferDraft) { urls in
            if let first = urls.first { onChoice(first) }
        }
    }

    func pickFolders(
        _ title: String, prompt: String, startingAt: URL? = nil, multiple: Bool = false,
        allowingNewFolders: Bool = true, message: String? = nil,
        profile: FolderOpenProfile? = nil, transferDraft: TransferDraft? = nil, onCancel: (@MainActor () -> Void)? = nil,
        onChoice: @escaping @MainActor ([URL]) -> Void
    ) {
        guard folderPicker == nil, externalEditorPicker == nil else { onCancel?(); return }
        let picker = NSOpenPanel()
        picker.title = title
        picker.prompt = prompt
        picker.directoryURL = startingAt
        picker.canChooseDirectories = true
        picker.canChooseFiles = false
        picker.allowsMultipleSelection = multiple
        picker.canCreateDirectories = allowingNewFolders
        if let message { picker.message = message }
        let presentingWindow: NSWindow?
        if let transferDraft {
            guard let owner = registerTransferPicker(picker, for: transferDraft) else { onCancel?(); return }
            presentingWindow = owner
        } else {
            presentingWindow = nil
            folderPicker = FolderPicker(panel: picker)
        }
        let finish: @Sendable (NSApplication.ModalResponse) -> Void = { [weak self, weak picker] response in
            MainActor.assumeIsolated {
                guard let self, let picker, self.finishFolderPicker(picker, for: transferDraft) else { return }
                if response == .OK { profile?.record(.pickerAccepted) }
                let urls = picker.urls
                if response == .OK, !urls.isEmpty { onChoice(urls) }
                else { onCancel?() }
            }
        }
        if let presentingWindow { picker.beginSheetModal(for: presentingWindow, completionHandler: finish) }
        else { picker.begin(completionHandler: finish) }
    }
}
