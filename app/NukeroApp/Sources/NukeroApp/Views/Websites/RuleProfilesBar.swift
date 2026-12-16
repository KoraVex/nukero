import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Switch, save, import and export rule profiles (`RuleProfilesStore`). A built-in mode changes only the
/// presets and applies at once; a saved profile replaces every rule, so it asks first. `onApply` applies the
/// chosen rules (the page offers «Отменить» afterwards).
struct RuleProfilesBar: View {
    @Bindable var vm: NukeroViewModel
    let onApply: (_ next: UserRules, _ sections: Set<RulesSection>, _ text: String) -> Void

    @State private var profiles: [RuleProfile] = RuleProfilesStore.shared.loadAll()
    @State private var showingSavePrompt = false
    @State private var newProfileName = ""
    @State private var profileToDelete: RuleProfile?
    @State private var profileToApply: RuleProfile?
    /// Non-nil while the Happ import sheet is open (pre-filled from a Happ JSON file, or empty).
    @State private var happImportInput: String?

    private var activeProfile: RuleProfile? {
        // Custom snapshots first: a saved profile equal to a built-in mode is the more specific match.
        profiles.filter { !$0.isBuiltIn }.first { $0.matches(vm.rules) }
            ?? profiles.filter(\.isBuiltIn).first { $0.matches(vm.rules) }
    }

    private var customProfiles: [RuleProfile] { profiles.filter { !$0.isBuiltIn } }

    var body: some View {
        Menu {
                Section(L("Режимы (меняют только пресеты)")) {
                    ForEach(profiles.filter(\.isBuiltIn)) { profile in
                        profileButton(profile)
                    }
                }
                if !customProfiles.isEmpty {
                    Section(L("Мои профили (заменяют все правила)")) {
                        ForEach(customProfiles) { profile in
                            profileButton(profile)
                        }
                    }
                }
                Divider()
                Button(L("Сохранить текущие правила как профиль…")) {
                    newProfileName = ""
                    showingSavePrompt = true
                }
                Button(L("Импортировать профиль из файла…")) { importProfile() }
                Button(L("Импортировать профиль Happ…")) { happImportInput = "" }
                if !customProfiles.isEmpty {
                    Menu(L("Экспортировать профиль")) {
                        ForEach(customProfiles) { profile in
                            Button(profile.name) { export(profile) }
                        }
                    }
                    Menu(L("Удалить профиль")) {
                        ForEach(customProfiles) { profile in
                            Button(profile.name, role: .destructive) { profileToDelete = profile }
                        }
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    Text(L("Профиль:"))
                        .foregroundStyle(SakugaTheme.dim)
                    Text(activeProfile?.name ?? L("Свои настройки"))
                        .fontWeight(.heavy)
                        .foregroundStyle(SakugaTheme.ink)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9, weight: .heavy))
                        .foregroundStyle(SakugaTheme.dim)
                }
                .font(.system(size: 13, weight: .semibold))
                .padding(.horizontal, 12)
                .frame(height: 30)
                .overlay(Capsule().strokeBorder(SakugaTheme.divider, lineWidth: 1.5))
                .contentShape(Capsule())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel(L("Профиль правил: %@", activeProfile?.name ?? L("Свои настройки")))
        .onAppear { reload() }
        .sheet(isPresented: Binding(get: { happImportInput != nil }, set: { if !$0 { happImportInput = nil } }), onDismiss: reload) {
            HappRoutingImportSheet(vm: vm, initialInput: happImportInput ?? "")
        }
        .alert(L("Сохранить профиль правил"), isPresented: $showingSavePrompt) {
            TextField(L("Название"), text: $newProfileName)
            Button(L("Сохранить")) { saveCurrent() }
                .disabled(newProfileName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button(L("Отмена"), role: .cancel) {}
        } message: {
            Text(L("Сохраняются приложения, домены, IP-правила, пресеты и DNS."))
        }
        .confirmationDialog(
            L("Применить профиль «%@»?", profileToApply?.name ?? ""),
            isPresented: Binding(get: { profileToApply != nil }, set: { if !$0 { profileToApply = nil } }),
            presenting: profileToApply
        ) { profile in
            Button(L("Применить")) {
                onApply(profile.applied(to: vm.rules), RulesSection.all, L("Профиль «%@» применён", profile.name))
            }
            Button(L("Отмена"), role: .cancel) {}
        } message: { _ in
            Text(L("Он заменит все правила: приложения, сайты, наборы и DNS. Отменить можно сразу после применения."))
        }
        .confirmationDialog(
            L("Удалить профиль?"),
            isPresented: Binding(get: { profileToDelete != nil }, set: { if !$0 { profileToDelete = nil } }),
            presenting: profileToDelete
        ) { profile in
            Button(L("Удалить «%@»", profile.name), role: .destructive) {
                try? RuleProfilesStore.shared.deleteCustom(id: profile.id)
                reload()
            }
            Button(L("Отмена"), role: .cancel) {}
        }
    }

    @ViewBuilder
    private func profileButton(_ profile: RuleProfile) -> some View {
        Button {
            let next = profile.applied(to: vm.rules)
            guard next != vm.rules else { return }
            if profile.isBuiltIn {
                onApply(next, [.sites], L("Режим «%@» включён", profile.name))
            } else {
                profileToApply = profile
            }
        } label: {
            if activeProfile?.id == profile.id {
                Label(profile.name, systemImage: "checkmark")
            } else {
                Text(profile.name)
            }
        }
    }

    private func reload() {
        profiles = RuleProfilesStore.shared.loadAll()
    }

    private func saveCurrent() {
        let name = newProfileName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        do {
            try RuleProfilesStore.shared.saveCustom(RuleProfile(name: name, rules: vm.rules))
            reload()
            vm.showToast(L("Профиль «%@» сохранён", name), isError: false)
        } catch {
            vm.showToast(L("Не удалось сохранить профиль: %@", error.localizedDescription), isError: true)
        }
    }

    private func importProfile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
            if let size = attrs[.size] as? NSNumber, size.intValue > RuleProfilesStore.maxImportBytes {
                throw NukeroError.invalidConfig(L("Файл профиля слишком большой"))
            }
            let data = try Data(contentsOf: url)
            do {
                let imported = try RuleProfilesStore.shared.importProfileJSON(data)
                reload()
                vm.showToast(L("Профиль «%@» импортирован", imported.name), isError: false)
            } catch let decodeError as DecodingError {
                // Not a Nukero profile: a routing profile exported from Happ is reviewed in its sheet.
                guard let text = String(data: data, encoding: .utf8),
                      (try? HappRoutingImporter.convert(text, base: vm.rules)) != nil else {
                    throw decodeError
                }
                happImportInput = text
            }
        } catch {
            vm.showToast(L("Не удалось импортировать профиль: %@", error.localizedDescription), isError: true)
        }
    }

    private func export(_ profile: RuleProfile) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "\(profile.name.replacingOccurrences(of: "/", with: "-")).json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try RuleProfilesStore.shared.exportProfileJSON(profile).write(to: url, options: .atomic)
            vm.showToast(L("Профиль «%@» экспортирован", profile.name), isError: false)
        } catch {
            vm.showToast(L("Не удалось экспортировать профиль: %@", error.localizedDescription), isError: true)
        }
    }
}
