import SwiftUI

/// «Добавить сервер → Вручную»: a server typed in field by field.
///
/// The form only fills a `ManualServerDraft`; the draft turns it into a standard share link that
/// goes through the same `server import` path as a pasted one (no new backend entry point).
/// Problems are shown next to the field once the user has typed something into the form.
struct ManualServerForm: View {
    @Binding var draft: ManualServerDraft
    @State private var showAdvanced: Bool = false

    private var problems: [ManualServerDraft.Problem] { draft.problems() }
    /// Do not greet an empty form with a wall of «required» errors.
    private var isPristine: Bool { draft == ManualServerDraft(kind: draft.kind) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                SakugaTabs(
                    items: ManualServerDraft.Kind.allCases.map { SakugaTabItem(id: $0, title: $0.title) },
                    selection: kindBinding,
                    compact: true
                )
                .fixedSize()

                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 8) {
                    row(L("Адрес"), text: $draft.host, hint: "vpn.example.com", field: .host)
                    row(L("Порт"), text: $draft.port, hint: draft.kind.defaultPort, field: .port, width: 90)
                    row(secretTitle, text: $draft.secret, hint: secretHint, field: .secret, secure: draft.kind != .vless)
                    kindRows
                }

                if draft.kind != .shadowsocks {
                    DisclosureGroup(isExpanded: $showAdvanced) {
                        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 8) {
                            advancedRows
                        }
                        .padding(.top, 6)
                    } label: {
                        Text(L("Дополнительно"))
                            .font(VGTokens.Typography.caption)
                    }
                }

                ForEach(globalMessages, id: \.self) { message in
                    Text(message)
                        .font(VGTokens.Typography.caption)
                        .foregroundStyle(VGTokens.Colors.statusDanger)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Text(L("Из полей собирается обычная ссылка, и сервер проверяется так же, как вставленный."))
                    .font(VGTokens.Typography.caption)
                    .foregroundStyle(VGTokens.Colors.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(height: 360)
    }

    // MARK: - Rows per protocol

    @ViewBuilder
    private var kindRows: some View {
        switch draft.kind {
        case .vless, .trojan:
            GridRow {
                label(L("Шифрование"))
                Picker("", selection: $draft.security) {
                    Text("REALITY").tag(ManualServerDraft.Security.reality)
                    Text("TLS").tag(ManualServerDraft.Security.tls)
                    if draft.kind == .vless {
                        Text(L("Нет")).tag(ManualServerDraft.Security.none)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: 240)
            }
            GridRow {
                label(L("Транспорт"))
                Picker("", selection: $draft.transport) {
                    ForEach(ManualServerDraft.transports, id: \.self) { Text($0).tag($0) }
                }
                .labelsHidden()
                .frame(width: 160)
            }
            if draft.security != .none {
                row("SNI", text: $draft.sni, hint: draft.security == .reality ? "www.example.com" : L("как адрес"), field: .sni)
            }
            if draft.security == .reality {
                row(L("Публичный ключ"), text: $draft.realityPublicKey, hint: "pbk", field: .realityPublicKey)
                row("Short ID", text: $draft.realityShortId, hint: L("необязательно"), field: .realityShortId, width: 160)
            }
            if draft.kind == .vless {
                GridRow {
                    label("Flow")
                    Picker("", selection: $draft.flow) {
                        Text(L("Нет")).tag("")
                        Text("xtls-rprx-vision").tag("xtls-rprx-vision")
                    }
                    .labelsHidden()
                    .frame(width: 200)
                }
            }
            transportRows
        case .shadowsocks:
            GridRow {
                label(L("Шифр"))
                Picker("", selection: $draft.shadowsocksMethod) {
                    ForEach(ManualServerDraft.shadowsocksMethods, id: \.self) { Text($0).tag($0) }
                }
                .labelsHidden()
                .frame(width: 260)
            }
        case .hysteria2:
            row("SNI", text: $draft.sni, hint: L("как адрес"), field: .sni)
            row(L("Пароль Salamander"), text: $draft.obfsPassword, hint: L("если сервер включил obfs"), field: .obfsPassword, secure: true)
            row(L("Порты для смены"), text: $draft.hopRange, hint: "20000-30000", field: .hopRange, width: 160)
        }
    }

    @ViewBuilder
    private var transportRows: some View {
        switch draft.transport {
        case "ws", "httpupgrade", "xhttp":
            row(L("Путь"), text: $draft.path, hint: "/", field: .path)
            row(L("Заголовок Host"), text: $draft.hostHeader, hint: L("необязательно"), field: nil)
            if draft.transport == "xhttp" {
                GridRow {
                    label(L("Режим XHTTP"))
                    Picker("", selection: $draft.xhttpMode) {
                        ForEach(ManualServerDraft.xhttpModes, id: \.self) { Text($0).tag($0) }
                    }
                    .labelsHidden()
                    .frame(width: 160)
                }
            }
        case "grpc":
            row("serviceName", text: $draft.serviceName, hint: L("необязательно"), field: .serviceName)
        default:
            EmptyView()
        }
    }

    @ViewBuilder
    private var advancedRows: some View {
        switch draft.kind {
        case .vless, .trojan:
            if draft.security != .none {
                GridRow {
                    label(L("Отпечаток TLS"))
                    Picker("", selection: $draft.fingerprint) {
                        ForEach(ManualServerDraft.fingerprints, id: \.self) { Text($0).tag($0) }
                    }
                    .labelsHidden()
                    .frame(width: 160)
                }
            }
            if draft.security == .reality {
                row("SpiderX", text: $draft.spiderX, hint: "/", field: nil)
            }
            if draft.security == .tls {
                row("ALPN", text: $draft.alpn, hint: "h2,http/1.1", field: nil)
                row(L("Пин сертификата"), text: $draft.certPin, hint: "SHA-256", field: .certPin)
            }
        case .hysteria2:
            row(L("Пин сертификата"), text: $draft.certPin, hint: "SHA-256", field: .certPin)
        case .shadowsocks:
            EmptyView()
        }
    }

    // MARK: - Pieces

    private var kindBinding: Binding<ManualServerDraft.Kind> {
        Binding(
            get: { draft.kind },
            set: { newKind in
                guard newKind != draft.kind else { return }
                // Keep what is shared by every protocol; reset the rest to the new protocol's defaults.
                var next = ManualServerDraft(kind: newKind)
                next.host = draft.host
                next.name = draft.name
                if draft.port != draft.kind.defaultPort { next.port = draft.port }
                if newKind != .vless && draft.kind != .vless { next.secret = draft.secret }
                draft = next
            }
        )
    }

    private var secretTitle: String {
        switch draft.kind {
        case .vless: return "UUID"
        case .trojan, .shadowsocks: return L("Пароль")
        case .hysteria2: return L("Пароль (auth)")
        }
    }

    private var secretHint: String {
        draft.kind == .vless ? "00000000-0000-0000-0000-000000000000" : ""
    }

    private var globalMessages: [String] {
        guard !isPristine else { return [] }
        return problems.compactMap { problem in
            switch problem {
            case .trojanNeedsEncryption: return L("Trojan без TLS не поддерживается: пароль ушёл бы открытым текстом.")
            case .visionNeedsTCP: return L("Flow xtls-rprx-vision работает только с транспортом tcp и шифрованием TLS или REALITY.")
            case .hopRangeTooWide: return L("Диапазон портов для смены — не больше 10 000 портов.")
            default: return nil
            }
        }
    }

    private func message(for field: ManualServerDraft.Field) -> String? {
        guard !isPristine else { return nil }
        if problems.contains(.required(field)) { return L("Обязательное поле") }
        guard problems.contains(.invalid(field)) else { return nil }
        switch field {
        case .host: return L("Доменное имя или IPv4-адрес")
        case .port: return L("Число от 1 до 65535")
        case .secret: return draft.kind == .vless ? L("UUID вида 8-4-4-4-12 шестнадцатеричных цифр") : L("Недопустимые символы")
        case .realityPublicKey: return L("43 символа base64url")
        case .realityShortId: return L("До 16 шестнадцатеричных цифр, чётное число")
        case .path: return L("Путь начинается с «/»")
        case .certPin: return L("SHA-256 в шестнадцатеричном виде или base64")
        case .hopRange: return L("Диапазон «начало-конец»")
        default: return L("Недопустимое значение")
        }
    }

    private func label(_ title: String) -> some View {
        Text(title)
            .font(VGTokens.Typography.caption)
            .gridColumnAlignment(.trailing)
    }

    private func row(
        _ title: String,
        text: Binding<String>,
        hint: String,
        field: ManualServerDraft.Field?,
        width: CGFloat? = nil,
        secure: Bool = false
    ) -> some View {
        GridRow {
            label(title)
            VStack(alignment: .leading, spacing: 2) {
                Group {
                    if secure {
                        SecureField(hint, text: text)
                    } else {
                        TextField(hint, text: text)
                    }
                }
                .textFieldStyle(.roundedBorder)
                .font(VGTokens.Typography.monoCaption)
                .autocorrectionDisabled()
                .frame(maxWidth: width ?? .infinity)
                .accessibilityLabel(title)
                if let field, let message = message(for: field) {
                    Text(message)
                        .font(VGTokens.Typography.caption)
                        .foregroundStyle(VGTokens.Colors.statusDanger)
                }
            }
        }
    }
}
