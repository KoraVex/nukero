# Безопасность Clash API, `sudoers`, логов и паузы Wi-Fi

## Clash API и разделение прав
- `/usr/local/etc/nukero/sing-box.json`: **`0600 root:wheel`**.
- `/usr/local/etc/nukero/api_secret`: **`0640 root:admin`** (читается GUI без `sudo`).
- `/usr/local/etc/nukero/active_server.json`: **`0644 root:wheel`** (не-секретные метаданные).
- `/var/db/nukero/desired_state`: **`0644 root:wheel`** (`on` / `off`, синхронизируется с `launchctl enable/disable` и остановкой `com.nukero.pf`, `com.nukero.singbox` и активного движка (`com.nukero.xray` или `com.nukero.awg`), предотвращая фоновую работу движка и ложное включение при загрузке macOS).

## Модель `sudoers` (ноль `*`) и блокировка состояния
`/etc/sudoers.d/nukero` проверяется через `visudo -cf` перед атомарным `mv` и разрешает исключительно точные команды:
- `--stdin` (с ограничением `maxStdinBytes` = 1 MiB в `BoundedStdin.read`): `rules apply --stdin`, `lan apply --stdin`, `server import --stdin`, `server import-vless --stdin`, `server activate --stdin`, `server delete --stdin`, `server update --stdin`, `server sub-import --stdin`, `server sub-refresh --stdin`, `server sub-delete --stdin`, `failover backups --stdin`, `server ping --json --stdin` (только `PingSettings`: адрес пробы из закрытого списка `gstatic`/`cloudflare` и таймаут 5–15 с; воркер `nukero-probe` повторно принимает только адреса из этого списка).
- Точные команды без пользовательских аргументов: `on`, `on --force`, `off`, `pause 300`, `pause 900`, `resume-if-expired`, `dns-sync`, `status`, `status --json`, `status --json --fast`, `rules get`, `lan status --json`, `lan discover --json`, `reference acquire --yes --json`, `server list`, `server list --json`, `server ping --json`, `server sub-list --json`, `server sync-pf`, `failover on`, `failover off`, `failover failback on`, `failover failback off`, `test`, `test --json`, `logs --json`, а также read-only `pfctl`. Экспорт серверов и резервные копии в `sudoers` не входят никогда (`tests/test_sudoers_contract.py`).
- Получение эталонного IP выполняется только по явному согласию. При этом внешний сервис видит адрес вне туннеля. Флаг `--yes` означает согласие пользователя.
- Мутирующие команды (`on`, `on --force`, `off`, `pause`, `resume-if-expired`, `dns-sync`, `rules apply`, `lan apply`, `server import`, `server import-vless`, `server activate`, `server delete`, `server sync-pf`, `server update`, `server sub-import`, `server sub-refresh`, `server sub-delete`, `failover on`, `failover off`, `failover failback on`, `failover failback off`, `failover backups`) и прямые вызовы ядра из `nukero-netwatch` ([ADR 0003](../adr/0003-direct-core-calls-in-netwatch.md)) сериализуются через `StateLock.withLock` (`CoreRuntime`: неблокирующий `flock(LOCK_EX | LOCK_NB)` с повторным входом в пределах потока, проверкой `fstat`/`stat` inode, `O_NOFOLLOW | O_CLOEXEC`, `/var/run/nukero/state.lock`, таймаут 15с). Сетевая загрузка подписок (`sub-import`, `sub-refresh`, [ADR 0005](../adr/0005-subscriptions.md)) выполняется **вне** `StateLock` в непривилегированном воркере `nukero-gid890-exec --no-bypass` → `nukero-probe` (`nobody:nogroup`, без обходных GID `888/889/890`, с SSRF-фильтром и пиннингом IP через `curl --resolve`). Read-only `lan discover --json` не берёт lock, ограничивает скан до `/24` на физическом интерфейсе, использует неблокирующую UDP-пробу для ARP, прямой QU mDNS (`0x8000`) на `224.0.0.251:5353`, OUI/`Private MAC` и TCP-проверку (`5555`, `8008`, `8009`, `22`, `80`, `443`).
- Системная копия CLI — нативный Mach-O бинарник `/usr/local/bin/nukero` (`root:wheel 755`), собранный из `app/NukeroApp/Sources/NukeroCLI/` и установленный атомарно после проверки root-owned цепочки `/usr/local/bin` и `/usr/local/libexec`. Встроенный Python больше не используется.
- [Границы модулей Swift и интерфейса](swift-package.md).

## Хранилище, резервные копии и восстановление

Чтение `servers.json` не меняет профили. Отсутствие файла допускает отдельную миграцию через `internal migrate-store` под `StateLock`. Пустой список остаётся пустым. При некорректном или недоступном файле изменение прерывается.

Команды резервного копирования используют отдельные пределы `BackupLimits`. Запрос экспорта ограничен 2 МиБ, сам архив 3 МиБ, запрос восстановления и ответ 4 МиБ с учётом экранирования JSON. Допускаются до 2000 серверов и от 600 000 до 1 200 000 итераций PBKDF2. Проверка структуры и размеров предшествует расшифровке.

Перед применением создаётся закрытый снимок конфигурации. Откат сверяет байты и проверяет восстановление работающего туннеля при смене правил. При неполном откате сохраните указанный каталог восстановления. Для явного восстановления читаемого, но повреждённого хранилища выключите VPN и передайте `recoverDamagedStore: true` в запросе `backup restore --stdin` вместе с проверенным архивом и паролем. Оригинал сохраняется в закрытом каталоге. При отказе чтения замена запрещена.

## Интерпретация статуса

JSON статуса может содержать `clashApiSecret`. Для передачи сведений используйте очищенный отчёт поддержки и просмотрите его перед отправкой.

`pfReadable: false` означает неопределённое состояние. Для подтверждения работы требуются активный фильтр с загруженным правилом блокировки, оба нужных процесса и настроенный utun99. Отсутствие ответа сервиса внешнего IP само по себе не означает остановку туннеля. Для публичного обращения используйте очищенный экспорт после просмотра. Внутренний JSON статуса содержит `clashApiSecret`.

## Санитизация и ротация диагностических логов (`nukero logs --json`)
Логи в `/var/log/nukero*.log` недоступны непривилегированному GUI напрямую (`640 root:wheel` / `_nukero_proxy`).
- `PFControl.getStatus()` (`SysNetCore`) объединяет чтение правил и счётчика блокировок в один вызов `pfctl -a nukero -s rules -v` через `BoundedProcess`.
- `LogTailer.tailFileLines()` (`DiagnosticsCore`) читает последние 150 строк бинарным `seek` с конца файла блоками по `8192` Б и декодирует UTF-8 только после разрезания по `0x0A`.
- Xray и AmneziaWG пишут логи через `launchd` (`StandardOutPath`/`StandardErrorPath`) без дублирующего файлового вывода; `LogRotation.rotateDaemonLogIfNeeded()` (`CoreRuntime`) ротирует логи > `8 MiB` в `.1` строго до `bootstrap`/`kickstart` с правами не шире `0640`.
- Команда `nukero logs --json` прогоняет хвост логов и состояние `pfctl`/`scutil --dns`/`ifconfig utun99` через `SecretRedactor.redact()` (`NukeroSchema`: маскирует `vless://`, `trojan://`, `ss://`, `vmess://`, `vpn://`, UUID, ключи Reality, AmneziaWG INI/UAPI ключи и `I1`–`I5`, `Bearer`-токены, JSON-поля `password`/`psk`/`privateKey`/`presharedKey`/`headerProtectionKey`/`token`/`auth`, query-параметры, `api_secret` и адреса/SNI серверов).

## Фоновая защита

[NetWatch](netwatch.md) отвечает за восстановление, паузу и выбор резерва. При паузе обычные приложения получают прямой доступ в сеть. Ограничения групп описаны в [правилах PF](packet-filter.md).
