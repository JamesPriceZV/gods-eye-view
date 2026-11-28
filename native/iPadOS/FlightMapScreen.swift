import GodsEyeCore
import MapKit
import SwiftUI

struct FlightMapScreen: View {
    private static let austin = FlightCoordinate(latitude: 30.2672, longitude: -97.7431)

    @Environment(\.scenePhase) private var scenePhase
    @State private var board = FlightBoard()
    @State private var connection: MiniConnection?
    @State private var center = Self.austin
    @State private var reload = 0
    @State private var camera = MapCameraPosition.region(Self.region(near: Self.austin))
    @State private var mapCenter = Self.austin
    @State private var showsConnection = false

    var body: some View {
        @Bindable var board = board

        NavigationSplitView {
            List(selection: $board.selectedID) {
                Section {
                    Label(status, systemImage: statusIcon)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    if board.waiting {
                        ProgressView().accessibilityLabel("Loading flights")
                    } else if canShowContacts {
                        ForEach(board.snapshot.contacts.prefix(180)) { contact in
                            flightRow(contact)
                                .tag(contact.id)
                        }
                    }
                } header: {
                    Text(board.isPreview ? "Preview data" : "Mini feed")
                }
            }
            .navigationTitle("Flights")
            .navigationSplitViewColumnWidth(min: 240, ideal: 280, max: 350)
        } detail: {
            Map(position: $camera, selection: $board.selectedID) {
                if canShowContacts {
                    ForEach(board.snapshot.contacts.prefix(180)) { contact in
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
            .navigationTitle("G-d’s Eye View")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if connection != nil {
                        Button("Load this area", systemImage: "arrow.clockwise") {
                            center = mapCenter
                            reload &+= 1
                        }
                    }
                    Button("Mini connection", systemImage: "network") {
                        showsConnection = true
                    }
                }
            }
        }
        .sheet(isPresented: $showsConnection) {
            MiniConnectionSheet(connection: $connection)
        }
        .task(id: request) {
            guard scenePhase == .active else { return }
            await board.observe(connection: connection, center: center)
        }
    }

    private struct Request: Equatable {
        let connection: MiniConnection?
        let center: FlightCoordinate
        let isActive: Bool
        let reload: Int
    }

    private var request: Request {
        Request(connection: connection, center: center, isActive: scenePhase == .active, reload: reload)
    }

    private var canShowContacts: Bool {
        !board.waiting && !board.unavailable
    }

    private var status: String {
        if board.waiting { return "Connecting to the Mini" }
        if board.unavailable { return "Mini feed unavailable. Check network, trust, or sign-in." }
        if board.isPreview { return "Simulated flights near Austin" }
        if board.snapshot.isStale { return "Stale data · \(board.snapshot.source)" }
        if board.snapshot.observedAt == nil { return "Timestamp unknown · \(board.snapshot.source)" }
        return board.snapshot.source
    }

    private var statusIcon: String {
        if board.unavailable { return "exclamationmark.triangle" }
        if board.waiting || board.snapshot.isStale { return "clock" }
        return board.isPreview ? "play.circle" : "antenna.radiowaves.left.and.right"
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
            Label("Cockpit requires the 3D renderer", systemImage: "lock")
                .font(.caption)
                .foregroundStyle(.secondary)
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
        .disabled(board.snapshot.isStale)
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

private struct MiniConnectionSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Binding var connection: MiniConnection?
    @State private var address = ""
    @State private var lanPassword = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("Mini HTTPS address") {
                    TextField("https://", text: $address)
                        .keyboardType(.URL)
                        .textContentType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("LAN owner password, if needed", text: $lanPassword)
                        .textContentType(.password)
                }
                if connection != nil {
                    Button("Use preview data", role: .destructive) {
                        connection = nil
                        dismiss()
                    }
                }
            }
            .navigationTitle("Mini connection")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Connect") {
                        guard let validOrigin else { return }
                        connection = MiniConnection(
                            origin: validOrigin,
                            lanPassword: lanPassword.isEmpty ? nil : lanPassword
                        )
                        dismiss()
                    }
                    .disabled(validOrigin == nil)
                }
            }
            .onAppear {
                address = connection?.origin.absoluteString ?? ""
            }
        }
    }

    private var validOrigin: URL? {
        let text = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parts = URLComponents(string: text),
              parts.scheme?.lowercased() == "https",
              parts.host?.isEmpty == false,
              parts.user == nil, parts.password == nil,
              parts.path.isEmpty || parts.path == "/",
              parts.query == nil, parts.fragment == nil else { return nil }
        return parts.url
    }
}
