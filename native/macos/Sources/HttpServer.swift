import Foundation
import Network

final class LocalHookServer {
    let port: UInt16
    private let engine: AgentStateEngine
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "com.agentiris.http", qos: .userInitiated)
    private let timeoutQueue = DispatchQueue(label: "com.agentiris.http.timeout", qos: .utility)

    // Hard resource ceilings to prevent slowloris / unbounded buffering from local processes.
    private let maxConcurrentConnections = 32
    private let maxSingleRequestBytes = 131_072
    private let maxGlobalBufferBytes = 1_048_576
    private var activeConnections: Int = 0
    private var globalBufferedBytes: Int = 0

    /// Called on the main queue when the listener cannot bind (e.g. port already taken).
    var onFailure: ((String) -> Void)?
    /// Called on the main queue for `/snooze` (`nil` cancels snooze, positive `Int` snoozes for N minutes).
    var onSnoozeRequest: ((Int?) -> Void)?
    /// Called on the main queue for `/quiet?on=1|0`.
    var onQuietToggle: ((Bool) -> Void)?
    /// Called on any queue when a cross-agent relay posts status to `/relay`.
    var onRelayEvent: (([String: Any]) -> Void)?
    /// Thread-safe JSON status & config query for `GET /relay`.
    var onRelayStatusQuery: (() -> String)?
    /// Called on the main queue when `/reset` clears active relay banner too.
    var onResetRelay: (() -> Void)?

    init(engine: AgentStateEngine, port: UInt16 = 4789) {
        self.engine = engine
        self.port = port
    }

    func start() {
        guard listener == nil else { return }
        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            let nwPort = NWEndpoint.Port(rawValue: port)!
            params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: nwPort)

            let l = try NWListener(using: params)
            l.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    NSLog("[AgentIris] hook server ready on 127.0.0.1:\(self.port)")
                case .failed(let error):
                    let msg = L10n.tr(
                        "端口 \(self.port) 监听失败：\(error.localizedDescription)。Agent 状态上报将失效。",
                        "Failed to listen on port \(self.port): \(error.localizedDescription). Agent status hooks will not work."
                    )
                    NSLog("[AgentIris] \(msg)")
                    DispatchQueue.main.async { self.onFailure?(msg) }
                case .cancelled:
                    NSLog("[AgentIris] hook server cancelled")
                default:
                    break
                }
            }
            l.newConnectionHandler = { [weak self] conn in self?.handle(connection: conn) }
            l.start(queue: queue)
            self.listener = l
        } catch {
            let msg = L10n.tr(
                "HTTP 服务启动失败：\(error.localizedDescription)",
                "HTTP server failed to start: \(error.localizedDescription)"
            )
            NSLog("[AgentIris] \(msg)")
            DispatchQueue.main.async { self.onFailure?(msg) }
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }

    private final class ConnectionContext {
        let connection: NWConnection
        var buffer = Data()
        var accountedBytes: Int = 0
        var closed: Bool = false
        var timeoutWork: DispatchWorkItem?

        init(connection: NWConnection) {
            self.connection = connection
        }
    }

    private func handle(connection: NWConnection) {
        if activeConnections >= maxConcurrentConnections {
            connection.cancel()
            return
        }
        activeConnections += 1
        let ctx = ConnectionContext(connection: connection)

        // Independent timeout queue + cancellable work item so finished connections release immediately
        // and slow/stalled peers are terminated promptly even if the network queue is busy.
        let timeoutWork = DispatchWorkItem { [weak self, weak ctx] in
            guard let self, let ctx else { return }
            self.queue.async {
                self.closeConnection(ctx)
            }
        }
        ctx.timeoutWork = timeoutWork
        timeoutQueue.asyncAfter(deadline: .now() + 5.0, execute: timeoutWork)

        connection.start(queue: queue)
        receiveLoop(ctx: ctx)
    }

    private func closeConnection(_ ctx: ConnectionContext) {
        guard !ctx.closed else { return }
        ctx.closed = true
        ctx.timeoutWork?.cancel()
        ctx.timeoutWork = nil
        if ctx.accountedBytes > 0 {
            globalBufferedBytes = max(0, globalBufferedBytes - ctx.accountedBytes)
            ctx.accountedBytes = 0
        }
        ctx.buffer.removeAll(keepingCapacity: false)
        activeConnections = max(0, activeConnections - 1)
        if ctx.connection.state != .cancelled {
            ctx.connection.cancel()
        }
    }

    private func receiveLoop(ctx: ConnectionContext) {
        guard !ctx.closed else { return }
        ctx.connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else {
                ctx.connection.cancel()
                return
            }
            guard !ctx.closed else { return }

            if let data, !data.isEmpty {
                let nextSingle = ctx.buffer.count + data.count
                let nextGlobal = self.globalBufferedBytes + data.count
                if nextSingle > self.maxSingleRequestBytes || nextGlobal > self.maxGlobalBufferBytes {
                    let msg = "HTTP/1.1 413 Payload Too Large\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                    ctx.connection.send(content: msg.data(using: .utf8), completion: .contentProcessed { [weak self] _ in
                        self?.closeConnection(ctx)
                    })
                    return
                }
                ctx.buffer.append(data)
                ctx.accountedBytes += data.count
                self.globalBufferedBytes += data.count
            }

            switch self.parseCompleteHttpRequest(ctx.buffer) {
            case .complete(let headers, let body):
                let response = self.route(headerString: headers, bodyData: body)
                ctx.connection.send(content: response.data(using: .utf8), completion: .contentProcessed { [weak self] _ in
                    self?.closeConnection(ctx)
                })
                return
            case .invalid(let code, let reason):
                let response = self.httpJson(code, "{\"ok\":false,\"error\":\"\(reason)\"}")
                ctx.connection.send(content: response.data(using: .utf8), completion: .contentProcessed { [weak self] _ in
                    self?.closeConnection(ctx)
                })
                return
            case .incomplete:
                break
            }

            if isComplete || error != nil {
                self.closeConnection(ctx)
                return
            }
            self.receiveLoop(ctx: ctx)
        }
    }

    private enum ParsedRequest {
        case incomplete
        case invalid(Int, String)
        case complete(headers: String, body: Data)
    }

    /// Uses the earliest of CRLFCRLF / LFLF so a binary body containing CRLFCRLF
    /// cannot be mistaken for the end of the headers.
    private func parseCompleteHttpRequest(_ data: Data) -> ParsedRequest {
        let crlf = data.range(of: Data([0x0D, 0x0A, 0x0D, 0x0A]))
        let lf = data.range(of: Data([0x0A, 0x0A]))
        let sep: Range<Data.Index>
        if let a = crlf, let b = lf {
            sep = a.lowerBound <= b.lowerBound ? a : b
        } else if let a = crlf {
            sep = a
        } else if let b = lf {
            sep = b
        } else {
            return .incomplete
        }

        guard let headerStr = String(data: data.subdata(in: 0..<sep.lowerBound), encoding: .utf8) else {
            return .invalid(400, "Invalid header encoding")
        }
        var contentLength = 0
        for rawLine in headerStr.split(whereSeparator: \.isNewline) {
            let line = String(rawLine)
            if line.lowercased().hasPrefix("content-length:") {
                let rawVal = line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)
                guard let parsedLen = Int(rawVal), parsedLen >= 0 else {
                    return .invalid(400, "Invalid Content-Length")
                }
                if parsedLen > maxSingleRequestBytes {
                    return .invalid(413, "Payload Too Large")
                }
                contentLength = parsedLen
                break
            }
        }
        let available = data.count - sep.upperBound
        guard available >= contentLength else { return .incomplete }
        let bodyEnd = sep.upperBound + contentLength
        let body = contentLength > 0 ? data.subdata(in: sep.upperBound..<bodyEnd) : Data()
        return .complete(headers: headerStr, body: body)
    }

    /// Validates Host strictly against loopback + listening port to prevent DNS rebinding,
    /// and rejects browser cross-site / missing-origin Sec-Fetch requests.
    private func isForbiddenBrowserOrHost(_ headers: String) -> Bool {
        if let host = headerValue(headers, name: "Host") {
            if !isAllowedLoopbackHost(host) {
                return true
            }
        }
        if let origin = headerValue(headers, name: "Origin") {
            if !isLocalOrigin(origin) {
                return true
            }
        }
        if let site = headerValue(headers, name: "Sec-Fetch-Site") {
            let s = site.lowercased()
            if s != "none" && s != "same-origin" {
                return true
            }
            // Browser requests with Sec-Fetch-Site must carry a valid loopback Origin unless top-level navigation.
            if let origin = headerValue(headers, name: "Origin") {
                if !isLocalOrigin(origin) { return true }
            } else if headerValue(headers, name: "Sec-Fetch-Mode")?.lowercased() != "navigate" {
                return true
            }
        }
        return false
    }

    private func isAllowedLoopbackHost(_ rawHost: String) -> Bool {
        let h = rawHost.trimmingCharacters(in: .whitespaces).lowercased()
        let p = String(port)
        return h == "127.0.0.1:\(p)"
            || h == "localhost:\(p)"
            || h == "[::1]:\(p)"
            || h == "127.0.0.1"
            || h == "localhost"
            || h == "[::1]"
    }

    private func headerValue(_ headers: String, name: String) -> String? {
        let prefix = name.lowercased() + ":"
        for rawLine in headers.split(whereSeparator: \.isNewline) {
            let line = String(rawLine)
            if line.lowercased().hasPrefix(prefix) {
                return String(line.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
            }
        }
        return nil
    }

    private func isLocalOrigin(_ value: String) -> Bool {
        guard let url = URL(string: value),
              url.scheme?.lowercased() == "http",
              let host = url.host?.lowercased(),
              url.port == Int(port) else {
            return false
        }
        return host == "127.0.0.1" || host == "localhost" || host == "::1"
    }

    private func route(headerString: String, bodyData: Data) -> String {
        guard let firstLine = headerString.split(whereSeparator: \.isNewline).first else {
            return httpJson(400, #"{"ok":false,"error":"Bad request"}"#)
        }
        if isForbiddenBrowserOrHost(headerString) {
            return httpJson(403, #"{"ok":false,"error":"Host or cross-origin rejected"}"#)
        }

        let tokens = firstLine.split(separator: " ")
        guard tokens.count >= 2 else {
            return httpJson(400, #"{"ok":false,"error":"Malformed request"}"#)
        }
        let method = String(tokens[0]).uppercased()
        let fullPath = String(tokens[1])
        let comps = URLComponents(string: "http://127.0.0.1:\(port)\(fullPath)")
        let path = comps?.path ?? fullPath

        if method == "GET" && (path == "/status" || path == "/sessions") {
            engine.snapshotNow()
            return httpJson(200, engine.statusJSONThreadSafe())
        }

        if path == "/reset" {
            guard method == "POST" else {
                return httpJson(405, #"{"ok":false,"error":"Use POST /reset"}"#)
            }
            engine.clearAll()
            DispatchQueue.main.async { [weak self] in self?.onResetRelay?() }
            return httpJson(200, #"{"ok":true,"effectiveState":"idle"}"#)
        }

        if path == "/relay" || path == "/relay/config" {
            if method == "GET" {
                let json = onRelayStatusQuery?() ?? #"{"ok":true}"#
                return httpJson(200, json)
            }
            if method == "POST" {
                if !bodyData.isEmpty,
                   let obj = try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any] {
                    onRelayEvent?(obj)
                    return httpJson(200, #"{"ok":true}"#)
                }
                return httpJson(400, #"{"ok":false,"error":"Invalid relay JSON payload"}"#)
            }
            return httpJson(405, #"{"ok":false,"error":"Use GET or POST /relay"}"#)
        }

        if path == "/snooze" {
            guard method == "POST" else {
                return httpJson(405, #"{"ok":false,"error":"Use POST /snooze"}"#)
            }
            let query = comps?.queryItems ?? []
            func q(_ name: String) -> String { query.first(where: { $0.name == name })?.value ?? "" }
            if q("off") == "1" || q("min") == "0" {
                DispatchQueue.main.async { [weak self] in self?.onSnoozeRequest?(nil) }
                return httpJson(200, #"{"ok":true,"snoozed":false}"#)
            }
            let mins = max(1, min(480, Int(q("min")) ?? 30))
            DispatchQueue.main.async { [weak self] in self?.onSnoozeRequest?(mins) }
            return httpJson(200, "{\"ok\":true,\"snoozed\":true,\"minutes\":\(mins)}")
        }

        if path == "/quiet" {
            guard method == "POST" else {
                return httpJson(405, #"{"ok":false,"error":"Use POST /quiet"}"#)
            }
            let query = comps?.queryItems ?? []
            let onVal = query.first(where: { $0.name == "on" })?.value ?? "1"
            let enabled = !(onVal == "0" || onVal.lowercased() == "false")
            DispatchQueue.main.async { [weak self] in self?.onQuietToggle?(enabled) }
            return httpJson(200, "{\"ok\":true,\"quietHours\":\(enabled ? "true" : "false")}")
        }

        if path.hasPrefix("/state/") {
            guard method == "POST" else {
                return httpJson(405, #"{"ok":false,"error":"Use POST /state/{state}"}"#)
            }
            let rawState = String(path.dropFirst("/state/".count))
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                .lowercased()
            guard let st = AgentLightState(rawValue: rawState) else {
                return httpJson(400, #"{"ok":false,"error":"Invalid state"}"#)
            }
            let query = comps?.queryItems ?? []
            func q(_ name: String) -> String { query.first(where: { $0.name == name })?.value ?? "" }
            let preview = q("preview") == "1"
            let agent = preview ? "manual" : (q("agent").isEmpty ? "http" : q("agent"))
            let session = q("session").isEmpty ? "default" : q("session")
            engine.report(agent: agent, state: st, sessionId: session, detail: q("detail"), project: q("project"))
            return httpJson(200, "{\"ok\":true,\"state\":\"\(st.rawValue)\"}")
        }

        if method == "POST" && path == "/hook" {
            if !bodyData.isEmpty,
               let obj = try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any],
               let rawState = obj["state"] as? String,
               let st = AgentLightState(rawValue: rawState.lowercased()) {
                let agent = (obj["agent"] as? String) ?? "agent"
                let session = (obj["session"] as? String) ?? "default"
                let detail = (obj["detail"] as? String) ?? ""
                let project = (obj["project"] as? String) ?? ""
                engine.report(agent: agent, state: st, sessionId: session, detail: detail, project: project)
                return httpJson(200, "{\"ok\":true,\"state\":\"\(st.rawValue)\"}")
            }
            return httpJson(400, #"{"ok":false,"error":"Invalid JSON or state"}"#)
        }

        return httpJson(404, #"{"ok":false,"error":"Not found"}"#)
    }

    private func httpJson(_ code: Int, _ json: String) -> String {
        let status: String
        switch code {
        case 200: status = "OK"
        case 400: status = "Bad Request"
        case 403: status = "Forbidden"
        case 405: status = "Method Not Allowed"
        case 413: status = "Payload Too Large"
        default: status = "Not Found"
        }
        return "HTTP/1.1 \(code) \(status)\r\nContent-Type: application/json; charset=utf-8\r\nX-Content-Type-Options: nosniff\r\nContent-Length: \(json.utf8.count)\r\nConnection: close\r\n\r\n\(json)"
    }
}
