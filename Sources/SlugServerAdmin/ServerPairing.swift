import Foundation
import SlugWire
#if os(Linux)
import Glibc
#else
import Darwin
#endif

package struct ClientKey: Equatable, Sendable {
    let body: String
    package let fingerprint: String

    package init(_ text: String) throws {
        let line = text.trimmingCharacters(in: .newlines)
        guard let body = ServerInvitation.keyBody(line, requirePrefix: true) else {
            throw ShareError("Use one Ed25519 public key beginning with ssh-ed25519.")
        }
        self.body = body
        let result = try ServerShare.run("/usr/bin/ssh-keygen", ["-l", "-E", "sha256", "-f", "-"],
                                         input: Data("ssh-ed25519 \(body)\n".utf8))
        guard let hash = result.split(separator: " ").dropFirst().first, hash.hasPrefix("SHA256:") else {
            throw ShareError("Could not check the public key.")
        }
        fingerprint = String(hash)
    }

    package var publicKey: String { "ssh-ed25519 " + body }
}

package struct PairedMac: Sendable {
    package let name: String
    package let key: ClientKey
    package let sharedArchive: Bool
    package let connected: Bool
    package let lastConnection: Date?
}

/// Only complete, managed lines for this exact installation may be removed.
/// An unmanaged line, including one using the same key, never becomes ours.
package struct ServerPairing {
    private let path: String
    private let keys: String
    private var grants: String { path + "/receipts/.clients" }
    private var setting: String { path + "/authorized-keys-path" }
    private var launcher: String {
        #if os(Linux)
        if ServerShare.exists(path + "/library.json") { return path + "/bin/slug-library" }
        #endif
        return path + "/" + ServerShare.launcher
    }

    package init(installation: String, authorizedKeys: String? = nil) throws {
        path = try ServerShare.privateFolder(installation)
        guard !path.contains("'"), !path.contains("\\") else {
            throw ShareError("Use an installation path without apostrophes or backslashes for SSH.")
        }
        let location = path + "/authorized-keys-path"
        let recorded = ServerShare.exists(location) ? try ServerShare.readLine(location) : nil
        if let recorded, let authorizedKeys, recorded != authorizedKeys {
            throw ShareError("This installation already uses another authorized_keys file.")
        }
        keys = try ServerShare.absolutePath(recorded ?? authorizedKeys ?? NSHomeDirectory() + "/.ssh/authorized_keys")
        guard keys.hasSuffix("/authorized_keys") else { throw ShareError("Choose the account’s authorized_keys file.") }
    }

    package var disabled: Bool { ServerShare.exists(path + "/disabled") }

    private func prefix(_ shared: Bool) -> String {
        let flag = shared ? " --shared-archive" : ""
        return "restrict,command=\"'\(launcher)'\(flag) --client "
    }

    private struct Entry {
        let id: String
        let name: String
        let key: ClientKey
        let shared: Bool
        let line: Data
    }

    private func entry(_ line: Data) throws -> Entry? {
        guard let text = String(data: line, encoding: .utf8) else { return nil }
        let shared = text.hasPrefix(prefix(true))
        let start = prefix(shared)
        guard text.hasPrefix(start) else { return nil }
        let parts = text.dropFirst(start.count).split(separator: " ", maxSplits: 4, omittingEmptySubsequences: false)
        guard parts.count == 5, parts[0].last == "\"", let id = UUID(uuidString: String(parts[0].dropLast())),
              parts[1] == "ssh-ed25519", parts[3] == "slug-server", !parts[4].isEmpty else {
            throw ShareError("Check the manually changed Slug entry in \(keys).")
        }
        let key = try ClientKey("ssh-ed25519 " + parts[2])
        return Entry(id: id.uuidString, name: String(parts[4]), key: key, shared: shared, line: line)
    }

    private func readKeys() throws -> Data {
        guard ServerShare.exists(keys) else { return Data() }
        let fd = try ServerShare.file(keys)
        guard try fd.seekToEnd() <= 8 << 20 else { throw ShareError("Review the size of \(keys) before pairing.") }
        try fd.seek(toOffset: 0)
        return try fd.readToEnd() ?? Data()
    }

    private func lines(_ data: Data) -> [Data] {
        data.split(separator: 10, omittingEmptySubsequences: false).map { Data($0) }
    }

    private func replace(_ original: Data, with updated: Data) throws {
        let temporary = keys + ".slug-" + UUID().uuidString
        let fd = open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw ShareError("Cannot stage a private copy of \(keys).") }
        defer { _ = unlink(temporary) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try handle.write(contentsOf: updated)
        try handle.synchronize()
        try handle.close()
        guard try readKeys() == original, rename(temporary, keys) == 0, try readKeys() == updated else {
            throw ShareError("Could not confirm the change to \(keys). Check the file before retrying.")
        }
    }

    private func modifyKeys<T>(_ operation: (Data, [Entry]) throws -> T) throws -> T {
        let folder = (keys as NSString).deletingLastPathComponent
        try ServerShare.makePrivateFolder(folder)
        let ssh = try ServerAccess.directoryLock(folder)
        defer { try? ssh.close() }
        if ServerShare.exists(setting), try ServerShare.readLine(setting) != keys {
            throw ShareError("Another setup chose a different authorized_keys file.")
        }
        let data = try readKeys()
        return try operation(data, lines(data).compactMap(entry))
    }

    /// Forwarding restrictions alone still allow an interactive shell.
    package func accountWarnings() throws -> [String] {
        let count = lines(try readKeys()).filter { line in
            let text = String(decoding: line, as: UTF8.self).trimmingCharacters(in: .whitespaces)
            guard !text.isEmpty, !text.hasPrefix("#") else { return false }
            // Match a complete forced-command option before the key type.
            let pattern = #"^(?:[A-Za-z-]+(?:="(?:[^"\\]|\\.)*")?,)*command="(?:[^"\\]|\\.)+"(?:,|\s)"#
            return text.range(of: pattern, options: .regularExpression) == nil
        }.count
        var warnings = [String]()
        if count > 0 {
            warnings.append("\(count) SSH key line(s) without a recognized forced command in \(keys). Check for unrestricted login and use key-only SSH.")
        }
        #if os(Linux)
        if geteuid() == 0 || access("/var/run/docker.sock", W_OK) == 0 {
            warnings.append("This account has root or potentially root-equivalent Docker access. Use a separate ordinary account with rootless Podman.")
        }
        #else
        warnings.append("A local check cannot prove SSH can read external drives. Test Browse from Slug. If access fails, review Remote Login → Allow full disk access for remote users and limit login to the intended account.")
        #endif
        return warnings
    }

    package func clients() throws -> [PairedMac] {
        guard ServerShare.exists(setting) else { return [] }
        return try lines(readKeys()).compactMap(entry).map { record in
            let grant = try ServerShare.file(grants + "/" + record.id)
            var info = stat()
            guard fstat(grant.fileDescriptor, &info) == 0 else { throw ShareError("Check the client grant.") }
            #if os(Linux)
            let stamp = info.st_mtim
            #else
            let stamp = info.st_mtimespec
            #endif
            return PairedMac(name: record.name, key: record.key, sharedArchive: record.shared,
                             connected: !ServerAccess.lock(grant),
                             lastConnection: info.st_size == 0 ? nil : Date(timeIntervalSince1970: Double(stamp.tv_sec)))
        }
    }

    @discardableResult
    package func pair(_ key: ClientKey, name: String, verified: ServerCheck, sharedArchive: Bool = false) throws -> Bool {
        #if !os(Linux)
        guard !sharedArchive else { throw ShareError("Shared archive ownership is available on Linux only.") }
        #endif
        guard !name.isEmpty, name.utf8.count <= 100,
              !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw ShareError("Choose a short, single-line name for this Mac.")
        }
        let lock = try ServerAccess.directoryLock(path)
        defer { try? lock.close() }
        try ServerShare.separate(verified.share.photos, keys)
        guard verified.share.installation == path, !disabled, ServerShare.managed(path) else {
            throw ShareError("Install and enable this share before pairing a Mac.")
        }
        _ = try ServerShare.directory(grants, privateToOwner: true)
        return try modifyKeys { original, entries in
            let matches = lines(original).filter { line in
                line.split(whereSeparator: { $0 == 32 || $0 == 9 || $0 == 13 }).contains(Data(key.body.utf8))
            }
            if let previous = entries.first(where: { $0.key == key }), matches.count == 1,
               previous.name == name, previous.shared == sharedArchive {
                _ = try ServerShare.file(grants + "/" + previous.id)
                return false
            }
            guard matches.isEmpty else {
                throw ShareError("This key is already authorized. Check its existing access or create a separate client key.")
            }
            guard !entries.contains(where: { $0.name == name }) else {
                throw ShareError("A different key already uses that Mac name.")
            }
            if !ServerShare.exists(setting) { try ServerShare.write(keys, to: setting) }
            let id = UUID().uuidString
            let grant = grants + "/" + id
            let fd = open(grant, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { throw ShareError("Cannot record the grant for \(name).") }
            close(fd)
            var data = original
            if !data.isEmpty && data.last != 10 { data.append(10) }
            let line = "\(prefix(sharedArchive))\(id)\" \(key.publicKey) slug-server \(name)\n"
            data.append(contentsOf: line.utf8)
            do { try replace(original, with: data) }
            catch { _ = unlink(grant); throw error }
            return true
        }
    }

    /// An offline photo disk must never prevent withdrawal of a key.
    @discardableResult
    package func revoke(fingerprint: String) throws -> Int {
        guard fingerprint.hasPrefix("SHA256:"), ServerShare.exists(setting) else {
            throw ShareError("Choose a paired Mac’s SHA256 fingerprint from status.")
        }
        return try remove(.fingerprint(fingerprint))
    }

    @discardableResult
    package func revoke(name: String) throws -> Int {
        guard !name.isEmpty, ServerShare.exists(setting) else { throw ShareError("Choose a paired Mac from status.") }
        return try remove(.name(name))
    }

    @discardableResult
    package func unshare() throws -> Int {
        try remove(.share)
    }

    private enum Removal { case share, name(String), fingerprint(String) }

    private func remove(_ removal: Removal) throws -> Int {
        let lock = try ServerAccess.directoryLock(path)
        defer { try? lock.close() }
        _ = try ServerShare.directory(grants, privateToOwner: true)
        if case .share = removal {
            guard ServerShare.managed(path) else {
                throw ShareError("This is a manual installation. Review its existing launcher and authorizations first.")
            }
            if !disabled { try ServerShare.write("disabled", to: path + "/disabled") }
            if !ServerShare.exists(setting) { return 0 }
        }
        return try modifyKeys { original, entries in
            let selected: [Entry]
            switch removal {
            case .share:
                guard !entries.isEmpty else { return 0 }
                selected = entries
            case .name(let name):
                selected = entries.filter { $0.name == name }
                guard selected.count == 1 else {
                    throw ShareError("Choose a unique Mac name from status or use its fingerprint.")
                }
            case .fingerprint(let hash):
                selected = entries.filter { $0.key.fingerprint == hash }
                guard !selected.isEmpty else { throw ShareError("No managed key on this share has that fingerprint.") }
            }
            let removed = Set(selected.map(\.line))
            let updated = Data(lines(original).filter { !removed.contains($0) }.joined(separator: [10]))
            // Withdraw the worker grant first, including on already authenticated connections.
            for record in selected {
                guard unlink(grants + "/" + record.id) == 0 || errno == ENOENT else {
                    throw ShareError("Could not revoke access for \(record.name).")
                }
            }
            try replace(original, with: updated)
            return selected.count
        }
    }
}
