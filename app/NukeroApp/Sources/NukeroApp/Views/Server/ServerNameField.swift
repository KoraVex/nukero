import SwiftUI
import NukeroSchema

// MARK: - Server Name
/// Name input shared by «Добавить сервер» and «Переименовать»; mirrors the backend's rules.
struct ServerNameField: View {
    @Binding var name: String
    var placeholder: String

    private var isInvalid: Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && ServerProfile.normalizedName(trimmed) == nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            SakugaField(placeholder, text: $name, isInvalid: isInvalid, monospaced: false)
                .accessibilityLabel(L("Название сервера"))
            if isInvalid {
                Text(NukeroService.invalidNameMessage)
                    .font(VGTokens.Typography.caption)
                    .foregroundStyle(VGTokens.Colors.statusDanger)
            }
        }
    }
}
