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

public struct FlightContact: Identifiable, Equatable, Sendable {
    public let id: String
    public let callsign: String
    public let coordinate: FlightCoordinate
    /// Reported barometric altitude in metres, when available.
    public let altitudeMeters: Double?

    public init(id: String, callsign: String, coordinate: FlightCoordinate, altitudeMeters: Double?) {
        self.id = id
        self.callsign = callsign
        self.coordinate = coordinate
        self.altitudeMeters = altitudeMeters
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
