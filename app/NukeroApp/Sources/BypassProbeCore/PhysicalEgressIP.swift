import Darwin
import Foundation
import Network

/// Asks one fixed HTTPS service which IPv4 address it sees when the request leaves through the
/// physical interface (`requiredInterface` = `IP_BOUND_IF`). Runs only inside the GID 890 worker and
/// only after the user explicitly asked for a reference address (`nukero reference acquire --yes`).
public enum PhysicalEgressIPFetcher {
    public static let host = "api.ipify.org"
    private static let maxResponseBytes = 8 * 1024

    /// Body of a `200` response → first line that is an IPv4 literal; anything else → `nil`.
    public static func parseResponse(_ raw: String) -> String? {
        guard let split = raw.range(of: "\r\n\r\n") else { return nil }
        let head = raw[..<split.lowerBound]
        guard let status = head.components(separatedBy: "\r\n").first,
              status.hasPrefix("HTTP/1."), status.contains(" 200") else { return nil }
        for line in raw[split.upperBound...].components(separatedBy: .newlines) {
            let t = line.trimmingCharacters(in: .whitespacesAndNewlines)
            var a = in_addr()
            if !t.isEmpty, t.count <= 15, inet_pton(AF_INET, t, &a) == 1 { return t }
        }
        return nil
    }

    public static func fetch(interfaceName: String, timeout: TimeInterval = 8.0) -> String? {
        let queue = DispatchQueue(label: "nukero.egress-ip")
        let monitor = NWPathMonitor()
        let pathSem = DispatchSemaphore(value: 0)
        var found: NWInterface?
        monitor.pathUpdateHandler = { path in
            if found == nil {
                found = path.availableInterfaces.first { $0.name == interfaceName }
                pathSem.signal()
            }
        }
        monitor.start(queue: queue)
        _ = pathSem.wait(timeout: .now() + 2.0)
        monitor.cancel()
        guard let iface = found else { return nil }

        let params = NWParameters(tls: NWProtocolTLS.Options(), tcp: NWProtocolTCP.Options())
        params.requiredInterface = iface
        let conn = NWConnection(host: NWEndpoint.Host(host), port: 443, using: params)
        let done = DispatchSemaphore(value: 0)
        var buffer = Data()
        var finished = false
        func finish() { if !finished { finished = true; done.signal() } }

        func receive() {
            conn.receive(minimumIncompleteLength: 1, maximumLength: 2048) { data, _, isComplete, error in
                if let data { buffer.append(data) }
                if error != nil || isComplete || buffer.count >= maxResponseBytes {
                    finish()
                } else {
                    receive()
                }
            }
        }
        conn.stateUpdateHandler = { state in
            switch state {
            case .ready:
                let req = "GET / HTTP/1.1\r\nHost: \(host)\r\nUser-Agent: nukero\r\nAccept: text/plain\r\nConnection: close\r\n\r\n"
                conn.send(content: Data(req.utf8), completion: .contentProcessed { err in
                    if err != nil { finish() } else { receive() }
                })
            case .failed, .cancelled:
                finish()
            default:
                break
            }
        }
        conn.start(queue: queue)
        _ = done.wait(timeout: .now() + timeout)
        conn.cancel()
        return parseResponse(String(decoding: buffer, as: UTF8.self))
    }
}
