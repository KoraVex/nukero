import SwiftUI
import AppKit
import NukeroSchema

/// «Приложения»: everything goes through the tunnel; this page holds only the exceptions.
/// Each change applies at once (no «Применить» bar) with an «Отменить» toast.
public struct AppsManagementView: View {
    @Bindable var vm: NukeroViewModel
    let openWebsites: () -> Void

    @State private var pickerRequest: PickerRequest? = nil
    @State private var filterQuery: String = ""
    @State private var filter: AppFilter = .all
    @State private var undo: UndoOffer? = nil
    @State private var confirmedId: String? = nil
    private let monitor = TrafficMonitorService.shared

    public init(vm: NukeroViewModel, openWebsites: @escaping () -> Void = {}) {
        self.vm = vm
        self.openWebsites = openWebsites
    }

    private struct PickerRequest: Identifiable {
        let id = UUID()
        let query: String
    }

    private struct UndoOffer: Equatable {
        let id = UUID()
        let text: String
        let previous: [AppRule]
    }

    enum AppFilter: Hashable { case all, proxy, direct, block }

    private var visibleApps: [AppRule] {
        vm.rules.apps.filter { app in
            let matchesQuery = filterQuery.isEmpty
                || app.name.localizedCaseInsensitiveContains(filterQuery)
                || app.bundlePath.localizedCaseInsensitiveContains(filterQuery)
            let matchesFilter: Bool = {
                switch filter {
                case .all: return true
                case .proxy: return app.enabled && app.action == .proxy
                case .direct: return app.enabled && app.action == .direct
                case .block: return app.enabled && app.action == .block
                }
            }()
            return matchesQuery && matchesFilter
        }
    }

    public var body: some View {
        VStack(spacing: 0) {
            VGPageHeader(
                title: L("Приложения"),
                subtitle: L("Какие программы идут через VPN, а какие мимо")
            ) {
                SakugaButton(L("Добавить приложение"), systemImage: "plus", variant: .primary, impact: .medium, compact: true) {
                    pickerRequest = PickerRequest(query: "")
                }
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    defaultRuleLine

                    if vm.rules.apps.isEmpty {
                        VGCard(padding: VGTokens.Spacing.cardPadding) {
                            VGEmptyStateView(
                                icon: "app.badge.checkmark",
                                title: L("Исключений пока нет"),
                                message: L("Все программы идут через туннель. Добавьте программу, чтобы пустить её мимо VPN или запретить ей сеть.")
                            )
                        }
                    } else {
                        toolbar
                        appList
                    }

                    suggestionsLine

                    LanAllowSectionCard(vm: vm)
                        .padding(.top, 8)
                }
                .padding(VGTokens.Spacing.pagePadding)
                .padding(.bottom, undo == nil ? 0 : 56)
            }
        }
        .overlay(alignment: .bottom) { undoToast }
        .sheet(item: $pickerRequest) { request in
            AppPickerSheet(vm: vm, initialQuery: request.query)
        }
    }

    // MARK: - Header lines

    private var defaultRuleLine: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(VGTokens.Colors.statusProtected)
                .frame(width: 7, height: 7)
                .accessibilityHidden(true)
            (Text(L("Остальные приложения идут через туннель.")).fontWeight(.bold).foregroundColor(SakugaTheme.ink)
             + Text(" ") + Text(L("Здесь — только исключения.")))
                .font(VGTokens.Typography.caption)
                .foregroundStyle(SakugaTheme.dim)
            Spacer(minLength: 8)
            Button(L("Правила для сайтов →"), action: openWebsites)
                .buttonStyle(.plain)
                .font(VGTokens.Typography.captionStrong)
                .foregroundStyle(SakugaTheme.accentText)
        }
        .padding(.horizontal, 2)
    }

    private var toolbar: some View {
        let apps = vm.rules.apps
        func count(_ action: RuleAction) -> Int { apps.filter { $0.enabled && $0.action == action }.count }
        return HStack(spacing: 10) {
            VGSearchField(L("Найти приложение…"), text: $filterQuery)
            SakugaSegmented(
                items: [
                    .init(id: AppFilter.all, title: L("Все %@", "\(apps.count)")),
                    .init(id: AppFilter.proxy, title: L("Туннель %@", "\(count(.proxy))")),
                    .init(id: AppFilter.direct, title: L("Напрямую %@", "\(count(.direct))")),
                    .init(id: AppFilter.block, title: L("Блок %@", "\(count(.block))"))
                ],
                selection: $filter,
                label: L("Показать"),
                light: true
            )
            .fixedSize()
        }
    }

    // MARK: - List

    @ViewBuilder
    private var appList: some View {
        let apps = visibleApps
        if apps.isEmpty {
            Text(filterQuery.isEmpty ? L("В этом режиме приложений нет") : L("По запросу «%@» нет подходящих приложений.", filterQuery))
                .font(VGTokens.Typography.caption)
                .foregroundStyle(SakugaTheme.dim)
                .padding(.vertical, 18)
                .frame(maxWidth: .infinity)
        } else {
            let byApp = monitor.ledger.bytesByApp
            VStack(spacing: 0) {
                ForEach(Array(apps.enumerated()), id: \.element.id) { index, app in
                    if index > 0 {
                        Rectangle().fill(SakugaTheme.divider).frame(height: 1)
                    }
                    AppRuleRow(
                        app: app,
                        sessionBytes: AppTrafficMatcher.bytes(for: app, in: byApp),
                        isConfirmed: confirmedId == app.id,
                        onSelect: { action in setMode(app, action) },
                        onReveal: { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: app.bundlePath)]) },
                        onDelete: { remove(app) }
                    )
                }
            }
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(SakugaTheme.card))
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(SakugaTheme.divider, lineWidth: 1.5))
        }
    }

    @ViewBuilder
    private var suggestionsLine: some View {
        let found = AppTrafficMatcher.suggestions(
            rules: vm.rules.apps,
            byApp: monitor.ledger.bytesByApp,
            minBytes: 50 * 1024 * 1024,
            limit: 3
        )
        if !found.isEmpty {
            HStack(spacing: 8) {
                Text(L("Много трафика без правила:"))
                    .font(VGTokens.Typography.caption)
                    .foregroundStyle(SakugaTheme.dim)
                ForEach(found, id: \.name) { item in
                    Button {
                        pickerRequest = PickerRequest(query: item.name)
                    } label: {
                        Text("＋ \(item.name) · \(ByteCountFormatter.string(fromByteCount: item.bytes, countStyle: .binary))")
                            .font(VGTokens.Typography.captionStrong)
                            .foregroundStyle(SakugaTheme.ink)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 2)
                            .overlay(Capsule().strokeBorder(SakugaTheme.divider, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .help(L("Выбрать программу и задать ей правило"))
                }
            }
            .padding(.horizontal, 2)
        }
    }

    // MARK: - Changes (applied at once)

    private func setMode(_ app: AppRule, _ action: RuleAction) {
        guard !(app.enabled && app.action == action) else { return }
        let previous = vm.rules.apps
        var next = previous
        guard let index = next.firstIndex(where: { $0.id == app.id }) else { return }
        next[index].action = action
        next[index].enabled = true
        commit(next, previous: previous, confirm: app.id, text: "\(app.name) → \(action.displayName)")
    }

    private func remove(_ app: AppRule) {
        let previous = vm.rules.apps
        commit(previous.filter { $0.id != app.id }, previous: previous, confirm: nil,
               text: L("%@: правило удалено — снова через туннель", app.name))
    }

    private func commit(_ next: [AppRule], previous: [AppRule], confirm id: String?, text: String) {
        Task {
            guard await vm.commitApps(next) else { return }
            if let id {
                confirmedId = id
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
                    if confirmedId == id { confirmedId = nil }
                }
            }
            showUndo(UndoOffer(text: text, previous: previous))
        }
    }

    private func showUndo(_ offer: UndoOffer) {
        withAnimation(.spring(response: 0.3, dampingFraction: 0.75)) { undo = offer }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
            withAnimation(.easeOut(duration: 0.2)) {
                if undo?.id == offer.id { undo = nil }
            }
        }
    }

    @ViewBuilder
    private var undoToast: some View {
        if let undo {
            HStack(spacing: 14) {
                Text(undo.text)
                    .font(VGTokens.Typography.bodyEmphasis)
                    .foregroundStyle(SakugaTheme.ink)
                    .lineLimit(1)
                Button(L("Отменить")) {
                    let previous = undo.previous
                    withAnimation(.easeOut(duration: 0.15)) { self.undo = nil }
                    Task { _ = await vm.commitApps(previous) }
                }
                .buttonStyle(.plain)
                .font(VGTokens.Typography.bodyEmphasis.weight(.heavy))
                .foregroundStyle(SakugaTheme.accentText)
                .keyboardShortcut("z", modifiers: .command)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(RoundedRectangle(cornerRadius: 13, style: .continuous).fill(SakugaTheme.card))
            .overlay(RoundedRectangle(cornerRadius: 13, style: .continuous).strokeBorder(SakugaTheme.ink, lineWidth: 2))
            .background(RoundedRectangle(cornerRadius: 13, style: .continuous).fill(SakugaTheme.softShadow).offset(x: 4, y: 5))
            .padding(.bottom, 18)
            .transition(.move(edge: .bottom).combined(with: .opacity))
            .accessibilityElement(children: .contain)
        }
    }
}

// MARK: - Row

private struct AppRuleRow: View {
    let app: AppRule
    let sessionBytes: Int64?
    let isConfirmed: Bool
    let onSelect: (RuleAction) -> Void
    let onReveal: () -> Void
    let onDelete: () -> Void

    @State private var hovering = false
    @State private var word = false
    @State private var stageRect: CGRect = .zero
    @Environment(\.sakugaFX) private var fx
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("sakugaQuietMode") private var quietMode: Bool = false

    private var exists: Bool { AppIconCache.shared.exists(app.bundlePath) }
    private var calm: Bool { quietMode || reduceMotion }

    var body: some View {
        HStack(spacing: 12) {
            Image(nsImage: AppIconCache.shared.iconOrDefault(forAppPath: app.bundlePath))
                .resizable()
                .frame(width: 28, height: 28)
                .opacity(exists ? 1 : 0.5)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 8) {
                    Text(app.name)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(SakugaTheme.ink)
                        .lineLimit(1)
                    if !exists {
                        VGStatusBadge(L("Не найдено"), tone: .danger)
                    } else if !app.enabled {
                        VGStatusBadge(L("На паузе"), tone: .warning)
                    }
                }
                activityLine
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            AppModeSwitch(selection: app.enabled ? app.action : nil, appName: app.name, onSelect: onSelect)
                .overlay(alignment: .top) {
                    if word {
                        Text("カチッ!")
                            .font(.system(size: 18, weight: .black, design: .rounded))
                            .foregroundStyle(SakugaTheme.accent)
                            .shadow(color: SakugaTheme.background, radius: 0, x: 1.5, y: 1.5)
                            .rotationEffect(.degrees(-8))
                            .fixedSize()
                            .offset(y: -22)
                            .transition(.scale(scale: 2).combined(with: .opacity))
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }

            Menu {
                Button(L("Показать в Finder"), systemImage: "folder", action: onReveal)
                    .disabled(!exists)
                Divider()
                Button(L("Удалить правило"), systemImage: "trash", role: .destructive, action: onDelete)
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 13, weight: .heavy))
                    .foregroundStyle(SakugaTheme.dim)
                    .frame(width: 28, height: 28)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel(L("Действия с %@", app.name))
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 50)
        .background(hovering ? SakugaTheme.surface2.opacity(0.5) : Color.clear)
        .overlay(
            Rectangle()
                .strokeBorder(SakugaTheme.accent.opacity(isConfirmed && !calm ? 0.7 : 0), lineWidth: 2)
                .animation(.easeOut(duration: 0.5), value: isConfirmed)
        )
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .sakugaStageFrame($stageRect)
        .onChange(of: isConfirmed) { _, now in
            guard now, !calm else { return }
            withAnimation(.spring(response: 0.14, dampingFraction: 0.5)) { word = true }
            fx?.kira(x: Double(stageRect.maxX) - 60, y: Double(stageRect.minY) + 8, r: 10, life: 0.6)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                withAnimation(.easeOut(duration: 0.2)) { word = false }
            }
        }
    }

    @ViewBuilder
    private var activityLine: some View {
        let (text, tint): (String, Color) = {
            if !exists { return (L("Программы нет на этом Mac"), SakugaTheme.divider) }
            if !app.enabled { return (L("Правило на паузе — выберите режим"), SakugaTheme.divider) }
            switch app.action {
            case .block: return (L("Сеть запрещена"), VGTokens.Colors.statusDanger)
            case .direct: return (L("Мимо VPN"), VGTokens.Colors.statusWarning)
            case .proxy:
                if let bytes = sessionBytes, bytes > 0 {
                    return (L("%@ за сессию", ByteCountFormatter.string(fromByteCount: bytes, countStyle: .binary)), VGTokens.Colors.statusProtected)
                }
                return (L("Пока без трафика"), SakugaTheme.divider)
            }
        }()
        HStack(spacing: 6) {
            Circle().fill(tint).frame(width: 6, height: 6).accessibilityHidden(true)
            Text(text)
                .font(.system(size: 12))
                .foregroundStyle(SakugaTheme.dim)
                .lineLimit(1)
        }
    }
}

// MARK: - Mode switch

/// Slim three-way switch: the chosen mode reads by colour (green tunnel, amber direct, red block).
/// `selection == nil` is a paused rule: nothing is chosen and the outline is dashed.
private struct AppModeSwitch: View {
    let selection: RuleAction?
    let appName: String
    let onSelect: (RuleAction) -> Void

    @Namespace private var thumb
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("sakugaQuietMode") private var quietMode: Bool = false

    private func tint(_ action: RuleAction) -> Color {
        switch action {
        case .proxy: return VGTokens.Colors.statusProtected
        case .direct: return VGTokens.Colors.statusWarning
        case .block: return VGTokens.Colors.statusDanger
        }
    }

    var body: some View {
        HStack(spacing: 0) {
            ForEach(RuleAction.allCases) { action in
                let isOn = selection == action
                Button {
                    withAnimation(quietMode || reduceMotion ? .easeInOut(duration: 0.12) : .spring(response: 0.3, dampingFraction: 0.62)) {
                        onSelect(action)
                    }
                } label: {
                    Text(action.displayName)
                        .font(.system(size: 12, weight: isOn ? .heavy : .semibold, design: .rounded))
                        .foregroundStyle(isOn ? tint(action) : SakugaTheme.dim)
                        .padding(.horizontal, 10)
                        .frame(height: 24)
                        .background {
                            if isOn {
                                Capsule()
                                    .fill(tint(action).opacity(0.18))
                                    .matchedGeometryEffect(id: "thumb", in: thumb)
                            }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(action.displayName)
                .accessibilityAddTraits(isOn ? .isSelected : [])
            }
        }
        .padding(2)
        .overlay(
            Capsule().strokeBorder(SakugaTheme.divider, style: StrokeStyle(lineWidth: 1.5, dash: selection == nil ? [4, 3] : []))
        )
        .fixedSize()
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L("Режим для %@", appName))
    }
}
