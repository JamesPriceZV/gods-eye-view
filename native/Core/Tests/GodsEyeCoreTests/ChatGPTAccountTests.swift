import Foundation
import Security
import Synchronization
import Testing
@testable import GodsEyeCore

struct ChatGPTAccountTests {
    private let clock = Date(timeIntervalSince1970: 1_800_000_000)
    private let clientID = "oaiapp_fixture"
    private let subject = "fixture-subject"

    @Test
    func authorizationPinsTheDocumentedRedirectAndDoesNotRedeemAnInvalidCallback() async throws {
        let http = FixtureHTTP()
        let client = makeClient(http)
        let challenge = try await client.beginAuthorization(callbackPort: 14_550)
        let query = try values(challenge.authorizationURL)
        #expect(challenge.redirectURI.absoluteString == "http://127.0.0.1:14550/auth/callback")
        #expect(challenge.authorizationURL.host == "auth.openai.com")
        #expect(challenge.authorizationURL.path == "/api/accounts/authorize")
        #expect(query["client_id"] == "dynamic_agent_client")
        #expect(query["agent_name_hint"] == "God's Eye View")
        #expect(query["redirect_uri"] == challenge.redirectURI.absoluteString)
        #expect(query["resource"] == "https://api.openai.com/v1")
        #expect(query["code_challenge_method"] == "S256")
        #expect(query["code_challenge"]?.count == 43)
        #expect(query["state"] != query["nonce"])
        #expect(query["scope"] == "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct")
        let state = try #require(query["state"])
        await client.cancelAuthorization(id: UUID())
        await #expect(throws: ChatGPTAccountError.authorizationInProgress) {
            try await client.beginAuthorization(callbackPort: 14_551)
        }
        let wrongCallback = try #require(URL(string: "http://localhost:14550/auth/callback?state=\(state)"))
        let duplicatedState = try #require(URL(string: "\(challenge.redirectURI)?state=\(state)&state=\(state)"))
        for invalid in [wrongCallback, duplicatedState] {
            await #expect(throws: ChatGPTAccountError.invalidCallback) {
                try await client.completeAuthorization(callbackURL: invalid)
            }
        }
        await client.cancelAuthorization(id: challenge.id)
        await #expect(throws: ChatGPTAccountError.authorizationExpired) {
            try await client.completeAuthorization(callbackURL: challenge.redirectURI)
        }
        let next = try values(try await client.beginAuthorization(callbackPort: 14_551).authorizationURL)
        #expect(next["ext_agent_host_id"] == query["ext_agent_host_id"])
        #expect(next["state"] != state)
        #expect(await http.requests.isEmpty)
    }

    @Test
    func verifiesRSAIDTokenRenewsSessionStreamsCompletedTextAndRevokes() async throws {
        let http = FixtureHTTP()
        let client = makeClient(http)
        let challenge = try await client.beginAuthorization(callbackPort: 14_550)
        let source = try values(challenge.authorizationURL)
        let nonce = try #require(source["nonce"])
        let key = try FixtureRSA()
        let signed = try key.token(claims(client: clientID, nonce: nonce))
        try await http.enqueue(path: "/api/accounts/oauth/token", json: [
            "id_token": signed, "access_token": "fixture-initial-access", "refresh_token": "fixture-old-refresh",
            "token_type": "Bearer", "expires_in": 30,
            "scope": "openid offline_access resource.invoke chatgpt.tokens.use.direct",
        ])
        try await http.enqueue(path: "/.well-known/jwks.json", json: key.jwks())
        let signedIn = try await client.completeAuthorization(callbackURL: callback(challenge))
        #expect(signedIn.canUsePlan)
        #expect(signedIn.email == "fixture@example.test")
        #expect(try await client.accounts() == [signedIn])
        let exchanged = try #require(await http.requests.first)
        let form = try formValues(exchanged)
        #expect(form["client_id"] == clientID)
        #expect(form["redirect_uri"] == challenge.redirectURI.absoluteString)
        #expect(form["client_secret"] == nil)
        #expect(form["code_verifier"].map(ChatGPTIdentity.challenge) == source["code_challenge"])

        try await http.enqueue(path: "/api/accounts/oauth/token", json: [
            "access_token": "fixture-rotated-access", "refresh_token": "fixture-rotated-refresh",
            "token_type": "Bearer", "expires_in": 3600,
        ])
        try await http.enqueue(path: "/v1/models", json: ["models": [
            ["slug": "hidden", "visibility": "hidden"], ["slug": "fixture-visible", "visibility": "list"],
        ]])
        await http.enqueue(path: "/v1/responses", body: Data(completedSSE.utf8), contentType: "text/event-stream; charset=utf-8")
        #expect(try await client.responseText(accountID: signedIn.id, prompt: "Local synthetic prompt") == "Fixture answer.")
        let requests = await http.requests
        #expect(try formValues(requests[2])["refresh_token"] == "fixture-old-refresh")
        #expect(requests[3].value(forHTTPHeaderField: "Authorization") == "Bearer fixture-rotated-access")
        #expect(requests[4].value(forHTTPHeaderField: "Authorization") == "Bearer fixture-rotated-access")
        let postBody = try #require(requests[4].httpBody)
        let post = try #require(JSONSerialization.jsonObject(with: postBody) as? [String: Any])
        #expect(post["model"] as? String == "fixture-visible")
        #expect(post["store"] as? Bool == false)
        #expect(post["stream"] as? Bool == true)

        try await http.enqueue(path: "/.well-known/openid-configuration", json: [
            "issuer": "https://auth.openai.com", "revocation_endpoint": "https://auth.openai.com/api/accounts/oauth/revoke",
        ])
        await http.enqueue(path: "/api/accounts/oauth/revoke", body: Data(), contentType: nil)
        try await client.disconnect(accountID: signedIn.id)
        let revoke = try #require(await http.requests.last)
        #expect(try formValues(revoke)["token"] == "fixture-rotated-refresh")
        let retained = try #require(try await client.accounts().first)
        #expect(retained.id == signedIn.id)
        #expect(!retained.canUsePlan)
        await #expect(throws: ChatGPTAccountError.reauthorizationRequired) {
            try await client.responseText(accountID: signedIn.id, prompt: "Unused")
        }
        let returning = try values(try await client.beginAuthorization(callbackPort: 14_552, accountID: signedIn.id).authorizationURL)
        #expect(returning["client_id"] == clientID)
        #expect(returning["ext_agent_host_id"] == source["ext_agent_host_id"])
    }

    @Test
    func identityOnlyConsentDoesNotGrantInference() async throws {
        let http = FixtureHTTP()
        let client = makeClient(http)
        let challenge = try await client.beginAuthorization(callbackPort: 14_550)
        let nonce = try #require(try values(challenge.authorizationURL)["nonce"])
        let key = try FixtureRSA()
        let signed = try key.token(claims(client: clientID, nonce: nonce))
        try await http.enqueue(path: "/api/accounts/oauth/token", json: [
            "id_token": signed, "access_token": "fixture-identity-only",
            "token_type": "Bearer", "expires_in": 3600, "scope": "openid profile email",
        ])
        try await http.enqueue(path: "/.well-known/jwks.json", json: key.jwks())
        let signedIn = try await client.completeAuthorization(callbackURL: callback(challenge))
        #expect(!signedIn.canUsePlan)
        await #expect(throws: ChatGPTAccountError.planUnavailable) {
            try await client.responseText(accountID: signedIn.id, prompt: "Unused")
        }
        #expect(await http.requests.count == 2)
    }

    @Test
    func signedIdentityRequiresExactAudienceNonceAndSignature() throws {
        let key = try FixtureRSA()
        let jwks = try JSONSerialization.data(withJSONObject: key.jwks())
        let valid = try key.token(claims(client: clientID, nonce: "fixture-nonce"))
        #expect(try ChatGPTIdentity.verify(valid, jwks: jwks, clientID: clientID,
                                          nonce: "fixture-nonce", subject: subject, now: clock).sub == subject)
        for (audience, nonce) in [("wrong-client", "fixture-nonce"), (clientID, "wrong-nonce")] {
            #expect(throws: ChatGPTAccountError.invalidIdentity) {
                try ChatGPTIdentity.verify(valid, jwks: jwks, clientID: audience, nonce: nonce, subject: subject, now: clock)
            }
        }
        var parts = valid.split(separator: ".").map(String.init)
        parts[2].replaceSubrange(parts[2].startIndex...parts[2].startIndex, with: parts[2].first == "A" ? "B" : "A")
        #expect(throws: ChatGPTAccountError.invalidIdentity) {
            try ChatGPTIdentity.verify(parts.joined(separator: "."), jwks: jwks, clientID: clientID,
                                       nonce: "fixture-nonce", subject: subject, now: clock)
        }
    }

    @Test
    func textRequiresAnAuthoritativeCompletionEvent() throws {
        #expect(try ChatGPTResponses.completedText(Data(completedSSE.utf8)) == "Fixture answer.")
        let incomplete = "data: {\"type\":\"response.output_text.delta\",\"delta\":\"partial\"}\n\n"
        #expect(throws: ChatGPTAccountError.incompleteResponse) {
            try ChatGPTResponses.completedText(Data(incomplete.utf8))
        }
        #expect(throws: ChatGPTAccountError.incompleteResponse) {
            try ChatGPTResponses.completedText(Data("data: {\"type\":\"response.failed\"}\n\n".utf8))
        }
        let unsolicited = #"data: {"type":"response.completed","response":{"status":"completed","output":[{"type":"function_call"}]}}"#
        #expect(throws: ChatGPTAccountError.invalidResponse) {
            try ChatGPTResponses.completedText(Data((unsolicited + "\n\n").utf8))
        }
    }

    @Test
    func oneExactGlobeActionCarriesTheProviderIDAndActualMapResultBack() async throws {
        let http = FixtureHTTP()
        let invocations = Mutex<[String]>([])
        let reported = ChatGPTGlobeActionResult(ok: true, cancelled: false, heightKm: 21_350)
        let first: [[String: Any]] = [
            ["type": "reasoning", "id": "fixture-reasoning", "encrypted_content": "fixture-opaque"],
            functionCall(),
        ]
        try await prepareToolTurn(http, output: first)
        await http.enqueue(path: "/v1/responses", body: Data(completedSSE.utf8), contentType: "text/event-stream")
        let result = try await ChatGPTResponses.zoomToGlobe(
            prompt: "Call zoom_to_globe once with {} and report the result.", credential: "fixture-access",
            http: http, validateActive: {}
        ) { callID in
            invocations.withLock { $0.append(callID) }
            return reported
        }
        #expect(invocations.withLock { $0 } == ["call_fixture"])
        #expect(result.callID == "call_fixture")
        #expect(result.result == reported)
        #expect(result.text == "Fixture answer.")
        let requests = await http.requests
        #expect(requests.count == 3)
        let sent = try requestBody(requests[1])
        let second = try requestBody(requests[2])
        #expect(sent["model"] as? String == second["model"] as? String)
        #expect(second["previous_response_id"] == nil)
        let namespace = try #require((sent["tools"] as? [[String: Any]])?.first)
        let tool = try #require((namespace["tools"] as? [[String: Any]])?.first)
        #expect(namespace["name"] as? String == "gev")
        #expect(tool["name"] as? String == "zoom_to_globe")
        let input = try #require(second["input"] as? [[String: Any]])
        #expect(input.count == 4)
        #expect(input[1]["id"] as? String == "fixture-reasoning")
        #expect(input[1]["encrypted_content"] as? String == "fixture-opaque")
        #expect(input[2]["type"] as? String == "function_call")
        #expect(input[3]["call_id"] as? String == "call_fixture")
        let output = try #require(input[3]["output"] as? String)
        let values = try #require(JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any])
        #expect(values["ok"] as? Bool == true)
        #expect(values["cancelled"] as? Bool == false)
        #expect(values["heightKm"] as? Double == 21_350)
    }

    @Test
    func unsolicitedDuplicateOrNonemptyMapRequestsNeverExecute() async throws {
        let invocations = Mutex(0)
        for output in [
            [], [functionCall(), functionCall()],
            [functionCall(namespace: "other")],
            [functionCall(arguments: #"{"other":0}"#)],
        ] {
            let http = FixtureHTTP()
            try await prepareToolTurn(http, output: output)
            await #expect(throws: ChatGPTAccountError.invalidMapAction) {
                try await ChatGPTResponses.zoomToGlobe(prompt: "Fixture", credential: "fixture-access",
                                                      http: http, validateActive: {}) { _ in
                    invocations.withLock { $0 += 1 }
                    return ChatGPTGlobeActionResult(ok: true, cancelled: false, heightKm: 20_000)
                }
            }
            #expect(await http.requests.count == 2)
        }
        #expect(invocations.withLock { $0 } == 0)
    }

    @Test
    func cancelledMapOrDuplicateContinuationCannotBecomeCompletedTurn() async throws {
        for cancelled in [true, false] {
            let http = FixtureHTTP()
            let invocations = Mutex(0)
            try await prepareToolTurn(http, output: [functionCall()])
            if !cancelled {
                await http.enqueue(path: "/v1/responses", body: try sse([functionCall()]), contentType: "text/event-stream")
            }
            await #expect(throws: cancelled ? ChatGPTAccountError.mapActionFailed : ChatGPTAccountError.invalidMapAction) {
                try await ChatGPTResponses.zoomToGlobe(prompt: "Fixture", credential: "fixture-access",
                                                      http: http, validateActive: {}) { _ in
                    invocations.withLock { $0 += 1 }
                    return ChatGPTGlobeActionResult(ok: !cancelled, cancelled: cancelled, heightKm: 20_000)
                }
            }
            #expect(invocations.withLock { $0 } == 1)
            #expect(await http.requests.count == (cancelled ? 2 : 3))
        }
    }

    private var completedSSE: String {
        #"data: {"type":"response.completed","response":{"status":"completed","output":[{"type":"message","content":[{"type":"output_text","text":"Fixture answer."}]}]}}"# + "\r\n\r\n"
    }

    private func functionCall(namespace: String = "gev", arguments: String = "{}") -> [String: Any] {
        [
            "type": "function_call", "id": "fixture-tool-item", "call_id": "call_fixture",
            "namespace": namespace, "name": "zoom_to_globe", "arguments": arguments,
        ]
    }

    private func prepareToolTurn(_ http: FixtureHTTP, output: [[String: Any]]) async throws {
        try await http.enqueue(path: "/v1/models", json: ["models": [["slug": "fixture-visible", "visibility": "list"]]])
        await http.enqueue(path: "/v1/responses", body: try sse(output), contentType: "text/event-stream")
    }

    private func sse(_ output: [[String: Any]]) throws -> Data {
        let event = try JSONSerialization.data(withJSONObject: [
            "type": "response.completed", "response": ["status": "completed", "output": output],
        ])
        return Data("data: ".utf8) + event + Data("\n\n".utf8)
    }

    private func requestBody(_ request: URLRequest) throws -> [String: Any] {
        let bytes = try #require(request.httpBody)
        return try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
    }

    private func makeClient(_ http: FixtureHTTP) -> ChatGPTAccountClient {
        ChatGPTAccountClient(http: http, storage: MemoryCredentialStore(), now: { clock })
    }

    private func claims(client: String, nonce: String) -> [String: Any] {
        [
            "iss": "https://auth.openai.com", "aud": client, "sub": subject, "nonce": nonce,
            "exp": clock.timeIntervalSince1970 + 3600, "iat": clock.timeIntervalSince1970,
            "email": "fixture@example.test",
        ]
    }

    private func values(_ url: URL) throws -> [String: String] {
        let params = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        return Dictionary(uniqueKeysWithValues: params.compactMap { item in item.value.map { (item.name, $0) } })
    }

    private func callback(_ challenge: ChatGPTAuthorization) throws -> URL {
        let state = try #require(try values(challenge.authorizationURL)["state"])
        return try #require(URL(string: "\(challenge.redirectURI)?code=fixture-code&client_id=\(clientID)&state=\(state)"))
    }

    private func formValues(_ request: URLRequest) throws -> [String: String] {
        let body = try #require(request.httpBody)
        let url = try #require(URL(string: "https://form-fixture.example.test?\(String(decoding: body, as: UTF8.self))"))
        return try values(url)
    }
}

private final class MemoryCredentialStore: ChatGPTCredentialStorage {
    private let bytes = Mutex<Data?>(nil)
    func load() -> Data? { bytes.withLock { $0 } }
    func save(_ data: Data) { bytes.withLock { $0 = data } }
}

private actor FixtureHTTP: ChatGPTHTTP {
    private var steps: [(String, ChatGPTHTTPResponse)] = []
    private(set) var requests: [URLRequest] = []

    func enqueue(path: String, json: [String: Any]) throws {
        steps.append((path, ChatGPTHTTPResponse(status: 200, contentType: "application/json",
                                                body: try JSONSerialization.data(withJSONObject: json))))
    }

    func enqueue(path: String, body: Data, contentType: String?) {
        steps.append((path, ChatGPTHTTPResponse(status: 200, contentType: contentType, body: body)))
    }

    func request(_ request: URLRequest, bodyLimit: Int) throws -> ChatGPTHTTPResponse {
        requests.append(request)
        let step = try #require(steps.first)
        steps.removeFirst()
        #expect(request.url?.path == step.0)
        #expect(step.1.body.count <= bodyLimit)
        return step.1
    }
}

private struct FixtureRSA {
    private let key: SecKey
    private let publicDER: Data

    init() throws {
        let attributes = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits: 2048] as CFDictionary
        let privateKey = try #require(SecKeyCreateRandomKey(attributes, nil))
        key = privateKey
        let publicKey = try #require(SecKeyCopyPublicKey(privateKey))
        publicDER = try #require(SecKeyCopyExternalRepresentation(publicKey, nil)) as Data
    }

    func jwks() throws -> [String: Any] {
        var index = 0
        func read(_ tag: UInt8) throws -> Data {
            #expect(publicDER[index] == tag)
            index += 1
            var size = Int(publicDER[index])
            index += 1
            if size > 127 {
                let length = size & 127
                size = 0
                for _ in 0..<length {
                    size = (size << 8) + Int(publicDER[index])
                    index += 1
                }
            }
            let start = index
            index += size
            return publicDER.subdata(in: start..<index)
        }
        _ = try read(0x30)
        // The generated PKCS#1 sequence starts with a 0x30 and a long-form length.
        index = 2 + Int(publicDER[1] & 127)
        let modulus = Data(try read(0x02).drop(while: { $0 == 0 }))
        let exponent = Data(try read(0x02).drop(while: { $0 == 0 }))
        return ["keys": [[
            "kty": "RSA", "kid": "fixture-rsa", "alg": "RS256", "use": "sig",
            "n": ChatGPTIdentity.base64URL(modulus), "e": ChatGPTIdentity.base64URL(exponent),
        ]]]
    }

    func token(_ claims: [String: Any]) throws -> String {
        let header = try JSONSerialization.data(withJSONObject: ["alg": "RS256", "kid": "fixture-rsa"])
        let body = try JSONSerialization.data(withJSONObject: claims)
        let signed = "\(ChatGPTIdentity.base64URL(header)).\(ChatGPTIdentity.base64URL(body))"
        let signature = try #require(SecKeyCreateSignature(
            key, .rsaSignatureMessagePKCS1v15SHA256, Data(signed.utf8) as CFData, nil
        )) as Data
        return "\(signed).\(ChatGPTIdentity.base64URL(signature))"
    }
}
