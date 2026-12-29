import Foundation
import SlugWorker
import SlugWire

let args = CommandLine.arguments
if args.count == 2, args[1] == "--version" {
    print(SlugWire.version)
    exit(0)
}
if args.count == 2, args[1] == "--build" {
    print(SlugWire.build)
    exit(0)
}
if args.count == 3, args[1] == "--folder-id" {
    do {
        print(try ServerVolume.identifier(args[2]))
        exit(0)
    } catch {
        FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
        exit(1)
    }
}
guard args.count == 4 else {
    FileHandle.standardError.write(Data("Usage: slug-server-worker ROOT VOLUME:INODE PRIVATE_STATE\n".utf8))
    exit(64)
}
signal(SIGPIPE, SIG_IGN)
do {
    let transport = try WorkerTransport(input: .standardInput, output: .standardOutput)
    let access = try ServerAccess(receipts: args[3], client: ProcessInfo.processInfo.environment["SLUG_CLIENT_ID"])
    let worker = try SlugWorker(root: URL(fileURLWithPath: args[1]), expected: args[2],
                                state: URL(fileURLWithPath: args[3]))
    // A refused connection ends before it can acquire the writer or submit a command.
    do {
        let greeting = try transport.receive()
        guard case .hello = greeting else { throw RemoteError("Connect before browsing.") }
        let reply = try worker.execute(greeting)
        try access?.connected()
        try transport.send(reply)
    } catch is DecodingError {
        try transport.send(.failure("Cannot read the Slug version. Check that the app matches Slug Server \(SlugWire.version)."))
        exit(1)
    } catch let error as RemoteError {
        try transport.send(.failure(error.message))
        exit(1)
    }
    while true {
        let command = try transport.receive()
        if access?.revoked == true {
            try transport.send(.failure("This Mac is no longer paired."))
            break
        }
        if case .hello = command { throw RemoteError("Already connected.") }
        let reply: RemoteReply
        do { reply = try worker.execute(command) }
        catch { reply = .failure(String(describing: error)) }
        try transport.send(reply)
    }
} catch {
    FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
    exit(1)
}
