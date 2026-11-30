import Foundation
import Darwin

/// Local HTTP endpoint that lets an external surface (the macOS popup daemon)
/// trigger a subworker through the SAME path as the menu.
///
/// Why this exists: `SubworkerManager.triggerSubworker` is the only place that
/// knows whether a run goes to the Bun bridge or to `devin acp`. Calling the
/// Bun bridge directly would bypass `DevinRunner`, so a "confirm" click in a
/// popup would silently run a Devin-configured agent on the wrong backend.
///
/// Bound to 127.0.0.1 only and authenticated with the same shared token as the
/// bridge. Fire-and-forget: a 200 means the run was accepted, not finished.
final class TriggerServer {
    static let shared = TriggerServer()

    /// Set once at launch, before `start()`. Called on the main queue.
    /// `respond(ok, routed)` must be called exactly once.
    var onTrigger: ((String, String?, @escaping (Bool, String?) -> Void) -> Void)?

    private let queue = DispatchQueue(label: "elia.trigger-server", qos: .utility)
    private var listenFD: Int32 = -1
    private(set) var port: UInt16 = 0

    private init() {}

    static var defaultPort: UInt16 {
        if let raw = ProcessInfo.processInfo.environment["ELIA_TOPBAR_TRIGGER_PORT"],
           let value = UInt16(raw), value > 0 {
            return value
        }
        if let raw = UserDefaults.standard.string(forKey: "triggerServerPort"),
           let value = UInt16(raw), value > 0 {
            return value
        }
        return 5790
    }

    func start(port requested: UInt16 = TriggerServer.defaultPort) {
        guard listenFD < 0 else { return }
        port = requested
        queue.async { [weak self] in self?.run() }
    }

    // MARK: - Socket loop

    private func run() {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            AppLog.d("TriggerServer: socket() failed errno=\(errno)")
            return
        }

        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, Darwin.listen(fd, 8) == 0 else {
            AppLog.d("TriggerServer: bind/listen failed on 127.0.0.1:\(port) errno=\(errno)")
            Darwin.close(fd)
            return
        }

        listenFD = fd
        AppLog.d("TriggerServer: listening on 127.0.0.1:\(port)")

        while listenFD >= 0 {
            var clientAddress = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let client = withUnsafeMutablePointer(to: &clientAddress) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.accept(fd, $0, &length)
                }
            }
            if client < 0 {
                if errno == EINTR { continue }
                break
            }
            handle(client)
            Darwin.close(client)
        }
    }

    private func handle(_ client: Int32) {
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout,
                   socklen_t(MemoryLayout<timeval>.size))

        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        var headerEnd = -1
        var contentLength = 0
        let headerSeparator = Data("\r\n\r\n".utf8)

        while data.count < 128 * 1024 {
            let received = buffer.withUnsafeMutableBytes { raw in
                recv(client, raw.baseAddress, raw.count, 0)
            }
            if received <= 0 { break }
            data.append(contentsOf: buffer[0..<received])

            if headerEnd < 0, let range = data.range(of: headerSeparator) {
                headerEnd = range.upperBound
                let head = String(decoding: data[..<range.lowerBound], as: UTF8.self)
                for line in head.components(separatedBy: "\r\n") {
                    let lower = line.lowercased()
                    guard lower.hasPrefix("content-length:") else { continue }
                    let value = line.dropFirst("content-length:".count)
                        .trimmingCharacters(in: .whitespaces)
                    contentLength = Int(value) ?? 0
                }
            }
            if headerEnd >= 0, data.count - headerEnd >= contentLength { break }
        }

        guard headerEnd >= 0 else {
            respond(client, 400, ["ok": false, "error": "malformed request"])
            return
        }

        let head = String(decoding: data[..<headerEnd], as: UTF8.self)
        let lines = head.components(separatedBy: "\r\n")
        let requestLine = lines.first ?? ""
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else {
            respond(client, 400, ["ok": false, "error": "malformed request line"])
            return
        }
        let method = String(parts[0]).uppercased()
        let path = String(parts[1])

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let separator = line.firstIndex(of: ":") else { continue }
            let key = line[..<separator].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: separator)...]
                .trimmingCharacters(in: .whitespaces)
            headers[key] = value
        }

        if method == "GET", path == "/health" {
            respond(client, 200, ["ok": true, "port": Int(port)])
            return
        }

        let bearer = headers["authorization"]?
            .replacingOccurrences(of: "Bearer ", with: "", options: .caseInsensitive)
        let supplied = bearer ?? headers["x-elia-token"] ?? ""
        guard !supplied.isEmpty, supplied == EliaAuth.token else {
            respond(client, 401, ["ok": false, "error": "unauthorized"])
            return
        }

        guard method == "POST" else {
            respond(client, 405, ["ok": false, "error": "method not allowed"])
            return
        }
        guard path.hasPrefix("/trigger/") else {
            respond(client, 404, ["ok": false, "error": "not found"])
            return
        }

        let encodedName = String(path.dropFirst("/trigger/".count))
        let name = encodedName.removingPercentEncoding ?? encodedName
        guard name.range(of: "^[a-z0-9][a-z0-9_-]{0,63}$",
                         options: [.regularExpression, .caseInsensitive]) != nil else {
            respond(client, 400, ["ok": false, "error": "invalid agent name"])
            return
        }

        var prompt: String?
        let body = data[headerEnd...]
        if !body.isEmpty,
           let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
           let text = object["prompt"] as? String,
           !text.isEmpty {
            prompt = String(text.prefix(16_000))
        }

        // The handler lives on the main actor (SubworkerManager). Wait for its
        // verdict so the popup can animate success or failure truthfully.
        let semaphore = DispatchSemaphore(value: 0)
        var accepted = false
        var routed = ""

        DispatchQueue.main.async {
            guard let handler = self.onTrigger else {
                routed = "trigger handler not ready"
                semaphore.signal()
                return
            }
            handler(name, prompt) { ok, route in
                accepted = ok
                routed = route ?? ""
                semaphore.signal()
            }
        }

        if semaphore.wait(timeout: .now() + 6) == .timedOut {
            respond(client, 504, ["ok": false, "error": "trigger timed out"])
            return
        }

        if accepted {
            respond(client, 200, ["ok": true, "agent": name, "routed": routed])
        } else {
            respond(client, 404, ["ok": false, "agent": name, "error": routed])
        }
    }

    private func respond(_ client: Int32, _ status: Int, _ payload: [String: Any]) {
        let body = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data("{}".utf8)
        let reason: String
        switch status {
        case 200: reason = "OK"
        case 400: reason = "Bad Request"
        case 401: reason = "Unauthorized"
        case 404: reason = "Not Found"
        case 405: reason = "Method Not Allowed"
        case 504: reason = "Gateway Timeout"
        default: reason = "Error"
        }
        var response = Data(
            "HTTP/1.1 \(status) \(reason)\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
                .utf8
        )
        response.append(body)
        response.withUnsafeBytes { raw in
            _ = Darwin.send(client, raw.baseAddress, raw.count, 0)
        }
    }
}
