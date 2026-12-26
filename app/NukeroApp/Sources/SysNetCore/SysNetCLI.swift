import Foundation

/// `nukero-netwatch sysnet …`: manual one-shot entry (root). Nukero itself calls `SystemDNS` and `PFEgress` in process (ADR 0003).
///
///     sysnet dns sync    --managed <ip> --backup <path>
///     sysnet dns restore --managed <ip> --backup <path>
///     sysnet dns flush
///     sysnet pf-egress write --port <n> --file <path> --ip <a> [--ip <b> …] [--load]
///
/// Prints one JSON line `{"ok": Bool, "message": String}`; exit 0 on success, 1 on failure,
/// 2 on a usage error. Messages never carry secrets (only service names, IPs and paths).
public enum SysNetCLI {
    public static func main(_ args: [String], runner: CommandRunner = ProcessCommandRunner()) -> (code: Int32, output: String) {
        guard args.count >= 2 else { return usage("expected: dns sync|restore|flush, pf-egress write") }
        let options: Options
        do {
            options = try Options.parse(Array(args.dropFirst(2)))
        } catch {
            return usage("\(error)")
        }
        switch (args[0], args[1]) {
        case ("dns", "sync"), ("dns", "restore"):
            guard let managed = options.single("managed"), PFEgress.isIPAddress(managed),
                  let backup = options.single("backup"), backup.hasPrefix("/") else {
                return usage("dns \(args[1]) needs --managed <ip> and an absolute --backup path")
            }
            let dns = SystemDNS(runner: runner, managedServer: managed, backupPath: backup)
            let outcome = args[1] == "sync" ? dns.sync() : dns.restore()
            return result(outcome.ok, outcome.message)
        case ("dns", "flush"):
            SystemDNS(runner: runner, managedServer: "", backupPath: "").flushCache()
            return result(true, "Flushed DNS cache")
        case ("pf-egress", "write"):
            guard let port = options.single("port"), let file = options.single("file"), file.hasPrefix("/") else {
                return usage("pf-egress write needs --port and an absolute --file path")
            }
            let outcome = PFEgress.apply(ips: options.all("ip"), port: port, file: file, load: options.flag("load"), runner: runner)
            return result(outcome.ok, outcome.message)
        default:
            return usage("unknown command: \(args[0]) \(args[1])")
        }
    }

    static func result(_ ok: Bool, _ message: String) -> (code: Int32, output: String) {
        (ok ? 0 : 1, json(ok: ok, message: message))
    }

    static func usage(_ message: String) -> (code: Int32, output: String) {
        (2, json(ok: false, message: "usage: \(message)"))
    }

    static func json(ok: Bool, message: String) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: ["ok": ok, "message": message], options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    struct Options {
        enum ParseError: Error, CustomStringConvertible {
            case unexpected(String)
            case missingValue(String)
            var description: String {
                switch self {
                case .unexpected(let arg): return "unexpected argument \(arg)"
                case .missingValue(let name): return "--\(name) needs a value"
                }
            }
        }

        static let flags: Set<String> = ["load"]
        var values: [String: [String]] = [:]

        static func parse(_ args: [String]) throws -> Options {
            var options = Options()
            var index = 0
            while index < args.count {
                let arg = args[index]
                guard arg.hasPrefix("--"), arg.count > 2 else { throw ParseError.unexpected(arg) }
                let name = String(arg.dropFirst(2))
                if flags.contains(name) {
                    options.values[name, default: []].append("1")
                    index += 1
                    continue
                }
                guard index + 1 < args.count else { throw ParseError.missingValue(name) }
                options.values[name, default: []].append(args[index + 1])
                index += 2
            }
            return options
        }

        func single(_ name: String) -> String? { values[name]?.last }
        func all(_ name: String) -> [String] { values[name] ?? [] }
        func flag(_ name: String) -> Bool { values[name] != nil }
    }
}
