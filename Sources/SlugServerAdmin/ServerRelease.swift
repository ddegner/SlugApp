import Foundation
import SlugWire
#if os(Linux)
import Glibc
#else
import Darwin
#endif

extension ServerShare {
    /// A checksum only has authority after verifying its author. Check a
    /// private copy, then use exactly those bytes to verify the staged inputs.
    static func verifiedManifest(from root: String, staging: String) throws -> [Substring] {
        for name in ["SHA256SUMS", "SHA256SUMS.sig"] {
            var info = stat()
            let path = root + "/" + name
            guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  info.st_size > 0, info.st_size <= 65536 else {
                throw ShareError("Missing or invalid signed release file \(name).")
            }
            try FileManager.default.copyItem(atPath: path, toPath: staging + "/" + name)
        }
        let manifest = staging + "/SHA256SUMS"
        #if os(Linux)
        let trust = NSHomeDirectory() + "/.config/slug-server/allowed_signers"
        guard exists(trust) else {
            throw ShareError("Verify the publisher’s SSH signing key independently and install it in \(trust) before setup.")
        }
        _ = try file(trust)
        _ = try run("/usr/bin/ssh-keygen", ["-Y", "verify", "-f", trust, "-I", "slug-server",
                                            "-n", "slug-server-release", "-s", manifest + ".sig"],
                    input: Data(contentsOf: URL(fileURLWithPath: manifest)))
        #else
        try verifyDeveloperID(manifest, identifier: "com.degner.slug-server.manifest", detached: true)
        #endif
        return try String(contentsOfFile: manifest, encoding: .utf8).split(separator: "\n")
    }

    #if os(Linux)
    static func prepareWorkerImage(staging: String) throws {
        let podman = "/usr/bin/podman"
        let local = ["--remote=false"]
        guard geteuid() != 0, try run(podman, local + ["info", "--format", "{{.Host.Security.Rootless}}"]) == "true" else {
            throw ShareError("Run setup as the ordinary serving account with rootless Podman.")
        }
        let pin = try readLine(staging + "/image-id")
        try validateImage(pin)
        let id = String(pin.dropFirst(7))
        _ = try run(podman, local + ["load", "--input", staging + "/worker.oci"])
        #if arch(arm64)
        let arch = "arm64"
        #else
        let arch = "amd64"
        #endif
        let result = try run(podman, local + ["image", "inspect", "--format", "{{.Id}} {{.Os}}/{{.Architecture}}", id])
        guard result == "\(id) linux/\(arch)" else {
            throw ShareError("The signed image is unavailable or belongs to another processor.")
        }
    }
    #else
    static func verifyDeveloperID(_ path: String, identifier: String, detached: Bool = false) throws {
        let requirement = "=anchor apple generic and identifier \"\(identifier)\"" +
            " and certificate 1[field.1.2.840.113635.100.6.2.6] exists" +
            " and certificate leaf[field.1.2.840.113635.100.6.1.13] exists" +
            " and certificate leaf[subject.OU] = \"Q26G342EEL\""
        var args = ["--verify", "--strict", "-R", requirement]
        if detached { args += ["--detached", path + ".sig"] }
        _ = try run("/usr/bin/codesign", args + [path])
    }
    #endif

    /// Advisory only. An update still requires a separately authenticated release.
    package static func updateStatus() -> String {
        let source = "https://github.com/ddegner/SlugApp/releases/latest/download/Slug-Server-version.json"
        guard let text = try? run("/usr/bin/curl", ["--disable", "--fail", "--silent", "--location",
            "--proto", "=https", "--max-time", "5", "--max-filesize", "4096", source]) else {
            return "Unavailable. Check the Slug releases page."
        }
        return describeUpdate(Data(text.utf8))
    }

    static func describeUpdate(_ data: Data) -> String {
        struct Release: Decodable { let version: String; let build: Int }
        guard let release = try? JSONDecoder().decode(Release.self, from: data), release.build > 0,
              let current = SlugWire.versionNumbers(version), let newest = SlugWire.versionNumbers(release.version) else {
            return "Unavailable. Check the Slug releases page."
        }
        guard (current + [build]).lexicographicallyPrecedes(newest + [release.build]) else {
            return "No newer release listed."
        }
        let advice = current.prefix(2) == newest.prefix(2) ? "" : " Update the Mac app too."
        return "\(release.version) (build \(release.build)) available.\(advice)"
    }
}
