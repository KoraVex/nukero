import AppKit
import SwiftUI

/// ⌘K quick actions: one search field over protection, servers, checks and sections.
struct CommandPaletteSheet: View {
    @Bindable var vm: NukeroViewModel
    let openSection: (NavigationSection) -> Void
    let openDiagnostics: (DiagnosticsView.SubTab) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var query: String = ""
    @State private var highlighted: Int = 0
    @FocusState private var searchFocused: Bool

    struct Command: Identifiable {
        let id: String
        let icon: String
        let title: String
        let hint: String
        let run: () -> Void
    }

    private var commands: [Command] {
        var list: [Command] = []
        list.append(Command(
            id: "power", icon: "power",
            title: vm.isKillSwitchArmed ? L("Выключить защиту") : L("Включить защиту"),
            hint: GlobalHotkeyManager.shared.isEnabled ? GlobalHotkeyManager.shared.shortcut.display : ""
        ) { Task { await vm.toggleProtection() } })

        if vm.isPauseActive {
            list.append(Command(id: "resume", icon: "play.circle", title: L("Вернуть защиту после паузы"), hint: "") {
                Task { await vm.resumeFromPauseNow() }
            })
        } else if vm.isProtectionActive {
            list.append(Command(id: "pause", icon: "wifi", title: L("Пауза для входа в Wi-Fi"), hint: L("5 мин")) {
                guard CaptivePauseConsent.confirm(seconds: 300) else { return }
                Task { await vm.pauseForWifi(seconds: 300) }
            })
        }

        list.append(Command(id: "audit", icon: "checkmark.shield", title: L("Проверить утечки"), hint: L("Диагностика")) {
            openDiagnostics(.audit)
            Task { await vm.runSecurityAudit() }
        })

        if let ip = vm.status.exitIp, !ip.isEmpty {
            list.append(Command(id: "copy-ip", icon: "doc.on.doc", title: L("Скопировать выходной IP"), hint: ip) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(ip, forType: .string)
                vm.showToast(L("Выходной IP скопирован"))
            })
        }

        let activeId = vm.activeServer?.id
        for server in vm.servers where server.id != activeId {
            list.append(Command(id: "server-\(server.id)", icon: "server.rack",
                                title: L("Подключиться: %@", server.name), hint: server.protocolDisplay) {
                Task { _ = await vm.activateServer(id: server.id) }
            })
        }

        list.append(Command(id: "logs", icon: "doc.text.magnifyingglass", title: L("Открыть системные логи"), hint: L("Диагностика")) {
            openDiagnostics(.logs)
        })
        list.append(Command(id: "refresh", icon: "arrow.clockwise", title: L("Обновить статус"), hint: "") {
            Task { await vm.refreshStatus(fast: false) }
        })
        for section in NavigationSection.allCases {
            list.append(Command(id: "open-\(section.rawValue)", icon: section.iconName,
                                title: L("Открыть: %@", section.title), hint: "") {
                openSection(section)
            })
        }
        return list
    }

    private var filtered: [Command] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return commands }
        return commands.filter { $0.title.lowercased().contains(q) || $0.hint.lowercased().contains(q) }
    }

    var body: some View {
        let items = filtered
        VStack(spacing: 0) {
            HStack(spacing: VGPrimitives.Space.s10) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(SakugaTheme.accentText)
                    .accessibilityHidden(true)
                TextField(L("Что сделать?"), text: $query)
                    .textFieldStyle(.plain)
                    .font(VGTokens.Typography.sectionTitle)
                    .focused($searchFocused)
                    .onSubmit { run(items) }
                Text("esc")
                    .font(VGTokens.Typography.monoCaption)
                    .foregroundStyle(SakugaTheme.dim)
            }
            .padding(VGPrimitives.Space.s14)

            Rectangle().fill(SakugaTheme.divider).frame(height: 1)

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 2) {
                        if items.isEmpty {
                            Text(L("Ничего не найдено"))
                                .font(VGTokens.Typography.body)
                                .foregroundStyle(SakugaTheme.dim)
                                .padding(VGPrimitives.Space.s20)
                        }
                        ForEach(Array(items.enumerated()), id: \.element.id) { index, command in
                            Button {
                                highlighted = index
                                run(items)
                            } label: {
                                HStack(spacing: VGPrimitives.Space.s10) {
                                    Image(systemName: command.icon)
                                        .frame(width: 20)
                                        .foregroundStyle(index == highlighted ? SakugaTheme.accentText : SakugaTheme.dim)
                                        .accessibilityHidden(true)
                                    Text(command.title)
                                        .font(VGTokens.Typography.bodyEmphasis)
                                        .foregroundStyle(SakugaTheme.ink)
                                        .lineLimit(1)
                                    Spacer(minLength: VGPrimitives.Space.s8)
                                    Text(command.hint)
                                        .font(VGTokens.Typography.caption)
                                        .foregroundStyle(SakugaTheme.dim)
                                        .lineLimit(1)
                                }
                                .padding(.horizontal, VGPrimitives.Space.s12)
                                .frame(height: 38)
                                .background(
                                    RoundedRectangle(cornerRadius: SakugaTheme.Metrics.controlRadius, style: .continuous)
                                        .fill(index == highlighted ? SakugaTheme.surface2 : .clear)
                                )
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .id(index)
                            .onHover { if $0 { highlighted = index } }
                        }
                    }
                    .padding(VGPrimitives.Space.s6)
                }
                .onChange(of: highlighted) { _, next in proxy.scrollTo(next) }
            }
            .frame(height: 340)
        }
        .frame(width: 540)
        .background(SakugaTheme.background)
        .onAppear { searchFocused = true }
        .onChange(of: query) { _, _ in highlighted = 0 }
        .onKeyPress(.downArrow) {
            highlighted = min(highlighted + 1, max(items.count - 1, 0)); return .handled
        }
        .onKeyPress(.upArrow) {
            highlighted = max(highlighted - 1, 0); return .handled
        }
        .onExitCommand { dismiss() }
    }

    private func run(_ items: [Command]) {
        guard items.indices.contains(highlighted) else { return }
        let command = items[highlighted]
        dismiss()
        command.run()
    }
}
