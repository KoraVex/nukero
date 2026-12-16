import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Switch, save, import and export rule profiles (`RuleProfilesStore`). A built-in mode changes only the
/// presets and applies at once; a saved profile replaces every rule, so it asks first. `onApply` applies the
/// chosen rules (the page offers «Отменить» afterwards).
///
/// The menu is a card that unrolls downward from the pill like a scroll (`ScrollUnfurl`) and rolls back up
/// when closed. `isOpen` is owned by the page so a click outside can close it; the page keeps the header
/// above the content (`zIndex`) so the card floats over the list.
struct RuleProfilesBar: View {
    @Bindable var vm: NukeroViewModel
    @Binding var isOpen: Bool
    let onApply: (_ next: UserRules, _ sections: Set<RulesSection>, _ text: String) -> Void

    @State private var profiles: [RuleProfile] = RuleProfilesStore.shared.loadAll()
    @State private var showingSavePrompt = false
    @State private var newProfileName = ""
    @State private var profileToDelete: RuleProfile?
    @State private var profileToApply: RuleProfile?
    /// Non-nil while the Happ import sheet is open (pre-filled from a Happ JSON file, or empty).
    @State private var happImportInput: String?

    /// 0 = rolled up, 1 = fully unrolled. The card stays mounted while it rolls up.
    @State private var reveal: CGFloat = 0
    @State private var isMounted = false
    @State private var triggerSquash: CGFloat = 1
    @State private var triggerRect: CGRect = .zero
    @State private var cardRect: CGRect = .zero
    @Environment(\.sakugaFX) private var fx
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("sakugaQuietMode") private var quietMode: Bool = false

    private var calm: Bool { quietMode || reduceMotion }
    private static let cardWidth: CGFloat = 360

    private var activeProfile: RuleProfile? {
        // Custom snapshots first: a saved profile equal to a built-in mode is the more specific match.
        profiles.filter { !$0.isBuiltIn }.first { $0.matches(vm.rules) }
            ?? profiles.filter(\.isBuiltIn).first { $0.matches(vm.rules) }
    }

    private var customProfiles: [RuleProfile] { profiles.filter { !$0.isBuiltIn } }
    private var activeName: String { activeProfile?.name ?? L("Свои настройки") }

    var body: some View {
        trigger
            .overlay(alignment: .topTrailing) {
                if isMounted {
                    card
                        .modifier(ScrollUnfurl(progress: reveal))
                        .sakugaStageFrame($cardRect)
                        .offset(y: 40)
                        .zIndex(2)
                }
            }
            .onAppear { reload() }
            .onChange(of: isOpen) { _, open in
                open ? unroll() : rollUp()
            }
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

    // MARK: - Trigger

    private var trigger: some View {
        Button {
            if !calm {
                triggerSquash = 0.86
                withAnimation(.spring(response: 0.26, dampingFraction: 0.45)) { triggerSquash = 1 }
            }
            isOpen.toggle()
        } label: {
            HStack(spacing: 6) {
                Text(L("Профиль:"))
                    .foregroundStyle(SakugaTheme.dim)
                Text(activeName)
                    .fontWeight(.heavy)
                    .foregroundStyle(SakugaTheme.ink)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .heavy))
                    .foregroundStyle(SakugaTheme.dim)
                    .rotationEffect(.degrees(isOpen ? 180 : 0))
            }
            .font(.system(size: 13, weight: .semibold))
            .padding(.horizontal, 12)
            .frame(height: 30)
            .background(Capsule().fill(isOpen ? SakugaTheme.surface2 : Color.clear))
            .overlay(Capsule().strokeBorder(isOpen ? SakugaTheme.ink : SakugaTheme.divider, lineWidth: 1.5))
            .contentShape(Capsule())
            .scaleEffect(x: 1 + (1 - triggerSquash) * 0.2, y: triggerSquash)
        }
        .buttonStyle(.plain)
        .fixedSize()
        .sakugaStageFrame($triggerRect)
        .animation(.spring(response: 0.25, dampingFraction: 0.7), value: isOpen)
        .accessibilityLabel(L("Профиль правил: %@", activeName))
        .accessibilityValue(isOpen ? L("Развёрнуто") : L("Свёрнуто"))
    }

    // MARK: - Card

    private var card: some View {
        VStack(alignment: .leading, spacing: 0) {
            sectionHeader(L("Режимы — меняют только наборы"))
            ForEach(profiles.filter(\.isBuiltIn)) { profile in
                ProfileMenuRow(title: profile.name, isCurrent: activeProfile?.id == profile.id) { choose(profile) }
            }
            if !customProfiles.isEmpty {
                sectionHeader(L("Мои профили — заменяют все правила"))
                ForEach(customProfiles) { profile in
                    ProfileMenuRow(
                        title: profile.name,
                        isCurrent: activeProfile?.id == profile.id,
                        onExport: { close(then: { export(profile) }) },
                        onDelete: { close(then: { profileToDelete = profile }) }
                    ) { choose(profile) }
                }
            }
            Rectangle().fill(SakugaTheme.divider).frame(height: 1).padding(.vertical, 5).padding(.horizontal, 10)
            ProfileMenuRow(title: L("Сохранить текущие правила как профиль…"), systemImage: "square.and.arrow.down") {
                close(then: {
                    newProfileName = ""
                    showingSavePrompt = true
                })
            }
            ProfileMenuRow(title: L("Импортировать профиль из файла…"), systemImage: "doc.badge.plus") {
                close(then: { importProfile() })
            }
            ProfileMenuRow(title: L("Импортировать профиль Happ…"), systemImage: "arrow.down.doc") {
                close(then: { happImportInput = "" })
            }
            // Esc closes the card.
            Button("") { isOpen = false }
                .keyboardShortcut(.cancelAction)
                .frame(width: 0, height: 0)
                .opacity(0)
                .accessibilityHidden(true)
        }
        .padding(.vertical, 6)
        .frame(width: Self.cardWidth, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(SakugaTheme.card))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(SakugaTheme.ink, lineWidth: 2))
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(SakugaTheme.softShadow).offset(x: 4, y: 5))
        .overlay(alignment: .topTrailing) {
            // The notch pointing at the pill.
            Rectangle()
                .fill(SakugaTheme.card)
                .frame(width: 11, height: 11)
                .overlay(alignment: .topLeading) {
                    Path { path in
                        path.move(to: CGPoint(x: 0, y: 11))
                        path.addLine(to: CGPoint(x: 0, y: 0))
                        path.addLine(to: CGPoint(x: 11, y: 0))
                    }
                    .stroke(SakugaTheme.ink, lineWidth: 2)
                }
                .rotationEffect(.degrees(45))
                .offset(x: -28, y: -5)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L("Профиль правил"))
    }

    private func sectionHeader(_ text: String) -> some View {
        Text(text.uppercased())
            .font(.system(size: 10.5, weight: .black, design: .rounded))
            .tracking(0.5)
            .foregroundStyle(SakugaTheme.dim)
            .padding(.horizontal, 14)
            .padding(.top, 8)
            .padding(.bottom, 3)
            .accessibilityAddTraits(.isHeader)
    }

    // MARK: - Open / close

    private func unroll() {
        isMounted = true
        guard !calm else {
            reveal = 1
            return
        }
        reveal = 0
        let t = triggerRect
        fx?.puff(x: Double(t.minX) - 10, y: Double(t.maxY) + 14, n: 4, size: 11, vx: -62, vy: 8, life: 0.2)
        fx?.puff(x: Double(t.maxX) + 10, y: Double(t.maxY) + 14, n: 4, size: 11, vx: 62, vy: 8, life: 0.2)
        fx?.sfx(.pon, x: Double(t.minX) - 30, y: Double(t.minY) + 4, size: 46, rot: -0.1, life: 0.5)
        DispatchQueue.main.async {
            withAnimation(.spring(response: 0.36, dampingFraction: 0.86)) {
                reveal = 1
            } completion: {
                guard isOpen, !calm else { return }
                fx?.kira(x: Double(cardRect.minX) + 12, y: Double(cardRect.maxY) - 4, r: 10, life: 0.35)
            }
        }
    }

    private func rollUp() {
        guard isMounted else { return }
        guard !calm else {
            reveal = 0
            isMounted = false
            return
        }
        let c = cardRect
        withAnimation(.easeIn(duration: 0.26)) {
            reveal = 0
        } completion: {
            guard !isOpen else { return }
            isMounted = false
            fx?.donut(x: Double(c.midX), y: Double(c.minY) + 6, r: 16, vx: 0, vy: -40, life: 0.45, tilt: 0)
            fx?.sfx(.shu, x: Double(c.midX) + 40, y: Double(c.minY) + 18, size: 44, rot: -0.07, life: 0.4)
        }
    }

    /// Closes the card, then runs `action` once it has rolled up (sheets and dialogs open after it).
    private func close(then action: @escaping () -> Void) {
        isOpen = false
        DispatchQueue.main.asyncAfter(deadline: .now() + (calm ? 0 : 0.28), execute: action)
    }

    private func choose(_ profile: RuleProfile) {
        let next = profile.applied(to: vm.rules)
        guard next != vm.rules else {
            isOpen = false
            return
        }
        if profile.isBuiltIn {
            isOpen = false
            onApply(next, [.sites], L("Режим «%@» включён", profile.name))
        } else {
            close(then: { profileToApply = profile })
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

/// A row of the profile card: hover lights it and draws the accent bar on the left; the current
/// profile has a check. Saved profiles also show export and delete on hover.
private struct ProfileMenuRow: View {
    let title: String
    var systemImage: String? = nil
    var isCurrent: Bool = false
    var onExport: (() -> Void)? = nil
    var onDelete: (() -> Void)? = nil
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        HStack(spacing: 8) {
            Button(action: action) {
                HStack(spacing: 9) {
                    Group {
                        if isCurrent {
                            Image(systemName: "checkmark")
                                .foregroundStyle(VGTokens.Colors.statusProtected)
                        } else if let systemImage {
                            Image(systemName: systemImage)
                                .foregroundStyle(SakugaTheme.dim)
                        } else {
                            Color.clear
                        }
                    }
                    .font(.system(size: 11, weight: .heavy))
                    .frame(width: 14)
                    .accessibilityHidden(true)
                    Text(title)
                        .font(.system(size: 13.5, weight: isCurrent ? .heavy : .semibold))
                        .foregroundStyle(SakugaTheme.ink)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(isCurrent ? .isSelected : [])

            if hovering, let onExport {
                iconButton("square.and.arrow.up", label: L("Экспортировать профиль"), action: onExport)
            }
            if hovering, let onDelete {
                iconButton("trash", label: L("Удалить профиль"), action: onDelete)
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, 10)
        .frame(height: 30)
        .background(hovering ? SakugaTheme.surface2 : Color.clear)
        .overlay(alignment: .leading) {
            if hovering {
                UnevenRoundedRectangle(bottomTrailingRadius: 4, topTrailingRadius: 4)
                    .fill(SakugaTheme.accent)
                    .frame(width: 4)
                    .padding(.vertical, 3)
            }
        }
        .onHover { hovering = $0 }
    }

    private func iconButton(_ name: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: name)
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(SakugaTheme.dim)
                .frame(width: 22, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(label)
        .accessibilityLabel(label)
    }
}

/// Unrolls a card from its top edge like a scroll: only the top `progress` of it shows, and a roller
/// rides the lower edge, thinning away as it settles. Animatable, so every frame of a spring is drawn.
private struct ScrollUnfurl: ViewModifier, Animatable {
    var progress: CGFloat

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func body(content: Content) -> some View {
        let p = min(max(progress, 0), 1)
        content
            .mask(alignment: .top) {
                GeometryReader { g in
                    // Extra room on the sides and below for the border shadow.
                    Rectangle()
                        .frame(width: g.size.width + 16, height: max(0, (g.size.height + 10) * p))
                        .offset(x: -4)
                }
            }
            .overlay(alignment: .top) {
                GeometryReader { g in
                    let thickness = 12 * min(1, (1 - p) * 5)
                    if thickness > 0.5 {
                        Capsule()
                            .fill(SakugaTheme.card)
                            .overlay(Capsule().strokeBorder(SakugaTheme.ink, lineWidth: 2))
                            .overlay(
                                Capsule()
                                    .fill(SakugaTheme.softShadow)
                                    .frame(height: thickness * 0.3)
                                    .offset(y: thickness * 0.2)
                            )
                            .frame(width: g.size.width + 8, height: thickness)
                            .offset(x: -4, y: g.size.height * p - thickness / 2)
                            .allowsHitTesting(false)
                    }
                }
            }
            .allowsHitTesting(p > 0.95)
    }
}
