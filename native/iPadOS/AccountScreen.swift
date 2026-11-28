import AuthenticationServices
import GodsEyeCore
import SwiftUI

struct AccountScreen: View {
    var globeAction: (@Sendable (String) async throws -> ChatGPTGlobeActionResult)?
    @Environment(\.dismiss) private var dismiss
    @State private var manager = AccountScreenModel()
    @State private var prompt = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("ChatGPT") {
                    ForEach(manager.accounts, id: \.id) { account in
                        VStack(alignment: .leading, spacing: 10) {
                            Text(account.email ?? "ChatGPT account")
                                .font(.headline)
                            Text(account.canUsePlan ? "Plan usage authorized" : "Plan usage needs consent")
                                .foregroundStyle(.secondary)
                            if account.canUsePlan {
                                Button("Use this account") { manager.selectedID = account.id }
                                    .disabled(manager.selectedID == account.id)
                            } else {
                                Button("Continue with ChatGPT") { manager.connect(accountID: account.id) }
                            }
                            Button("Disconnect", role: .destructive) { manager.disconnect(account.id) }
                        }
                    }
                    Button("Continue with ChatGPT") { manager.connect() }
                        .disabled(manager.anchor == nil || manager.authorizing)
                    if manager.authorizing {
                        ProgressView("Opening ChatGPT sign-in")
                    }
                }
                if manager.selectedID != nil {
                    Section("Ask ChatGPT") {
                        TextField("Message", text: $prompt, axis: .vertical)
                        Button("Send") {
                            manager.send(prompt)
                        }
                        .disabled(manager.sending || prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        if let globeAction {
                            Text("Start from a regional view to verify the globe action.")
                                .foregroundStyle(.secondary)
                            Button("Ask ChatGPT to zoom to the globe") {
                                manager.sendGlobeAction(globeAction)
                            }
                            .disabled(manager.sending)
                        }
                        if manager.sending { ProgressView("Waiting for ChatGPT") }
                        if let response = manager.response {
                            Text(response).textSelection(.enabled)
                        }
                    }
                }
                Section("Grok") {
                    Label("Requires a mobile OAuth grant from xAI", systemImage: "info.circle")
                        .foregroundStyle(.secondary)
                }
                if let message = manager.message {
                    Section {
                        Text(message)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("Connected Accounts")
            .navigationBarTitleDisplayMode(.inline)
            .background(WindowAnchor { manager.anchor = $0 })
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .task { await manager.loadAccounts() }
        .onDisappear { manager.cancel() }
    }
}

private struct WindowAnchor: UIViewRepresentable {
    let changed: @MainActor (UIWindow) -> Void

    func makeUIView(context: Context) -> AnchorView {
        let view = AnchorView()
        view.changed = changed
        return view
    }

    func updateUIView(_ uiView: AnchorView, context: Context) {
        uiView.changed = changed
    }

    final class AnchorView: UIView {
        var changed: (@MainActor (UIWindow) -> Void)?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if let window { changed?(window) }
        }
    }
}

@MainActor
private final class SignInPresentation: NSObject, ASWebAuthenticationPresentationContextProviding {
    let window: UIWindow

    init(window: UIWindow) {
        self.window = window
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor { window }
}

@MainActor
@Observable
private final class AccountScreenModel {
    private static let callbackScheme = "com.zincoverde.godseyeview.ipados.auth"

    var accounts: [ChatGPTAccountSummary] = []
    var selectedID: String?
    var message: String?
    var response: String?
    var sending = false
    var authorizing = false
    weak var anchor: UIWindow?

    @ObservationIgnored private let client = ChatGPTAccountClient.shared
    @ObservationIgnored private var callbackServer: CockpitAssetServer?
    @ObservationIgnored private var browser: ASWebAuthenticationSession?
    @ObservationIgnored private var presentation: SignInPresentation?
    @ObservationIgnored private var attemptID: UUID?
    @ObservationIgnored private var authorizationID: UUID?
    @ObservationIgnored private var expectedState: String?
    @ObservationIgnored private var expectedRedirect: URL?
    @ObservationIgnored private var capturedProviderCallback: URL?
    @ObservationIgnored private var request: Task<Void, Never>?

    func loadAccounts() async {
        do {
            accounts = try await client.accounts()
            if accounts.first(where: { $0.id == selectedID && $0.canUsePlan }) == nil {
                selectedID = accounts.first(where: \.canUsePlan)?.id
            }
        } catch {
            message = "Connected accounts could not be read."
        }
    }

    func connect(accountID: String? = nil) {
        guard anchor != nil, !authorizing else { return }
        let id = UUID()
        attemptID = id
        authorizing = true
        message = nil
        do {
            let server = try CockpitAssetServer(purpose: .authorization { [weak self] url in
                guard let self else { return LocalResponse(status: 404) }
                return await self.receiveCallback(url, id: id)
            })
            callbackServer = server
            server.start { [weak self] url in
                Task { @MainActor in
                    await self?.openSignIn(callback: url, accountID: accountID, id: id)
                }
            }
        } catch {
            resetSignIn()
            message = "The on-device sign-in listener could not start."
        }
    }

    private func openSignIn(callback: URL?, accountID: String?, id: UUID) async {
        guard attemptID == id else { return }
        guard let anchor, let callback, let port = callback.port, let callbackPort = UInt16(exactly: port) else {
            resetSignIn()
            message = "The on-device sign-in listener could not start."
            return
        }
        do {
            let challenge = try await client.beginAuthorization(callbackPort: callbackPort, accountID: accountID)
            guard attemptID == id else {
                await client.cancelAuthorization(id: challenge.id)
                return
            }
            authorizationID = challenge.id
            let state = URLComponents(url: challenge.authorizationURL, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "state" })?.value
            guard challenge.redirectURI == callback, let state, !state.isEmpty else {
                await finishSignIn(redirect: nil, id: id)
                return
            }
            expectedState = state
            expectedRedirect = challenge.redirectURI
            let session = ASWebAuthenticationSession(
                url: challenge.authorizationURL, callback: .customScheme(Self.callbackScheme)
            ) { [weak self] url, _ in
                Task { @MainActor in
                    await self?.finishSignIn(redirect: url, id: id)
                }
            }
            let presentation = SignInPresentation(window: anchor)
            self.presentation = presentation
            session.presentationContextProvider = presentation
            browser = session
            if !session.start() { await finishSignIn(redirect: nil, id: id) }
        } catch {
            guard attemptID == id else { return }
            resetSignIn()
            message = "ChatGPT sign-in could not start."
        }
    }

    private func receiveCallback(_ url: URL, id: UUID) -> LocalResponse {
        guard attemptID == id, capturedProviderCallback == nil, let expectedState, let expectedRedirect,
              url.scheme == expectedRedirect.scheme, url.host == expectedRedirect.host,
              url.port == expectedRedirect.port, url.path == expectedRedirect.path,
              let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              query.filter({ $0.name == "state" }).map(\.value) == [expectedState] else {
            return LocalResponse(status: 400)
        }
        capturedProviderCallback = url
        return LocalResponse(status: 303, headers: ["Location": completionURL(id).absoluteString])
    }

    private func completionURL(_ id: UUID) -> URL {
        var url = URLComponents()
        url.scheme = Self.callbackScheme
        url.host = "chatgpt"
        url.path = "/\(id.uuidString.lowercased())"
        return url.url!
    }

    private func finishSignIn(redirect: URL?, id: UUID) async {
        guard attemptID == id, let authorizationID else { return }
        let callback = capturedProviderCallback
        releaseBrowser()
        defer { if attemptID == id { resetSignIn() } }
        guard redirect == completionURL(id), let callback else {
            await client.cancelAuthorization(id: authorizationID)
            if attemptID == id { message = "ChatGPT sign-in did not complete." }
            return
        }
        do {
            let account = try await client.completeAuthorization(callbackURL: callback)
            guard attemptID == id else { return }
            await loadAccounts()
            guard attemptID == id else { return }
            if account.canUsePlan {
                selectedID = account.id
                message = nil
            } else {
                message = "Signed in. ChatGPT plan usage needs your consent."
            }
        } catch {
            await client.cancelAuthorization(id: authorizationID)
            if attemptID == id { message = "ChatGPT did not authorize this connection." }
        }
    }

    private func resetSignIn() {
        attemptID = nil
        authorizationID = nil
        authorizing = false
        releaseBrowser()
    }

    private func releaseBrowser() {
        expectedState = nil
        expectedRedirect = nil
        capturedProviderCallback = nil
        callbackServer?.stop()
        callbackServer = nil
        browser = nil
        presentation = nil
    }

    func cancel() {
        request?.cancel()
        request = nil
        browser?.cancel()
        let authorizationID = authorizationID
        resetSignIn()
        if let authorizationID {
            Task { await client.cancelAuthorization(id: authorizationID) }
        }
    }

    func disconnect(_ id: String) {
        Task {
            do {
                try await client.disconnect(accountID: id)
                await loadAccounts()
            } catch {
                message = "The account could not be disconnected."
            }
        }
    }

    func sendGlobeAction(_ action: @escaping @Sendable (String) async throws -> ChatGPTGlobeActionResult) {
        guard let selectedID, !sending else { return }
        response = nil
        message = nil
        sending = true
        request = Task {
            defer { sending = false }
            do {
                let turn = try await client.zoomToGlobe(
                    accountID: selectedID,
                    prompt: "Call zoom_to_globe once with {}. Then report the actual action result.",
                    action: action
                )
                try Task.checkCancellation()
                response = turn.text
                message = "Map action \(turn.callID) completed at \(turn.result.heightKm.formatted()) km."
            } catch {
                guard !Task.isCancelled else { return }
                message = "ChatGPT did not complete the requested map action."
            }
        }
    }

    func send(_ text: String) {
        guard let selectedID, !sending else { return }
        let input = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty else { return }
        response = nil
        message = nil
        sending = true
        request = Task {
            defer { sending = false }
            do {
                let reply = try await client.responseText(accountID: selectedID, prompt: input)
                guard !Task.isCancelled else { return }
                response = reply
            } catch {
                guard !Task.isCancelled else { return }
                message = "ChatGPT did not complete the request."
            }
        }
    }
}
