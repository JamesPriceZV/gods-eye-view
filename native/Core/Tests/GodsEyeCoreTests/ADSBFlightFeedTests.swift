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
        #expect(airborne.cockpitPose == nil)
        #expect(grounded.callsign == "aaa002")
        #expect(grounded.altitudeMeters == nil)
        #expect(unidentified.callsign == "aaa006")
        #expect(unidentified.altitudeMeters == nil)
        #expect(snapshot.source == "adsb.lol")
        #expect(snapshot.observedAt == clock.addingTimeInterval(-10))
        #expect(snapshot.freshness == .current)
    }

    @Test
    func cockpitUsesEllipsoidalHeightAndPrefersTrueHeading() throws {
        let contact = try telemetryContact(
            #""alt_baro":10000,"alt_geom":12000,"true_heading":91.25,"track":89.5"#
        )
        let pose = try #require(contact.cockpitPose)
        #expect(contact.altitudeMeters == 3_048)
        #expect(abs(pose.heightMeters - 3_657.6) < 1e-9)
        #expect(pose.headingDegrees == 91.25)
        #expect(pose.pitchDegrees == 0)
    }

    @Test(arguments: ["", #""alt_baro":null,"#])
    func cockpitAcceptsGeometricHeightWithoutBarometricAltitude(_ prefix: String) throws {
        let contact = try telemetryContact(prefix + #""alt_geom":1000,"true_heading":0"#)
        #expect(contact.altitudeMeters == nil)
        #expect(contact.cockpitPose == FlightCockpitPose(heightMeters: 304.8, headingDegrees: 0))
    }

    @Test(arguments: ["", #""true_heading":null,"#, #""true_heading":"unknown","#,
                      #""true_heading":-1,"#, #""true_heading":361,"#, #""true_heading":1e309,"#])
    func cockpitFallsBackOnlyToValidTrueTrack(_ prefix: String) throws {
        let contact = try telemetryContact(prefix + #""alt_geom":1000,"track":270.5"#)
        #expect(contact.cockpitPose?.headingDegrees == 270.5)
    }

    @Test(arguments: ["true_heading", "track"])
    func roundedFullCircleHeadingsNormalizeToNorth(_ field: String) throws {
        let contact = try telemetryContact(#""alt_geom":1000,"# + "\"\(field)\":360")
        #expect(contact.cockpitPose?.headingDegrees == 0)
    }

    @Test(arguments: [
        #""alt_baro":"ground","alt_geom":1000,"true_heading":90"#,
        #""alt_baro":1000,"true_heading":90"#,
        #""alt_geom":null,"true_heading":90"#,
        #""alt_geom":"1000","true_heading":90"#,
        #""alt_geom":-2000.01,"true_heading":90"#,
        #""alt_geom":100000.01,"true_heading":90"#,
        #""alt_geom":1e309,"true_heading":90"#,
        #""alt_geom":1000"#,
        #""alt_geom":1000,"mag_heading":90"#,
        #""alt_geom":1000,"true_heading":null,"track":null"#,
        #""alt_geom":1000,"true_heading":-1,"track":361"#,
        #""alt_geom":1000,"track":"90""#,
        #""alt_geom":1000,"track":1e309"#,
    ])
    func invalidCockpitFieldsDoNotRemoveOrdinaryMapContacts(_ fields: String) throws {
        let contact = try telemetryContact(fields)
        #expect(contact.id == "abc123")
        #expect(contact.coordinate == FlightCoordinate(latitude: 30, longitude: -97))
        #expect(contact.cockpitPose == nil)
    }

    @Test(arguments: [-2_000.0, 0, 100_000])
    func cockpitIncludesValidGeometricHeightBoundaries(_ feet: Double) throws {
        let contact = try telemetryContact("\"alt_geom\":\(feet),\"track\":90")
        #expect(contact.cockpitPose?.heightMeters == feet * 0.3048)
    }

    @Test(arguments: [1.0, -1.0])
    func cockpitPitchUsesGeometricRateInFeetPerMinuteAndSpeedInKnots(_ direction: Double) throws {
        let contact = try telemetryContact(
            #""alt_geom":12000,"true_heading":90,"gs":60,"geom_rate":"#
                + String(direction * 6_076.115485564304) + #", "baro_rate":0"#
        )
        let pitch = try #require(contact.cockpitPose?.pitchDegrees)
        #expect(abs(pitch - direction * 45) < 1e-10)
    }

    @Test(arguments: [64.0, -64.0])
    func airborneVerticalMotionAtZeroGroundSpeedHasVerticalFlightPath(_ rate: Double) throws {
        let contact = try telemetryContact("\"alt_geom\":1000,\"track\":0,\"gs\":0,\"geom_rate\":\(rate)")
        #expect(contact.cockpitPose?.pitchDegrees == (rate > 0 ? 90 : -90))
    }

    @Test(arguments: [
        "", #""gs":60"#, #""geom_rate":1000"#, #""gs":0,"geom_rate":0"#,
        #""gs":null,"geom_rate":1000"#, #""gs":60,"geom_rate":null"#,
        #""gs":"60","geom_rate":1000"#, #""gs":60,"geom_rate":"1000""#,
        #""gs":-1,"geom_rate":1000"#, #""gs":2000.01,"geom_rate":1000"#,
        #""gs":1e309,"geom_rate":1000"#, #""gs":60,"geom_rate":1e309"#,
        #""gs":60,"geom_rate":-20000.01"#, #""gs":60,"geom_rate":20000.01"#,
    ])
    func cockpitPitchIsNeutralWithoutValidGeometricMotion(_ fields: String) throws {
        let suffix = fields.isEmpty ? "" : "," + fields
        let contact = try telemetryContact(#""alt_geom":1000,"track":90,"baro_rate":5000"# + suffix)
        let pose = try #require(contact.cockpitPose)
        #expect(pose.pitchDegrees == 0)
    }

    @Test
    func cockpitTelemetryDoesNotBypassCombinedSnapshotAndPositionAgeLimit() throws {
        let bytes = Data("""
            {"now":1799999990000,"ac":[
              {"hex":"fresh","lat":30,"lon":-97,"seen_pos":110,"alt_geom":1000,"track":90},
              {"hex":"old","lat":30,"lon":-97,"seen_pos":110.01,"alt_geom":1000,"track":90}
            ]}
            """.utf8)
        let snapshot = try ADSBFlightFeed.decode(bytes, now: clock)
        #expect(snapshot.contacts.map(\.id) == ["fresh"])
        #expect(try #require(snapshot.contacts.first).cockpitPose != nil)
    }

    private func telemetryContact(_ fields: String) throws -> FlightContact {
        let bytes = Data("""
            {"now":1800000000000,"ac":[
              {"hex":"abc123","lat":30,"lon":-97,"seen_pos":0,\(fields)}
            ]}
            """.utf8)
        let snapshot = try ADSBFlightFeed.decode(bytes, now: clock)
        #expect(snapshot.contacts.count == 1)
        return try #require(snapshot.contacts.first)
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
        #expect(first.contacts.allSatisfy { $0.cockpitPose == nil })
    }
}
