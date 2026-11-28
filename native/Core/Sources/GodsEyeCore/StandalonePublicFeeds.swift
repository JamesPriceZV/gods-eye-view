import Foundation

public struct StandaloneFeedResponse: Equatable, Sendable {
    public let statusCode: Int
    public let contentType: String
    public let body: Data
    public let headers: [String: String]

    public init(statusCode: Int, contentType: String, body: Data, headers: [String: String] = [:]) {
        self.statusCode = statusCode
        self.contentType = contentType
        self.body = body
        self.headers = headers
    }
}

/// Fixed, anonymous HTTPS feeds for the app's own API bridge. Never accepts an upstream URL.
public actor StandalonePublicFeeds {
    struct Upstream: Sendable {
        let statusCode: Int
        let body: Data
        var retryAfter: String? = nil
    }

    private enum Kind: Sendable {
        case earthquakes, tle, satcat, gp, flights

        var isCelesTrak: Bool { self == .tle || self == .satcat || self == .gp }
        var contentType: String {
            switch self {
            case .earthquakes: "application/geo+json"
            case .flights: "application/json"
            case .tle, .satcat: "text/plain; charset=utf-8"
            case .gp: "text/csv; charset=utf-8"
            }
        }
        var ttl: TimeInterval {
            switch self {
            case .earthquakes: 60
            case .tle, .gp: 6 * 3_600
            case .satcat: 24 * 3_600
            case .flights: 15
            }
        }
        var maximumBytes: Int { isCelesTrak ? 16 * 1_024 * 1_024 : 8 * 1_024 * 1_024 }
        var cacheHeader: String {
            switch self {
            case .earthquakes: "X-USGS-Cache"
            case .tle: "X-TLE-Cache"
            case .satcat: "X-SATCAT-Cache"
            case .gp: "X-GP-Cache"
            case .flights: "X-Flight-Cache"
            }
        }
    }

    private struct Endpoint: Sendable {
        let key: String
        let kind: Kind
        let url: URL
    }

    private struct Entry: Sendable {
        let body: Data
        let at: Date
    }

    private struct Pending {
        let endpoint: Endpoint
        let generation: UUID
        var task: Task<Void, Never>?
        var waiters: [UUID: CheckedContinuation<StandaloneFeedResponse, any Error>]
    }

    private enum Outcome: Sendable {
        case response(Upstream)
        case unavailable
        case cancelled
    }

    private let fetch: @Sendable (URLRequest, Int) async throws -> Upstream
    private let now: @Sendable () -> Date
    private let session: URLSession?
    private var cache: [String: Entry] = [:]
    private var pending: [String: Pending] = [:]
    private var celesTrakHeld = false
    private var celesTrakNextFetch: [String: Date] = [:]
    private var flightRetryAfter: Date?
    private var closed = false
    private static let maximumCacheBytes = 64 * 1_024 * 1_024
    private static let coreGroups: Set<String> = [
        "stations", "visual", "gps-ops", "glo-ops", "galileo", "geo", "resource",
        "weather", "planet", "sar", "science",
    ]

    public init() {
        let session = Self.makeSession()
        self.session = session
        fetch = { request, limit in try await Self.fetchNetwork(request, limit: limit, session: session) }
        now = { Date() }
    }

    init(
        fetch: @escaping @Sendable (URLRequest, Int) async throws -> Upstream,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.fetch = fetch
        self.now = now
        session = nil
    }

    deinit { session?.invalidateAndCancel() }

    /// Nil means another app-local route owns this path. Cancellation never becomes a feed success.
    public func response(for path: String) async throws -> StandaloneFeedResponse? {
        try Task.checkCancellation()
        let parsed = Self.parse(path)
        guard parsed.recognized else { return nil }
        guard let endpoint = parsed.endpoint else { return Self.error(400, "Invalid public feed request") }
        guard !closed else { return Self.error(503, "Public feeds are closed") }
        if let entry = cache[endpoint.key], now().timeIntervalSince(entry.at) < endpoint.kind.ttl {
            return response(entry, endpoint: endpoint, cacheStatus: "HIT")
        }
        if endpoint.kind.isCelesTrak, celesTrakHeld {
            return cachedOrError(endpoint, message: "CelesTrak requests paused after an upstream failure")
        }
        if endpoint.kind.isCelesTrak, let until = celesTrakNextFetch[endpoint.key], until > now(),
           cache[endpoint.key] == nil {
            return Self.error(503, "CelesTrak cache unavailable until the next refresh", headers: ["Retry-After": Self.seconds(until, now: now())])
        }
        if endpoint.kind == .flights, let until = flightRetryAfter, until > now() {
            return Self.error(429, "Public flights rate limited", headers: ["Retry-After": Self.seconds(until, now: now())])
        }
        let waiter = UUID()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            let result: StandaloneFeedResponse = try await withCheckedThrowingContinuation { continuation in
                if var existing = pending[endpoint.key] {
                    existing.waiters[waiter] = continuation
                    pending[endpoint.key] = existing
                } else if pending.count >= 32 {
                    continuation.resume(returning: Self.error(503, "Public feeds are busy"))
                } else {
                    let generation = UUID()
                    let fetch = self.fetch
                    let request = Self.request(endpoint)
                    let task = Task { [weak self] in
                        let outcome: Outcome
                        do {
                            let upstream = try await fetch(request, endpoint.kind.maximumBytes)
                            try Task.checkCancellation()
                            outcome = .response(upstream)
                        } catch is CancellationError {
                            outcome = .cancelled
                        } catch {
                            outcome = Task.isCancelled ? .cancelled : .unavailable
                        }
                        await self?.complete(endpoint.key, generation: generation, outcome: outcome)
                    }
                    pending[endpoint.key] = Pending(
                        endpoint: endpoint, generation: generation, task: task, waiters: [waiter: continuation]
                    )
                }
            }
            try Task.checkCancellation()
            return result
        } onCancel: {
            Task { await self.cancel(endpoint.key, waiter: waiter) }
        }
    }

    /// The bridge calls this when its owning scene/server is disposed.
    public func close() {
        closed = true
        let outstanding = pending.values
        pending.removeAll()
        for item in outstanding {
            item.task?.cancel()
            for waiter in item.waiters.values { waiter.resume(throwing: CancellationError()) }
        }
        session?.invalidateAndCancel()
    }

    private func cancel(_ key: String, waiter: UUID) {
        guard var item = pending[key], let continuation = item.waiters.removeValue(forKey: waiter) else { return }
        continuation.resume(throwing: CancellationError())
        if item.waiters.isEmpty {
            pending.removeValue(forKey: key)
            item.task?.cancel()
        } else {
            pending[key] = item
        }
    }

    private func complete(_ key: String, generation: UUID, outcome: Outcome) {
        guard let item = pending[key], item.generation == generation else { return }
        pending.removeValue(forKey: key)
        let endpoint = item.endpoint
        let result: StandaloneFeedResponse
        switch outcome {
        case .cancelled:
            for waiter in item.waiters.values { waiter.resume(throwing: CancellationError()) }
            return
        case .unavailable:
            if endpoint.kind.isCelesTrak { holdCelesTrak() }
            result = cachedOrError(endpoint, message: "Public feed unavailable")
        case .response(let upstream):
            if upstream.statusCode == 200,
               upstream.body.count <= endpoint.kind.maximumBytes,
               let body = Self.validatedBody(upstream.body, kind: endpoint.kind, now: now()) {
                let entry = Entry(body: body, at: now())
                cache[key] = entry
                if endpoint.kind.isCelesTrak { celesTrakNextFetch[key] = entry.at.addingTimeInterval(endpoint.kind.ttl) }
                trimCache()
                result = response(entry, endpoint: endpoint, cacheStatus: "MISS")
            } else {
                if endpoint.kind.isCelesTrak { holdCelesTrak() }
                if endpoint.kind == .flights, upstream.statusCode == 429 {
                    let until = Self.retryDate(upstream.retryAfter, now: now())
                    flightRetryAfter = max(flightRetryAfter ?? until, until)
                    result = Self.error(429, "Public flights rate limited", headers: ["Retry-After": Self.seconds(until, now: now())])
                } else {
                    result = cachedOrError(endpoint, message: "Public feed unavailable")
                }
            }
        }
        for waiter in item.waiters.values { waiter.resume(returning: result) }
    }

    private func holdCelesTrak() {
        // Current CelesTrak policy requires automated requests to stop on non-200 responses.
        celesTrakHeld = true
        for (key, item) in pending where item.endpoint.kind.isCelesTrak {
            pending.removeValue(forKey: key)
            item.task?.cancel()
            let result = cachedOrError(item.endpoint, message: "CelesTrak requests paused after an upstream failure")
            for waiter in item.waiters.values { waiter.resume(returning: result) }
        }
    }

    private func trimCache() {
        while cache.count > 32 || cache.values.reduce(0, { $0 + $1.body.count }) > Self.maximumCacheBytes {
            guard let oldest = cache.min(by: { $0.value.at < $1.value.at })?.key else { break }
            cache.removeValue(forKey: oldest)
        }
    }

    private func cachedOrError(_ endpoint: Endpoint, message: String) -> StandaloneFeedResponse {
        if endpoint.kind.isCelesTrak, let entry = cache[endpoint.key] {
            return response(entry, endpoint: endpoint, cacheStatus: "STALE-ERROR")
        }
        return Self.error(502, message, headers: [endpoint.kind.cacheHeader: "NONE"])
    }

    private func response(_ entry: Entry, endpoint: Endpoint, cacheStatus: String) -> StandaloneFeedResponse {
        var headers = ["Cache-Control": "no-store", endpoint.kind.cacheHeader: cacheStatus]
        let stamp = ISO8601DateFormatter().string(from: entry.at)
        switch endpoint.kind {
        case .tle: headers["X-TLE-Cached-At"] = stamp
        case .satcat: headers["X-SATCAT-Cached-At"] = stamp
        case .gp: headers["X-GP-Cached-At"] = stamp
        case .earthquakes: headers["X-USGS-Cached-At"] = stamp
        case .flights:
            headers["X-Feed-Source"] = "adsb.lol"
            headers["X-Flight-Source"] = "adsb.lol"
            headers["X-Flight-Coverage"] = "regional ADS-B (100 nm)"
        }
        return StandaloneFeedResponse(statusCode: 200, contentType: endpoint.kind.contentType, body: entry.body, headers: headers)
    }

    private nonisolated static func parse(_ path: String) -> (recognized: Bool, endpoint: Endpoint?) {
        guard path.utf8.count <= 2_048, path.hasPrefix("/"), !path.hasPrefix("//"),
              !path.contains("#"), !path.contains("\\"),
              let components = URLComponents(string: path), components.scheme == nil, components.host == nil else { return (true, nil) }
        let route = components.path
        let namespaces = ["/api/earthquakes", "/api/flights", "/api/celestrak", "/api/celestrak-satcat", "/api/celestrak-gp"]
        guard namespaces.contains(where: { route == $0 || route.hasPrefix($0 + "/") }) else { return (false, nil) }
        guard components.percentEncodedPath == route else { return (true, nil) }
        if route == "/api/flights" {
            guard let items = components.queryItems, items.count == 2,
                  Set(items.map(\.name)) == ["lat", "lon"],
                  let latitude = items.first(where: { $0.name == "lat" })?.value.flatMap(Double.init),
                  let longitude = items.first(where: { $0.name == "lon" })?.value.flatMap(Double.init),
                  FlightCoordinate(latitude: latitude, longitude: longitude).isValid else { return (true, nil) }
            let center = FlightCoordinate(latitude: floor(latitude * 4 + 0.5) / 4, longitude: floor(longitude * 4 + 0.5) / 4)
            guard let url = try? ADSBFlightFeed.request(center: center).url else { return (true, nil) }
            return (true, Endpoint(key: "flights:\(center.latitude),\(center.longitude)", kind: .flights, url: url))
        }
        if route == "/api/earthquakes" {
            guard components.query == nil else { return (true, nil) }
            return (true, Endpoint(key: route, kind: .earthquakes,
                url: URL(string: "https://earthquake.usgs.gov/earthquakes/feed/v1.0/summary/all_day.geojson")!))
        }
        for (prefix, kind) in [("/api/celestrak/", Kind.tle), ("/api/celestrak-satcat/", .satcat), ("/api/celestrak-gp/", .gp)] {
            if route == String(prefix.dropLast()) { return (true, nil) }
            guard route.hasPrefix(prefix) else { continue }
            let group = String(route.dropFirst(prefix.count))
            let groups = kind == .satcat ? coreGroups : coreGroups.union(["starlink", "active"])
            guard components.query == nil, groups.contains(group) else { return (true, nil) }
            var url = URLComponents(string: kind == .satcat
                ? "https://celestrak.org/satcat/records.php" : "https://celestrak.org/NORAD/elements/gp.php")!
            url.queryItems = [URLQueryItem(name: "GROUP", value: group), URLQueryItem(name: "FORMAT", value: kind == .tle ? "tle" : "CSV")]
            return (true, Endpoint(key: route, kind: kind, url: url.url!))
        }
        return (false, nil)
    }

    private nonisolated static func request(_ endpoint: Endpoint) -> URLRequest {
        var request = URLRequest(url: endpoint.url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.setValue(endpoint.kind == .earthquakes || endpoint.kind == .flights ? "application/json" : "text/plain, text/csv", forHTTPHeaderField: "Accept")
        request.setValue("gzip, deflate", forHTTPHeaderField: "Accept-Encoding")
        request.setValue("GodsEyeNative/0.1 (+https://github.com/bilawalsidhu/gods-eye-view)", forHTTPHeaderField: "User-Agent")
        request.httpShouldHandleCookies = false
        return request
    }

    private nonisolated static func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.httpMaximumConnectionsPerHost = 2
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 30
        return URLSession(configuration: configuration, delegate: PublicFeedRedirectPolicy(), delegateQueue: nil)
    }

    private nonisolated static func fetchNetwork(_ request: URLRequest, limit: Int, session: URLSession) async throws -> Upstream {
        let (bytes, response) = try await session.bytes(for: request)
        defer { bytes.task.cancel() }
        guard let response = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard response.statusCode == 200 else {
            return Upstream(statusCode: response.statusCode, body: Data(), retryAfter: response.value(forHTTPHeaderField: "Retry-After"))
        }
        guard response.expectedContentLength <= limit else { throw URLError(.dataLengthExceedsMaximum) }
        var body = Data()
        for try await byte in bytes {
            guard body.count < limit else { throw URLError(.dataLengthExceedsMaximum) }
            body.append(byte)
        }
        try Task.checkCancellation()
        return Upstream(statusCode: 200, body: body)
    }

    private nonisolated static func validatedBody(_ body: Data, kind: Kind, now: Date) -> Data? {
        if kind == .flights { return flightBody(body, now: now) }
        if kind == .earthquakes {
            guard let payload = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                  payload["type"] as? String == "FeatureCollection", payload["features"] is [Any] else { return nil }
            return body
        }
        guard let text = String(data: body, encoding: .utf8) else { return nil }
        switch kind {
        case .tle: return text.components(separatedBy: .newlines).contains(where: { $0.hasPrefix("1 ") }) ? body : nil
        case .satcat: return text.hasPrefix("OBJECT_NAME,") ? body : nil
        case .gp:
            let fields = Set((text.components(separatedBy: .newlines).first ?? "").split(separator: ",").map(String.init))
            return Set(["OBJECT_NAME", "NORAD_CAT_ID", "EPOCH", "MEAN_MOTION", "ECCENTRICITY", "INCLINATION"]).isSubset(of: fields) ? body : nil
        default: return nil
        }
    }

    private nonisolated static func flightBody(_ body: Data, now: Date) -> Data? {
        guard let snapshot = try? ADSBFlightFeed.decode(body, now: now), snapshot.freshness != .unknown,
              let date = snapshot.observedAt,
              let payload = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let rows = payload["ac"] as? [Any] else { return nil }
        let contacts = Dictionary(uniqueKeysWithValues: snapshot.contacts.map { ($0.id, $0) })
        let seconds = floor(date.timeIntervalSince1970)
        let sourceAge = max(0, now.timeIntervalSince(date))
        let null = NSNull()
        var admitted: Set<String> = []
        var states: [[Any]] = []
        var emergencies: [String: String] = [:]
        var types: [String: String] = [:]
        func number(_ value: Any?) -> Double? {
            guard let value, !(value is NSNull), !(value is String) else { return nil }
            guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue.isFinite else { return nil }
            return n.doubleValue
        }
        let categories = ["A1": 2, "A2": 3, "A3": 4, "A4": 5, "A5": 6, "A6": 7, "A7": 8, "B1": 9, "B2": 10, "B3": 11, "B4": 12, "B6": 14, "B7": 15]
        for case let row as [String: Any] in rows {
            guard let rawID = row["hex"] as? String else { continue }
            let id = rawID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard let contact = contacts[id], let age = number(row["seen_pos"]), age >= 0, age + sourceAge <= 120,
                  number(row["lat"]) == contact.coordinate.latitude, number(row["lon"]) == contact.coordinate.longitude,
                  admitted.insert(id).inserted else { continue }
            let seen = max(0, number(row["seen"]) ?? age)
            let grounded = row["alt_baro"] as? String == "ground"
            let velocity = number(row["gs"]).map { $0 * 0.514444 }
            let vertical = (number(row["baro_rate"]) ?? number(row["geom_rate"])).map { $0 * 0.00508 }
            let track = number(row["track"]) ?? number(row["true_heading"])
            let geometric = number(row["alt_geom"]).map { $0 * 0.3048 }
            let category = (row["category"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            let callsign = [row["flight"], row["r"]].compactMap { $0 as? String }
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty }
            states.append([id, callsign as Any? ?? null, null, max(0, seconds - age), max(0, seconds - seen),
                contact.coordinate.longitude, contact.coordinate.latitude, contact.altitudeMeters as Any? ?? null,
                grounded, velocity as Any? ?? null, track as Any? ?? null, vertical as Any? ?? null, null,
                geometric as Any? ?? null, row["squawk"] as? String as Any? ?? null,
                number(row["spi"]) == 1, 0, categories[category] ?? 0])
            if let emergency = row["emergency"] as? String { emergencies[id] = emergency.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            if let type = row["t"] as? String, !type.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { types[id] = type.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() }
        }
        var result: [String: Any] = ["time": seconds, "states": states]
        if !emergencies.isEmpty { result["emergencyByIcao"] = emergencies }
        if !types.isEmpty { result["typeByIcao"] = types }
        return try? JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])
    }

    private nonisolated static func retryDate(_ value: String?, now: Date) -> Date {
        let date = ADSBFlightFeed.retryDate(from: value, now: now)
        return min(date, now.addingTimeInterval(86_400))
    }

    private nonisolated static func seconds(_ until: Date, now: Date) -> String {
        String(max(1, Int(ceil(until.timeIntervalSince(now)))))
    }

    private nonisolated static func error(_ status: Int, _ message: String, headers: [String: String] = [:]) -> StandaloneFeedResponse {
        StandaloneFeedResponse(statusCode: status, contentType: "text/plain; charset=utf-8", body: Data(message.utf8), headers: headers.merging(["Cache-Control": "no-store"], uniquingKeysWith: { a, _ in a }))
    }
}

private final class PublicFeedRedirectPolicy: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) { completionHandler(nil) }
}
