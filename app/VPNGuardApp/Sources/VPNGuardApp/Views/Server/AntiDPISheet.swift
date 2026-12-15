import SwiftUI
import VPNGuardSchema

/// Per-server anti-DPI masks (ADR 0008): TLS Fragment for TCP transports, UDP Noise for Hysteria 2.
/// Only the mask the transport supports is offered; the backend re-checks it and validates with Xray.
struct AntiDPISheet: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var vm: VPNGuardViewModel
    let server: ServerProfile

    @State private var fragmentOn: Bool
    @State private var fragment: TLSFragmentSettings
    @State private var noiseOn: Bool
    @State private var noise: UDPNoiseSettings
    /// Set when the backend could not reach the server with or without the change; the next
    /// apply of the same settings skips the check only after this explicit warning.
    @State private var unverified: (reason: String, fragment: AntiDPIChange<TLSFragmentSettings>, noise: AntiDPIChange<UDPNoiseSettings>)?

    private let info: AntiDPIInfo

    init(vm: VPNGuardViewModel, server: ServerProfile) {
        self.vm = vm
        self.server = server
        let info = server.antiDpi ?? AntiDPIInfo(applicability: .none)
        self.info = info
        _fragmentOn = State(initialValue: info.tlsFragment != nil)
        _fragment = State(initialValue: info.tlsFragment ?? .recommended)
        _noiseOn = State(initialValue: info.udpNoise != nil)
        _noise = State(initialValue: info.udpNoise ?? .recommended)
    }

    /// Mirrors the backend ranges (`XrayConfigBuilder.parseFragmentQueryParam` / `buildUDPNoiseMask`).
    static func isValidRange(_ raw: String, _ bounds: ClosedRange<Int>) -> Bool {
        let parts = raw.split(separator: "-", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count) else { return false }
        let vals = parts.compactMap { p -> Int? in
            guard !p.isEmpty, p.allSatisfy(\.isNumber), let n = Int(p), bounds.contains(n) else { return nil }
            return n
        }
        guard vals.count == parts.count else { return false }
        return vals.count == 1 || vals[0] <= vals[1]
    }

    private var fragmentValid: Bool {
        (fragment.packets == "tlshello" || Self.isValidRange(fragment.packets, 1...65535))
            && Self.isValidRange(fragment.length, 1...4096)
            && Self.isValidRange(fragment.interval, 0...10_000)
    }

    private var noiseValid: Bool {
        Self.isValidRange(noise.rand, 1...1200) && Self.isValidRange(noise.delay, 0...5000)
    }

    private var fragmentChange: AntiDPIChange<TLSFragmentSettings> {
        guard info.applicability == .tcp else { return .unchanged }
        if !fragmentOn { return info.tlsFragment == nil ? .unchanged : .off }
        return fragment == info.tlsFragment ? .unchanged : .set(fragment)
    }

    private var noiseChange: AntiDPIChange<UDPNoiseSettings> {
        guard info.applicability == .udp else { return .unchanged }
        if !noiseOn { return info.udpNoise == nil ? .unchanged : .off }
        return noise == info.udpNoise ? .unchanged : .set(noise)
    }

    private var canApply: Bool {
        let changed = fragmentChange != .unchanged || noiseChange != .unchanged
        let valid = (!fragmentOn || fragmentValid) && (!noiseOn || noiseValid)
        return changed && valid && !vm.isUpdatingServer
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 2) {
                Text(L("Защита от DPI"))
                    .font(VGTokens.Typography.sheetTitle)
                Text("«\(server.name)» · \(server.protocolDisplay)")
                    .font(VGTokens.Typography.caption)
                    .foregroundStyle(VGTokens.Colors.textSecondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(VGTokens.Spacing.sheetPadding)

            Divider().opacity(0.6)

            VStack(alignment: .leading, spacing: 14) {
                switch info.applicability {
                case .tcp:
                    fragmentSection
                case .udp:
                    noiseSection
                case .none:
                    Text(L("Для этого типа сервера маскировка недоступна: AmneziaWG использует собственные мусорные пакеты, а SOCKS/HTTP не содержат TLS-рукопожатия."))
                        .font(VGTokens.Typography.caption)
                        .foregroundStyle(VGTokens.Colors.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if server.relayServerId != nil && info.applicability == .tcp {
                    Text(L("Сервер работает через входной релей: цензор видит только релей, поэтому фрагментация применяется к нему, если у релея нет своей."))
                        .font(VGTokens.Typography.caption)
                        .foregroundStyle(VGTokens.Colors.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text(L("Перед сохранением VPNGuard проверяет связь с сервером с новыми настройками. Если сервер отвечает без них, но не отвечает с ними, настройки не сохраняются. Отключение защиты применяется без проверки."))
                    .font(VGTokens.Typography.caption)
                    .foregroundStyle(VGTokens.Colors.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                if server.isActive {
                    Text(L("Сервер активен: настройки будут проверены и применены сразу, при ошибке вернутся прежние."))
                        .font(VGTokens.Typography.caption)
                        .foregroundStyle(VGTokens.Colors.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let unverifiedNow = pendingUnverified {
                    Text(L("Связь не проверена: сервер недоступен и без этих настроек (%@). Ничего не сохранено. Можно повторить позже или применить без проверки — если сервер отбросит такие пакеты, соединение пропадёт, и защиту нужно будет отключить здесь же.", unverifiedNow.reason))
                        .font(VGTokens.Typography.caption)
                        .foregroundStyle(VGTokens.Colors.statusWarning)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(VGTokens.Spacing.sheetPadding)

            Divider().opacity(0.6)

            HStack {
                SakugaButton(L("Отмена"), variant: .secondary, impact: .light, compact: true) {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                Spacer()
                SakugaButton(
                    pendingUnverified == nil ? L("Применить") : L("Применить без проверки"),
                    variant: .primary,
                    impact: .high,
                    compact: true,
                    isLoading: vm.isUpdatingServer
                ) {
                    let f = fragmentChange
                    let n = noiseChange
                    let skipCheck = pendingUnverified != nil
                    Task {
                        switch await vm.setServerAntiDPI(id: server.id, tlsFragment: f, udpNoise: n, skipConnectivityCheck: skipCheck) {
                        case .applied:
                            dismiss()
                        case .unverified(let reason):
                            unverified = (reason, f, n)
                        case .failed:
                            unverified = nil
                        }
                    }
                }
                .disabled(!canApply)
            }
            .padding(VGTokens.Spacing.sheetPadding)
        }
        .frame(width: 520)
        .background(SakugaTheme.background)
    }

    /// The unverified warning only stands while the form still holds the settings it was about.
    private var pendingUnverified: (reason: String, fragment: AntiDPIChange<TLSFragmentSettings>, noise: AntiDPIChange<UDPNoiseSettings>)? {
        guard let unverified, unverified.fragment == fragmentChange, unverified.noise == noiseChange else { return nil }
        return unverified
    }

    @ViewBuilder
    private var fragmentSection: some View {
        Toggle(L("TLS Fragment — дробить TLS ClientHello на части"), isOn: $fragmentOn)
            .toggleStyle(.switch)
        Text(L("Помогает, когда DPI блокирует соединение по SNI в первом пакете. Немного замедляет установку соединения."))
            .font(VGTokens.Typography.caption)
            .foregroundStyle(VGTokens.Colors.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
        if info.reality {
            Text(L("Это REALITY-сервер: он уже имитирует настоящий TLS, фрагментация обычно не нужна и может сорвать рукопожатие. Включайте только если без неё соединение блокируется."))
                .font(VGTokens.Typography.caption)
                .foregroundStyle(VGTokens.Colors.statusWarning)
                .fixedSize(horizontal: false, vertical: true)
        }
        if fragmentOn {
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
                rangeRow(L("Пакеты"), text: $fragment.packets, hint: L("tlshello или диапазон"))
                rangeRow(L("Длина, байт"), text: $fragment.length, hint: "1–4096")
                rangeRow(L("Интервал, мс"), text: $fragment.interval, hint: "0–10000")
            }
            if !fragmentValid {
                invalidHint
            }
        }
    }

    @ViewBuilder
    private var noiseSection: some View {
        Toggle(L("UDP Noise — случайные пакеты перед соединением"), isOn: $noiseOn)
            .toggleStyle(.switch)
        Text(L("Сбивает сигнатурный анализ первых UDP-пакетов Hysteria 2. Добавляет небольшой трафик при каждом подключении."))
            .font(VGTokens.Typography.caption)
            .foregroundStyle(VGTokens.Colors.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
        if noiseOn {
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
                rangeRow(L("Размер, байт"), text: $noise.rand, hint: "1–1200")
                rangeRow(L("Задержка, мс"), text: $noise.delay, hint: "0–5000")
            }
            if !noiseValid {
                invalidHint
            }
        }
    }

    private var invalidHint: some View {
        Text(L("Укажите число или диапазон «мин-макс» в допустимых пределах."))
            .font(VGTokens.Typography.caption)
            .foregroundStyle(VGTokens.Colors.statusDanger)
    }

    private func rangeRow(_ title: String, text: Binding<String>, hint: String) -> some View {
        GridRow {
            Text(title)
                .font(VGTokens.Typography.caption)
            TextField(hint, text: text)
                .textFieldStyle(.roundedBorder)
                .font(VGTokens.Typography.monoCaption)
                .frame(width: 160)
        }
    }
}
