import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// «Поделиться» for a rule profile: the `nukero://rules?…` link and, when it fits, its QR code.
struct RuleProfileShareSheet: View {
    @Environment(\.dismiss) private var dismiss
    let name: String
    let rules: UserRules

    @State private var copied = false

    private var encoded: Result<RuleProfileShareLink.Encoded, Error> {
        Result { try RuleProfileShareLink.encode(name: name, rules: rules) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text(L("Поделиться профилем «%@»", name))
                    .font(VGTokens.Typography.sheetTitle)
                    .lineLimit(1)
                Text(L("Получатель откроет ссылку или QR-код в Nukero, увидит отличия от своих правил и сам решит, сохранять ли профиль."))
                    .font(VGTokens.Typography.caption)
                    .foregroundStyle(VGTokens.Colors.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(VGTokens.Spacing.sheetPadding)

            Divider().overlay(SakugaTheme.divider)

            VStack(spacing: 14) {
                switch encoded {
                case .failure(let error):
                    Label(error.localizedDescription, systemImage: "exclamationmark.triangle.fill")
                        .font(VGTokens.Typography.caption)
                        .foregroundStyle(VGTokens.Colors.statusWarning)
                case .success(let result):
                    if let image = QRCodeGenerator.generate(from: result.link) {
                        Image(nsImage: image)
                            .interpolation(.none)
                            .resizable()
                            .scaledToFit()
                            .frame(width: 220, height: 220)
                            .padding(12)
                            .background(Color.white)
                            .clipShape(RoundedRectangle(cornerRadius: VGTokens.Radius.card, style: .continuous))
                            .accessibilityLabel(L("QR-код профиля правил"))
                    } else {
                        Text(L("Профиль слишком большой для QR-кода (%@ байт) — отправьте ссылку.", "\(result.link.utf8.count)"))
                            .font(VGTokens.Typography.caption)
                            .foregroundStyle(VGTokens.Colors.statusWarning)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Text(result.link)
                        .font(VGTokens.Typography.monoCaption)
                        .foregroundStyle(VGTokens.Colors.textSecondary)
                        .lineLimit(3)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                    if result.omittedApps > 0 {
                        Text(L("Правила для программ вне «Программ» (%@) не включены: их путь содержит имя пользователя.", "\(result.omittedApps)"))
                            .font(VGTokens.Typography.caption)
                            .foregroundStyle(VGTokens.Colors.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Text(L("В ссылке нет серверов и ключей — только правила, наборы и DNS."))
                        .font(VGTokens.Typography.caption)
                        .foregroundStyle(VGTokens.Colors.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(VGTokens.Spacing.sheetPadding)

            Divider().overlay(SakugaTheme.divider)

            HStack {
                SakugaButton(L("Закрыть"), variant: .secondary, impact: .light, compact: true) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                if case .success(let result) = encoded {
                    SakugaButton(copied ? L("Скопировано") : L("Копировать ссылку"), systemImage: "doc.on.doc", variant: .primary, impact: .medium, compact: true) {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(result.link, forType: .string)
                        copied = true
                    }
                    .keyboardShortcut(.defaultAction)
                }
            }
            .padding(VGTokens.Spacing.sheetPadding)
        }
        .frame(width: 480)
        .background(SakugaTheme.background)
    }
}

/// Review a `nukero://rules?…` profile before it is saved: what it adds, removes and changes
/// compared with the current rules. Nothing happens on open; «Сохранить профиль» only stores it,
/// «Сохранить и применить» also commits it through the backend's `rules apply`.
struct RuleProfileImportSheet: View {
    @Bindable var vm: NukeroViewModel
    @Environment(\.dismiss) private var dismiss

    @State private var input: String
    @State private var name: String = ""
    @State private var lastDecodedName: String = ""
    @State private var qrError: String? = nil
    var onSaved: (() -> Void)? = nil

    init(vm: NukeroViewModel, initialInput: String = "", onSaved: (() -> Void)? = nil) {
        self.vm = vm
        self._input = State(initialValue: initialInput)
        self.onSaved = onSaved
    }

    private var decoded: Result<RuleProfileShareLink.Decoded, Error>? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return Result { try RuleProfileShareLink.decode(trimmed) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text(L("Профиль правил по ссылке"))
                    .font(VGTokens.Typography.sheetTitle)
                Text(L("Вставьте ссылку nukero://rules… или выберите картинку с QR-кодом. Перед сохранением видно, чем профиль отличается от ваших правил."))
                    .font(VGTokens.Typography.caption)
                    .foregroundStyle(VGTokens.Colors.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(VGTokens.Spacing.sheetPadding)

            Divider().overlay(SakugaTheme.divider)

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    inputField
                    preview
                }
                .padding(VGTokens.Spacing.sheetPadding)
            }
            .frame(minHeight: 260, maxHeight: 460)

            Divider().overlay(SakugaTheme.divider)

            footer.padding(VGTokens.Spacing.sheetPadding)
        }
        .frame(width: 560)
        .background(SakugaTheme.background)
        .onAppear { syncName() }
        .onChange(of: input) { _, _ in syncName() }
    }

    private var inputField: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextEditor(text: $input)
                .font(VGTokens.Typography.monoCaption)
                .scrollContentBackground(.hidden)
                .padding(8)
                .frame(height: 64)
                .background(SakugaTheme.surface2, in: RoundedRectangle(cornerRadius: VGTokens.Radius.control, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: VGTokens.Radius.control, style: .continuous)
                        .strokeBorder(SakugaTheme.ink, lineWidth: VGComponentTokens.Card.borderWidth)
                )
                .accessibilityLabel(L("Ссылка на профиль правил"))
            HStack {
                SakugaButton(L("Вставить"), systemImage: "doc.on.clipboard", variant: .secondary, impact: .light, compact: true) {
                    pasteFromClipboard()
                }
                SakugaButton(L("QR из файла…"), systemImage: "qrcode.viewfinder", variant: .secondary, impact: .light, compact: true, opensSheet: true) {
                    pickQRImage()
                }
                Spacer()
            }
            if let qrError {
                Text(qrError)
                    .font(VGTokens.Typography.caption)
                    .foregroundStyle(VGTokens.Colors.statusWarning)
            }
        }
    }

    @ViewBuilder
    private var preview: some View {
        switch decoded {
        case nil:
            EmptyView()
        case .failure(let error):
            VGCard(padding: 12, accentBorder: VGTokens.Colors.statusWarning.opacity(0.6)) {
                Label(error.localizedDescription, systemImage: "exclamationmark.triangle.fill")
                    .font(VGTokens.Typography.caption)
                    .foregroundStyle(VGTokens.Colors.statusWarning)
            }
        case .success(let result):
            let diff = RulesDiff.between(current: vm.rules, proposed: result.rules)
            VStack(alignment: .leading, spacing: 12) {
                ServerNameField(name: $name, placeholder: L("Название профиля"))
                if diff.isEmpty {
                    VGCard(padding: 12) {
                        Label(L("Профиль совпадает с вашими текущими правилами."), systemImage: "equal.circle")
                            .font(VGTokens.Typography.caption)
                    }
                } else {
                    VGCard(padding: 12, accentBorder: VGTokens.Colors.accentPrimary.opacity(0.5)) {
                        VStack(alignment: .leading, spacing: 8) {
                            Label(L("Отличия от ваших правил"), systemImage: "arrow.left.arrow.right")
                                .font(VGTokens.Typography.cardTitle)
                            group(L("Сайты: добавятся"), diff.addedDomains)
                            group(L("Сайты: изменится путь"), diff.changedDomains)
                            group(L("Сайты: уберутся"), diff.removedDomains)
                            group(L("IP-адреса: добавятся"), diff.addedIPs)
                            group(L("IP-адреса: изменится путь"), diff.changedIPs)
                            group(L("IP-адреса: уберутся"), diff.removedIPs)
                            group(L("Программы: добавятся"), diff.addedApps)
                            group(L("Программы: изменится путь"), diff.changedApps)
                            group(L("Программы: уберутся"), diff.removedApps)
                            group(L("Наборы"), diff.changedPresets)
                            if diff.dnsChanged {
                                Text(L("DNS-серверы будут заменены на серверы из профиля."))
                                    .font(VGTokens.Typography.caption)
                            }
                        }
                    }
                }
                if result.refusedApps > 0 {
                    Text(L("Правила для программ вне «Программ» (%@) пропущены: такие пути не принимаются из ссылок.", "\(result.refusedApps)"))
                        .font(VGTokens.Typography.caption)
                        .foregroundStyle(VGTokens.Colors.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text(L("Профиль заменяет все правила, только когда вы его применяете. Отменить применение можно сразу после него."))
                    .font(VGTokens.Typography.caption)
                    .foregroundStyle(VGTokens.Colors.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder
    private func group(_ title: String, _ entries: [String]) -> some View {
        if !entries.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                Text("\(title) — \(entries.count)")
                    .font(VGTokens.Typography.caption.weight(.semibold))
                Text(HappRoutingImportSheet.sample(entries, limit: 12))
                    .font(VGTokens.Typography.monoCaption)
                    .foregroundStyle(VGTokens.Colors.textSecondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var footer: some View {
        HStack {
            SakugaButton(L("Отмена"), variant: .secondary, impact: .light, compact: true) { dismiss() }
                .keyboardShortcut(.cancelAction)
            Spacer()
            if case .success(let result)? = decoded {
                SakugaButton(L("Сохранить профиль"), variant: .secondary, impact: .medium, compact: true) {
                    save(result, apply: false)
                }
                SakugaButton(L("Сохранить и применить"), variant: .primary, impact: .high, compact: true) {
                    save(result, apply: true)
                }
                .keyboardShortcut(.defaultAction)
            }
        }
    }

    private func syncName() {
        guard case .success(let result)? = decoded else { return }
        if name.isEmpty || name == lastDecodedName {
            name = result.name
        }
        lastDecodedName = result.name
    }

    private func pasteFromClipboard() {
        qrError = nil
        if let text = NSPasteboard.general.string(forType: .string), !text.isEmpty {
            input = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return
        }
        if let payload = try? QRCodeDecoder.decodeFromPasteboard(accept: RuleProfileShareLink.isRulesLink).first {
            input = payload
        }
    }

    private func pickQRImage() {
        qrError = nil
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.png, .jpeg, .heic]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            if let payload = try QRCodeDecoder.decode(fileURL: url, accept: RuleProfileShareLink.isRulesLink).first {
                input = payload
            }
        } catch {
            qrError = L("На картинке нет QR-кода профиля правил Nukero.")
        }
    }

    private func save(_ result: RuleProfileShareLink.Decoded, apply: Bool) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = trimmed.isEmpty ? (result.name.isEmpty ? L("Импортированный профиль") : result.name) : trimmed
        do {
            let stored = try RuleProfilesStore.shared.saveCustom(RuleProfile(name: finalName, rules: result.rules))
            if apply, stored.rules != vm.rules {
                let storedName = stored.name
                Task {
                    if await vm.commitRules(stored.rules, sections: RulesSection.all) {
                        vm.showToast(L("Профиль «%@» применён", storedName), isError: false)
                    }
                }
            } else {
                vm.showToast(L("Профиль «%@» сохранён", stored.name), isError: false)
            }
            onSaved?()
            dismiss()
        } catch {
            vm.showToast(L("Не удалось сохранить профиль: %@", error.localizedDescription), isError: true)
        }
    }
}
