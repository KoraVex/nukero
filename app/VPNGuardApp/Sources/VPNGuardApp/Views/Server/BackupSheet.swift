import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Encrypted `.vpnguard-backup`: export (servers, subscriptions, chains, rules, DNS, custom rule profiles)
/// and restore. Both run in root-CLI behind the administrator password prompt; the backup password and
/// archive travel through a private file, never through argv.
public struct BackupSheet: View {
    enum Mode: String, CaseIterable, Identifiable {
        case export
        case restore
        var id: String { rawValue }
    }

    @Environment(\.dismiss) private var dismiss
    @Bindable var vm: VPNGuardViewModel

    @State private var mode: Mode = .export
    @State private var password: String = ""
    @State private var confirmation: String = ""
    @State private var restoreFileURL: URL? = nil
    @State private var isWorking: Bool = false
    @State private var errorMessage: String? = nil
    @State private var resultMessage: String? = nil

    static let minPasswordLength = 8
    static let fileExtension = "vpnguard-backup"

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

            Picker("", selection: $mode) {
                Text(L("Создать")).tag(Mode.export)
                Text(L("Восстановить")).tag(Mode.restore)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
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
                SecureField(L("Пароль (не короче 8 символов)"), text: $password)
                SecureField(L("Повторите пароль"), text: $confirmation)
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
                SecureField(L("Пароль резервной копии"), text: $password)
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
        panel.nameFieldStringValue = "VPNGuard-\(stamp).\(Self.fileExtension)"
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }

        let pwd = password
        isWorking = true
        errorMessage = nil
        resultMessage = nil
        Task {
            defer { isWorking = false }
            do {
                let archive = try await VPNGuardService.shared.exportBackup(
                    password: pwd,
                    ruleProfiles: RuleProfilesStore.shared.loadCustom()
                )
                try Self.writePrivately(Data(archive.utf8), to: url)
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
                if let size = attrs[.size] as? NSNumber, size.intValue > VPNGuardService.maxBackupArchiveBytes {
                    throw VPNGuardError.invalidConfig(L("Файл резервной копии слишком большой"))
                }
                let archive = String(decoding: try Data(contentsOf: url), as: UTF8.self)
                let result = try await VPNGuardService.shared.restoreBackup(archive: archive, password: pwd)
                for profile in result.ruleProfiles {
                    try? RuleProfilesStore.shared.saveCustom(profile)
                }
                password = ""
                await vm.loadServers()
                await vm.loadRules()
                await vm.refreshStatus(fast: false)
                resultMessage = L("Восстановлено: %@ серверов, %@ подписок", "\(result.serverCount)", "\(result.subscriptionCount)")
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    /// Creates the file `0600` before any byte is written (no world-readable window).
    static func writePrivately(_ data: Data, to url: URL) throws {
        let fm = FileManager.default
        let tmp = url.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).tmp")
        guard fm.createFile(atPath: tmp.path, contents: nil, attributes: [.posixPermissions: 0o600]),
              let handle = FileHandle(forWritingAtPath: tmp.path) else {
            throw VPNGuardError.commandFailed(L("Не удалось записать файл"))
        }
        do {
            try handle.write(contentsOf: data)
            try handle.close()
            if fm.fileExists(atPath: url.path) {
                _ = try fm.replaceItemAt(url, withItemAt: tmp)
            } else {
                try fm.moveItem(at: tmp, to: url)
            }
        } catch {
            try? fm.removeItem(at: tmp)
            throw error
        }
    }
}
