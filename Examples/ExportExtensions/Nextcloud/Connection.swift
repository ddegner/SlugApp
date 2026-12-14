import AppKit
import Security

struct Problem: Error {
    let message: String
    init(_ message: String) { self.message = message }
}

func require(_ ok: Bool, _ message: String) throws {
    if !ok { throw Problem(message) }
}

extension String {
    var encoded: String {
        let unreserved = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.~")
        return addingPercentEncoding(withAllowedCharacters: unreserved)!
    }
}

struct HTTPResponse {
    let status: Int
    let data: Data

    func check(_ expected: Int, _ action: String) throws {
        guard status == expected else {
            switch status {
            case 0: throw Problem("No confirmation from Nextcloud during \(action).")
            case 401: throw Problem("Nextcloud denied access during \(action). Check the connected account.")
            case 507: throw Problem("Nextcloud has insufficient space.")
            case 412: throw Problem("An item with that name already exists.")
            default: throw Problem("Nextcloud returned HTTP \(status) during \(action).")
            }
        }
    }

    func json(_ operation: String) throws -> [String: Any] {
        try check(200, operation)
        guard let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw Problem("Nextcloud returned invalid data during \(operation).")
        }
        return value
    }
}

struct Credential: Codable {
    let server: String
    let loginName: String
    let appPassword: String

    var authorization: String {
        "Authorization: Basic " + Data("\(loginName):\(appPassword)".utf8).base64EncodedString()
    }
}

final class Connection {
    let server: String
    let account: String
    let stop: URL
    private var credential: Credential?

    init(options: [String: String], stop: URL) throws {
        guard let raw = options["server"], let user = options["account"], validName(user),
              let url = URL(string: raw, encodingInvalidCharacters: false), url.host?.isEmpty == false,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              ["", "/"].contains(url.path), !raw.contains("\\") else {
            throw Problem("Enter the Nextcloud server origin and user ID.")
        }
        #if LOCAL_TEST
        try require(url.scheme == "http" && url.host == "127.0.0.1", "Tests must use loopback.")
        #else
        try require(url.scheme == "https", "Use an HTTPS Nextcloud server.")
        #endif
        self.server = raw.hasSuffix("/") ? String(raw.dropLast()) : raw
        self.account = user
        self.stop = stop
    }

    func checkStop() throws {
        try require(!FileManager.default.fileExists(atPath: stop.path), "Export stopped.")
    }

    func request(_ method: String, _ path: String, headers: [String] = [], body: String? = nil,
                 file: FileHandle? = nil, size: Int64 = 0, authenticated: Bool = true) throws -> HTTPResponse {
        try checkStop()
        try require(path.hasPrefix("/") && !path.hasPrefix("//"), "Invalid Nextcloud endpoint.")
        var fields = headers + ["Expect:"]
        if authenticated {
            guard let credential else { throw Problem("Connect Nextcloud first.") }
            fields.append(credential.authorization)
        }
        let storage = fields.map { $0 as NSString }
        var pointers = storage.map { $0.utf8String } + [nil]
        let reply = withExtendedLifetime(storage) {
            request_once(server + path, method, &pointers, body, file?.fileDescriptor ?? -1, size, stop.path)
        }
        let bytes = reply.bytes.map { Data(bytesNoCopy: $0, count: reply.length, deallocator: .free) } ?? Data()
        return HTTPResponse(status: reply.status, data: bytes)
    }

    func ocs(_ path: String, form: String? = nil, operation: String) throws -> Any {
        let suffix = path.contains("?") ? "&format=json" : "?format=json"
        let response = try request(form == nil ? "GET" : "POST", "/ocs/v2.php/" + path + suffix,
                                   headers: ["OCS-APIRequest: true", "Accept: application/json",
                                             "Content-Type: application/x-www-form-urlencoded"], body: form)
        let json = try response.json(operation)
        guard let envelope = json["ocs"] as? [String: Any], let meta = envelope["meta"] as? [String: Any],
              meta["status"] as? String == "ok", let code = meta["statuscode"] as? Int,
              [100, 200].contains(code), let data = envelope["data"] else {
            throw Problem("Nextcloud did not confirm \(operation).")
        }
        return data
    }

    private func verifyAccount() throws {
        let data = try ocs("cloud/user", operation: "account verification") as? [String: Any]
        try require(data?["id"] as? String == account, "The signed-in Nextcloud account does not match the preset.")
    }

    func connect() throws {
        #if LOCAL_TEST
        credential = Credential(server: server, loginName: "fixture", appPassword: "fake-secret")
        try verifyAccount()
        #else
        let key: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                  kSecAttrService as String: "org.framereview.nextcloud.\(server)",
                                  kSecAttrAccount as String: account]
        var lookup = key
        lookup[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(lookup as CFDictionary, &result)
        if status == errSecSuccess {
            guard let data = result as? Data, let saved = try? JSONDecoder().decode(Credential.self, from: data),
                  saved.server == server else { throw Problem("Check the Nextcloud entry in Keychain.") }
            credential = saved
            return try verifyAccount()
        }
        try require(status == errSecItemNotFound, "Keychain could not open this Nextcloud account.")
        let fresh = try login()
        credential = fresh
        try verifyAccount()
        var entry = key
        entry[kSecValueData as String] = try JSONEncoder().encode(fresh)
        entry[kSecAttrLabel as String] = "Frame Review Nextcloud (\(account) at \(server))"
        try require(SecItemAdd(entry as CFDictionary, nil) == errSecSuccess, "Keychain could not save the Nextcloud login.")
        #endif
    }

    private func login() throws -> Credential {
        let start = try request("POST", "/index.php/login/v2", body: "", authenticated: false).json("login")
        guard let login = start["login"] as? String, login.hasPrefix(server + "/"),
              let web = URL(string: login), let poll = start["poll"] as? [String: String],
              let token = poll["token"], let endpoint = poll["endpoint"], endpoint.hasPrefix(server + "/"),
              NSWorkspace.shared.open(web) else { throw Problem("Nextcloud could not open browser sign-in.") }
        // Only this browser authorization exchange polls. File and sharing writes run once.
        let deadline = Date().addingTimeInterval(1200)
        while Date() < deadline {
            try checkStop()
            Thread.sleep(forTimeInterval: 2)
            let response = try request("POST", String(endpoint.dropFirst(server.count)),
                                       body: "token=" + token.encoded, authenticated: false)
            if response.status == 404 { continue }
            try response.check(200, "login")
            guard let grant = try? JSONDecoder().decode(Credential.self, from: response.data),
                  grant.server == server || grant.server == server + "/",
                  !grant.loginName.isEmpty, !grant.loginName.contains(":"), !grant.appPassword.isEmpty else {
                throw Problem("The Nextcloud login did not match this server.")
            }
            return Credential(server: server, loginName: grant.loginName, appPassword: grant.appPassword)
        }
        throw Problem("Nextcloud sign-in expired.")
    }
}
