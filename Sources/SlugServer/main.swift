import Foundation
import SlugWorker
import SlugWire

let args = CommandLine.arguments
guard args.count == 4 else {
    FileHandle.standardError.write(Data("Usage: slug-server ROOT DEVICE:INODE PRIVATE_STATE\n".utf8))
    exit(64)
}
signal(SIGPIPE, SIG_IGN)
do {
    let worker = try SlugWorker(root: URL(fileURLWithPath: args[1]), expected: args[2],
                                state: URL(fileURLWithPath: args[3]))
    while true {
        let command = try SlugWire.read(RemoteCommand.self, from: .standardInput)
        let reply: RemoteReply
        do { reply = try worker.execute(command) }
        catch { reply = .failure(String(describing: error)) }
        try SlugWire.send(reply, to: .standardOutput)
    }
} catch {
    FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
    exit(1)
}
