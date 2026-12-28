import Foundation
import FrameReviewCore

struct ExportResolution: Sendable, Equatable {
    var replacements: [String: String] = [:]
    var separate = false
}

struct ExportValuePrompt: Error, Identifiable, Sendable {
    let id = UUID()
    let mixed: [String]
    let missingFiles: [String: [String]]
    let purposes: [String: String]
    let separate: Bool
    var missing: [String] { missingFiles.keys.sorted() }
    var keys: [String] { Array(Set(missing + mixed)).sorted() }
}

/// Freeze the destination, naming choices and approved disclosures before waiting for saves.
struct ExportNaming: Sendable, Equatable {
    static let common = ["folder", "parentfolder", "client", "jobid", "capturedate", "datesort",
                         "city", "state", "country", "event", "creator", "date"]
    static let fileOnly = ["original", "sequence"]
    let source: URL
    let date: Date
    let timeZone: TimeZone
    let presetName: String
    let client: String
    let target: String
    var isCatalog = false
    var templateTarget = true
    var localRoot: URL?
    var filename = ""
    var options: [String: ExportOptionValue] = [:]
    var textKeys = Set<String>()
    var subfolderKey: String?
    var directDestination: String?
    var fileTypes = Set<ExportFileType>()
    var enabled = Set<ExportMetadataField>()
    var mixed: ExportMixedValues = .ask
    var resolution = ExportResolution()
    var readOrder: MetadataReadOrder = .default

    static func validateCatalog(_ pattern: String) throws {
        let name = try TransferNaming.expand(pattern) { common.contains($0) ? "x" : nil }
        _ = try catalogStem(name)
    }

    private static func catalogStem(_ value: String) throws -> String {
        guard let name = CaptureOneCatalogRequest.normalizedName(value) else { throw TransferNamingError.invalidName }
        try TransferNaming.validateComponent(name + ".cocatalog")
        return name
    }

    private var sharedPatterns: [String] {
        var patterns = templateTarget ? [target] : []
        for key in textKeys {
            if case let .text(text) = options[key] { patterns.append(text) }
        }
        return patterns
    }

    var usesClient: Bool { enabled.contains(.client) || (sharedPatterns + [filename]).contains { $0.contains("{client}") } }

    private func fieldsRead(for tokens: Set<String>) -> Set<ExportMetadataField> {
        var fields = enabled.union(tokens.compactMap(ExportMetadataField.init(rawValue:)))
        if tokens.contains("datesort") { fields.insert(.capturedate) }
        return fields
    }

    /// Only plain file handoffs can ignore a write failure on an omitted companion.
    static func needsPhotoMetadata(_ fields: Set<ExportMetadataField>) -> Bool {
        ExportMetadataField.readsXMP(fields) || ExportMetadataField.readsOriginalImages(fields)
    }

    var filesOnly: Set<ExportFileType>? {
        guard let inputs = try? validate() else { return nil }
        return Self.needsPhotoMetadata(inputs.fields) ? nil : fileTypes
    }

    var canGroup: Bool {
        let variables = (try? Self.tokens(sharedPatterns)) ?? []
        return !variables.subtracting(["folder", "parentfolder", "client", "date"]).isEmpty
    }

    private static func tokens(_ patterns: [String], filename: Bool = false) throws -> Set<String> {
        var names = Set<String>()
        for pattern in patterns {
            _ = try TransferNaming.expand(pattern) { name in
                guard common.contains(name) || (filename && fileOnly.contains(name)) else { return nil }
                names.insert(name)
                return "x"
            }
        }
        return names
    }

    @discardableResult
    func validate() throws -> (shared: Set<String>, perFile: Set<String>, fields: Set<ExportMetadataField>) {
        let shared = try Self.tokens(sharedPatterns)
        let perFile = try Self.tokens([filename], filename: true)
        if isCatalog { try Self.validateCatalog(target) }
        if !filename.isEmpty {
            try TransferNaming.validateComponent(TransferNaming.expand(filename) { _ in "x" })
        }
        if templateTarget && !isCatalog {
            _ = try path(using: { _ in "x" })
        }
        if let subfolderKey, case let .text(pattern) = options[subfolderKey] {
            _ = try Self.remoteFolder(pattern) { _ in "x" }
        }
        return (shared, perFile, fieldsRead(for: shared.union(perFile)))
    }

    private static func remoteFolder(_ pattern: String, using value: (String) throws -> String?) throws -> String {
        let name = try TransferNaming.expand(pattern, value: value)
        try TransferNaming.validateComponent(name)
        guard !name.hasPrefix("."), !name.hasSuffix("."), !name.contains("\\"),
              name == name.trimmingCharacters(in: .whitespacesAndNewlines) else { throw TransferNamingError.invalidName }
        return name
    }

    private func path(using value: (String) throws -> String?) throws -> String {
        guard templateTarget else { return target }
        if let directDestination {
            if target == directDestination { return directDestination }
            return try Self.remoteFolder(target, using: value)
        }
        let expanded = try TransferNaming.expand(target) { token in
            guard let entry = try value(token) else { return nil }
            try TransferNaming.validateComponent(entry)
            return entry
        }
        if isCatalog { return try Self.catalogStem(expanded) }
        if let localRoot {
            guard !expanded.hasPrefix("/") else { throw TransferNamingError.invalidName }
            if expanded.isEmpty { return localRoot.path }
        }
        guard !expanded.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              expanded.rangeOfCharacter(from: .controlCharacters) == nil,
              !expanded.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else {
            throw TransferNamingError.invalidName
        }
        if let localRoot {
            let components = expanded.split(separator: "/", omittingEmptySubsequences: false)
            var folder = localRoot
            for part in components {
                try TransferNaming.validateComponent(String(part))
                folder.appendPathComponent(String(part), isDirectory: true)
            }
            return folder.path
        }
        return expanded
    }

    /// One snapshot per photo. Only requested output keys leave Frame Review.
    @concurrent func groups(_ selection: [PhotoCapture], history: FileTransferHistoryReader? = nil,
                            movingOriginals: Bool = false, remote: ServerExportInputs? = nil) async throws -> [ExportGroup] {
        let (shared, perFile, fields) = try validate()
        let tokens = shared.union(perFile)
        // A plain move carries the current XMP. Metadata used to pick a folder stays pinned.
        let captures = movingOriginals && !ExportMetadataField.readsXMP(fields)
            ? try PhotoLibrary.currentCompanions(of: selection) : selection
        let reader = XMPStore(qos: .utility)
        let base: [String: String] = ["folder": remote?.folderName ?? source.lastPathComponent,
                                     "parentfolder": remote?.parentName ?? source.deletingLastPathComponent().lastPathComponent,
                                     "folderPath": remote?.relativePath ?? source.path, "client": client, "presetName": presetName,
                                     "date": TransferNaming.day(date, in: timeZone)]
        let keys = Set(enabled.map(\.rawValue))
        var context = base.filter { keys.contains($0.key) && !$0.value.isEmpty }
        if let history, !enabled.isDisjoint(with: [.slug, .templateName]) {
            // A missing history record is not a missing destination variable.
            let available = try? await history.exportContext(for: captures, enabled: enabled)
            try Task.checkCancellation()
            if let available { context.merge(available) { existing, _ in existing } }
        }
        let separate = mixed == .separate || resolution.separate
        var missingFiles: [String: [String]] = [:]
        var conflicts = Set<String>()
        var first: [String: String] = [:]
        var photos: [[String: [String]]] = []
        let checked = tokens.subtracting(["original", "sequence"])
        for (offset, capture) in captures.enumerated() {
            try Task.checkCancellation()
            var photo = try await ExportMetadataField.photoValues(fields, for: capture,
                                                                   date: date, timeZone: timeZone, reader: reader,
                                                                   fileTypes: fileTypes, readOrder: readOrder,
                                                                   remoteOriginal: remote?.originals[offset])
            if let remote, fields.contains(.originalPaths) {
                let folder = remote.sourceFolders[offset]
                let prefix = folder == "/" ? "/" : folder + "/"
                photo["originalPaths"] = remote.originals[offset].files(matching: fileTypes).map { prefix + $0.url.lastPathComponent }
            }
            if let day = photo["capturedate"]?.first { photo["datesort"] = [day.replacingOccurrences(of: "-", with: "")] }
            for token in checked {
                let raw = (base[token] ?? photo[token]?.first ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if raw.isEmpty {
                    if resolution.replacements[token]?.isEmpty != false {
                        missingFiles[token, default: []].append(capture.filename)
                    }
                } else if shared.contains(token) {
                    if let existing = first[token], existing != raw { conflicts.insert(token) }
                    else { first[token] = raw }
                }
            }
            photos.append(photo)
        }
        // A mixture of filled and empty assignments can also be split. The
        // photographer supplies just the fallback for the unassigned captures.
        conflicts.formUnion(missingFiles.keys.filter { first[$0] != nil })
        let unresolved = conflicts.filter { resolution.replacements[$0]?.isEmpty != false }
        if !missingFiles.isEmpty || (!separate && !unresolved.isEmpty) {
            let purposes = Dictionary(uniqueKeysWithValues: missingFiles.keys.map { token in
                let purpose: String
                if templateTarget && target.contains("{\(token)}") {
                    purpose = isCatalog ? "name the catalog" : "name the destination folder"
                } else if perFile.contains(token) {
                    purpose = "name the exported files"
                } else {
                    purpose = "fill in the destination options"
                }
                return (token, purpose)
            })
            throw ExportValuePrompt(mixed: unresolved.sorted(), missingFiles: missingFiles, purposes: purposes, separate: separate)
        }
        struct Key: Hashable { let path: String; let options: [String] }
        let optionKeys = textKeys.sorted()
        var indices: [Key: Int] = [:]
        var output: [ExportGroup] = []
        for (offset, capture) in captures.enumerated() {
            try Task.checkCancellation()
            let photo = photos[offset]
            func value(_ key: String, sharedValue: Bool = true) -> String? {
                let raw = (base[key] ?? photo[key]?.first ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if raw.isEmpty || (sharedValue && !separate && shared.contains(key)) {
                    return resolution.replacements[key] ?? raw
                }
                return raw
            }
            let destination = try path { value($0) }
            var resolved = options
            var optionValues: [String] = []
            for key in optionKeys {
                guard case let .text(pattern) = options[key] else { continue }
                let text = try key == subfolderKey ? Self.remoteFolder(pattern) { value($0) }
                                                  : TransferNaming.expand(pattern) { value($0) }
                resolved[key] = .text(text)
                optionValues.append(text)
            }
            let key = Key(path: destination, options: optionValues)
            let index = indices[key] ?? output.count
            if index == output.count {
                indices[key] = index
                output.append(ExportGroup(destination: destination, options: resolved, fieldsRead: fields, context: context))
            }
            if !filename.isEmpty {
                let stem = try TransferNaming(slug: "").render(filename, for: .filename(
                    original: remote?.originals[offset].storageStem ?? capture.storageStem, offset: offset),
                                                                on: date, timeZone: timeZone) { value($0, sharedValue: false) }
                output[index].stems[capture.id] = stem
            }
            let metadata = photo.filter { keys.contains($0.key) }
            if !metadata.isEmpty { output[index].metadata[capture.id] = metadata }
            output[index].captures.append(capture)
        }
        return output
    }
}

extension ExportDraft {
    func exportNaming(for item: ExportDestination? = nil) -> ExportNaming {
        let selected = item ?? destinations.selected
        let descriptor = plugin?.descriptor
        let catalog = descriptor == nil && selected?.nativePlugin == .captureOneCatalog
        let moving = selected?.movesOriginals == true
        let folder = moving || descriptor?.effectiveDestinationKind == .folder
        let templates = moving || descriptor?.protocolVersion == 2
        let target = catalog ? (selected?.catalogName ?? "{folder}") : (folder && templates ? subfolderPattern : destination)
        return ExportNaming(source: source.url, date: namingDate, timeZone: namingTimeZone, presetName: selected?.name ?? "",
                            client: selected?.client ?? "", target: target, isCatalog: catalog,
                            templateTarget: catalog || templates, localRoot: folder && templates ? destinationSnapshot?.url : nil,
                            filename: filenamePattern, options: options,
                            textKeys: Set(descriptor?.options.filter { $0.allowsVariables == true || $0.kind == .subfolder }.map(\.key) ?? []),
                            subfolderKey: descriptor?.options.first(where: { $0.kind == .subfolder })?.key,
                            directDestination: descriptor?.directDestination, fileTypes: fileTypes,
                            enabled: enabledFields,
                            mixed: selected?.mixedValues ?? .ask, resolution: resolution, readOrder: metadataReadOrder)
    }
}
