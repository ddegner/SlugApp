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
    let onChange: () -> Void
    @AppStorage(GeoapifySettings.enabledPreferenceKey) private var enabled = false
    @State private var keyInput = ""
    @State private var hasKey = false
    @State private var working = false
    @State private var message: String?

    private var canSaveKey: Bool {
        !working && !keyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        Section {
            Toggle(CommandOption.online.title, isOn: $enabled)
                .commandOption(.online)
                .onChange(of: enabled) { _, _ in onChange() }
            HStack {
                let label = hasKey ? "Replacement API key" : CommandOption.geoKey.title
                Text(label).accessibilityHidden(true)
                SecureField(label, text: $keyInput)
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .reviewInputOutline()
                    .commandOption(.geoKey)
                    .onSubmit(saveKey)
                    .disabled(working)
                Button(hasKey ? "Replace Key" : "Save Key", action: saveKey)
                    .disabled(!canSaveKey)
                if hasKey {
                    Button("Remove Key", role: .destructive, action: removeKey).disabled(working)
                }
                if working {
                    ProgressView().controlSize(.small).accessibilityLabel("Accessing macOS Keychain")
                }
                Link("Get a Key", destination: URL(string: "https://www.geoapify.com/get-started-with-maps-api/")!)
                    .buttonStyle(.link)
                    .accessibilityLabel("Get a Geoapify API Key")
            }
            .buttonStyle(.bordered)
            if hasKey { Text("API key saved in the macOS Keychain").foregroundStyle(.secondary) }
            if let message { Text(message).foregroundStyle(.orange) }
        } header: {
            Text("Online Fallback")
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                Text("Online lookup sends GPS coordinates to Geoapify only when no offline city matches.")
                if enabled && !working && !hasKey {
                    Text("Add a Geoapify API key to start looking up missing cities.")
                }
                Text("[Powered by Geoapify](https://www.geoapify.com/)  ·  [© OpenStreetMap contributors](https://www.openstreetmap.org/copyright)")
            }
        }
        .task {
            updateKeyState {
                try GeoapifySettings.hasSavedAPIKey()
            }
        }
        .onDisappear { keyInput = "" }
    }

    private func saveKey() {
        guard canSaveKey else { return }
        let key = keyInput
        updateKeyState(notify: true) {
            try GeoapifySettings.saveAPIKey(key)
            return true
        }
    }

    private func removeKey() {
        updateKeyState(notify: true) {
            try GeoapifySettings.removeAPIKey()
            return false
        }
    }

    private func updateKeyState(notify: Bool = false, _ readOrUpdate: @escaping @Sendable () throws -> Bool) {
        guard !working else { return }
        working = true
        message = nil
        Task {
            defer { working = false }
            do {
                hasKey = try await Task.detached(priority: .userInitiated, operation: readOrUpdate).value
                if notify {
                    keyInput = ""
                    onChange()
                }
            } catch {
                message = error.localizedDescription
            }
        }
    }
}
