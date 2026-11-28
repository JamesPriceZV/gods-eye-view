import Foundation
import GodsEyeCore
import Observation

@MainActor
@Observable
final class FlightBoard {
    var selectedID: FlightContact.ID? {
        didSet {
            guard oldValue != selectedID else { return }
            following = false
            trail = []
            appendSelectedPosition()
        }
    }
    var following = false
    private(set) var snapshot: FlightSnapshot?
    private(set) var contacts: [FlightContact] = []
    private(set) var trail: [FlightCoordinate] = []
    private(set) var waiting = true
    private(set) var error: FlightFeedError?

    @ObservationIgnored private let feed = ADSBFlightFeed()
    @ObservationIgnored private var activeRun: UUID?
    @ObservationIgnored private var observedCenter: FlightCoordinate?

    var selected: FlightContact? {
        contacts.first { $0.id == selectedID }
    }

    func observe(center: FlightCoordinate) async {
        guard !Task.isCancelled else { return }
        let run = UUID()
        activeRun = run
        waiting = true
        error = nil
        if observedCenter != center {
            selectedID = nil
            observedCenter = center
        }

        while !Task.isCancelled, activeRun == run {
            do {
                let received = try await feed.fetch(near: center)
                guard !Task.isCancelled, activeRun == run else { return }
                publish(received, center: center)
                error = nil
            } catch {
                guard !Task.isCancelled, activeRun == run else { return }
                self.error = error as? FlightFeedError ?? .networkUnavailable
                following = false
                trail = []
            }
            waiting = false
            do {
                try await Task.sleep(for: .seconds(15))
            } catch {
                return
            }
        }
    }

    private func publish(_ received: FlightSnapshot, center: FlightCoordinate) {
        snapshot = received
        contacts = received.regionalContacts(near: center)
        if received.freshness != .current {
            following = false
        }
        if selected == nil {
            selectedID = nil
        }
        appendSelectedPosition()
    }

    private func appendSelectedPosition() {
        guard let selected, snapshot?.freshness == .current else { return }
        if trail.last != selected.coordinate {
            if trail.count == 60 {
                trail.removeFirst()
            }
            trail.append(selected.coordinate)
        }
    }
}
