import SwiftUI
import AppKit

public struct AppPickerSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var vm: NukeroViewModel

    @State private var installedApps: [DiscoveredApp] = []
    @State private var searchQuery: String = ""
    @State private var isLoading: Bool = true

    public init(vm: NukeroViewModel, initialQuery: String = "") {
        self.vm = vm
        _searchQuery = State(initialValue: initialQuery)
    }

    private var filteredApps: [DiscoveredApp] {
        if searchQuery.isEmpty {
            return installedApps
        }
        return installedApps.filter {
            $0.name.localizedCaseInsensitiveContains(searchQuery) ||
            $0.path.localizedCaseInsensitiveContains(searchQuery)
        }
    }

    public var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: VGPrimitives.Space.s2) {
                    Text(L("Добавить приложение"))
                        .font(VGTokens.Typography.sheetTitle)
                    Text(L("Выберите программу для маршрутизации через Nukero"))
                        .font(VGTokens.Typography.caption)
                        .foregroundStyle(VGTokens.Colors.textSecondary)
                }

                Spacer()

                SakugaButton(L("Выбрать .app…"), variant: .secondary, impact: .light, compact: true, opensSheet: true) {
                    openFilePicker()
                }
            }
            .padding(VGTokens.Spacing.sheetPadding)

            Divider().overlay(SakugaTheme.divider)

            VGSearchField(L("Поиск среди установленных приложений…"), text: $searchQuery)
                .padding(.horizontal, VGTokens.Spacing.sheetPadding)
                .padding(.vertical, VGTokens.Spacing.gridGap)

            Divider().overlay(SakugaTheme.divider)

            if isLoading {
                VGLoadingStateView(L("Поиск установленных приложений…"))
            } else if filteredApps.isEmpty {
                VGEmptyStateView(
                    icon: "app.dashed",
                    title: L("Приложения не найдены"),
                    message: L("Попробуйте изменить поисковый запрос или выберите .app вручную.")
                )
            } else {
                ScrollView {
                    LazyVStack(spacing: VGPrimitives.Space.s6) {
                        ForEach(filteredApps) { app in
                            let isAlreadyAdded = vm.rules.apps.contains(where: { $0.bundlePath == app.path })

                            HStack(spacing: VGTokens.Spacing.gridGap) {
                                Image(nsImage: AppIconCache.shared.iconOrDefault(forAppPath: app.path))
                                    .resizable()
                                    .frame(width: 28, height: 28)
                                    .accessibilityHidden(true)

                                VStack(alignment: .leading, spacing: VGPrimitives.Space.s2) {
                                    Text(app.name)
                                        .font(VGTokens.Typography.cardTitle)
                                        .foregroundStyle(VGTokens.Colors.textPrimary)
                                        .lineLimit(1)
                                    Text(app.path)
                                        .font(VGTokens.Typography.caption)
                                        .foregroundStyle(VGTokens.Colors.textSecondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }

                                Spacer(minLength: VGPrimitives.Space.s10)

                                if isAlreadyAdded {
                                    VGStatusBadge(L("Добавлено"), tone: .neutral)
                                } else {
                                    SakugaButton(L("Добавить"), variant: .primary, impact: .medium, compact: true, opensSheet: true) {
                                        vm.addApp(name: app.name, bundlePath: app.path, action: .proxy)
                                        dismiss()
                                    }
                                }
                            }
                            .padding(.horizontal, VGComponentTokens.Row.horizontalPadding)
                            .padding(.vertical, VGComponentTokens.Row.verticalPadding)
                            .vgHoverRow(cornerRadius: VGComponentTokens.Row.cornerRadius)
                        }
                    }
                    .padding(.horizontal, VGTokens.Spacing.sheetPadding)
                    .padding(.vertical, VGTokens.Spacing.gridGap)
                }
            }

            Divider().overlay(SakugaTheme.divider)

            HStack {
                Spacer()
                SakugaButton(L("Закрыть"), variant: .secondary, impact: .light, compact: true, opensSheet: true) {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, VGTokens.Spacing.sheetPadding)
            .padding(.vertical, VGTokens.Spacing.gridGap)
        }
        .frame(width: 580, height: 480)
        .background(SakugaTheme.background)
        .task {
            isLoading = true
            installedApps = await AppDiscoveryService.shared.scanInstalledApps()
            isLoading = false
        }
    }

    private func openFilePicker() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")

        if panel.runModal() == .OK, let selectedUrl = panel.url {
            let path = selectedUrl.path
            let name = (selectedUrl.lastPathComponent as NSString).deletingPathExtension
            vm.addApp(name: name, bundlePath: path, action: .proxy)
            dismiss()
        }
    }
}
