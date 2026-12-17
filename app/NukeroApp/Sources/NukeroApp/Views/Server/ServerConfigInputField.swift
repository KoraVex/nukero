import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// One field for every server format: paste, «Выбрать файл…» or drop a file.
///
/// The format is recognised locally by prefix only (`vless://`, `trojan://`, `vmess://`, `ss://`, `vpn://`, `[Interface]`, `{`);
/// keys and obfuscation parameters are decoded and validated by the backend, never here.
struct ServerConfigInputField: View {
    @Binding var text: String
    var placeholder: String = L("vless://, trojan://, vmess://, ss://, vpn:// или содержимое .conf")
    /// Called after a chosen or dropped file was read into `text` (e.g. to suggest a name from it).
    var onFileLoaded: ((URL) -> Void)? = nil

    @State private var showingFileImporter: Bool = false
    @State private var showingQRImageImporter: Bool = false
    @State private var showingQRMenu = false
    @State private var multipleQRPayloads: [String] = []
    @State private var showingQRPickerSheet: Bool = false
    @State private var isDropTargeted: Bool = false
    @State private var fileError: String? = nil
    /// The field held a `happ://add/…` link that was replaced by the link it wraps.
    @State private var unwrappedHappLink: Bool = false

    private static let allowedContentTypes: [UTType] = {
        var types: [UTType] = [.plainText, .json, .png, .jpeg, .heic]
        if let webp = UTType(filenameExtension: "webp") {
            types.append(webp)
        }
        for ext in ServerImportFormat.fileExtensions {
            if let type = UTType(filenameExtension: ext), !types.contains(type) {
                types.append(type)
            }
        }
        return types
    }()

    private static let qrImageContentTypes: [UTType] = {
        var types: [UTType] = [.png, .jpeg, .heic]
        if let webp = UTType(filenameExtension: "webp") {
            types.append(webp)
        }
        return types
    }()

    var format: ServerImportFormat {
        ServerImportFormat.detect(text)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: VGTokens.Spacing.gridGap) {
            ZStack(alignment: .topLeading) {
                TextEditor(text: $text)
                    .font(VGTokens.Typography.monoCaption)
                    .scrollContentBackground(.hidden)
                    .padding(8)
                    .accessibilityLabel(L("Ссылка, ключ или конфигурация сервера"))

                if text.isEmpty {
                    Text(placeholder)
                        .font(VGTokens.Typography.monoCaption)
                        .foregroundStyle(VGTokens.Colors.textSecondary)
                        .padding(.horizontal, 13)
                        .padding(.vertical, 8)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .frame(height: 120)
            .background(SakugaTheme.surface2, in: RoundedRectangle(cornerRadius: VGTokens.Radius.control, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: VGTokens.Radius.control, style: .continuous)
                    .strokeBorder(
                        isDropTargeted ? VGTokens.Colors.accentPrimary : SakugaTheme.ink,
                        lineWidth: isDropTargeted ? VGComponentTokens.Card.borderWidth * 2 : VGComponentTokens.Card.borderWidth
                    )
            )
            .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
                loadDroppedFile(providers)
            }

            HStack(spacing: VGTokens.Spacing.inlineGap) {
                SakugaButton(L("Вставить"), systemImage: "doc.on.clipboard", variant: .secondary, impact: .light, compact: true) {
                    if let clip = NSPasteboard.general.string(forType: .string) {
                        setText(clip)
                    }
                }

                SakugaButton(L("Выбрать файл…"), systemImage: "folder", variant: .secondary, impact: .light, compact: true, opensSheet: true) {
                    showingFileImporter = true
                }
                .help(L("Файлы .conf, .vpn, .txt, .json или изображения QR. Можно перетащить файл в поле."))

                SakugaButton(L("Из QR-кода…"), systemImage: "qrcode.viewfinder", variant: .secondary, impact: .light, compact: true) {
                    showingQRMenu.toggle()
                }
                .sakugaPopover(isPresented: $showingQRMenu, arrowEdge: .bottom) {
                    VStack(spacing: 0) {
                        SakugaMenuItem(title: L("Выбрать изображение с QR…"), leading: .icon("photo")) {
                            showingQRMenu = false
                            showingQRImageImporter = true
                        }
                        SakugaMenuItem(title: L("Вставить скриншот из буфера"), leading: .icon("doc.on.clipboard")) {
                            showingQRMenu = false
                            loadQRFromPasteboard()
                        }
                    }
                    .padding(.vertical, 6)
                    .frame(width: 270)
                }
                .help(L("Распознать ссылку или конфигурацию из QR-кода (изображение или скриншот в буфере)"))

                Spacer(minLength: VGTokens.Spacing.inlineGap)

                if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    // A routing/encrypted Happ link is explained by the card below, not «unrecognised».
                    let badge = HappLink.isHappLink(text) ? "Happ" : format.title
                    VGStatusBadge(badge, tone: format.isRecognized || HappLink.isHappLink(text) ? .neutral : .warning)
                        .accessibilityLabel(L("Распознанный формат: %@", "\(badge)"))
                }
            }

            if let fileError {
                Text(fileError)
                    .font(VGTokens.Typography.caption)
                    .foregroundStyle(VGTokens.Colors.statusWarning)
            }

            if unwrappedHappLink {
                Label(L("Ссылка для Happ распознана: в поле подставлена исходная ссылка."), systemImage: "arrow.triangle.2.circlepath")
                    .font(VGTokens.Typography.caption)
                    .foregroundStyle(VGTokens.Colors.textSecondary)
            }
        }
        .onChange(of: text) { _, newValue in
            if case .add(let inner)? = HappLink.parse(newValue) {
                text = inner
                unwrappedHappLink = true
            } else if newValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                unwrappedHappLink = false
            }
        }
        .onAppear {
            if case .add(let inner)? = HappLink.parse(text) {
                text = inner
                unwrappedHappLink = true
            }
        }
        .fileImporter(
            isPresented: $showingFileImporter,
            allowedContentTypes: Self.allowedContentTypes,
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                if let url = urls.first { loadFile(url) }
            case .failure(let error):
                fileError = L("Не удалось открыть файл: %@", "\(error.localizedDescription)")
            }
        }
        .fileImporter(
            isPresented: $showingQRImageImporter,
            allowedContentTypes: Self.qrImageContentTypes,
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                if let url = urls.first { loadQRImageFile(url) }
            case .failure(let error):
                fileError = L("Не удалось открыть файл: %@", "\(error.localizedDescription)")
            }
        }
        .sakugaSheet(isPresented: $showingQRPickerSheet) {
            qrPickerSheet
        }
    }

    private var qrPickerSheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L("Найдено несколько QR-кодов"))
                .font(VGTokens.Typography.sheetTitle)
            Text(L("Выберите нужную конфигурацию для вставки в поле:"))
                .font(VGTokens.Typography.caption)
                .foregroundStyle(VGTokens.Colors.textSecondary)
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(multipleQRPayloads.enumerated()), id: \.offset) { _, payload in
                        Button {
                            setText(payload)
                            showingQRPickerSheet = false
                        } label: {
                            Text(payload)
                                .font(VGTokens.Typography.monoCaption)
                                .lineLimit(2)
                                .truncationMode(.middle)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(10)
                                .background(SakugaTheme.surface2, in: RoundedRectangle(cornerRadius: VGTokens.Radius.control))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .frame(maxHeight: 220)
            HStack {
                Spacer()
                SakugaButton(L("Отмена"), variant: .secondary, impact: .light) {
                    showingQRPickerSheet = false
                }
            }
        }
        .padding(VGTokens.Spacing.sheetPadding)
        .frame(width: 460)
        .background(SakugaTheme.background)
    }

    private func setText(_ value: String) {
        fileError = nil
        text = value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func loadDroppedFile(_ providers: [NSItemProvider]) -> Bool {
        guard let provider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }) else {
            return false
        }
        _ = provider.loadObject(ofClass: URL.self) { url, _ in
            guard let url else { return }
            Task { @MainActor in loadFile(url) }
        }
        return true
    }

    private func loadFile(_ url: URL) {
        let ext = url.pathExtension.lowercased()
        if QRCodeDecoder.imageExtensions.contains(ext) {
            loadQRImageFile(url)
            return
        }
        guard ServerImportFormat.fileExtensions.contains(ext) else {
            fileError = L("Поддерживаются файлы .conf, .vpn, .txt, .json и изображения QR")
            return
        }
        switch Self.readConfigFile(url) {
        case .success(let content):
            setText(content)
            onFileLoaded?(url)
        case .failure(let error):
            fileError = error.localizedDescription
        }
    }

    private func loadQRImageFile(_ url: URL) {
        do {
            let payloads = try QRCodeDecoder.decode(fileURL: url)
            applyDecodedQRPayloads(payloads)
        } catch {
            fileError = error.localizedDescription
        }
    }

    private func loadQRFromPasteboard() {
        do {
            let payloads = try QRCodeDecoder.decodeFromPasteboard()
            applyDecodedQRPayloads(payloads)
        } catch {
            fileError = error.localizedDescription
        }
    }

    private func applyDecodedQRPayloads(_ payloads: [String]) {
        if payloads.count == 1, let only = payloads.first {
            setText(only)
        } else if payloads.count > 1 {
            multipleQRPayloads = payloads
            showingQRPickerSheet = true
        } else {
            fileError = QRCodeDecoder.DecodeError.noSupportedQRCodeFound.localizedDescription
        }
    }

    /// Reads a small UTF-8 text file; anything over the backend's stdin limit is rejected unread.
    static func readConfigFile(_ url: URL) -> Result<String, NukeroError> {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            guard values.isRegularFile == true else {
                return .failure(.invalidConfig(L("Это не обычный файл")))
            }
            if let size = values.fileSize, size > ServerImportFormat.maxInputBytes {
                return .failure(.invalidConfig(L("Файл больше 1 МиБ — это не профиль сервера")))
            }
            let data = try Data(contentsOf: url, options: .mappedIfSafe)
            guard data.count <= ServerImportFormat.maxInputBytes else {
                return .failure(.invalidConfig(L("Файл больше 1 МиБ — это не профиль сервера")))
            }
            guard let content = String(data: data, encoding: .utf8) else {
                return .failure(.invalidConfig(L("Файл не в кодировке UTF-8")))
            }
            return .success(content)
        } catch {
            return .failure(.invalidConfig(L("Не удалось прочитать файл: %@", "\(error.localizedDescription)")))
        }
    }
}

/// Local preview under the field: VLESS details, the AmneziaWG endpoint, or a short note.
struct ServerImportPreview: View {
    let text: String
    /// Opens the routing-profile import for a pasted `happ://routing/…` link; nil hides the button.
    var onImportHappRouting: ((String) -> Void)? = nil

    var body: some View {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch ServerImportFormat.detect(trimmed) {
        case .vless, .xrayJSON:
            vlessPreview(VlessPreviewParser.parse(uri: trimmed))
        case .amneziaWGConf:
            if let endpoint = AmneziaWGConfPreview.parse(trimmed) {
                noteCard(
                    icon: "checkmark.circle.fill",
                    tint: VGTokens.Colors.statusProtected,
                    title: "\(AmneziaWGConfPreview.isPlainWireGuard(trimmed) ? "WireGuard" : "AmneziaWG") · \(endpoint.host):\(endpoint.port)",
                    detail: L("Ключи и параметры маскировки проверит системный компонент. Команды PostUp/PostDown никогда не выполняются.")
                )
            } else {
                noteCard(
                    icon: "exclamationmark.triangle.fill",
                    tint: VGTokens.Colors.statusWarning,
                    title: L("Нет секции [Peer] с Endpoint"),
                    detail: L("Нужен полный клиентский .conf: [Interface] и [Peer] с адресом сервера.")
                )
            }
        case .trojan, .vmess, .shadowsocks, .hysteria2:
            noteCard(
                icon: "link",
                tint: VGTokens.Colors.accentPrimary,
                title: ServerImportFormat.detect(trimmed).title,
                detail: L("Адрес, шифрование и транспорт проверит системный компонент. Плагины Shadowsocks и устаревший VMess (alterId > 0) не поддерживаются.")
            )
        case .socks, .httpProxy:
            noteCard(
                icon: "exclamationmark.triangle.fill",
                tint: VGTokens.Colors.statusWarning,
                title: ServerImportFormat.detect(trimmed).title,
                detail: L("Трафик до SOCKS5/HTTP-прокси не шифруется. Рекомендуется использовать как exit-узел за VLESS/Trojan (2-hop).")
            )
        case .amneziaKey:
            noteCard(
                icon: "key.fill",
                tint: VGTokens.Colors.accentPrimary,
                title: L("Ключ Amnezia"),
                detail: L("Будет расшифрован системным компонентом. Если в ключе несколько протоколов, выбирается AmneziaWG.")
            )
        case .subscription:
            let host = URL(string: trimmed)?.host ?? ""
            noteCard(
                icon: "antenna.radiowaves.left.and.right",
                tint: VGTokens.Colors.accentPrimary,
                title: host.isEmpty ? L("Подписка (URL)") : L("Подписка · %@", host),
                detail: L("Список серверов и лимит трафика загрузятся изолированно по HTTPS. URL подписки хранится только в защищённом конфиге.")
            )
        case .unknown:
            if let happ = HappLink.parse(trimmed) {
                happPreview(happ, raw: trimmed)
            } else if trimmed.isEmpty {
                Text(L("Поддерживаются VLESS, Trojan, VMess, Shadowsocks, ключи vpn:// и конфигурации WireGuard и AmneziaWG."))
                    .font(VGTokens.Typography.caption)
                    .foregroundStyle(VGTokens.Colors.textSecondary)
            } else {
                noteCard(
                    icon: "questionmark.circle.fill",
                    tint: VGTokens.Colors.statusWarning,
                    title: L("Формат не распознан"),
                    detail: L("Ожидается ссылка vless://, trojan://, vmess://, ss://, ключ vpn://, конфигурация с [Interface] или JSON Xray.")
                )
            }
        }
    }

    @ViewBuilder
    private func happPreview(_ link: HappLink, raw: String) -> some View {
        switch link {
        case .routing:
            VStack(alignment: .leading, spacing: 8) {
                noteCard(
                    icon: "arrow.triangle.branch",
                    tint: VGTokens.Colors.accentPrimary,
                    title: L("Профиль маршрутизации Happ"),
                    detail: L("Это правила маршрутизации, а не сервер. Их можно перенести в профиль правил Nukero: «Сайты и домены» → «Профиль правил» → «Импортировать профиль Happ…».")
                )
                if let onImportHappRouting {
                    SakugaButton(L("Импортировать как профиль правил…"), systemImage: "square.and.arrow.down", variant: .secondary, impact: .medium, compact: true) {
                        onImportHappRouting(raw)
                    }
                }
            }
        case .routingOff:
            noteCard(
                icon: "info.circle.fill",
                tint: VGTokens.Colors.textSecondary,
                title: L("Команда Happ «выключить маршрутизацию»"),
                detail: L("В Nukero она ничего не делает: профиль правил выбирается во вкладке «Сайты и домены».")
            )
        case .encrypted:
            noteCard(
                icon: "lock.fill",
                tint: VGTokens.Colors.statusWarning,
                title: L("Зашифрованная ссылка Happ"),
                detail: L("Провайдер зашифровал её так, что открыть её может только Happ. Попросите у провайдера обычную ссылку на подписку (https://…) или ссылки на серверы.")
            )
        case .add, .unsupported:
            noteCard(
                icon: "questionmark.circle.fill",
                tint: VGTokens.Colors.statusWarning,
                title: L("Ссылка Happ не распознана"),
                detail: L("Поддерживаются happ://add/… со ссылкой на сервер или подписку и happ://routing/… с профилем маршрутизации.")
            )
        }
    }

    @ViewBuilder
    private func vlessPreview(_ preview: Result<VlessParsedPreview, VlessParseError>) -> some View {
        switch preview {
        case .success(let parsed):
            VGCard(padding: 12, accentBorder: VGTokens.Colors.statusProtected.opacity(0.6)) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(VGTokens.Colors.statusProtected)
                            .accessibilityHidden(true)
                        Text(parsed.name)
                            .font(VGTokens.Typography.cardTitle)
                            .foregroundStyle(VGTokens.Colors.textPrimary)
                        Spacer()
                        Text("\(parsed.host):\(parsed.port)")
                            .font(VGTokens.Typography.monoCaptionEmphasis)
                            .monospacedDigit()
                            .foregroundStyle(VGTokens.Colors.textSecondary)
                    }

                    HStack(spacing: 6) {
                        VGStatusBadge(parsed.protocol.uppercased(), tone: .neutral)
                        VGStatusBadge(VGFormatters.formatProtocol(parsed.transport), tone: .neutral)
                        VGStatusBadge(VGFormatters.formatProtocol(parsed.security), tone: .neutral)
                        if !parsed.flow.isEmpty {
                            VGStatusBadge(VGFormatters.formatProtocol(parsed.flow), tone: .neutral)
                        }
                        if !parsed.sni.isEmpty {
                            VGStatusBadge("SNI: \(parsed.sni)", tone: .neutral)
                        }
                        if parsed.pinned {
                            VGStatusBadge(L("Пин TLS"), tone: .neutral)
                        } else if parsed.insecureRequested {
                            VGStatusBadge("insecure", tone: .warning)
                        }
                    }

                    if parsed.insecureRequested && !parsed.pinned {
                        HStack(spacing: 6) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(VGTokens.Colors.statusWarning)
                                .accessibilityHidden(true)
                            Text(L("Ссылка просит отключить проверку TLS-сертификата (insecure=1). Xray 26 так больше не умеет: сертификат будет проверяться. Если у сервера самоподписанный сертификат, подключиться не получится — нужна ссылка с пином (pcs=…)."))
                                .font(VGTokens.Typography.caption)
                                .foregroundStyle(VGTokens.Colors.statusWarning)
                        }
                    }
                }
            }
        case .failure(let error):
            noteCard(
                icon: "exclamationmark.triangle.fill",
                tint: VGTokens.Colors.statusWarning,
                title: L("Ошибка в профиле"),
                detail: error.localizedDescription
            )
        }
    }

    private func noteCard(icon: String, tint: Color, title: String, detail: String) -> some View {
        VGCard(padding: 12, accentBorder: tint.opacity(0.6)) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: icon)
                    .foregroundStyle(tint)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(VGTokens.Typography.cardTitle)
                        .foregroundStyle(VGTokens.Colors.textPrimary)
                    Text(detail)
                        .font(VGTokens.Typography.caption)
                        .foregroundStyle(VGTokens.Colors.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
        }
    }
}
