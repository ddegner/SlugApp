import Foundation
import FrameReviewCore
import Security
import SwiftUI

enum GeoapifySettings {
    static let enabledPreferenceKey = "locationData.geoapifyFallbackEnabled"

    static func configuredAPIKey(defaults: UserDefaults = .standard) throws -> String? {
        guard defaults.bool(forKey: enabledPreferenceKey) else { return nil }
        return try storedAPIKey()
    }

    fileprivate static func hasSavedAPIKey() throws -> Bool {
        try storedAPIKey() != nil
    }

    private static func storedAPIKey() throws -> String? {
        var query = keychainItem
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status != errSecItemNotFound else { return nil }
        guard status == errSecSuccess else { throw KeyError.read(status) }
        guard let bytes = result as? Data, let value = String(data: bytes, encoding: .utf8), !value.isEmpty else {
            throw KeyError.invalidStoredValue
        }
        return value
    }

    fileprivate static func saveAPIKey(_ value: String) throws {
        let key = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, key.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil else {
            throw KeyError.invalid
        }
        let data = Data(key.utf8)
        var item = keychainItem
        item[kSecValueData as String] = data
        item[kSecAttrLabel as String] = "\(AppMetadata.displayName) Geoapify API Key"
        var status = SecItemAdd(item as CFDictionary, nil)
        if status == errSecDuplicateItem {
            let changes = [kSecValueData as String: data]
            status = SecItemUpdate(keychainItem as CFDictionary, changes as CFDictionary)
        }
        guard status == errSecSuccess else { throw KeyError.save(status) }
        guard try storedAPIKey() == key else { throw KeyError.verification }
    }

    fileprivate static func removeAPIKey() throws {
        let status = SecItemDelete(keychainItem as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeyError.remove(status) }
    }

    private static var keychainItem: [String: Any] {
        let bundleID = Bundle.main.bundleIdentifier ?? "com.degner.framereview.development"
        // File-based macOS Keychain supports local and Developer ID builds without a provisioning profile.
        return [kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: "\(bundleID).geoapify",
                kSecAttrAccount as String: "api-key"]
    }

    private enum KeyError: LocalizedError {
        case invalid, invalidStoredValue, verification
        case read(OSStatus), save(OSStatus), remove(OSStatus)

        var errorDescription: String? {
            switch self {
            case .invalid: "Enter a Geoapify API key without spaces."
            case .invalidStoredValue: "The saved Geoapify API key is unreadable. Enter the key again to replace it."
            case .verification: "Couldn’t confirm the saved Geoapify API key in the macOS Keychain."
            case .read(let status): "Couldn’t read the Geoapify API key from the macOS Keychain (error \(status))."
            case .save(let status): "Couldn’t save the Geoapify API key to the macOS Keychain (error \(status))."
            case .remove(let status): "Couldn’t remove the Geoapify API key from the macOS Keychain (error \(status))."
            }
        }
    }
}

struct GeoapifyLocationSettings: View {
    private enum Editor { case manage, enable }

    let lookupEnabled: Bool
    let onChange: () -> Void
    @Environment(\.commandGuide) private var guide
    @AppStorage(GeoapifySettings.enabledPreferenceKey) private var enabled = false
    @State private var editor: Editor?
    @State private var keyInput = ""
    @State private var hasKey = false
    @State private var working = false
    @State private var message: String?

    private var canSaveKey: Bool {
        !working && !keyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var online: Binding<Bool> {
        Binding(get: { enabled && hasKey }, set: { request in
            if request && !hasKey {
                editor = .enable
            } else {
                enabled = request
                onChange()
            }
        })
    }

    var body: some View {
        LocationSourceRow(
            source: Text("[\(CommandOption.online.title)](https://apidocs.geoapify.com/docs/geocoding/reverse-geocoding/)"),
            coverage: "Online · Reverse geocoding",
            example: Text("If no city matches offline"),
            detail: "High-confidence city matches only",
            fallback: true
        ) {
            if hasKey && editor == nil {
                Button("Key…") { editor = .manage }
                    .buttonStyle(.bordered)
                    .accessibilityLabel("Manage \(CommandOption.geoKey.title)")
            }
            Toggle("Look up missing cities online", isOn: online)
                .toggleStyle(.switch)
                .labelsHidden()
                .help("Send GPS coordinates to Geoapify only when no offline city matches.")
                .disabled(!lookupEnabled || working || editor == .enable)
                .accessibilityIdentifier("locationOnline")
                .commandOption(.online)
        }
        .task { updateKeyState { try GeoapifySettings.hasSavedAPIKey() } }
        .onChange(of: guide?.request?.id, initial: true) {
            if guide?.request?.option == .geoKey { editor = .manage }
        }
        .onDisappear { closeEditor() }

        if let editor { keyEditor(editor) }
        if let message { Text(message).foregroundStyle(Color.reviewWarning) }
        if editor != nil || (enabled && hasKey) {
            Text("[Powered by Geoapify](https://www.geoapify.com/)  ·  [© OpenStreetMap contributors](https://www.openstreetmap.org/copyright)")
                .font(.caption)
        }
    }

    private func keyEditor(_ mode: Editor) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                let label = CommandOption.geoKey.title
                Text(label).accessibilityHidden(true)
                SecureField(label, text: $keyInput)
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .reviewInputOutline()
                    .accessibilityIdentifier("locationAPIKey")
                    .commandOption(.geoKey)
                    .onSubmit(saveKey)
                if working {
                    ProgressView().controlSize(.small).accessibilityLabel("Accessing macOS Keychain")
                }
                Link("Get a Key", destination: URL(string: "https://myprojects.geoapify.com/")!)
                    .buttonStyle(.link)
                    .accessibilityLabel("Get a \(CommandOption.geoKey.title)")
            }
            HStack {
                if mode == .enable {
                    Text("Send GPS coordinates to Geoapify?")
                } else if hasKey {
                    Button("Remove Key", role: .destructive, action: removeKey)
                }
                Spacer()
                Button("Cancel", action: closeEditor).keyboardShortcut(.cancelAction)
                Button(mode == .enable ? "Enable" : hasKey ? "Replace Key" : "Save Key", action: saveKey)
                    .disabled(!canSaveKey)
            }
        }
        .buttonStyle(.bordered)
        .disabled(working)
        .padding(.leading, 20)
    }

    private func closeEditor() {
        editor = nil
        keyInput = ""
        message = nil
    }

    private func saveKey() {
        guard let editor, canSaveKey else { return }
        let key = keyInput
        updateKeyState(setEnabled: editor == .enable || (hasKey && enabled)) {
            try GeoapifySettings.saveAPIKey(key)
            return true
        }
    }

    private func removeKey() {
        updateKeyState(setEnabled: false) {
            try GeoapifySettings.removeAPIKey()
            return false
        }
    }

    private func updateKeyState(setEnabled: Bool? = nil, _ readOrUpdate: @escaping @Sendable () throws -> Bool) {
        guard !working else { return }
        working = true
        message = nil
        Task {
            defer { working = false }
            do {
                hasKey = try await Task.detached(priority: .userInitiated, operation: readOrUpdate).value
                if let setEnabled {
                    enabled = setEnabled
                    closeEditor()
                    onChange()
                }
            } catch {
                if editor == nil { editor = .manage }
                message = error.localizedDescription
            }
        }
    }
}
