@_exported import CoreRuntime
@_exported import VPNGuardSchema

/// Compatibility alias so existing callers (`SysNetCLI`, `VPNGuardNetWatch`) use `BoundedProcess`
/// instead of `Foundation.Process`.
public typealias ProcessCommandRunner = BoundedProcess
