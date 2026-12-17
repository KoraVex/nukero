import SwiftUI

/// Settings → Данные → «Удалить Nukero…»: says plainly what goes and what stays, offers a backup
/// first, then runs the bundled uninstaller behind the administrator prompt (`AppUninstaller`).
struct UninstallSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var vm: NukeroViewModel

    @State private var uninstaller = AppUninstaller()
    @State private var showingBackupSheet: Bool = false

    static var removedItems: [String] { [
        L("Защита и аварийный выключатель: фоновые службы и правила брандмауэра"),
        L("Серверы, подписки, правила и журналы Nukero"),
        L("Системные компоненты в /usr/local и разрешения администратора"),
        L("Приложение Nukero из папки «Программы»")
    ] }

    static var keptItems: [String] { [
        L("Резервные копии, которые вы сохранили"),
        L("Запасная копия списка серверов в папке ~/.nukero-backup"),
        L("Ваши файлы и другие программы")
    ] }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text(L("Удалить Nukero?"))
                    .font(VGTokens.Typography.sheetTitle)
                    .foregroundStyle(SakugaTheme.ink)
                Text(L("После удаления интернет снова пойдёт напрямую, без защищённого подключения."))
                    .font(VGTokens.Typography.caption)
                    .foregroundStyle(SakugaTheme.dim)
                    .fixedSize(horizontal: false, vertical: true)
            }

            list(title: L("Будет удалено"), items: Self.removedItems, systemImage: "trash", tint: VGTokens.Colors.statusDanger)
            list(title: L("Останется"), items: Self.keptItems, systemImage: "checkmark.circle", tint: VGTokens.Colors.statusProtected)

            VGCard(padding: VGPrimitives.Space.s12) {
                HStack(alignment: .center, spacing: VGPrimitives.Space.s12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L("Сначала сохраните резервную копию"))
                            .font(VGTokens.Typography.bodyEmphasis)
                            .foregroundStyle(SakugaTheme.ink)
                        Text(L("Пригодится, если вы установите Nukero снова: серверы и правила вернутся одним файлом"))
                            .font(VGTokens.Typography.caption)
                            .foregroundStyle(SakugaTheme.dim)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: VGPrimitives.Space.s12)
                    SakugaButton(L("Резервная копия…"), systemImage: "archivebox", variant: .secondary, impact: .light, compact: true, opensSheet: true) {
                        showingBackupSheet = true
                    }
                    .disabled(uninstaller.isRunning)
                }
            }

            if uninstaller.isRunning {
                Text(L("Удаляем… Подтвердите действие паролем администратора. Когда всё закончится, Nukero закроется."))
                    .font(VGTokens.Typography.caption)
                    .foregroundStyle(SakugaTheme.dim)
                    .fixedSize(horizontal: false, vertical: true)
            } else if case .failed(let message) = uninstaller.phase {
                Text(message)
                    .font(VGTokens.Typography.caption)
                    .foregroundStyle(VGTokens.Colors.statusWarning)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Spacer()
                SakugaButton(L("Отмена"), variant: .secondary, impact: .light, compact: true) {
                    dismiss()
                }
                .disabled(uninstaller.isRunning)
                .keyboardShortcut(.cancelAction)
                SakugaButton(L("Удалить Nukero"), systemImage: "trash", variant: .danger, impact: .high, compact: true, isLoading: uninstaller.isRunning) {
                    Task { await uninstaller.uninstall() }
                }
                .disabled(uninstaller.isRunning)
            }
        }
        .padding(VGTokens.Spacing.sheetPadding)
        .frame(width: 480)
        .interactiveDismissDisabled(uninstaller.isRunning)
        .sakugaSheet(isPresented: $showingBackupSheet) { BackupSheet(vm: vm) }
    }

    private func list(title: String, items: [String], systemImage: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(VGTokens.Typography.bodyEmphasis)
                .foregroundStyle(SakugaTheme.ink)
            ForEach(items, id: \.self) { item in
                Label {
                    Text(item)
                        .font(VGTokens.Typography.caption)
                        .foregroundStyle(SakugaTheme.ink)
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: systemImage)
                        .foregroundStyle(tint)
                        .accessibilityHidden(true)
                }
            }
        }
    }
}
