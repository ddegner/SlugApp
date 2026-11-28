import Foundation

struct WorkspaceStateNotice: Identifiable, LocalizedError {
    let title: String
    let message: String
    let fileURL: URL
    let blocksSaving: Bool

    var id: URL { fileURL }
    var errorDescription: String? { message }
}

struct WorkspaceStateFile {
    struct Load<Value> {
        let value: Value
        var notice: WorkspaceStateNotice? = nil

        var writeBlock: WorkspaceStateNotice? {
            notice.flatMap { $0.blocksSaving ? $0 : nil }
        }
    }

    private struct FileContents {
        let data: Data
        let modified: Date?
    }

    let url: URL
    let name: String

    var backupURL: URL { url.deletingPathExtension().appendingPathExtension("backup.json") }

    func load<Value: Codable>(
        default defaultValue: Value, prepareRestored: (inout Value) -> Bool = { _ in false }
    ) -> Load<Value> {
        let original: FileContents?
        do {
            original = try read(url)
        } catch {
            return blocked(defaultValue, error: error)
        }
        if let original, let value = try? decode(Value.self, from: original) {
            return Load(value: value)
        }

        var recoveryURL: URL?
        do {
            if let original {
                let target = datedRecoveryURL()
                try FileManager.default.copyItem(at: url, to: target)
                guard try Data(contentsOf: target) == original.data else { throw StateFileError.fileChanged }
                recoveryURL = target
            }

            if let backup = try read(backupURL), var value = try? decode(Value.self, from: backup) {
                let pausedRules = prepareRestored(&value)
                let data = pausedRules ? try JSONEncoder().encode(value) : backup.data
                try replace(with: data, matching: original)
                let datedBackup = backup.modified.map { " from \($0.formatted(date: .abbreviated, time: .shortened))" } ?? ""
                let ruleNotice = pausedRules ? " Review and enable each restored rule in Settings → Auto Ingest." : ""
                let preserved = recoveryURL.map { " The original was preserved at \($0.path)." } ?? ""
                return Load(value: value, notice: WorkspaceStateNotice(
                    title: "Restored \(name)",
                    message: "Frame Review restored a backup\(datedBackup).\(preserved)\(ruleNotice)",
                    fileURL: recoveryURL ?? backupURL, blocksSaving: false
                ))
            }

            guard let recoveryURL else { return Load(value: defaultValue) }
            try replace(with: JSONEncoder().encode(defaultValue), matching: original)
            return Load(value: defaultValue, notice: WorkspaceStateNotice(
                title: "Reset \(name)",
                message: "Frame Review could not read the saved \(name) and opened with defaults. The original was preserved at \(recoveryURL.path).",
                fileURL: recoveryURL, blocksSaving: false
            ))
        } catch {
            return blocked(defaultValue, error: error, recoveryURL: recoveryURL)
        }
    }

    func save<Value: Codable>(_ value: Value) throws {
        let data = try JSONEncoder().encode(value)
        let current = try read(url)
        if let current {
            _ = try decode(Value.self, from: current)
            let backup = try read(backupURL)
            if backup?.data != current.data { try current.data.write(to: backupURL, options: .atomic) }
        } else if let backup = try read(backupURL), (try? decode(Value.self, from: backup)) != nil {
            // Preserve the last saved snapshot if the active file went missing while the app was open.
        } else {
            _ = try JSONDecoder().decode(Value.self, from: data)
            try data.write(to: backupURL, options: .atomic)
        }
        try replace(with: data, matching: current)
    }

    private func read(_ url: URL) throws -> FileContents? {
        let attributes: [FileAttributeKey: Any]
        do {
            attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return nil
        }
        guard attributes[.type] as? FileAttributeType == .typeRegular else {
            throw StateFileError.notRegularFile(url)
        }
        return FileContents(data: try Data(contentsOf: url), modified: attributes[.modificationDate] as? Date)
    }

    private func decode<Value: Decodable>(_ type: Value.Type, from contents: FileContents) throws -> Value {
        try JSONDecoder().decode(type, from: contents.data)
    }

    private func replace(with data: Data, matching expected: FileContents?) throws {
        guard try read(url)?.data == expected?.data else { throw StateFileError.fileChanged }
        try data.write(to: url, options: .atomic)
    }

    private func datedRecoveryURL() -> URL {
        let date = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        return url.deletingPathExtension().appendingPathExtension("recovery-\(date)-\(UUID().uuidString).json")
    }

    private func blocked<Value>(_ value: Value, error: any Error, recoveryURL: URL? = nil) -> Load<Value> {
        let preserved = recoveryURL.map { " A copy was preserved at \($0.path)." } ?? ""
        return Load(value: value, notice: WorkspaceStateNotice(
            title: "Couldn’t open \(name)",
            message: "Saving \(name) is paused. \(error.localizedDescription)\(preserved)\n\(url.path)\nReopen Frame Review after fixing access to the file and its folder.",
            fileURL: recoveryURL ?? url, blocksSaving: true
        ))
    }

    private enum StateFileError: LocalizedError {
        case notRegularFile(URL)
        case fileChanged

        var errorDescription: String? {
            switch self {
            case .notRegularFile(let url): "\(url.lastPathComponent) is not a regular file."
            case .fileChanged: "The file changed before the new state could be saved."
            }
        }
    }
}
