import Foundation
import Testing
@testable import GodsEyeCore

struct MiniFlightFeedTests {
    private let clock = Date(timeIntervalSince1970: 1_800_000_000)
    private let center = FlightCoordinate(latitude: 30.123456, longitude: -97)


    @Test
    func worldwideSnapshotKeepsTheClosestRegionalContactsAcrossTheDateLine() {
        let region = FlightCoordinate(latitude: 0, longitude: 179.9)
        let rows = [
            FlightContact(id: "far", callsign: "Far", coordinate: center, altitudeMeters: nil),
            FlightContact(id: "west", callsign: "West", coordinate: .init(latitude: 0, longitude: -179.9), altitudeMeters: nil),
            FlightContact(id: "closest", callsign: "Closest", coordinate: .init(latitude: 0, longitude: 179.95), altitudeMeters: nil),
        ]
        let snapshot = FlightSnapshot(
            contacts: rows, source: "OpenSky Network", coverage: "worldwide",
            observedAt: clock, freshness: .current
        )
        #expect(snapshot.regionalContacts(near: region).map(\.id) == ["closest", "west"])
        #expect(snapshot.regionalContacts(near: .init(latitude: .nan, longitude: 0)).isEmpty)
    }

    @Test
    func requestUsesConfiguredHTTPSAuthorityAndFourDecimalCenter() throws {
        let origin = try #require(URL(string: "https://mini.example.test:8443/"))
        let request = try MiniFlightFeed.request(origin: origin, center: center, lanPassword: nil)
        #expect(request.url?.absoluteString == "https://mini.example.test:8443/api/flights?lat=30.1235&lon=-97.0000")
        #expect(request.httpMethod == "GET")
        #expect(request.value(forHTTPHeaderField: "Accept") == "application/json")
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(request.value(forHTTPHeaderField: "Origin") == nil)
        #expect(request.value(forHTTPHeaderField: "Sec-Fetch-Site") == nil)
    }

    @Test(arguments: [
        "http://mini.example.test",
        "https://owner@example.test",
        "https://owner:unsafe@example.test",
        "https://mini.example.test/api",
        "https://mini.example.test/%2f",
        "https://mini.example.test?credential=discard",
        "https://mini.example.test/#view",
        "https://mini.example.test:0",
        "/relative/path",
    ])
    func rejectsNonOriginInput(_ value: String) throws {
        let url = try #require(URL(string: value))
        #expect(throws: FlightFeedError.invalidOrigin) {
            try MiniFlightFeed.request(origin: url, center: center, lanPassword: nil)
        }
    }

    @Test
    func rejectsInvalidCoordinates() throws {
        let origin = try #require(URL(string: "https://mini.example.test"))
        let invalid = FlightCoordinate(latitude: .nan, longitude: 0)
        #expect(throws: FlightFeedError.invalidCenter) {
            try MiniFlightFeed.request(origin: origin, center: invalid, lanPassword: nil)
        }
    }

    @Test
    func usesOptionalLANPasswordOnlyInBasicAuthorizationHeader() throws {
        let origin = try #require(URL(string: "https://mini.example.test:8443"))
        let password = String(repeating: "A", count: 43)
        let request = try MiniFlightFeed.request(origin: origin, center: center, lanPassword: password)
        let header = try #require(request.value(forHTTPHeaderField: "Authorization"))
        let decoded = try #require(Data(base64Encoded: String(header.dropFirst("Basic ".count))))
        #expect(header.hasPrefix("Basic "))
        #expect(String(decoding: decoded, as: UTF8.self) == "owner:\(password)")
        #expect(!String(describing: request.url).contains(password))
        #expect(throws: FlightFeedError.invalidLANPassword) {
            try MiniFlightFeed.request(origin: origin, center: center, lanPassword: password + "\n")
        }
    }

    @Test
    func decodesOpenSkyObservationsAndUsesActualProviderAttribution() throws {
        let bytes = Data("""
            {"time":1799999990,"states":[
              ["AAA001"," DEMO 101 ","United States",1799999989,1799999990,-97.74,30.27,1234,false,79,30,0,null,1301,"1200"],
              ["aaa001","duplicate","United States",null,null,-95,31,2000],
              ["aaa002",null,"United States",null,null,-97,30,null,false,89,40,0,null,1401],
              ["aaa003","unpositioned","United States",null,null,null,null,null],
              {"malformed":"row"},
              ["aaa004","invalid latitude","United States",null,null,-97,91,1300]
            ]}
            """.utf8)
        let url = try #require(URL(string: "https://mini.example.test:8443/api/flights"))
        let response = try #require(HTTPURLResponse(
            url: url, statusCode: 200, httpVersion: "HTTP/1.1",
            headerFields: [
                "X-Feed-Source": "OpenSky Network",
                "X-Flight-Source": "adsb.lol",
                "X-Flight-Coverage": "250nm regional fallback",
            ]
        ))
        let snapshot = try MiniFlightFeed.decode(bytes, response: response, now: clock)
        #expect(snapshot.contacts.map(\.id) == ["aaa001", "aaa002"])
        let first = try #require(snapshot.contacts.first)
        #expect(first.callsign == "DEMO 101")
        #expect(first.coordinate == FlightCoordinate(latitude: 30.27, longitude: -97.74))
        #expect(first.altitudeMeters == 1234)
        #expect(snapshot.contacts.last?.altitudeMeters == nil)
        #expect(snapshot.source == "adsb.lol")
        #expect(snapshot.coverage == "250nm regional fallback")
        #expect(snapshot.observedAt == clock.addingTimeInterval(-10))
        #expect(snapshot.freshness == .current)
    }

    @Test
    func admitsEmptySnapshotAndSeparatesStaleFromUnknown() throws {
        let stale = Data(#"{"time":1799999879,"states":[]}"#.utf8)
        let unknown = Data(#"{"time":null,"states":[]}"#.utf8)
        let known = try MiniFlightFeed.decode(stale, response: nil, now: clock)
        let missing = try MiniFlightFeed.decode(unknown, response: nil, now: clock)
        #expect(known.contacts.isEmpty)
        #expect(known.isStale)
        #expect(missing.observedAt == nil)
        #expect(missing.freshness == .unknown)
    }

    @Test(arguments: [
        #"{"time":1700000000,"states":null}"#,
        #"{"time":1700000000,"states":[["abc123",true,null,null,null,-97,true,0]]}"#,
        #"{"time":1700000000,"states":[["abc123","valid",null,null,null,null,null,0]]}"#,
    ])
    func malformedFeedDoesNotPresentFalseEmptyState(_ fixture: String) {
        #expect(throws: FlightFeedError.malformedResponse) {
            try MiniFlightFeed.decode(Data(fixture.utf8), response: nil, now: clock)
        }
    }

    @Test
    func rejectsOversizedBody() {
        let bytes = Data(repeating: 0, count: MiniFlightFeed.maximumResponseBytes + 1)
        #expect(throws: FlightFeedError.responseTooLarge) {
            try MiniFlightFeed.decode(bytes, response: nil, now: clock)
        }
    }

    @Test
    func stablePreviewIdentitiesMoveWithoutClaimingLiveData() throws {
        let first = FlightSnapshot.preview()
        let second = FlightSnapshot.preview(step: 1)
        #expect(first.contacts.map(\.id) == second.contacts.map(\.id))
        #expect(try #require(first.contacts.first).coordinate != #require(second.contacts.first).coordinate)
        #expect(first.observedAt == nil)
        #expect(first.source == "Synthetic preview")
        #expect(first.freshness == .unknown)
    }
}
