import GodsEyeCore
import SwiftUI
import WebKit

struct GlobeScreen: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var runtime = GlobeRuntime()
    @State private var showsAccounts = false

    var body: some View {
        NavigationStack {
            EmbeddedWebView(webView: runtime.webView)
                .background(.black)
                .overlay {
                    switch runtime.phase {
                    case .loading:
                        ProgressView("Opening Globe")
                            .padding()
                            .background(.regularMaterial, in: .rect(cornerRadius: 12))
                    case .failed:
                        ContentUnavailableView("Globe unavailable", systemImage: "globe")
                    case .open:
                        EmptyView()
                    }
                }
                .navigationTitle("Globe")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Back to Flights") { dismiss() }
                    }
                    ToolbarItem(placement: .primaryAction) {
                        Button("Accounts", systemImage: "person.crop.circle") {
                            showsAccounts = true
                        }
                        .disabled(runtime.phase != .open)
                    }
                }
        }
        .sheet(isPresented: $showsAccounts) {
            AccountScreen(globeAction: { callID in
                try await runtime.zoomToGlobe(callID: callID)
            })
        }
        .task {
            runtime.start { url in openURL(url) }
        }
        .onDisappear { runtime.stop() }
    }
}

@MainActor
@Observable
private final class GlobeRuntime: NSObject, WKNavigationDelegate {
    enum Phase: Equatable {
        case loading
        case open
        case failed
    }

    private static let feeds = StandalonePublicFeeds()

    let webView = WKWebView()
    private(set) var phase: Phase = .loading
    @ObservationIgnored private var server: CockpitAssetServer?
    @ObservationIgnored private var entry: URL?
    @ObservationIgnored private var onExternalLink: ((URL) -> Void)?

    override init() {
        super.init()
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.underPageBackgroundColor = .black
    }

    func start(onExternalLink: @escaping (URL) -> Void) {
        guard server == nil else { return }
        phase = .loading
        webView.navigationDelegate = self
        self.onExternalLink = onExternalLink
        guard let entry = Bundle.main.url(forResource: "index", withExtension: "html", subdirectory: "StandaloneWeb") else {
            phase = .failed
            return
        }
        do {
            let feeds = Self.feeds
            let server = try CockpitAssetServer(directory: entry.deletingLastPathComponent(), purpose: .globe { url in
                let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
                let pathAndQuery = url.path + (components?.percentEncodedQuery.map { "?\($0)" } ?? "")
                if let response = try await feeds.response(for: pathAndQuery) {
                    return LocalResponse(status: response.statusCode, contentType: response.contentType,
                                         body: response.body, headers: response.headers)
                }
                return LocalResponse(status: 501, contentType: "application/json",
                                     body: Data(#"{"error":"This data source is unavailable in the standalone app."}"#.utf8))
            })
            self.server = server
            server.start { [weak self, weak server] url in
                Task { @MainActor in
                    guard let self, let server, self.server === server else { return }
                    guard let url else {
                        self.phase = .failed
                        return
                    }
                    self.entry = url
                    self.webView.load(URLRequest(url: url))
                }
            }
        } catch {
            phase = .failed
        }
    }

    func zoomToGlobe(callID: String) async throws -> ChatGPTGlobeActionResult {
        guard phase == .open, let entry, let current = webView.url,
              current.scheme == entry.scheme, current.host == entry.host, current.port == entry.port else {
            throw CocoaError(.featureUnsupported)
        }
        let result = try await withTaskCancellationHandler {
            try await webView.callAsyncJavaScript(
                """
                const app = window.__godsEyeView;
                const commands = app?.voiceCommands;
                if (typeof commands?.runner !== "function" || !app.viewer?.camera) {
                  throw new Error("The globe action runner is unavailable.");
                }
                if (window.__gevNativeGlobeAction) throw new Error("A globe action is already active.");
                const beforeM = app.viewer.camera.positionCartographic.height;
                if (!Number.isFinite(beforeM) || beforeM >= 1_000_000) {
                  throw new Error("Start the globe action from a regional view.");
                }
                const controller = new AbortController();
                window.__gevNativeGlobeAction = { callID, controller };
                try {
                  const output = await commands.runner("zoom_to_globe", {}, {
                    callId: callID,
                    signal: controller.signal,
                  });
                  return {
                    ok: output?.ok === true,
                    cancelled: output?.cancelled === true,
                    heightKm: output?.heightKm,
                    beforeM,
                    afterM: app.viewer.camera.positionCartographic.height,
                  };
                } finally {
                  delete window.__gevNativeGlobeAction;
                }
                """,
                arguments: ["callID": callID], contentWorld: .page
            ) as? [String: Any]
        } onCancel: {
            Task { @MainActor [weak self] in
                _ = try? await self?.webView.callAsyncJavaScript(
                    "const action = window.__gevNativeGlobeAction; if (action?.callID === callID) action.controller.abort();",
                    arguments: ["callID": callID], contentWorld: .page
                )
            }
        }
        try Task.checkCancellation()
        guard server != nil, let result,
              result["ok"] as? Bool == true, result["cancelled"] as? Bool == false,
              let height = result["heightKm"] as? Double, height.isFinite,
              let before = result["beforeM"] as? Double, before.isFinite, before < 1_000_000,
              let after = result["afterM"] as? Double, after.isFinite,
              after > 12_000_000,
              abs(after / 1_000 - height) < 1 else {
            throw CocoaError(.featureUnsupported)
        }
        return ChatGPTGlobeActionResult(ok: true, cancelled: false, heightKm: height)
    }

    func stop() {
        webView.stopLoading()
        webView.navigationDelegate = nil
        server?.stop()
        server = nil
        entry = nil
        onExternalLink = nil
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let url = action.request.url else { return .cancel }
        if url.scheme == entry?.scheme, url.host == entry?.host, url.port == entry?.port,
           url.path == "/" || url.path == "/index.html" || url.path.hasPrefix("/share/") {
            return .allow
        }
        if action.navigationType == .linkActivated, url.scheme == "https" {
            onExternalLink?(url)
        }
        return .cancel
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        phase = .open
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        if (error as NSError).code != NSURLErrorCancelled { phase = .failed }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        phase = .failed
    }
}
