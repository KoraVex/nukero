@_exported import CoreRuntime
@_exported import NukeroSchema

/// Compatibility alias so existing callers (`SysNetCLI`, `NukeroNetWatch`) use `BoundedProcess`
/// instead of `Foundation.Process`.
public typealias ProcessCommandRunner = BoundedProcess
