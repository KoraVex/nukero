import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Encrypted `.nukero-backup`: export (servers, subscriptions, chains, rules, DNS, custom rule profiles)
/// and restore. Both run in root-CLI behind the administrator password prompt; the backup password and
/// archive travel through a private file, never through argv.
public struct BackupSheet: View {
    enum Mode: String, CaseIterable, Identifiable {
        case export
        case restore
        var id: String { rawValue }
    }

    @Environment(\.dismiss) private var dismiss
    @Bindable var vm: NukeroViewModel

    @State private var mode: Mode = .export
    @State private var password: String = ""
    @State private var confirmation: String = ""
    @State private var restoreFileURL: URL? = nil
    @State private var isWorking: Bool = false
    @State private var errorMessage: String? = nil
    @State private var resultMessage: String? = nil

    static let minPasswordLength = 8
    static let fileExtension = "nukero-backup"

    private var canExport: Bool {
        password.count >= Self.minPasswordLength && password == confirmation && !isWorking
    }

    private var canRestore: Bool {
        restoreFileURL != nil && password.count >= Self.minPasswordLength && !isWorking
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(L("Резервная копия"))
                .font(VGTokens.Typography.sheetTitle)

            SakugaTabs(items: [
                SakugaTabItem(id: Mode.export, title: L("Создать")),
                SakugaTabItem(id: Mode.restore, title: L("Восстановить"))
            ], selection: $mode)
            .disabled(isWorking)
            .onChange(of: mode) { _, _ in
                password = ""
                confirmation = ""
                errorMessage = nil
                resultMessage = nil
            }

            switch mode {
            case .export:
                Text(L("Серверы, подписки, цепочки, правила, DNS и свои профили правил шифруются паролем (AES-256-GCM). Без пароля восстановить копию нельзя."))
                    .font(VGTokens.Typography.caption)
                    .foregroundStyle(VGTokens.Colors.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                SakugaField(L("Пароль (не короче 8 символов)"), text: $password, secure: true, monospaced: false)
                SakugaField(L("Повторите пароль"), text: $confirmation, secure: true,
                            isInvalid: !confirmation.isEmpty && password != confirmation, monospaced: false)
                if !confirmation.isEmpty && password != confirmation {
                    Text(L("Пароли не совпадают"))
                        .font(VGTokens.Typography.caption)
                        .foregroundStyle(VGTokens.Colors.statusWarning)
                }
            case .restore:
                Text(L("Текущие серверы, подписки и правила будут заменены содержимым копии, активный сервер переподключится. Каждый сервер проверяется перед записью; при ошибке всё откатывается."))
                    .font(VGTokens.Typography.caption)
                    .foregroundStyle(VGTokens.Colors.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Text(restoreFileURL?.lastPathComponent ?? L("Файл не выбран"))
                        .font(VGTokens.Typography.monoCaption)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    SakugaButton(L("Выбрать файл…"), systemImage: "doc", variant: .secondary, impact: .light, compact: true) {
                        chooseRestoreFile()
                    }
                    .disabled(isWorking)
                }
                SakugaField(L("Пароль резервной копии"), text: $password, secure: true, monospaced: false)
            }

            if let errorMessage {
                Text(errorMessage)
                    .font(VGTokens.Typography.caption)
                    .foregroundStyle(VGTokens.Colors.statusWarning)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let resultMessage {
                VGStatusBadge(resultMessage, tone: .protected, showDot: true)
            }

            HStack {
                SakugaButton(L("Закрыть"), variant: .secondary, impact: .light, compact: true) {
                    dismiss()
                }
                .disabled(isWorking)
                Spacer()
                switch mode {
                case .export:
                    SakugaButton(L("Сохранить копию…"), systemImage: "square.and.arrow.down", variant: .primary, impact: .high, compact: true, isLoading: isWorking) {
                        runExport()
                    }
                    .disabled(!canExport)
                case .restore:
                    SakugaButton(L("Восстановить"), systemImage: "arrow.counterclockwise", variant: .primary, impact: .high, compact: true, isLoading: isWorking) {
                        runRestore()
                    }
                    .disabled(!canRestore)
                }
            }
        }
        .padding(VGTokens.Spacing.sheetPadding)
        .frame(width: 460)
        .background(SakugaTheme.background)
    }

    private func runExport() {
        let panel = NSSavePanel()
        let stamp = ISO8601DateFormatter.string(from: Date(), timeZone: .current, formatOptions: [.withFullDate])
        panel.nameFieldStringValue = "Nukero-\(stamp).\(Self.fileExtension)"
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }

        let pwd = password
        isWorking = true
        errorMessage = nil
        resultMessage = nil
        Task {
            defer { isWorking = false }
            do {
                let archive = try await NukeroService.shared.exportBackup(
                    password: pwd,
                    ruleProfiles: RuleProfilesStore.shared.loadCustom()
                )
                try PrivateFileWriter.write(Data(archive.utf8), to: url)
                password = ""
                confirmation = ""
                resultMessage = L("Резервная копия сохранена")
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func chooseRestoreFile() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK {
            restoreFileURL = panel.url
            errorMessage = nil
            resultMessage = nil
        }
    }

    private func runRestore() {
        guard let url = restoreFileURL else { return }
        let pwd = password
        isWorking = true
        errorMessage = nil
        resultMessage = nil
        Task {
            defer { isWorking = false }
            do {
                let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
                if let size = attrs[.size] as? NSNumber, size.intValue > NukeroService.maxBackupArchiveBytes {
                    throw NukeroError.invalidConfig(L("Файл резервной копии слишком большой"))
                }
                let archive = String(decoding: try Data(contentsOf: url), as: UTF8.self)
                let result = try await NukeroService.shared.restoreBackup(archive: archive, password: pwd)
                for profile in result.ruleProfiles {
                    do { try RuleProfilesStore.shared.saveCustom(profile) }
                    catch { throw NukeroError.commandFailed(L("Системные данные восстановлены. Часть профилей правил не сохранена.")) }
                }
                password = ""
                await vm.loadServers(force: true)
                await vm.loadRules()
                await vm.refreshStatus(fast: false)
                resultMessage = L("Восстановлено: %@ серверов, %@ подписок", "\(result.serverCount)", "\(result.subscriptionCount)")
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}
