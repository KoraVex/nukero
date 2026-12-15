import Darwin
import Foundation

/// Direct TCP/HTTP probe to `captive.apple.com/hotspot-detect.html` without proxies or redirects.
///
/// Uses raw POSIX sockets with `SO_NOSIGPIPE` and non-blocking `connect`/`poll` so it never inherits
/// system proxy settings or hangs on captive-portal blackholes.
public enum CaptivePortalProbe {
    public static let defaultHost = "captive.apple.com"
    public static let defaultPort = 80
    public static let maxResponseBytes = 4096

    /// Pure parser for raw HTTP/1.x response bytes: True ONLY on HTTP 200 with `<BODY>Success</BODY>` or `<TITLE>Success</TITLE>`.
    public static func parseHTTPResponse(_ raw: String) -> Bool {
        let separator = raw.contains("\r\n\r\n") ? "\r\n\r\n" : "\n\n"
        guard let range = raw.range(of: separator) else { return false }
        let headerPart = raw[..<range.lowerBound]
        let bodyPart = raw[range.upperBound...]

        guard let statusLine = headerPart.split(whereSeparator: { $0 == "\r" || $0 == "\n" }).first else {
            return false
        }
        let tokens = statusLine.split(whereSeparator: \.isWhitespace)
        guard tokens.count >= 2, tokens[0].hasPrefix("HTTP/"), tokens[1] == "200" else {
            return false
        }
        return bodyPart.contains("<BODY>Success</BODY>") || bodyPart.contains("<TITLE>Success</TITLE>")
    }

    public static func checkSuccess(
        host: String = defaultHost,
        port: Int = defaultPort,
        timeout: TimeInterval = 2.5
    ) -> Bool {
        guard (1...65535).contains(port) else { return false }

        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &res) == 0, let first = res else {
            return false
        }
        defer { freeaddrinfo(first) }

        let deadline = Date().timeIntervalSinceReferenceDate + max(0.2, timeout)

        var cursor: UnsafeMutablePointer<addrinfo>? = first
        while let current = cursor {
            let remaining = deadline - Date().timeIntervalSinceReferenceDate
            if remaining <= 0 { break }

            if let response = performSingleRequest(
                addr: current.pointee,
                hostHeader: host,
                deadline: deadline
            ) {
                return parseHTTPResponse(response)
            }
            cursor = current.pointee.ai_next
        }
        return false
    }

    private static func performSingleRequest(
        addr: addrinfo,
        hostHeader: String,
        deadline: TimeInterval
    ) -> String? {
        let sock = socket(addr.ai_family, addr.ai_socktype, addr.ai_protocol)
        guard sock >= 0 else { return nil }
        defer { close(sock) }

        var noSigPipe: Int32 = 1
        _ = setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        let flags = fcntl(sock, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(sock, F_SETFL, flags | O_NONBLOCK)
        }

        let rc = connect(sock, addr.ai_addr, addr.ai_addrlen)
        if rc != 0 {
            guard errno == EINPROGRESS else { return nil }
            let remMs = remainingMillis(until: deadline)
            guard remMs > 0 else { return nil }
            var pfd = pollfd(fd: sock, events: Int16(POLLOUT), revents: 0)
            guard poll(&pfd, 1, remMs) > 0 else { return nil }
            var soErr: Int32 = 0
            var len = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(sock, SOL_SOCKET, SO_ERROR, &soErr, &len) == 0, soErr == 0 else {
                return nil
            }
        }

        let request =
            "GET /hotspot-detect.html HTTP/1.1\r\n" +
            "Host: \(hostHeader)\r\n" +
            "Cache-Control: no-cache\r\n" +
            "Pragma: no-cache\r\n" +
            "Connection: close\r\n" +
            "User-Agent: CaptiveNetworkSupport/1.0 wispr\r\n" +
            "\r\n"
        let reqBytes = Array(request.utf8)
        var sent = 0
        while sent < reqBytes.count {
            let remMs = remainingMillis(until: deadline)
            guard remMs > 0 else { return nil }
            var pfd = pollfd(fd: sock, events: Int16(POLLOUT), revents: 0)
            guard poll(&pfd, 1, remMs) > 0 else { return nil }
            let n = reqBytes.withUnsafeBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.send(sock, base.advanced(by: sent), reqBytes.count - sent, 0)
            }
            if n > 0 {
                sent += n
            } else if n < 0 && (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) {
                continue
            } else {
                return nil
            }
        }

        var responseData = Data()
        var buf = [UInt8](repeating: 0, count: 1024)
        while responseData.count < maxResponseBytes {
            let remMs = remainingMillis(until: deadline)
            if remMs <= 0 { break }
            var pfd = pollfd(fd: sock, events: Int16(POLLIN), revents: 0)
            let ready = poll(&pfd, 1, remMs)
            if ready <= 0 { break }
            let toRead = min(buf.count, maxResponseBytes - responseData.count)
            let n = buf.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.recv(sock, base, toRead, 0)
            }
            if n > 0 {
                responseData.append(contentsOf: buf[0..<n])
            } else if n == 0 {
                break
            } else if errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK {
                continue
            } else {
                break
            }
        }

        guard !responseData.isEmpty else { return nil }
        return String(decoding: responseData, as: UTF8.self)
    }

    private static func remainingMillis(until deadline: TimeInterval) -> Int32 {
        let rem = deadline - Date().timeIntervalSinceReferenceDate
        if rem <= 0 { return 0 }
        return Int32(min(rem * 1000.0, Double(Int32.max)))
    }
}
