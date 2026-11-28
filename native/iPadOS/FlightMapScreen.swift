import GodsEyeCore
import MapKit
import SwiftUI

struct FlightMapScreen: View {
    private static let austin = FlightCoordinate(latitude: 30.2672, longitude: -97.7431)
    private static let attribution = URL(string: "https://www.adsb.lol/docs/open-data/api")!

    @Environment(\.scenePhase) private var scenePhase
    @State private var board = FlightBoard()
    @State private var center = Self.austin
    @State private var reload = 0
    @State private var camera = MapCameraPosition.region(Self.region(near: Self.austin))
    @State private var mapCenter = Self.austin
    @State private var showsFlights = false
    @State private var presentation: FullScreenView?
    @State private var showsAccounts = false

    private enum FullScreenView: String, Identifiable {
        case cockpit, globe
        var id: Self { self }
    }

    var body: some View {
        NavigationStack {
            ArrangementView {
                flightMap
            } secondary: {
                flightList
                    .splitArrangementLayoutRatio(0.28)
            }
            .arrangementViewStyle(.split)
            .navigationTitle("G-d’s Eye View")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Flights", systemImage: "list.bullet") {
                        showsFlights = true
                    }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button("Accounts", systemImage: "person.crop.circle") {
                        showsAccounts = true
                    }
                    Button("Globe", systemImage: "globe") {
                        presentation = .globe
                    }
                    Button("Load this area", systemImage: "arrow.clockwise") {
                        center = mapCenter
                        reload &+= 1
                    }
                    .disabled(board.waiting)
                }
            }
        }
        .sheet(isPresented: $showsFlights) {
            NavigationStack {
                flightList
                    .navigationTitle("Flights")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { showsFlights = false }
                        }
                    }
            }
        }
        .sheet(isPresented: $showsAccounts) {
            AccountScreen()
        }
        .fullScreenCover(item: $presentation) { view in
            switch view {
            case .cockpit: CockpitScreen(board: board)
            case .globe: GlobeScreen()
            }
        }
        .task(id: request) { [request] in
            guard request.isActive else { return }
            await board.observe(center: request.center)
        }
    }

    private var flightList: some View {
        List {
            Section {
                Label(status, systemImage: statusIcon)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                if board.waiting {
                    ProgressView().accessibilityLabel("Loading flights")
                } else if canShowContacts {
                    if let snapshot = board.snapshot, let observedAt = snapshot.observedAt,
                       snapshot.freshness != .unknown {
                        LabeledContent("Updated") {
                            Text(observedAt, format: .dateTime.hour().minute().second())
                        }
                    }
                    if board.contacts.isEmpty, board.snapshot?.freshness == .current {
                        Text("No aircraft in this area")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(board.contacts) { contact in
                        Button {
                            board.selectedID = contact.id
                            showsFlights = false
                        } label: {
                            flightRow(contact)
                        }
                        .buttonStyle(.plain)
                        .listRowBackground(
                            board.selectedID == contact.id ? Color.accentColor.opacity(0.14) : nil
                        )
                        .accessibilityAddTraits(board.selectedID == contact.id ? .isSelected : [])
                    }
                }
            } header: {
                Text("Live flights")
            } footer: {
                Link("adsb.lol contributors · ODbL 1.0", destination: Self.attribution)
            }
        }
    }

    private var flightMap: some View {
        @Bindable var board = board

        return Map(position: $camera, selection: $board.selectedID) {
            if canShowContacts {
                ForEach(board.contacts) { contact in
                    Marker(contact.callsign, systemImage: "airplane", coordinate: coordinate(contact.coordinate))
                        .tint(contact.id == board.selectedID ? .orange : .blue)
                        .tag(contact.id)
                }
                if board.trail.count > 1 {
                    MapPolyline(coordinates: board.trail.map(coordinate))
                        .stroke(.orange, lineWidth: 3)
                }
            }
        }
        .mapStyle(.standard(elevation: .realistic, pointsOfInterest: .excludingAll))
        .mapControls {
            MapCompass()
            MapScaleView()
        }
        .onMapCameraChange(frequency: .onEnd) { context in
            let coordinate = context.region.center
            mapCenter = FlightCoordinate(latitude: coordinate.latitude, longitude: coordinate.longitude)
            if camera.positionedByUser {
                board.following = false
            }
        }
        .onChange(of: board.selected?.coordinate) {
            if board.following {
                moveToSelected()
            }
        }
        .safeAreaInset(edge: .bottom) {
            if let contact = board.selected, canShowContacts {
                aircraftActions(contact)
            }
        }
    }

    private struct Request: Equatable {
        let center: FlightCoordinate
        let isActive: Bool
        let reload: Int
    }

    private var request: Request {
        Request(center: center, isActive: scenePhase == .active && presentation != .globe, reload: reload)
    }

    private var canShowContacts: Bool {
        !board.waiting && board.error == nil && board.snapshot != nil
    }

    private var status: String {
        if board.waiting { return "Loading live flights" }
        if case let .rateLimited(until) = board.error {
            return "adsb.lol limit reached. Next attempt after \(until.formatted(date: .abbreviated, time: .shortened))."
        }
        if board.error != nil { return "Live flights unavailable. Check your internet connection." }
        guard let snapshot = board.snapshot else { return "Loading live flights" }
        switch snapshot.freshness {
        case .current: return snapshot.source
        case .stale: return "Stale data · \(snapshot.source)"
        case .unknown: return "Timestamp unknown · \(snapshot.source)"
        }
    }

    private var statusIcon: String {
        if board.error != nil { return "exclamationmark.triangle" }
        if board.waiting || board.snapshot?.freshness != .current { return "clock" }
        return "antenna.radiowaves.left.and.right"
    }

    private func flightRow(_ contact: FlightContact) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(contact.callsign, systemImage: "airplane")
            Text(altitude(contact))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }

    private func aircraftActions(_ contact: FlightContact) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            ViewThatFits {
                HStack {
                    flightRow(contact)
                    Spacer()
                    followButton
                }
                VStack(alignment: .leading) {
                    flightRow(contact)
                    followButton
                }
            }
            if contact.cockpitPose?.supportsForwardView == true, board.snapshot?.freshness == .current {
                Button("Enter Cockpit", systemImage: "airplane.circle") {
                    presentation = .cockpit
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("aircraft-cockpit")
            } else {
                Text(contact.cockpitPose == nil
                     ? "Cockpit needs live geometric altitude and heading"
                     : "Cockpit needs a current forward flight direction")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .background(.regularMaterial, in: .rect(cornerRadius: 18))
        .padding(12)
    }

    private var followButton: some View {
        Button(
            board.following ? "Stop following" : "Follow aircraft",
            systemImage: board.following ? "location.slash" : "location.fill"
        ) {
            board.following.toggle()
            if board.following {
                moveToSelected()
            }
        }
        .buttonStyle(.borderedProminent)
        .disabled(board.snapshot?.freshness != .current)
        .accessibilityIdentifier("aircraft-follow")
    }

    private func moveToSelected() {
        guard let contact = board.selected else { return }
        camera = .region(Self.region(near: contact.coordinate))
    }

    private func altitude(_ contact: FlightContact) -> String {
        guard let meters = contact.altitudeMeters else { return "Altitude unavailable" }
        return "\((meters / 0.3048).formatted(.number.precision(.fractionLength(0)))) ft"
    }

    private func coordinate(_ point: FlightCoordinate) -> CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: point.latitude, longitude: point.longitude)
    }

    private static func region(near point: FlightCoordinate) -> MKCoordinateRegion {
        MKCoordinateRegion(
            center: CLLocationCoordinate2D(latitude: point.latitude, longitude: point.longitude),
            span: MKCoordinateSpan(latitudeDelta: 0.8, longitudeDelta: 1.15)
        )
    }
}
