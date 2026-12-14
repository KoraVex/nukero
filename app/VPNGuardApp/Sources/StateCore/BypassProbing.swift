@_exported import BypassProbeCore
import Darwin
import Foundation

/// Stage 0 compatibility fallback prober; production callers use `BypassProbeClient` from `BypassProbeCore`.
public struct FallbackBypassProber: BypassProbing, Sendable {
    public init() {}

    public func resolveHostIPv4(_ host: String) -> [String] {
        BypassProbeClient().resolveHostIPv4(host)
    }

    public func physicalDefaultInterface() -> String? {
        nil
    }
}
