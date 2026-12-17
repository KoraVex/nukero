# Модель угроз и зоны Triple-GID

## Проблема «моргания» VPN (VPN Blinking & Silent Leaks)
При использовании обычных GUI-клиентов на macOS во время реконнекта, засыпания или смены `Wi-Fi ↔ модем` возникают короткие провалы маршрута:
1. **Сброс дефолтного маршрута**: `configd`/`networkd` немедленно отправляет пакеты на физический интерфейс (`en0`, `en5`).
2. **Утечки DNS через `mDNSResponder`**: нативные приложения резолвят домены через Mach IPC к `_mdnsresponder`. Если DHCP выдал локальный DNS роутера (RFC1918), а `auto_route` исключил частные сети, DNS-запросы уходят на роутер в обход `utun99`.
3. **Утечка IPv6 (Happy Eyeballs, RFC 8305)**: при наличии IPv6 на интерфейсе браузеры и `URLSession` предпочитают IPv6 мимо IPv4-туннеля.
4. **QUIC и прямой UDP**: UDP `443` (HTTP/3) и не-TCP/UDP протоколы обходят HTTP/SOCKS-прокси.

## Принцип Fail-Closed
- Любой исходящий пакет, не направленный в `lo0`, `utun99`, разрешённую локальную сеть или динамический sub-anchor `nukero/egress` (`<ip>:<port>` для `GID 889`), сбрасывается ядром XNU PF (`block return out quick`).
- Внешний IPv6 и plain DNS (порт `53`) к `<lan_networks>` блокируются на уровне PF.

---


## Архитектура Triple-GID и топология сетевых зон

```
┌────────────────────────────────────────────────────────────────────────┐
│ macOS Приложения (LaunchServices, Dock, Spotlight, CLI)                 │
│ Claude.app, Cursor.app, Codex.app, Chrome, zsh, Git, etc.              │
└───────────────────────────────────┬────────────────────────────────────┘
                                    │ (Шлюз по умолчанию: utun99)
                                    ▼
┌────────────────────────────────────────────────────────────────────────┐
│ ЗОНА 3: Headless sing-box TUN Daemon (GID 890: nukero-tun, root)     │
│ • Интерфейс: utun99 (172.19.0.1/30, стек gVisor, auto_route: true)     │
│ • Hijack-DNS: перехват DNS -> DoH 1.1.1.1 (detour: xray-upstream)      │
│ • Прямой РФ-DNS: DoH (type: https, server: 77.88.8.8:443, без detour)  │
│ • Split-Tunneling: rules.json (process_path_regex и process_path)      │
│ • Встроенный Clash API: 127.0.0.1:9090 (secret из api_secret 0640)     │
│ • Отслеживание процессов: route.find_process: true                     │
└──────────────────┬─────────────────────────────────┬───────────────────┘
                   │ .ru / Госуслуги / LAN (IPv4)    │ Зарубежный / AI трафик
                   ▼                                 ▼
           [Выход direct]               [Локальный сокет: 127.0.0.1:18088]
                   │                                 │
                   │                                 ▼
                   │   ┌─────────────────────────────────────────────────────────────┐
                   │   │ ЗОНА 2: движок Xray-core ИЛИ AmneziaWG (GID 889)            │
                   │   │ • Вход: SOCKS5 (18088) и HTTP (18089) строго lo0 (127.0.0.1)│
                   │   │ • Xray: VLESS Reality (Vision), TLS (TCP/xhttp/WS/gRPC)     │
                   │   │ • nukero-awg: AmneziaWG 3.1 (UDP), userspace netstack     │
                   │   │ • Выход: ТОЛЬКО sub-anchor nukero/egress (<ip>:<port>)    │
                   │   │ • Правила: proxy и block (freedom/direct исключены)         │
                   │   └───────────────────────┬─────────────────────────────────────┘
                   │                           │
                   ▼                           ▼
┌────────────────────────────────────────────────────────────────────────┐
│ ЯДРО macOS XNU PF (/etc/pf.anchors/nukero + nukero/egress)        │
│ • GID 888 (nukero-exec): lo0 + <gid888_lan_allow> (без :53/:853) + block │
│ • GID 889 (_nukero_proxy): lo0:18088/18089 + anchor "egress" + drop  │
│ • GID 890 (sing-box & bypass workers): pass out quick inet group 890   │
│ • lo0 & utun99: pass quick all                                         │
│ • <lan_networks> port 53: block return out quick proto {tcp, udp}      │
│ • LAN IPv4 + DHCP + mDNS + link-local IPv6 (fe80<->fe80, без DNS)      │
│ • ULA IPv6 fd00::/8<->fd00::/8 (Xcode/CoreDevice), без DNS             │
│ • Kill-Switch: block return out quick inet6 all + block return out all │
└────────────────────────────────────────────────────────────────────────┘
```

### Зона 1: `GID 888` (`nukero`)
- Обычный пользователь **исключён** из группы `nukero` в DirectoryService.
- В `GID 888` процесс попадает только через `nukero-exec` (`04750 root:admin`), который проверяет 3-точечный статус PF и порты `18088/18089`, сбрасывает привилегии, очищает supplementary groups (`setgroups(1, &888)`), выставляет прокси-переменные, `TZ`, `LANG`, `BROWSER=/usr/local/bin/nukero-browser` и запрещает запуск от `real_uid == 0`.
- Изолированный профиль Chromium расположен в `/var/db/nukero/browser-profile` (`0770 root:nukero`).
