import Foundation
import SlugWire
#if os(Linux)
import Glibc
#else
import Darwin
#endif

/// The SSH pipes can stay open indefinitely after a network loss. Bound only
/// the wait for bytes, including a partial frame or a backed-up reply. There
/// is no timer running while the worker is processing a command.
package struct WorkerTransport {
    private let input: FileHandle
    private let output: FileHandle
    private let timeout: Int32

    // These handles belong exclusively to this worker process.
    package init(input: FileHandle, output: FileHandle, timeoutMilliseconds: Int32 = 60_000) throws {
        self.input = input
        self.output = output
        timeout = timeoutMilliseconds
        for stream in [input, output] {
            let fd = stream.fileDescriptor
            let flags = fcntl(fd, F_GETFL)
            guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else {
                throw RemoteError("Cannot configure the Slug Server connection.")
            }
        }
    }

    package func receive() throws -> RemoteCommand {
        try SlugWire.read(RemoteCommand.self) { size in
            var data = Data(count: size)
            try data.withUnsafeMutableBytes { buffer in
                let fd = input.fileDescriptor
                var offset = 0
                while offset < size {
                    let count = try progress(fd, Int16(POLLIN)) {
                        read(fd, buffer.baseAddress!.advanced(by: offset), size - offset)
                    }
                    offset += count
                }
            }
            return data
        }
    }

    package func send(_ reply: RemoteReply) throws {
        try SlugWire.send(reply) { data in
            try data.withUnsafeBytes { buffer in
                let fd = output.fileDescriptor
                var offset = 0
                while offset < buffer.count {
                    let count = try progress(fd, Int16(POLLOUT)) {
                        write(fd, buffer.baseAddress!.advanced(by: offset), buffer.count - offset)
                    }
                    offset += count
                }
            }
        }
    }

    private func progress(_ fd: Int32, _ events: Int16, operation: () -> Int) throws -> Int {
        var descriptor = pollfd(fd: fd, events: events, revents: 0)
        let deadline = ContinuousClock.now + .milliseconds(timeout)
        while true {
            let count = operation()
            if count > 0 { return count }
            guard count < 0, errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR else {
                throw RemoteError("Slug Server disconnected.")
            }
            let remaining = (deadline - ContinuousClock.now).components
            let milliseconds = remaining.seconds * 1000 + remaining.attoseconds / 1_000_000_000_000_000
            guard milliseconds > 0 else { throw RemoteError("Slug Server connection timed out.") }
            let result = poll(&descriptor, 1, Int32(milliseconds))
            if result == 0 { throw RemoteError("Slug Server connection timed out.") }
            if result < 0 && errno != EINTR { throw RemoteError("Slug Server disconnected.") }
        }
    }
}
