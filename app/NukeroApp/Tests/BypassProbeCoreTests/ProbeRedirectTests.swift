import BypassProbeCore
import Darwin
import Foundation
import NukeroSchema
import XCTest

/// Minimal loopback HTTP server (also usable as an HTTP "proxy": it answers by request path).
private final class TinyHTTPServer: @unchecked Sendable {
    let port: Int
    private let fd: Int32

    init() throws {
        let sfd = socket(AF_INET, SOCK_STREAM, 0)
        var yes: Int32 = 1
        setsockopt(sfd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = 0
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(sfd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0, listen(sfd, 16) == 0 else {
            close(sfd)
            throw NSError(domain: "tiny", code: 1)
        }
        var out = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &out) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(sfd, $0, &len) } }
        fd = sfd
        port = Int(UInt16(bigEndian: out.sin_port))
        Thread.detachNewThread { [self] in loop() }
    }

    private let lock = NSLock()
    private var stopped = false

    func stop() {
        lock.withLock { stopped = true }
        shutdown(fd, SHUT_RDWR)
        close(fd)
    }

    private func loop() {
        while !lock.withLock({ stopped }) {
            let c = accept(fd, nil, nil)
            if c < 0 { return }
            var one: Int32 = 1
            setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            Thread.detachNewThread { [self] in handle(c) }
        }
    }

    private func handle(_ c: Int32) {
        defer { close(c) }
        var buf = [UInt8](repeating: 0, count: 4096)
        let n = read(c, &buf, buf.count)
        guard n > 0 else { return }
        let line = String(decoding: buf[0..<n], as: UTF8.self).components(separatedBy: "\r\n").first ?? ""
        let target = line.split(separator: " ").dropFirst().first.map(String.init) ?? ""
        let path = URL(string: target)?.path ?? target
        var resp: String
        switch path {
        case "/generate_204": resp = "HTTP/1.1 204 No Content\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        case "/ok200/generate_204": resp = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok"
        case "/redir/generate_204":
            resp = "HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:\(port)/generate_204\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        case "/slow/generate_204":
            Thread.sleep(forTimeInterval: 4)
            resp = "HTTP/1.1 204 No Content\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        default: resp = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        }
        _ = resp.withCString { write(c, $0, strlen($0)) }
    }
}

final class ProbeRedirectTests: XCTestCase {
    private func probe(_ path: String, server: TinyHTTPServer, timeout: TimeInterval = 1.5) -> (latencyMs: Int?, error: String?) {
        XrayURLProber.probeLocalHTTPProxy(port: server.port, probeURL: "http://127.0.0.1:\(server.port)\(path)", timeout: timeout)
    }

    func testXrayURLProberAcceptsOnly204AndNeverFollowsRedirects() throws {
        let server = try TinyHTTPServer()
        defer { server.stop() }
        XCTAssertNotNil(probe("/generate_204", server: server).latencyMs, "plain 204 is ok")
        let r200 = probe("/ok200/generate_204", server: server)
        XCTAssertNil(r200.latencyMs); XCTAssertEqual(r200.error, "http_200")
        let r302 = probe("/redir/generate_204", server: server)
        XCTAssertNil(r302.latencyMs, "302 -> 204 must not count as a working tunnel")
        XCTAssertEqual(r302.error, "http_302")
        let slow = probe("/slow/generate_204", server: server, timeout: 1.0)
        XCTAssertNil(slow.latencyMs); XCTAssertEqual(slow.error, "timeout")
    }

    func testNoRedirectDelegateDeliversTheRedirectResponseItself() async throws {
        let server = try TinyHTTPServer()
        defer { server.stop() }
        let session = URLSession(configuration: .ephemeral, delegate: NoRedirectDelegate.shared, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (_, resp) = try await session.data(from: URL(string: "http://127.0.0.1:\(server.port)/redir/generate_204")!)
        XCTAssertEqual((resp as? HTTPURLResponse)?.statusCode, 302)
        let (_, ok) = try await session.data(from: URL(string: "http://127.0.0.1:\(server.port)/generate_204")!)
        XCTAssertEqual((ok as? HTTPURLResponse)?.statusCode, 204)
    }

    /// Every tunnel-health session in the product must refuse redirects.
    func testAllTunnelProbeSessionsUseTheNoRedirectDelegate() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources")
        for rel in ["NukeroNetWatch/main.swift", "NukeroApp/Services/NukeroService.swift", "BypassProbeCore/XrayURLProber.swift"] {
            let text = try String(contentsOf: sources.appendingPathComponent(rel), encoding: .utf8)
            let creations = text.components(separatedBy: "URLSession(configuration:").dropFirst()
            XCTAssertFalse(creations.isEmpty, rel)
            for tail in creations {
                let head = tail.prefix(120)
                XCTAssertTrue(head.contains("delegate: NoRedirectDelegate.shared"), "\(rel): URLSession without NoRedirectDelegate: \(head)")
            }
        }
    }
}
