import Darwin
import Foundation

private let identifier = "org.framereview.sftp"

struct Problem: Error {
    let message: String
    var pending = false
    var stopped = false

    init(_ message: String, pending: Bool = false, stopped: Bool = false) {
        self.message = message
        self.pending = pending
        self.stopped = stopped
    }
}

func checkStop(_ marker: URL) throws {
    if FileManager.default.fileExists(atPath: marker.path) {
        throw Problem("SFTP export stopped.", pending: true, stopped: true)
    }
}

func safeName(_ name: String) -> Bool {
    (1...255).contains(name.utf8.count) && name != "." && name != ".." &&
        name.rangeOfCharacter(from: CharacterSet(charactersIn: "/\\:").union(.controlCharacters)) == nil
}

func remotePath(_ folder: String, _ name: String) -> String {
    folder == "/" ? "/" + name : folder + "/" + name
}

func collisionKey(_ name: String) -> String {
    name.precomposedStringWithCanonicalMapping.lowercased()
}

private struct Job: Decodable {
    struct File: Decodable { let path: String; let kind: String; let byteCount: Int64 }
    struct Capture: Decodable { let id: UUID; let files: [File] }
    let protocolVersion: Int
    let jobID: UUID
    let extensionIdentifier: String
    let destination: String
    let options: [String: String]
    let captures: [Capture]
}

private struct Receipt: Encodable {
    struct Entry: Encodable {
        let id: UUID
        let status: String
        var message: String? = nil
    }

    let protocolVersion = 2
    let extensionIdentifier = identifier
    let jobID: UUID
    var captures: [Entry] = []
    var values: [String: String]?
    var outputIssue: String?

    func save(_ output: URL, options: Data.WritingOptions = .atomic) throws {
        try JSONEncoder().encode(self).write(to: output, options: options)
    }
}

private struct PreparedFile {
    let directory: String
    let name: String
    let state: stat
    var size: Int64 { state.st_size }

    init(_ file: Job.File, capture: UUID, staged: Int32) throws {
        let parts = file.path.components(separatedBy: "/")
        guard parts.count == 3, parts[0] == "files", UUID(uuidString: parts[1]) == capture,
              safeName(parts[2]), file.byteCount >= 0 else {
            throw Problem("Invalid prepared file path.")
        }
        directory = parts[1]
        name = parts[2]
        let extensionName = (name as NSString).pathExtension.lowercased()
        switch file.kind {
        case "raster" where ["jpg", "jpeg", "jpe", "jfif"].contains(extensionName), "raw",
             "xmp" where extensionName == "xmp": break
        default: throw Problem("Select JPEG, RAW or XMP files.")
        }
        let folder = openat(staged, directory, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard folder >= 0 else { throw Problem("A prepared photo folder is missing or changed.") }
        defer { close(folder) }
        var state = stat()
        guard fstatat(folder, name, &state, AT_SYMLINK_NOFOLLOW) == 0,
              state.st_mode & S_IFMT == S_IFREG, state.st_nlink == 1, state.st_size == file.byteCount else {
            throw Problem("The prepared file “\(name)” is missing or changed.")
        }
        self.state = state
    }

    func openVerified(in staged: Int32) throws -> FileHandle {
        let folder = openat(staged, directory, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard folder >= 0 else { throw Problem("The prepared photo folder changed.") }
        defer { close(folder) }
        let descriptor = openat(folder, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw Problem("The prepared file could not be opened.") }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        try verify(handle)
        return handle
    }

    func verify(_ handle: FileHandle) throws {
        var current = stat()
        guard fstat(handle.fileDescriptor, &current) == 0,
              current.st_dev == state.st_dev, current.st_ino == state.st_ino, current.st_nlink == 1,
              current.st_size == size, current.st_mode & S_IFMT == S_IFREG,
              current.st_mtimespec.tv_sec == state.st_mtimespec.tv_sec,
              current.st_mtimespec.tv_nsec == state.st_mtimespec.tv_nsec,
              current.st_ctimespec.tv_sec == state.st_ctimespec.tv_sec,
              current.st_ctimespec.tv_nsec == state.st_ctimespec.tv_nsec else {
            throw Problem("The prepared file changed before delivery.")
        }
    }
}

private func readJob(_ input: URL) throws -> Job {
    let descriptor = open(input.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard descriptor >= 0 else { throw Problem("Could not open the SFTP export manifest.") }
    let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    let limit = 32 * 1024 * 1024
    var state = stat()
    guard fstat(descriptor, &state) == 0, state.st_mode & S_IFMT == S_IFREG,
          (1...Int64(limit)).contains(state.st_size),
          let data = try handle.read(upToCount: limit + 1), data.count == state.st_size else {
        throw Problem("Could not read the SFTP export manifest.")
    }
    let job = try JSONDecoder().decode(Job.self, from: data)
    guard job.protocolVersion == 2, job.extensionIdentifier == identifier,
          UUID(uuidString: input.deletingLastPathComponent().lastPathComponent) == job.jobID,
          (1...50000).contains(job.captures.count),
          Set(job.captures.map(\.id)).count == job.captures.count else {
        throw Problem("The SFTP export manifest does not match this job.")
    }
    return job
}

@MainActor private func export(_ input: URL, _ result: URL) throws {
    guard input.path.hasPrefix("/"), input.lastPathComponent == "manifest.json",
          result == input.deletingLastPathComponent().appending(path: "result.json") else {
        throw Problem("Invalid SFTP export job paths.")
    }
    let root = input.deletingLastPathComponent().resolvingSymlinksInPath()
    let stop = root.appending(path: "stop")
    let job = try readJob(root.appending(path: "manifest.json"))
    let result = root.appending(path: "result.json")
    var receipt = Receipt(jobID: job.jobID)
    // A second process may inspect an existing result. It cannot start this job again.
    try receipt.save(result, options: .withoutOverwriting)
    var currentCapture: UUID?
    var currentFile: String?
    var companionsSent = 0
    do {
        try checkStop(stop)
        let server = try Server(options: job.options)
        let folder = job.destination
        let components = folder.split(separator: "/").map(String.init)
        let child = job.options["subfolder"]
        guard !folder.isEmpty, folder.utf8.count <= 2048,
              folder == "." || components.allSatisfy(safeName),
              child.map(safeName) ?? true else {
            throw Problem("Enter a remote folder and, if needed, a single subfolder name.")
        }
        let staged = open(root.appending(path: "files").path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard staged >= 0 else { throw Problem("Could not open the prepared SFTP files.") }
        defer { close(staged) }
        var names: [String: String] = [:]
        let groups = try job.captures.map { capture in
            try checkStop(stop)
            guard (1...16).contains(capture.files.count) else {
                throw Problem("Each selected photo needs an eligible file.")
            }
            return try capture.files.map { file in
                let prepared = try PreparedFile(file, capture: capture.id, staged: staged)
                guard names.updateValue(prepared.name, forKey: collisionKey(prepared.name)) == nil else {
                    throw Problem("The batch contains duplicate filenames for “\(prepared.name)”. Add {sequence} to the name pattern.")
                }
                return prepared
            }
        }

        let client = try SFTPConnection(server: server, stop: stop)
        let credential = try Credential.load(for: server, stop: stop)
        try client.signIn(server, secret: credential.secret)
        let saved = credential.save(for: server)
        let destination = try client.prepare(folder: folder, child: child, names: names)
        receipt.values = ["folder": destination]
        for (capture, files) in zip(job.captures, groups) {
            currentCapture = capture.id
            companionsSent = 0
            for file in files {
                currentFile = file.name
                try checkStop(stop)
                let local = try file.openVerified(in: staged)
                try client.upload(local, size: file.size, to: remotePath(destination, file.name)) {
                    try file.verify(local)
                }
                companionsSent += 1
            }
            receipt.captures.append(.init(id: capture.id, status: "accepted"))
            currentCapture = nil
            currentFile = nil
            try receipt.save(result)
        }
        if !saved {
            receipt.outputIssue = "Photos uploaded. Keychain could not remember the SFTP login."
        }
    } catch {
        let problem = (error as? Problem) ?? Problem("Could not read a prepared file or save the SFTP result.")
        var message = currentFile.map { "“\($0)”. \(problem.message)" } ?? problem.message
        if companionsSent > 0, currentCapture != nil {
            message += " \(companionsSent) other files for this photo were confirmed."
        }
        if !problem.stopped { receipt.outputIssue = message }
        if let affected = currentCapture ?? (receipt.captures.isEmpty ? job.captures.first?.id : nil) {
            let pending = problem.stopped || (currentCapture != nil && problem.pending)
            receipt.captures.append(.init(id: affected, status: pending ? "pending" : "failed", message: message))
        }
    }
    try receipt.save(result)
}

private func connectInteractively(_ args: [String]) throws {
    guard (5...6).contains(args.count), isatty(STDIN_FILENO) != 0 else {
        throw Problem("In Terminal, run export --connect SERVER USERNAME SHA256:FINGERPRINT [SSH_KEY_PATH].")
    }
    var options = ["server": args[2], "account": args[3], "fingerprint": args[4]]
    if args.count == 6 { options["privateKey"] = args[5] }
    let server = try Server(options: options)
    let stop = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let client = try SFTPConnection(server: server, stop: stop)
    let credential = try Credential.readFromTerminal(for: server)
    try client.signIn(server, secret: credential.secret)
    print("SFTP sign-in succeeded. Save or replace this login in Keychain? [y/N]")
    guard readLine()?.lowercased() == "y" else { return }
    guard credential.save(for: server, replace: true) else {
        throw Problem("Keychain could not save the SFTP login.")
    }
    print("SFTP login saved in Keychain.")
}

do {
    let args = CommandLine.arguments
    if args.dropFirst().first == "--connect" {
        try connectInteractively(args)
    } else {
        guard args.count == 3, args[1].hasPrefix("/"), args[2].hasPrefix("/") else {
            throw Problem("Frame Review supplies the SFTP manifest and result paths.")
        }
        try export(URL(fileURLWithPath: args[1]), URL(fileURLWithPath: args[2]))
    }
} catch {
    let message = (error as? Problem)?.message ?? "Could not open the SFTP export job or save its result."
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(EXIT_FAILURE)
}
