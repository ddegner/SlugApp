import Foundation
import SlugWorker
import SlugWire

let args = CommandLine.arguments
if args.count == 2, args[1] == "--build" {
    print(SlugWire.build)
    exit(0)
}
guard args.count == 4 else {
    FileHandle.standardError.write(Data("Usage: slug-server ROOT DEVICE:INODE PRIVATE_STATE\n".utf8))
    exit(64)
}
signal(SIGPIPE, SIG_IGN)
do {
    let transport = try WorkerTransport(input: .standardInput, output: .standardOutput)
    let worker = try SlugWorker(root: URL(fileURLWithPath: args[1]), expected: args[2],
                                state: URL(fileURLWithPath: args[3]))
    while true {
        let command = try transport.receive()
        let reply: RemoteReply
        do { reply = try worker.execute(command) }
        catch { reply = .failure(String(describing: error)) }
        try transport.send(reply)
    }
} catch {
    FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
    exit(1)
}
