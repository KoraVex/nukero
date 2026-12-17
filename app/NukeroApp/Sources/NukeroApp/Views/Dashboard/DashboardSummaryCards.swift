import NukeroSchema
import SwiftUI

/// How many enabled rules send programs and sites around the VPN or block them.
struct RulesDigest: Equatable {
    var appsDirect = 0
    var appsBlocked = 0
    var sitesDirect = 0
    var sitesBlocked = 0
    /// Presets the user turned on, in plain words.
    var presets: [String] = []

    init(_ rules: UserRules) {
        for app in rules.apps where app.enabled {
            if app.action == .direct { appsDirect += 1 }
            if app.action == .block { appsBlocked += 1 }
        }
        for site in rules.domains where site.enabled {
            if site.action == .direct { sitesDirect += 1 }
            if site.action == .block { sitesBlocked += 1 }
        }
        if rules.presets.ruDirect { presets.append(L("Сервисы РФ напрямую")) }
        if rules.presets.blockAds { presets.append(L("Блокировка рекламы")) }
    }

    var hasApps: Bool { appsDirect + appsBlocked > 0 }
    var hasSites: Bool { sitesDirect + sitesBlocked > 0 }
    var isEmpty: Bool { !hasApps && !hasSites && presets.isEmpty }
}

/// Traffic and term of the subscription the active server came from.
struct SubscriptionDigest: Equatable {
    let name: String
    let used: Int64
    let total: Int64?
    let expiry: Date?

    init?(servers: [ServerProfile], subscriptions: [SubscriptionInfo]) {
        guard let subscriptionId = servers.first(where: \.isActive)?.subscriptionId,
              let subscription = subscriptions.first(where: { $0.id == subscriptionId }),
              let info = subscription.userInfo else { return nil }
        let total = (info.total ?? 0) > 0 ? info.total : nil
        let expiry = (info.expire ?? 0) > 0 ? Date(timeIntervalSince1970: TimeInterval(info.expire ?? 0)) : nil
        guard total != nil || expiry != nil else { return nil }
        name = subscription.name
        used = info.usedBytes
        self.total = total
        self.expiry = expiry
    }

    var ratio: Double {
        guard let total, total > 0 else { return 0 }
        return min(1, max(0, Double(used) / Double(total)))
    }

    func daysLeft(now: Date = Date()) -> Int? {
        guard let expiry else { return nil }
        return max(0, Calendar.current.dateComponents([.day], from: now, to: expiry).day ?? 0)
    }
}

struct DashboardSummaryCards: View {
    @Bindable var vm: NukeroViewModel

    var body: some View {
        let subscription = SubscriptionDigest(servers: vm.servers, subscriptions: vm.subscriptions)
        let rules = RulesDigest(vm.rules)
        if subscription != nil || !rules.isEmpty {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: VGTokens.Spacing.sectionGap) { cards(subscription, rules) }
                VStack(spacing: VGTokens.Spacing.sectionGap) { cards(subscription, rules) }
            }
        }
    }

    @ViewBuilder
    private func cards(_ subscription: SubscriptionDigest?, _ rules: RulesDigest) -> some View {
        if let subscription { subscriptionCard(subscription).frame(minWidth: 320, maxWidth: .infinity) }
        if !rules.isEmpty { rulesCard(rules).frame(minWidth: 320, maxWidth: .infinity) }
    }

    private func subscriptionCard(_ sub: SubscriptionDigest) -> some View {
        VGCard(padding: VGTokens.Spacing.cardPadding) {
            VStack(alignment: .leading, spacing: VGPrimitives.Space.s8) {
                HStack(spacing: VGPrimitives.Space.s8) {
                    Text(L("Подписка «%@»", sub.name))
                        .font(VGTokens.Typography.bodyEmphasis)
                        .foregroundStyle(VGTokens.Colors.textPrimary)
                        .lineLimit(1)
                    Spacer(minLength: VGPrimitives.Space.s8)
                    SakugaButton(L("Подписки"), variant: .secondary, impact: .light, compact: true) {
                        vm.requestedNavigationSection = .server
                    }
                }
                if let total = sub.total {
                    ZStack(alignment: .leading) {
                        Capsule().fill(SakugaTheme.track)
                        GeometryReader { geo in
                            Capsule()
                                .fill(sub.ratio > 0.9 ? VGTokens.Colors.statusWarning : SakugaTheme.primary)
                                .frame(width: geo.size.width * sub.ratio)
                        }
                    }
                    .frame(height: 8)
                    .accessibilityHidden(true)
                    HStack {
                        Text(L("Использовано %@ из %@", VGFormatters.formatBytes(sub.used), VGFormatters.formatBytes(total)))
                        Spacer(minLength: VGPrimitives.Space.s8)
                        if let expiry = sub.expiry { Text(expiryText(expiry, days: sub.daysLeft())) }
                    }
                    .font(VGTokens.Typography.caption)
                    .foregroundStyle(VGTokens.Colors.textSecondary)
                    .lineLimit(1)
                } else if let expiry = sub.expiry {
                    Text(expiryText(expiry, days: sub.daysLeft()))
                        .font(VGTokens.Typography.caption)
                        .foregroundStyle(VGTokens.Colors.textSecondary)
                }
            }
        }
    }

    private func expiryText(_ expiry: Date, days: Int?) -> String {
        let date = expiry.formatted(.dateTime.day().month(.wide))
        guard let days, expiry > Date() else { return L("Истекла %@", date) }
        return L("Осталось дней: %@ · до %@", "\(days)", date)
    }

    private func rulesCard(_ rules: RulesDigest) -> some View {
        VGCard(padding: VGTokens.Spacing.cardPadding) {
            VStack(alignment: .leading, spacing: VGPrimitives.Space.s8) {
                Text(L("Ваши правила"))
                    .font(VGTokens.Typography.bodyEmphasis)
                    .foregroundStyle(VGTokens.Colors.textPrimary)
                if rules.hasApps {
                    rulesRow(L("Программы"), direct: rules.appsDirect, blocked: rules.appsBlocked, section: .apps)
                }
                if rules.hasSites {
                    rulesRow(L("Сайты"), direct: rules.sitesDirect, blocked: rules.sitesBlocked, section: .websites)
                }
                if !rules.presets.isEmpty {
                    Text(L("Включено: %@", rules.presets.joined(separator: ", ")))
                        .font(VGTokens.Typography.caption)
                        .foregroundStyle(VGTokens.Colors.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func rulesRow(_ title: String, direct: Int, blocked: Int, section: NavigationSection) -> some View {
        HStack(spacing: VGPrimitives.Space.s8) {
            Text(title)
                .font(VGTokens.Typography.body)
                .foregroundStyle(VGTokens.Colors.textPrimary)
            Spacer(minLength: VGPrimitives.Space.s8)
            if direct > 0 { VGStatusBadge(L("мимо VPN: %@", "\(direct)"), tone: .warning, showDot: false) }
            if blocked > 0 { VGStatusBadge(L("заблокировано: %@", "\(blocked)"), tone: .danger, showDot: false) }
            SakugaButton(L("Открыть"), variant: .secondary, impact: .light, compact: true) {
                vm.requestedNavigationSection = section
            }
            .accessibilityLabel(L("Открыть: %@", title))
        }
    }
}
