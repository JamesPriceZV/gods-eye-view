import Foundation
import Synchronization
import Testing
@testable import GodsEyeCore

private let feedClock = Date(timeIntervalSince1970: 1_800_000_000)
private let quakeBody = Data(#"{"type":"FeatureCollection","metadata":{"generated":1800000000000},"features":[]}"#.utf8)
private let tleBody = Data("ISS (ZARYA)\n1 25544U 98067A   26332.50000000  .00000000  00000-0  00000-0 0  9990\n2 25544  51.6400 100.0000 0001000 100.0000 260.0000 15.50000000123456\n".utf8)
private let satcatBody = Data("OBJECT_NAME,OBJECT_ID,NORAD_CAT_ID,OBJECT_TYPE,OPS_STATUS_CODE,OWNER\nISS (ZARYA),1998-067A,25544,PAY,+,ISS\n".utf8)
private let gpBody = Data("OBJECT_NAME,NORAD_CAT_ID,EPOCH,MEAN_MOTION,ECCENTRICITY,INCLINATION\nNEW OBJECT,101521,2026-11-28T12:00:00,15.5,0.0001,51.64\n".utf8)

private final class FeedTestClock: Sendable {
    private let value = Mutex(feedClock)
    func read() -> Date { value.withLock { $0 } }
    func advance(_ seconds: TimeInterval) { value.withLock { $0.addTimeInterval(seconds) } }
}

private actor FeedRecorder {
    private var replies: [StandalonePublicFeeds.Upstream]
    private(set) var requests: [URLRequest] = []
    private(set) var limits: [Int] = []
    private(set) var cancellations = 0
    private let delay: Duration

    init(_ replies: [StandalonePublicFeeds.Upstream], delay: Duration = .zero) {
        self.replies = replies
        self.delay = delay
    }

    func fetch(_ request: URLRequest, limit: Int) async throws -> StandalonePublicFeeds.Upstream {
        requests.append(request)
        limits.append(limit)
        let reply = replies.isEmpty ? StandalonePublicFeeds.Upstream(statusCode: 500, body: Data()) : replies.removeFirst()
        do {
            if delay != .zero { try await Task.sleep(for: delay) }
            return reply
        } catch {
            if Task.isCancelled { cancellations += 1 }
            throw error
        }
    }

    func waitForRequests(_ count: Int) async throws {
        for _ in 0..<100 {
            if requests.count >= count { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("Fixture request did not start")
    }
}

struct StandalonePublicFeedsTests {
    @Test(arguments: [
        ("/api/earthquakes", "https://earthquake.usgs.gov/earthquakes/feed/v1.0/summary/all_day.geojson", quakeBody, "application/geo+json"),
        ("/api/celestrak/stations", "https://celestrak.org/NORAD/elements/gp.php?GROUP=stations&FORMAT=tle", tleBody, "text/plain; charset=utf-8"),
        ("/api/celestrak-satcat/stations", "https://celestrak.org/satcat/records.php?GROUP=stations&FORMAT=CSV", satcatBody, "text/plain; charset=utf-8"),
        ("/api/celestrak-gp/active", "https://celestrak.org/NORAD/elements/gp.php?GROUP=active&FORMAT=CSV", gpBody, "text/csv; charset=utf-8"),
    ])
    func routesOnlyToFixedAnonymousHTTPSAndPreservesRawBytes(_ fixture: (String, String, Data, String)) async throws {
        let recorder = FeedRecorder([.init(statusCode: 200, body: fixture.2)])
        let feeds = StandalonePublicFeeds(fetch: { try await recorder.fetch($0, limit: $1) }, now: { feedClock })
        let response = try #require(await feeds.response(for: fixture.0))
        #expect(response.statusCode == 200)
        #expect(response.contentType == fixture.3)
        #expect(response.body == fixture.2)
        let request = try #require(await recorder.requests.first)
        #expect(request.url?.absoluteString == fixture.1)
        #expect(request.httpMethod == "GET")
        #expect(request.httpShouldHandleCookies == false)
        #expect(request.timeoutInterval == 20)
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(request.value(forHTTPHeaderField: "Cookie") == nil)
        #expect(request.value(forHTTPHeaderField: "X-API-Key") == nil)
        #expect(request.value(forHTTPHeaderField: "Accept-Encoding") == "gzip, deflate")
        #expect(request.value(forHTTPHeaderField: "User-Agent")?.contains("GodsEyeNative") == true)
        await feeds.close()
    }

    @Test(arguments: [
        "https://example.com/api/earthquakes", "//example.com/api/earthquakes",
        "/api/earthquakes?url=https://example.com", "/api/earthquakes#fragment",
        "/api/celestrak", "/api/celestrak/", "/api/celestrak/../active",
        "/api/celestrak/%61ctive", "/api/celestrak/active?GROUP=secret", "/api/celestrak/not-a-group",
        "/api/celestrak-satcat/starlink", "/api/celestrak-gp/active/extra",
        "/api/flights", "/api/flights?lat=30", "/api/flights?lat=30&lon=-97&url=https://example.com",
        "/api/flights?lat=30&lon=-97&lat=40", "/api/flights?lat=nan&lon=-97",
        "/api/flights?lat=91&lon=-97", "/api/flights?lat=30&lon=-181",
    ])
    func rejectsInvalidTargetsWithoutMakingARequest(_ path: String) async throws {
        let recorder = FeedRecorder([])
        let feeds = StandalonePublicFeeds(fetch: { try await recorder.fetch($0, limit: $1) })
        #expect(try await feeds.response(for: path)?.statusCode == 400)
        #expect(await recorder.requests.isEmpty)
    }

    @Test
    func leavesUnrelatedAppRoutesToTheirOwner() async throws {
        let feeds = StandalonePublicFeeds(fetch: { _, _ in Issue.record("Unexpected upstream"); throw URLError(.badURL) })
        for path in ["/", "/assets/some%20image.png", "/api/account/status", "/api/flights/track?icao24=abc123", "/api/celestrak-other/stations"] {
            #expect(try await feeds.response(for: path) == nil)
        }
    }

    @Test(arguments: [
        ("/api/earthquakes", quakeBody, 60.0, "X-USGS-Cache"),
        ("/api/celestrak/stations", tleBody, 21_600.0, "X-TLE-Cache"),
        ("/api/celestrak-satcat/stations", satcatBody, 86_400.0, "X-SATCAT-Cache"),
        ("/api/celestrak-gp/active", gpBody, 21_600.0, "X-GP-Cache"),
    ])
    func cachedFeedsRespectTheirRefreshIntervals(_ fixture: (String, Data, Double, String)) async throws {
        let clock = FeedTestClock()
        let recorder = FeedRecorder([.init(statusCode: 200, body: fixture.1), .init(statusCode: 200, body: fixture.1)])
        let feeds = StandalonePublicFeeds(fetch: { try await recorder.fetch($0, limit: $1) }, now: { clock.read() })
        #expect(try await feeds.response(for: fixture.0)?.headers[fixture.3] == "MISS")
        clock.advance(fixture.2 - 0.001)
        #expect(try await feeds.response(for: fixture.0)?.headers[fixture.3] == "HIT")
        #expect(await recorder.requests.count == 1)
        clock.advance(0.001)
        #expect(try await feeds.response(for: fixture.0)?.headers[fixture.3] == "MISS")
        #expect(await recorder.requests.count == 2)
    }

    @Test
    func concurrentCallersShareOneRefresh() async throws {
        let recorder = FeedRecorder([.init(statusCode: 200, body: quakeBody)], delay: .milliseconds(200))
        let feeds = StandalonePublicFeeds(fetch: { try await recorder.fetch($0, limit: $1) }, now: { feedClock })
        let first = Task { try await feeds.response(for: "/api/earthquakes") }
        try await recorder.waitForRequests(1)
        let second = Task { try await feeds.response(for: "/api/earthquakes") }
        let values = try await (first.value, second.value)
        #expect(values.0 == values.1)
        #expect(values.1?.headers["X-USGS-Cache"] == "MISS")
        #expect(await recorder.requests.count == 1)
    }

    @Test
    func cancellingOneSubscriberDoesNotCancelAnother() async throws {
        let recorder = FeedRecorder([.init(statusCode: 200, body: quakeBody)], delay: .milliseconds(200))
        let feeds = StandalonePublicFeeds(fetch: { try await recorder.fetch($0, limit: $1) }, now: { feedClock })
        let first = Task { try await feeds.response(for: "/api/earthquakes") }
        try await recorder.waitForRequests(1)
        let second = Task { try await feeds.response(for: "/api/earthquakes") }
        try await Task.sleep(for: .milliseconds(20))
        first.cancel()
        do { _ = try await first.value; Issue.record("Cancelled subscriber returned a response") }
        catch { #expect(error is CancellationError) }
        #expect(try await second.value?.body == quakeBody)
        #expect(await recorder.requests.count == 1)
        #expect(await recorder.cancellations == 0)
    }

    @Test
    func cancellingLastSubscriberCancelsItsOwnedFetchAndDoesNotFillCache() async throws {
        let recorder = FeedRecorder([.init(statusCode: 200, body: quakeBody), .init(statusCode: 200, body: quakeBody)], delay: .milliseconds(200))
        let feeds = StandalonePublicFeeds(fetch: { try await recorder.fetch($0, limit: $1) }, now: { feedClock })
        let task = Task { try await feeds.response(for: "/api/earthquakes") }
        try await recorder.waitForRequests(1)
        task.cancel()
        do { _ = try await task.value; Issue.record("Cancelled caller returned a response") }
        catch { #expect(error is CancellationError) }
        #expect(try await feeds.response(for: "/api/earthquakes")?.headers["X-USGS-Cache"] == "MISS")
        #expect(await recorder.requests.count == 2)
        #expect(await recorder.cancellations == 1)
    }

    @Test(arguments: [301, 403, 404, 429, 500, 503])
    func celesTrakErrorsHoldBothCatalogAndOrbitRoutes(_ status: Int) async throws {
        let clock = FeedTestClock()
        let recorder = FeedRecorder([.init(statusCode: status, body: Data("REMOTE_DETAIL_DO_NOT_RETURN".utf8))])
        let feeds = StandalonePublicFeeds(fetch: { try await recorder.fetch($0, limit: $1) }, now: { clock.read() })
        let failed = try #require(await feeds.response(for: "/api/celestrak/stations"))
        #expect(failed.statusCode == 502)
        #expect(!String(decoding: failed.body, as: UTF8.self).contains("REMOTE_DETAIL"))
        clock.advance(86_400)
        #expect(try await feeds.response(for: "/api/celestrak-satcat/weather")?.statusCode == 502)
        #expect(try await feeds.response(for: "/api/celestrak-gp/active")?.statusCode == 502)
        #expect(await recorder.requests.count == 1)
    }

    @Test
    func staleCelesTrakBytesAndOriginalTimestampSurviveFailureWithoutNewPolling() async throws {
        let clock = FeedTestClock()
        let recorder = FeedRecorder([.init(statusCode: 200, body: tleBody), .init(statusCode: 503, body: Data()), .init(statusCode: 200, body: quakeBody)])
        let feeds = StandalonePublicFeeds(fetch: { try await recorder.fetch($0, limit: $1) }, now: { clock.read() })
        let first = try #require(await feeds.response(for: "/api/celestrak/stations"))
        clock.advance(21_601)
        let stale = try #require(await feeds.response(for: "/api/celestrak/stations"))
        #expect(stale.statusCode == 200)
        #expect(stale.body == first.body)
        #expect(stale.headers["X-TLE-Cache"] == "STALE-ERROR")
        #expect(stale.headers["X-TLE-Cached-At"] == first.headers["X-TLE-Cached-At"])
        #expect(try await feeds.response(for: "/api/celestrak-satcat/visual")?.statusCode == 502)
        #expect(try await feeds.response(for: "/api/earthquakes")?.statusCode == 200)
        #expect(await recorder.requests.count == 3)
    }

    @Test(arguments: [("/api/earthquakes", #"{"features":[]}"#), ("/api/celestrak/stations", "<html>error</html>"),
                      ("/api/celestrak-satcat/stations", "not CSV"), ("/api/celestrak-gp/active", "OBJECT_NAME,NORAD_CAT_ID\n")])
    func rejectsMalformedSuccessfulResponses(_ fixture: (String, String)) async throws {
        let feeds = StandalonePublicFeeds(fetch: { _, _ in .init(statusCode: 200, body: Data(fixture.1.utf8)) })
        #expect(try await feeds.response(for: fixture.0)?.statusCode == 502)
    }

    @Test
    func boundsBodiesEvenWhenAnUpstreamLiesAboutSize() async throws {
        let feeds = StandalonePublicFeeds(fetch: { _, limit in .init(statusCode: 200, body: Data(repeating: 32, count: limit + 1)) })
        #expect(try await feeds.response(for: "/api/earthquakes")?.statusCode == 502)
    }

    @Test
    func closingTheBridgeCancelsOutstandingWorkAndRejectsNewRequests() async throws {
        let recorder = FeedRecorder([.init(statusCode: 200, body: quakeBody)], delay: .seconds(30))
        let feeds = StandalonePublicFeeds(fetch: { try await recorder.fetch($0, limit: $1) })
        let task = Task { try await feeds.response(for: "/api/earthquakes") }
        try await recorder.waitForRequests(1)
        await feeds.close()
        do { _ = try await task.value; Issue.record("Closed bridge returned a response") }
        catch { #expect(error is CancellationError) }
        #expect(try await feeds.response(for: "/api/earthquakes")?.statusCode == 503)
        #expect(await recorder.requests.count == 1)
    }

    @Test
    func flightBridgeKeepsTheWebStateContractAndStrictNativeFreshness() async throws {
        let body = Data("""
            {"now":1799999990000,"ac":[
              {"hex":"ABC123","flight":" TEST 1 ","lat":30,"lon":-97,"seen_pos":2,"seen":1,"alt_baro":10000,
               "alt_geom":12000,"gs":100,"track":89,"true_heading":91,"geom_rate":1000,"baro_rate":0,
               "squawk":"7700","spi":1,"category":"A3","emergency":" GENERAL ","t":" a320 "},
              {"hex":"abc123","flight":"duplicate","lat":30,"lon":-97,"seen_pos":0,"emergency":"none","t":"B738"},
              {"hex":"old","lat":30,"lon":-97,"seen_pos":110.01},
              {"hex":"missingAge","lat":30,"lon":-97,"seen":0},
              {"hex":"ground","r":" N123 ","lat":30.1,"lon":-97,"seen_pos":110,"alt_baro":"ground","true_heading":180},
              "malformed row"
            ]}
            """.utf8)
        let recorder = FeedRecorder([.init(statusCode: 200, body: body)])
        let feeds = StandalonePublicFeeds(fetch: { try await recorder.fetch($0, limit: $1) }, now: { feedClock })
        let response = try #require(await feeds.response(for: "/api/flights?lat=30.1234&lon=-97"))
        #expect(response.statusCode == 200)
        #expect(response.headers["X-Flight-Source"] == "adsb.lol")
        #expect(response.headers["X-Flight-Coverage"] == "regional ADS-B (100 nm)")
        let payload = try #require(JSONSerialization.jsonObject(with: response.body) as? [String: Any])
        #expect(payload["time"] as? Double == 1_799_999_990)
        let states = try #require(payload["states"] as? [[Any]])
        #expect(states.count == 2)
        let first = try #require(states.first)
        #expect(first.count == 18)
        #expect(first[0] as? String == "abc123")
        #expect(first[1] as? String == "TEST 1")
        #expect(first[3] as? Double == 1_799_999_988)
        #expect(first[4] as? Double == 1_799_999_989)
        #expect(first[7] as? Double == 3_048)
        #expect(first[8] as? Bool == false)
        #expect(abs((first[9] as? Double ?? -1) - 51.4444) < 1e-9)
        #expect(first[10] as? Double == 89)
        #expect(first[11] as? Double == 0)
        #expect(first[14] as? String == "7700")
        #expect(first[15] as? Bool == true)
        #expect(first[17] as? Int == 4)
        #expect(states[1][1] as? String == "N123")
        #expect(states[1][7] is NSNull)
        #expect(states[1][8] as? Bool == true)
        #expect((payload["emergencyByIcao"] as? [String: String])?["abc123"] == "general")
        #expect((payload["typeByIcao"] as? [String: String])?["abc123"] == "A320")
        #expect(await recorder.requests.first?.url?.absoluteString == "https://api.adsb.lol/v2/point/30.0000/-97.0000/100")
    }

    @Test
    func flightBridgeNeverInventsAnUnknownSnapshotTimestamp() async throws {
        let feeds = StandalonePublicFeeds(fetch: { _, _ in .init(statusCode: 200, body: Data(#"{"ac":[{"hex":"abc123","lat":30,"lon":-97,"seen_pos":0}]}"#.utf8)) })
        #expect(try await feeds.response(for: "/api/flights?lat=30&lon=-97")?.statusCode == 502)
    }

    @Test
    func flightRateLimitIsSharedAcrossDifferentViewAnchors() async throws {
        let clock = FeedTestClock()
        let body = Data(#"{"now":1800000000000,"ac":[]}"#.utf8)
        let recorder = FeedRecorder([.init(statusCode: 429, body: Data(), retryAfter: "60"), .init(statusCode: 200, body: body)])
        let feeds = StandalonePublicFeeds(fetch: { try await recorder.fetch($0, limit: $1) }, now: { clock.read() })
        #expect(try await feeds.response(for: "/api/flights?lat=30&lon=-97")?.headers["Retry-After"] == "60")
        #expect(try await feeds.response(for: "/api/flights?lat=40&lon=-105")?.statusCode == 429)
        #expect(await recorder.requests.count == 1)
        clock.advance(61)
        #expect(try await feeds.response(for: "/api/flights?lat=40&lon=-105")?.statusCode == 200)
        #expect(await recorder.requests.count == 2)
    }

    @Test
    func nearbyFlightRequestsShareTheSameFifteenSecondSnapshot() async throws {
        let clock = FeedTestClock()
        let body = Data(#"{"now":1800000000000,"ac":[]}"#.utf8)
        let recorder = FeedRecorder([.init(statusCode: 200, body: body), .init(statusCode: 200, body: body)])
        let feeds = StandalonePublicFeeds(fetch: { try await recorder.fetch($0, limit: $1) }, now: { clock.read() })
        #expect(try await feeds.response(for: "/api/flights?lat=30.01&lon=-97")?.headers["X-Flight-Cache"] == "MISS")
        clock.advance(14.999)
        #expect(try await feeds.response(for: "/api/flights?lon=-97&lat=30.02")?.headers["X-Flight-Cache"] == "HIT")
        #expect(await recorder.requests.count == 1)
        clock.advance(0.001)
        #expect(try await feeds.response(for: "/api/flights?lat=30&lon=-97")?.headers["X-Flight-Cache"] == "MISS")
        #expect(await recorder.requests.count == 2)
    }

    @Test
    func cacheEvictionDoesNotAuthorizeEarlyCelesTrakRedownload() async throws {
        let clock = FeedTestClock()
        let flight = Data(#"{"now":1800000000000,"ac":[]}"#.utf8)
        let replies = [StandalonePublicFeeds.Upstream(statusCode: 200, body: tleBody)]
            + Array(repeating: .init(statusCode: 200, body: flight), count: 33)
        let recorder = FeedRecorder(replies)
        let feeds = StandalonePublicFeeds(fetch: { try await recorder.fetch($0, limit: $1) }, now: { clock.read() })
        #expect(try await feeds.response(for: "/api/celestrak/stations")?.statusCode == 200)
        for index in 0..<33 {
            clock.advance(1)
            #expect(try await feeds.response(for: "/api/flights?lat=\(index)&lon=0")?.statusCode == 200)
        }
        #expect(try await feeds.response(for: "/api/celestrak/stations")?.statusCode == 503)
        #expect(await recorder.requests.filter { $0.url?.host == "celestrak.org" }.count == 1)
    }
}
