import GodsEyeCore
import SwiftUI
import WebKit

struct CockpitScreen: View {
    let board: FlightBoard

    @Environment(\.dismiss) private var dismiss
    @State private var renderer = CockpitRenderer()

    var body: some View {
        NavigationStack {
            CockpitViewport(webView: renderer.webView)
                .background(.black)
                .overlay {
                    switch renderer.phase {
                    case .loading:
                        ProgressView("Loading terrain")
                            .padding()
                            .background(.regularMaterial, in: .rect(cornerRadius: 12))
                    case .noPosition:
                        ContentUnavailableView("Live position unavailable", systemImage: "airplane")
                            .background(.regularMaterial)
                    case .failed:
                        ContentUnavailableView("Cockpit terrain unavailable", systemImage: "mountain.2")
                            .background(.regularMaterial)
                    case .rendered:
                        EmptyView()
                    }
                }
                .safeAreaInset(edge: .bottom) {
                    if let frame, let contact = board.selected, renderer.phase == .rendered {
                        ViewThatFits {
                            HStack {
                                telemetry(contact: contact, frame: frame)
                            }
                            VStack(alignment: .leading) {
                                telemetry(contact: contact, frame: frame)
                            }
                        }
                        .font(.subheadline.monospacedDigit())
                        .padding()
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.regularMaterial)
                    }
                }
                .navigationTitle("Cockpit")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Exit Cockpit") { dismiss() }
                    }
                }
        }
        .onChange(of: frame, initial: true) {
            renderer.update(frame)
        }
        .onDisappear {
            renderer.stop()
        }
    }

    private var frame: CockpitFrame? {
        guard board.error == nil, board.snapshot?.freshness == .current,
              let contact = board.selected, let pose = contact.cockpitPose,
              pose.supportsForwardView else { return nil }
        return CockpitFrame(coordinate: contact.coordinate, pose: pose)
    }

    @ViewBuilder
    private func telemetry(contact: FlightContact, frame: CockpitFrame) -> some View {
        Label(contact.callsign, systemImage: "airplane")
        Text("\((frame.pose.heightMeters / 0.3048).formatted(.number.precision(.fractionLength(0)))) ft GNSS")
        Text("\(frame.pose.headingDegrees.formatted(.number.precision(.fractionLength(0))))° true")
    }
}

extension FlightCockpitPose {
    var supportsForwardView: Bool { abs(pitchDegrees) < 90 }
}

private struct CockpitFrame: Equatable {
    let coordinate: FlightCoordinate
    let pose: FlightCockpitPose
}

private struct CockpitViewport: UIViewRepresentable {
    let webView: WKWebView

    func makeUIView(context: Context) -> WKWebView { webView }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

@MainActor
@Observable
private final class CockpitRenderer: NSObject, WKNavigationDelegate {
    enum Phase: Equatable {
        case loading
        case noPosition
        case failed
        case rendered
    }

    let webView: WKWebView
    private(set) var phase = Phase.loading

    @ObservationIgnored private var current: CockpitFrame?
    @ObservationIgnored private var assetServer: CockpitAssetServer?
    @ObservationIgnored private var home: URL?
    @ObservationIgnored private var ready = false
    @ObservationIgnored private var stopped = false
    @ObservationIgnored private var failed = false
    @ObservationIgnored private var renderTask: Task<Void, Never>?

    override init() {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        webView = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        webView.navigationDelegate = self
        webView.scrollView.isScrollEnabled = false
        webView.underPageBackgroundColor = .black
    }

    func update(_ frame: CockpitFrame?) {
        current = frame
        guard frame != nil else {
            phase = .noPosition
            return
        }
        guard !failed else {
            phase = .failed
            return
        }
        if assetServer == nil {
            start()
        } else {
            if phase == .noPosition { phase = .loading }
            renderCurrent()
        }
    }

    private func start() {
        guard let file = Bundle.main.url(forResource: "index", withExtension: "html", subdirectory: "CockpitRenderer") else {
            fail()
            return
        }
        do {
            let server = try CockpitAssetServer(directory: file.deletingLastPathComponent())
            assetServer = server
            phase = .loading
            server.start { [weak self] url in
                Task { @MainActor in
                    guard let self, !self.stopped else { return }
                    guard let url else {
                        self.fail()
                        return
                    }
                    self.home = url
                    self.webView.load(URLRequest(url: url))
                }
            }
        } catch {
            fail()
        }
    }

    func stop() {
        stopped = true
        renderTask?.cancel()
        webView.stopLoading()
        webView.navigationDelegate = nil
        assetServer?.stop()
        assetServer = nil
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        action.request.url == home ? .allow : .cancel
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        ready = true
        renderCurrent()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        fail()
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        fail()
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        fail()
    }

    private func fail() {
        guard !stopped else { return }
        failed = true
        phase = .failed
    }

    private func renderCurrent() {
        guard ready, !stopped, !failed, renderTask == nil, let frame = current else { return }
        renderTask = Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await webView.callAsyncJavaScript(
                    """
                    await window.gevCockpit.ready();
                    return await window.gevCockpit.setPose(pose);
                    """,
                    arguments: ["pose": [
                        "latitude": frame.coordinate.latitude,
                        "longitude": frame.coordinate.longitude,
                        "heightMeters": frame.pose.heightMeters,
                        "headingDegrees": frame.pose.headingDegrees,
                        "pitchDegrees": frame.pose.pitchDegrees
                    ]],
                    contentWorld: .page
                ) as? [String: Any]
                guard !stopped, !Task.isCancelled else { return }
                if result?["rendered"] as? Bool == true {
                    if current == frame { phase = .rendered }
                } else {
                    fail()
                }
            } catch {
                fail()
            }
            renderTask = nil
            if current != frame { renderCurrent() }
        }
    }
}
