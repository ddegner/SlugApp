import Foundation

struct Resource {
    var path = ""
    var folder = false
    var id: Int?
    var bytes: Int64?
    var etag: String?
    var permissions = ""
    var free: Int64?
    var shared = false

    var name: String { String(path.split(separator: "/").last ?? "") }
}

/// DAV can return 207 even if individual properties failed. Accept only successful propstats.
private final class DAVParser: NSObject, XMLParserDelegate {
    private var stack = [String]()
    private var text = ""
    private var current = Resource()
    private var fields = [String: String]()
    private var status = ""
    private var records = [Resource]()
    private var valid = true

    func read(_ bytes: Data) throws -> [Resource] {
        let parser = XMLParser(data: bytes)
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        parser.delegate = self
        try require(parser.parse() && valid && stack.isEmpty && !records.isEmpty, "Invalid Nextcloud folder listing.")
        return records
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String]) {
        let tag = (namespaceURI == "DAV:" ? "d:" : namespaceURI == "http://owncloud.org/ns" ? "oc:" : "?:") + elementName
        if stack.isEmpty && tag != "d:multistatus" { valid = false }
        if tag == "d:response" { current = Resource() }
        if tag == "d:propstat" { fields = [:]; status = "" }
        if tag == "d:collection" && stack.last == "d:resourcetype" { fields[tag] = "1" }
        if tag == "oc:share-type" { fields[tag] = "1" }
        text = ""
        stack.append(tag)
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName: String?) {
        guard let tag = stack.popLast() else { valid = false; return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if stack.last == "d:prop" { fields[tag] = trimmed }
        switch tag {
        case "d:href" where stack.last == "d:response":
            guard let decoded = trimmed.removingPercentEncoding, decoded.hasPrefix("/"),
                  !trimmed.lowercased().contains("%2f") else { valid = false; return }
            current.path = decoded.hasSuffix("/") ? String(decoded.dropLast()) : decoded
        case "d:status" where stack.last == "d:propstat":
            status = trimmed
        case "d:propstat":
            guard status.split(separator: " ").dropFirst().first == "200" else { return }
            current.folder = current.folder || fields["d:collection"] != nil
            current.shared = current.shared || fields["oc:share-type"] != nil
            if let v = fields["oc:fileid"] { current.id = Int(v) }
            if let v = fields["oc:permissions"] { current.permissions = v }
            if let v = fields["d:getcontentlength"] { current.bytes = Int64(v) }
            if let v = fields["d:getetag"] { current.etag = v }
            if let v = fields["d:quota-available-bytes"] { current.free = Int64(v) }
        case "d:response":
            if current.path.isEmpty { valid = false }
            records.append(current)
        default: break
        }
    }
}

struct Listing {
    let root: Resource
    let children: [String: Resource]
}

extension Connection {
    func davPath(_ folder: String? = nil) -> String {
        "/remote.php/dav/files/\(account)/Outgoing" + (folder.map { "/" + $0 } ?? "")
    }

    func remotePath(_ path: String) -> String {
        path.components(separatedBy: "/").map(\.encoded).joined(separator: "/")
    }

    func list(_ path: String, publicAccess: Bool = false, depth: Int = 1) throws -> Listing {
        let body = """
        <?xml version="1.0" encoding="utf-8"?>
        <d:propfind xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns"><d:prop>
        <d:resourcetype/><d:getcontentlength/><d:getetag/><oc:fileid/>
        <oc:permissions/><d:quota-available-bytes/><oc:share-types/>
        </d:prop></d:propfind>
        """
        let response = try request("PROPFIND", remotePath(path) + "/",
                                   headers: ["Depth: \(depth)", "Content-Type: application/xml",
                                             "X-Requested-With: XMLHttpRequest"], body: body, authenticated: !publicAccess)
        try response.check(207, "folder verification")
        var root: Resource?
        var children: [String: Resource] = [:]
        for resource in try DAVParser().read(response.data) {
            if resource.path == path {
                try require(root == nil && resource.folder, "The requested folder was not confirmed.")
                root = resource
            } else {
                try require(depth == 1 && resource.path == path + "/" + resource.name &&
                            children[resource.name] == nil, "Unexpected entry in Nextcloud folder.")
                children[resource.name] = resource
            }
        }
        guard let root else { throw Problem("Nextcloud returned the wrong folder.") }
        return Listing(root: root, children: children)
    }

    private var shares: String { "apps/files_sharing/api/v1/shares" }

    func requirePrivate(_ path: String, resource: Resource) throws {
        let data = try ocs(shares + "?path=" + path.encoded + "&reshares=true", operation: "sharing check")
        try require(!resource.shared && (data as? [Any])?.isEmpty == true, "The destination already grants access. Check sharing in Nextcloud.")
    }

    func destination(_ proposed: String?, bytes: Int64, names selected: Set<String>, share: Bool) throws -> (String?, Int) {
        let parent = try list(davPath())
        let permissions = "CR" + (proposed == nil ? "" : "K") + (share ? "G" : "")
        guard let parentID = parent.root.id, parentID > 0,
              Set(permissions).isSubset(of: Set(parent.root.permissions)) else {
            throw Problem("Check Outgoing folder permissions.")
        }
        if let free = parent.root.free, free >= 0 { try require(free >= bytes, "Insufficient space in Outgoing.") }
        try requirePrivate("/Outgoing", resource: parent.root)
        let names = Set(parent.children.keys.map { $0.lowercased() })
        guard let proposed else {
            try require(names.isDisjoint(with: selected), "A filename already exists in Outgoing.")
            return (nil, parentID)
        }
        var folder = proposed
        var index = 2
        while names.contains(folder.lowercased()) {
            folder = proposed + " \(index)"
            index += 1
        }
        try require(validName(folder), "Use a shorter folder name.")
        let path = davPath(folder)
        try request("MKCOL", remotePath(path), headers: ["If-None-Match: *"]).check(201, "folder creation")
        let created = try list(path)
        guard let id = created.root.id, id > 0, id != parent.root.id, created.children.isEmpty,
              !created.root.shared, Set(share ? "GCR" : "CR").isSubset(of: Set(created.root.permissions)) else {
            throw Problem("Could not verify a new, empty delivery folder.")
        }
        try requirePrivate("/Outgoing/" + folder, resource: created.root)
        return (folder, id)
    }

    func verifyFolder(_ folder: String?, id: Int, files: [Photo], ids: [String: Int]) throws {
        let current = try list(davPath(folder))
        try require(current.root.id == id && (folder == nil || current.children.count == files.count) && !current.root.shared,
                    "Folder changed before sharing.")
        for photo in files {
            guard let item = current.children[photo.name], !item.folder, !item.shared,
                  item.id == ids[photo.name], item.bytes == photo.bytes else {
                throw Problem("The uploaded folder does not match the selection.")
            }
        }
        if let folder {
            try requirePrivate("/Outgoing", resource: try list(davPath(), depth: 0).root)
            try requirePrivate("/Outgoing/" + folder, resource: current.root)
        } else {
            try requirePrivate("/Outgoing", resource: current.root)
        }
    }

    func upload(_ photo: Photo, folder: String?) throws -> Int {
        let source = try photo.openVerified()
        defer { try? source.close() }
        let dest = remotePath(davPath(folder) + "/" + photo.name)
        let response = try request("PUT", dest, headers: ["If-None-Match: *", "Content-Type: \(photo.contentType)",
                                                         "OC-Total-Length: \(photo.bytes)"], file: source, size: photo.bytes)
        try response.check(201, "upload")
        return try verifyFile(dest, bytes: photo.bytes)
    }

    private func verifyFile(_ dest: String, bytes: Int64, publicAccess: Bool = false) throws -> Int {
        let checkFile = try request("PROPFIND", dest, headers: ["Depth: 0", "Content-Type: application/xml",
                                                               "X-Requested-With: XMLHttpRequest"],
                                    body: """
                                    <d:propfind xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns"><d:prop>
                                    <d:resourcetype/><d:getcontentlength/><oc:fileid/><d:getetag/></d:prop></d:propfind>
                                    """, authenticated: !publicAccess)
        try checkFile.check(207, "file verification")
        let entries = try DAVParser().read(checkFile.data)
        guard entries.count == 1, let entry = entries.first, entry.path == dest.removingPercentEncoding,
              !entry.folder, let id = entry.id, id > 0, entry.bytes == bytes, entry.etag?.isEmpty == false else {
            throw Problem("Could not confirm the uploaded file.")
        }
        return id
    }

    private func createLink(name: String, kind: String, id: Int, expiration: String?) throws -> (String, String) {
        try require(validName(name), "Only an individual delivery can be shared.")
        let path = "/Outgoing/" + name
        var form = "path=" + path.encoded + "&shareType=3&permissions=1&publicUpload=false"
        if let expiration { form += "&expireDate=" + expiration }
        let created = try ocs(shares, form: form, operation: "link creation") as? [String: Any]
        func number(_ raw: Any?) -> Int? { (raw as? Int) ?? (raw as? String).flatMap(Int.init) }
        guard let shareID = number(created?["id"]), shareID > 0 else { throw Problem("Missing link identifier.") }
        let data = try ocs(shares + "/\(shareID)", operation: "link verification")
        let records = data as? [[String: Any]] ?? []
        guard records.count == 1, let item = records.first,
              number(item["id"]) == shareID, item["uid_owner"] as? String == account,
              item["path"] as? String == path, item["item_type"] as? String == kind,
              number(item["file_source"]) == id, number(item["share_type"]) == 3,
              let rights = number(item["permissions"]), [1, 17].contains(rights),
              number(item["hide_download"]) == 0, item["password"] is NSNull,
              let token = item["token"] as? String, token.wholeMatch(of: /[a-zA-Z0-9_-]+/) != nil,
              let url = item["url"] as? String, [server + "/s/" + token, server + "/index.php/s/" + token].contains(url),
              created?["url"] as? String == url else { throw Problem("The link or its permissions did not match the preset.") }
        if let expiration {
            try require((item["expiration"] as? String).map { String($0.prefix(10)) } == expiration, "Unexpected expiration date.")
        } else {
            try require(item["expiration"] is NSNull, "Nextcloud imposed an expiration date.")
        }
        if let attributes = item["attributes"], !(attributes is NSNull) {
            let decoded = (attributes as? String).flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) }
            guard let attributes = (decoded ?? attributes) as? [[String: Any]],
                  !attributes.contains(where: { $0["key"] as? String == "download" && $0["value"] as? Bool != true }) else {
                throw Problem("Downloads could not be verified.")
            }
        }
        return (url, token)
    }

    func shareFile(_ file: Photo, id: Int, expiration: String?) throws -> String {
        let (url, token) = try createLink(name: file.name, kind: "file", id: id, expiration: expiration)
        let publicID = try verifyFile("/public.php/dav/files/" + token, bytes: file.bytes, publicAccess: true)
        try require(publicID == id, "Public link did not match the uploaded file.")
        return url
    }

    func share(_ folder: String, id: Int, files: [Photo], expiration: String?) throws -> String {
        let (url, token) = try createLink(name: folder, kind: "folder", id: id, expiration: expiration)
        // A separate request with no credentials or cookies sees exactly the recipient's folder.
        let visible = try list("/public.php/dav/files/" + token, publicAccess: true)
        try require(visible.children.count == files.count, "Unexpected contents in public folder.")
        for photo in files {
            guard let entry = visible.children[photo.name], !entry.folder, entry.bytes == photo.bytes else {
                throw Problem("The public folder does not match this delivery.")
            }
        }
        return url
    }
}
