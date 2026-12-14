import Foundation

/// Default routing rules and preset domain lists matching `src/vpnguard_core/constants.py`.
public enum RoutingDefaults {
    public static let ruDirectDomains: [String] = [
        ".ru", ".рф", ".xn--p1ai", ".su", "2gis.com", "yandex.ru", "ya.ru",
        "yandex.net", "yastatic.net", "yandex.com",
        "vk.com", "userapi.com", "vkuservideo.net", "vkuserlive.net",
        "vk-cdn.net", "vk-portal.net", "mycdn.me", "mradx.net",
        "gosuslugi.ru", "tbank.ru", "sber.ru", "sberbank.ru",
        "ozon.ru", "ozonusercontent.com", "wildberries.ru", "wbstatic.net",
        "kinopoisk.ru", "avito.ru", "avito.st", "okko.tv", "lmru.tech"
    ]

    public static let aiProxyDomains: [String] = [
        "anthropic.com", "claude.ai", "openai.com", "chatgpt.com",
        "oaistatic.com", "oaiusercontent.com", "cursor.sh", "cursor.com",
        "github.com", "githubusercontent.com", "perplexity.ai",
        "deepseek.com", "v0.dev", "groq.com", "cerebras.ai", "poe.com"
    ]

    public static let defaultRules = UserRules(
        apps: [
            AppRule(id: "app-claude", name: "Claude", bundlePath: "/Applications/Claude.app", action: .proxy, enabled: true),
            AppRule(id: "app-codex", name: "Codex", bundlePath: "/Applications/Codex.app", action: .proxy, enabled: true),
            AppRule(id: "app-cursor", name: "Cursor", bundlePath: "/Applications/Cursor.app", action: .proxy, enabled: true)
        ],
        domains: [
            DomainRule(id: "dom-anthropic", domain: "anthropic.com", action: .proxy, enabled: true),
            DomainRule(id: "dom-claude", domain: "claude.ai", action: .proxy, enabled: true),
            DomainRule(id: "dom-openai", domain: "openai.com", action: .proxy, enabled: true),
            DomainRule(id: "dom-chatgpt", domain: "chatgpt.com", action: .proxy, enabled: true),
            DomainRule(id: "dom-oaistatic", domain: "oaistatic.com", action: .proxy, enabled: true),
            DomainRule(id: "dom-oaiusercontent", domain: "oaiusercontent.com", action: .proxy, enabled: true),
            DomainRule(id: "dom-cursor-sh", domain: "cursor.sh", action: .proxy, enabled: true),
            DomainRule(id: "dom-cursor-com", domain: "cursor.com", action: .proxy, enabled: true),
            DomainRule(id: "dom-github", domain: "github.com", action: .proxy, enabled: true),
            DomainRule(id: "dom-githubusercontent", domain: "githubusercontent.com", action: .proxy, enabled: true),
            DomainRule(id: "dom-ru", domain: ".ru", action: .direct, enabled: true),
            DomainRule(id: "dom-rf", domain: ".рф", action: .direct, enabled: true),
            DomainRule(id: "dom-p1ai", domain: ".xn--p1ai", action: .direct, enabled: true),
            DomainRule(id: "dom-su", domain: ".su", action: .direct, enabled: true),
            DomainRule(id: "dom-2gis", domain: "2gis.com", action: .direct, enabled: true)
        ],
        presets: PresetsConfig(
            aiServicesProxy: true,
            ruDirect: true,
            blockQuic: true,
            udpProxy: true
        )
    )
}
