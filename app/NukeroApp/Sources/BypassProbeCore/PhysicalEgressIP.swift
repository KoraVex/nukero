import Darwin
import Foundation
import Network

/// Which stage of the reference-address request failed. Never carries an address or hostname.
public enum EgressFailure: String, Error, Equatable, Sendable, CustomStringConvertible {
    case interface, dns, connect, tls, http, parse, worker

    public var description: String { "stage: \(rawValue)" }
}

/// Asks one fixed HTTPS service which IPv4 address it sees when the request leaves through the
/// physical interface. Runs only inside the GID 890 worker and only after the user explicitly asked
/// for a reference address (`nukero reference acquire --yes`).
///
/// The name is resolved by `ProbeWorker.directUDPDNSLookup` (public resolvers, `IP_BOUND_IF` on the
/// physical interface, allowed by PF for GID 890) — the system resolver would query the router's DNS,
/// which PF blocks. The connection then goes to the IPv4 literal with SNI/trust evaluation for the
/// service name; certificate verification stays on.
public enum PhysicalEgressIPFetcher {
    public static let host = "api.ipify.org"
    private static let maxResponseBytes = 8 * 1024

    public typealias Resolver = (_ host: String, _ ifIndex: UInt32?) -> [String]

    public static let defaultResolver: Resolver = { host, ifIndex in
        ProbeWorker.directUDPDNSLookup(host: host, ifIndex: ifIndex)
    }

    /// Body of a `200` response → first line that is an IPv4 literal; anything else → `nil`.
    public static func parseResponse(_ raw: String) -> String? {
        if case .success(let ip) = interpret(raw) { return ip }
        return nil
    }

    /// `http` = no usable HTTP answer / non-200; `parse` = 200 but no IPv4 literal in the body.
    public static func interpret(_ raw: String) -> Result<String, EgressFailure> {
        guard let split = raw.range(of: "\r\n\r\n") else { return .failure(.http) }
        let head = raw[..<split.lowerBound]
        guard let status = head.components(separatedBy: "\r\n").first else { return .failure(.http) }
        let fields = status.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: false)
        guard fields.count >= 2, fields[0] == "HTTP/1.0" || fields[0] == "HTTP/1.1",
              fields[1] == "200" else { return .failure(.http) }
        for line in raw[split.upperBound...].components(separatedBy: .newlines) {
            let t = line.trimmingCharacters(in: .whitespacesAndNewlines)
            var a = in_addr()
            if !t.isEmpty, t.utf8.count <= 15, !t.utf8.contains(0), inet_pton(AF_INET, t, &a) == 1 { return .success(t) }
        }
        return .failure(.parse)
    }

    /// All mutable state lives here and is touched only on the connection queue.
    private final class State {
        var iface: NWInterface?
        var buffer = Data()
        var ready = false
        var failure: EgressFailure?
        var finished = false
    }

    public static func fetch(
        interfaceName: String,
        timeout: TimeInterval = 8.0,
        resolve: Resolver = defaultResolver
    ) -> Result<String, EgressFailure> {
        let ifIndex = if_nametoindex(interfaceName)
        guard ifIndex != 0 else { return .failure(.interface) }
        let addresses = resolve(host, ifIndex).filter { s in var a = in_addr(); return inet_pton(AF_INET, s, &a) == 1 }
        guard let target = addresses.first, let ipv4 = IPv4Address(target) else { return .failure(.dns) }

        let queue = DispatchQueue(label: "nukero.egress-ip")
        let state = State()

        // Find the physical interface object (path updates are delivered on `queue`).
        let monitor = NWPathMonitor()
        let pathSem = DispatchSemaphore(value: 0)
        monitor.pathUpdateHandler = { path in
            if state.iface == nil {
                state.iface = path.availableInterfaces.first { $0.name == interfaceName && $0.index == Int(ifIndex) }
                pathSem.signal()
            }
        }
        monitor.start(queue: queue)
        _ = pathSem.wait(timeout: .now() + 2.0)
        monitor.cancel()
        guard let iface = queue.sync(execute: { state.iface }) else { return .failure(.interface) }

        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_tls_server_name(tls.securityProtocolOptions, host)
        let params = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
        params.requiredInterface = iface
        let conn = NWConnection(host: .ipv4(ipv4), port: 443, using: params)
        let done = DispatchSemaphore(value: 0)

        func finish(_ failure: EgressFailure? = nil) {   // queue-confined
            if state.finished { return }
            state.finished = true
            if let failure { state.failure = failure }
            done.signal()
        }
        func classify(_ error: NWError) -> EgressFailure {
            if case .tls = error { return .tls }
            return state.ready ? .http : .connect
        }
        func receive() {                                  // queue-confined
            conn.receive(minimumIncompleteLength: 1, maximumLength: 2048) { data, _, isComplete, error in
                if let data { state.buffer.append(data) }
                if let error { finish(classify(error)) }
                else if isComplete || state.buffer.count >= maxResponseBytes { finish() }
                else { receive() }
            }
        }
        conn.stateUpdateHandler = { s in
            switch s {
            case .ready:
                state.ready = true
                let req = "GET / HTTP/1.1\r\nHost: \(host)\r\nUser-Agent: nukero\r\nAccept: text/plain\r\nConnection: close\r\n\r\n"
                conn.send(content: Data(req.utf8), completion: .contentProcessed { err in
                    if let err { finish(classify(err)) } else { receive() }
                })
            case .failed(let e), .waiting(let e):
                finish(classify(e))
            case .cancelled:
                finish()
            default:
                break
            }
        }
        conn.start(queue: queue)
        let timedOut = done.wait(timeout: .now() + timeout) == .timedOut

        // Read the outcome on the connection queue, after cancelling, so nothing races the callbacks.
        let (raw, failure, ready) = queue.sync { () -> (Data, EgressFailure?, Bool) in
            conn.cancel()
            return (state.buffer, state.failure, state.ready)
        }
        if let failure { return .failure(failure) }
        if timedOut && raw.isEmpty { return .failure(ready ? .http : .connect) }
        return interpret(String(decoding: raw, as: UTF8.self))
    }
}
