import Darwin
import Foundation
import os

private struct Address: Sendable {
    let bytes: Data
    let family: Int32

    static func resolve(host: String, port: Int) -> [Self] {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        hints.ai_protocol = IPPROTO_TCP
        hints.ai_flags = AI_NUMERICSERV
        var first: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &first) == 0, let first else { return [] }
        defer { freeaddrinfo(first) }
        var list: [Self] = []
        var next: UnsafeMutablePointer<addrinfo>? = first
        while let entry = next {
            let address = entry.pointee
            if let bytes = address.ai_addr {
                list.append(Self(bytes: Data(bytes: bytes, count: Int(address.ai_addrlen)), family: address.ai_family))
            }
            next = address.ai_next
        }
        return list
    }

    func connect(stop: URL, deadline: ContinuousClock.Instant) throws -> Int32? {
        let descriptor = socket(family, SOCK_STREAM, IPPROTO_TCP)
        guard descriptor >= 0 else { return nil }
        var connected = false
        defer { if !connected { close(descriptor) } }
        var enabled: Int32 = 1
        guard fcntl(descriptor, F_SETFD, FD_CLOEXEC) >= 0,
              fcntl(descriptor, F_SETFL, O_NONBLOCK) >= 0,
              setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            return nil
        }
        let status = bytes.withUnsafeBytes {
            Darwin.connect(descriptor, $0.baseAddress?.assumingMemoryBound(to: sockaddr.self), socklen_t(bytes.count))
        }
        if status != 0 {
            guard errno == EINPROGRESS else { return nil }
            var item = pollfd(fd: descriptor, events: Int16(POLLOUT), revents: 0)
            while ContinuousClock.now < deadline {
                try checkStop(stop)
                let ready = poll(&item, 1, 150)
                if ready < 0, errno == EINTR { continue }
                if ready == 0 { continue }
                var error: Int32 = 0
                var size = socklen_t(MemoryLayout<Int32>.size)
                guard ready > 0, getsockopt(descriptor, SOL_SOCKET, SO_ERROR, &error, &size) == 0, error == 0 else {
                    return nil
                }
                connected = true
                return descriptor
            }
            return nil
        }
        connected = true
        return descriptor
    }
}

private func connectSocket(_ server: Server, stop: URL) throws -> Int32 {
    let resolved = OSAllocatedUnfairLock<[Address]?>(initialState: nil)
    DispatchQueue.global(qos: .userInitiated).async {
        let addresses = Address.resolve(host: server.host, port: server.port)
        resolved.withLock { $0 = addresses }
    }
    let deadline = ContinuousClock.now + .seconds(15)
    while ContinuousClock.now < deadline {
        try checkStop(stop)
        if let addresses = resolved.withLock({ $0 }) {
            guard !addresses.isEmpty else { throw Problem("Could not resolve the SFTP hostname. Check the server address.") }
            for address in addresses {
                try checkStop(stop)
                guard ContinuousClock.now < deadline else { break }
                let attempt = addresses.count == 1 ? deadline : min(deadline, ContinuousClock.now + .seconds(4))
                if let descriptor = try address.connect(stop: stop, deadline: attempt) { return descriptor }
            }
            throw Problem("Could not connect to \(server.address). Check the SFTP port and connection.")
        }
        Thread.sleep(forTimeInterval: 0.1)
    }
    throw Problem("Timed out looking up the SFTP server. Check the server address and connection.")
}

final class SFTPConnection {
    private let socket: Int32
    private let session: OpaquePointer
    private let stop: URL
    private var channel: OpaquePointer?

    init(server: Server, stop: URL) throws {
        self.stop = stop
        guard libssh2_init(0) == 0 else { throw Problem("Could not initialize SSH.") }
        let socket = try connectSocket(server, stop: stop)
        guard let session = libssh2_session_init_ex(nil, nil, nil, nil) else {
            close(socket)
            throw Problem("Could not initialize the SSH session.")
        }
        self.socket = socket
        self.session = session
        libssh2_session_set_blocking(session, 0)
        let status = try request("negotiating SSH") { libssh2_session_handshake(session, socket) }
        guard status == 0 else { throw problem("negotiating SSH", status) }
        guard let hash = libssh2_hostkey_hash(session, LIBSSH2_HOSTKEY_HASH_SHA256) else {
            throw Problem("Could not verify the SSH server's host key.")
        }
        let fingerprint = "SHA256:" + Data(bytes: hash, count: 32).base64EncodedString().dropLast()
        guard fingerprint == server.fingerprint else {
            throw Problem("SSH host key mismatch for \(server.address). Verify the server's fingerprint with its administrator. Presented key: \(fingerprint).")
        }
    }

    deinit {
        shutdown(socket, SHUT_RDWR)
        if let channel { libssh2_sftp_shutdown(channel) }
        libssh2_session_free(session)
        close(socket)
    }

    func signIn(_ server: Server, secret: String) throws {
        let length = UInt32(server.account.utf8.count)
        let status = try request("signing in") {
            if let key = server.keyPath {
                return libssh2_userauth_publickey_fromfile_ex(session, server.account, length, nil, key, secret)
            }
            return libssh2_userauth_password_ex(session, server.account, length, secret, UInt32(secret.utf8.count), nil)
        }
        switch status {
        case 0: break
        case LIBSSH2_ERROR_FILE:
            throw Problem("Could not read the SSH private key. Check the key path and passphrase.")
        case LIBSSH2_ERROR_AUTHENTICATION_FAILED, LIBSSH2_ERROR_PUBLICKEY_UNVERIFIED, LIBSSH2_ERROR_PUBLICKEY_PROTOCOL:
            throw Problem("The server rejected the SFTP login. Check the username and credential. If it changed, remove its old Frame Review SFTP entry in Keychain Access.")
        default:
            throw problem("signing in", status)
        }
        channel = try openRemote("opening the SFTP session") { libssh2_sftp_init(session) }
    }

    func prepare(folder: String, child: String?, names: [String: String]) throws -> String {
        var buffer = [CChar](repeating: 0, count: 4096)
        let count = try request("resolving the remote folder") {
            libssh2_sftp_symlink_ex(channel, folder, UInt32(folder.utf8.count), &buffer,
                                  UInt32(buffer.count), LIBSSH2_SFTP_REALPATH)
        }
        guard count > 0, count < buffer.count,
              let base = String(bytes: buffer.prefix(Int(count)).map { UInt8(bitPattern: $0) }, encoding: .utf8),
              base.hasPrefix("/"), base.rangeOfCharacter(from: .controlCharacters) == nil else {
            if count < 0 { throw problem("resolving the remote folder", count) }
            throw Problem("The server could not resolve the remote folder.")
        }
        let destination = child.map { remotePath(base, $0) } ?? base
        if child != nil, try attributes(destination) == nil {
            let status = try request("creating the remote subfolder") {
                libssh2_sftp_mkdir_ex(channel, destination, UInt32(destination.utf8.count), 0o755)
            }
            guard status == 0 else { throw problem("creating the remote subfolder", status) }
        }
        guard let details = try attributes(destination),
              details.flags & UInt(LIBSSH2_SFTP_ATTR_PERMISSIONS) != 0,
              details.permissions & UInt(LIBSSH2_SFTP_S_IFMT) == UInt(LIBSSH2_SFTP_S_IFDIR) else {
            throw Problem("The remote destination must be a directory. Check the folder path.")
        }
        let directory = try openRemote("listing the remote folder") {
            libssh2_sftp_open_ex(channel, destination, UInt32(destination.utf8.count), 0, 0, LIBSSH2_SFTP_OPENDIR)
        }
        defer { try? closeHandle(directory) }
        while true {
            let count = try request("listing the remote folder") {
                libssh2_sftp_readdir_ex(directory, &buffer, buffer.count, nil, 0, nil)
            }
            if count == 0 { break }
            guard count > 0 else { throw problem("listing the remote folder", count) }
            let name = String(decoding: buffer.prefix(Int(count)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
            if let file = names[collisionKey(name)] {
                throw Problem("The remote folder already contains “\(file)”. No files were sent.")
            }
        }
        return destination
    }

    func upload(_ file: FileHandle, size: Int64, to path: String, revalidate: () throws -> Void) throws {
        let tempName = ".framereview-\(UUID().uuidString.lowercased()).part"
        let temporary = remotePath((path as NSString).deletingLastPathComponent, tempName)
        var handle: OpaquePointer?
        var created = false
        var publishing = false
        var renamed = false
        do {
            try checkStop(stop)
            let remote = try openRemote("creating the temporary upload", stopDuring: false) {
                let flags = UInt(LIBSSH2_FXF_WRITE | LIBSSH2_FXF_CREAT | LIBSSH2_FXF_EXCL)
                return libssh2_sftp_open_ex(channel, temporary, UInt32(temporary.utf8.count), flags, 0o644, LIBSSH2_SFTP_OPENFILE)
            }
            handle = remote
            created = true
            try write(file, size: size, handle: remote)
            handle = nil
            try closeHandle(remote)
            try revalidate()
            try checkStop(stop)
            publishing = true
            let status = try request("publishing the uploaded file", stopDuring: false) {
                // The SFTP v3 rename fails if the final filename already exists.
                libssh2_sftp_rename_ex(channel, temporary, UInt32(temporary.utf8.count), path, UInt32(path.utf8.count), 0)
            }
            if status != 0 {
                let failure = problem("publishing the uploaded file", status)
                publishing = failure.pending
                if !publishing, (try? attributes(path, stopDuring: false)) != nil {
                    throw Problem("A file with this name appeared in the remote folder during the export.")
                }
                throw failure
            }
            renamed = true
            guard let details = try attributes(path, stopDuring: false),
                  details.flags & UInt(LIBSSH2_SFTP_ATTR_SIZE | LIBSSH2_SFTP_ATTR_PERMISSIONS)
                      == UInt(LIBSSH2_SFTP_ATTR_SIZE | LIBSSH2_SFTP_ATTR_PERMISSIONS),
                  details.filesize == UInt64(size), details.permissions & UInt(LIBSSH2_SFTP_S_IFMT)
                      == UInt(LIBSSH2_SFTP_S_IFREG) else {
                throw Problem("The server did not confirm the published file's size.")
            }
        } catch {
            if let handle { try? closeHandle(handle) }
            let failure = (error as? Problem) ?? Problem("Could not read the prepared file.")
            let temporaryUnconfirmed = !renamed && (created ? !removeTemporary(temporary) : failure.pending && !failure.stopped)
            var message = failure.message
            if publishing { message += " Check the final filename on the server before exporting it again." }
            if temporaryUnconfirmed { message += " Check for temporary file “\(tempName)” on the server." }
            throw Problem(message, pending: publishing || temporaryUnconfirmed || failure.stopped,
                          stopped: failure.stopped && !temporaryUnconfirmed)
        }
    }

    private func write(_ file: FileHandle, size: Int64, handle: OpaquePointer) throws {
        var remaining = size
        while remaining > 0 {
            try checkStop(stop)
            guard let data = try file.read(upToCount: Int(min(remaining, 256 * 1024))), !data.isEmpty else {
                throw Problem("The prepared file ended before its expected size.")
            }
            try data.withUnsafeBytes { bytes in
                let buffer = bytes.bindMemory(to: CChar.self)
                guard let start = buffer.baseAddress else { throw Problem("Could not read the prepared file.") }
                var offset = 0
                while offset < buffer.count {
                    let count = try retry("uploading a file") {
                        let count = libssh2_sftp_write(handle, start + offset, buffer.count - offset)
                        return (count, count == LIBSSH2_ERROR_EAGAIN || count == 0)
                    }
                    guard count > 0 else { throw problem("uploading a file", Int32(count)) }
                    offset += count
                }
            }
            remaining -= Int64(data.count)
        }
    }

    private func attributes(_ path: String, stopDuring: Bool = true) throws -> LIBSSH2_SFTP_ATTRIBUTES? {
        var details = LIBSSH2_SFTP_ATTRIBUTES()
        let status = try request("checking the remote path", stopDuring: stopDuring) {
            libssh2_sftp_stat_ex(channel, path, UInt32(path.utf8.count), LIBSSH2_SFTP_LSTAT, &details)
        }
        if status == 0 { return details }
        if missing(status) { return nil }
        throw problem("checking the remote path", status)
    }

    private func missing(_ code: Int32) -> Bool {
        guard code == LIBSSH2_ERROR_SFTP_PROTOCOL, let channel else { return false }
        let status = libssh2_sftp_last_error(channel)
        return status == LIBSSH2_FX_NO_SUCH_FILE || status == LIBSSH2_FX_NO_SUCH_PATH
    }

    private func closeHandle(_ handle: OpaquePointer) throws {
        let status = try request("closing the remote file", stopDuring: false, timeout: .seconds(3)) {
            libssh2_sftp_close_handle(handle)
        }
        guard status == 0 else { throw problem("closing the remote file", status) }
    }

    private func removeTemporary(_ path: String) -> Bool {
        do {
            let status = try request("removing the temporary upload", stopDuring: false, timeout: .seconds(3)) {
                libssh2_sftp_unlink_ex(channel, path, UInt32(path.utf8.count))
            }
            return status == 0 || missing(status)
        } catch { return false }
    }

    private func problem(_ operation: String, _ code: Int32) -> Problem {
        guard code == LIBSSH2_ERROR_SFTP_PROTOCOL, let channel else {
            return Problem("SSH failed while \(operation) (code \(code)).", pending: true)
        }
        let status = libssh2_sftp_last_error(channel)
        switch status {
        case LIBSSH2_FX_PERMISSION_DENIED, LIBSSH2_FX_WRITE_PROTECT:
            return Problem("The server denied permission while \(operation). Check this account's access to the remote folder.")
        case LIBSSH2_FX_NO_SUCH_FILE, LIBSSH2_FX_NO_SUCH_PATH:
            return Problem("A remote file or folder was missing while \(operation). Check the remote folder.")
        case LIBSSH2_FX_NO_SPACE_ON_FILESYSTEM, LIBSSH2_FX_QUOTA_EXCEEDED:
            return Problem("The SFTP server is out of space or the account's quota was exceeded.")
        case LIBSSH2_FX_NO_CONNECTION, LIBSSH2_FX_CONNECTION_LOST:
            return Problem("The SFTP connection was lost while \(operation).", pending: true)
        default:
            return Problem("The SFTP server returned status \(status) while \(operation).")
        }
    }

    private func request(_ step: String, stopDuring: Bool = true, timeout: Duration = .seconds(20),
                         _ action: () -> Int32) throws -> Int32 {
        try retry(step, stopDuring: stopDuring, timeout: timeout) {
            let status = action()
            return (status, status == LIBSSH2_ERROR_EAGAIN)
        }
    }

    private func openRemote(_ step: String, stopDuring: Bool = true, _ action: () -> OpaquePointer?) throws -> OpaquePointer {
        let handle = try retry(step, stopDuring: stopDuring) {
            let handle = action()
            return (handle, handle == nil && libssh2_session_last_errno(session) == LIBSSH2_ERROR_EAGAIN)
        }
        guard let handle else { throw problem(step, libssh2_session_last_errno(session)) }
        return handle
    }

    private func retry<T>(_ step: String, stopDuring: Bool = true, timeout: Duration = .seconds(20),
                          _ action: () -> (T, Bool)) throws -> T {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if stopDuring { try checkStop(stop) }
            let (value, blocked) = action()
            if !blocked { return value }
            let directions = libssh2_session_block_directions(session)
            var events: Int16 = 0
            if directions & LIBSSH2_SESSION_BLOCK_INBOUND != 0 { events |= Int16(POLLIN) }
            if directions & LIBSSH2_SESSION_BLOCK_OUTBOUND != 0 { events |= Int16(POLLOUT) }
            var descriptor = pollfd(fd: socket, events: events == 0 ? Int16(POLLIN) : events, revents: 0)
            let ready = poll(&descriptor, 1, 150)
            if ready < 0, errno == EINTR { continue }
            if ready < 0 || descriptor.revents & Int16(POLLERR | POLLNVAL) != 0 ||
                (descriptor.revents & Int16(POLLHUP) != 0 && descriptor.revents & descriptor.events == 0) {
                throw Problem("The SFTP connection closed while \(step).", pending: true)
            }
        }
        throw Problem("The server timed out while \(step).", pending: true)
    }
}
