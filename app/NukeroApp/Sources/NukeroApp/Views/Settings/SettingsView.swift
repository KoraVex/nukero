import AppKit
import NukeroSchema
import SwiftUI

/// One page of the Settings tab.
enum SettingsPage: String, CaseIterable, Identifiable {
    case general, appearance, notifications, data, about

    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: return L("Основное")
        case .appearance: return L("Вид")
        case .notifications: return L("Уведомления")
        case .data: return L("Данные")
        case .about: return L("О программе")
        }
    }
}

/// Settings section of the sidebar: one page per topic, switched by `SakugaTabs`.
struct SettingsView: View {
    @Bindable var vm: NukeroViewModel
    let openUpdates: () -> Void
    let openOnboarding: () -> Void

    static let repositoryURL = URL(string: "https://github.com/KoraVex/nukero")

    @SceneStorage("settingsPage") private var page: SettingsPage = .general

    @AppStorage("sakugaQuietMode") private var quietMode: Bool = false
    @AppStorage("showMenuBarTrafficSpeed") private var showMenuBarTrafficSpeed: Bool = false
    @AppStorage(AppAppearance.defaultsKey) private var appearanceRaw: String = AppAppearance.system.rawValue
    @AppStorage(SubscriptionAlertNotifier.enabledKey) private var warnAboutSubscriptionExpiry: Bool = true
    @AppStorage(NotificationPreferences.tunnelTransitionsKey) private var notifyTunnel: Bool = true
    @AppStorage(NotificationPreferences.failoverSwitchesKey) private var notifyFailover: Bool = true
    @AppStorage(FeedbackService.autoReportsKey) private var autoReports: Bool = false
    @AppStorage(UpdatePreferences.autoCheckKey) private var autoCheckUpdates: Bool = true
    @AppStorage(DockIconPreference.defaultsKey) private var showDockIcon: Bool = true
    @AppStorage(PingPreferences.targetKey) private var pingTargetRaw: String = PingSettings.default.target.rawValue
    @AppStorage(PingPreferences.timeoutKey) private var pingTimeoutSec: Int = PingSettings.defaultTimeoutSec

    @State private var languageChoice: AppLanguage = L10n.preference
    @State private var showingLanguageRestart: Bool = false
    @State private var showingBackupSheet: Bool = false
    @State private var showingLicenses: Bool = false
    @State private var showingUninstall: Bool = false
    @State private var showingClearTrafficHistory: Bool = false
    @AppStorage(TrafficHistoryRecorder.enabledKey) private var trafficHistoryEnabled: Bool = true

    var body: some View {
        VStack(spacing: 0) {
            VGPageHeader(title: L("Настройки"), subtitle: L("Как Nukero запускается, выглядит и сообщает о себе")) { EmptyView() }

            HStack {
                SakugaTabs(
                    items: SettingsPage.allCases.map { SakugaTabItem(id: $0, title: $0.title) },
                    selection: $page
                )
                .fixedSize()
                Spacer(minLength: 0)
            }
            .padding(.horizontal, VGTokens.Spacing.pagePadding)
            .padding(.bottom, VGPrimitives.Space.s8)

            ScrollView {
                VStack(alignment: .leading, spacing: VGTokens.Spacing.sectionGap) {
                    switch page {
                    case .general: generalPage
                    case .appearance: appearancePage
                    case .notifications: notificationsPage
                    case .data: dataPage
                    case .about: aboutPage
                    }
                }
                .padding(VGTokens.Spacing.pagePadding)
                .frame(maxWidth: 760, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .id(page)
        }
        .sakugaSheet(isPresented: $showingBackupSheet) { BackupSheet(vm: vm) }
        .sakugaSheet(isPresented: $showingLicenses) { LicensesSheet() }
        .sakugaSheet(isPresented: $showingUninstall) { UninstallSheet(vm: vm) }
        .alert(L("Очистить историю трафика?"), isPresented: $showingClearTrafficHistory) {
            Button(L("Отмена"), role: .cancel) {}
            Button(L("Очистить"), role: .destructive) {
                TrafficHistoryRecorder.shared.clear()
                vm.showToast(L("История трафика очищена"))
            }
        } message: {
            Text(L("Счётчики по дням и серверам удалятся с этого Mac. Отменить это нельзя."))
        }
        .alert(L("Перезапустить Nukero?"), isPresented: $showingLanguageRestart) {
            Button(L("Перезапустить")) { AppRelauncher.relaunch() }
            Button(L("Позже"), role: .cancel) {}
        } message: {
            Text(L("Язык интерфейса сменится после перезапуска приложения. Защита при этом не прерывается."))
        }
    }

    // MARK: - Pages

    private var generalPage: some View {
        card {
            toggleRow(L("Запуск при входе"), L("Nukero откроется в строке меню после входа в macOS"),
                      isOn: Binding(get: { vm.launchAtLogin }, set: { vm.setLaunchAtLogin($0) }))
            divider
            row(L("Язык интерфейса"), L("Меняется после перезапуска; защита не прерывается")) {
                SakugaDropdown(
                    options: AppLanguage.allCases.map { .init(id: $0, title: $0.menuTitle) },
                    selection: Binding(
                        get: { languageChoice },
                        set: { language in
                            guard language != languageChoice else { return }
                            languageChoice = language
                            L10n.setPreference(language)
                            showingLanguageRestart = true
                        }
                    ),
                    label: L("Язык интерфейса"),
                    width: 200
                )
            }
            divider
            HotkeySettingRow()
            divider
            row(L("Адрес для проверки серверов"), L("Куда идёт запрос при пинге серверов и «Проверить соединение»; принимается только ответ 204")) {
                SakugaDropdown(
                    options: PingProbeTarget.allCases.map { .init(id: $0, title: $0.title) },
                    selection: Binding(
                        get: { PingProbeTarget(rawValue: pingTargetRaw) ?? PingSettings.default.target },
                        set: { pingTargetRaw = $0.rawValue }
                    ),
                    label: L("Адрес для проверки серверов"),
                    width: 240
                )
            }
            divider
            row(L("Ожидание ответа"), L("Сколько ждать сервер при пинге; на медленной мобильной сети стоит увеличить")) {
                SakugaStepper(
                    value: Binding(
                        get: { PingSettings.timeoutRange.contains(pingTimeoutSec) ? pingTimeoutSec : PingSettings.defaultTimeoutSec },
                        set: { pingTimeoutSec = $0 }
                    ),
                    in: PingSettings.timeoutRange,
                    label: L("Ожидание ответа"),
                    format: { L("%@ с", "\($0)") }
                )
            }
        }
    }

    private var appearancePage: some View {
        card {
            row(L("Тема"), L("Светлая, тёмная или как настроено в macOS")) {
                SakugaSegmented(
                    items: AppAppearance.allCases.map { .init(id: $0, title: $0.title) },
                    selection: Binding(
                        get: { AppAppearance(rawValue: appearanceRaw) ?? .system },
                        set: { appearance in
                            appearanceRaw = appearance.rawValue
                            appearance.apply()
                        }
                    ),
                    label: L("Тема")
                )
                .fixedSize()
            }
            divider
            toggleRow(L("Сдержанные анимации"), L("Без взрывов, надписей-звуков и пружин; полезно на слабых Mac и для записи экрана"),
                      isOn: $quietMode)
            divider
            toggleRow(L("Скорость ↑/↓ в строке меню"), L("Показывает текущую скорость рядом со значком щита"),
                      isOn: $showMenuBarTrafficSpeed)
            divider
            toggleRow(L("Показывать в Dock"), L("Если выключить, Nukero останется только в строке меню — окно открывается через значок щита"),
                      isOn: Binding(
                          get: { showDockIcon },
                          set: { shown in
                              showDockIcon = shown
                              DockIconPreference.apply(showDockIcon: shown)
                          }
                      ))
        }
    }

    private var notificationsPage: some View {
        VStack(alignment: .leading, spacing: VGPrimitives.Space.s8) {
            card {
                toggleRow(L("Обрыв и восстановление туннеля"), L("Когда защита теряет связь с сервером и когда связь возвращается"),
                          isOn: $notifyTunnel)
                divider
                toggleRow(L("Автопереключение сервера"), L("Когда Nukero сам переходит на запасной сервер или возвращается"),
                          isOn: $notifyFailover)
                divider
                toggleRow(L("Окончание подписки"), L("За несколько дней до конца срока или трафика"),
                          isOn: $warnAboutSubscriptionExpiry)
            }
            Text(L("Если уведомления не приходят, разрешите их для Nukero в Системных настройках → Уведомления."))
                .font(VGTokens.Typography.caption)
                .foregroundStyle(SakugaTheme.dim)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var dataPage: some View {
        card {
            row(L("Резервная копия"), L("Серверы, подписки и правила в зашифрованном файле: сохраните его или восстановите из него")) {
                SakugaButton(L("Резервная копия…"), systemImage: "archivebox", variant: .secondary, impact: .light, compact: true, opensSheet: true) {
                    showingBackupSheet = true
                }
            }
            divider
            row(L("История трафика"), L("Сколько данных прошло по дням и серверам, только на этом Mac. Посещённые сайты не сохраняются")) {
                HStack(spacing: 10) {
                    SakugaButton(L("Очистить…"), systemImage: "trash", variant: .secondary, impact: .light, compact: true) {
                        showingClearTrafficHistory = true
                    }
                    SakugaCompactToggle(
                        isOn: Binding(
                            get: { trafficHistoryEnabled },
                            set: { TrafficHistoryRecorder.shared.setEnabled($0) }
                        ),
                        label: L("История трафика")
                    )
                }
            }
            divider
            toggleRow(L("Автоматически отправлять отчёты о сбоях и сводки ошибок"), L("Постоянный ID установки, ID события, версии, статистика и очищенные сведения об ошибках"),
                      isOn: $autoReports)
            divider
            toggleRow(L("Анонимная статистика использования"), L("Раз в день: случайный номер, версии, дни с защитой и счётчики сбоев"),
                      isOn: Binding(
                          get: { FeedbackService.shared.usageConsent == true },
                          set: { granted in
                              FeedbackService.shared.setUsageConsent(granted)
                              Task { await FeedbackService.shared.sendUsageIfDue() }
                          }
                      ))
            divider
            row(L("Оценить Nukero"), L("Пара слов помогает понять, что улучшать")) {
                SakugaButton(L("Написать отзыв"), systemImage: "star.bubble", variant: .secondary, impact: .light, compact: true, opensSheet: true) {
                    vm.showingFeedbackSheet = true
                }
            }
            divider
            row(L("Знакомство с Nukero"), L("Снова показать первые шаги: что защищает Nukero и как им пользоваться")) {
                SakugaButton(L("Пройти заново"), systemImage: "sparkles", variant: .secondary, impact: .light, compact: true, opensSheet: true) {
                    openOnboarding()
                }
            }
            divider
            row(L("Удалить Nukero"), L("Убирает защиту, системные компоненты и само приложение. Перед этим можно сохранить резервную копию")) {
                SakugaButton(L("Удалить Nukero…"), systemImage: "trash", variant: .danger, impact: .light, compact: true, opensSheet: true) {
                    showingUninstall = true
                }
            }
        }
    }

    private var aboutPage: some View {
        VStack(alignment: .leading, spacing: VGTokens.Spacing.sectionGap) {
            card {
                row(L("Nukero %@", NukeroVersion.current), L("Защищённое подключение с аварийным выключателем для macOS")) {
                    SakugaButton(L("Обновления"), systemImage: "arrow.triangle.2.circlepath", variant: .secondary, impact: .light, compact: true) {
                        openUpdates()
                    }
                }
                divider
                toggleRow(L("Проверять обновления автоматически"), L("Раз в день; устанавливается только то, что вы подтвердите"),
                          isOn: $autoCheckUpdates)
            }

            card {
                row(L("Исходный код"), L("Открытый проект под лицензией MIT")) {
                    SakugaButton(L("GitHub"), systemImage: "arrow.up.right.square", variant: .secondary, impact: .light, compact: true) {
                        if let url = Self.repositoryURL { NSWorkspace.shared.open(url) }
                    }
                }
                divider
                VStack(alignment: .leading, spacing: VGPrimitives.Space.s8) {
                    row(L("Встроенные компоненты"), L("Работают внутри Nukero и распространяются по своим лицензиям")) {
                        SakugaButton(L("Лицензии…"), systemImage: "doc.text", variant: .secondary, impact: .light, compact: true, opensSheet: true) {
                            showingLicenses = true
                        }
                    }
                    HStack(spacing: VGPrimitives.Space.s6) {
                        ForEach(["sing-box", "Xray-core", "AmneziaWG"], id: \.self) { name in
                            VGStatusBadge(name, tone: .neutral, showDot: false)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Building blocks

    private var divider: some View {
        Rectangle().fill(SakugaTheme.divider).frame(height: 1).accessibilityHidden(true)
    }

    private func card<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VGCard(padding: VGTokens.Spacing.cardPadding) {
            VStack(alignment: .leading, spacing: VGPrimitives.Space.s12) {
                content()
            }
        }
    }

    private func row<Trailing: View>(_ title: String, _ subtitle: String, @ViewBuilder trailing: () -> Trailing) -> some View {
        HStack(alignment: .center, spacing: VGPrimitives.Space.s12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(VGTokens.Typography.bodyEmphasis)
                    .foregroundStyle(SakugaTheme.ink)
                Text(subtitle)
                    .font(VGTokens.Typography.caption)
                    .foregroundStyle(SakugaTheme.dim)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: VGPrimitives.Space.s12)
            trailing()
        }
    }

    private func toggleRow(_ title: String, _ subtitle: String, isOn: Binding<Bool>) -> some View {
        row(title, subtitle) {
            SakugaCompactToggle(isOn: isOn, label: title)
        }
    }
}
