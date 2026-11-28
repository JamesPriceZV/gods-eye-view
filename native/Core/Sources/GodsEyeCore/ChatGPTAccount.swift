import Foundation

public enum ChatGPTAccountError: LocalizedError, Equatable, Sendable {
    case authorizationUnavailable, authorizationInProgress, authorizationExpired
    case invalidCallback, consentDenied, invalidIdentity, invalidResponse
    case storageUnavailable, accountNotFound, reauthorizationRequired, revocationUnconfirmed
    case planUnavailable, noModels, usageLimited, invalidPrompt, turnInProgress
    case networkUnavailable, requestFailed, incompleteResponse, invalidMapAction, mapActionFailed

    public var errorDescription: String? {
        switch self {
        case .authorizationUnavailable: "ChatGPT sign-in could not be started."
        case .authorizationInProgress: "Complete or cancel the current ChatGPT sign-in."
        case .authorizationExpired: "The ChatGPT sign-in expired. Start again."
        case .invalidCallback: "The ChatGPT sign-in callback could not be verified."
        case .consentDenied: "ChatGPT sign-in or plan consent was declined."
        case .invalidIdentity: "The ChatGPT account identity could not be verified."
        case .invalidResponse: "ChatGPT returned an unexpected response."
        case .storageUnavailable: "The ChatGPT account could not be accessed in this device’s Keychain."
        case .accountNotFound: "Select a saved ChatGPT account."
        case .reauthorizationRequired: "Sign in to this ChatGPT account again."
        case .revocationUnconfirmed: "Signed out on this device. Confirm session revocation in ChatGPT Settings."
        case .planUnavailable: "ChatGPT plan usage is unavailable for this account."
        case .noModels: "This ChatGPT account has no eligible models."
        case .usageLimited: "ChatGPT usage is currently limited. Check your plan usage in ChatGPT Settings."
        case .invalidPrompt: "Enter a ChatGPT prompt within the allowed length."
        case .turnInProgress: "Wait for the current ChatGPT response or cancel it."
        case .networkUnavailable: "Couldn’t connect to ChatGPT."
        case .requestFailed: "ChatGPT rejected the request."
        case .incompleteResponse: "ChatGPT did not complete the response."
        case .invalidMapAction: "ChatGPT did not request exactly one supported map action."
        case .mapActionFailed: "The map could not complete the requested action."
        }
    }
}

public struct ChatGPTAuthorization: Sendable {
    public let id: UUID
    public let authorizationURL: URL
    public let redirectURI: URL
}

public struct ChatGPTAccountSummary: Identifiable, Equatable, Sendable {
    public let id: String
    public let email: String?
    public let isSignedIn: Bool
    public let canUsePlan: Bool
}

public struct ChatGPTGlobeActionResult: Encodable, Equatable, Sendable {
    public let ok: Bool
    public let cancelled: Bool
    public let heightKm: Double

    public init(ok: Bool, cancelled: Bool, heightKm: Double) {
        self.ok = ok
        self.cancelled = cancelled
        self.heightKm = heightKm
    }
}

public struct ChatGPTGlobeTurnResult: Equatable, Sendable {
    public let text: String
    public let callID: String
    public let result: ChatGPTGlobeActionResult
}

public actor ChatGPTAccountClient {
    public static let shared = ChatGPTAccountClient(
        http: ChatGPTURLSession(), storage: ChatGPTKeychain(), now: Date.init
    )

    private struct Attempt {
        let id = UUID()
        let redirect: URL
        let state: String
        let nonce: String
        let verifier: String
        let expires: Date
        let previous: Registration?
    }

    private struct SavedState: Codable {
        let hostID: String
        var registrations: [Registration] = []
    }

    private struct Registration: Codable {
        let id: String
        let clientID: String
        let subject: String
        var email: String?
        var credentials: Credentials?

        var summary: ChatGPTAccountSummary {
            ChatGPTAccountSummary(
                id: id, email: email, isSignedIn: credentials != nil, canUsePlan: credentials?.hasPlan == true
            )
        }
    }

    private struct Credentials: Codable, Sendable {
        let access: String
        let refresh: String?
        let scopes: Set<String>
        let expires: Date
        let sessionID: UUID

        var hasPlan: Bool { ChatGPTIdentity.planScopes.isSubset(of: scopes) }
    }

    private struct ExchangedTokens: Decodable {
        let accessToken: String
        let refreshToken: String?
        let idToken: String?
        let tokenType: String
        let expiresIn: Double
        let scope: String?

        enum CodingKeys: String, CodingKey {
            case accessToken = "access_token", refreshToken = "refresh_token", idToken = "id_token"
            case tokenType = "token_type", expiresIn = "expires_in", scope
        }
    }

    private struct Turn {
        let id: UUID
        let cancel: @Sendable () -> Void
    }

    private struct Discovery: Decodable {
        let issuer: String
        let revocation_endpoint: URL
    }

    private let http: any ChatGPTHTTP
    private let storage: any ChatGPTCredentialStorage
    private let now: @Sendable () -> Date
    private var saved: SavedState?
    private var pending: Attempt?
    private var completing: (id: UUID, accountID: String?)?
    private var turns: [String: Turn] = [:]
    private var disconnecting: Set<String> = []

    init(http: any ChatGPTHTTP, storage: any ChatGPTCredentialStorage, now: @escaping @Sendable () -> Date) {
        self.http = http
        self.storage = storage
        self.now = now
    }

    public func accounts() throws -> [ChatGPTAccountSummary] {
        try load().registrations.map(\.summary)
    }

    public func beginAuthorization(callbackPort: UInt16, accountID: String? = nil) throws -> ChatGPTAuthorization {
        guard callbackPort > 0 else { throw ChatGPTAccountError.authorizationUnavailable }
        if let pending, pending.expires <= now() { self.pending = nil }
        guard pending == nil, completing == nil else { throw ChatGPTAccountError.authorizationInProgress }
        var accountState = try load()
        let previous: Registration?
        if let accountID {
            guard !disconnecting.contains(accountID),
                  let matching = accountState.registrations.first(where: { $0.id == accountID })
            else { throw ChatGPTAccountError.accountNotFound }
            previous = matching
        } else {
            guard accountState.registrations.count < 32 else { throw ChatGPTAccountError.storageUnavailable }
            previous = nil
        }
        if accountState.hostID.isEmpty {
            accountState = SavedState(hostID: "urn:uuid:\(UUID().uuidString.lowercased())")
            try save(accountState)
        }
        let attempt = try Attempt(
            redirect: URL(string: "http://127.0.0.1:\(callbackPort)/auth/callback")!,
            state: ChatGPTIdentity.random(32), nonce: ChatGPTIdentity.random(32),
            verifier: ChatGPTIdentity.random(48), expires: now().addingTimeInterval(300), previous: previous
        )
        var authorize = URLComponents(url: ChatGPTIdentity.authorization, resolvingAgainstBaseURL: false)!
        authorize.queryItems = [
            .init(name: "client_id", value: previous?.clientID ?? ChatGPTIdentity.registrationClient),
            .init(name: "ext_agent_host_id", value: accountState.hostID),
            .init(name: "response_type", value: "code"),
            .init(name: "redirect_uri", value: attempt.redirect.absoluteString),
            .init(name: "scope", value: "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct"),
            .init(name: "resource", value: ChatGPTIdentity.resource),
            .init(name: "state", value: attempt.state),
            .init(name: "nonce", value: attempt.nonce),
            .init(name: "code_challenge_method", value: "S256"),
            .init(name: "code_challenge", value: ChatGPTIdentity.challenge(for: attempt.verifier)),
        ]
        if previous == nil { authorize.queryItems?.append(.init(name: "agent_name_hint", value: "God's Eye View")) }
        guard let url = authorize.url else { throw ChatGPTAccountError.authorizationUnavailable }
        pending = attempt
        return ChatGPTAuthorization(id: attempt.id, authorizationURL: url, redirectURI: attempt.redirect)
    }

    public func cancelAuthorization(id: UUID) {
        if pending?.id == id { pending = nil }
        if completing?.id == id { completing = nil }
    }

    public func completeAuthorization(callbackURL: URL) async throws -> ChatGPTAccountSummary {
        guard let attempt = pending, attempt.expires > now() else {
            pending = nil
            throw ChatGPTAccountError.authorizationExpired
        }
        let query = try Self.validatedCallback(callbackURL, redirect: attempt.redirect, state: attempt.state)
        pending = nil
        completing = (attempt.id, attempt.previous?.id)
        defer { if completing?.id == attempt.id { completing = nil } }
        if query["error"] != nil { throw ChatGPTAccountError.consentDenied }
        guard let code = query["code"], Self.formToken(code),
              let clientID = query["client_id"] ?? attempt.previous?.clientID,
              Self.clientID(clientID), clientID != ChatGPTIdentity.registrationClient,
              attempt.previous.map({ $0.clientID == clientID }) ?? true
        else { throw ChatGPTAccountError.invalidCallback }
        let exchanged = try await exchange([
            ("grant_type", "authorization_code"), ("client_id", clientID), ("code", code),
            ("code_verifier", attempt.verifier), ("redirect_uri", attempt.redirect.absoluteString),
            ("resource", ChatGPTIdentity.resource),
        ])
        try requireCompleting(attempt.id)
        guard let idToken = exchanged.idToken else { throw ChatGPTAccountError.invalidIdentity }
        let claims = try await verify(
            idToken, clientID: clientID, nonce: attempt.nonce, subject: attempt.previous?.subject
        )
        try requireCompleting(attempt.id)
        var accountState = try load()
        let savedIndex = accountState.registrations.firstIndex { $0.clientID == clientID }
        guard savedIndex.map({ accountState.registrations[$0].id == attempt.previous?.id }) ?? (attempt.previous == nil)
        else { throw ChatGPTAccountError.invalidIdentity }
        let profile = Registration(
            id: attempt.previous?.id ?? UUID().uuidString, clientID: clientID,
            subject: claims.sub, email: Self.safeEmail(claims.email),
            credentials: try credentials(exchanged, retaining: nil, sessionID: UUID())
        )
        if let savedIndex {
            turns[profile.id]?.cancel()
            accountState.registrations[savedIndex] = profile
        } else {
            accountState.registrations.append(profile)
        }
        try save(accountState)
        return profile.summary
    }

    public func disconnect(accountID: String) async throws {
        guard let account = try load().registrations.first(where: { $0.id == accountID })
        else { throw ChatGPTAccountError.accountNotFound }
        if let pending, pending.previous?.id == accountID { cancelAuthorization(id: pending.id) }
        if let completing, completing.accountID == accountID { cancelAuthorization(id: completing.id) }
        if disconnecting.contains(accountID) { throw ChatGPTAccountError.authorizationInProgress }
        let active = turns.removeValue(forKey: accountID)
        active?.cancel()
        guard let token = account.credentials?.refresh else {
            try clearCredentials(accountID: accountID)
            return
        }
        disconnecting.insert(accountID)
        defer { disconnecting.remove(accountID) }
        let revoked = await revoke(token, clientID: account.clientID)
        try clearCredentials(accountID: accountID)
        if !revoked { throw ChatGPTAccountError.revocationUnconfirmed }
    }

    public func responseText(accountID: String, prompt: String) async throws -> String {
        try await runTurn(accountID: accountID, prompt: prompt) { [http] access, validate in
            try await ChatGPTResponses.turn(prompt: prompt, credential: access, http: http, validateActive: validate)
        }
    }

    public func zoomToGlobe(
        accountID: String, prompt: String,
        action: @escaping @Sendable (String) async throws -> ChatGPTGlobeActionResult
    ) async throws -> ChatGPTGlobeTurnResult {
        try await runTurn(accountID: accountID, prompt: prompt) { [http] access, validate in
            try await ChatGPTResponses.zoomToGlobe(
                prompt: prompt, credential: access, http: http, validateActive: validate, action: action
            )
        }
    }

    private func runTurn<Result: Sendable>(
        accountID: String, prompt: String,
        operation: @escaping @Sendable (String, @Sendable () async throws -> Void) async throws -> Result
    ) async throws -> Result {
        guard !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, prompt.utf8.count <= 32_768
        else { throw ChatGPTAccountError.invalidPrompt }
        guard !disconnecting.contains(accountID) else { throw ChatGPTAccountError.reauthorizationRequired }
        guard turns[accountID] == nil else { throw ChatGPTAccountError.turnInProgress }
        let id = UUID()
        let task = Task {
            let credential = try await turnCredentials(accountID: accountID)
            return try await operation(credential.access) {
                try await self.checkActive(accountID: accountID, sessionID: credential.sessionID)
            }
        }
        turns[accountID] = Turn(id: id, cancel: { task.cancel() })
        defer { if turns[accountID]?.id == id { turns[accountID] = nil } }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private func turnCredentials(accountID: String) async throws -> Credentials {
        guard let account = try load().registrations.first(where: { $0.id == accountID }),
              let initial = account.credentials
        else { throw ChatGPTAccountError.reauthorizationRequired }
        guard initial.hasPlan else { throw ChatGPTAccountError.planUnavailable }
        return initial.expires > now().addingTimeInterval(60)
            ? initial
            : try await refresh(account: account, old: initial)
    }

    private func refresh(account: Registration, old: Credentials) async throws -> Credentials {
        try checkActive(accountID: account.id, sessionID: old.sessionID)
        guard let current = old.refresh else { throw ChatGPTAccountError.reauthorizationRequired }
        let exchanged = try await exchange([
            ("grant_type", "refresh_token"), ("client_id", account.clientID),
            ("refresh_token", current), ("resource", ChatGPTIdentity.resource),
        ])
        try checkActive(accountID: account.id, sessionID: old.sessionID)
        if let newIdentity = exchanged.idToken {
            _ = try await verify(newIdentity, clientID: account.clientID, nonce: nil, subject: account.subject)
        }
        try checkActive(accountID: account.id, sessionID: old.sessionID)
        let updated = try credentials(exchanged, retaining: old, sessionID: old.sessionID)
        var accountState = try load()
        guard let index = accountState.registrations.firstIndex(where: { $0.id == account.id }),
              updated.refresh != nil
        else { throw ChatGPTAccountError.reauthorizationRequired }
        accountState.registrations[index].credentials = updated
        try save(accountState)
        guard updated.hasPlan else { throw ChatGPTAccountError.planUnavailable }
        return updated
    }

    private func credentials(
        _ reply: ExchangedTokens, retaining old: Credentials?, sessionID: UUID
    ) throws -> Credentials {
        let scopes = reply.scope.map { Set($0.split(whereSeparator: \.isWhitespace).map(String.init)) }
            ?? old?.scopes ?? []
        guard Self.formToken(reply.accessToken), reply.tokenType.lowercased() == "bearer",
              reply.expiresIn.isFinite, reply.expiresIn > 0, reply.expiresIn <= 86_400,
              reply.refreshToken.map(Self.formToken) ?? true,
              old == nil || reply.refreshToken != nil,
              !scopes.contains("offline_access") || reply.refreshToken != nil
        else { throw ChatGPTAccountError.invalidResponse }
        return Credentials(
            access: reply.accessToken, refresh: reply.refreshToken, scopes: scopes,
            expires: now().addingTimeInterval(reply.expiresIn), sessionID: sessionID
        )
    }

    private func revoke(_ token: String, clientID: String) async -> Bool {
        let endpoint = URL(string: "\(ChatGPTIdentity.issuer)/api/accounts/oauth/revoke")!
        for attempt in 0..<2 {
            do {
                let reply = try await http.request(URLRequest(url: ChatGPTIdentity.discovery), bodyLimit: 65_536)
                guard reply.status < 500 else { throw ChatGPTAccountError.networkUnavailable }
                guard reply.status == 200,
                      let metadata = try? JSONDecoder().decode(Discovery.self, from: reply.body),
                      metadata.issuer == ChatGPTIdentity.issuer, metadata.revocation_endpoint == endpoint
                else { return false }
                let result = try await http.request(Self.form([
                    ("token", token), ("token_type_hint", "refresh_token"), ("client_id", clientID),
                ], url: endpoint), bodyLimit: 65_536)
                if result.status < 500 { return result.status == 200 }
            } catch {}
            if attempt == 0 { try? await Task.sleep(for: .milliseconds(400)) }
        }
        return false
    }

    private func exchange(_ pairs: [(String, String)]) async throws -> ExchangedTokens {
        let reply = try await http.request(Self.form(pairs, url: ChatGPTIdentity.token), bodyLimit: 131_072)
        if reply.status == 400 || reply.status == 401 { throw ChatGPTAccountError.reauthorizationRequired }
        guard reply.status == 200, let decoded = try? JSONDecoder().decode(ExchangedTokens.self, from: reply.body)
        else { throw ChatGPTAccountError.requestFailed }
        return decoded
    }

    private func verify(_ token: String, clientID: String, nonce: String?, subject: String?) async throws -> ChatGPTIdentity.Claims {
        let reply = try await http.request(URLRequest(url: ChatGPTIdentity.keys), bodyLimit: 131_072)
        guard reply.status == 200 else { throw ChatGPTAccountError.invalidIdentity }
        return try ChatGPTIdentity.verify(token, jwks: reply.body, clientID: clientID, nonce: nonce, subject: subject, now: now())
    }

    private func requireCompleting(_ id: UUID) throws {
        try Task.checkCancellation()
        guard completing?.id == id else { throw CancellationError() }
    }

    private func checkActive(accountID: String, sessionID: UUID) throws {
        try Task.checkCancellation()
        guard !disconnecting.contains(accountID),
              try load().registrations.first(where: { $0.id == accountID })?.credentials?.sessionID == sessionID
        else { throw CancellationError() }
    }

    private func clearCredentials(accountID: String) throws {
        var accountState = try load()
        guard let index = accountState.registrations.firstIndex(where: { $0.id == accountID }) else { return }
        accountState.registrations[index].credentials = nil
        try save(accountState)
    }

    private func load() throws -> SavedState {
        if let saved { return saved }
        if let bytes = try storage.load() {
            guard bytes.count <= 1_048_576,
                  let state = try? JSONDecoder().decode(SavedState.self, from: bytes),
                  state.registrations.count <= 32
            else { throw ChatGPTAccountError.storageUnavailable }
            saved = state
            return state
        }
        return SavedState(hostID: "")
    }

    private func save(_ state: SavedState) throws {
        let bytes = try JSONEncoder().encode(state)
        guard bytes.count <= 1_048_576 else { throw ChatGPTAccountError.storageUnavailable }
        try storage.save(bytes)
        saved = state
    }

    private static func validatedCallback(_ url: URL, redirect: URL, state: String) throws -> [String: String] {
        guard url.absoluteString.utf8.count <= 16_384, url.scheme == "http", url.host == "127.0.0.1",
              url.port == redirect.port, url.user == nil, url.password == nil, url.fragment == nil,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.percentEncodedPath == "/auth/callback", let items = components.queryItems
        else { throw ChatGPTAccountError.invalidCallback }
        var query: [String: String] = [:]
        for item in items {
            guard let value = item.value, query.updateValue(value, forKey: item.name) == nil
            else { throw ChatGPTAccountError.invalidCallback }
        }
        guard let returned = query["state"], ChatGPTIdentity.constantTimeEqual(returned, state),
              query["iss"] == nil || query["iss"] == ChatGPTIdentity.issuer
        else { throw ChatGPTAccountError.invalidCallback }
        return query
    }

    private static func form(_ pairs: [(String, String)], url: URL) -> URLRequest {
        let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        let encoded = pairs.map { key, value in
            "\(key)=\(value.addingPercentEncoding(withAllowedCharacters: unreserved)!)"
        }.joined(separator: "&")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(encoded.utf8)
        return request
    }

    private static func formToken(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 32_768 && value.utf8.allSatisfy { (33...126).contains($0) }
    }

    private static func clientID(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 256 && value.utf8.allSatisfy {
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0)
                || $0 == 45 || $0 == 46 || $0 == 95
        }
    }

    private static func safeEmail(_ email: String?) -> String? {
        guard let email, !email.isEmpty, email.utf8.count <= 320,
              !email.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { return nil }
        return email
    }
}
