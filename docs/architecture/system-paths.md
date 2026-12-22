# Карта системных путей

| Компонент / Файл | Системный путь | Владелец и права | Назначение |
|---|---|---|---|
| Исполняемый CLI | `/usr/local/bin/nukero` | `root:wheel 755` | Нативный Swift Mach-O CLI (без Python) |
| Трамплин GID `890` | `/usr/local/libexec/nukero-gid890-exec` | `root:wheel 755` (без setuid) | Чистый C-трамплин сброса в `GID 890` + `nobody` |
| Обходной воркер `GID 890` | `/usr/local/libexec/nukero-probe` | `root:wheel 755` | Swift-воркер прямых DNS/TCP/AWG проб в обход `utun99` |
| C Setuid Helper | `/usr/local/bin/nukero-exec` | `root:admin 4750` | Setuid песочница GID `888` |
| Браузерный wrapper | `/usr/local/bin/nukero-browser` | `root:wheel 755` | Изолированный Chromium |
| Профиль браузера | `/var/db/nukero/browser-profile` | `root:nukero 770` | Изолированный `--user-data-dir` |
| Желаемое состояние VPN | `/var/db/nukero/desired_state` | `root:wheel 644` | Персистентный флаг `on`/`off` для загрузки macOS |
| `sing-box` бинарник | `/usr/local/libexec/nukero-singbox` | `root:wheel 755` | TUN daemon Mach-O |
| `Xray` бинарник | `/usr/local/libexec/nukero-xray` | `root:wheel 755` | Proxy daemon Mach-O |
| AmneziaWG бинарник | `/usr/local/libexec/nukero-awg` | `root:wheel 755` | Движок AmneziaWG (userspace netstack), `run`/`check`/`probe` |
| PF Bootstrap | `/usr/local/libexec/nukero-pf-boot.sh` | `root:wheel 755` | Инициализация, captive-профиль и снятие фаервола; изменения PF идут по одному под `lockf` (`/var/run/nukero/pf-boot.lock`) |
| Headless NetWatch | `/usr/local/libexec/nukero-netwatch` | `root:wheel 755` | Swift-демон `SCDynamicStore` + `IOKit` sleep/wake |
| Правила анкора PF | `/etc/pf.anchors/nukero` | `root:wheel 644` | Основной анкор PF |
| Captive-профиль PF | `/etc/pf.anchors/nukero-captive` | `root:wheel 644` | Временный анкор PF для Wi-Fi авторизации (блокирует GID 888/889/890) |
| Динамический egress PF | `/usr/local/etc/nukero/pf.egress.conf` | `root:wheel 644` | Sub-anchor `nukero/egress` |
| Sudoers правила | `/etc/sudoers.d/nukero` | `root:wheel 440` | Точные правила без `*` |
| Секрет Clash API | `/usr/local/etc/nukero/api_secret` | `root:admin 640` | 32-hex секретный токен |
| Конфиг `sing-box` | `/usr/local/etc/nukero/sing-box.json` | `root:wheel 600` | Конфигурация TUN |
| Конфиг `Xray` | `/usr/local/etc/nukero/xray.json` | `root:nukero-proxy 640` | Upstream релей |
| Конфиг AmneziaWG | `/usr/local/etc/nukero/awg.json` | `root:nukero-proxy 640` | Ключи и маскировка AmneziaWG, listen только loopback, IPv4-endpoint |
| Статус AmneziaWG | `/var/db/nukero/awg/status.json` | `_nukero_proxy:nukero-proxy` (`755` каталог, `644` файл) | Рукопожатие, RTT и счётчики для `status`, `server ping` и активации |
| Профили серверов | `/usr/local/etc/nukero/servers.json` | `root:wheel 600` | Хранилище профилей серверов (VLESS, Trojan, VMess, Shadowsocks, Hysteria 2, SOCKS5/HTTP, WireGuard, AmneziaWG) |
| Метаданные сервера | `/usr/local/etc/nukero/active_server.json` | `root:wheel 644` | Не-секретное имя/ID/хост и `engine` (`xray`/`awg`) |
| Бэкап системного DNS | `/usr/local/etc/nukero/dns_backup.json` | `root:wheel 644` | Исходные DNS до `nukero on` |
| Динамические правила | `/usr/local/etc/nukero/rules.json` | `root:wheel 644` | Правила приложений/доменов |
| Конфиг LAN allowlist | `/usr/local/etc/nukero/lan_allow.json` | `root:wheel 644` | Опциональный список RFC1918 хостов для `GID 888` |
| Таблица PF для `GID 888` | `/usr/local/etc/nukero/gid888_lan_allow.txt` | `root:wheel 644` | Runtime IP-список для `pfctl` и `nukero-exec` (0 Б при выкл.) |
| Установка не завершена | `/usr/local/etc/nukero/backend.pending` | `root:wheel 644` | Остаётся до успешной проверки служб и записи хеша |
| Повторное подключение | `/var/run/nukero/needs_reconnect` | `root:wheel 600` | Временный маркер для совместимости. Ревизия хранится в servers.json |
| Снимок восстановления | `/usr/local/etc/nukero/restore-<UUID>/` | каталог 700, файлы 600 | Остаётся после неполного отката или явного восстановления повреждённых данных |
| Замена приложения | `/Applications/.Nukero.update.<uid>/` | каталог пользователя 700 | Журнал операции и предыдущая копия приложения |
| Хеш бэкенда | `/usr/local/etc/nukero/backend.sha256` | `root:wheel 644` | Эталон для `update.sh` и `GitHubReleaseUpdater` |
| Хеш Xray | `/usr/local/etc/nukero/xray.sha256` | `root:wheel 644` | Создаётся, только когда `install.sh` нашёл источник `xray` (`third_party/` или Homebrew). Эталон исходного бинарника `xray` для обновления `/usr/local/libexec/nukero-xray` |
| Хеш AmneziaWG | `/usr/local/etc/nukero/awg.sha256` | `root:wheel 644` | Эталон установленного `nukero-awg` для обновления из бандла |
| Настройка автопереключения | `/var/db/nukero/failover.json` | `root:wheel 644` | `{"enabled":true,"failback":true,"generation":1,"order":null,"excluded":[]}`; нет файла или ключа — включено, порядок автоматический (`nukero failover on\|off`, `nukero failover failback on\|off`) |
| Состояние автопереключения | `/var/run/nukero/failover_state.json` | `root:wheel 644` | Фаза, последняя проба и переключение от `nukero-netwatch`; без секретов |
| Эталонный IPv4 | `/var/run/nukero/reference_ip.json` | `root 600` | Только после согласия, срок действия до часа, сбрасывается при изменении сети или перезагрузке |
| Ключ для подписок | `/var/db/nukero/device_id` | `root 600` | 32 случайных байта для получения X-HWID отдельно для каждого источника. Сам ключ остаётся на Mac |
| Блокировка мутаций | `/var/run/nukero/state.lock` | `root 644` | Межпроцессный `flock` состояния CLI |
| Службы launchd | `/Library/LaunchDaemons/com.nukero.*.plist` | `root:wheel 644` | PF, NetWatch, sing-box, Xray, AWG |
| Локальные наборы | `/usr/local/share/nukero/rulesets/*.srs` | `root:wheel 644` | Наборы доменов и IPv4 для sing-box |
| Блокировка PF | `/var/run/nukero/pf-boot.lock` | системная | Сериализация изменений через `lockf -k` |
| Токен reference-count PF | `/var/run/nukero/pf.token` | `root 600` | Токен `pfctl -E` для корректного `-X` |
| Таймер паузы Wi-Fi | `/var/run/nukero/pause_until` | `root:wheel 644` | Unix-timestamp окончания паузы |
| Токен паузы Wi-Fi | `/var/run/nukero/pause_token` | `root:wheel 644` | Защита `nukero-netwatch` от гонок с `nukero off/on` |
| Системные логи сервисов | `/var/log/nukero*.log(.1)` | `root:wheel 640`; Xray и AmneziaWG — `_nukero_proxy:nukero-proxy 660` (после ротации `640`); `.1` — не шире `640` | Логи PF, sing-box, Xray, AmneziaWG, netwatch (ротация 8 MiB -> `.1`, права задаются явно, без учёта umask). Установка удаляет `.1`, доступные всем (наследие подробного уровня логов с доменами). Даже при уровне `warn` ошибки могут содержать адрес назначения. Доступ ограничивают владелец, группа и режим файла |
| Необработанные ошибки CLI | `/var/log/nukero-cli.log` | `root 600` | Создаётся только при сбое CLI, проходит `SecretRedactor.redact` |
| Пользовательские логи GUI | `~/Library/Logs/Nukero/*.log` | `user:staff` | Логи запуска браузера и relaunch-обновлений; `update.log` (`0600`, секреты замаскированы) — вывод последнего обновления из исходников, начатого в приложении |
| macOS Приложение | `/Applications/Nukero.app` | зависит от способа установки | Нативное SwiftUI GUI + `frontend.sha256` |
| История трафика | `~/Library/Application Support/Nukero/traffic-history.json` (`0600`) | `user:staff` | Байты по дням (всего, напрямую) и по id сервера из счётчиков sing-box. При превышении 365 дневных записей выполняется очистка по дате; без доменов, IP и программ. Выключатель и «Очистить…» — «Настройки → Данные» |
| LaunchAgent GUI | `~/Library/LaunchAgents/com.nukero.app.plist` | `user:staff` | Единый автозапуск приложения |
