import Foundation

/// Active transport mechanism used by `NukeroApp` to invoke privileged backend operations (ADR 0004).
public enum PrivilegedBackendTransportKind: String, Equatable, Sendable {
    /// Ad-hoc / sudoers transport: `/usr/bin/sudo -n /usr/local/bin/nukero …`.
    case sudoCLI
    /// Future Developer ID + `SMAppService` privileged XPC daemon transport.
    case xpcHelper
}

/// Transport boundary between the unprivileged GUI (`NukeroApp`) and the privileged backend.
///
/// Keeping all privileged calls behind this protocol isolates `NukeroService` and view models
/// from the elevation mechanism: today `SudoCLIExecutor` implements `.sudoCLI`, and a future
/// `XPCBackendTransport` can plug in without modifying service or UI code.
public protocol PrivilegedBackendTransport: Sendable {
    var transportKind: PrivilegedBackendTransportKind { get }

    func execute(
        arguments: [String],
        stdinData: Data?,
        timeout: TimeInterval
    ) async -> CLIResult
}

public extension PrivilegedBackendTransport {
    var transportKind: PrivilegedBackendTransportKind { .sudoCLI }

    func execute(
        arguments: [String],
        stdinData: Data? = nil,
        timeout: TimeInterval = 25.0
    ) async -> CLIResult {
        await execute(arguments: arguments, stdinData: stdinData, timeout: timeout)
    }
}

/// Backward-compatible alias preserved for existing unit tests and call sites.
public typealias CLIExecuting = PrivilegedBackendTransport

/// Explicit transport name for the `sudo -n /usr/local/bin/nukero` executor (ADR 0004).
public typealias SudoCLIExecutor = CLIExecutor

/// Selects the active privileged transport for `NukeroService`.
public enum PrivilegedBackendTransportFactory {
    public static func makeDefault() -> any PrivilegedBackendTransport {
        SudoCLIExecutor.shared
    }
}
