import Foundation

public enum FlightFeedError: Error, Equatable, Sendable {
    case invalidCenter
    case responseTooLarge
    case malformedResponse
    case httpStatus(Int)
    case networkUnavailable
    case rateLimited(until: Date)
}

public actor ADSBFlightFeed {
    static let maximumResponseBytes = 8 * 1024 * 1024
    private static let radiusNauticalMiles = 100
    private static let freshnessLimit: TimeInterval = 120

    private let session: URLSession
    private var retryAfter: Date?

    public init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 30
        session = URLSession(configuration: configuration, delegate: RejectRedirects(), delegateQueue: nil)
    }

    public func fetch(near center: FlightCoordinate) async throws -> FlightSnapshot {
        try Task.checkCancellation()
        if let retryAfter, retryAfter > Date() {
            throw FlightFeedError.rateLimited(until: retryAfter)
        }

        let request = try Self.request(center: center)
        do {
            let (bytes, response) = try await session.bytes(for: request)
            var didReadBody = false
            defer {
                if !didReadBody { bytes.task.cancel() }
            }

            guard let http = response as? HTTPURLResponse else {
                throw FlightFeedError.malformedResponse
            }
            if http.statusCode == 429 {
                let next = Self.retryDate(from: http.value(forHTTPHeaderField: "Retry-After"), now: Date())
                retryAfter = next
                throw FlightFeedError.rateLimited(until: next)
            }
            guard http.statusCode == 200 else { throw FlightFeedError.httpStatus(http.statusCode) }

            let length = response.expectedContentLength
            guard length <= Int64(Self.maximumResponseBytes) else {
                throw FlightFeedError.responseTooLarge
            }
            var body = Data()
            if length > 0 { body.reserveCapacity(Int(length)) }
            for try await byte in bytes {
                guard body.count < Self.maximumResponseBytes else {
                    throw FlightFeedError.responseTooLarge
                }
                body.append(byte)
            }
            didReadBody = true
            try Task.checkCancellation()
            return try Self.decode(body, now: Date())
        } catch let error as FlightFeedError {
            try Task.checkCancellation()
            throw error
        } catch {
            try Task.checkCancellation()
            throw FlightFeedError.networkUnavailable
        }
    }

    static func request(center: FlightCoordinate) throws -> URLRequest {
        guard center.isValid else { throw FlightFeedError.invalidCenter }
        let locale = Locale(identifier: "en_US_POSIX")
        let latitude = String(format: "%.4f", locale: locale, center.latitude)
        let longitude = String(format: "%.4f", locale: locale, center.longitude)
        var components = URLComponents()
        components.scheme = "https"
        components.host = "api.adsb.lol"
        components.path = "/v2/point/\(latitude)/\(longitude)/\(radiusNauticalMiles)"
        guard let url = components.url else { throw FlightFeedError.invalidCenter }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }

    static func decode(_ body: Data, now: Date) throws -> FlightSnapshot {
        guard body.count <= maximumResponseBytes else { throw FlightFeedError.responseTooLarge }
        guard let payload = try? JSONDecoder().decode(ADSBSnapshot.self, from: body) else {
            throw FlightFeedError.malformedResponse
        }
        let observedAt = payload.observedAt
        let snapshotAge = observedAt.flatMap { date in
            date <= now.addingTimeInterval(30) ? max(0, now.timeIntervalSince(date)) : nil
        }
        let freshness = snapshotAge.map {
            $0 > freshnessLimit ? FlightFreshness.stale : .current
        } ?? .unknown
        var identifiers: Set<String> = []
        let contacts = payload.aircraft.compactMap { aircraft -> FlightContact? in
            guard let contact = aircraft.contact, let age = aircraft.positionAge,
                  (0...freshnessLimit).contains(age + (snapshotAge ?? 0)), age >= 0,
                  identifiers.insert(contact.id).inserted else { return nil }
            return contact
        }
        return FlightSnapshot(
            contacts: contacts,
            source: "adsb.lol",
            coverage: "Regional ADS-B",
            observedAt: observedAt,
            freshness: freshness
        )
    }

    static func retryDate(from value: String?, now: Date) -> Date {
        let fallback = now.addingTimeInterval(60)
        guard let value else { return fallback }
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if let seconds = Int(normalized), seconds >= 0 {
            return now.addingTimeInterval(TimeInterval(max(15, seconds)))
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        if let date = formatter.date(from: normalized) {
            return max(date, now.addingTimeInterval(15))
        }
        return fallback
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
        completionHandler(nil)
    }
}

private struct ADSBSnapshot: Decodable {
    private enum CodingKeys: String, CodingKey {
        case now, ac
    }

    let observedAt: Date?
    let aircraft: [Aircraft]

    init(from decoder: any Decoder) throws {
        let payload = try decoder.container(keyedBy: CodingKeys.self)
        if let milliseconds = try? payload.decode(Double.self, forKey: .now),
           milliseconds.isFinite, milliseconds > 0, milliseconds <= 8_640_000_000_000_000 {
            observedAt = Date(timeIntervalSince1970: milliseconds / 1_000)
        } else {
            observedAt = nil
        }

        var rows = try payload.nestedUnkeyedContainer(forKey: .ac)
        guard let count = rows.count, count <= 50_000 else {
            throw FlightFeedError.malformedResponse
        }
        var decoded: [Aircraft] = []
        while !rows.isAtEnd {
            let row = try rows.superDecoder()
            if let aircraft = try? Aircraft(from: row) {
                decoded.append(aircraft)
            }
        }
        guard count == 0 || !decoded.isEmpty else { throw FlightFeedError.malformedResponse }
        aircraft = decoded
    }
}

private struct Aircraft: Decodable {
    private enum CodingKeys: String, CodingKey {
        case hex, flight, lat, lon
        case altitude = "alt_baro"
        case positionAge = "seen_pos"
        case geometricAltitude = "alt_geom"
        case trueHeading = "true_heading"
        case track
        case geometricRate = "geom_rate"
        case groundSpeed = "gs"
    }

    let contact: FlightContact?
    let positionAge: TimeInterval?

    init(from decoder: any Decoder) throws {
        let row = try decoder.container(keyedBy: CodingKeys.self)
        let id = try row.decode(String.self, forKey: .hex)
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !id.isEmpty, id.utf8.count <= 64 else { throw FlightFeedError.malformedResponse }
        positionAge = try row.decodeIfPresent(Double.self, forKey: .positionAge)
        let latitude = try row.decodeIfPresent(Double.self, forKey: .lat)
        let longitude = try row.decodeIfPresent(Double.self, forKey: .lon)
        guard let latitude, let longitude else {
            contact = nil
            return
        }
        let coordinate = FlightCoordinate(latitude: latitude, longitude: longitude)
        guard coordinate.isValid else { throw FlightFeedError.malformedResponse }
        let callsign = (try? row.decode(String.self, forKey: .flight))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let feet = try? row.decode(Double.self, forKey: .altitude)
        contact = FlightContact(
            id: id,
            callsign: callsign.isEmpty ? id : String(callsign.prefix(32)),
            coordinate: coordinate,
            altitudeMeters: feet.flatMap { $0.isFinite ? $0 * 0.3048 : nil },
            cockpitPose: Self.cockpitPose(from: row)
        )
    }

    private static func cockpitPose(from row: KeyedDecodingContainer<CodingKeys>) -> FlightCockpitPose? {
        guard (try? row.decode(String.self, forKey: .altitude)) != "ground",
              let feet = try? row.decode(Double.self, forKey: .geometricAltitude),
              feet.isFinite, (-2_000...100_000).contains(feet) else { return nil }

        func heading(for key: CodingKeys) -> Double? {
            guard let degrees = try? row.decode(Double.self, forKey: key),
                  degrees.isFinite, (0...360).contains(degrees) else { return nil }
            return degrees == 360 ? 0 : degrees
        }
        guard let heading = heading(for: .trueHeading) ?? heading(for: .track) else { return nil }

        var pitch = 0.0
        if let feetPerMinute = try? row.decode(Double.self, forKey: .geometricRate),
           feetPerMinute.isFinite, (-20_000...20_000).contains(feetPerMinute),
           let knots = try? row.decode(Double.self, forKey: .groundSpeed),
           knots.isFinite, (0...2_000).contains(knots) {
            let verticalMetersPerSecond = feetPerMinute * 0.3048 / 60
            let horizontalMetersPerSecond = knots * 1_852 / 3_600
            pitch = atan2(verticalMetersPerSecond, horizontalMetersPerSecond) * 180 / .pi
        }
        return FlightCockpitPose(heightMeters: feet * 0.3048, headingDegrees: heading, pitchDegrees: pitch)
    }
}
