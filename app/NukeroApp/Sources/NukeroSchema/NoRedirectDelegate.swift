import Foundation

/// Health probes (`generate_204`) must see the first response: a `302 → 204` chain is a captive portal
/// or middlebox, not a working tunnel. Refusing the redirect delivers the 3xx itself to the caller.
public final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    public static let shared = NoRedirectDelegate()

    public func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}
