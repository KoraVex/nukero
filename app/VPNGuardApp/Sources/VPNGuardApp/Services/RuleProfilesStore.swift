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

    /// Rules after switching to this profile. Built-in profiles are routing *modes*: they set
    /// presets only and keep the user's apps, domains, IP rules and DNS. Custom profiles are full
    /// snapshots saved by the user and replace everything.
    public func applied(to current: UserRules) -> UserRules {
        guard isBuiltIn else { return rules }
        var result = current
        result.presets = rules.presets
        return result
    }

    /// True when `current` already matches what this profile would produce.
    public func matches(_ current: UserRules) -> Bool {
        applied(to: current) == current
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

    /// Largest profile file accepted on import (a profile is a few KB; this bounds a hostile file).
    public static let maxImportBytes = 1 << 20

    /// File-name-safe id: profile ids come from backups and imported files, so anything but
    /// `[A-Za-z0-9_-]` (path separators, dots, control characters) is never used as a path.
    static func isSafeId(_ id: String) -> Bool {
        !id.isEmpty && id.count <= 64
            && id.unicodeScalars.allSatisfy { CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-").contains($0) }
    }

    /// Saves a custom profile and returns it as stored (unsafe ids are replaced, never used as paths).
    @discardableResult
    public func saveCustom(_ profile: RuleProfile) throws -> RuleProfile {
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        let trimmedName = profile.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let stored = RuleProfile(
            id: Self.isSafeId(profile.id) && !profile.id.hasPrefix("builtin-") ? profile.id : UUID().uuidString,
            name: trimmedName.isEmpty ? L("Без названия") : String(trimmedName.prefix(64)),
            rules: profile.rules,
            isBuiltIn: false
        )
        let fileURL = directoryURL.appendingPathComponent("\(stored.id).json")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(stored)
        try data.write(to: fileURL, options: .atomic)
        return stored
    }

    public func deleteCustom(id: String) throws {
        guard Self.isSafeId(id) else { return }
        let fileURL = directoryURL.appendingPathComponent("\(id).json")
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
        guard data.count <= Self.maxImportBytes else {
            throw VPNGuardError.invalidConfig(L("Файл профиля слишком большой"))
        }
        let decoded = try JSONDecoder().decode(RuleProfile.self, from: data)
        let imported = RuleProfile(
            id: UUID().uuidString,
            name: decoded.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? L("Импортированный профиль") : decoded.name,
            rules: decoded.rules,
            isBuiltIn: false
        )
        return try saveCustom(imported)
    }
}
