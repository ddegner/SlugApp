import Foundation
import Security
import SwiftUI

enum GeoapifySettings {
    static let enabledPreferenceKey = "locationData.geoapifyFallbackEnabled"

    static func configuredAPIKey(defaults: UserDefaults = .standard) throws -> String? {
        guard defaults.bool(forKey: enabledPreferenceKey) else { return nil }
        var query = keychainItem
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status != errSecItemNotFound else { throw KeyError.missing }
        guard status == errSecSuccess, let bytes = result as? Data,
              let value = String(data: bytes, encoding: .utf8), !value.isEmpty else {
            throw KeyError.read
        }
        return value
    }

    fileprivate static func hasSavedAPIKey() throws -> Bool {
        var query = keychainItem
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        let status = SecItemCopyMatching(query as CFDictionary, nil)
        if status == errSecItemNotFound { return false }
        guard status == errSecSuccess else { throw KeyError.read }
        return true
    }

    fileprivate static func saveAPIKey(_ value: String) throws {
        let key = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, key.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil else {
            throw KeyError.invalid
        }
        let data = Data(key.utf8)
        var item = keychainItem
        item[kSecValueData as String] = data
        item[kSecAttrLabel as String] = "Frame Review Geoapify API Key"
        let status = SecItemAdd(item as CFDictionary, nil)
        if status == errSecDuplicateItem {
            let changes = [kSecValueData as String: data]
            guard SecItemUpdate(keychainItem as CFDictionary, changes as CFDictionary) == errSecSuccess else {
                throw KeyError.save
            }
        } else if status != errSecSuccess {
            throw KeyError.save
        }
    }

    fileprivate static func removeAPIKey() throws {
        let status = SecItemDelete(keychainItem as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeyError.remove }
    }

    private static var keychainItem: [String: Any] {
        let bundleID = Bundle.main.bundleIdentifier ?? "com.degner.framereview.development"
        // File-based macOS Keychain supports local and Developer ID builds without a provisioning profile.
        return [kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: "\(bundleID).geoapify",
                kSecAttrAccount as String: "api-key"]
    }

    private enum KeyError: LocalizedError {
        case missing, invalid, read, save, remove

        var errorDescription: String? {
            switch self {
            case .missing: "Add a Geoapify API key in Location Data to look up cities online."
            case .invalid: "Enter a Geoapify API key without spaces."
            case .read: "Couldn’t read the Geoapify API key from the macOS Keychain."
            case .save: "Couldn’t save the Geoapify API key to the macOS Keychain."
            case .remove: "Couldn’t remove the Geoapify API key from the macOS Keychain."
            }
        }
    }
}

struct GeoapifyLocationSettings: View {
    let onChange: () -> Void
    @AppStorage(GeoapifySettings.enabledPreferenceKey) private var enabled = false
    @State private var keyInput = ""
    @State private var hasKey = false
    @State private var working = true
    @State private var message: String?

    var body: some View {
        Section("Online Fallback") {
            Toggle("Look up missing cities online", isOn: Binding(get: { enabled && hasKey }, set: { value in
                enabled = value
                onChange()
            }))
            .disabled(!hasKey || working)

            Text("Ingest sends GPS coordinates to Geoapify when an offline city match is unavailable. High-confidence results can fill in the city.")
                .foregroundStyle(.secondary)
            HStack {
                SecureField(hasKey ? "Replacement API key" : "Geoapify API key", text: $keyInput)
                Button(hasKey ? "Replace Key" : "Save Key", action: saveKey)
                    .disabled(working || keyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                if hasKey {
                    Button("Remove Key", role: .destructive, action: removeKey).disabled(working)
                }
            }
            .buttonStyle(.bordered)
            if hasKey { Text("API key saved in the macOS Keychain").foregroundStyle(.secondary) }
            if let message { Text(message).foregroundStyle(.orange) }
            Link("Get a Geoapify API Key", destination: URL(string: "https://www.geoapify.com/get-started-with-maps-api/")!)
            HStack {
                Link("Powered by Geoapify", destination: URL(string: "https://www.geoapify.com/")!)
                Link("© OpenStreetMap contributors", destination: URL(string: "https://www.openstreetmap.org/copyright")!)
            }
            .font(.caption)
        }
        .task {
            await updateKeyState {
                try GeoapifySettings.hasSavedAPIKey()
            }
        }
        .onDisappear { keyInput = "" }
    }

    private func saveKey() {
        let key = keyInput
        keyInput = ""
        Task {
            await updateKeyState {
                try GeoapifySettings.saveAPIKey(key)
                return true
            }
        }
    }

    private func removeKey() {
        keyInput = ""
        Task {
            await updateKeyState(notify: true) {
                try GeoapifySettings.removeAPIKey()
                return false
            }
        }
    }

    private func updateKeyState(notify: Bool = false, _ readOrUpdate: @escaping @Sendable () throws -> Bool) async {
        working = true
        message = nil
        defer { working = false }
        do {
            hasKey = try await Task.detached(priority: .userInitiated, operation: readOrUpdate).value
            if !hasKey { enabled = false }
            if notify { onChange() }
        } catch {
            message = error.localizedDescription
        }
    }
}
