import SwiftUI

/// Pure decision helper for whether first-launch onboarding should be shown.
public enum OnboardingPolicy {
    public static let completedKey = "onboardingCompleted"

    /// Users upgrading from 4.0.x already have the backend installed and at least one server:
    /// they must never see onboarding and should have `onboardingCompleted` marked automatically.
    public static func shouldShow(
        completed: Bool,
        backendInstalled: Bool,
        serversEmpty: Bool
    ) -> Bool {
        if completed { return false }
        if backendInstalled && !serversEmpty { return false }
        return true
    }
}

/// Three-step first-launch onboarding reusing `BackendSetupCard` and `ServerConfigInputField`.
struct OnboardingView: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var vm: NukeroViewModel
    private let releaseUpdater = GitHubReleaseUpdater.shared

    enum Step: Int, CaseIterable {
        case installBackend = 0
        case addServer = 1
        case enableProtection = 2
    }

    @State private var step: Step
    @State private var serverInput: String = ""
    @State private var retry = ServerImportRetry()
    @State private var isImporting: Bool = false

    init(vm: NukeroViewModel) {
        self.vm = vm
        let initialStep: Step = GitHubReleaseUpdater.shared.backendInstalled
            ? (vm.servers.isEmpty ? .addServer : .enableProtection)
            : .installBackend
        _step = State(initialValue: initialStep)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
                .padding(VGTokens.Spacing.sheetPadding)

            Divider().overlay(SakugaTheme.divider)

            VStack(alignment: .leading, spacing: 16) {
                stepIndicator

                switch step {
                case .installBackend:
                    backendStep
                case .addServer:
                    serverStep
                case .enableProtection:
                    enableStep
                }
            }
            .padding(VGTokens.Spacing.sheetPadding)

            Divider().overlay(SakugaTheme.divider)

            footer
                .padding(VGTokens.Spacing.sheetPadding)
        }
        .frame(width: 580)
        .background(SakugaTheme.background)
        .onChange(of: releaseUpdater.backendInstalled) { _, installed in
            if installed && step == .installBackend {
                step = vm.servers.isEmpty ? .addServer : .enableProtection
            }
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "shield.lefthalf.filled")
                .font(.title2)
                .foregroundStyle(VGTokens.Colors.accentPrimary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(L("Добро пожаловать в Nukero"))
                    .font(VGTokens.Typography.sheetTitle)
                Text(L("Для настройки нужны права администратора и сервер или подписка"))
                    .font(VGTokens.Typography.caption)
                    .foregroundStyle(VGTokens.Colors.textSecondary)
            }
            Spacer()
        }
    }

    private var stepIndicator: some View {
        HStack(spacing: 8) {
            stepPill(title: L("1. Защита"), active: step == .installBackend, done: step.rawValue > 0)
            stepPill(title: L("2. Сервер"), active: step == .addServer, done: step.rawValue > 1)
            stepPill(title: L("3. Запуск"), active: step == .enableProtection, done: false)
            Spacer()
        }
    }

    private func stepPill(title: String, active: Bool, done: Bool) -> some View {
        VGStatusBadge(
            title,
            tone: done ? .protected : .neutral,
            showDot: active || done
        )
        .opacity(active || done ? 1.0 : 0.55)
    }

    @ViewBuilder
    private var backendStep: some View {
        if releaseUpdater.backendInstalled {
            VGCard(padding: 16, accentBorder: VGTokens.Colors.statusProtected.opacity(0.6)) {
                HStack(spacing: 10) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(VGTokens.Colors.statusProtected)
                        .accessibilityHidden(true)
                    Text(L("Системные компоненты уже установлены."))
                        .font(VGTokens.Typography.bodyEmphasis)
                }
            }
        } else {
            BackendSetupCard(vm: vm)
        }
    }

    private var serverStep: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L("Добавьте первый сервер или подписку"))
                .font(VGTokens.Typography.cardTitle)
            Text(L("Вставьте ссылку (vless://, trojan://, vmess://, ss://, vpn://), URL подписки (https://), перетащите .conf или распознайте QR-код."))
                .font(VGTokens.Typography.caption)
                .foregroundStyle(VGTokens.Colors.textSecondary)

            ServerConfigInputField(text: $serverInput)
                .disabled(isImporting)
            ServerImportPreview(text: serverInput)
        }
    }

    private var enableStep: some View {
        VGCard(padding: 18) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 10) {
                    Image(systemName: vm.isProtectionActive ? "checkmark.shield.fill" : "shield.lefthalf.filled")
                        .font(.title2)
                        .foregroundStyle(vm.isProtectionActive ? VGTokens.Colors.statusProtected : VGTokens.Colors.accentPrimary)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(vm.isProtectionActive ? L("Защита активна") : L("Всё готово к запуску"))
                            .font(VGTokens.Typography.cardTitle)
                        Text(L("Правила определяют, какие соединения идут через VPN. Исключения и пауза допускают прямой доступ к сети."))
                            .font(VGTokens.Typography.caption)
                            .foregroundStyle(VGTokens.Colors.textSecondary)
                    }
                }
            }
        }
    }

    private var footer: some View {
        HStack {
            SakugaButton(L("Пропустить"), variant: .secondary, impact: .light, compact: true) {
                completeOnboarding()
            }
            Spacer()

            switch step {
            case .installBackend:
                if releaseUpdater.backendInstalled {
                    SakugaButton(L("Далее"), variant: .primary, impact: .medium, compact: true) {
                        step = vm.servers.isEmpty ? .addServer : .enableProtection
                    }
                }
            case .addServer:
                let canSubmit = ServerImportFormat.isSubmittable(serverInput)
                SakugaButton(
                    L("Добавить и продолжить"),
                    variant: .primary,
                    impact: .high,
                    compact: true,
                    isLoading: isImporting
                ) {
                    importFromOnboarding()
                }
                .disabled(!canSubmit || isImporting)
            case .enableProtection:
                SakugaButton(
                    vm.isProtectionActive ? L("Перейти в Nukero") : L("Включить защиту"),
                    variant: .primary,
                    impact: .high,
                    compact: true,
                    isLoading: vm.isTogglingPower
                ) {
                    if vm.isProtectionActive {
                        completeOnboarding()
                    } else {
                        Task {
                            await vm.enableProtection()
                            if vm.isProtectionActive { completeOnboarding() }
                        }
                    }
                }
            }
        }
    }

    private func importFromOnboarding() {
        let text = serverInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !isImporting, !text.isEmpty else { return }
        isImporting = true
        let isSub = ServerImportFormat.detect(text) == .subscription
        Task {
            let ok: Bool
            if isSub {
                ok = await vm.importSubscription(url: text)
            } else {
                ok = await retry.connect(text: text, name: nil, controller: vm.serverFailoverController)
            }
            isImporting = false
            if ok {
                step = .enableProtection
            }
        }
    }

    private func completeOnboarding() {
        UserDefaults.standard.set(true, forKey: OnboardingPolicy.completedKey)
        dismiss()
    }
}
