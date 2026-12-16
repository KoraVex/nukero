import SwiftUI
import AppKit

public struct AppsManagementView: View {
    @Bindable var vm: NukeroViewModel
    @State private var showingPickerSheet: Bool = false
    @State private var filterQuery: String = ""

    private var filteredApps: [AppRule] {
        vm.rules.apps.filter { app in
            if filterQuery.isEmpty { return true }
            return app.name.localizedCaseInsensitiveContains(filterQuery) ||
                   app.bundlePath.localizedCaseInsensitiveContains(filterQuery)
        }
    }

    private func binding(for app: AppRule) -> Binding<AppRule> {
        Binding(
            get: { vm.rules.apps.first(where: { $0.id == app.id }) ?? app },
            set: { updated in
                if let idx = vm.rules.apps.firstIndex(where: { $0.id == app.id }) {
                    vm.rules.apps[idx] = updated
                }
            }
        )
    }

    public var body: some View {
        VStack(spacing: 0) {
            VGPageHeader(
                title: L("Приложения"),
                subtitle: L("Правила трафика и локальная сеть")
            ) {
                SakugaButton(L("Добавить приложение"), systemImage: "plus", variant: .primary, impact: .medium) {
                    showingPickerSheet = true
                }
            }

            if !vm.rules.apps.isEmpty {
                HStack(spacing: 12) {
                    VGSearchField(L("Фильтр добавленных приложений…"), text: $filterQuery)
                        .frame(maxWidth: 340)

                    Spacer()

                    Text(L("Правил: %@", "\(filteredApps.count)"))
                        .font(VGTokens.Typography.captionEmphasis)
                        .monospacedDigit()
                        .foregroundStyle(VGTokens.Colors.textSecondary)
                }
                .padding(.horizontal, VGTokens.Spacing.pagePadding)
                .padding(.vertical, 12)

                Divider().opacity(0.5)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    LanAllowSectionCard(vm: vm)
                        .padding(.horizontal, VGTokens.Spacing.pagePadding)
                        .padding(.top, 12)

                    HStack(alignment: .top, spacing: VGPrimitives.Space.s8) {
                        Image(systemName: "info.circle")
                            .font(VGTokens.Typography.captionEmphasis)
                            .foregroundStyle(VGTokens.Colors.textSecondary)
                            .accessibilityHidden(true)

                        Text(L("Для системного DNS задайте правила в разделе «Сайты и домены»."))
                            .font(VGTokens.Typography.caption)
                            .foregroundStyle(VGTokens.Colors.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, VGTokens.Spacing.pagePadding)
                    .padding(.top, VGPrimitives.Space.s8)

                    if vm.rules.apps.isEmpty {
                        VGEmptyStateView(
                            icon: "app.badge.checkmark",
                            title: L("Нет добавленных приложений"),
                            message: L("Добавьте приложения, чтобы явно направить их трафик через туннель или в обход VPN.")
                        )
                    } else if filteredApps.isEmpty {
                        VGEmptyStateView(
                            icon: "magnifyingglass",
                            title: L("Ничего не найдено"),
                            message: L("По запросу «%@» нет подходящих приложений.", "\(filterQuery)")
                        )
                    } else {
                        LazyVStack(spacing: 8) {
                            ForEach(filteredApps) { app in
                                AppRuleRow(
                                    app: binding(for: app),
                                    onChanged: { vm.hasUnappliedChanges = true },
                                    onDelete: { vm.removeApp(id: app.id) }
                                )
                            }
                        }
                        .padding(.horizontal, VGTokens.Spacing.pagePadding)
                        .padding(.vertical, 14)
                    }
                }
            }

            if vm.hasUnappliedChanges {
                VGUnsavedChangesBar(
                    isApplying: vm.isApplyingRules,
                    onDiscard: { vm.discardChanges() },
                    onApply: { Task { await vm.applyChanges() } }
                )
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.snappy(duration: 0.2), value: vm.hasUnappliedChanges)
        .sheet(isPresented: $showingPickerSheet) {
            AppPickerSheet(vm: vm)
        }
    }
}

private struct AppRuleRow: View {
    @Binding var app: AppRule
    let onChanged: () -> Void
    let onDelete: () -> Void

    var body: some View {
        HStack(spacing: 14) {
            HStack(spacing: 12) {
                Image(nsImage: AppIconCache.shared.iconOrDefault(forAppPath: app.bundlePath))
                    .resizable()
                    .frame(width: 30, height: 30)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 8) {
                        Text(app.name)
                            .font(VGTokens.Typography.cardTitle)
                            .foregroundStyle(VGTokens.Colors.textPrimary)
                            .lineLimit(1)

                        if !AppIconCache.shared.exists(app.bundlePath) {
                            VGStatusBadge(L("Не найдено"), tone: .danger)
                        }
                    }

                    Text(app.bundlePath)
                        .font(VGTokens.Typography.caption)
                        .foregroundStyle(VGTokens.Colors.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            .opacity(app.enabled ? 1.0 : 0.45)

            Spacer(minLength: 12)

            SakugaTabs(
                items: RuleAction.allCases.map { SakugaTabItem(id: $0, title: $0.displayName) },
                selection: $app.action,
                compact: true,
                inline: true
            )
            .fixedSize()
            .opacity(app.enabled ? 1.0 : 0.45)
            .onChange(of: app.action) { _, _ in
                onChanged()
            }

            SakugaCompactToggle(
                isOn: $app.enabled,
                label: app.enabled ? L("Отключить правило для %@", "\(app.name)") : L("Включить правило для %@", "\(app.name)")
            )
            .onChange(of: app.enabled) { _, _ in
                onChanged()
            }
            .help(app.enabled ? L("Отключить правило") : L("Включить правило"))

            Button(action: onDelete) {
                Image(systemName: "trash")
                    .font(VGTokens.Typography.body)
            }
            .buttonStyle(VGIconButtonStyle(isDestructive: true))
            .help(L("Удалить правило"))
            .accessibilityLabel(L("Удалить правило для %@", "\(app.name)"))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .vgHoverRow(cornerRadius: VGTokens.Radius.control)
    }
}
