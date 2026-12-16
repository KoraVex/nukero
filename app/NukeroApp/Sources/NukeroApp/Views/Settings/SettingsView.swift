import NukeroSchema
import SwiftUI

/// Settings section of the sidebar: general, global hotkey, backup, appearance, menu bar, updates and feedback.
struct SettingsView: View {
    @Bindable var vm: NukeroViewModel
    let openUpdates: () -> Void

    @AppStorage("sakugaQuietMode") private var quietMode: Bool = false
    @AppStorage("showMenuBarTrafficSpeed") private var showMenuBarTrafficSpeed: Bool = false
    @AppStorage(SubscriptionAlertNotifier.enabledKey) private var warnAboutSubscriptionExpiry: Bool = true
    @AppStorage(FeedbackService.autoReportsKey) private var autoReports: Bool = false
    @State private var languageChoice: AppLanguage = L10n.preference
    @State private var showingLanguageRestart: Bool = false
    @State private var showingHotkeySettings: Bool = false
    @State private var showingBackupSheet: Bool = false

    var body: some View {
        VStack(spacing: 0) {
            VGPageHeader(title: L("Настройки"), subtitle: L("Как Nukero запускается, выглядит и сообщает о себе")) { EmptyView() }

            ScrollView {
                VStack(alignment: .leading, spacing: VGTokens.Spacing.sectionGap) {
                    section(L("Общие")) {
                        toggleRow(L("Запуск при входе"), L("Nukero откроется в строке меню после входа в macOS"),
                                  isOn: Binding(get: { vm.launchAtLogin }, set: { vm.setLaunchAtLogin($0) }))
                        divider
                        row(L("Язык интерфейса"), L("Меняется после перезапуска; защита не прерывается")) {
                            Picker(L("Язык интерфейса"), selection: Binding(
                                get: { languageChoice },
                                set: { language in
                                    guard language != languageChoice else { return }
                                    languageChoice = language
                                    L10n.setPreference(language)
                                    showingLanguageRestart = true
                                }
                            )) {
                                ForEach(AppLanguage.allCases) { Text($0.menuTitle).tag($0) }
                            }
                            .labelsHidden()
                            .pickerStyle(.menu)
                            .fixedSize()
                        }
                    }

                    section(L("Горячая клавиша")) {
                        row(L("Включить или выключить защиту"), L("Работает в любом приложении, даже когда окно Nukero закрыто")) {
                            HStack(spacing: VGPrimitives.Space.s10) {
                                HotkeyKeycaps(display: GlobalHotkeyManager.shared.shortcut.display,
                                              isEnabled: GlobalHotkeyManager.shared.isEnabled)
                                SakugaButton(L("Настроить"), variant: .secondary, impact: .light, compact: true, opensSheet: true) {
                                    showingHotkeySettings = true
                                }
                            }
                        }
                        if !GlobalHotkeyManager.shared.isEnabled {
                            Text(L("Сейчас выключена — включите её в настройке сочетания."))
                                .font(VGTokens.Typography.caption)
                                .foregroundStyle(SakugaTheme.dim)
                        }
                    }

                    section(L("Резервная копия")) {
                        row(L("Серверы, подписки и правила"), L("Зашифрованный файл: сохраните его или восстановите из него")) {
                            SakugaButton(L("Резервная копия…"), systemImage: "archivebox", variant: .secondary, impact: .light, compact: true, opensSheet: true) {
                                showingBackupSheet = true
                            }
                        }
                    }

                    section(L("Внешний вид")) {
                        toggleRow(L("Сдержанные анимации"), L("Без взрывов, надписей-звуков и пружин; полезно на слабых Mac и для записи экрана"),
                                  isOn: $quietMode)
                    }

                    section(L("Строка меню и уведомления")) {
                        toggleRow(L("Скорость ↑/↓ в строке меню"), L("Показывает текущую скорость рядом со значком щита"),
                                  isOn: $showMenuBarTrafficSpeed)
                        divider
                        toggleRow(L("Предупреждать об окончании подписки"), L("За несколько дней до конца срока или трафика"),
                                  isOn: $warnAboutSubscriptionExpiry)
                    }

                    section(L("Обновления и отзывы")) {
                        row(L("Версия %@", NukeroVersion.current), L("Проверка новых версий и системных компонентов")) {
                            SakugaButton(L("Обновления"), systemImage: "arrow.triangle.2.circlepath", variant: .secondary, impact: .light, compact: true) {
                                openUpdates()
                            }
                        }
                        divider
                        toggleRow(L("Отправлять отчёты о сбоях автоматически"), L("Без адресов серверов, ключей и личных путей"),
                                  isOn: $autoReports)
                        divider
                        row(L("Оценить Nukero"), L("Пара слов помогает понять, что улучшать")) {
                            SakugaButton(L("Написать отзыв"), systemImage: "star.bubble", variant: .secondary, impact: .light, compact: true, opensSheet: true) {
                                vm.showingFeedbackSheet = true
                            }
                        }
                    }
                }
                .padding(VGTokens.Spacing.pagePadding)
                .frame(maxWidth: 760, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .sheet(isPresented: $showingHotkeySettings) {
            HotkeySettingsSheet(vm: vm)
        }
        .sheet(isPresented: $showingBackupSheet) {
            BackupSheet(vm: vm)
        }
        .alert(L("Перезапустить Nukero?"), isPresented: $showingLanguageRestart) {
            Button(L("Перезапустить")) { AppRelauncher.relaunch() }
            Button(L("Позже"), role: .cancel) {}
        } message: {
            Text(L("Язык интерфейса сменится после перезапуска приложения. Защита при этом не прерывается."))
        }
    }

    private var divider: some View {
        Rectangle().fill(SakugaTheme.divider).frame(height: 1).accessibilityHidden(true)
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: VGPrimitives.Space.s8) {
            Text(title)
                .font(VGTokens.Typography.sectionTitle)
                .foregroundStyle(SakugaTheme.ink)
                .accessibilityAddTraits(.isHeader)
            VGCard(padding: VGTokens.Spacing.cardPadding) {
                VStack(alignment: .leading, spacing: VGPrimitives.Space.s12) {
                    content()
                }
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
