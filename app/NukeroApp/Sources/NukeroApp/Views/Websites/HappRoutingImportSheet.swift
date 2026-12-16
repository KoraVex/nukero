import AppKit
import SwiftUI

/// Review a Happ routing profile (`happ://routing/add|onadd/…` or its JSON) before it becomes a
/// rule profile. Nothing is applied on open: «Сохранить» only stores the profile, «Сохранить и
/// выбрать» also stages its rules for the usual «Применить» banner.
struct HappRoutingImportSheet: View {
    @Bindable var vm: NukeroViewModel
    @Environment(\.dismiss) private var dismiss

    @State private var input: String
    @State private var name: String = ""
    @State private var lastConvertedName: String = ""
    var onSaved: (() -> Void)? = nil

    init(vm: NukeroViewModel, initialInput: String = "", onSaved: (() -> Void)? = nil) {
        self.vm = vm
        self._input = State(initialValue: initialInput)
        self.onSaved = onSaved
    }

    private var conversion: Result<HappRoutingImporter.Result, Error>? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        do {
            return .success(try HappRoutingImporter.convert(trimmed, base: vm.rules))
        } catch {
            return .failure(error)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text(L("Профиль маршрутизации из Happ"))
                    .font(VGTokens.Typography.sheetTitle)
                Text(L("Вставьте ссылку happ://routing/… или JSON профиля. Правила переносятся в профиль Nukero; то, чего в Nukero нет, показано ниже и не применяется."))
                    .font(VGTokens.Typography.caption)
                    .foregroundStyle(VGTokens.Colors.textSecondary)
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

            footer
                .padding(VGTokens.Spacing.sheetPadding)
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
                .frame(height: 80)
                .background(SakugaTheme.surface2, in: RoundedRectangle(cornerRadius: VGTokens.Radius.control, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: VGTokens.Radius.control, style: .continuous)
                        .strokeBorder(SakugaTheme.ink, lineWidth: VGComponentTokens.Card.borderWidth)
                )
                .accessibilityLabel(L("Ссылка или JSON профиля маршрутизации"))
            HStack {
                SakugaButton(L("Вставить"), systemImage: "doc.on.clipboard", variant: .secondary, impact: .light, compact: true) {
                    if let clip = NSPasteboard.general.string(forType: .string) {
                        input = clip.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                }
                Spacer()
            }
        }
    }

    @ViewBuilder
    private var preview: some View {
        switch conversion {
        case nil:
            EmptyView()
        case .failure(let error):
            VGCard(padding: 12, accentBorder: VGTokens.Colors.statusWarning.opacity(0.6)) {
                Label(error.localizedDescription, systemImage: "exclamationmark.triangle.fill")
                    .font(VGTokens.Typography.caption)
                    .foregroundStyle(VGTokens.Colors.statusWarning)
            }
        case .success(let result):
            VStack(alignment: .leading, spacing: 12) {
                ServerNameField(name: $name, placeholder: L("Название профиля"))

                VGCard(padding: 12, accentBorder: VGTokens.Colors.statusProtected.opacity(0.6)) {
                    VStack(alignment: .leading, spacing: 6) {
                        Label(L("Будет перенесено"), systemImage: "checkmark.circle.fill")
                            .font(VGTokens.Typography.cardTitle)
                            .foregroundStyle(VGTokens.Colors.statusProtected)
                        line(L("Правил для доменов: %@", "\(result.domainRules)"))
                        line(L("Правил для IP-адресов: %@", "\(result.ipRules)"))
                        if !result.enabledPresets.isEmpty {
                            line(L("Пресеты: %@", result.enabledPresets.joined(separator: ", ")))
                        }
                        line(L("Приложения, QUIC и UDP остаются как в текущих правилах."))
                    }
                }

                if !result.issues.isEmpty || !result.widenedEntries.isEmpty {
                    VGCard(padding: 12, accentBorder: VGTokens.Colors.statusWarning.opacity(0.6)) {
                        VStack(alignment: .leading, spacing: 6) {
                            Label(L("Отличается от Happ"), systemImage: "exclamationmark.triangle.fill")
                                .font(VGTokens.Typography.cardTitle)
                                .foregroundStyle(VGTokens.Colors.statusWarning)
                            ForEach(Array(result.issues.enumerated()), id: \.offset) { _, issue in
                                line(Self.describe(issue))
                            }
                            if !result.widenedEntries.isEmpty {
                                line(L("Точные совпадения (full:) перенесены вместе с поддоменами: %@", Self.sample(result.widenedEntries)))
                            }
                        }
                    }
                }

                if !result.alreadyBypassed.isEmpty {
                    entriesCard(
                        title: L("Уже работает без правила"),
                        detail: L("Локальные сети, multicast и broadcast в Nukero всегда идут мимо туннеля."),
                        entries: result.alreadyBypassed,
                        tint: VGTokens.Colors.textSecondary
                    )
                }

                if !result.skippedEntries.isEmpty {
                    entriesCard(
                        title: L("Не перенесено (%@)", "\(result.skippedEntries.count)"),
                        detail: L("Нет аналога в Nukero: geosite/geoip, кроме российских и рекламных списков, regexp:, keyword:, IPv6 и direct шире /8. Такой трафик пойдёт по общим правилам — через туннель."),
                        entries: result.skippedEntries,
                        tint: VGTokens.Colors.statusWarning
                    )
                }
            }
        }
    }

    private var footer: some View {
        HStack {
            SakugaButton(L("Отмена"), variant: .secondary, impact: .light, compact: true) { dismiss() }
                .keyboardShortcut(.cancelAction)
            Spacer()
            if case .success(let result)? = conversion {
                SakugaButton(L("Сохранить профиль"), variant: .secondary, impact: .medium, compact: true) {
                    save(result, select: false)
                }
                SakugaButton(L("Сохранить и применить"), variant: .primary, impact: .high, compact: true) {
                    save(result, select: true)
                }
                .keyboardShortcut(.defaultAction)
            }
        }
    }

    private func line(_ text: String) -> some View {
        Text(text)
            .font(VGTokens.Typography.caption)
            .foregroundStyle(VGTokens.Colors.textPrimary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func entriesCard(title: String, detail: String, entries: [String], tint: Color) -> some View {
        VGCard(padding: 12, accentBorder: tint.opacity(0.5)) {
            VStack(alignment: .leading, spacing: 6) {
                Text(title)
                    .font(VGTokens.Typography.cardTitle)
                    .foregroundStyle(VGTokens.Colors.textPrimary)
                Text(detail)
                    .font(VGTokens.Typography.caption)
                    .foregroundStyle(VGTokens.Colors.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text(Self.sample(entries, limit: 40))
                    .font(VGTokens.Typography.monoCaption)
                    .foregroundStyle(VGTokens.Colors.textSecondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// Keeps a name the user typed; otherwise follows the profile's own name.
    private func syncName() {
        guard case .success(let result)? = conversion else { return }
        if name.isEmpty || name == lastConvertedName {
            name = result.name
        }
        lastConvertedName = result.name
    }

    private func save(_ result: HappRoutingImporter.Result, select: Bool) {
        let finalName = name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? result.name : name
        do {
            let stored = try RuleProfilesStore.shared.saveCustom(RuleProfile(name: finalName, rules: result.rules))
            if select, stored.rules != vm.rules {
                let name = stored.name
                Task {
                    if await vm.commitRules(stored.rules, sections: RulesSection.all) {
                        vm.showToast(L("Профиль «%@» применён", name), isError: false)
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

    static func describe(_ issue: HappRoutingImporter.Issue) -> String {
        switch issue {
        case .globalProxyOff:
            return L("Режим «всё напрямую, кроме списка» (GlobalProxy: false) не переносится: в Nukero трафик без правила всегда идёт через туннель.")
        case .remoteDNSNotMapped(let label):
            return L("DNS через туннель «%@» не перенесён: поддерживается только DNS-over-HTTPS с IPv4-адресом. Остаётся текущий.", label)
        case .directDNSNotMapped(let label):
            return L("Прямой DNS «%@» не перенесён: поддерживается только DNS-over-HTTPS с IPv4-адресом. Остаётся текущий.", label)
        case .dnsHostsIgnored(let count):
            return L("Записи DnsHosts (%@) не переносятся.", "\(count)")
        case .fakeDNSIgnored:
            return L("FakeDNS не используется в Nukero.")
        case .listTruncated(let key):
            return L("Список %@ обрезан до %@ записей.", key, "\(HappRoutingImporter.maxEntriesPerList)")
        }
    }

    static func sample(_ entries: [String], limit: Int = 5) -> String {
        let shown = entries.prefix(limit).joined(separator: ", ")
        return entries.count > limit ? shown + L(" и ещё %@", "\(entries.count - limit)") : shown
    }
}
