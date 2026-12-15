# История версий (Changelog)

Все значимые изменения в **VPNGuard** для macOS (`arm64`, macOS 14+).
Формат основан на [Keep a Changelog](https://keepachangelog.com/ru/1.1.0/), нумерация — [Semantic Versioning](https://semver.org/).

## [1.4.1] — 2026-12-15

### Исправлено
- **Rule-sets действительно попадают в релиз.** `geosite-ru.srs`, `geoip-ru.srs` и `geosite-category-ads-all.srs` скачиваются в `scripts/fetch-third-party.sh` с закреплённого коммита `SagerNet/sing-geosite` / `sing-geoip` и проверяются по SHA-256, лежат в `third_party/rulesets/` бандла и устанавливаются в `/usr/local/share/vpnguard/rulesets/` только при root-цепочке каталогов. Отдельный `fetch-rulesets.sh` (не вызывался и не закреплял хэши) удалён. `sing-box` берёт только файлы root (без симлинков и прав записи для группы/всех); реальный `sing-box check` с закреплёнными файлами покрыт тестом.
- **Восстановление из резервной копии** проверяет каждый сервер теми же парсерами, что импорт (`parseXrayServerJSON` + `xray run -test`, AmneziaWG + `vpnguard-awg check`), запрещает посторонние outbound, проверяет ссылки на релей/активный сервер/подписку, а после записи применяет правила и переактивирует активный сервер; при любой ошибке прежние `servers.json`/`rules.json` возвращаются и применяются заново.
- **Резервная копия в приложении:** кнопка «Резервная копия» в разделе «Серверы» — создание и восстановление `.vpnguard-backup`. Пароль копии и архив передаются root-CLI через приватный файл `0600`, а не через argv; файл копии создаётся сразу с правами `0600`.
- **Фоновое обновление подписок** в `vpnguard-netwatch` выполняется на отдельной очереди и больше не задерживает автопереключение и восстановление после сна.

## [1.4.0] — 2026-12-15

### Power-user возможности
- **Профили правил (`RuleProfilesStore`)**: встроенные («По умолчанию», «Всё через VPN») и пользовательские профили правил в `~/Library/Application Support/VPNGuard/rule-profiles/` с экспортом и импортом в JSON.
- **Зашифрованный бэкап `.vpnguard-backup`**: AES-256-GCM поверх PBKDF2-HMAC-SHA256 (≥ 600 000 итераций), CLI-команды `vpnguard backup export|restore --stdin` через пароль администратора (без `sudoers`) с полной валидацией серверов и правил под `StateLock`.
- **Глобальный хоткей (`GlobalHotkeyManager`)**: переключение защиты по `⌃⌥⌘V` через Carbon `RegisterEventHotKey` (без TCC-разрешений), выключен по умолчанию, с обработкой конфликтов сочетаний.
- **Рецепт Apple Shortcuts**: документация в `README.md` по управлению защитой через «Запустить shell-скрипт» (`sudo -n /usr/local/bin/vpnguard on|off|pause`).

## [1.3.0] — 2026-12-15

### Anti-DPI и Hysteria 2 (ADR 0008)
- **TLS Fragment и UDP Noise через `streamSettings.finalmask`**: поддержка параметра `fragment=packets,length,interval` в ссылках и `finalmask.tcp`/`finalmask.udp` на proxy-outbound без использования устаревшего `freedom`-outbound и без ослабления fail-closed инвариантов.
- **Hysteria 2 (`hysteria2://`, `hy2://`) нативно в Xray 26.11.9**: поддержка Salamander (`finalmask.udp`) и port hopping (`mport=start-end` → `udphop` `intervalremote`) с валидируемым UDP-диапазоном портов в PF `vpnguard/egress` (ширина ≤ 10 000 портов, IP всегда запиннены).

## [1.3.0-alpha] — 2026-12-15

### Маршрутизация 2.0
- **IP/CIDR-правила (IPv4)**: нормализация `/32`, сортировка по убыванию длины префикса, группировка соседних правил, запрет широкого `direct` короче `/8`, предупреждения для `route_exclude_address` и предупреждение в `vpnguard explain`.
- **Настраиваемый DoH (`type: https`)**: пресеты `Cloudflare`, `Quad9`, `Google`, `AdGuard`, `Yandex` и пользовательский DoH (строго IPv4 + `tls.server_name`, без `h3`/`quic` по контракту ADR 0006).
- **Локальные rule-sets (`.srs`) в бандле (ADR 0007)**: `scripts/fetch-rulesets.sh`, установка в `/usr/local/share/vpnguard/rulesets/`, ссылки на локальные `geosite-ru.srs`, `geoip-ru.srs` и `geosite-category-ads-all.srs` в `dns.rules` и `route.rules` ниже пользовательских правил, с fallback на встроенный список РФ при отсутствии `.srs`.

## [1.2.0] — 2026-12-15

### Подписки 2.0 и Deep Links
- **Deep links (`vpnguard://import/…`, `vpnguard://add/…`)**: поддержка холодного и тёплого запуска с явным окном подтверждения, ограничением 16 КБ, удалением bidi-символов и отображением хоста в Punycode; команды управления (`on`/`off`/`activate`) строго запрещены.
- **Метаданные и Xray JSON-подписки**: разбор `announce` (включая `base64:`), `profile-web-page-url`, `support-url` (только `https://`), а также подписок в формате Xray JSON (массив конфигов или `{"outbounds": […]}` до 200 узлов).
- **Opt-in HWID от origin подписки**: `/var/db/vpnguard/device_id` (`0600`) доступен только root-CLI; `X-HWID` вычисляется от нормализованного origin URL и снимается при cross-origin редиректе.
- **Фоновое обновление в `vpnguard-netwatch`**: планировщик `SubscriptionRefreshMonitor` (опрос раз в 30 мин, backoff 1 ч при ошибке) без разрыва активной сессии (`needsReconnect` и `orphaned`).

### Экспорт и QR
- **Экспорт конфигураций (`uri`, `.conf`, `xray-json`) и QR-коды**: защищённый экспорт через пароль администратора (без добавления в `sudoers`), копирование с `.currentHostOnly` + `ConcealedType`/`TransientType` и автоочисткой через 60 с, адаптивный QR (`M` ≤ 1200 Б, `L` ≤ 2200 Б).

## [1.1.0] — 2026-12-15

### Протоколы и безопасность
- **VLESS Encryption (ML-KEM-768 / X25519)**: разбор параметра `encryption` из `vless://` и Xray JSON со строгой валидацией формата до 4 КБ (защита от panic в Xray), маскированием в `SecretRedactor` и флагом `vlessEncryption` в метаданных.
- **SOCKS5 и HTTP upstream**: поддержка `socks://`, `socks5://` и `http://` с SSRF-защитой (`SubscriptionSSRF`), поддержкой 2-hop цепочек (`relayServerId`) и предупреждением «Без шифрования» в интерфейсе.

### Интерфейс и управление серверами
- **Поиск, сортировка и «Самый быстрый»**: поиск по имени, хосту, протоколу, транспорту и подписке (в том числе в Menu Bar при > 10 серверах), отображаемая сортировка (вручную / по пингу / по имени), сворачиваемые группы подписок и отменяемый выбор самого быстрого сервера.
- **Импорт из буфера в один клик**: классификатор содержимого буфера обмена для серверов, подписок и HTTP-прокси с подтверждением.
- **Опциональный индикатор ↑/↓ в Menu Bar**: подключается только к `/traffic` WebSocket и закрывается при выключенной защите.

## [1.0.1] — 2026-12-15

### Безопасность
- **Изоляция URL и заголовков подписок от argv**: `SubscriptionFetcher` передаёт URL (включая токен), `User-Agent` и пользовательские заголовки в `curl` через `--config -` (stdin), исключая их видимость в `ps`.

### Интерфейс
- **Адаптивные шапки в узком окне**: кнопки действий в разделах «Серверы» и «Диагностика и логи» сворачиваются в иконки с подсказками вместо обрезки текста.

## [1.0.0] — 2026-12-14

Первый публичный релиз **VPNGuard** — нативного Fail-Closed VPN Kill-Switch и системы split-tunneling для macOS (Apple Silicon).

### Безопасность и сетевой контур
- **Fail-Closed XNU PF Kill-Switch**: якорь `/etc/pf.anchors/vpnguard` и sub-anchor `vpnguard/egress` сбрасывают любой исходящий трафик вне `utun99` и авторизованного релея `<ip>:<port>`, исключая «моргание VPN», утечки IPv4/IPv6 (Happy Eyeballs) и локального DNS (`:53/:853`) при реконнектах, смене сети и выходе из сна.
- **Triple-GID изоляция**: `GID 888` (песочница CLI/браузера `vpnguard-exec` и `vpnguard-browser`), `GID 889` (выделенный upstream-движок Xray или AmneziaWG), `GID 890` (`sing-box` TUN `utun99` и обходные зонды `vpnguard-probe` с `IP_BOUND_IF`).
- **Совместимость с экосистемой Apple**: AirDrop/Continuity (`fe80::/10`) и Xcode ↔ iPhone CoreDevice (`fd00::/8`) работают при активной защите без выхода в публичный IPv6 и без DNS-утечек.
- **Captive Portal Wi-Fi**: режим временной паузы (5 / 15 мин) с сохранением блокировки `GID 888/889/890`, детектом сна и автовозвратом по `captive.apple.com`.
- **16-точечный аудит утечек (`vpnguard test`)** и экспорт обезличенного отчёта для поддержки с автоматическим маскированием секретов, IP и SSID.

### Протоколы, движки и автопереключение
- **Два изолированных движка**: `Xray-core` (VLESS Reality/TLS, Trojan, VMess, Shadowsocks, опциональные 2-hop релеи) и собственный userspace-движок `vpnguard-awg` (AmneziaWG 3.1 и WireGuard, без конфликтов `utun`).
- **Универсальный импорт**: ссылки `vless://`, `trojan://`, `vmess://`, `ss://`, ключи `vpn://`, файлы `.conf`/JSON, подписки `https://` и QR-коды.
- **Фоновое автопереключение (`vpnguard-netwatch`)**: автоматическое восстановление упавшего движка и переключение на резервный сервер даже при закрытом приложении, с возвратом на основной сервер после восстановления.
- **Split-Tunneling и UDP**: правила по приложениям и доменам с учётом специфичности поддоменов, встроенные пресеты (AI-сервисы, сервисы РФ, UDP через туннель для звонков и игр, блокировка QUIC).

### Приложение, CLI и доставка обновлений
- **Нативное приложение `VPNGuard.app` (SwiftUI, macOS 14+)**: Menu Bar, дашборд, монитор трафика в реальном времени (Clash API WebSocket + Live Runtime Inspector), пошаговый онбординг, локализация на русском, английском и упрощённом китайском.
- **Zero-dependency архитектура**: нативные Swift-бинарники (`/usr/local/bin/vpnguard`, `vpnguard-netwatch`, `vpnguard-probe`), кастомный минимальный `sing-box` и `Xray-core` с проверкой SHA-256 — без Homebrew и Python.
- **Установка в 1 команду и подписанные обновления**: `install-app.sh` и встроенный апдейтер проверяют **SHA-256** и подпись **Ed25519** с защитой от отката версии.
