import XCTest
@testable import NukeroApp

extension NukeroAppTests {
    func testDownloadProgressIsThrottledMonotonicAndAlwaysReachesComplete() {
        let throttle = DownloadProgressThrottle()
        let total: Int64 = 41_000_000
        var reported: [Double] = []
        var written: Int64 = 0
        while written < total {
            written = min(total, written + 16_384)
            if let f = throttle.fraction(written: written, expected: total) { reported.append(f) }
        }
        XCTAssertLessThanOrEqual(reported.count, Int(1 / DownloadProgressThrottle.minimumStep) + 1)
        XCTAssertEqual(reported, reported.sorted())
        XCTAssertEqual(reported.last, 1.0)
        XCTAssertNil(throttle.fraction(written: total, expected: total))
        XCTAssertNil(throttle.fraction(written: 10, expected: 0))
    }

    func testResumableDownloaderStallDetection() {
        let t0 = Date(timeIntervalSince1970: 1_000)
        XCTAssertFalse(ResumableDownloader.isStalled(lastActivity: t0, now: t0.addingTimeInterval(14.9), timeout: 15))
        XCTAssertTrue(ResumableDownloader.isStalled(lastActivity: t0, now: t0.addingTimeInterval(15.1), timeout: 15))
        // The default policy restarts a silent attempt well before URLSession's own 60 s idle timeout.
        XCTAssertLessThan(ResumableDownloader.Policy().stallTimeout, 60)
        XCTAssertGreaterThan(ResumableDownloader.Policy().maxAttempts, 1)
    }

    func testResumableDownloaderRetriesOnlyTransientNetworkErrors() {
        XCTAssertTrue(ResumableDownloader.isRetryable(URLError(.timedOut)))
        XCTAssertTrue(ResumableDownloader.isRetryable(URLError(.networkConnectionLost)))
        XCTAssertFalse(ResumableDownloader.isRetryable(URLError(.cancelled)))
        XCTAssertFalse(ResumableDownloader.isRetryable(URLError(.badServerResponse)))
        XCTAssertFalse(ResumableDownloader.isRetryable(CancellationError()))
    }

    /// A local server freezes the first response mid-body (connection open, no bytes) — what a frozen
    /// tunnel flow looks like. The downloader must detect the stall and finish via a Range request.
    func testResumableDownloaderResumesAfterMidBodyStall() async throws {
        let python = "/usr/bin/python3"
        guard FileManager.default.isExecutableFile(atPath: python) else { throw XCTSkip("python3 not available") }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vg-resume-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let server = dir.appendingPathComponent("server.py")
        try Self.stallingServerScript.write(to: server, atomically: true, encoding: .utf8)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: python)
        process.arguments = ["-I", server.path]
        let out = Pipe()
        process.standardOutput = out
        try process.run()
        defer { process.terminate() }
        guard let portLine = String(data: out.fileHandleForReading.availableData, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              let port = Int(portLine) else {
            return XCTFail("server did not report its port")
        }

        let lock = NSLock()
        var retries: [Int] = []
        let downloader = ResumableDownloader(
            policy: .init(stallTimeout: 1.5, maxAttempts: 3, totalTimeout: 60, checkInterval: 0.25),
            onProgress: { _ in },
            onRetry: { attempt, _ in lock.lock(); retries.append(attempt); lock.unlock() }
        )
        let started = Date()
        let (file, response) = try await downloader.download(from: URL(string: "http://127.0.0.1:\(port)/blob")!)
        defer { try? FileManager.default.removeItem(at: file) }
        // The frozen response stays open for 30 s: finishing quickly proves the watchdog, not a reset, resumed it.
        XCTAssertLessThan(Date().timeIntervalSince(started), 10)
        let data = try Data(contentsOf: file)
        XCTAssertEqual(response.statusCode, 206, "second attempt must resume with Range, not restart")
        XCTAssertEqual(data.count, Self.stallBlobSize)
        XCTAssertEqual(data, Data((0..<Self.stallBlobSize).map { UInt8($0 % 251) }))
        let recordedRetries = lock.withLock { retries }
        XCTAssertEqual(recordedRetries, [2])
    }

    private static let stallBlobSize = 4 * 1024 * 1024

    private static let stallingServerScript = """
    import http.server, socketserver, sys, threading, time
    SIZE = 4 * 1024 * 1024
    BLOB = bytes(i % 251 for i in range(SIZE))
    state = {"first": True}
    class H(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"
        def log_message(self, *a): pass
        def do_GET(self):
            rng = self.headers.get("Range")
            start = int(rng.split("=")[1].split("-")[0]) if rng else 0
            body = BLOB[start:]
            self.send_response(206 if rng else 200)
            self.send_header("Accept-Ranges", "bytes")
            self.send_header("ETag", '"vg-test"')
            self.send_header("Last-Modified", "Sat, 12 Dec 2026 10:00:00 GMT")
            self.send_header("Content-Type", "application/octet-stream")
            self.send_header("Content-Length", str(len(body)))
            if rng:
                self.send_header("Content-Range", "bytes %d-%d/%d" % (start, SIZE - 1, SIZE))
            self.end_headers()
            if state["first"]:
                state["first"] = False
                self.wfile.write(body[:1024 * 1024]); self.wfile.flush()
                time.sleep(30)  # frozen flow: connection stays open, no bytes
                return
            self.wfile.write(body)
    class S(socketserver.ThreadingMixIn, http.server.HTTPServer):
        daemon_threads = True
    srv = S(("127.0.0.1", 0), H)
    print(srv.server_address[1], flush=True)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    time.sleep(120)
    """
}
