import Foundation
import NukeroSchema

/// Active local proxy resolution for sandboxed processes and diagnostics.
public struct ActiveProxyEndpoint: Equatable, Sendable {
    public let host: String
    public let socksPort: Int
    public let httpPort: Int

    public init(
        host: String = NukeroConstants.loopbackHost,
        socksPort: Int = NukeroConstants.socksPort,
        httpPort: Int = NukeroConstants.httpProxyPort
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
            host: NukeroConstants.loopbackHost,
            socksPort: NukeroConstants.socksPort,
            httpPort: NukeroConstants.httpProxyPort
        )
    }
}
