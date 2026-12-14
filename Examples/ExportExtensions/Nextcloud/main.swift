import Foundation
import ImageIO
import UniformTypeIdentifiers

let identifier = "org.framereview.nextcloud"

func validName(_ s: String) -> Bool {
    !s.isEmpty && s.utf8.count <= 255 && !s.hasPrefix(".") && !s.hasSuffix(".") &&
    s == s.trimmingCharacters(in: .whitespacesAndNewlines) &&
    s.rangeOfCharacter(from: CharacterSet(charactersIn: "/\\:").union(.controlCharacters)) == nil
}

struct Job: Decodable {
    struct File: Decodable { let path: String; let kind: String; let byteCount: Int64 }
    struct Capture: Decodable { let id: String; let files: [File] }
    let protocolVersion: Int
    let jobID: UUID
    let extensionIdentifier: String
    let destination: String
    let options: [String: String]
    let captures: [Capture]
}

struct Photo {
    let id: String
    let name: String
    let url: URL
    let bytes: Int64
    let contentType: String
    let device: dev_t
    let inode: ino_t
    let modified: timespec

    init(_ file: Job.File, capture: Job.Capture, root: URL) throws {
        guard file.byteCount > 0,
              UUID(uuidString: capture.id)?.uuidString == capture.id.uppercased(),
              let leaf = file.path.components(separatedBy: "/").last, validName(leaf),
              file.path.utf8.elementsEqual("files/\(capture.id)/\(leaf)".utf8),
              !leaf.isEmpty else { throw Problem("Invalid prepared file.") }
        let ext = (leaf as NSString).pathExtension.lowercased()
        switch file.kind {
        case "raster" where ["jpg", "jpeg", "jpe", "jfif"].contains(ext): contentType = "image/jpeg"
        case "raw" where ["arw", "cr2", "cr3", "crw", "dng", "nef", "nrw", "raf", "orf", "rw2", "pef",
                          "sr2", "srf", "srw", "x3f", "3fr", "iiq", "mos"].contains(ext):
            contentType = "application/octet-stream"
        case "xmp" where ext == "xmp": contentType = "application/rdf+xml"
        default: throw Problem("Select JPEG, RAW or XMP files.")
        }
        let path = root.appendingPathComponent(file.path)
        var state = stat()
        try require(path.resolvingSymlinksInPath().path == path.path && lstat(path.path, &state) == 0 &&
                    state.st_mode & S_IFMT == S_IFREG && state.st_size == file.byteCount && state.st_nlink == 1,
                    "The prepared file is missing or changed.")
        if file.kind == "raster" {
            let options = [kCGImageSourceShouldCache: false] as CFDictionary
            guard let source = CGImageSourceCreateWithURL(path as CFURL, options),
                  CGImageSourceGetType(source) as String? == UTType.jpeg.identifier,
                  CGImageSourceGetCount(source) == 1, CGImageSourceCopyPropertiesAtIndex(source, 0, options) != nil,
                  CGImageSourceGetStatus(source) == .statusComplete else { throw Problem("Invalid JPEG. Check the selection.") }
        }
        id = capture.id
        name = leaf.precomposedStringWithCanonicalMapping
        url = path
        bytes = file.byteCount
        device = state.st_dev
        inode = state.st_ino
        modified = state.st_mtimespec
    }

    func openVerified() throws -> FileHandle {
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        var state = stat()
        guard fd >= 0, fstat(fd, &state) == 0, state.st_dev == device, state.st_ino == inode,
              state.st_nlink == 1, state.st_size == bytes, state.st_mtimespec.tv_sec == modified.tv_sec,
              state.st_mtimespec.tv_nsec == modified.tv_nsec else {
            if fd >= 0 { close(fd) }
            throw Problem("The prepared file changed.")
        }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }
}

struct Receipt: Encodable {
    struct Entry: Encodable {
        let id: String
        let status: String
        var outputIdentifier: String?
        var message: String?
    }

    let protocolVersion = 2
    let extensionIdentifier = identifier
    let jobID: UUID
    var captures = [Entry]()
    var shareURL: String?
    var shareURLs: [String]?
    var outputIssue: String?
    var values: [String: String]?

    func save(_ url: URL) throws {
        try JSONEncoder().encode(self).write(to: url, options: .atomic)
    }
}

func export(_ input: URL, _ output: URL) throws {
    let root = input.deletingLastPathComponent().resolvingSymlinksInPath()
    let bytes = try Data(contentsOf: input)
    try require(bytes.count <= 32 * 1024 * 1024, "Manifest too large.")
    let job = try JSONDecoder().decode(Job.self, from: bytes)
    try require(job.extensionIdentifier == identifier && job.protocolVersion == 2 &&
                root.lastPathComponent.uppercased() == job.jobID.uuidString &&
                input.resolvingSymlinksInPath().path == root.appendingPathComponent("manifest.json").path &&
                output.standardizedFileURL.path == input.deletingLastPathComponent().appendingPathComponent("result.json").standardizedFileURL.path &&
                (1...50000).contains(job.captures.count), "Wrong export job.")
    var receipt = Receipt(jobID: job.jobID)
    // Exclusive claim prevents a second launch from writing to this job.
    try JSONEncoder().encode(receipt).write(to: output, options: .withoutOverwriting)
    var uploading: String?
    var sharing = false
    do {
        let direct = job.destination == "/Outgoing"
        try require(direct || validName(job.destination), "Choose a single folder name inside Outgoing.")
        let expiration: String?
        switch job.options["access"] {
        case "No public link", "Anyone with link, no expiry": expiration = nil
        case "Anyone with link, 30 days":
            let calendar = Calendar(identifier: .gregorian)
            let date = calendar.date(byAdding: .day, value: 30, to: Date())!
            expiration = date.formatted(Date.ISO8601FormatStyle(timeZone: .current).year().month().day())
        default: throw Problem("Choose the link's access setting.")
        }
        let client = try Connection(options: job.options, stop: root.appendingPathComponent("stop"))
        var names = Set<String>()
        var captures = Set<String>()
        var size: Int64 = 0
        let groups = try job.captures.map { capture in
            try client.checkStop()
            try require((1...16).contains(capture.files.count) && captures.insert(capture.id.uppercased()).inserted,
                        "Invalid capture or file count.")
            return try capture.files.map { file in
                let photo = try Photo(file, capture: capture, root: root)
                try require(names.insert(photo.name.lowercased()).inserted,
                            "Duplicate filenames. Add {sequence} to the filename pattern.")
                try require(photo.bytes <= Int64.max - size, "Export too large.")
                size += photo.bytes
                return photo
            }
        }
        let files = groups.flatMap { $0 }
        let wantsLink = job.options["access"] != "No public link"
        try client.connect()
        let (folder, folderID) = try client.destination(direct ? nil : job.destination.precomposedStringWithCanonicalMapping,
                                                        bytes: size, names: names, share: wantsLink)
        receipt.values = ["folder": folder.map { "Outgoing/" + $0 } ?? "Outgoing", "folderID": String(folderID)]
        try receipt.save(output)
        var ids: [String: Int] = [:]
        for group in groups {
            var fileIDs: [String] = []
            for photo in group {
                try client.checkStop()
                uploading = photo.id
                let fileID = try client.upload(photo, folder: folder)
                ids[photo.name] = fileID
                fileIDs.append(String(fileID))
            }
            receipt.captures.append(.init(id: group[0].id, status: "accepted", outputIdentifier: fileIDs.joined(separator: ",")))
            uploading = nil
            try receipt.save(output)
        }
        try client.verifyFolder(folder, id: folderID, files: files, ids: ids)
        if wantsLink {
            sharing = true
            if let folder {
                receipt.shareURL = try client.share(folder, id: folderID, files: files, expiration: expiration)
            } else {
                let links = try files.map { file in
                    guard let id = ids[file.name] else { throw Problem("File not verified.") }
                    return try client.shareFile(file, id: id, expiration: expiration)
                }
                try require(Set(links).count == links.count, "Duplicate public links.")
                if links.count == 1 { receipt.shareURL = links[0] } else { receipt.shareURLs = links }
            }
        }
    } catch {
        let reason = (error as? Problem)?.message ?? "Could not verify the prepared files or Nextcloud response."
        if receipt.captures.count == job.captures.count {
            receipt.outputIssue = sharing ? "Photos uploaded. Link unconfirmed. Check sharing in Nextcloud. \(reason)"
                                          : "Photos uploaded. Folder not shared. \(reason)"
        } else {
            receipt.outputIssue = reason
            let known = Set(receipt.captures.map(\.id))
            for capture in job.captures where !known.contains(capture.id) {
                let uncertain = uploading == capture.id
                receipt.captures.append(.init(id: capture.id, status: uncertain ? "pending" : "failed",
                                              message: uncertain ? "Upload unconfirmed. Check Nextcloud." : "Not uploaded."))
            }
        }
    }
    try receipt.save(output)
}

do {
    let args = CommandLine.arguments
    if args.count == 4 && args[1] == "--connect" {
        let client = try Connection(options: ["server": args[2], "account": args[3]],
                                    stop: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        try client.connect()
        let root = try client.list(client.davPath(), depth: 0).root
        try client.requirePrivate("/Outgoing", resource: root)
        print("Connected to Outgoing.")
    } else {
        try require(args.count == 3, "Expected an export manifest and receipt path.")
        try export(URL(fileURLWithPath: args[1]), URL(fileURLWithPath: args[2]))
    }
} catch {
    let message = (error as? Problem)?.message ?? "Could not open the approved job or write its receipt."
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}
