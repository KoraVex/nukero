import SwiftUI

/// Server picker unfolding under the server card.
struct MenuBarServerList: View {
    @Bindable var vm: NukeroViewModel
    @Binding var query: String
    let isExpanded: Bool
    /// Rows stay mounted behind the moving clip until the closing animation ends.
    let isMounted: Bool
    /// Server name and whether protection was off when it was picked.
    let onActivated: (String, Bool) -> Void

    var body: some View {
        let layout = MenuBarServerListLayout(count: vm.servers.count)
        return VStack(spacing: 0) {
            if isMounted && vm.servers.count > 1 {
                VStack(spacing: MenuBarServerListLayout.gap) {
                    Rectangle().fill(VGTokens.Colors.divider).frame(height: 1)
                    if layout.hasSearch {
                        VGSearchField(L("Поиск серверов…"), text: $query)
                    }
                    serverList.frame(height: layout.viewportHeight)
                }
                .padding(.top, MenuBarServerListLayout.gap)
                .transition(.identity)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .modifier(DisclosureHeight(animatableData: isExpanded ? layout.height : 0))
        .clipped()
        .allowsHitTesting(isExpanded)
        .accessibilityHidden(!isExpanded)
    }

    @ViewBuilder private var serverList: some View {
        let subNames = Dictionary(uniqueKeysWithValues: vm.subscriptions.map { ($0.id, $0.name) })
        let filtered = ServerListSorting.sort(
            ServerListSorting.filter(vm.servers, query: query, subscriptionNames: subNames),
            mode: vm.sortMode, latencies: vm.serverLatencies
        )
        if filtered.isEmpty {
            Text(L("Ничего не найдено"))
                .font(VGTokens.Typography.caption)
                .foregroundStyle(VGTokens.Colors.textSecondary)
        } else {
            ScrollView {
                LazyVStack(spacing: VGPrimitives.Space.s2) {
                    ForEach(filtered) { server in
                        serverRow(server)
                    }
                }
            }
            .scrollBounceBehavior(.basedOnSize)
        }
    }

    private func serverRow(_ server: ServerProfile) -> some View {
        let isSwitching = vm.activatingServerId == server.id
        let ping = vm.serverLatencies[server.id]

        return Button {
            guard !server.isActive, vm.activatingServerId == nil else { return }
            let wasOff = !vm.isKillSwitchArmed
            Task {
                let ok = await vm.activateServer(id: server.id)
                if ok { onActivated(server.name, wasOff) }
            }
        } label: {
            HStack(spacing: VGPrimitives.Space.s8) {
                Text(server.name)
                    .font(server.isActive ? VGTokens.Typography.captionStrong : VGTokens.Typography.caption)
                    .foregroundStyle(VGTokens.Colors.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .minimumScaleFactor(0.85)

                if server.isActive {
                    Image(systemName: "checkmark")
                        .font(VGTokens.Typography.iconSmall)
                        .foregroundStyle(VGTokens.Colors.accentPrimary)
                        .accessibilityHidden(true)
                }
                Spacer(minLength: VGPrimitives.Space.s6)

                if isSwitching {
                    SakugaCompactSpinner()
                } else if let ping, let ms = ping.latencyMs, ping.reachable {
                    Text(L("%@ мс", "\(ms)"))
                        .font(VGTokens.Typography.monoCaption)
                        .monospacedDigit()
                        .foregroundStyle(VGTokens.Colors.textSecondary)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, VGPrimitives.Space.s8)
            .padding(.vertical, VGPrimitives.Space.s4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: MenuBarServerListLayout.rowHeight)
            .background(
                RoundedRectangle(cornerRadius: VGTokens.Radius.control, style: .continuous)
                    .fill(server.isActive ? VGTokens.Colors.surfaceLevel2 : .clear)
            )
            .vgHoverRow(cornerRadius: VGTokens.Radius.control)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(vm.activatingServerId != nil)
        .accessibilityLabel(server.isActive ? L("%@, активный", "\(server.name)") : server.name)
    }
}

struct MenuBarServerListLayout {
    static let rowHeight: CGFloat = 30
    static let gap = VGPrimitives.Space.s8
    let count: Int
    var hasSearch: Bool { count > 10 }
    // Reserve the viewport from the unfiltered count so typing never resizes the window.
    var viewportHeight: CGFloat {
        min(200, CGFloat(count) * Self.rowHeight + CGFloat(max(0, count - 1)) * VGPrimitives.Space.s2)
    }
    var height: CGFloat {
        1 + 2 * Self.gap + viewportHeight + (hasSearch ? VGPrimitives.Space.s32 + Self.gap : 0)
    }
}

// AppKit queries the hosting view's fitting size while tracking clicks. Expose the
// interpolated height to layout instead of the final height of an animated frame.
private struct DisclosureHeight: AnimatableModifier {
    var animatableData: CGFloat

    func body(content: Content) -> some View {
        content.frame(height: max(0, animatableData.rounded()), alignment: .top)
    }
}
