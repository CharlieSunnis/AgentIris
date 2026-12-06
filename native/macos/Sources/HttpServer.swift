import Foundation
import Network

final class LocalHookServer {
    let port: UInt16
    private let engine: AgentStateEngine
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "com.agentiris.http", qos: .userInitiated)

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

    private func handle(connection: NWConnection) {
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 5.0) {
            if connection.state != .cancelled { connection.cancel() }
        }
        receiveLoop(connection: connection, buffer: Data())
    }

    private func receiveLoop(connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else {
                connection.cancel()
                return
            }
            var accumulated = buffer
            if let data { accumulated.append(data) }
            if accumulated.count > 131_072 {
                let msg = "HTTP/1.1 413 Payload Too Large\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                connection.send(content: msg.data(using: .utf8), completion: .contentProcessed { _ in
                    connection.cancel()
                })
                return
            }
            if let parsed = self.parseCompleteHttpRequest(accumulated) {
                let response = self.route(headerString: parsed.headers, bodyData: parsed.body)
                connection.send(content: response.data(using: .utf8), completion: .contentProcessed { _ in
                    connection.cancel()
                })
                return
            }
            if isComplete || error != nil {
                connection.cancel()
                return
            }
            self.receiveLoop(connection: connection, buffer: accumulated)
        }
    }

    /// Uses the earliest of CRLFCRLF / LFLF so a binary body containing CRLFCRLF
    /// cannot be mistaken for the end of the headers.
    private func parseCompleteHttpRequest(_ data: Data) -> (headers: String, body: Data)? {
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
            return nil
        }

        guard let headerStr = String(data: data.subdata(in: 0..<sep.lowerBound), encoding: .utf8) else { return nil }
        var contentLength = 0
        for rawLine in headerStr.split(whereSeparator: \.isNewline) {
            let line = String(rawLine)
            if line.lowercased().hasPrefix("content-length:") {
                contentLength = max(0, Int(line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)) ?? 0)
                break
            }
        }
        let available = data.count - sep.upperBound
        guard available >= contentLength else { return nil }
        let bodyEnd = sep.upperBound + contentLength
        let body = contentLength > 0 ? data.subdata(in: sep.upperBound..<bodyEnd) : Data()
        return (headerStr, body)
    }

    /// A cross-site request must be rejected. fetch/XHR send Origin; simple
    /// subresource requests (<img>, <link>) only send Sec-Fetch-Site. CLI calls
    /// from curl send neither, so both headers must be absent for local tools.
    private func isCrossSite(_ headers: String) -> Bool {
        if let origin = headerValue(headers, name: "Origin"), !isLocalOrigin(origin) {
            return true
        }
        if let site = headerValue(headers, name: "Sec-Fetch-Site") {
            let s = site.lowercased()
            if s == "cross-site" || s == "same-site" { return true }
        }
        return false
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

    /// Local CLI tools send no Origin header. A browser always does, so blocking
    /// non-loopback origins stops arbitrary web pages from flipping the LED or reading state.
    private func isLocalOrigin(_ value: String) -> Bool {
        guard let url = URL(string: value), let host = url.host?.lowercased() else { return false }
        return host == "127.0.0.1" || host == "localhost" || host == "::1"
    }

    private func route(headerString: String, bodyData: Data) -> String {
        guard let firstLine = headerString.split(whereSeparator: \.isNewline).first else {
            return httpJson(400, #"{"ok":false,"error":"Bad request"}"#)
        }
        if isCrossSite(headerString) {
            return httpJson(403, #"{"ok":false,"error":"Cross-origin rejected"}"#)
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
            guard method == "POST" || method == "GET" else {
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
            guard method == "POST" || method == "GET" else {
                return httpJson(405, #"{"ok":false,"error":"Use POST /quiet"}"#)
            }
            let query = comps?.queryItems ?? []
            let onVal = query.first(where: { $0.name == "on" })?.value ?? "1"
            let enabled = !(onVal == "0" || onVal.lowercased() == "false")
            DispatchQueue.main.async { [weak self] in self?.onQuietToggle?(enabled) }
            return httpJson(200, "{\"ok\":true,\"quietHours\":\(enabled ? "true" : "false")}")
        }

        if (method == "GET" || method == "POST") && path.hasPrefix("/state/") {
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
        default: status = "Not Found"
        }
        return "HTTP/1.1 \(code) \(status)\r\nContent-Type: application/json; charset=utf-8\r\nX-Content-Type-Options: nosniff\r\nContent-Length: \(json.utf8.count)\r\nConnection: close\r\n\r\n\(json)"
    }
}
