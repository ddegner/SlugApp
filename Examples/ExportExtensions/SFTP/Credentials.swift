import AppKit
import Darwin
import Security

struct Server {
    let host: String
    let port: Int
    let account: String
    let fingerprint: String
    let keyPath: String?

    var address: String {
        let address = host.contains(":") ? "[\(host)]" : host
        return port == 22 ? address : "\(address):\(port)"
    }

    init(options: [String: String]) throws {
        let server = options["server", default: ""].trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: server.contains("://") ? server : "sftp://" + server,
                            encodingInvalidCharacters: false),
              url.scheme?.lowercased() == "sftp", url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil, ["", "/"].contains(url.path),
              !server.contains("\\"), let host = url.host(percentEncoded: false), !host.isEmpty,
              host.utf8.count <= 253, host.rangeOfCharacter(from: .controlCharacters) == nil,
              (1...65535).contains(url.port ?? 22) else {
            throw Problem("Enter an SFTP hostname, with a port if needed, in Edit Destination.")
        }
        #if LOCAL_TEST
        guard host == "127.0.0.1" else { throw Problem("The test helper only connects to loopback.") }
        #endif
        let account = options["account", default: ""].trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...256).contains(account.utf8.count),
              account.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw Problem("Enter the SFTP username in Edit Destination.")
        }
        let fingerprint = options["fingerprint", default: ""].trimmingCharacters(in: .whitespacesAndNewlines)
        guard fingerprint.hasPrefix("SHA256:"),
              let hash = Data(base64Encoded: String(fingerprint.dropFirst(7)) + "="), hash.count == 32,
              fingerprint == "SHA256:" + hash.base64EncodedString().dropLast() else {
            throw Problem("Enter the SSH host key fingerprint from your server administrator (SHA256:…).")
        }
        let key = options["privateKey", default: ""].trimmingCharacters(in: .whitespacesAndNewlines)
        let keyPath = (key as NSString).expandingTildeInPath
        guard key.isEmpty || (keyPath.hasPrefix("/") && keyPath.rangeOfCharacter(from: .controlCharacters) == nil) else {
            throw Problem("Enter an absolute SSH private key path or a path beginning with ~/ in Edit Destination.")
        }
        self.host = host.lowercased()
        port = url.port ?? 22
        self.account = account
        self.fingerprint = fingerprint
        self.keyPath = key.isEmpty ? nil : keyPath
    }
}

struct Credential {
    let secret: String
    private let storeAfterLogin: Bool

    private static func query(for server: Server) -> [String: Any] {
        let method = server.keyPath.map { "key \($0)" } ?? "password"
        return [kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: "Frame Review SFTP (\(server.address), \(method))",
                kSecAttrAccount as String: server.account]
    }

    @MainActor static func load(for server: Server, stop: URL) throws -> Self {
        #if LOCAL_TEST
        return Self(secret: server.keyPath == nil ? "fixture-password" : "", storeAfterLogin: false)
        #else
        var lookup = query(for: server)
        lookup[kSecReturnData as String] = true
        var item: CFTypeRef?
        switch SecItemCopyMatching(lookup as CFDictionary, &item) {
        case errSecSuccess:
            if let data = item as? Data, let secret = String(data: data, encoding: .utf8), !secret.utf8.contains(0) {
                return Self(secret: secret, storeAfterLogin: false)
            }
            throw Problem("Open Keychain Access and check this Frame Review SFTP entry.")
        case errSecItemNotFound:
            return try prompt(for: server, stop: stop)
        default:
            throw Problem("Keychain could not open the saved SFTP login. Check Keychain Access.")
        }
        #endif
    }

    /// Save only after the verified server has authenticated this credential.
    func save(for server: Server, replace: Bool = false) -> Bool {
        guard storeAfterLogin else { return true }
        let query = Self.query(for: server)
        let data = [kSecValueData as String: Data(secret.utf8)]
        let status = SecItemAdd(query.merging(data) { _, value in value } as CFDictionary, nil)
        if status == errSecDuplicateItem, replace {
            return SecItemUpdate(query as CFDictionary, data as CFDictionary) == errSecSuccess
        }
        return status == errSecSuccess
    }

    static func readFromTerminal(for server: Server) throws -> Self {
        let prompt = server.keyPath == nil ? "SFTP password: " : "SSH key passphrase (Return for none): "
        var buffer = [CChar](repeating: 0, count: 16_384)
        defer {
            buffer.withUnsafeMutableBytes { bytes in
                if let address = bytes.baseAddress { _ = memset_s(address, bytes.count, 0, bytes.count) }
            }
        }
        let secret = buffer.withUnsafeMutableBufferPointer { buffer -> String? in
            guard let value = readpassphrase(prompt, buffer.baseAddress, buffer.count, RPP_REQUIRE_TTY) else { return nil }
            return String(validatingCString: value)
        }
        guard let secret, server.keyPath != nil || !secret.isEmpty else {
            throw Problem("Enter the SFTP credential in an interactive Terminal window.")
        }
        return Self(secret: secret, storeAfterLogin: true)
    }

    @MainActor private static func prompt(for server: Server, stop: URL) throws -> Self {
        try checkStop(stop)
        let app = NSApplication.shared
        guard app.setActivationPolicy(.accessory) else {
            throw Problem("macOS could not present the SFTP sign-in dialog. Use the plug-in's Terminal sign-in command.")
        }
        app.finishLaunching()
        let alert = NSAlert()
        let usesKey = server.keyPath != nil
        alert.messageText = usesKey ? "SSH Key Passphrase" : "SFTP Password"
        alert.informativeText = "Sign in as \(server.account) on \(server.address)." +
            (usesKey ? " Leave the passphrase blank for an unencrypted key." : "")
        alert.addButton(withTitle: "Sign In")
        let cancel = alert.addButton(withTitle: "Cancel")
        cancel.keyEquivalent = "\u{1b}"
        let field = NSSecureTextField(string: "")
        field.placeholderString = usesKey ? "Passphrase" : "Password"
        field.frame = NSRect(x: 0, y: 26, width: 270, height: 24)
        let save = NSButton(checkboxWithTitle: "Remember in Keychain", target: nil, action: nil)
        save.state = .on
        save.frame = NSRect(x: 0, y: 0, width: 270, height: 22)
        let controls = NSView(frame: NSRect(x: 0, y: 0, width: 270, height: 50))
        controls.addSubview(field)
        controls.addSubview(save)
        alert.accessoryView = controls
        alert.window.initialFirstResponder = field

        let timer = Timer(timeInterval: 0.2, repeats: true) { _ in
            if FileManager.default.fileExists(atPath: stop.path) {
                MainActor.assumeIsolated { NSApp.abortModal() }
            }
        }
        RunLoop.main.add(timer, forMode: .modalPanel)
        defer { timer.invalidate() }
        alert.window.center()
        alert.window.orderFrontRegardless()
        app.activate()
        let response = alert.runModal()
        try checkStop(stop)
        guard response == .alertFirstButtonReturn else {
            throw Problem("SFTP sign-in was canceled. No files were uploaded.")
        }
        guard (usesKey || !field.stringValue.isEmpty), !field.stringValue.utf8.contains(0) else {
            throw Problem("Enter a password for this SFTP account.")
        }
        return Self(secret: field.stringValue, storeAfterLogin: save.state == .on)
    }
}
