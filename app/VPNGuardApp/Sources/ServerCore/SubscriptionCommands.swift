import BypassProbeCore
import CoreRuntime
import Foundation
import StateCore
import VPNGuardSchema

/// High-level `vpnguard server sub-*` operations (ADR 0005).
/// Network fetches ALWAYS happen outside `StateLock` inside the unprivileged `nobody` worker;
/// `StateLock` is acquired only for `servers.json` read/write and active-server re-activation.
public enum SubscriptionCommands {
    // MARK: - List (read-only, redacted)

    public static func listSubscriptions(paths: VPNGuardPaths = .system) -> [JSONValue] {
        let store = ServerStore.load(paths: paths, persistIfMigrated: false)
        let subs = (store["subscriptions"]?.arrayValue ?? []).compactMap { $0.objectValue }
        let servers = (store["servers"]?.arrayValue ?? []).compactMap { $0.objectValue }

        var countsBySub: [String: Int] = [:]
        for s in servers {
            if let sid = s["subscriptionId"]?.stringValue, !sid.isEmpty {
                countsBySub[sid, default: 0] += 1
            }
        }

        return subs.map { sub in
            let id = sub["id"]?.stringValue ?? ""
            let rawURL = sub["url"]?.stringValue ?? ""
            let host = URL(string: rawURL)?.host ?? sub["urlHost"]?.stringValue ?? ""
            var obj: [String: JSONValue] = [
                "id": .string(id),
                "name": .string(sub["name"]?.stringValue ?? host),
                "urlHost": .string(host),
                "updatedAt": .int(Int64(sub["updatedAt"]?.intValue ?? 0)),
                "updateIntervalHours": .int(Int64(sub["updateIntervalHours"]?.intValue ?? SubscriptionParser.defaultUpdateIntervalHours)),
                "serverCount": .int(Int64(countsBySub[id] ?? 0)),
                "sendHwid": .bool(sub["sendHwid"]?.boolValue ?? false),
                "userAgent": .string(storedUserAgent(sub).rawValue),
            ]
            if let announce = sub["announce"]?.stringValue, !announce.isEmpty {
                obj["announce"] = .string(announce)
            }
            if let web = sub["webPageUrl"]?.stringValue, !web.isEmpty {
                obj["webPageUrl"] = .string(web)
            }
            if let support = sub["supportUrl"]?.stringValue, !support.isEmpty {
                obj["supportUrl"] = .string(support)
            }
            if let ui = sub["userInfo"]?.objectValue {
                obj["userInfo"] = .object(ui)
            } else {
                obj["userInfo"] = .null
            }
            return .object(obj)
        }
    }

    // MARK: - Import

    /// `happ://add/https://…` names a plain subscription URL; encrypted `happ://crypt…` links do not.
    public static func unwrapHappSubscriptionURL(_ raw: String) throws -> String {
        switch HappLink.parse(raw) {
        case nil:
            return raw
        case .add(let payload)?:
            return payload
        case .encrypted?:
            throw ServerCoreError.message("Encrypted happ://crypt links can only be opened by Happ: ask the provider for a plain subscription URL")
        default:
            throw ServerCoreError.message("This happ:// link is not a subscription URL")
        }
    }

    public static func importSubscription(
        rawInput: String,
        paths: VPNGuardPaths = .system,
        runner: CommandRunner = BoundedProcess(),
        prober: BypassProbing? = nil
    ) -> ServerCommands.CommandOutput {
        guard let req = try? JSONValue.parse(string: rawInput),
              let reqObj = req.objectValue,
              let rawURL = reqObj["url"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawURL.isEmpty else {
            return .error("Expected JSON object with 'url' field")
        }
        let requestedName = reqObj["name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let sendHwid = reqObj["sendHwid"]?.boolValue ?? false
        let userAgent: SubscriptionUserAgent
        do {
            userAgent = try SubscriptionUserAgent.parse(reqObj["userAgent"]?.stringValue)
        } catch {
            return .error("\(error)")
        }

        let validatedURL: URL
        do {
            validatedURL = try SubscriptionSSRF.validateURL(unwrapHappSubscriptionURL(rawURL))
        } catch {
            return .error("\(error)")
        }
        let host = validatedURL.host ?? "Subscription"

        // Fetch OUTSIDE StateLock via unprivileged worker
        let resolvedProber = prober ?? BypassProbeClient(paths: paths, runner: runner)
        let extraHeaders: [(String, String)] = sendHwid
            ? SubscriptionHWID.headers(for: validatedURL, paths: paths)
            : []
        let fetched: SubscriptionFetchResult
        switch resolvedProber.fetchSubscriptionViaUnprivilegedWorker(
            url: validatedURL.absoluteString,
            userAgent: userAgent,
            extraHeaders: extraHeaders,
            timeout: SubscriptionFetcher.defaultTimeoutSec
        ) {
        case .success(let res):
            fetched = res
        case .failure(let err):
            return .error("\(err.localizedDescription)")
        }

        let parsedSub: ParsedSubscription
        do {
            parsedSub = try SubscriptionParser.parse(
                body: fetched.body,
                headers: fetched.headers,
                fallbackName: requestedName.isEmpty ? host : requestedName
            )
        } catch {
            return .error(parseFailureMessage(error))
        }

        let finalName: String
        if !requestedName.isEmpty {
            finalName = (try? ServerImport.normalizeServerName(requestedName)) ?? parsedSub.name
        } else {
            finalName = parsedSub.name
        }

        // Parse share links & Xray JSON configs into server profiles
        var importedProfiles: [[String: JSONValue]] = []
        var skippedCount = 0
        for link in parsedSub.links {
            do {
                let res = try ServerImport.parseServerText(link, prober: resolvedProber)
                importedProfiles.append(res.profile)
            } catch {
                skippedCount += 1
            }
        }
        for cfg in parsedSub.jsonConfigs {
            do {
                let profile = try ServerProfileBuilder.parseXrayServerJSON(
                    cfg,
                    defaultName: finalName,
                    prober: resolvedProber
                )
                importedProfiles.append(profile)
            } catch {
                skippedCount += 1
            }
        }
        guard !importedProfiles.isEmpty else {
            return .error("No valid server profiles could be parsed from subscription (\(host))")
        }

        let subId = UUID().uuidString
        let nowSec = Int64(Date().timeIntervalSince1970)

        for idx in importedProfiles.indices {
            importedProfiles[idx]["subscriptionId"] = .string(subId)
        }

        var subRecord: [String: JSONValue] = [
            "id": .string(subId),
            "name": .string(finalName),
            "url": .string(validatedURL.absoluteString),
            "urlHost": .string(host),
            "updatedAt": .int(nowSec),
            "updateIntervalHours": .int(Int64(parsedSub.updateIntervalHours)),
            "sendHwid": .bool(sendHwid),
        ]
        // Absent key == default (older servers.json); only a non-default choice is stored.
        if userAgent != .default {
            subRecord["userAgent"] = .string(userAgent.rawValue)
        }
        if let ui = parsedSub.userInfo {
            subRecord["userInfo"] = encodeUserInfo(ui)
        }
        if let announce = parsedSub.announce {
            subRecord["announce"] = .string(announce)
        }
        if let web = parsedSub.webPageUrl {
            subRecord["webPageUrl"] = .string(web)
        }
        if let support = parsedSub.supportUrl {
            subRecord["supportUrl"] = .string(support)
        }

        do {
            return try StateLock.withLock(paths: paths) {
                var store = ServerStore.load(paths: paths, prober: resolvedProber)
                var subs = store["subscriptions"]?.arrayValue ?? []
                if subs.count >= SubscriptionParser.maxSubscriptions {
                    return .error("Maximum number of subscriptions (\(SubscriptionParser.maxSubscriptions)) reached")
                }
                var servers = store["servers"]?.arrayValue ?? []
                subs.append(.object(subRecord))
                servers.append(contentsOf: importedProfiles.map(JSONValue.object))
                store["subscriptions"] = .array(subs)
                store["servers"] = .array(servers)
                try ServerStore.save(store, paths: paths)

                return .ok(.object([
                    "status": .string("ok"),
                    "subscriptionId": .string(subId),
                    "name": .string(finalName),
                    "urlHost": .string(host),
                    "importedCount": .int(Int64(importedProfiles.count)),
                    "skippedCount": .int(Int64(skippedCount)),
                ]))
            }
        } catch {
            return .error("\(error)")
        }
    }

    // MARK: - Refresh

    public static func refreshSubscription(
        rawInput: String,
        background: Bool = false,
        paths: VPNGuardPaths = .system,
        runner: CommandRunner = BoundedProcess(),
        prober: BypassProbing? = nil
    ) -> ServerCommands.CommandOutput {
        guard let req = try? JSONValue.parse(string: rawInput),
              let subId = req["id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !subId.isEmpty else {
            return .error("Expected JSON object with 'id' field")
        }
        let requestedSendHwid = req["sendHwid"]?.boolValue
        let requestedUserAgent: SubscriptionUserAgent?
        do {
            if let rawUA = req["userAgent"]?.stringValue {
                requestedUserAgent = try SubscriptionUserAgent.parse(rawUA)
            } else {
                requestedUserAgent = nil
            }
        } catch {
            return .error("\(error)")
        }

        let resolvedProber = prober ?? BypassProbeClient(paths: paths, runner: runner)

        // Read subscription URL without holding StateLock across the network request
        let initialStore = ServerStore.load(paths: paths, persistIfMigrated: false, prober: resolvedProber)
        let initialSubs = (initialStore["subscriptions"]?.arrayValue ?? []).compactMap { $0.objectValue }
        guard let existingSub = initialSubs.first(where: { $0["id"]?.stringValue == subId }),
              let rawURL = existingSub["url"]?.stringValue,
              !rawURL.isEmpty else {
            return .error("Subscription '\(subId)' not found")
        }

        let validatedURL: URL
        do {
            validatedURL = try SubscriptionSSRF.validateURL(rawURL)
        } catch {
            return .error("\(error)")
        }
        let host = validatedURL.host ?? "Subscription"
        let existingName = existingSub["name"]?.stringValue ?? host
        let effectiveSendHwid = requestedSendHwid ?? (existingSub["sendHwid"]?.boolValue ?? false)
        let effectiveUserAgent = requestedUserAgent ?? storedUserAgent(existingSub)
        let extraHeaders: [(String, String)] = effectiveSendHwid
            ? SubscriptionHWID.headers(for: validatedURL, paths: paths)
            : []

        let fetched: SubscriptionFetchResult
        switch resolvedProber.fetchSubscriptionViaUnprivilegedWorker(
            url: validatedURL.absoluteString,
            userAgent: effectiveUserAgent,
            extraHeaders: extraHeaders,
            timeout: SubscriptionFetcher.defaultTimeoutSec
        ) {
        case .success(let res):
            fetched = res
        case .failure(let err):
            return .error("\(err.localizedDescription)")
        }

        let parsedSub: ParsedSubscription
        do {
            parsedSub = try SubscriptionParser.parse(
                body: fetched.body,
                headers: fetched.headers,
                fallbackName: existingName
            )
        } catch {
            return .error(parseFailureMessage(error))
        }

        var freshProfiles: [[String: JSONValue]] = []
        var skippedCount = 0
        for link in parsedSub.links {
            do {
                let res = try ServerImport.parseServerText(link, prober: resolvedProber)
                freshProfiles.append(res.profile)
            } catch {
                skippedCount += 1
            }
        }
        for cfg in parsedSub.jsonConfigs {
            do {
                let profile = try ServerProfileBuilder.parseXrayServerJSON(
                    cfg,
                    defaultName: existingName,
                    prober: resolvedProber
                )
                freshProfiles.append(profile)
            } catch {
                skippedCount += 1
            }
        }
        // Never wipe an existing subscription on empty/unparseable response
        guard !freshProfiles.isEmpty else {
            return .error("Subscription refresh from \(host) returned 0 valid servers; keeping existing list. \(userAgentHint)")
        }

        let nowSec = Int64(Date().timeIntervalSince1970)

        do {
            return try StateLock.withLock(paths: paths) {
                var store = ServerStore.load(paths: paths, prober: resolvedProber)
                var subs = store["subscriptions"]?.arrayValue ?? []
                guard let subIdx = subs.firstIndex(where: { $0.objectValue?["id"]?.stringValue == subId }),
                      var subObj = subs[subIdx].objectValue else {
                    return .error("Subscription '\(subId)' was deleted concurrently")
                }

                let activeId = store["activeId"]?.stringValue ?? ""
                let allServers = (store["servers"]?.arrayValue ?? []).compactMap { $0.objectValue }

                // Collect IDs referenced as entry relays by any server
                var referencedRelayIds: Set<String> = []
                for s in allServers {
                    if let rid = s["relayServerId"]?.stringValue, !rid.isEmpty {
                        referencedRelayIds.insert(rid)
                    }
                }

                // Index existing servers belonging to this subscription by stable fingerprint,
                // including ones orphaned from it earlier, so a server that comes back is re-adopted
                // (same id, flag cleared) instead of being duplicated next to its orphan.
                var existingByFingerprint: [String: [[String: JSONValue]]] = [:]
                for s in allServers where belongsToSubscription(s, subId) {
                    let fp = SubscriptionParser.serverFingerprint(s)
                    existingByFingerprint[fp, default: []].append(s)
                }

                var matchedExistingIds: Set<String> = []
                var updatedSubServers: [[String: JSONValue]] = []
                var addedCount = 0
                var updatedCount = 0
                var activeServerChanged = false

                for var fresh in freshProfiles {
                    let fp = SubscriptionParser.serverFingerprint(fresh)
                    if var bucket = existingByFingerprint[fp], !bucket.isEmpty {
                        let existing = bucket.removeFirst()
                        existingByFingerprint[fp] = bucket
                        let existingId = existing["id"]?.stringValue ?? UUID().uuidString
                        matchedExistingIds.insert(existingId)

                        // Preserve stable ID, user display name, and relay attachment
                        fresh["id"] = .string(existingId)
                        if let userName = existing["name"]?.stringValue, !userName.isEmpty {
                            fresh["name"] = .string(userName)
                        }
                        if let relayId = existing["relayServerId"] {
                            fresh["relayServerId"] = relayId
                        }
                        // Re-apply the user's anti-DPI choice on top of the provider's new config.
                        // If the transport changed so the choice no longer fits, the provider's
                        // config wins and the stale override is dropped.
                        if let override = existing[AntiDPI.overrideKey],
                           let valid = try? AntiDPI.validatedOverride(override, for: fresh),
                           var cfg = fresh["xrayConfig"]?.objectValue,
                           (try? AntiDPI.apply(valid, to: &cfg)) != nil {
                            fresh["xrayConfig"] = .object(cfg)
                            fresh[AntiDPI.overrideKey] = .object(valid)
                        }
                        fresh["subscriptionId"] = .string(subId)
                        fresh.removeValue(forKey: "orphaned")
                        fresh.removeValue(forKey: orphanedFromKey)

                        if existingId == activeId && connectionParamsDiffer(existing, fresh) {
                            activeServerChanged = true
                        }
                        updatedSubServers.append(fresh)
                        updatedCount += 1
                    } else {
                        fresh["subscriptionId"] = .string(subId)
                        updatedSubServers.append(fresh)
                        addedCount += 1
                    }
                }

                // Rebuild server list: keep other servers, detach protected disappeared servers, drop removed ones
                var finalServers: [[String: JSONValue]] = []
                var detachedCount = 0
                var removedCount = 0

                for var s in allServers {
                    guard belongsToSubscription(s, subId) else {
                        finalServers.append(s)
                        continue
                    }
                    let sid = s["id"]?.stringValue ?? ""
                    if matchedExistingIds.contains(sid) {
                        // Replaced below by updatedSubServers
                        continue
                    }
                    let wasOrphan = s["subscriptionId"]?.stringValue != subId
                    if sid == activeId || referencedRelayIds.contains(sid) {
                        // Detach instead of deleting to avoid breaking the active tunnel or a relay
                        // chain; the orphan keeps a link back so it can be re-adopted or cleaned up.
                        s.removeValue(forKey: "subscriptionId")
                        s["orphaned"] = .bool(true)
                        s[orphanedFromKey] = .string(subId)
                        finalServers.append(s)
                        if !wasOrphan { detachedCount += 1 }
                    } else {
                        // Gone from the subscription and no longer protecting a session: drop it,
                        // including orphans kept only while they were active.
                        removedCount += 1
                    }
                }
                finalServers.append(contentsOf: updatedSubServers)

                subObj["updatedAt"] = .int(nowSec)
                subObj["updateIntervalHours"] = .int(Int64(parsedSub.updateIntervalHours))
                subObj["sendHwid"] = .bool(effectiveSendHwid)
                // Persisted only here, after a successful fetch + parse: a failed attempt with a new
                // User-Agent leaves both the stored choice and the server list untouched.
                if effectiveUserAgent == .default {
                    subObj.removeValue(forKey: "userAgent")
                } else {
                    subObj["userAgent"] = .string(effectiveUserAgent.rawValue)
                }
                if let ui = parsedSub.userInfo {
                    subObj["userInfo"] = encodeUserInfo(ui)
                }
                if let announce = parsedSub.announce {
                    subObj["announce"] = .string(announce)
                } else {
                    subObj.removeValue(forKey: "announce")
                }
                if let web = parsedSub.webPageUrl {
                    subObj["webPageUrl"] = .string(web)
                } else {
                    subObj.removeValue(forKey: "webPageUrl")
                }
                if let support = parsedSub.supportUrl {
                    subObj["supportUrl"] = .string(support)
                } else {
                    subObj.removeValue(forKey: "supportUrl")
                }
                subs[subIdx] = .object(subObj)

                store["subscriptions"] = .array(subs)
                store["servers"] = .array(finalServers.map(JSONValue.object))
                // Never modify preferredId during subscription refresh
                try ServerStore.save(store, paths: paths)

                var reactivated = false
                var needsReconnect = false
                if activeServerChanged && !activeId.isEmpty {
                    if background {
                        // Background refresh never drops a live session: signal UI to reconnect when ready.
                        try? AtomicFile.write(Data("1\n".utf8), to: paths.needsReconnectPath, mode: 0o644)
                        needsReconnect = true
                    } else {
                        let actRes = ServerActivator.activate(
                            serverId: activeId,
                            paths: paths,
                            runner: runner,
                            prober: resolvedProber
                        )
                        if !actRes.ok {
                            return .error("Subscription saved, but re-applying active server failed: \(actRes.message)")
                        }
                        try? FileManager.default.removeItem(atPath: paths.needsReconnectPath)
                        reactivated = true
                    }
                }

                return .ok(.object([
                    "status": .string("ok"),
                    "subscriptionId": .string(subId),
                    "addedCount": .int(Int64(addedCount)),
                    "updatedCount": .int(Int64(updatedCount)),
                    "removedCount": .int(Int64(removedCount)),
                    "detachedCount": .int(Int64(detachedCount)),
                    "skippedCount": .int(Int64(skippedCount)),
                    "reactivated": .bool(reactivated),
                    "needsReconnect": .bool(needsReconnect),
                ]))
            }
        } catch {
            return .error("\(error)")
        }
    }

    // MARK: - Delete

    public static func deleteSubscription(
        rawInput: String,
        paths: VPNGuardPaths = .system
    ) -> ServerCommands.CommandOutput {
        guard let req = try? JSONValue.parse(string: rawInput),
              let subId = req["id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !subId.isEmpty else {
            return .error("Expected JSON object with 'id' field")
        }

        do {
            return try StateLock.withLock(paths: paths) {
                var store = ServerStore.load(paths: paths)
                var subs = store["subscriptions"]?.arrayValue ?? []
                guard let subIdx = subs.firstIndex(where: { $0.objectValue?["id"]?.stringValue == subId }) else {
                    return .error("Subscription '\(subId)' not found")
                }
                subs.remove(at: subIdx)

                let activeId = store["activeId"]?.stringValue ?? ""
                let allServers = (store["servers"]?.arrayValue ?? []).compactMap { $0.objectValue }
                var referencedRelayIds: Set<String> = []
                for s in allServers {
                    if let rid = s["relayServerId"]?.stringValue, !rid.isEmpty {
                        referencedRelayIds.insert(rid)
                    }
                }

                var keptServers: [[String: JSONValue]] = []
                var removedCount = 0
                var detachedCount = 0

                for var s in allServers {
                    guard belongsToSubscription(s, subId) else {
                        keptServers.append(s)
                        continue
                    }
                    let sid = s["id"]?.stringValue ?? ""
                    if sid == activeId || referencedRelayIds.contains(sid) {
                        // The subscription itself is gone: the kept server becomes an ordinary
                        // standalone profile, so there is nothing left for it to be "missing" from.
                        s.removeValue(forKey: "subscriptionId")
                        s.removeValue(forKey: "orphaned")
                        s.removeValue(forKey: orphanedFromKey)
                        keptServers.append(s)
                        detachedCount += 1
                    } else {
                        removedCount += 1
                    }
                }

                store["subscriptions"] = .array(subs)
                store["servers"] = .array(keptServers.map(JSONValue.object))
                try ServerStore.save(store, paths: paths)

                return .ok(.object([
                    "status": .string("ok"),
                    "subscriptionId": .string(subId),
                    "removedCount": .int(Int64(removedCount)),
                    "detachedCount": .int(Int64(detachedCount)),
                ]))
            }
        } catch {
            return .error("\(error)")
        }
    }

    // MARK: - Helpers

    /// Server-store key linking an orphaned server to the subscription it disappeared from.
    public static let orphanedFromKey = "orphanedFromSubscriptionId"

    /// True for servers owned by `subId` or orphaned from it (and not since claimed elsewhere).
    static func belongsToSubscription(_ s: [String: JSONValue], _ subId: String) -> Bool {
        if s["subscriptionId"]?.stringValue == subId { return true }
        return s["subscriptionId"] == nil && s[orphanedFromKey]?.stringValue == subId
    }

    /// Hint appended to fetch/parse failures; the app swaps it for a localized sentence.
    public static let userAgentHint = SubscriptionUserAgent.errorHint

    static func parseFailureMessage(_ error: Error) -> String {
        "\(error). \(userAgentHint)"
    }

    /// Stored choice; a missing, empty or unknown value (hand-edited file) falls back to the default.
    static func storedUserAgent(_ sub: [String: JSONValue]) -> SubscriptionUserAgent {
        (try? SubscriptionUserAgent.parse(sub["userAgent"]?.stringValue)) ?? .default
    }

    private static func encodeUserInfo(_ ui: SubscriptionUserInfo) -> JSONValue {
        var obj: [String: JSONValue] = [:]
        if let v = ui.upload { obj["upload"] = .int(v) }
        if let v = ui.download { obj["download"] = .int(v) }
        if let v = ui.total { obj["total"] = .int(v) }
        if let v = ui.expire { obj["expire"] = .int(v) }
        return .object(obj)
    }

    private static func connectionParamsDiffer(
        _ a: [String: JSONValue],
        _ b: [String: JSONValue]
    ) -> Bool {
        let keys = ["host", "port", "protocol", "transport", "security", "sni", "flow", "xrayConfig", "awgConfig"]
        for key in keys {
            if a[key] != b[key] { return true }
        }
        return false
    }
}
