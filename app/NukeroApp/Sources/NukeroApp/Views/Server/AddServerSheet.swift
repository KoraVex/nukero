import SwiftUI
import NukeroSchema

// MARK: - Add Server Sheet (any format + advanced Xray JSON)
struct AddServerSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var vm: NukeroViewModel

    init(vm: NukeroViewModel, initialInput: String = "") {
        self.vm = vm
        self._profileInput = State(initialValue: initialInput)
    }

    enum ImportMode: String, CaseIterable, Identifiable {
        case profile = "Профиль"
        case manual = "Вручную"
        case json = "JSON Xray"

        var id: String { rawValue }

        /// Display name in the chosen language (the raw value is the stable Russian key).
        var title: String { L(rawValue) }
    }

    @State private var mode: ImportMode = .profile
    @State private var profileInput: String
    @State private var profileName: String = ""
    @State private var manualDraft = ManualServerDraft()
    @State private var sendHwid: Bool = false
    @State private var userAgent: SubscriptionUserAgent = .default
    @State private var retry = ServerImportRetry()
    @State private var isImporting: Bool = false
    @State private var serverJsonText: String = ""
    @State private var showingRawJsonConfirmation: Bool = false
    /// A pasted `happ://routing/…` link opens the routing-profile import over this sheet.
    @State private var happRoutingInput: String? = nil

    /// Empty means «use the name the format carries» (or the backend's default for a bare .conf).
    private var trimmedName: String {
        profileName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isNameValid: Bool {
        trimmedName.isEmpty || ServerProfile.normalizedName(trimmedName) != nil
    }

    private var canImport: Bool {
        guard isNameValid else { return false }
        switch mode {
        case .manual: return manualDraft.link() != nil
        default: return ServerImportFormat.isSubmittable(profileInput)
        }
    }

    /// What «Добавить» sends to `server import`: the pasted text, or the link built from the form.
    private var importText: String {
        mode == .manual ? (manualDraft.link() ?? "") : profileInput
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(L("Добавить сервер"))
                        .font(VGTokens.Typography.sheetTitle)
                    Text(L("Ссылка VLESS, ключ Amnezia или конфигурация AmneziaWG"))
                        .font(VGTokens.Typography.caption)
                        .foregroundStyle(VGTokens.Colors.textSecondary)
                }

                Spacer()

                SakugaTabs(
                    items: ImportMode.allCases.map { SakugaTabItem(id: $0, title: $0.title) },
                    selection: $mode,
                    compact: true
                )
                .fixedSize()
                .disabled(isImporting || vm.isUpdatingServer)
            }
            .padding(VGTokens.Spacing.sheetPadding)

            Divider().overlay(SakugaTheme.divider)

            Group {
                if mode == .profile {
                    ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        ServerConfigInputField(text: $profileInput, onFileLoaded: suggestName(fromFile:))
                        ServerImportPreview(text: profileInput, onImportHappRouting: { happRoutingInput = $0 })
                        ServerNameField(name: $profileName, placeholder: L("Название (необязательно)"))
                        if ServerImportFormat.detect(profileInput) == .subscription {
                            SakugaCheckbox(isChecked: $sendHwid, label: L("Передавать HWID устройства (для панелей с лимитом устройств)"))
                                .font(VGTokens.Typography.caption)
                            HStack(spacing: 10) {
                                Text(L("User-Agent подписки"))
                                    .font(VGTokens.Typography.captionEmphasis)
                                    .foregroundStyle(SakugaTheme.ink)
                                SakugaDropdown(
                                    options: SubscriptionUserAgent.allCases.map { .init(id: $0, title: $0.title) },
                                    selection: $userAgent,
                                    label: L("User-Agent подписки"),
                                    width: 220
                                )
                            }
                            if let hint = userAgent.hint {
                                Text(hint)
                                    .font(VGTokens.Typography.caption)
                                    .foregroundStyle(VGTokens.Colors.textSecondary)
                            }
                        }
                    }
                    .padding(.trailing, 6)
                    .padding(.bottom, 6)
                    }
                } else if mode == .manual {
                    VStack(alignment: .leading, spacing: 14) {
                        ManualServerForm(draft: $manualDraft)
                        ServerNameField(name: $profileName, placeholder: L("Название (необязательно)"))
                    }
                } else {
                    jsonContent
                }
            }
            .padding(VGTokens.Spacing.sheetPadding)
            .frame(maxHeight: .infinity, alignment: .top)
            .disabled(isImporting || vm.isUpdatingServer)

            Divider().overlay(SakugaTheme.divider)

            HStack {
                SakugaButton(L("Закрыть"), variant: .secondary, impact: .light, compact: true) {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Spacer()

                if mode != .json {
                    if mode == .profile && ServerImportFormat.detect(profileInput) == .subscription {
                        SakugaButton(
                            L("Добавить подписку"),
                            variant: .primary,
                            impact: .high,
                            compact: true,
                            isLoading: isImporting
                        ) {
                            importAction()
                        }
                        .disabled(!canImport || isImporting)
                    } else {
                        // One hold-to-confirm button: a full charge adds the server and connects to it.
                        SakugaHoldButton(
                            label: L("Подключить"),
                            doneLabel: L("Подключаю…"),
                            hint: L("Удерживайте, чтобы подключить"),
                            compact: true,
                            shortHint: L("Удерживайте"),
                            isBusy: isImporting
                        ) {
                            importAction()
                        }
                        .disabled(!canImport || isImporting)
                    }
                } else {
                    SakugaButton(
                        L("Проверить и применить"),
                        variant: .primary,
                        impact: .high,
                        compact: true,
                        isLoading: vm.isUpdatingServer
                    ) {
                        showingRawJsonConfirmation = true
                    }
                    .disabled(serverJsonText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || vm.isUpdatingServer)
                }
            }
            .padding(VGTokens.Spacing.sheetPadding)
        }
        // A fixed height: a sheet keeps the size it opened with, so a taller mode (the manual form)
        // would otherwise be centred and clipped, hiding the header and the buttons.
        .frame(width: 580, height: 620)
        .background(SakugaTheme.background)
        .sakugaSheet(isPresented: Binding(get: { happRoutingInput != nil }, set: { if !$0 { happRoutingInput = nil } })) {
            HappRoutingImportSheet(vm: vm, initialInput: happRoutingInput ?? "") {
                profileInput = ""
            }
        }
        .confirmationDialog(
            L("Применить новую конфигурацию сервера?"),
            isPresented: $showingRawJsonConfirmation,
            titleVisibility: .visible
        ) {
            Button(L("Проверить и обновить")) {
                Task {
                    let success = await vm.updateServerConfig(jsonText: serverJsonText)
                    if success {
                        serverJsonText = ""
                        dismiss()
                    }
                }
            }
            Button(L("Отмена"), role: .cancel) {}
        } message: {
            Text(L("Конфиг будет протестирован через Xray test. В случае успеха демоны Xray и sing-box будут безопасно перезапущены."))
        }
    }

    private var jsonContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L("Вставьте JSON-конфиг Xray-core. Прямые маршруты (freedom/direct) будут удалены автоматически."))
                .font(VGTokens.Typography.caption)
                .foregroundStyle(VGTokens.Colors.textSecondary)

            TextEditor(text: $serverJsonText)
                .font(VGTokens.Typography.monoCaption)
                .scrollContentBackground(.hidden)
                .padding(8)
                .frame(height: 180)
                .background(SakugaTheme.surface2, in: RoundedRectangle(cornerRadius: VGTokens.Radius.control, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: VGTokens.Radius.control, style: .continuous)
                        .strokeBorder(SakugaTheme.ink, lineWidth: VGComponentTokens.Card.borderWidth)
                )
        }
    }

    /// An AmneziaWG .conf carries no name of its own, so its file name is the best default.
    /// Other formats keep their built-in name unless the user types one.
    private func suggestName(fromFile url: URL) {
        guard trimmedName.isEmpty, ServerImportFormat.detect(profileInput) == .amneziaWGConf else { return }
        profileName = ServerProfile.normalizedName(url.deletingPathExtension().lastPathComponent) ?? ""
    }

    private func importAction() {
        guard canImport, !isImporting else { return }
        isImporting = true
        let text = importText
        let name = trimmedName.isEmpty ? nil : trimmedName
        let isSub = mode == .profile && ServerImportFormat.detect(text) == .subscription
        let hwidFlag = sendHwid
        let uaChoice = userAgent
        Task {
            let success: Bool
            if isSub {
                success = await vm.importSubscription(url: text, name: name, sendHwid: hwidFlag, userAgent: uaChoice)
            } else {
                success = await retry.connect(text: text, name: name, controller: vm.serverFailoverController)
            }
            isImporting = false
            if success {
                profileInput = ""
                profileName = ""
                manualDraft = ManualServerDraft()
                dismiss()
            }
        }
    }
}
