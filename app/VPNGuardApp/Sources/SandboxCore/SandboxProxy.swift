import Foundation
import VPNGuardSchema

/// Active local proxy resolution for sandboxed processes and diagnostics.
/// Matches `resolve_active_proxy()` in `src/vpnguard_core/sandbox.py` 1:1.
public struct ActiveProxyEndpoint: Equatable, Sendable {
    public let host: String
    public let socksPort: Int
    public let httpPort: Int

    public init(
        host: String = VPNGuardConstants.loopbackHost,
        socksPort: Int = VPNGuardConstants.socksPort,
        httpPort: Int = VPNGuardConstants.httpProxyPort
    ) {
        self.host = host
        self.socksPort = socksPort
        self.httpPort = httpPort
    }
}

public enum SandboxProxy {
    /// Resolve active proxy host and ports (strictly dedicated loopback 18088 / 18089).
    public static func resolveActiveProxy() -> ActiveProxyEndpoint {
        ActiveProxyEndpoint(
            host: VPNGuardConstants.loopbackHost,
            socksPort: VPNGuardConstants.socksPort,
            httpPort: VPNGuardConstants.httpProxyPort
        )
    }
}
