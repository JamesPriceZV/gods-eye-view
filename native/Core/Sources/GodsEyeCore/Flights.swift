import CoreLocation
import Foundation

public struct FlightCoordinate: Equatable, Sendable {
    public let latitude: Double
    public let longitude: Double

    public init(latitude: Double, longitude: Double) {
        self.latitude = latitude
        self.longitude = longitude
    }

    var isValid: Bool {
        (-90...90).contains(latitude) && (-180...180).contains(longitude)
    }
}

public struct FlightCockpitPose: Equatable, Sendable {
    /// Geometric altitude in metres above the WGS84 ellipsoid, not barometric altitude.
    public let heightMeters: Double
    /// Degrees clockwise from true north; ground track is used when true heading is unavailable.
    public let headingDegrees: Double
    /// Geometric flight-path angle, not measured aircraft attitude. Zero when motion data is unavailable.
    public let pitchDegrees: Double

    public init(heightMeters: Double, headingDegrees: Double, pitchDegrees: Double = 0) {
        self.heightMeters = heightMeters
        self.headingDegrees = headingDegrees
        self.pitchDegrees = pitchDegrees
    }
}

public struct FlightContact: Identifiable, Equatable, Sendable {
    public let id: String
    public let callsign: String
    public let coordinate: FlightCoordinate
    /// Reported barometric altitude in metres, when available.
    public let altitudeMeters: Double?
    public let cockpitPose: FlightCockpitPose?

    public init(
        id: String, callsign: String, coordinate: FlightCoordinate, altitudeMeters: Double?,
        cockpitPose: FlightCockpitPose? = nil
    ) {
        self.id = id
        self.callsign = callsign
        self.coordinate = coordinate
        self.altitudeMeters = altitudeMeters
        self.cockpitPose = cockpitPose
    }
}

public enum FlightFreshness: Equatable, Sendable {
    case current
    case stale
    case unknown
}

public struct FlightSnapshot: Equatable, Sendable {
    public let contacts: [FlightContact]
    public let source: String
    public let coverage: String
    public let observedAt: Date?
    public let freshness: FlightFreshness

    public var isStale: Bool { freshness == .stale }

    /// Nearest contacts for a bounded regional map, including worldwide feed responses.
    public func regionalContacts(near center: FlightCoordinate) -> [FlightContact] {
        guard center.isValid else { return [] }
        let reference = CLLocation(latitude: center.latitude, longitude: center.longitude)
        let nearby = contacts.compactMap { contact -> (FlightContact, CLLocationDistance)? in
            let point = contact.coordinate
            guard point.isValid, abs(point.latitude - center.latitude) <= 1.5 else { return nil }
            let distance = reference.distance(from: CLLocation(latitude: point.latitude, longitude: point.longitude))
            return distance <= 150_000 ? (contact, distance) : nil
        }
        return nearby.sorted { first, second in
            first.1 == second.1 ? first.0.id < second.0.id : first.1 < second.1
        }.prefix(180).map(\.0)
    }

    /// Synthetic Austin traffic for offline UI previews and replay.
    public static func preview(step: Int = 0) -> Self {
        let offset = Double(max(0, step) % 16) * 0.004
        return Self(
            contacts: [
                FlightContact(
                    id: "aaa001", callsign: "DEMO 101",
                    coordinate: FlightCoordinate(latitude: 30.23 + offset, longitude: -97.78 + offset),
                    altitudeMeters: 2_438
                ),
                FlightContact(
                    id: "aaa002", callsign: "DEMO 202",
                    coordinate: FlightCoordinate(latitude: 30.39 - offset, longitude: -97.68 - offset),
                    altitudeMeters: 4_572
                ),
            ],
            source: "Synthetic preview",
            coverage: "Austin preview",
            observedAt: nil,
            freshness: .unknown
        )
    }
}
