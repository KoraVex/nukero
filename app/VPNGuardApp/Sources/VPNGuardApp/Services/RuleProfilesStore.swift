import Foundation
import VPNGuardSchema

public struct RuleProfile: Codable, Identifiable, Equatable, Sendable {
    public let id: String
    public var name: String
    public var rules: UserRules
    public let isBuiltIn: Bool

    public init(id: String = UUID().uuidString, name: String, rules: UserRules, isBuiltIn: Bool = false) {
        self.id = id
        self.name = name
        self.rules = rules
        self.isBuiltIn = isBuiltIn
    }
}

/// Manages built-in and user-saved rule profiles in `~/Library/Application Support/VPNGuard/rule-profiles/`.
public final class RuleProfilesStore {
    public static let shared = RuleProfilesStore()
    public let directoryURL: URL

    public init(directoryURL: URL? = nil) {
        if let directoryURL {
            self.directoryURL = directoryURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
            self.directoryURL = appSupport.appendingPathComponent("VPNGuard/rule-profiles", isDirectory: true)
        }
    }

    public static var builtInProfiles: [RuleProfile] {
        [
            RuleProfile(
                id: "builtin-default",
                name: L("По умолчанию"),
                rules: UserRules(
                    apps: [],
                    domains: [],
                    ipRules: [],
                    presets: PresetsConfig(aiServicesProxy: true, ruDirect: true, blockQuic: true, udpProxy: true, blockAds: false),
                    dns: .default
                ),
                isBuiltIn: true
            ),
            RuleProfile(
                id: "builtin-all-vpn",
                name: L("Всё через VPN"),
                rules: UserRules(
                    apps: [],
                    domains: [],
                    ipRules: [],
                    presets: PresetsConfig(aiServicesProxy: false, ruDirect: false, blockQuic: true, udpProxy: true, blockAds: false),
                    dns: .default
                ),
                isBuiltIn: true
            ),
        ]
    }

    public func loadAll() -> [RuleProfile] {
        Self.builtInProfiles + loadCustom()
    }

    public func loadCustom() -> [RuleProfile] {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        let decoder = JSONDecoder()
        return urls
            .filter { $0.pathExtension.lowercased() == "json" }
            .compactMap { url -> RuleProfile? in
                guard let data = try? Data(contentsOf: url) else { return nil }
                return try? decoder.decode(RuleProfile.self, from: data)
            }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    public func saveCustom(_ profile: RuleProfile) throws {
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        let safeId = profile.id.replacingOccurrences(of: "/", with: "-")
        let fileURL = directoryURL.appendingPathComponent("\(safeId).json")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(profile)
        try data.write(to: fileURL, options: .atomic)
    }

    public func deleteCustom(id: String) throws {
        let safeId = id.replacingOccurrences(of: "/", with: "-")
        let fileURL = directoryURL.appendingPathComponent("\(safeId).json")
        if FileManager.default.fileExists(atPath: fileURL.path) {
            try FileManager.default.removeItem(at: fileURL)
        }
    }

    public func exportProfileJSON(_ profile: RuleProfile) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(profile)
    }

    public func importProfileJSON(_ data: Data) throws -> RuleProfile {
        let decoded = try JSONDecoder().decode(RuleProfile.self, from: data)
        let imported = RuleProfile(
            id: UUID().uuidString,
            name: decoded.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Imported Profile" : decoded.name,
            rules: decoded.rules,
            isBuiltIn: false
        )
        try saveCustom(imported)
        return imported
    }
}
