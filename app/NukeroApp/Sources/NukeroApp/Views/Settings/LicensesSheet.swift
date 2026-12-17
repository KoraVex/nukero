import SwiftUI

/// One bundled license file from `Contents/Resources/backend/third_party/LICENSES`.
struct BundledLicense: Identifiable, Hashable {
    let id: String
    let title: String
    let url: URL?
    /// Notice compiled into the app itself (code ported into Nukero), shown instead of a file.
    var inlineText: String? = nil

    /// Notices of code ported into the app (not separate binaries): listed after the bundled files.
    static let appNotices: [BundledLicense] = [
        BundledLicense(id: "sakuga-vfx.LICENSE", title: "sakuga-vfx · MIT", url: nil, inlineText: SakugaVFXNotice.text),
    ]

    static var directory: URL? {
        Bundle.main.resourceURL?.appendingPathComponent("backend/third_party/LICENSES", isDirectory: true)
    }

    /// Readable names for the known files; anything new shows its file name.
    static func title(for fileName: String) -> String {
        switch fileName {
        case "sing-box.LICENSE": return "sing-box · GPL-3.0"
        case "sing-box.THIRD_PARTY.txt": return L("sing-box · библиотеки")
        case "Xray-core.LICENSE": return "Xray-core · MPL-2.0"
        case "nukero-awg.THIRD_PARTY.txt": return L("AmneziaWG · библиотеки")
        case "rulesets.NOTICE.txt": return L("Наборы правил")
        default: return fileName
        }
    }

    static func load(from directory: URL? = directory) -> [BundledLicense] {
        guard let directory,
              let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return [] }
        return names
            .filter { !$0.hasPrefix(".") }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            .map { BundledLicense(id: $0, title: title(for: $0), url: directory.appendingPathComponent($0)) }
    }
}

struct LicensesSheet: View {
    @Environment(\.dismiss) private var dismiss

    @State private var licenses: [BundledLicense] = []
    @State private var selected: BundledLicense?
    @State private var text: String = ""

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 2) {
                Text(L("Лицензии компонентов"))
                    .font(VGTokens.Typography.sheetTitle)
                Text(L("Nukero — MIT. Встроенные компоненты распространяются по своим лицензиям."))
                    .font(VGTokens.Typography.caption)
                    .foregroundStyle(VGTokens.Colors.textSecondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(VGTokens.Spacing.sheetPadding)

            Divider().overlay(SakugaTheme.divider)

            if licenses.isEmpty {
                Text(L("Тексты лицензий не найдены в этой сборке."))
                    .font(VGTokens.Typography.body)
                    .foregroundStyle(VGTokens.Colors.textSecondary)
                    .frame(maxWidth: .infinity, minHeight: 300)
            } else {
                HStack(alignment: .top, spacing: 0) {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(licenses) { license in
                            Button {
                                select(license)
                            } label: {
                                Text(license.title)
                                    .font(VGTokens.Typography.captionStrong)
                                    .foregroundStyle(SakugaTheme.ink)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 7)
                                    .background(
                                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                                            .fill(selected == license ? SakugaTheme.surface2 : Color.clear)
                                    )
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(selected == license ? .isSelected : [])
                        }
                        Spacer()
                    }
                    .frame(width: 200)
                    .padding(10)

                    Divider().overlay(SakugaTheme.divider)

                    ScrollView {
                        Text(text)
                            .font(VGTokens.Typography.monoCaption)
                            .foregroundStyle(VGTokens.Colors.textPrimary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(12)
                    }
                    .background(SakugaTheme.surface2.opacity(0.5))
                }
                .frame(height: 400)
            }

            Divider().overlay(SakugaTheme.divider)

            HStack {
                Spacer()
                SakugaButton(L("Готово"), variant: .primary, impact: .light, compact: true) { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(VGTokens.Spacing.sheetPadding)
        }
        .frame(width: 720)
        .background(SakugaTheme.background)
        .onAppear {
            licenses = BundledLicense.load() + BundledLicense.appNotices
            if let first = licenses.first { select(first) }
        }
    }

    private func select(_ license: BundledLicense) {
        selected = license
        if let inline = license.inlineText {
            text = inline
        } else if let url = license.url, let contents = try? String(contentsOf: url, encoding: .utf8) {
            text = contents
        } else {
            text = L("Не удалось прочитать файл.")
        }
    }
}
