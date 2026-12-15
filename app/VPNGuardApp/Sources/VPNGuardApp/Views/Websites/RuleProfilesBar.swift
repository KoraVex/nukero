import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Switch, save, import and export rule profiles (`RuleProfilesStore`). Choosing a profile only
/// stages the rules: the usual «Применить» banner applies them, so nothing changes behind the user's back.
struct RuleProfilesBar: View {
    @Bindable var vm: VPNGuardViewModel

    @State private var profiles: [RuleProfile] = RuleProfilesStore.shared.loadAll()
    @State private var showingSavePrompt = false
    @State private var newProfileName = ""
    @State private var profileToDelete: RuleProfile?
    /// Non-nil while the Happ import sheet is open (pre-filled from a Happ JSON file, or empty).
    @State private var happImportInput: String?

    private var activeProfile: RuleProfile? {
        // Custom snapshots first: a saved profile equal to a built-in mode is the more specific match.
        profiles.filter { !$0.isBuiltIn }.first { $0.matches(vm.rules) }
            ?? profiles.filter(\.isBuiltIn).first { $0.matches(vm.rules) }
    }

    private var customProfiles: [RuleProfile] { profiles.filter { !$0.isBuiltIn } }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "square.stack.3d.up")
                .font(VGTokens.Typography.caption)
                .foregroundStyle(VGTokens.Colors.accentPrimary)
                .accessibilityHidden(true)
            Text(L("Профиль правил:"))
                .font(VGTokens.Typography.caption)
                .foregroundStyle(VGTokens.Colors.textSecondary)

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
                Text(activeProfile?.name ?? L("Свои настройки"))
                    .font(VGTokens.Typography.captionEmphasis)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()

            Spacer()
        }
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
            vm.rules = next
            vm.hasUnappliedChanges = true
            vm.showToast(L("Профиль «%@» выбран — нажмите «Применить»", profile.name), isError: false)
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
                throw VPNGuardError.invalidConfig(L("Файл профиля слишком большой"))
            }
            let data = try Data(contentsOf: url)
            do {
                let imported = try RuleProfilesStore.shared.importProfileJSON(data)
                reload()
                vm.showToast(L("Профиль «%@» импортирован", imported.name), isError: false)
            } catch let decodeError as DecodingError {
                // Not a VPNGuard profile: a routing profile exported from Happ is reviewed in its sheet.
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
