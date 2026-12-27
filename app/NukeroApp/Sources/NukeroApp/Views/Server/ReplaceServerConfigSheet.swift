import SwiftUI
import NukeroSchema

// MARK: - Replace Server Config Sheet
/// Replaces one profile's config in place (any format), keeping its id and name.
/// AmneziaWG profiles are edited only this way: there is no Xray JSON to show for them.
struct ReplaceServerConfigSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var vm: NukeroViewModel
    let server: ServerProfile

    @State private var input: String = ""

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 2) {
                Text(L("Заменить конфигурацию"))
                    .font(VGTokens.Typography.sheetTitle)
                Text("«\(server.name)» · \(server.protocolDisplay)")
                    .font(VGTokens.Typography.caption)
                    .foregroundStyle(VGTokens.Colors.textSecondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(VGTokens.Spacing.sheetPadding)

            Divider().overlay(SakugaTheme.divider)

            VStack(alignment: .leading, spacing: 14) {
                ServerConfigInputField(text: $input, placeholder: L("Новая ссылка, ключ vpn:// или содержимое .conf"))
                ServerImportPreview(text: input)
                if server.isActive {
                    Text(L("Сервер активен: новая конфигурация будет проверена и применена сразу, при ошибке вернётся прежняя."))
                        .font(VGTokens.Typography.caption)
                        .foregroundStyle(VGTokens.Colors.textSecondary)
                }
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
                    L("Заменить"),
                    variant: .primary,
                    impact: .high,
                    compact: true,
                    isLoading: vm.isUpdatingServer
                ) {
                    let text = input
                    Task {
                        if await vm.replaceServerConfig(id: server.id, text: text) {
                            input = ""
                            dismiss()
                        }
                    }
                }
                .disabled(!ServerImportFormat.isSubmittable(input) || ServerImportFormat.detect(input) == .subscription || vm.isUpdatingServer)
            }
            .padding(VGTokens.Spacing.sheetPadding)
        }
        .frame(width: 560)
        .background(SakugaTheme.background)
    }
}
