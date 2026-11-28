import Darwin
import Foundation
import Network
import Synchronization

nonisolated struct LocalResponse: Sendable {
    let status: Int
    var contentType = "text/plain; charset=utf-8"
    var body = Data()
    var headers: [String: String] = [:]
}

/// Serves app resources and approved local routes on IPv4 loopback.
nonisolated final class CockpitAssetServer: Sendable {
    typealias Handler = @Sendable (URL) async throws -> LocalResponse

    enum Purpose: Sendable {
        case cockpit
        case globe(Handler)
        case authorization(Handler)
    }
    private struct State {
        var started = false
        var stopped = false
        var port: UInt16?
        var onReady: (@Sendable (URL?) -> Void)?
        var connections: [ObjectIdentifier: NWConnection] = [:]
        var requests: [ObjectIdentifier: Task<Void, Never>] = [:]
    }

    private let listener: NWListener
    private let directoryDescriptor: Int32?
    private let purpose: Purpose
    private let route = "/" + UUID().uuidString.lowercased() + "/"
    private let queue = DispatchQueue(label: "GodsEye.CockpitAssets")
    private let state = Mutex(State())
    private static let maximumHeaderBytes = 16 * 1_024
    private static let maximumAssetBytes = 32 * 1_024 * 1_024

    init(directory: URL? = nil, purpose: Purpose = .cockpit) throws {
        self.purpose = purpose
        let descriptor: Int32?
        if let directory {
            guard directory.isFileURL else { throw CocoaError(.fileReadUnsupportedScheme) }
            let resource = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard resource >= 0 else { throw CocoaError(.fileReadNoSuchFile) }
            descriptor = resource
        } else {
            guard case .authorization = purpose else { throw CocoaError(.fileReadNoSuchFile) }
            descriptor = nil
        }
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        do {
            listener = try NWListener(using: parameters, on: .any)
        } catch {
            if let descriptor { Darwin.close(descriptor) }
            throw error
        }
        directoryDescriptor = descriptor
    }

    func start(onReady: @escaping @Sendable (URL?) -> Void) {
        let accepted = state.withLock { state in
            guard !state.started, !state.stopped else { return false }
            state.started = true
            state.onReady = onReady
            listener.stateUpdateHandler = { [weak self] update in
                self?.listenerChanged(update)
            }
            listener.newConnectionHandler = { [weak self] connection in
                guard let self else { connection.cancel(); return }
                self.accept(connection)
            }
            listener.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 10) { [weak self] in
                guard let self, self.state.withLock({ !$0.stopped && $0.port == nil }) else { return }
                self.stop()
            }
            return true
        }
        if !accepted { onReady(nil) }
    }

    func stop() {
        let pending = state.withLock { state in
            state.stopped = true
            state.port = nil
            let pending = (state.onReady, Array(state.connections.values), Array(state.requests.values))
            state.onReady = nil
            state.connections.removeAll()
            state.requests.removeAll()
            return pending
        }
        listener.cancel()
        for connection in pending.1 { connection.cancel() }
        for request in pending.2 { request.cancel() }
        pending.0?(nil)
    }

    deinit {
        listener.cancel()
        let pending = state.withLock { state in
            let pending = (state.onReady, Array(state.connections.values), Array(state.requests.values))
            state.onReady = nil
            state.connections.removeAll()
            state.requests.removeAll()
            return pending
        }
        for connection in pending.1 { connection.cancel() }
        for request in pending.2 { request.cancel() }
        pending.0?(nil)
        if let descriptor = directoryDescriptor { Darwin.close(descriptor) }
    }

    private func listenerChanged(_ update: NWListener.State) {
        switch update {
        case .ready:
            guard let port = listener.port?.rawValue else { stop(); return }
            let callback = state.withLock { state -> (@Sendable (URL?) -> Void)? in
                guard !state.stopped else { return nil }
                state.port = port
                let callback = state.onReady
                state.onReady = nil
                return callback
            }
            let entry: String
            switch purpose {
            case .cockpit: entry = route + "index.html"
            case .globe: entry = "/"
            case .authorization: entry = "/auth/callback"
            }
            callback?(URL(string: "http://127.0.0.1:\(port)\(entry)"))
        case .failed, .cancelled:
            stop()
        default:
            break
        }
    }

    private func accept(_ connection: NWConnection) {
        guard case let .hostPort(host, _) = connection.endpoint,
              host == .ipv4(.loopback) else { connection.cancel(); return }
        let accepted = state.withLock { state in
            guard !state.stopped, state.port != nil, state.connections.count < 16 else { return false }
            state.connections[ObjectIdentifier(connection)] = connection
            return true
        }
        guard accepted else { connection.cancel(); return }
        connection.stateUpdateHandler = { [weak self, weak connection] update in
            guard let connection else { return }
            switch update {
            case .failed, .cancelled: self?.finish(connection)
            default: break
            }
        }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 15) { [weak self, weak connection] in
            if let connection { self?.finish(connection) }
        }
        receive(connection, bytes: Data())
    }

    private func finish(_ connection: NWConnection) {
        let request = state.withLock { state in
            let id = ObjectIdentifier(connection)
            state.connections.removeValue(forKey: id)
            return state.requests.removeValue(forKey: id)
        }
        request?.cancel()
        connection.cancel()
    }

    private func receive(_ connection: NWConnection, bytes: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: Self.maximumHeaderBytes + 1 - bytes.count) {
            [weak self] chunk, _, complete, error in
            guard let self else { connection.cancel(); return }
            var request = bytes
            if let chunk { request.append(chunk) }
            guard request.count <= Self.maximumHeaderBytes else {
                self.respond(connection, status: "431 Request Header Fields Too Large")
                return
            }
            if let end = request.range(of: Data("\r\n\r\n".utf8)) {
                guard end.upperBound == request.endIndex else {
                    self.respond(connection, status: "400 Bad Request")
                    return
                }
                self.serve(connection, header: request)
            } else if error != nil || complete {
                self.finish(connection)
            } else {
                self.receive(connection, bytes: request)
            }
        }
    }

    private func serve(_ connection: NWConnection, header: Data) {
        guard header.allSatisfy({ $0 == 9 || $0 == 10 || $0 == 13 || (32...126).contains($0) }),
              let text = String(data: header, encoding: .ascii) else {
            respond(connection, status: "400 Bad Request"); return
        }
        let lines = text.components(separatedBy: "\r\n")
        let request = lines[0].split(separator: " ", omittingEmptySubsequences: false)
        guard request.count == 3, request[2] == "HTTP/1.1" else {
            respond(connection, status: "400 Bad Request"); return
        }
        guard request[0] == "GET" || request[0] == "HEAD" else {
            respond(connection, status: "405 Method Not Allowed"); return
        }
        var headers: [String: String] = [:]
        for line in lines.dropFirst().dropLast(2) {
            guard let colon = line.firstIndex(of: ":") else {
                respond(connection, status: "400 Bad Request"); return
            }
            let key = String(line[..<colon]).lowercased()
            guard !key.isEmpty, key.utf8.allSatisfy({
                (97...122).contains($0) || (48...57).contains($0) || "!#$%&'*+-.^_`|~".utf8.contains($0)
            }),
                  headers[key] == nil else {
                respond(connection, status: "400 Bad Request"); return
            }
            headers[key] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        guard let port = state.withLock({ $0.port }), headers["host"] == "127.0.0.1:\(port)" else {
            respond(connection, status: "421 Misdirected Request"); return
        }
        guard headers["transfer-encoding"] == nil,
              headers["content-length"] == nil || headers["content-length"] == "0" else {
            respond(connection, status: "400 Bad Request"); return
        }
        let target = String(request[1])
        let path = String(target.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)[0])
        guard !target.contains("#"), path.hasPrefix("/"), !path.hasPrefix("//"),
              let targetURL = URL(string: "http://127.0.0.1:\(port)\(target)") else {
            respond(connection, status: "400 Bad Request"); return
        }
        let assetPath: Substring
        switch purpose {
        case .cockpit:
            guard path.hasPrefix(route) else {
                respond(connection, status: "404 Not Found"); return
            }
            assetPath = path.dropFirst(route.count)
        case let .globe(handler):
            if path.hasPrefix("/api/") {
                let origin = "http://127.0.0.1:\(port)"
                guard request[0] == "GET", headers["origin", default: origin] == origin,
                      headers["sec-fetch-site", default: "same-origin"] == "same-origin" else {
                    respond(connection, status: "403 Forbidden"); return
                }
                handle(connection, target: targetURL, with: handler)
                return
            }
            assetPath = path == "/" || path.hasPrefix("/share/") ? "index.html" : path.dropFirst()
        case let .authorization(handler):
            guard request[0] == "GET", path == "/auth/callback" else {
                respond(connection, status: "404 Not Found"); return
            }
            handle(connection, target: targetURL, with: handler)
            return
        }
        let components = assetPath.split(separator: "/", omittingEmptySubsequences: false)
        var names: [String] = []
        for component in components {
            guard let name = String(component).removingPercentEncoding,
                  !name.isEmpty, name != ".", name != "..", !name.hasPrefix("."),
                  !name.contains("/"), !name.contains("\\"),
                  name.utf8.allSatisfy({ $0 >= 32 && $0 != 127 }) else {
                respond(connection, status: "403 Forbidden"); return
            }
            names.append(name)
        }
        guard let name = names.last, let mime = Self.mimeTypes[(name as NSString).pathExtension.lowercased()],
              let bytes = readAsset(names) else {
            respond(connection, status: "404 Not Found"); return
        }
        respond(connection, status: "200 OK", mime: mime, bytes: bytes, head: request[0] == "HEAD")
    }

    private func handle(_ connection: NWConnection, target: URL, with handler: @escaping Handler) {
        state.withLock { state in
            let id = ObjectIdentifier(connection)
            guard state.connections[id] != nil else { return }
            state.requests[id] = Task { [weak self] in
                let response: LocalResponse
                do {
                    response = try await handler(target)
                } catch {
                    response = LocalResponse(status: 502)
                }
                guard !Task.isCancelled else { return }
                let status = Self.statusLines[response.status] ?? "502 Bad Gateway"
                self?.respond(connection, status: status, mime: response.contentType,
                              bytes: response.body, responseHeaders: response.headers)
            }
        }
    }

    private func readAsset(_ names: [String]) -> Data? {
        guard let directoryDescriptor else { return nil }
        var descriptor = dup(directoryDescriptor)
        guard descriptor >= 0 else { return nil }
        defer { Darwin.close(descriptor) }
        for (index, name) in names.enumerated() {
            let flags = O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK
                | (index == names.count - 1 ? 0 : O_DIRECTORY)
            let child = openat(descriptor, name, flags)
            guard child >= 0 else { return nil }
            Darwin.close(descriptor)
            descriptor = child
        }
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG,
              metadata.st_size >= 0, metadata.st_size <= Self.maximumAssetBytes else { return nil }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
        guard let bytes = try? handle.read(upToCount: Self.maximumAssetBytes + 1),
              bytes.count <= Self.maximumAssetBytes else { return nil }
        return bytes
    }

    private func respond(
        _ connection: NWConnection, status: String, mime: String = "text/plain; charset=utf-8",
        bytes: Data = Data(), head: Bool = false, responseHeaders: [String: String] = [:]
    ) {
        let optional = responseHeaders.sorted { $0.key < $1.key }.compactMap { name, value in
            guard Self.permittedResponseHeaders.contains(name.lowercased()),
                  value.utf8.allSatisfy({ (32...126).contains($0) }) else { return nil as String? }
            return "\(name): \(value)\r\n"
        }.joined()
        var response = Data(("HTTP/1.1 \(status)\r\nContent-Type: \(mime)\r\nContent-Length: \(bytes.count)\r\n"
            + "Connection: close\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\n"
            + "Cross-Origin-Resource-Policy: same-origin\r\nReferrer-Policy: no-referrer\r\n"
            + optional + "\r\n").utf8)
        if !head { response.append(bytes) }
        connection.send(content: response, completion: .contentProcessed { [weak self] _ in
            self?.finish(connection)
        })
    }

    private static let statusLines = [
        200: "200 OK", 204: "204 No Content", 303: "303 See Other",
        400: "400 Bad Request", 403: "403 Forbidden", 404: "404 Not Found",
        429: "429 Too Many Requests", 501: "501 Not Implemented",
        502: "502 Bad Gateway", 503: "503 Service Unavailable"
    ]

    private static let permittedResponseHeaders: Set<String> = [
        "location", "retry-after", "x-flight-source", "x-flight-coverage", "x-flight-reason",
        "x-tle-source", "x-tle-cache", "x-tle-age", "x-tle-stale", "x-tle-cache-age-ms",
        "x-tle-cache-state", "x-satcat-source", "x-satcat-cache", "x-satcat-age", "x-satcat-stale",
        "x-satcat-cache-age-ms", "x-satcat-cache-state"
    ]

    private static let mimeTypes: [String: String] = [
        "html": "text/html; charset=utf-8", "js": "text/javascript; charset=utf-8",
        "mjs": "text/javascript; charset=utf-8", "css": "text/css; charset=utf-8",
        "json": "application/json", "geojson": "application/geo+json", "czml": "application/json",
        "webmanifest": "application/manifest+json", "geojsonl": "application/x-ndjson",
        "md": "text/plain; charset=utf-8",
        "png": "image/png", "jpg": "image/jpeg", "jpeg": "image/jpeg", "gif": "image/gif",
        "svg": "image/svg+xml", "webp": "image/webp", "ico": "image/x-icon",
        "wasm": "application/wasm", "bin": "application/octet-stream", "ktx2": "image/ktx2",
        "xml": "application/xml", "txt": "text/plain; charset=utf-8",
        "woff": "font/woff", "woff2": "font/woff2", "ttf": "font/ttf",
        "glb": "model/gltf-binary", "gltf": "model/gltf+json",
    ]
}
