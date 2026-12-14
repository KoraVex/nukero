import SwiftUI
import AppKit

struct TrafficProcessIconView: View {
    let path: String?
    let isProxy: Bool

    var body: some View {
        if let path, let appRange = path.range(of: ".app") {
            let appBundlePath = String(path[..<appRange.upperBound])
            if let cachedIcon = AppIconCache.shared.icon(forAppPath: appBundlePath) {
                Image(nsImage: cachedIcon)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
            } else {
                fallbackProcessIcon
            }
        } else {
            fallbackProcessIcon
        }
    }

    private var fallbackProcessIcon: some View {
        Image(systemName: isProxy ? "shield.fill" : "globe")
            .font(VGTokens.Typography.iconMedium)
            .foregroundStyle(isProxy ? VGTokens.Colors.accentPrimary : VGTokens.Colors.statusProtected)
            .accessibilityHidden(true)
    }
}

struct TrafficRouteSwitcherControl: View {
    @Bindable var vm: VPNGuardViewModel
    let host: String
    let processPath: String?
    let isProxy: Bool
    let hasDomain: Bool
    let hasPath: Bool

    var body: some View {
        if hasDomain || hasPath {
            HStack(spacing: 2) {
                Button {
                    guard !isProxy else { return }
                    Task {
                        if hasDomain {
                            await vm.upsertDomainRule(domain: host, action: .proxy, applyImmediately: true)
                        } else if let p = processPath {
                            await vm.upsertAppRule(processPath: p, action: .proxy, applyImmediately: true)
                        }
                    }
                } label: {
                    Text(L("Туннель"))
                        .font(VGTokens.Typography.badge)
                        .padding(.horizontal, VGPrimitives.Space.s8)
                        .padding(.vertical, VGPrimitives.Space.s4)
                        .background(
                            RoundedRectangle(cornerRadius: VGTokens.Radius.mini, style: .continuous)
                                .fill(isProxy ? VGTokens.Colors.accentPrimary.opacity(0.22) : .clear)
                        )
                        .foregroundStyle(isProxy ? VGTokens.Colors.accentPrimary : VGTokens.Colors.textSecondary)
                }
                .buttonStyle(.borderless)
                .disabled(vm.isApplyingRules)
                .help(isProxy ? L("Маршрут: через туннель") : (hasDomain ? L("Переключить %@ через туннель", "\(host)") : L("Переключить процесс через туннель")))
                .accessibilityLabel(hasDomain ? L("Направить %@ через туннель", "\(host)") : L("Направить процесс через туннель"))

                Button {
                    guard isProxy else { return }
                    Task {
                        if hasDomain {
                            await vm.upsertDomainRule(domain: host, action: .direct, applyImmediately: true)
                        } else if let p = processPath {
                            await vm.upsertAppRule(processPath: p, action: .direct, applyImmediately: true)
                        }
                    }
                } label: {
                    Text(L("Напрямую"))
                        .font(VGTokens.Typography.badge)
                        .padding(.horizontal, VGPrimitives.Space.s8)
                        .padding(.vertical, VGPrimitives.Space.s4)
                        .background(
                            RoundedRectangle(cornerRadius: VGTokens.Radius.mini, style: .continuous)
                                .fill(!isProxy ? VGTokens.Colors.statusProtected.opacity(0.22) : .clear)
                        )
                        .foregroundStyle(!isProxy ? VGTokens.Colors.statusProtected : VGTokens.Colors.textSecondary)
                }
                .buttonStyle(.borderless)
                .disabled(vm.isApplyingRules)
                .help(!isProxy ? L("Маршрут: напрямую") : (hasDomain ? L("Переключить %@ напрямую", "\(host)") : L("Переключить процесс напрямую")))
                .accessibilityLabel(hasDomain ? L("Направить %@ напрямую", "\(host)") : L("Направить процесс напрямую"))
            }
            .padding(2)
            .sakugaSurface(
                cornerRadius: VGTokens.Radius.badge,
                borderWidth: 1.5,
                borderColor: SakugaTheme.ink,
                shadowColor: SakugaTheme.softShadow,
                shadowOffset: CGSize(width: 1, height: 1.5),
                backgroundColor: VGTokens.Colors.surfaceLevel2
            )
            .fixedSize()
        } else {
            VGStatusBadge(isProxy ? L("Туннель") : L("Напрямую"), tone: isProxy ? .accent : .protected, showDot: true)
        }
    }
}

struct TrafficRuleContextMenuItems: View {
    @Bindable var vm: VPNGuardViewModel
    let host: String
    let processPath: String?

    var body: some View {
        if VPNGuardViewModel.isValidDomainHost(host) {
            Section(L("Домен: %@", "\(host)")) {
                Button(L("Домен «%@» → Через VPN", "\(host)")) {
                    Task { await vm.upsertDomainRule(domain: host, action: .proxy, applyImmediately: true) }
                }
                Button(L("Домен «%@» → Напрямую (Direct)", "\(host)")) {
                    Task { await vm.upsertDomainRule(domain: host, action: .direct, applyImmediately: true) }
                }
                Button(L("Домен «%@» → Заблокировать", "\(host)")) {
                    Task { await vm.upsertDomainRule(domain: host, action: .block, applyImmediately: true) }
                }

                if let root = VPNGuardViewModel.rootDomain(from: host), root != host.lowercased() {
                    Button(L("Весь «%@» → Через VPN", "\(root)")) {
                        Task { await vm.upsertDomainRule(domain: root, action: .proxy, applyImmediately: true) }
                    }
                    Button(L("Весь «%@» → Напрямую (Direct)", "\(root)")) {
                        Task { await vm.upsertDomainRule(domain: root, action: .direct, applyImmediately: true) }
                    }
                }
            }
        }

        if let path = processPath, !path.isEmpty {
            let target = VPNGuardViewModel.canonicalProcessTarget(from: path)
            Section(L("Приложение: %@", "\(target.name)")) {
                Button(L("Приложение «%@» → Через VPN", "\(target.name)")) {
                    Task { await vm.upsertAppRule(processPath: path, action: .proxy, applyImmediately: true) }
                }
                Button(L("Приложение «%@» → Напрямую (Direct)", "\(target.name)")) {
                    Task { await vm.upsertAppRule(processPath: path, action: .direct, applyImmediately: true) }
                }
                Button(L("Приложение «%@» → Заблокировать", "\(target.name)")) {
                    Task { await vm.upsertAppRule(processPath: path, action: .block, applyImmediately: true) }
                }
                Button(L("Копировать путь (%@)", "\(target.path)")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(target.path, forType: .string)
                    vm.showToast(L("Путь скопирован в буфер"), isError: false)
                }
            }
        }

        if !host.isEmpty && host != "—" {
            Button(L("Копировать хост (%@)", "\(host)")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(host, forType: .string)
                vm.showToast(L("Хост скопирован"), isError: false)
            }
        }
    }
}
