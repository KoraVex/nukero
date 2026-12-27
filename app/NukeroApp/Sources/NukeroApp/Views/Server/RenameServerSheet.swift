import SwiftUI
import NukeroSchema

// MARK: - Rename Server Sheet
/// Renames one profile. The tunnel is not touched: the name is in no daemon config.
struct RenameServerSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var vm: NukeroViewModel
    let server: ServerProfile

    @State private var name: String

    init(vm: NukeroViewModel, server: ServerProfile) {
        self.vm = vm
        self.server = server
        _name = State(initialValue: server.name)
    }

    private var newName: String? {
        ServerProfile.normalizedName(name)
    }

    private var canSave: Bool {
        guard !vm.isUpdatingServer, let newName else { return false }
        return newName != server.name
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 2) {
                Text(L("Переименовать сервер"))
                    .font(VGTokens.Typography.sheetTitle)
                Text("\(server.host):\(server.port) · \(server.protocolDisplay)")
                    .font(VGTokens.Typography.caption)
                    .foregroundStyle(VGTokens.Colors.textSecondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(VGTokens.Spacing.sheetPadding)

            Divider().overlay(SakugaTheme.divider)

            VStack(alignment: .leading, spacing: 10) {
                ServerNameField(name: $name, placeholder: L("Название"))
                    .onSubmit(save)
                Text(L("Флаг в начале названия (например, 🇩🇪) показывается в списке серверов и в меню."))
                    .font(VGTokens.Typography.caption)
                    .foregroundStyle(VGTokens.Colors.textSecondary)
            }
            .padding(VGTokens.Spacing.sheetPadding)

            Divider().overlay(SakugaTheme.divider)

            HStack {
                SakugaButton(L("Отмена"), variant: .secondary, impact: .light, compact: true) {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Spacer()

                SakugaButton(
                    L("Сохранить"),
                    variant: .primary,
                    impact: .medium,
                    compact: true,
                    isLoading: vm.isUpdatingServer,
                    action: save
                )
                .disabled(!canSave)
            }
            .padding(VGTokens.Spacing.sheetPadding)
        }
        .frame(width: 440)
        .background(SakugaTheme.background)
    }

    private func save() {
        guard canSave, let newName else { return }
        Task {
            if await vm.renameServer(id: server.id, name: newName) {
                dismiss()
            }
        }
    }
}
