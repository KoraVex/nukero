import BypassProbeCore
import CoreRuntime
import Foundation
import StateCore
import NukeroSchema

/// High-level `nukero server sub-*` operations (ADR 0005).
/// Network fetches ALWAYS happen outside `StateLock` inside the unprivileged `nobody` worker;
/// `StateLock` is acquired only for `servers.json` read/write and active-server re-activation.
public enum SubscriptionCommands {
    // MARK: - List (read-only, redacted)

    public static func listSubscriptions(paths: NukeroPaths = .system) throws -> [JSONValue] {
        let store = try ServerStore.load(paths: paths)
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
            // Address proposals: only the host leaves servers.json (the path carries the token).
            if let pending = sub[AddressKeys.pendingURL]?.stringValue, let h = URL(string: pending)?.host {
                obj["pendingUrlHost"] = .string(h)
            }
            if let pending = sub[AddressKeys.pendingFallbackURL]?.stringValue, let h = URL(string: pending)?.host {
                obj["pendingFallbackHost"] = .string(h)
            }
            if let fallback = sub[AddressKeys.fallbackURL]?.stringValue, let h = URL(string: fallback)?.host {
                obj["fallbackHost"] = .string(h)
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
        paths: NukeroPaths = .system,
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

        // Pre-resolve unique server hostnames in parallel (strictly outside StateLock) so slow/dead
        // domains do not stall import sequentially.
        let cachedProber = prewarmProber(links: parsedSub.links, jsonConfigs: parsedSub.jsonConfigs, base: resolvedProber)

        // Parse share links & Xray JSON configs into server profiles
        var importedProfiles: [[String: JSONValue]] = []
        var skippedCount = 0
        for link in parsedSub.links {
            do {
                let res = try ServerImport.parseServerText(link, prober: cachedProber)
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
                    prober: cachedProber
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
        recordAddressProposals(parsedSub, into: &subRecord, currentURL: validatedURL.absoluteString)

        do {
            return try StateLock.withLock(paths: paths) {
                var store = try ServerStore.load(paths: paths)
                var subs = store["subscriptions"]?.arrayValue ?? []
                if subs.count >= SubscriptionParser.maxSubscriptions {
                    return .error("Maximum number of subscriptions (\(SubscriptionParser.maxSubscriptions)) reached")
                }
                var servers = store["servers"]?.arrayValue ?? []
                subRecord["instanceId"] = .string(UUID().uuidString)
                subRecord["revision"] = .int(1)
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
        canFetch: () -> Bool = { true },
        paths: NukeroPaths = .system,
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

        // Owner's answer to a provider address proposal. `decline` and the fallback answers change
        // only servers.json; `urlChange: accept` fetches from the proposed address below and adopts
        // it only if that fetch and parse succeed.
        let urlChange = req["urlChange"]?.stringValue
        let fallbackDecision = req["fallback"]?.stringValue
        for value in [urlChange, fallbackDecision] {
            if let value, value != "accept" && value != "decline" {
                return .error("'urlChange' and 'fallback' must be 'accept' or 'decline'")
            }
        }
        if urlChange == "decline" || fallbackDecision != nil {
            guard urlChange != "accept" else {
                return .error("Answer 'urlChange' and 'fallback' in separate requests")
            }
            return resolveAddressDecision(subId: subId, urlChange: urlChange, fallback: fallbackDecision, paths: paths)
        }
        let acceptingNewURL = urlChange == "accept"

        let resolvedProber = prober ?? BypassProbeClient(paths: paths, runner: runner)

        // Read subscription URL without holding StateLock across the network request
        guard let initialStore = try? ServerStore.load(paths: paths) else { return .error(ServerStore.readFailure) }
        let initialSubs = (initialStore["subscriptions"]?.arrayValue ?? []).compactMap { $0.objectValue }
        guard let existingSub = initialSubs.first(where: { $0["id"]?.stringValue == subId }),
              let storedURL = existingSub["url"]?.stringValue,
              !storedURL.isEmpty else {
            return .error("Subscription '\(subId)' not found")
        }
        let proposedURL = existingSub[AddressKeys.pendingURL]?.stringValue
        if acceptingNewURL && (proposedURL ?? "").isEmpty {
            return .error("Subscription '\(subId)' has no proposed address to switch to")
        }
        let rawURL = acceptingNewURL ? (proposedURL ?? storedURL) : storedURL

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

        var fetched: SubscriptionFetchResult
        var usedFallback = false
        guard canFetch() else { return .error("Subscription refresh interrupted") }
        switch resolvedProber.fetchSubscriptionViaUnprivilegedWorker(
            url: validatedURL.absoluteString,
            userAgent: effectiveUserAgent,
            extraHeaders: extraHeaders,
            timeout: SubscriptionFetcher.defaultTimeoutSec
        ) {
        case .success(let res):
            fetched = res
        case .failure(let err):
            // The main address did not answer: try the fallback the owner approved earlier
            // (never one only proposed). The stored address stays as it is.
            guard !acceptingNewURL,
                  let fallbackRaw = existingSub[AddressKeys.fallbackURL]?.stringValue,
                  let fallbackURL = try? SubscriptionSSRF.validateURL(fallbackRaw) else {
                return .error("\(err.localizedDescription)")
            }
            let fallbackHeaders: [(String, String)] = effectiveSendHwid
                ? SubscriptionHWID.headers(for: fallbackURL, paths: paths)
                : []
            guard canFetch() else { return .error("Subscription refresh interrupted") }
            switch resolvedProber.fetchSubscriptionViaUnprivilegedWorker(
                url: fallbackURL.absoluteString,
                userAgent: effectiveUserAgent,
                extraHeaders: fallbackHeaders,
                timeout: SubscriptionFetcher.defaultTimeoutSec
            ) {
            case .success(let res):
                fetched = res
                usedFallback = true
            case .failure:
                return .error("\(err.localizedDescription)")
            }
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

        let cachedProber = prewarmProber(links: parsedSub.links, jsonConfigs: parsedSub.jsonConfigs, base: resolvedProber)

        var freshProfiles: [[String: JSONValue]] = []
        var skippedCount = 0
        for link in parsedSub.links {
            do {
                let res = try ServerImport.parseServerText(link, prober: cachedProber)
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
                    prober: cachedProber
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
                var store = try ServerStore.load(paths: paths)
                var subs = store["subscriptions"]?.arrayValue ?? []
                guard let subIdx = subs.firstIndex(where: { $0.objectValue?["id"]?.stringValue == subId }),
                      var subObj = subs[subIdx].objectValue else {
                    return .error("Subscription '\(subId)' was deleted concurrently")
                }

                // Includes instance, revision, URL, User-Agent and address decisions. Legacy
                // records have revision zero until their first successful update.
                guard subObj == existingSub else {
                    return .error("Subscription changed during refresh. Stale response discarded.")
                }
                let activeId = store["activeId"]?.stringValue ?? ""
                let entryId = RelayEndpointResolver.findServerById(store: store, serverId: activeId)?["relayServerId"]?.stringValue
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

                        if (existingId == activeId || existingId == entryId) && connectionParamsDiffer(existing, fresh) {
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
                    if sid == activeId || sid == store["preferredId"]?.stringValue || referencedRelayIds.contains(sid) {
                        // Failover can temporarily leave the preferred profile inactive.
                        // Keep its stable ID for failback and re-adoption.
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
                if acceptingNewURL {
                    // The owner confirmed this exact address and it just answered with a valid list.
                    guard subObj[AddressKeys.pendingURL]?.stringValue == rawURL else {
                        return .error("The proposed address changed concurrently; nothing was switched")
                    }
                    subObj["url"] = .string(validatedURL.absoluteString)
                    subObj["urlHost"] = .string(host)
                    subObj.removeValue(forKey: AddressKeys.pendingURL)
                    subObj.removeValue(forKey: AddressKeys.declinedURL)
                }
                let currentURL = subObj["url"]?.stringValue ?? validatedURL.absoluteString
                recordAddressProposals(parsedSub, into: &subObj, currentURL: currentURL)
                try advanceRevision(&subObj)
                subs[subIdx] = .object(subObj)

                store["subscriptions"] = .array(subs)
                store["servers"] = .array(finalServers.map(JSONValue.object))
                // Persist the pending version before replacing profiles. A failed marker write
                // aborts the refresh. A crash between writes can only cause an extra reconnect.
                if activeServerChanged && !activeId.isEmpty {
                    let revision = UUID().uuidString
                    try AtomicFile.writeText(revision + "\n", to: paths.needsReconnectPath, mode: 0o600)
                    store["pendingConfigRevision"] = .string(revision)
                }
                try ServerStore.save(store, paths: paths)
                var reactivated = false
                if activeServerChanged && !activeId.isEmpty && !background {
                    let actRes = ServerActivator.activate(
                        serverId: activeId,
                        paths: paths,
                        runner: runner,
                        prober: resolvedProber
                    )
                    if !actRes.ok {
                        return .error("Subscription saved, but re-applying active server failed: \(actRes.message)")
                    }
                    reactivated = true
                }
                let needsReconnect = ServerStore.needsReconnect(try ServerStore.load(paths: paths), paths: paths)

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
                    "usedFallback": .bool(usedFallback),
                    "switchedAddress": .bool(acceptingNewURL),
                ]))
            }
        } catch {
            return .error("\(error)")
        }
    }

    // MARK: - Delete

    public static func deleteSubscription(
        rawInput: String,
        paths: NukeroPaths = .system
    ) -> ServerCommands.CommandOutput {
        guard let req = try? JSONValue.parse(string: rawInput),
              let subId = req["id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !subId.isEmpty else {
            return .error("Expected JSON object with 'id' field")
        }

        do {
            return try StateLock.withLock(paths: paths) {
                var store = try ServerStore.load(paths: paths)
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
                        if store["preferredId"]?.stringValue == sid {
                            store.removeValue(forKey: "preferredId")
                        }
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

    // MARK: - Address proposals (`new-url`, `new-domain`, `fallback-url`)

    /// Keys in a `servers.json` subscription record. Full URLs (they carry the access token) stay
    /// there; `sub-list` shows only their hosts.
    public enum AddressKeys {
        public static let pendingURL = "pendingUrl"
        public static let declinedURL = "declinedUrl"
        public static let fallbackURL = "fallbackUrl"
        public static let pendingFallbackURL = "pendingFallbackUrl"
        public static let declinedFallbackURL = "declinedFallbackUrl"
    }

    /// Records what the provider proposed in this response. A proposal equal to the current, the
    /// approved or a declined address is not shown again; a proposal that disappears from the
    /// response is withdrawn. Nothing here changes the address actually used.
    static func recordAddressProposals(_ parsed: ParsedSubscription, into sub: inout [String: JSONValue], currentURL: String) {
        let proposed = parsed.newURL ?? parsed.newDomain.flatMap { SubscriptionParser.url(currentURL, withDomain: $0) }
        if let proposed, proposed != currentURL, proposed != sub[AddressKeys.declinedURL]?.stringValue {
            sub[AddressKeys.pendingURL] = .string(proposed)
        } else {
            sub.removeValue(forKey: AddressKeys.pendingURL)
        }

        if let fallback = parsed.fallbackURL,
           fallback != currentURL,
           fallback != sub[AddressKeys.fallbackURL]?.stringValue,
           fallback != sub[AddressKeys.declinedFallbackURL]?.stringValue {
            sub[AddressKeys.pendingFallbackURL] = .string(fallback)
        } else {
            sub.removeValue(forKey: AddressKeys.pendingFallbackURL)
        }
    }

    /// `urlChange: decline` and `fallback: accept|decline`: only servers.json changes, under StateLock.
    static func resolveAddressDecision(
        subId: String,
        urlChange: String?,
        fallback: String?,
        paths: NukeroPaths
    ) -> ServerCommands.CommandOutput {
        do {
            return try StateLock.withLock(paths: paths) {
                var store = try ServerStore.load(paths: paths)
                var subs = store["subscriptions"]?.arrayValue ?? []
                guard let idx = subs.firstIndex(where: { $0.objectValue?["id"]?.stringValue == subId }),
                      var sub = subs[idx].objectValue else {
                    return .error("Subscription '\(subId)' not found")
                }
                if urlChange == "decline" {
                    guard let pending = sub[AddressKeys.pendingURL] else {
                        return .error("Subscription '\(subId)' has no proposed address")
                    }
                    sub[AddressKeys.declinedURL] = pending
                    sub.removeValue(forKey: AddressKeys.pendingURL)
                }
                if let fallback {
                    guard let pending = sub[AddressKeys.pendingFallbackURL] else {
                        return .error("Subscription '\(subId)' has no proposed fallback address")
                    }
                    if fallback == "accept" {
                        sub[AddressKeys.fallbackURL] = pending
                        sub.removeValue(forKey: AddressKeys.declinedFallbackURL)
                    } else {
                        sub[AddressKeys.declinedFallbackURL] = pending
                    }
                    sub.removeValue(forKey: AddressKeys.pendingFallbackURL)
                }
                try advanceRevision(&sub)
                subs[idx] = .object(sub)
                store["subscriptions"] = .array(subs)
                try ServerStore.save(store, paths: paths)
                return .ok(.object(["status": .string("ok"), "subscriptionId": .string(subId)]))
            }
        } catch {
            return .error("\(error)")
        }
    }

    private static func encodeUserInfo(_ ui: SubscriptionUserInfo) -> JSONValue {
        var obj: [String: JSONValue] = [:]
        if let v = ui.upload { obj["upload"] = .int(v) }
        if let v = ui.download { obj["download"] = .int(v) }
        if let v = ui.total { obj["total"] = .int(v) }
        if let v = ui.expire { obj["expire"] = .int(v) }
        return .object(obj)
    }

    private static func advanceRevision(_ sub: inout [String: JSONValue]) throws {
        let revision = sub["revision"]?.int64Value ?? 0
        guard revision >= 0, revision < Int64.max else { throw ServerCoreError.message("Invalid subscription revision") }
        if sub["instanceId"] == nil { sub["instanceId"] = .string(UUID().uuidString) }
        sub["revision"] = .int(revision + 1)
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

    private final class CachingProber: BypassProbing, @unchecked Sendable {
        private let base: BypassProbing
        private let lock = NSLock()
        private var hostCache: [String: [String]]

        init(base: BypassProbing, prewarmed: [String: [String]]) {
            self.base = base
            self.hostCache = prewarmed
        }

        func resolveHostIPv4(_ host: String) -> [String] {
            let key = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            lock.lock()
            if let hit = hostCache[key] {
                lock.unlock()
                return hit
            }
            lock.unlock()
            let ips = base.resolveHostIPv4(host)
            lock.lock()
            hostCache[key] = ips
            lock.unlock()
            return ips
        }


        func resolveIPv4DirectViaGID890(hostname: String, dnsServers: [String], timeout: TimeInterval) -> [String] {
            base.resolveIPv4DirectViaGID890(hostname: hostname, dnsServers: dnsServers, timeout: timeout)
        }

        func pingServersViaGID890(servers: [[String: JSONValue]], timeout: TimeInterval, settings: PingSettings?) -> [ProbeServerResult] {
            base.pingServersViaGID890(servers: servers, timeout: timeout, settings: settings)
        }

        func fetchSubscriptionViaUnprivilegedWorker(
            url: String,
            userAgent: SubscriptionUserAgent,
            extraHeaders: [(String, String)],
            timeout: TimeInterval
        ) -> Result<SubscriptionFetchResult, Error> {
            base.fetchSubscriptionViaUnprivilegedWorker(url: url, userAgent: userAgent, extraHeaders: extraHeaders, timeout: timeout)
        }
    }

    /// Pre-resolves unique non-IP hostnames from subscription links and JSON configs in parallel
    /// (bounded concurrency 16) so slow/dead domains do not stall import sequentially.
    private static func prewarmProber(
        links: [String],
        jsonConfigs: [[String: JSONValue]],
        base: BypassProbing
    ) -> BypassProbing {
        var uniqueHosts = Set<String>()
        for link in links {
            if let host = extractCandidateHost(fromLink: link), !host.isEmpty {
                var v4 = in_addr()
                if inet_pton(AF_INET, host, &v4) != 1 {
                    uniqueHosts.insert(host.lowercased())
                }
            }
        }
        for cfg in jsonConfigs {
            if let host = extractCandidateHost(fromXrayJSON: cfg), !host.isEmpty {
                var v4 = in_addr()
                if inet_pton(AF_INET, host, &v4) != 1 {
                    uniqueHosts.insert(host.lowercased())
                }
            }
        }
        guard !uniqueHosts.isEmpty else {
            return CachingProber(base: base, prewarmed: [:])
        }

        final class PrewarmState: @unchecked Sendable {
            let lock = NSLock()
            var resolved: [String: [String]] = [:]
            var nextIndex = 0
            var cancelled = false
        }

        let hostList = Array(uniqueHosts)
        let state = PrewarmState()
        let group = DispatchGroup()
        let workerCount = min(16, hostList.count)
        let queue = DispatchQueue.global(qos: .userInitiated)
        for _ in 0..<workerCount {
            group.enter()
            queue.async {
                defer { group.leave() }
                while true {
                    state.lock.lock()
                    if state.cancelled || state.nextIndex >= hostList.count {
                        state.lock.unlock()
                        return
                    }
                    let host = hostList[state.nextIndex]
                    state.nextIndex += 1
                    state.lock.unlock()

                    let ips = base.resolveHostIPv4(host)
                    state.lock.lock()
                    if !state.cancelled {
                        state.resolved[host] = ips
                    }
                    state.lock.unlock()
                }
            }
        }
        _ = group.wait(timeout: .now() + 3.0)
        state.lock.lock()
        state.cancelled = true
        var snapshot = state.resolved
        state.lock.unlock()
        for host in hostList where snapshot[host] == nil {
            snapshot[host] = []
        }
        return CachingProber(base: base, prewarmed: snapshot)
    }

    private static func extractCandidateHost(fromLink link: String) -> String? {
        let trimmed = link.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasPrefix("vmess://") {
            let b64 = String(trimmed.dropFirst("vmess://".count))
            let padded = b64.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            let rem = padded.count % 4
            let finalB64 = rem == 0 ? padded : padded + String(repeating: "=", count: 4 - rem)
            if let data = Data(base64Encoded: finalB64),
               let obj = try? JSONValue.parse(data: data).objectValue,
               let add = obj["add"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
               !add.isEmpty {
                return add
            }
            return nil
        }
        return URL(string: trimmed)?.host
    }

    private static func extractCandidateHost(fromXrayJSON cfg: [String: JSONValue]) -> String? {
        guard let outbounds = cfg["outbounds"]?.arrayValue else { return nil }
        for ob in outbounds {
            guard let settings = ob["settings"]?.objectValue else { continue }
            if let addr = settings["vnext"]?.arrayValue?.first?["address"]?.stringValue, !addr.isEmpty {
                return addr
            }
            if let addr = settings["servers"]?.arrayValue?.first?["address"]?.stringValue, !addr.isEmpty {
                return addr
            }
            if let addr = settings["address"]?.stringValue, !addr.isEmpty {
                return addr
            }
        }
        return nil
    }
}
