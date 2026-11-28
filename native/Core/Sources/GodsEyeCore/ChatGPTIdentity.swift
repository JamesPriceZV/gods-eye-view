import CryptoKit
import Foundation
import Security

enum ChatGPTIdentity {
    static let issuer = "https://auth.openai.com"
    static let resource = "https://api.openai.com/v1"
    static let discovery = URL(string: "\(issuer)/.well-known/openid-configuration")!
    static let keys = URL(string: "\(issuer)/.well-known/jwks.json")!
    static let authorization = URL(string: "\(issuer)/api/accounts/authorize")!
    static let token = URL(string: "\(issuer)/api/accounts/oauth/token")!
    static let registrationClient = "dynamic_agent_client"
    static let planScopes: Set<String> = ["resource.invoke", "chatgpt.tokens.use.direct"]

    struct Claims: Decodable {
        let iss: String
        let aud: Audience
        let azp: String?
        let sub: String
        let exp: Double
        let iat: Double
        let nonce: String?
        let email: String?
    }

    struct Audience: Decodable {
        let values: [String]

        init(from decoder: any Decoder) throws {
            let value = try decoder.singleValueContainer()
            if let one = try? value.decode(String.self) {
                values = [one]
            } else {
                values = try value.decode([String].self)
            }
        }
    }

    private struct Header: Decodable {
        let alg: String
        let kid: String
        let crit: [String]?
    }

    private struct JWKS: Decodable {
        let keys: [JWK]
    }

    private struct JWK: Decodable {
        let kid: String?
        let kty: String
        let use: String?
        let alg: String?
        let n: String?
        let e: String?
    }

    static func verify(
        _ jwt: String, jwks: Data, clientID: String, nonce: String?, subject: String?, now: Date
    ) throws -> Claims {
        let segments = jwt.split(separator: ".", omittingEmptySubsequences: false)
        guard jwt.utf8.count <= 32_768, segments.count == 3,
              let headerBytes = decodeBase64URL(String(segments[0])),
              let claimsBytes = decodeBase64URL(String(segments[1])),
              let signature = decodeBase64URL(String(segments[2])),
              let header = try? JSONDecoder().decode(Header.self, from: headerBytes),
              header.alg == "RS256", header.crit == nil,
              !header.kid.isEmpty, header.kid.utf8.count <= 256,
              let document = try? JSONDecoder().decode(JWKS.self, from: jwks)
        else { throw ChatGPTAccountError.invalidIdentity }
        let matching = document.keys.filter { $0.kid == header.kid }
        guard matching.count == 1, let selected = matching.first,
              selected.kty == "RSA", selected.use == nil || selected.use == "sig",
              selected.alg == nil || selected.alg == "RS256",
              let modulus = selected.n.flatMap(decodeBase64URL), (256...1024).contains(modulus.count),
              let exponent = selected.e.flatMap(decodeBase64URL), (1...4).contains(exponent.count)
        else { throw ChatGPTAccountError.invalidIdentity }
        let publicKeyDER = der(0x30, integer(modulus) + integer(exponent))
        let attributes = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic] as CFDictionary
        guard let key = SecKeyCreateWithData(publicKeyDER as CFData, attributes, nil),
              SecKeyGetBlockSize(key) == modulus.count,
              SecKeyVerifySignature(
                  key, .rsaSignatureMessagePKCS1v15SHA256,
                  Data("\(segments[0]).\(segments[1])".utf8) as CFData, signature as CFData, nil
              ),
              let claims = try? JSONDecoder().decode(Claims.self, from: claimsBytes)
        else { throw ChatGPTAccountError.invalidIdentity }

        let time = now.timeIntervalSince1970
        guard claims.iss == issuer, claims.aud.values.contains(clientID),
              claims.aud.values.count == 1 || claims.azp == clientID,
              claims.azp == nil || claims.azp == clientID,
              claims.exp.isFinite, claims.exp > time, claims.iat.isFinite,
              claims.iat > 0, claims.iat <= time + 60, claims.iat < claims.exp,
              !claims.sub.isEmpty, claims.sub.utf8.count <= 256,
              subject.map({ $0 == claims.sub }) ?? true,
              nonce.map({ constantTimeEqual($0, claims.nonce ?? "") }) ?? true
        else { throw ChatGPTAccountError.invalidIdentity }
        return claims
    }

    static func random(_ byteCount: Int) throws -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess
        else { throw ChatGPTAccountError.authorizationUnavailable }
        return base64URL(Data(bytes))
    }

    static func challenge(for verifier: String) -> String {
        base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
    }

    static func constantTimeEqual(_ first: String, _ second: String) -> Bool {
        let left = Array(first.utf8)
        let right = Array(second.utf8)
        guard left.count == right.count else { return false }
        return zip(left, right).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    private static func decodeBase64URL(_ value: String) -> Data? {
        guard !value.isEmpty, value.utf8.allSatisfy({
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
        }) else { return nil }
        let base = value.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        guard let decoded = Data(base64Encoded: base + String(repeating: "=", count: (4 - base.utf8.count % 4) % 4)),
              base64URL(decoded) == value
        else { return nil }
        return decoded
    }

    private static func integer(_ bytes: Data) -> Data {
        let stripped = Data(bytes.drop(while: { $0 == 0 }))
        if stripped.isEmpty { return der(0x02, Data([0])) }
        return der(0x02, stripped.first! >= 128 ? Data([0]) + stripped : stripped)
    }

    private static func der(_ tag: UInt8, _ value: Data) -> Data {
        if value.count < 128 { return Data([tag, UInt8(value.count)]) + value }
        let length = withUnsafeBytes(of: UInt64(value.count).bigEndian) { Data($0.drop(while: { $0 == 0 })) }
        return Data([tag, 0x80 | UInt8(length.count)]) + length + value
    }
}
