import Foundation
import NukeroSchema

/// «Проверить текущее соединение»: one HTTPS `generate_204` request through the running upstream
/// engine's local HTTP proxy (`127.0.0.1:18089`, Xray or AmneziaWG — both listen there), measured
/// the way `server ping` measures the active server: a cold request proves the whole path, the
/// reported delay is a second request over the same connection (one round trip through the
/// tunnel). No ICMP, no root: the proxy is loopback-only and PF passes `lo0` for the console user.
enum ConnectionCheck {
    static let proxyPort = 18089

    enum Outcome: Equatable {
        case ok(latencyMs: Int)
        case timeout
        case proxyUnreachable
        /// The probe host answered something other than 204 (captive portal or interception).
        case unexpectedStatus(Int)

        var isSuccess: Bool {
            if case .ok = self { return true }
            return false
        }
    }

    static func run(settings: PingSettings = PingPreferences.stored()) async -> Outcome {
        guard let url = URL(string: settings.target.url) else { return .proxyUnreachable }
        let timeout = TimeInterval(settings.timeoutSec)
        let session = URLSession(configuration: configuration(timeout: timeout), delegate: NoRedirectDelegate.shared, delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        let cold = await request(session: session, url: url, timeout: timeout)
        guard case .ok(let coldMs) = cold else { return cold }
        let warm = await request(session: session, url: url, timeout: min(timeout, PingSettings.warmProbeTimeout))
        if case .ok = warm { return warm }
        return .ok(latencyMs: coldMs)
    }

    static func configuration(timeout: TimeInterval) -> URLSessionConfiguration {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = timeout
        cfg.timeoutIntervalForResource = timeout
        cfg.httpShouldSetCookies = false
        cfg.httpCookieAcceptPolicy = .never
        cfg.urlCache = nil
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.httpMaximumConnectionsPerHost = 1
        cfg.connectionProxyDictionary = [
            kCFNetworkProxiesHTTPEnable as String: true,
            kCFNetworkProxiesHTTPProxy as String: "127.0.0.1",
            kCFNetworkProxiesHTTPPort as String: proxyPort,
            kCFNetworkProxiesHTTPSEnable as String: true,
            kCFNetworkProxiesHTTPSProxy as String: "127.0.0.1",
            kCFNetworkProxiesHTTPSPort as String: proxyPort,
        ]
        return cfg
    }

    private static func request(session: URLSession, url: URL, timeout: TimeInterval) async -> Outcome {
        var req = URLRequest(url: url)
        req.timeoutInterval = timeout
        let started = ContinuousClock.now
        do {
            let (_, response) = try await session.data(for: req)
            let elapsed = ContinuousClock.now - started
            let ms = max(1, Int((Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15).rounded()))
            guard let http = response as? HTTPURLResponse else { return .proxyUnreachable }
            return http.statusCode == 204 ? .ok(latencyMs: ms) : .unexpectedStatus(http.statusCode)
        } catch let error as URLError where error.code == .timedOut {
            return .timeout
        } catch {
            return .proxyUnreachable
        }
    }
}
