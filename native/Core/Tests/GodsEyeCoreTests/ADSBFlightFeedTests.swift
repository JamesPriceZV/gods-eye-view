import Foundation
import Testing
@testable import GodsEyeCore

struct ADSBFlightFeedTests {
    private let clock = Date(timeIntervalSince1970: 1_800_000_000)
    private let center = FlightCoordinate(latitude: 30.123456, longitude: -97)

    @Test
    func requestUsesOnlyTheAnonymousHTTPSPointEndpoint() throws {
        let request = try ADSBFlightFeed.request(center: center)
        let url = try #require(request.url)
        #expect(url.absoluteString == "https://api.adsb.lol/v2/point/30.1235/-97.0000/100")
        #expect(request.httpMethod == "GET")
        #expect(request.value(forHTTPHeaderField: "Accept") == "application/json")
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(request.value(forHTTPHeaderField: "X-API-Key") == nil)
        #expect(request.value(forHTTPHeaderField: "Cookie") == nil)
        #expect(request.value(forHTTPHeaderField: "Origin") == nil)
        #expect(request.value(forHTTPHeaderField: "Sec-Fetch-Site") == nil)
        #expect(url.user == nil)
        #expect(url.password == nil)
        #expect(url.query == nil)
    }

    @Test(arguments: [
        FlightCoordinate(latitude: .nan, longitude: 0),
        FlightCoordinate(latitude: 0, longitude: .infinity),
        FlightCoordinate(latitude: 91, longitude: 0),
        FlightCoordinate(latitude: 0, longitude: -181),
    ])
    func rejectsInvalidRequestCoordinates(_ invalid: FlightCoordinate) {
        #expect(throws: FlightFeedError.invalidCenter) {
            try ADSBFlightFeed.request(center: invalid)
        }
    }

    @Test
    func mapsPositionAndBarometricFeetAndSkipsDuplicateAndNonDisplayableRows() throws {
        let bytes = Data("""
            {"now":1799999990000,"ac":[
              {"hex":"AAA001","flight":" DEMO 101 ","lat":30.27,"lon":-97.74,"alt_baro":10000,"seen_pos":1.25},
              {"hex":"aaa001","flight":"duplicate","lat":31,"lon":-95,"alt_baro":2000,"seen_pos":1.25},
              {"hex":"aaa002","flight":"   ","lat":30,"lon":-97,"alt_baro":"ground","seen_pos":110},
              {"hex":"aaa003","flight":"unpositioned","alt_baro":1401,"seen_pos":0},
              {"hex":"aaa004","flight":"invalid latitude","lat":91,"lon":-97,"alt_baro":1300},
              {"hex":"aaa005","flight":"old position","lat":30,"lon":-97,"seen_pos":110.01},
              {"hex":"aaa006","lat":30.5,"lon":-97.5,"seen_pos":0},
              {"hex":"aaa007","lat":30.5,"lon":-97.5},
              {"hex":"aaa008","lat":30.5,"lon":-97.5,"seen_pos":null},
              {"hex":"aaa009","lat":30.5,"lon":-97.5,"seen_pos":-0.01},
              "malformed row"
            ]}
            """.utf8)
        let snapshot = try ADSBFlightFeed.decode(bytes, now: clock)
        let contacts = snapshot.contacts
        #expect(Set(contacts.map(\.id)) == ["aaa001", "aaa002", "aaa006"])
        #expect(contacts.count == 3)
        let airborne = try #require(contacts.first { $0.id == "aaa001" })
        let grounded = try #require(contacts.first { $0.id == "aaa002" })
        let unidentified = try #require(contacts.first { $0.id == "aaa006" })
        #expect(airborne.callsign == "DEMO 101")
        #expect(airborne.coordinate == FlightCoordinate(latitude: 30.27, longitude: -97.74))
        #expect(airborne.altitudeMeters == 3_048)
        #expect(grounded.callsign == "aaa002")
        #expect(grounded.altitudeMeters == nil)
        #expect(unidentified.callsign == "aaa006")
        #expect(unidentified.altitudeMeters == nil)
        #expect(snapshot.source == "adsb.lol")
        #expect(snapshot.observedAt == clock.addingTimeInterval(-10))
        #expect(snapshot.freshness == .current)
    }

    @Test
    func acceptsEmptyAndUnpositionedResponses() throws {
        let empty = Data(#"{"now":1800000000000,"ac":[]}"#.utf8)
        let unpositioned = Data(#"{"now":1800000000000,"ac":[{"hex":"abc123","alt_baro":1401}]}"#.utf8)
        for bytes in [empty, unpositioned] {
            let snapshot = try ADSBFlightFeed.decode(bytes, now: clock)
            #expect(snapshot.contacts.isEmpty)
            #expect(snapshot.observedAt == clock)
            #expect(snapshot.freshness == .current)
        }
    }

    @Test
    func snapshotFreshnessDistinguishesCurrentStaleAndUnknown() throws {
        let boundary = Data(#"{"now":1799999880000,"ac":[]}"#.utf8)
        let stale = Data(#"{"now":1799999879999,"ac":[]}"#.utf8)
        let unknown = Data(#"{"ac":[{"hex":"abc123","lat":30.0,"lon":-97.0,"seen_pos":0}]}"#.utf8)
        let nullTimestamp = Data(#"{"now":null,"ac":[]}"#.utf8)
        #expect(try ADSBFlightFeed.decode(boundary, now: clock).freshness == .current)
        let old = try ADSBFlightFeed.decode(stale, now: clock)
        #expect(old.isStale)
        let undated = try ADSBFlightFeed.decode(unknown, now: clock)
        #expect(undated.contacts.count == 1)
        #expect(undated.freshness == .unknown)
        #expect(undated.observedAt == nil)
        #expect(try ADSBFlightFeed.decode(nullTimestamp, now: clock).freshness == .unknown)
    }

    @Test(arguments: [
        #"{"now":1800000000000}"#,
        #"{"now":1800000000000,"ac":null}"#,
        #"{"now":1800000000000,"ac":{}}"#,
        #"{"now":1800000000000,"ac":[true, {"flight":"no id","lat":30,"lon":-97}]}"#,
        #"{"now":1800000000000,"ac":[{"hex":"abc123","lat":91,"lon":-97}]}"#,
        #"{"now":1800000000000,"ac":["#,
    ])
    func rejectsMalformedPayloadInsteadOfShowingEmptyLiveTraffic(_ fixture: String) {
        #expect(throws: FlightFeedError.malformedResponse) {
            try ADSBFlightFeed.decode(Data(fixture.utf8), now: clock)
        }
    }

    @Test
    func rejectsBodyBeyondTheMaximumResponseSize() {
        let bytes = Data(repeating: 0, count: ADSBFlightFeed.maximumResponseBytes + 1)
        #expect(throws: FlightFeedError.responseTooLarge) {
            try ADSBFlightFeed.decode(bytes, now: clock)
        }
    }

    @Test
    func retriesOnlyAfterTheAdvertisedDelayOrAnExplicitFallback() {
        #expect(ADSBFlightFeed.retryDate(from: "45", now: clock) == clock.addingTimeInterval(45))
        #expect(ADSBFlightFeed.retryDate(from: "1", now: clock) == clock.addingTimeInterval(15))
        #expect(ADSBFlightFeed.retryDate(from: "Fri, 15 Jan 2027 08:03:00 GMT", now: clock) == clock.addingTimeInterval(180))
        #expect(ADSBFlightFeed.retryDate(from: nil, now: clock) == clock.addingTimeInterval(60))
        #expect(ADSBFlightFeed.retryDate(from: "not a valid delay", now: clock) == clock.addingTimeInterval(60))
    }
}

struct FlightDomainTests {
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
