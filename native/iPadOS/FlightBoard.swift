import Foundation
import GodsEyeCore
import Observation

struct MiniConnection: Equatable {
    let origin: URL
    let lanPassword: String?
}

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
    private(set) var snapshot = FlightSnapshot.preview()
    private(set) var trail: [FlightCoordinate] = []
    private(set) var waiting = false
    private(set) var unavailable = false
    private(set) var isPreview = true

    @ObservationIgnored private let feed = MiniFlightFeed()
    @ObservationIgnored private var activeRun: UUID?

    var selected: FlightContact? {
        snapshot.contacts.first { $0.id == selectedID }
    }

    func observe(connection: MiniConnection?, center: FlightCoordinate) async {
        let run = UUID()
        activeRun = run
        isPreview = connection == nil
        waiting = connection != nil
        unavailable = false
        selectedID = nil
        if connection == nil {
            snapshot = .preview()
        }
        var previewStep = 0
        while !Task.isCancelled, activeRun == run {
            if let connection {
                do {
                    let received = try await feed.fetch(
                        origin: connection.origin, center: center,
                        lanPassword: connection.lanPassword
                    )
                    guard !Task.isCancelled, activeRun == run else { return }
                    publish(received)
                    unavailable = false
                } catch {
                    guard !Task.isCancelled, activeRun == run else { return }
                    unavailable = true
                    following = false
                }
                waiting = false
            } else {
                publish(.preview(step: previewStep))
                previewStep += 1
            }
            do {
                try await Task.sleep(for: .seconds(connection == nil ? 4 : 15))
            } catch {
                return
            }
        }
    }

    private func publish(_ received: FlightSnapshot) {
        snapshot = received
        if received.isStale {
            following = false
        }
        if selected == nil {
            selectedID = nil
        }
        appendSelectedPosition()
    }

    private func appendSelectedPosition() {
        guard let selected, !snapshot.isStale else { return }
        if trail.last != selected.coordinate {
            if trail.count == 60 {
                trail.removeFirst()
            }
            trail.append(selected.coordinate)
        }
    }
}
