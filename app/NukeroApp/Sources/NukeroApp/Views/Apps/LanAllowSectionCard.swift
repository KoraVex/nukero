import SwiftUI

public struct LanAllowSectionCard: View {
    @Bindable var vm: NukeroViewModel
    @State private var newIP: String = ""
    @State private var newLabel: String = ""
    @State private var isExpanded: Bool = false

    public init(vm: NukeroViewModel) {
        self.vm = vm
    }

    private var trimmedIP: String {
        newIP.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isIPValidOrEmpty: Bool {
        trimmedIP.isEmpty || LanAllowValidator.isValidRFC1918HostIP(trimmedIP)
    }

    private var canAddHost: Bool {
        !trimmedIP.isEmpty &&
        LanAllowValidator.isValidRFC1918HostIP(trimmedIP) &&
        !vm.lanAllowStatus.hosts.contains(where: { $0.ip == trimmedIP }) &&
        !vm.isApplyingLanAllow
    }

    private var canAddGateway: Bool {
        guard let gw = vm.lanAllowStatus.defaultGateway,
              LanAllowValidator.isValidRFC1918HostIP(gw) else {
            return false
        }
        return !vm.lanAllowStatus.hosts.contains(where: { $0.ip == gw }) && !vm.isApplyingLanAllow
    }

    /// The sandboxed Nukero browser and CLI (GID 888) see no home-network device unless it is listed
    /// here. Folded by default; the technical limits live under «Технические детали».
    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            if isExpanded {
                expanded
                    .padding(.leading, 44)
                    .padding(.trailing, 14)
                    .padding(.bottom, 12)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(SakugaTheme.card))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(SakugaTheme.divider, lineWidth: 1.5))
    }

    private var header: some View {
        HStack(spacing: 10) {
            Button {
                withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) { isExpanded.toggle() }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 11, weight: .heavy))
                        .foregroundStyle(SakugaTheme.dim)
                        .rotationEffect(.degrees(isExpanded ? 0 : -90))
                        .frame(width: 14)
                    Image(systemName: "house")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(vm.lanAllowStatus.enabled ? VGTokens.Colors.statusProtected : SakugaTheme.dim)
                        .frame(width: 18)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(L("Песочница: доступ к роутеру и ТВ"))
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(SakugaTheme.ink)
                        Text(L("Браузер-песочница видит только эти устройства · %@", "\(vm.lanAllowStatus.hosts.count)"))
                            .font(.system(size: 12))
                            .foregroundStyle(SakugaTheme.dim)
                    }
                    Spacer(minLength: 8)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(isExpanded ? L("развёрнуто") : L("свёрнуто"))

            SakugaCompactToggle(isOn: Binding(
                get: { vm.lanAllowStatus.enabled },
                set: { next in
                    if next { withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) { isExpanded = true } }
                    Task { await vm.setLanAllowEnabled(next) }
                }
            ), label: L("Песочница: доступ к роутеру и ТВ"))
            .disabled(vm.isApplyingLanAllow)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    @ViewBuilder
    private var expanded: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !vm.lanAllowStatus.enabled && !vm.lanAllowStatus.hosts.isEmpty {
                Text(L("Доступ выключен: включите переключатель справа, чтобы разрешить выбранные устройства в песочнице."))
                    .font(VGTokens.Typography.caption)
                    .foregroundStyle(VGTokens.Colors.statusWarning)
            }

            if vm.lanAllowStatus.hosts.isEmpty {
                Text(L("Список устройств пуст."))
                    .font(VGTokens.Typography.caption)
                    .foregroundStyle(SakugaTheme.dim)
            } else {
                VStack(spacing: 0) {
                    ForEach(vm.lanAllowStatus.hosts) { host in
                        HStack(spacing: 10) {
                            Text(host.label.isEmpty ? L("Устройство") : host.label)
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(SakugaTheme.ink)
                            Text(host.ip)
                                .font(VGTokens.Typography.monoCaption.weight(.bold))
                                .foregroundStyle(SakugaTheme.dim)
                            Spacer()
                            Button {
                                Task { await vm.removeLanAllowHost(ip: host.ip) }
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 11, weight: .bold))
                                    .foregroundStyle(SakugaTheme.dim)
                                    .frame(width: 24, height: 24)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(vm.isApplyingLanAllow)
                            .help(L("Удалить %@", "\(host.ip)"))
                            .accessibilityLabel(L("Удалить %@", "\(host.ip)"))
                        }
                        .padding(.vertical, 5)
                        .overlay(alignment: .bottom) { Rectangle().fill(SakugaTheme.divider).frame(height: 1) }
                    }
                }
            }

            HStack(spacing: 8) {
                TextField(L("Адрес, напр. 192.168.1.50"), text: $newIP)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 180)
                    .onSubmit { if canAddHost { submitHost() } }
                TextField(L("Название, напр. ТВ-приставка"), text: $newLabel)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { if canAddHost { submitHost() } }
                SakugaButton(L("Добавить"), systemImage: "plus", variant: .secondary, impact: .light, compact: true) {
                    submitHost()
                }
                .disabled(!canAddHost)
                SakugaButton(
                    vm.isDiscoveringLanDevices ? L("Поиск...") : L("Найти в Wi-Fi"),
                    systemImage: vm.isDiscoveringLanDevices ? nil : "wifi",
                    variant: .secondary,
                    impact: .light,
                    compact: true,
                    isLoading: vm.isDiscoveringLanDevices
                ) {
                    Task { await vm.discoverLanDevices() }
                }
                .disabled(vm.isDiscoveringLanDevices)
                .help(L("Найти устройства в текущей локальной Wi-Fi подсети"))
            }

            if !isIPValidOrEmpty {
                Text(L("Нужен один адрес домашней сети: 10.x.x.x, 172.16–31.x.x или 192.168.x.x."))
                    .font(VGTokens.Typography.caption)
                    .foregroundStyle(VGTokens.Colors.statusDanger)
            }

            if canAddGateway, let gw = vm.lanAllowStatus.defaultGateway {
                Button(L("＋ Добавить роутер (%@)", "\(gw)")) {
                    Task { await vm.addDefaultGatewayToLanAllow() }
                }
                .buttonStyle(.plain)
                .font(VGTokens.Typography.captionStrong)
                .foregroundStyle(SakugaTheme.accentText)
            }

            if vm.hasDiscoveredLanDevices && !vm.isDiscoveringLanDevices {
                discovered
            }

            DisclosureGroup {
                VStack(alignment: .leading, spacing: 4) {
                    Text(L("Разрешены только одиночные RFC1918 IPv4 (10.x.x.x, 172.16–31.x.x, 192.168.x.x) без подсетей."))
                    Text(L("DNS-порты 53 и 853 закрыты всегда. Действует только для песочницы (GID 888), остальной трафик это не меняет."))
                    Text(L("Совет: ssh, adb и ping работают сразу; HTTP-клиентам (curl/fetch) в уже открытом терминале нужен перезапуск команды для обновления NO_PROXY."))
                }
                .font(.system(size: 12))
                .foregroundStyle(SakugaTheme.dim)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 4)
            } label: {
                Text(L("Технические детали"))
                    .font(VGTokens.Typography.captionStrong)
                    .foregroundStyle(SakugaTheme.dim)
            }
        }
    }

    private var discovered: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(L("Найденные устройства"))
                    .font(VGTokens.Typography.captionStrong)
                    .foregroundStyle(SakugaTheme.dim)
                if let subnet = vm.discoveredLanSubnet {
                    Text("(\(subnet))")
                        .font(VGTokens.Typography.monoCaption)
                        .foregroundStyle(SakugaTheme.dim)
                }
                Spacer()
                Button(L("Скрыть")) {
                    withAnimation(.snappy(duration: 0.2)) { vm.clearDiscoveredLanDevices() }
                }
                .buttonStyle(.plain)
                .font(VGTokens.Typography.caption)
                .foregroundStyle(SakugaTheme.dim)
            }
            if vm.discoveredLanDevices.isEmpty {
                Text(L("Устройства в локальной подсети не найдены."))
                    .font(VGTokens.Typography.caption)
                    .foregroundStyle(SakugaTheme.dim)
            } else {
                ForEach(vm.discoveredLanDevices) { device in
                    let isAlreadyAdded = vm.lanAllowStatus.hosts.contains(where: { $0.ip == device.ip })
                    HStack(spacing: 10) {
                        Text(device.suggestedLabel.isEmpty ? L("Устройство") : device.suggestedLabel)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(SakugaTheme.ink)
                            .lineLimit(1)
                        Text(device.ip)
                            .font(VGTokens.Typography.monoCaption.weight(.bold))
                            .foregroundStyle(SakugaTheme.dim)
                        if !device.services.isEmpty {
                            Text(device.services.joined(separator: ", "))
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(SakugaTheme.dim)
                                .lineLimit(1)
                        }
                        Spacer()
                        if isAlreadyAdded {
                            Text(L("Добавлено"))
                                .font(VGTokens.Typography.captionStrong)
                                .foregroundStyle(VGTokens.Colors.statusProtected)
                        } else {
                            Button(L("＋ Добавить")) {
                                Task { await vm.addLanAllowHost(ip: device.ip, label: device.suggestedLabel) }
                            }
                            .buttonStyle(.plain)
                            .font(VGTokens.Typography.captionStrong)
                            .foregroundStyle(SakugaTheme.accentText)
                            .disabled(vm.isApplyingLanAllow)
                        }
                    }
                    .padding(.vertical, 3)
                }
            }
        }
    }

    private func submitHost() {
        let ip = trimmedIP
        let label = newLabel
        Task {
            let added = await vm.addLanAllowHost(ip: ip, label: label)
            if added {
                newIP = ""
                newLabel = ""
            }
        }
    }
}
