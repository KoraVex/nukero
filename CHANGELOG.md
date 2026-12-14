# История версий (Changelog)

Все значимые изменения в **VPNGuard** для macOS (`arm64`, macOS 14+).
Формат основан на [Keep a Changelog](https://keepachangelog.com/ru/1.1.0/), нумерация — [Semantic Versioning](https://semver.org/).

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
