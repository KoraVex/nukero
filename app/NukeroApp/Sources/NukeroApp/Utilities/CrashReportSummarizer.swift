import Foundation

/// Turns a macOS `.ips` crash report into a `CrashSummary` (ADR 0009).
/// Reads only the header and the exception/faulting-thread fields; everything that could name the
/// user, the Mac or a path (`procPath`, `parentProc`, `asi`, `usedImages[].path`, file names) is ignored.
public enum CrashReportSummarizer {
    /// Processes whose crashes belong to Nukero. Closed list: anything else is never read.
    public static let ownedProcesses: Set<String> = [
        "NukeroApp", "nukero", "nukero-netwatch", "nukero-probe", "nukero-awg",
        "nukero-xray", "nukero-exec", "nukero-gid890-exec", "nukero-singbox", "sing-box"
    ]

    /// `bug_type` 309 is a crash report; hangs, resource and simulated reports are skipped.
    private static let crashBugType = "309"

    /// Cheap pre-check on the file name before opening it.
    public static func mayBeOwned(fileName: String) -> Bool {
        guard fileName.hasSuffix(".ips") else { return false }
        return ownedProcesses.contains { fileName.hasPrefix($0 + "-") || fileName.hasPrefix($0 + "_") }
    }

    public static func summarize(_ data: Data) -> CrashSummary? {
        guard let text = String(data: data, encoding: .utf8),
              let newline = text.firstIndex(of: "\n") else { return nil }
        let headerText = String(text[..<newline])
        let bodyText = String(text[text.index(after: newline)...])
        guard let header = jsonObject(headerText) else { return nil }

        let process = (header["app_name"] as? String) ?? (header["name"] as? String) ?? ""
        guard ownedProcesses.contains(process),
              (header["bug_type"] as? String) == crashBugType,
              (header["is_simulated"] as? Int ?? 0) == 0 else { return nil }

        let version = (header["app_version"] as? String).map { clip($0, 40) } ?? ""
        let crashedAt = (header["timestamp"] as? String).map { clip($0, 40) } ?? ""

        let body = jsonObject(bodyText) ?? [:]
        var exceptionParts: [String] = []
        if let exception = body["exception"] as? [String: Any] {
            for key in ["type", "signal", "subtype"] {
                if let value = exception[key] as? String, !value.isEmpty { exceptionParts.append(clip(value, 80)) }
            }
        }
        if let termination = body["termination"] as? [String: Any],
           let indicator = termination["indicator"] as? String, !indicator.isEmpty {
            exceptionParts.append(clip(indicator, 120))
        }

        var frames: [String] = []
        let imageNames: [String] = (body["usedImages"] as? [[String: Any]] ?? []).map { ($0["name"] as? String) ?? "?" }
        if let threads = body["threads"] as? [[String: Any]] {
            // Only a thread the report names as faulting (or marks `triggered`) is sent; with neither, no
            // stack at all rather than an arbitrary first thread presented as the crash.
            let faultingIndex = body["faultingThread"] as? Int ?? threads.firstIndex { ($0["triggered"] as? Bool) == true }
            if let faulting = faultingIndex, threads.indices.contains(faulting),
               let rawFrames = threads[faulting]["frames"] as? [[String: Any]] {
                for frame in rawFrames.prefix(FeedbackLimits.crashFramesMax) {
                    let imageIndex = frame["imageIndex"] as? Int ?? -1
                    let image = imageNames.indices.contains(imageIndex) ? imageNames[imageIndex] : "?"
                    let symbol = (frame["symbol"] as? String) ?? "0x\(String(frame["imageOffset"] as? Int ?? 0, radix: 16))"
                    frames.append(FeedbackText.sanitize("\(clip(image, 80)) \(clip(symbol, 200))", max: 300))
                }
            }
        }

        return CrashSummary(
            process: process,
            version: version,
            crashedAt: crashedAt,
            exception: FeedbackText.sanitize(exceptionParts.joined(separator: " · "), max: 300),
            frames: frames
        )
    }

    private static func jsonObject(_ text: String) -> [String: Any]? {
        guard let data = text.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private static func clip(_ value: String, _ max: Int) -> String {
        value.count > max ? String(value.prefix(max)) : value
    }
}
