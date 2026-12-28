import AppKit
import FrameReviewCore

/// A Mac filing destination. Save the two download-only file choices without
/// changing Copy Photos templates or the server's Include Companions default.
struct ServerDownloadTemplate: Codable, Equatable {
    var options: CopyPhotoOptions
    var primaryOnly: Bool
    var sidecars: Bool
    var keepSubfolders: Bool?

    var title: String {
        let folder = options.chosenFolderPath.map { ($0 as NSString).abbreviatingWithTildeInPath }
        return [folder, options.subfolderPattern].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "/")
    }
}

extension Workspace {
    func rememberDownloadTemplate(_ template: ServerDownloadTemplate, parent: FolderLease) {
        access.remember(parent, asRecent: false)
        var stored = saved.downloadTemplates ?? []
        stored.removeAll { $0.options.sameDestination(as: template.options) }
        stored.insert(template, at: 0)
        saved.downloadTemplates = stored
        saveWorkspace()
    }

    func removeDownloadTemplate(_ template: ServerDownloadTemplate) {
        saved.downloadTemplates?.removeAll { $0 == template }
        if saved.downloadTemplates?.isEmpty == true { saved.downloadTemplates = nil }
        saveWorkspace()
    }
}

extension ServerDownloadPicker {
    /// Use the same run date, folder variables and filename checks as Copy
    /// Photos. A blank pattern means the folder chosen in the panel itself.
    func options(in parent: URL) -> CopyPhotoOptions {
        CopyPhotoOptions(destination: .chosenFolder, chosenFolderPath: parent.standardizedFileURL.path,
                         subfolderPattern: pattern.stringValue.trimmingCharacters(in: .whitespacesAndNewlines),
                         slug: slug.stringValue, components: components ?? .both,
                         completion: openSheet.state == .on ? .open : .none)
    }

    func template(in parent: URL) -> ServerDownloadTemplate {
        var options = options(in: parent)
        if options.slug == defaultSlug { options.slug = "" }
        return ServerDownloadTemplate(options: options, primaryOnly: components == nil, sidecars: includesSidecars,
                                      keepSubfolders: subfolders.isHidden ? nil : subfolders.state == .on)
    }

    func subfolder(in parent: URL) throws -> String? {
        guard parent.isFileURL, let choice = files.selectedItem, choice.isEnabled else {
            throw RemoteError("Choose a folder and a file type that matches the selection.")
        }
        if let warning = templateWarning { throw RemoteError(warning) }
        return try options(in: parent).destinationSubfolder(on: namingDate, timeZone: namingTimeZone)
    }

    func apply(_ template: ServerDownloadTemplate) {
        let options = template.options
        guard let index = ServerFileSelection.choices.firstIndex(of: template.primaryOnly ? nil : options.components),
              files.item(at: index)?.isEnabled == true else {
            templateWarning = "No matching photos. Choose another template."
            updatePreview()
            return
        }
        templateWarning = nil
        suggestedParent = nil
        if let path = options.chosenFolderPath, options.destination == .chosenFolder {
            if let parent = try? workspace?.access.restoredDestination(at: path) {
                suggestedParent = parent
                panel?.directoryURL = parent.url
            } else {
                templateWarning = "Saved folder unavailable. Choose Templates → Use Selected Folder."
            }
        }
        files.selectItem(at: index)
        sidecars.state = template.sidecars ? .on : .off
        if !subfolders.isHidden { subfolders.state = template.keepSubfolders == false ? .off : .on }
        pattern.stringValue = options.subfolderPattern
        slug.stringValue = options.slug.isEmpty ? defaultSlug : options.slug
        openSheet.state = options.completion == .open ? .on : .off
        updatePreview()
    }

    func useSelectedFolder() {
        suggestedParent = nil
        templateWarning = nil
        updatePreview()
    }

    func updatePreview() {
        slug.isEnabled = pattern.stringValue.contains("{slug}")
        var problem = templateWarning
        if problem == nil {
            do {
                let folder = try subfolder(in: panel?.directoryURL ?? URL(filePath: "/"))
                preview.stringValue = folder.map { "Save in the subfolder “\($0)”" } ?? "Save in the selected folder"
            } catch {
                problem = error.localizedDescription
            }
        }
        if let problem { preview.stringValue = problem }
        preview.textColor = problem == nil ? .secondaryLabelColor : .systemRed
        preview.toolTip = preview.stringValue
    }

    func controlTextDidChange(_ obj: Notification) { updatePreview() }

    func panel(_ sender: Any, validate url: URL) throws {
        _ = try subfolder(in: url)
    }

    private func addTemplate(_ template: ServerDownloadTemplate, to menu: NSMenu, title: String? = nil,
                             copy: Bool = false) {
        let action = copy ? #selector(chooseCopyTemplate(_:)) : #selector(chooseTemplate(_:))
        let item = menu.addItem(withTitle: title ?? template.title, action: action, keyEquivalent: "")
        item.target = self
        item.representedObject = template
        let type = template.primaryOnly ? "Primary file" : template.options.components.title
        item.toolTip = "\(template.title) • \(type)"
        if let index = ServerFileSelection.choices.firstIndex(of: template.primaryOnly ? nil : template.options.components) {
            item.isEnabled = files.item(at: index)?.isEnabled == true
        }
    }

    func templateMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(withTitle: "Templates", action: nil, keyEquivalent: "")
        let saved = workspace?.saved.downloadTemplates ?? []
        if !saved.isEmpty {
            menu.addItem(.sectionHeader(title: "Downloads"))
            for template in saved { addTemplate(template, to: menu) }
        }
        menu.addItem(.sectionHeader(title: "Copy Photos"))
        let presets = workspace?.saved.copyPhotoPresets ?? []
        let copies = CopyPhotoOptions.templates(presets, slug: defaultSlug, includeDefaults: true)
        for (index, options) in copies.enumerated() {
            let choice = ServerDownloadTemplate(options: options, primaryOnly: false, sidecars: includesSidecars,
                                                keepSubfolders: subfolders.state == .on)
            let title = index < presets.count ? presets[index].name : nil
            addTemplate(choice, to: menu, title: title, copy: true)
        }
        menu.addItem(.separator())
        let reset = menu.addItem(withTitle: "Use Selected Folder", action: #selector(resetParent), keyEquivalent: "")
        reset.target = self
        if !saved.isEmpty {
            let remove = menu.addItem(withTitle: "Delete Download Template", action: nil, keyEquivalent: "")
            let options = NSMenu()
            for template in saved {
                let item = options.addItem(withTitle: template.title, action: #selector(deleteTemplate(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = template
            }
            remove.submenu = options
        }
        return menu
    }

    @objc private func resetParent() { useSelectedFolder() }

    @objc private func chooseTemplate(_ sender: NSMenuItem) {
        if let template = sender.representedObject as? ServerDownloadTemplate { apply(template) }
    }

    @objc private func chooseCopyTemplate(_ sender: NSMenuItem) {
        guard var template = sender.representedObject as? ServerDownloadTemplate else { return }
        template.sidecars = includesSidecars
        template.keepSubfolders = subfolders.state == .on
        apply(template)
    }

    @objc private func insertVariable(_ sender: NSMenuItem) {
        guard let variable = sender.representedObject as? String else { return }
        if let editor = pattern.currentEditor() as? NSTextView {
            editor.insertText(variable, replacementRange: editor.selectedRange())
        } else {
            pattern.stringValue += variable
        }
        updatePreview()
    }

    @objc private func deleteTemplate(_ sender: NSMenuItem) {
        guard let template = sender.representedObject as? ServerDownloadTemplate else { return }
        workspace?.removeDownloadTemplate(template)
        templates.menu = templateMenu()
    }

    func filingControls() -> NSStackView {
        let group = NSStackView()
        group.orientation = .vertical
        group.alignment = .leading
        group.spacing = 5
        templates.menu = templateMenu()
        templates.setAccessibilityLabel("Choose a download or copy template")
        pattern.placeholderString = "Subfolder (optional)"
        slug.toolTip = "Name used for {slug}. The default comes from the server folder."
        pattern.toolTip = "Use {date} for today and {slug} for the shoot name."
        for (field, label, width) in [(pattern, "Subfolder pattern", 168.0), (slug, "Slug", 94.0)] {
            field.delegate = self
            field.setAccessibilityLabel(label)
            field.widthAnchor.constraint(equalToConstant: width).isActive = true
            field.cell?.isScrollable = true
        }
        let variables = NSPopUpButton(frame: .zero, pullsDown: true)
        variables.setAccessibilityLabel("Insert a folder variable")
        variables.addItem(withTitle: "{ }")
        for (label, variable) in [("Date", "{date}"), ("Slug", "{slug}")] {
            let item = variables.menu?.addItem(withTitle: label, action: #selector(insertVariable(_:)), keyEquivalent: "")
            item?.target = self
            item?.representedObject = variable
        }
        let row = NSStackView(views: [templates, pattern, variables, NSTextField(labelWithString: "Slug"), slug])
        row.alignment = .firstBaseline
        group.addArrangedSubview(row)
        preview.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        preview.lineBreakMode = .byTruncatingMiddle
        group.addArrangedSubview(preview)
        preview.widthAnchor.constraint(equalTo: row.widthAnchor).isActive = true
        updatePreview()
        return group
    }
}
