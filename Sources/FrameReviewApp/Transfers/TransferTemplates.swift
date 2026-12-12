import Foundation
import FrameReviewCore

extension TransferDraft {
    /// Follow the sheet that supplied the selection, even if another tab becomes active.
    var folderSlug: String {
        guard let name = source?.url.lastPathComponent else { return "" }
        // Ingest's standard folder convention is YYYYMMDD_slug.
        if let split = name.firstIndex(of: "_"), name[..<split].count == 8, name[..<split].allSatisfy(\.isNumber) {
            let suffix = name[name.index(after: split)...]
            if !suffix.isEmpty { return String(suffix) }
        }
        return name
    }
}

extension CopyDraft {
    func copyTemplate(_ stored: CopyPhotoOptions) -> CopyPhotoOptions {
        var options = stored.copyOnly
        if options.slug.isEmpty { options.slug = folderSlug }
        return options
    }

    var storedCopyOptions: CopyPhotoOptions {
        var options = copyOptions
        if options.slug == folderSlug { options.slug = "" }
        return options
    }

    func folderName(for options: CopyPhotoOptions) throws -> String {
        guard let name = try options.destinationSubfolder(on: namingDate, timeZone: namingTimeZone) else {
            throw TransferNamingError.missingSubfolder
        }
        return name
    }

    var copyIssue: String? {
        do { _ = try folderName(for: copyOptions) }
        catch { return error.localizedDescription }
        guard copyCaptures.contains(where: copyOptions.includes) else {
            return copyOptions.components == .rawOnly ? "No RAW files selected." : "No JPG files selected."
        }
        return nil
    }

    func copyTemplates(_ saved: [CopyPhotoPreset]) -> [CopyPhotoOptions] {
        var choices = saved.map { copyTemplate($0.options) }
        if canCopyToSource {
            for (pattern, type) in [("Edit", CopyPhotoComponents.both), ("Selects", .both),
                                    ("{date}_{slug}", .both), ("{slug}_JPG", .jpegOnly), ("{slug}_RAW", .rawOnly)] {
                let option = copyTemplate(CopyPhotoOptions(destination: .sourceSubfolder, subfolderPattern: pattern,
                                                           components: type, completion: .open))
                if !choices.contains(where: { $0.sameDestination(as: option) }) { choices.append(option) }
            }
        }
        return choices
    }
}

extension RenameDraft {
    func renameTemplates(_ saved: [RenameTemplate]) -> [RenameTemplate] {
        var choices = saved
        for prefix in ["", "{slug}_", "{date}_{slug}_"] where !choices.contains(where: { $0.prefix == prefix }) {
            choices.append(RenameTemplate(prefix: prefix, number: "0001"))
        }
        return choices
    }

    func example(for template: RenameTemplate) -> String? {
        guard let file = renameCaptures.first?.primary.url,
              let recipe = try? template.recipe(on: namingDate, in: namingTimeZone, slug: renameSlug) else { return nil }
        return try? recipe.filename(groupOffset: 0, extension: file.pathExtension)
    }
}

extension CopyPhotoOptions {
    func sameDestination(as other: Self) -> Bool {
        destination == other.destination && chosenFolderPath == other.chosenFolderPath
            && subfolderPattern == other.subfolderPattern
    }
}

extension Workspace {
    func saveDestinationTemplate(_ draft: CopyDraft) {
        guard canEditTransferDraft(draft), draft.copyIssue == nil, draft.copyDestinationRoot != nil else { return }
        let options = draft.storedCopyOptions.copyOnly
        var presets = saved.copyPhotoPresets ?? []
        if let index = presets.firstIndex(where: { $0.options.copyOnly.sameDestination(as: options) }) {
            presets[index].options = options
        } else {
            let path = options.chosenFolderPath ?? "Current Folder"
            presets.append(CopyPhotoPreset(name: path + "/" + options.subfolderPattern, options: options))
        }
        saved.copyPhotoPresets = presets
        saveWorkspace()
    }

    func saveRenameTemplate(_ draft: RenameDraft) {
        guard canEditTransferDraft(draft), draft.renameIssue == nil else { return }
        var templates = saved.renameTemplates ?? []
        if let index = templates.firstIndex(where: { $0.prefix == draft.prefix }) {
            templates[index] = draft.renameTemplate
        } else {
            templates.append(draft.renameTemplate)
        }
        saved.renameTemplates = templates
        saveWorkspace()
    }
}
