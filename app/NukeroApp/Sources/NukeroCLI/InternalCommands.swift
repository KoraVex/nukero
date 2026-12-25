import CoreRuntime
import Darwin
import Foundation
import NukeroSchema
import RoutingCore
import ServerCore
import StateCore

func runInternal(_ args: [String]) throws -> Int32 {
    guard geteuid() == 0 else {
        writeStderr("Error: 'nukero internal' requires root privileges")
        return 1
    }
    guard let sub = args.first else {
        throw CLIError.usage("Usage: nukero internal <migrate-store|render-configs|normalize-xray|active-engine|sync-awg|gen-secret>")
    }
    let rest = Array(args.dropFirst())

    switch sub {
    case "migrate-store":
        guard rest.isEmpty else { throw CLIError.usage("Usage: nukero internal migrate-store") }
        try ServerStore.migrate()
        return 0
    case "render-configs":
        if !rest.isEmpty {
            throw CLIError.usage("Usage: nukero internal render-configs")
        }
        try SingBoxBuilder.renderConfigs()
        return 0
    case "normalize-xray":
        if !rest.isEmpty {
            throw CLIError.usage("Usage: nukero internal normalize-xray")
        }
        let status = try XrayConfigBuilder.normalizeInstalledXrayFile()
        print(status)
        return 0
    case "active-engine":
        if !rest.isEmpty {
            throw CLIError.usage("Usage: nukero internal active-engine")
        }
        print(UpstreamEngineRegistry.activeEngine().rawValue)
        return 0
    case "sync-awg":
        if !rest.isEmpty {
            throw CLIError.usage("Usage: nukero internal sync-awg")
        }
        let (ok, status) = ServerCommands.internalSyncAWG()
        print(status)
        return ok ? 0 : 1
    case "gen-secret":
        if !rest.isEmpty {
            throw CLIError.usage("Usage: nukero internal gen-secret")
        }
        let token = ApiSecretStore.getOrCreate(paths: .system)
        guard !token.isEmpty, FileManager.default.fileExists(atPath: NukeroPaths.system.apiSecretPath) else {
            writeStderr("Error: failed to initialize api_secret")
            return 1
        }
        return 0
    default:
        throw CLIError.unknownCommand("internal \(sub)")
    }
}
