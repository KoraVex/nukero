import Foundation

/// Errors raised by `ServerCore` parsers, builders, store, and activation.
/// Messages name keys/fields/reasons and never quote secret values.
public enum ServerCoreError: Error, Equatable, CustomStringConvertible {
    case message(String)

    public var description: String {
        switch self {
        case .message(let text):
            return text
        }
    }
}
