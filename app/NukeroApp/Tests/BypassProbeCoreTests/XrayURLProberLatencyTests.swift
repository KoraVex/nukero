import Darwin
import Foundation
import XCTest
@testable import BypassProbeCore

/// A loopback HTTP proxy that answers absolute-form `http://` requests with keep-alive, so the
/// unified-delay probe can be checked without Xray or a network.
private final class FakeKeepAliveProxy {
    enum Behavior {
        /// Answer every request with `status`; the first request on each connection waits `coldDelay`.
        case answer(status: Int, coldDelay: TimeInterval)
        /// Leave the first connection silent (a lost cold attempt), then answer like `.answer`.
        case dropFirstConnection(status: Int, coldDelay: TimeInterval)
    }

    let port: Int
    private let listenFd: Int32
    private let behavior: Behavior
    private let lock = NSLock()
    private var connections = 0
    private var requests = 0
    private var openFds: [Int32] = []

    var connectionCount: Int { lock.lock(); defer { lock.unlock() }; return connections }
    var requestCount: Int { lock.lock(); defer { lock.unlock() }; return requests }

    init(behavior: Behavior) throws {
        self.behavior = behavior
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw NSError(domain: "fake-proxy", code: 1) }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0, listen(fd, 16) == 0 else {
            close(fd)
            throw NSError(domain: "fake-proxy", code: 2)
        }
        var out = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &out) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
        }
        listenFd = fd
        port = Int(UInt16(bigEndian: out.sin_port))
        Thread.detachNewThread { [weak self] in self?.acceptLoop() }
    }

    private var stopped = false

    func stop() {
        lock.lock()
        stopped = true
        shutdown(listenFd, SHUT_RDWR)
        close(listenFd)
        for fd in openFds { shutdown(fd, SHUT_RDWR) }
        lock.unlock()
    }

    private func acceptLoop() {
        while !lock.withLock({ stopped }) {
            let client = accept(listenFd, nil, nil)
            guard client >= 0 else { return }
            var one: Int32 = 1
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            lock.lock()
            if stopped { lock.unlock(); close(client); return }
            connections += 1
            let index = connections
            openFds.append(client)
            lock.unlock()
            Thread.detachNewThread { [self] in serve(client, connectionIndex: index) }
        }
    }

    private func serve(_ fd: Int32, connectionIndex: Int) {
        defer {
            lock.withLock { openFds.removeAll { $0 == fd } }
            close(fd)
        }
        let status: Int
        let coldDelay: TimeInterval
        switch behavior {
        case .answer(let s, let d):
            status = s; coldDelay = d
        case .dropFirstConnection(let s, let d):
            if connectionIndex == 1 {
                var sink = [UInt8](repeating: 0, count: 4096)
                while read(fd, &sink, sink.count) > 0 {}
                return
            }
            status = s; coldDelay = d
        }
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        var served = 0
        while true {
            while buffer.range(of: Data("\r\n\r\n".utf8)) == nil {
                let n = read(fd, &chunk, chunk.count)
                guard n > 0 else { return }
                buffer.append(contentsOf: chunk[0..<n])
            }
            if let end = buffer.range(of: Data("\r\n\r\n".utf8)) {
                buffer.removeSubrange(buffer.startIndex..<end.upperBound)
            }
            lock.lock(); requests += 1; lock.unlock()
            if served == 0, coldDelay > 0 {
                Thread.sleep(forTimeInterval: coldDelay)
            }
            served += 1
            let reason = status == 204 ? "No Content" : "OK"
            let response = "HTTP/1.1 \(status) \(reason)\r\nContent-Length: 0\r\nConnection: keep-alive\r\n\r\n"
            let bytes = Array(response.utf8)
            guard write(fd, bytes, bytes.count) == bytes.count else { return }
        }
    }
}

final class XrayURLProberLatencyTests: XCTestCase {
    private let probeURL = "http://probe.test/generate_204"

    func testLatencyIsTheWarmRequestOverTheSameConnection() throws {
        let proxy = try FakeKeepAliveProxy(behavior: .answer(status: 204, coldDelay: 0.6))
        defer { proxy.stop() }
        let result = XrayURLProber.probeLocalHTTPProxy(port: proxy.port, probeURL: probeURL, timeout: 3)
        XCTAssertNil(result.error)
        let ms = try XCTUnwrap(result.latencyMs)
        XCTAssertLessThan(ms, 400, "the cold handshake time (≥600 ms here) is not the reported latency")
        XCTAssertEqual(proxy.requestCount, 2)
        XCTAssertEqual(proxy.connectionCount, 1, "the warm request reuses the cold connection")
    }

    func testGenerate204AcceptsOnly204() throws {
        let proxy = try FakeKeepAliveProxy(behavior: .answer(status: 200, coldDelay: 0))
        defer { proxy.stop() }
        let result = XrayURLProber.probeLocalHTTPProxy(port: proxy.port, probeURL: probeURL, timeout: 2)
        XCTAssertNil(result.latencyMs)
        XCTAssertEqual(result.error, "http_200")
        XCTAssertEqual(proxy.connectionCount, 1, "an HTTP answer is not retried")
    }

    func testOneLostColdAttemptIsRetried() throws {
        let proxy = try FakeKeepAliveProxy(behavior: .dropFirstConnection(status: 204, coldDelay: 0))
        defer { proxy.stop() }
        let result = XrayURLProber.probeLocalHTTPProxy(port: proxy.port, probeURL: probeURL, timeout: 1)
        XCTAssertNil(result.error)
        XCTAssertNotNil(result.latencyMs)
        XCTAssertEqual(proxy.connectionCount, 2)
    }

    func testStatusRules() {
        let gen = URL(string: "https://www.gstatic.com/generate_204")!
        XCTAssertTrue(XrayURLProber.isSuccessfulProbeStatus(204, url: gen))
        XCTAssertFalse(XrayURLProber.isSuccessfulProbeStatus(200, url: gen))
        XCTAssertFalse(XrayURLProber.isSuccessfulProbeStatus(302, url: gen))
        let other = URL(string: "https://example.com/health")!
        XCTAssertTrue(XrayURLProber.isSuccessfulProbeStatus(200, url: other))
        XCTAssertFalse(XrayURLProber.isSuccessfulProbeStatus(302, url: other))
    }

    func testWorkerBudgetCoversRetryAndWarmRequest() {
        let budget = XrayURLProber.worstCaseProbeDuration(timeout: 4)
        XCTAssertGreaterThanOrEqual(budget, 2 * 4 + XrayURLProber.warmProbeTimeout)
        XCTAssertLessThan(XrayURLProber.startupWaitTimeout + budget + 4, 35,
                          "one batch still fits the app's 35 s `server ping` timeout")
    }
}
