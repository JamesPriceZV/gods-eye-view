import Foundation

public enum FlightFeedError: LocalizedError, Equatable, Sendable {
    case invalidOrigin
    case invalidCenter
    case invalidLANPassword
    case responseTooLarge
    case malformedResponse
    case httpStatus(Int)
    case networkUnavailable

    public var errorDescription: String? {
        switch self {
        case .invalidOrigin:
            "Enter the Mini’s HTTPS address, with its port if needed."
        case .invalidCenter:
            "The selected map center is outside the supported coordinate range."
        case .invalidLANPassword:
            "Enter the LAN owner password issued by the Mini."
        case .responseTooLarge:
            "The Mini’s flight response exceeded the size limit."
        case .malformedResponse:
            "The Mini returned an invalid flight response."
        case .httpStatus(let status):
            "The Mini returned HTTP \(status)."
        case .networkUnavailable:
            "Couldn’t connect to the Mini. Check its address, network access, and certificate trust."
        }
    }
}

public struct MiniFlightFeed: Sendable {
    static let maximumResponseBytes = 8 * 1024 * 1024
    private let session: URLSession

    public init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 30
        session = URLSession(configuration: configuration, delegate: RejectRedirects(), delegateQueue: nil)
    }

    public func fetch(
        origin: URL,
        center: FlightCoordinate,
        lanPassword: String? = nil
    ) async throws -> FlightSnapshot {
        let request = try Self.request(origin: origin, center: center, lanPassword: lanPassword)
        do {
            try Task.checkCancellation()
            let (bytes, response) = try await session.bytes(for: request)
            var didReadBody = false
            defer {
                if !didReadBody { bytes.task.cancel() }
            }

            guard let http = response as? HTTPURLResponse else {
                throw FlightFeedError.malformedResponse
            }
            guard http.statusCode == 200 else { throw FlightFeedError.httpStatus(http.statusCode) }

            let length = response.expectedContentLength
            guard length <= Int64(Self.maximumResponseBytes) else {
                throw FlightFeedError.responseTooLarge
            }
            var body = Data()
            if length > 0 { body.reserveCapacity(Int(length)) }
            for try await byte in bytes {
                guard body.count < Self.maximumResponseBytes else { throw FlightFeedError.responseTooLarge }
                body.append(byte)
            }
            didReadBody = true
            try Task.checkCancellation()
            let snapshot = try Self.decode(body, response: http, now: Date())
            try Task.checkCancellation()
            return snapshot
        } catch let error as FlightFeedError {
            try Task.checkCancellation()
            throw error
        } catch {
            try Task.checkCancellation()
            throw FlightFeedError.networkUnavailable
        }
    }

    static func request(
        origin: URL,
        center: FlightCoordinate,
        lanPassword: String?
    ) throws -> URLRequest {
        guard
            var components = URLComponents(url: origin, resolvingAgainstBaseURL: false),
            components.scheme?.lowercased() == "https",
            let host = components.host, !host.isEmpty,
            components.user == nil, components.password == nil,
            components.query == nil, components.fragment == nil,
            components.percentEncodedPath.isEmpty || components.percentEncodedPath == "/",
            components.port.map({ (1...65_535).contains($0) }) ?? true
        else { throw FlightFeedError.invalidOrigin }
        guard center.isValid else { throw FlightFeedError.invalidCenter }

        let locale = Locale(identifier: "en_US_POSIX")
        components.path = "/api/flights"
        components.queryItems = [
            URLQueryItem(name: "lat", value: String(format: "%.4f", locale: locale, center.latitude)),
            URLQueryItem(name: "lon", value: String(format: "%.4f", locale: locale, center.longitude)),
        ]
        guard let url = components.url else { throw FlightFeedError.invalidOrigin }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        if let lanPassword {
            let characters = lanPassword.utf8
            guard characters.count == 43, characters.allSatisfy(Self.isBase64URLByte) else {
                throw FlightFeedError.invalidLANPassword
            }
            let credential = Data("owner:\(lanPassword)".utf8).base64EncodedString()
            request.setValue("Basic \(credential)", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    private static func isBase64URLByte(_ byte: UInt8) -> Bool {
        (65...90).contains(byte) || (97...122).contains(byte) || (48...57).contains(byte) || byte == 45 || byte == 95
    }

    static func decode(_ body: Data, response: HTTPURLResponse?, now: Date) throws -> FlightSnapshot {
        guard body.count <= maximumResponseBytes else { throw FlightFeedError.responseTooLarge }
        guard let payload = try? JSONDecoder().decode(FlightPayload.self, from: body) else {
            throw FlightFeedError.malformedResponse
        }

        func header(_ field: String) -> String? {
            guard let text = response?.value(forHTTPHeaderField: field)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty else { return nil }
            return String(text.prefix(120))
        }

        let freshness: FlightFreshness = if let observedAt = payload.observedAt {
            now.timeIntervalSince(observedAt) > 120 ? .stale : .current
        } else {
            .unknown
        }
        return FlightSnapshot(
            contacts: payload.contacts,
            source: header("X-Flight-Source") ?? header("X-Feed-Source") ?? "Flights",
            coverage: header("X-Flight-Coverage") ?? "Worldwide upstream snapshot",
            observedAt: payload.observedAt,
            freshness: freshness
        )
    }
}

private final class RejectRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        // Never forward a LAN authorization header to a redirected destination.
        completionHandler(nil)
    }
}

/// The Mini returns OpenSky state arrays even for its adsb.lol regional fallback.
private struct FlightPayload: Decodable {
    private static let maximumRows = 50_000

    let observedAt: Date?
    let contacts: [FlightContact]

    private enum CodingKeys: String, CodingKey {
        case time, states
    }

    init(from decoder: any Decoder) throws {
        let payload = try decoder.container(keyedBy: CodingKeys.self)
        if let time = try? payload.decode(Double.self, forKey: .time),
           time.isFinite, time > 0, time <= 8_640_000_000_000 {
            observedAt = Date(timeIntervalSince1970: time)
        } else {
            observedAt = nil
        }

        var rows = try payload.nestedUnkeyedContainer(forKey: .states)
        guard let count = rows.count, count <= Self.maximumRows else {
            throw FlightFeedError.malformedResponse
        }
        var decoded: [FlightContact] = []
        var identifiers: Set<String> = []
        while !rows.isAtEnd {
            let row = try rows.superDecoder()
            if let flight = try? Self.contact(from: row), identifiers.insert(flight.id).inserted {
                decoded.append(flight)
            }
        }
        guard count == 0 || !decoded.isEmpty else { throw FlightFeedError.malformedResponse }
        contacts = decoded
    }

    private static func contact(from decoder: any Decoder) throws -> FlightContact {
        var row = try decoder.unkeyedContainer()
        let id = try row.decode(String.self).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !id.isEmpty, id.utf8.count <= 64 else { throw FlightFeedError.malformedResponse }
        let callsignValue = try row.superDecoder().singleValueContainer()
        let callsign = (try? callsignValue.decode(String.self))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        // Origin country, last position time and last contact time.
        for _ in 2...4 { _ = try row.superDecoder() }
        let longitude = try row.decode(Double.self)
        let latitude = try row.decode(Double.self)
        let coordinate = FlightCoordinate(latitude: latitude, longitude: longitude)
        guard coordinate.isValid else { throw FlightFeedError.malformedResponse }

        let altitude = try? row.decode(Double.self)
        return FlightContact(
            id: id,
            callsign: String(callsign.prefix(32)),
            coordinate: coordinate,
            altitudeMeters: altitude.flatMap { $0.isFinite ? $0 : nil }
        )
    }
}
