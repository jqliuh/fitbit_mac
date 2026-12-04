import AppKit
import CryptoKit
import Network
import Security

enum GoogleError: LocalizedError {
    case clientFile, keychain, keychainRead(OSStatus), browser, callback, denied, missingPermissions, reconnect, unlinked
    case clientRejected, apiDisabled, apiDenied, response, temporary

    var errorDescription: String? {
        switch self {
        case .clientFile: "Choose a Google OAuth client JSON file for a Desktop app."
        case .keychain: "Couldn’t access the macOS Keychain."
        case .keychainRead(let status): "Couldn’t read the saved Google connection from macOS Keychain (\(status))."
        case .browser: "Couldn’t open the sign-in page in your browser."
        case .callback: "Google sign-in didn’t finish. Try connecting again."
        case .denied: "Google sign-in was canceled or access was declined."
        case .missingPermissions: "Allow both requested read-only permissions, then connect again."
        case .reconnect: "Google access expired or was revoked. Reconnect to continue."
        case .unlinked: "Sign in to Google Health on your phone with the same Google account first."
        case .clientRejected: "Google rejected this OAuth client. Check that the client is active and belongs to your project."
        case .apiDisabled: "Google Health API is disabled for the OAuth client’s project, or enablement is still taking effect."
        case .apiDenied: "Google Health refused access (403). Check the Google account linked to Fitbit and the OAuth project’s access settings."
        case .response: "Google Health returned an unexpected response."
        case .temporary: "Google Health is temporarily unavailable. The app will retry."
        }
    }
}

struct DesktopClient: Codable {
    let clientID: String
    let secret: String
    let projectID: String?

    private enum CodingKeys: String, CodingKey {
        case clientID = "client_id"
        case secret = "client_secret"
        case projectID = "project_id"
    }

    static func read(_ url: URL) throws -> Self {
        struct File: Decodable { let installed: DesktopClient }
        guard let data = try? Data(contentsOf: url),
              let client = try? JSONDecoder().decode(File.self, from: data).installed,
              client.clientID.hasSuffix(".apps.googleusercontent.com"), !client.secret.isEmpty else {
            throw GoogleError.clientFile
        }
        return client
    }

    var cloudProject: String? {
        guard let projectID, projectID.range(of: "^[a-z0-9][a-z0-9-]{0,62}$", options: .regularExpression) != nil else {
            return nil
        }
        return projectID
    }
}

struct GoogleGrant: Codable {
    let client: DesktopClient
    let refreshToken: String
}

struct GoogleToken: Decodable {
    let access_token: String
    let refresh_token: String?
    let expires_in: Double
    let scope: String?
}

enum GrantKeychain {
    private static let key: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "local.fitbit-glance.google-health",
        kSecAttrAccount as String: "Google Health",
        kSecAttrSynchronizable as String: false
    ]

    static func load() throws -> GoogleGrant? {
        var query = key
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw GoogleError.keychainRead(status) }
        guard let data = item as? Data else { throw GoogleError.keychain }
        return try JSONDecoder().decode(GoogleGrant.self, from: data)
    }

    static func save(_ grant: GoogleGrant) throws {
        let data = try JSONEncoder().encode(grant)
        let update = [kSecValueData as String: data]
        let status = SecItemUpdate(key as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            guard SecItemAdd(key.merging(update) { _, new in new } as CFDictionary, nil) == errSecSuccess else {
                throw GoogleError.keychain
            }
        } else if status != errSecSuccess {
            throw GoogleError.keychain
        }
    }

    static func clear() throws {
        let status = SecItemDelete(key as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw GoogleError.keychain }
    }
}

private final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

enum GoogleHTTP {
    static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 25
        config.httpShouldSetCookies = false
        return URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)
    }()

    static func postForm(_ fields: [String: String], to url: URL) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        request.httpBody = Data(fields.map { key, value in
            "\(key)=\(value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")"
        }.joined(separator: "&").utf8)
        return request
    }

    static func send(_ request: URLRequest, using session: URLSession = session) async throws -> (Data, Int) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw GoogleError.response }
        if http.statusCode == 429 || http.statusCode >= 500 { throw GoogleError.temporary }
        return (data, http.statusCode)
    }
}

enum GoogleOAuth {
    static let scopes = [
        "https://www.googleapis.com/auth/googlehealth.sleep.readonly",
        "https://www.googleapis.com/auth/googlehealth.health_metrics_and_measurements.readonly"
    ]

    @MainActor
    static func authorize(_ client: DesktopClient) async throws -> (GoogleGrant, GoogleToken) {
        let verifier = try random()
        let state = try random()
        let challenge = base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
        let browserCallback = try LoopbackCallback(state: state)
        let (code, redirect) = try await browserCallback.waitForCode { redirect in
            var url = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")!
            url.queryItems = [
                .init(name: "client_id", value: client.clientID),
                .init(name: "response_type", value: "code"),
                .init(name: "redirect_uri", value: redirect),
                .init(name: "scope", value: scopes.joined(separator: " ")),
                .init(name: "code_challenge", value: challenge),
                .init(name: "code_challenge_method", value: "S256"),
                .init(name: "state", value: state),
                .init(name: "access_type", value: "offline"),
                .init(name: "prompt", value: "consent select_account")
            ]
            return NSWorkspace.shared.open(url.url!)
        }

        let token = try await tokenRequest(client, fields: [
            "grant_type": "authorization_code", "code": code, "redirect_uri": redirect, "code_verifier": verifier
        ])
        guard let scope = token.scope, Set(scopes).isSubset(of: Set(scope.split(separator: " ").map(String.init))) else {
            try? await revoke(token.refresh_token ?? token.access_token)
            throw GoogleError.missingPermissions
        }
        guard let refresh = token.refresh_token, !refresh.isEmpty else { throw GoogleError.reconnect }
        return (GoogleGrant(client: client, refreshToken: refresh), token)
    }

    static func refresh(_ grant: GoogleGrant) async throws -> GoogleToken {
        try await tokenRequest(grant.client, fields: ["grant_type": "refresh_token", "refresh_token": grant.refreshToken])
    }

    static func revoke(_ token: String) async throws {
        let request = GoogleHTTP.postForm(["token": token], to: URL(string: "https://oauth2.googleapis.com/revoke")!)
        let (_, status) = try await GoogleHTTP.send(request)
        guard status == 200 || status == 400 else { throw GoogleError.temporary }
    }

    private static func tokenRequest(_ client: DesktopClient, fields: [String: String]) async throws -> GoogleToken {
        let form = fields.merging(["client_id": client.clientID, "client_secret": client.secret]) { _, value in value }
        let request = GoogleHTTP.postForm(form, to: URL(string: "https://oauth2.googleapis.com/token")!)
        let (data, status) = try await GoogleHTTP.send(request)
        if status == 400 || status == 401 {
            struct TokenFailure: Decodable { let error: String }
            if let error = try? JSONDecoder().decode(TokenFailure.self, from: data).error,
               ["invalid_client", "unauthorized_client", "deleted_client", "disabled_client"].contains(error) {
                throw GoogleError.clientRejected
            }
            if fields["grant_type"] == "refresh_token" { throw GoogleError.reconnect }
            throw GoogleError.callback
        }
        guard status == 200 else { throw GoogleError.clientRejected }
        return try JSONDecoder().decode(GoogleToken.self, from: data)
    }

    private static func random() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw GoogleError.callback
        }
        return base64URL(Data(bytes))
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}

@MainActor
final class LoopbackCallback {
    private let listener: NWListener
    private let state: String
    private var redirect: String?
    private var pending: CheckedContinuation<(String, String), Error>?

    init(state: String) throws {
        self.state = state
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: params)
    }

    func waitForCode(open: @escaping (String) -> Bool) async throws -> (String, String) {
        try await withCheckedThrowingContinuation { continuation in
            pending = continuation
            listener.stateUpdateHandler = { [weak self] state in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    switch state {
                    case .ready:
                        guard self.redirect == nil, let port = self.listener.port else { return }
                        let redirect = "http://127.0.0.1:\(port.rawValue)/oauth2callback"
                        self.redirect = redirect
                        if !open(redirect) { self.finish(.failure(GoogleError.browser)) }
                    case .failed:
                        self.finish(.failure(GoogleError.callback))
                    default: break
                    }
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                MainActor.assumeIsolated {
                    guard let self else { connection.cancel(); return }
                    connection.start(queue: .main)
                    self.read(connection)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 10) { connection.cancel() }
                }
            }
            listener.start(queue: .main)
            DispatchQueue.main.asyncAfter(deadline: .now() + 180) { [weak self] in
                self?.finish(.failure(GoogleError.callback))
            }
        }
    }

    private func read(_ connection: NWConnection, prefix: Data = Data()) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8_192) { [weak self] data, _, complete, error in
            MainActor.assumeIsolated {
                guard let self, error == nil else { connection.cancel(); return }
                let received = prefix + (data ?? Data())
                guard received.count <= 16_384 else { connection.cancel(); return }
                if let lineEnd = received.range(of: Data("\r\n".utf8))?.lowerBound {
                    self.handle(String(decoding: received[..<lineEnd], as: UTF8.self), on: connection)
                } else if !complete {
                    self.read(connection, prefix: received)
                } else {
                    connection.cancel()
                }
            }
        }
    }

    private func handle(_ line: String, on connection: NWConnection) {
        let parts = line.split(separator: " ")
        guard pending != nil, let redirect, parts.count == 3, parts[0] == "GET",
              let target = URLComponents(string: String(parts[1])), target.host == nil,
              target.path == "/oauth2callback", let query = target.queryItems,
              query.filter({ $0.name == "state" }).map(\.value) == [state] else {
            respond(connection, status: "400 Bad Request", message: "This is not a valid sign-in response.")
            return
        }
        let codes = query.filter { $0.name == "code" }.compactMap(\.value)
        if codes.count == 1, let code = codes.first, !code.isEmpty {
            respond(connection, status: "200 OK", message: "Return to Fitbit Glance to finish connecting.")
            finish(.success((code, redirect)))
        } else {
            respond(connection, status: "400 Bad Request", message: "Sign-in did not complete. Return to Fitbit Glance.")
            finish(.failure(GoogleError.denied))
        }
    }

    private func respond(_ connection: NWConnection, status: String, message: String) {
        let response = "HTTP/1.1 \(status)\r\nContent-Type: text/plain; charset=utf-8\r\nCache-Control: no-store\r\nReferrer-Policy: no-referrer\r\nContent-Length: \(message.utf8.count)\r\nConnection: close\r\n\r\n\(message)"
        connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
    }

    private func finish(_ result: Result<(String, String), Error>) {
        guard let continuation = pending else { return }
        pending = nil
        listener.cancel()
        continuation.resume(with: result)
    }
}
