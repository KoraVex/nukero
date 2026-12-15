# ADR 0005 — Подписки (`Subscription URLs`): безопасность, загрузка и обновление

- Статус: принято (`v1.0.0`)
- Дата: 2026-12-14

## Контекст

Пользователи часто получают от провайдеров не одиночную ссылку `vless://`, а URL подписки (`https://...`), возвращающий список серверов (base64 или plain-text) и заголовки с лимитом трафика / сроком действия (`Subscription-Userinfo`, `Profile-Update-Interval`, `Profile-Title`, `Content-Disposition`).

URL подписки — секретный токен доступа, а его загрузка — сетевой запрос к недоверенному серверу. Нельзя выполнять HTTP-запрос из root-процесса CLI, нельзя пускать его в обход `utun99` (GID `890`), и нельзя допускать SSRF (обращение к локальной сети/loopback или DNS rebinding).

## Решение

1. **Хранение в `/usr/local/etc/vpnguard/servers.json` (`0600 root:wheel`):**
   - Добавляется опциональный массив `"subscriptions"` (`id`, `name`, `url`, `updatedAt`, `updateIntervalHours`, `userInfo`). Отсутствие ключа трактуется как `[]` (обратная совместимость).
   - У серверов, импортированных из подписки, хранится опциональное поле `"subscriptionId"`.
   - `vpnguard server sub-list --json` возвращает только маскированный `urlHost` и метаданные (сырой URL с токеном никогда не покидает `servers.json` и не попадает в логи, ошибки, `active_server.json` или экспорт диагностики).
   - Отсутствие ключа `"subscriptions"` в старых `servers.json` трактуется как `[]` (обратная совместимость).

2. **Непривилегированный воркер загрузки (`vpnguard-gid890-exec --no-bypass` → `vpnguard-probe`):**
   - В не-setuid C-трамплин `vpnguard-gid890-exec` (`0755 root:wheel`) добавляется режим `--no-bypass`: он закрывает унаследованные дескрипторы `>= 3` и сбрасывает права до `nobody` / `nogroup` (**без** GID `888`, `889` и `890` — явная проверка).
   - Поскольку у воркера нет обходного GID `890`, при включённом VPN его HTTPS-трафик автоматически идёт через `utun99` (что критично для заблокированных панелей подписок), а при выключенном — напрямую.
   - Воркер `vpnguard-probe` (операция `fetchSubscription`) выполняет:
     - Проверку URL: только `https://`, без userinfo (`user:pass@`), запрет `localhost` и `*.local`.
     - Разрешение DNS и проверку **всех** полученных IP по SSRF-фильтру (`0.0.0.0/8`, `127.0.0.0/8`, `10/8`, `100.64/10`, `172.16/12`, `192.168/16`, `169.254/16`, `224/4`, `240/4`, IPv6 `::`, `::1`, `fe80::/10`, `fc00::/7`, `ff00::/8`, IPv4-mapped `::ffff:0:0/96`).
     - Пиннинг проверенного IP через `/usr/bin/curl --resolve <host>:<port>:<ip>` (с сохранением SNI и проверки сертификата для исходного `host`) — защита от DNS rebinding.
     - Ручной цикл редиректов (не более 3), каждый `Location` проходит тот же `https://` + DNS + SSRF-фильтр.
     - Ограничения: `User-Agent: VPNGuard/<version>`, таймаут `15 с`, размер тела `<= 2 MiB` по потоку (`--max-filesize` + ограничение чтения stdout).

3. **Парсинг и обновление (`ServerCore/SubscriptionParser.swift`):**
   - Поддержка base64 (padded/unpadded/url-safe) и plain-text списка строк (`vless://`, `trojan://`, `vmess://`, `ss://`, `vpn://`).
   - Clash YAML / sing-box JSON / HTML → понятная ошибка «формат не поддерживается» (вне рамок `v1.0`); панели с обязательным `x-hwid` вне рамок `v1.0`.
   - Лимиты: `1...200` серверов в подписке, не более `20` подписок всего. Пустой или битый ответ (0 серверов, 4xx/5xx) никогда не очищает существующий список.
   - Матчинг при `sub-refresh` по стабильному отпечатку (`protocol + host + port + credential`): сохраняются `id` и пользовательское имя.
   - Если активный сервер или сервер, используемый как `relayServerId`, пропал из подписки — он не удаляется, а отвязывается (`subscriptionId = nil`), чтобы не порвать туннель.
   - Если у активного сервера изменились параметры — при включённом VPN вызывается штатный `ServerActivator.activateServer()` с пиннингом `vpnguard/egress` и полным откатом; при VPN OFF / captive pause изменения просто сохраняются. `preferredId` при refresh не меняется.

4. **Блокировка и `sudoers`:**
   - Точные команды без wildcards: `server sub-list --json`, `server sub-import --stdin`, `server sub-refresh --stdin`, `server sub-delete --stdin`.
   - Сетевая загрузка в `sub-import` и `sub-refresh` выполняется **вне** `StateLock`, чтобы 15-секундный таймаут не блокировал `on`/`off`; `StateLock` берётся только на чтение/запись `servers.json` и активацию.

5. **Владелец автообновления (`updateIntervalHours`) и Подписки 2.0 (`v1.2.0`):**
   - Фоновое обновление перенесено в `vpnguard-netwatch` (`NetWatchCore/SubscriptionRefreshMonitor.swift`, загрузка на отдельной очереди `subscriptionQueue`, никогда на `syncQueue` автопереключения; опрос каждые 30 мин, backoff 1 ч при ошибке, пропуск при captive-паузе, в окне после пробуждения и при `desired_state == off` без сети).
   - Фоновое обновление никогда не рвёт живую сессию: при изменении активного сервера выставляется `needsReconnect: true` (`/var/run/vpnguard/needs_reconnect`), а при исчезновении активного сервера он помечается `orphaned: true` и остаётся активным. Ручное «Обновить» сохраняет немедленную реактивацию.
   - Метаданные: `announce` (включая `base64:`, ≤ 500 символов, без control/bidi), `profile-web-page-url` и `support-url` (строго `https://`).
   - Opt-in HWID (`sendHwid`, по умолчанию `false`): ключ `/var/db/vpnguard/device_id` (`0600 root:wheel`, 32 байта) читается только root-CLI; `X-HWID = UUID(HMAC-SHA256(device_id, "vpnguard-hwid-v1|" + origin))` передаётся воркеру `nobody` через `curl --config -` и снимается при cross-origin редиректе.
   - Поддержка подписок в формате Xray JSON (массив конфигов или `{"outbounds": [...]}` до 200 серверов); sing-box JSON и Clash YAML по-прежнему отклоняются с понятной ошибкой.

## Последствия

- Root-процесс CLI никогда не обращается по сети к недоверенному URL подписки.
- Защита от SSRF и DNS rebinding работает fail-closed на каждом редиректе.
- Подписки органично интегрируются с автопереключением (`vpnguard-netwatch`), 2-хоповыми цепочками и существующим UI.
