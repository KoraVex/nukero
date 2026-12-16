import AppKit
import SwiftUI
import UniformTypeIdentifiers

public struct ServerExportSheet: View {
    @Environment(\.dismiss) private var dismiss
    let exported: NukeroService.ExportedServer

    @State private var copiedNotice: Bool = false
    @State private var savedNotice: Bool = false
    @State private var saveError: String?

    private var qrImage: NSImage? {
        QRCodeGenerator.generate(from: exported.payload)
    }

    private var formatLabel: String {
        switch exported.format {
        case "uri": return L("Ссылка (URI)")
        case "awg-conf": return L("Конфигурация WireGuard / AmneziaWG (.conf)")
        case "xray-json": return L("JSON-конфиг Xray")
        default: return exported.format
        }
    }

    public var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(L("Экспорт сервера: %@", exported.name))
                        .font(VGTokens.Typography.sheetTitle)
                        .lineLimit(1)
                    Text(formatLabel)
                        .font(VGTokens.Typography.caption)
                        .foregroundStyle(VGTokens.Colors.textSecondary)
                }
                Spacer()
            }
            .padding(VGTokens.Spacing.sheetPadding)

            Divider().overlay(SakugaTheme.divider)

            VStack(spacing: 14) {
                if let img = qrImage {
                    Image(nsImage: img)
                        .interpolation(.none)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 220, height: 220)
                        .padding(12)
                        .background(Color.white)
                        .clipShape(RoundedRectangle(cornerRadius: VGTokens.Radius.card, style: .continuous))
                } else {
                    VGCard(padding: 12) {
                        HStack(spacing: 10) {
                            Image(systemName: "qrcode")
                                .font(VGTokens.Typography.iconMedium)
                                .foregroundStyle(VGTokens.Colors.statusWarning)
                            Text(L("Конфигурация слишком велика для QR-кода (%@ байт). Скопируйте её в буфер обмена или сохраните в файл.", "\(exported.payload.utf8.count)"))
                                .font(VGTokens.Typography.caption)
                                .foregroundStyle(VGTokens.Colors.textSecondary)
                        }
                    }
                }

                Text(L("Конфигурация содержит секретные ключи. При копировании буфер обмена очистится автоматически через 60 секунд и не синхронизируется через Universal Clipboard."))
                    .font(VGTokens.Typography.caption)
                    .foregroundStyle(VGTokens.Colors.textSecondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)

                if copiedNotice {
                    VGStatusBadge(L("Скопировано (очистка через 60 с)"), tone: .protected, showDot: true)
                } else if savedNotice {
                    VGStatusBadge(L("Сохранено в файл"), tone: .protected, showDot: true)
                } else if let saveError {
                    Text(saveError)
                        .font(VGTokens.Typography.caption)
                        .foregroundStyle(VGTokens.Colors.statusDanger)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(VGTokens.Spacing.sheetPadding)

            Divider().overlay(SakugaTheme.divider)

            HStack {
                SakugaButton(L("Закрыть"), variant: .secondary, impact: .light, compact: true) {
                    dismiss()
                }
                Spacer()
                SakugaButton(L("Сохранить в файл…"), systemImage: "square.and.arrow.down", variant: .secondary, impact: .medium, compact: true) {
                    saveToFile()
                }
                SakugaButton(L("Копировать"), systemImage: "doc.on.doc", variant: .primary, impact: .medium, compact: true) {
                    copySecurely()
                }
            }
            .padding(VGTokens.Spacing.sheetPadding)
        }
        .frame(width: 440)
        .background(SakugaTheme.background)
    }

    private func copySecurely() {
        let pb = NSPasteboard.general
        pb.prepareForNewContents(with: .currentHostOnly)
        pb.setString(exported.payload, forType: .string)
        pb.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        pb.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
        let expectedChangeCount = pb.changeCount
        copiedNotice = true
        savedNotice = false

        DispatchQueue.main.asyncAfter(deadline: .now() + 60.0) {
            if NSPasteboard.general.changeCount == expectedChangeCount {
                NSPasteboard.general.clearContents()
            }
        }
    }

    private func saveToFile() {
        let panel = NSSavePanel()
        let ext: String
        switch exported.format {
        case "awg-conf": ext = "conf"
        case "xray-json": ext = "json"
        default: ext = "txt"
        }
        let safeStem = exported.name.replacingOccurrences(of: "/", with: "-")
        panel.nameFieldStringValue = "\(safeStem).\(ext)"
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let url = panel.url {
            do {
                try PrivateFileWriter.write(Data(exported.payload.utf8), to: url)
                saveError = nil
                savedNotice = true
                copiedNotice = false
            } catch {
                saveError = error.localizedDescription
                savedNotice = false
            }
        }
    }
}
