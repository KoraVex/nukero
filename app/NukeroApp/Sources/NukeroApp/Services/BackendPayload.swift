import Foundation

/// Shared by the dashboard, sync banner and release archive checks.
/// The build marker identifies a source revision. Code signing authenticates the files.
enum BackendPayload {
    static let binaries = [
        "libexec/nukero-cli", "libexec/nukero-probe", "libexec/nukero-netwatch",
        "libexec/nukero-exec", "libexec/nukero-gid890-exec", "libexec/nukero-awg",
        "third_party/xray", "third_party/sing-box"
    ]
    static let executables = binaries + [
        "install.sh", "uninstall.sh", "src/browser/nukero-browser", "src/pf/nukero-pf-boot.sh"
    ]
    static let required = executables + [
        "backend.sha256", "scripts/backend-common.sh", "src/xray/xray.json.example",
        "src/rules.json", "src/servers.example.json", "src/pf/nukero.pf.conf",
        "src/pf/nukero-captive.pf.conf", "third_party/rulesets/geosite-ru.srs",
        "third_party/rulesets/geoip-ru.srs", "third_party/rulesets/geosite-category-ads-all.srs"
    ] + ["pf", "netwatch", "awg", "xray", "singbox"].map { "src/\($0)/com.nukero.\($0).plist" }

    static func invalidComponent(resources: URL?) -> String? {
        guard let resources else { return "backend" }
        let fm = FileManager.default
        let root = resources.appendingPathComponent("backend")
        func attributes(_ url: URL) -> [FileAttributeKey: Any]? {
            try? fm.attributesOfItem(atPath: url.path)
        }
        guard attributes(resources)?[.type] as? FileAttributeType == .typeDirectory,
              attributes(root)?[.type] as? FileAttributeType == .typeDirectory else { return "backend" }
        for path in required {
            let file = root.appendingPathComponent(path)
            var parent = file.deletingLastPathComponent()
            while parent.path != root.path {
                guard parent.path.hasPrefix(root.path + "/"),
                      attributes(parent)?[.type] as? FileAttributeType == .typeDirectory else { return path }
                parent.deleteLastPathComponent()
            }
            guard let attrs = attributes(file), attrs[.type] as? FileAttributeType == .typeRegular,
                  let size = attrs[.size] as? Int, size > 0,
                  let mode = attrs[.posixPermissions] as? Int, mode & 0o6022 == 0,
                  fm.isReadableFile(atPath: file.path) else { return path }
            if executables.contains(path), !fm.isExecutableFile(atPath: file.path) { return path }
            if path == "backend.sha256" {
                guard (64...65).contains(size), let marker = try? String(contentsOf: file, encoding: .ascii),
                      marker.range(of: #"\A[0-9a-fA-F]{64}\n?\z"#, options: .regularExpression) != nil
                else { return path }
            }
        }
        return nil
    }
}
