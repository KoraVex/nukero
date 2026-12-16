# 🏛️ Nukero: Полная архитектура и техническая спецификация

> **Статус документа**: Актуальная системная спецификация Nukero (версия — в [VERSION](VERSION)).  
> **Участие в разработке**: [CONTRIBUTING.md](CONTRIBUTING.md).

---

## 1. Концепция и модель угроз

### 1.1. Проблема «моргания» VPN (VPN Blinking & Silent Leaks)
При использовании обычных GUI-клиентов на macOS во время реконнекта, засыпания или смены `Wi-Fi ↔ модем` возникают короткие провалы маршрута:
1. **Сброс дефолтного маршрута**: `configd`/`networkd` немедленно отправляет пакеты на физический интерфейс (`en0`, `en5`).
2. **Утечки DNS через `mDNSResponder`**: нативные приложения резолвят домены через Mach IPC к `_mdnsresponder`. Если DHCP выдал локальный DNS роутера (RFC1918), а `auto_route` исключил частные сети, DNS-запросы уходят на роутер в обход `utun99`.
3. **Утечка IPv6 (Happy Eyeballs, RFC 8305)**: при наличии IPv6 на интерфейсе браузеры и `URLSession` предпочитают IPv6 мимо IPv4-туннеля.
4. **QUIC и прямой UDP**: UDP `443` (HTTP/3) и не-TCP/UDP протоколы обходят HTTP/SOCKS-прокси.

### 1.2. Принцип Fail-Closed
- Любой исходящий пакет, не направленный в `lo0`, `utun99`, разрешённую локальную сеть или динамический sub-anchor `nukero/egress` (`<ip>:<port>` для `GID 889`), сбрасывается ядром XNU PF (`block return out quick`).
- Внешний IPv6 и plain DNS (порт `53`) к `<lan_networks>` блокируются на уровне PF.

---

## 2. Архитектура Triple-GID и топология сетевых зон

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

---

## 3. Спецификация пакетного фильтра XNU PF

### 3.1. Основной анкор `/etc/pf.anchors/nukero`
```pf
table <lan_networks> const { 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 169.254.0.0/16 }
table <gid888_lan_allow> persist

# GID 888 (Sandbox Client Jail)
block return out quick on lo0 proto tcp from any to { 127.0.0.1, ::1 } port { 10808, 10809 } group 888
pass quick on lo0 proto { tcp, udp } from { 127.0.0.0/8, ::1 } to { 127.0.0.0/8, ::1 } group 888 flags any keep state (if-bound)
block return out quick inet proto { tcp, udp } from any to <gid888_lan_allow> port { 53, 853 } group 888
pass out quick inet proto { tcp, udp, icmp } from any to <gid888_lan_allow> group 888 keep state
block return out quick all group 888

# GID 889 (nukero-proxy / движок: Xray или AmneziaWG)
pass quick on lo0 proto tcp from 127.0.0.1 port { 18088, 18089 } to 127.0.0.1 group 889 flags any keep state (if-bound)
pass quick on lo0 proto udp from 127.0.0.1 port 18088 to 127.0.0.1 group 889 keep state (if-bound)
block drop out quick on lo0 all group 889
anchor "egress"
block drop out quick all group 889

# GID 890 (nukero-tun / sing-box Daemon & bypass probes — строго IPv4)
pass out quick inet proto { tcp, udp } from any to any group 890 keep state (if-bound)

# Loopback и TUN
pass quick on lo0 all flags any keep state
pass quick on utun99 all flags any keep state

# Блокировка утечек обычного DNS (:53) и DoT/DoQ (:853) на LAN-роутеры (RFC1918) — строго ДО прохода LAN<->LAN
block return out quick proto { tcp, udp } from any to <lan_networks> port { 53, 853 }

# Локальные сети и link-local IPv6 (строго LAN<->LAN на !utun99, NDP/ICMPv6 и Bonjour mDNSv6)
pass quick inet proto udp from any port 67:68 to any port 67:68 no state
pass quick inet proto udp from any to 224.0.0.0/4 no state
pass quick inet proto udp from any to 255.255.255.255/32 no state
pass out quick on !utun99 inet proto { tcp, udp, icmp } from <lan_networks> to <lan_networks> keep state
pass in quick on !utun99 inet proto { tcp, udp, icmp } from <lan_networks> to <lan_networks> keep state
pass quick on !utun99 inet6 proto ipv6-icmp from fe80::/10 to fe80::/10 no state
pass quick on !utun99 inet6 proto ipv6-icmp from fe80::/10 to ff02::/16 no state
pass quick on !utun99 inet6 proto udp from fe80::/10 to ff02::fb port 5353 no state
# Apple Continuity (AirDrop, Handoff, Universal Clipboard, iPhone Mirroring): fe80<->fe80 TCP/UDP,
# link-scoped (роутеры его не пересылают); DNS/DoT к link-local резолверам запрещён
block return out quick inet6 proto { tcp, udp } from any to fe80::/10 port { 53, 853 }
pass out quick on !utun99 inet6 proto { tcp, udp } from fe80::/10 to fe80::/10 keep state
pass in quick on !utun99 inet6 proto { tcp, udp } from fe80::/10 to fe80::/10 keep state

# Xcode <-> iPhone/iPad/Watch (CoreDevice/remotepairingd/devicectl): туннели utunN с адресами
# fd00::/8 (ULA, RFC 4193) поверх USB/Wi-Fi link-local. ULA не маршрутизируется в Интернет —
# это IPv6-аналог прохода RFC1918 LAN; DNS/DoT к ULA-резолверам (домашние роутеры) запрещён
block return out quick inet6 proto { tcp, udp } from any to fd00::/8 port { 53, 853 }
pass out quick on !utun99 inet6 proto { tcp, udp } from fd00::/8 to fd00::/8 keep state
pass in quick on !utun99 inet6 proto { tcp, udp } from fd00::/8 to fd00::/8 keep state
pass quick on !utun99 inet6 proto ipv6-icmp from fd00::/8 to fd00::/8 no state

# Глобальный Fail-Closed Kill-Switch
block return out quick inet6 all
block return out quick all
```

### 3.2. Динамический sub-anchor `nukero/egress` (`/usr/local/etc/nukero/pf.egress.conf`)
```pf
pass out quick proto { tcp, udp } from any to { <ip1>, <ip2> } port <port> group 889 keep state (if-bound)
# Hysteria 2 с port hopping (ADR 0008): только UDP, диапазон (ширина ≤ 10 000) + порт набора вне диапазона
pass out quick proto udp from any to { <ip1> } port <start>:<end> group 889 keep state (if-bound)
pass out quick proto udp from any to { <ip1> } port <port> group 889 keep state (if-bound)
```
Правило собирает `PFEgress.rule()` (`SysNetCore`); синтаксис обеих форм проверяется реальным `pfctl -n` (`SysNetCoreTests`, `tests/test_pf_syntax.py`). Диапазон берётся из `portRange` профиля: `mport=start-end` или многопортовая запись адреса `host:20000-30000` / `host:443,20000-30000` (`Hysteria2URIParser.splitMultiPortAuthority`; два диапазона или конфликт с `mport` — явная ошибка).
Загружается через `pfctl -a nukero/egress -f /usr/local/etc/nukero/pf.egress.conf` при старте в [nukero-pf-boot.sh](src/pf/nukero-pf-boot.sh), при переключении серверов и при `nukero server sync-pf`. При старте `nukero-pf-boot.sh` также синхронизирует таблицу `<gid888_lan_allow>` из `/usr/local/etc/nukero/gid888_lan_allow.txt` (`-T replace` или `-T flush`, если файл пустой/отсутствует, а также `-T flush` в режиме `captive`). При выключении (`off`/`flush`/`stop`) анкоры `nukero/egress` и `nukero` сбрасываются строго **до** снятия PF-токена `pfctl -X` и удаления `/var/run/nukero/pf.token`; при включении существующий токен переиспользуется только при `Status: Enabled` в `pfctl -s info`.

### 3.3. Обходные проверки через `GID 890 + IP_BOUND_IF = 25`
При включённом `utun99` обычный трафик уходит в туннель до проверки PF. Чтобы измерить реальную задержку серверов (`server ping --json`) или напрямую отрезолвить домен релея (`server sync-pf`, `server activate`, `on`), `BypassProbeClient` запускает через трамплин `nukero-gid890-exec` не-привилегированный Swift-воркер `nukero-probe` (`setgroups([890])` → `setgid(890)` → `setuid(nobody)`), который привязывает сокеты к физическому интерфейсу (из `netstat -rn -f inet`, исключая `utun*`/`lo*`/`awdl*`) через `setsockopt(IPPROTO_IP, 25, ...)` и завершается по жёсткому таймауту `BoundedProcess` (`killpg(SIGKILL)` + `waitpid`).
- `server ping --json` для Xray-серверов выполняет сквозной HTTPS URL-test (`https://www.gstatic.com/generate_204`, принимается только `204`) по схеме unified delay: холодный запрос доказывает весь путь (при таймауте — одна повторная попытка в новом соединении), а задержкой считается второй запрос по тому же keep-alive соединению — один RTT через туннель, сопоставимый с RTT хендшейка AmneziaWG (холодная цифра — только если второй запрос не ответил); активный запущенный Xray проверяется напрямую через `127.0.0.1:18089`, а остальные Xray-серверы (включая 2-hop цепочки `relayServerId`; outbounds цепочки берутся из `XrayConfigBuilder.buildChainedConfig`, то есть в точности в той форме и с теми масками, что у демона) — параллельно батчами по 16 в одном эфемерном `nukero-xray run -c stdin:` (`XrayURLProber`, ноль секретов на диске, подмена `address` на `resolvedIps` с сохранением TLS SNI и `streamSettings.sockopt.interface` на физический интерфейс). AmneziaWG-серверы проверяются через `nukero-awg probe` (активный — из `status.json`, см. §4.4).
- `server sync-pf` отправляет прямой RFC 1035 UDP A-запрос на `1.1.1.1:53` / `8.8.8.8:53`, обновляет `pf.egress.conf`, а при смене IP релея обновляет `servers.json`, `active_server.json`, `route_exclude_address` в `sing-box.json` и перезапускает `sing-box`.
- `ServerActivator.activate()` резолвит домен напрямую через `nukero-probe`, при выключенном VPN лишь сохраняет конфиги без `launchctl kickstart`, а при включённом VPN проверяет слушатели `18088`/`18089` и `utun99`, выполняя полный откат конфигов, `nukero/egress` и перезапуск демонов при сбое.

---

## 4. Маршрутизация и DNS (`sing-box` 1.14.9)

### 4.1. Конфигурация DNS
- Оба резолвера — DoH (`type: "https"`) с IPv4-литералом и `tls.server_name`; `h3`/QUIC запрещены (ADR 0006). Сервер выбирается в `rules.json` → `dns` пресетом (`cloudflare`, `quad9`, `google`, `adguard`, `yandex`) или пользовательским DoH (строго IPv4 + `server_name`).
- `dns-remote` (по умолчанию Cloudflare `1.1.1.1`, `path: "/dns-query"`): `detour: "xray-upstream"` — запросы уходят только в туннель.
- `dns-direct` (по умолчанию Yandex `77.88.8.8:443`, `tls.server_name: "common.dot.dns.yandex.net"`): **без `detour`** — в `sing-box 1.14+` `"detour": "direct"` вызывает `FATAL`; IP задан явно во избежание циклического резолва и блокировки порта 853.
- **Локальные rule-sets (ADR 0007).** `geosite-ru.srs` и `geosite-category-ads-all.srs` закреплены по коммиту и SHA-256 в `scripts/fetch-third-party.sh`; `geoip-ru.srs` собирается из закреплённого датированного снимка статистики RIPE NCC (`scripts/build-geoip-ru.sh`, `src/geoip`) и сверяется с закреплённым SHA-256, лежат в `third_party/rulesets/` бандла и ставятся в `/usr/local/share/nukero/rulesets/` только при root-цепочке каталогов. `RulesetStore` берёт файл лишь если он обычный, принадлежит root и не доступен на запись группе/всем; ссылки идут в `dns.rules`/`route.rules` **ниже** пользовательских правил. Нет файла — встроенный список РФ-доменов (fail-safe, не fail-open).
- Пользовательские правила доменов (`dns.rules` и `route.rules`) сортируются по убыванию специфичности (числу меток домена) с группировкой только смежных однотипных правил (`example.com -> proxy` не перебивает `local.example.com -> direct`), а пользовательские `.ru` прокси-домены идут строго перед `ruDirect`.
- Системный DNS и PF egress принадлежат Swift-таргету `SysNetCore` (`SystemDNS`, `PFEgress`), который вызывается напрямую в процессе из `NukeroCLI` и `nukero-netwatch` ([ADR 0003](docs/adr/0003-direct-core-calls-in-netwatch.md)) под защитой `StateLock`. `dns sync` трогает только активные `en*`-сервисы, `dns restore` — все сервисы из `dns_backup.json` и аппаратные; сброс кэша — только при фактическом изменении. Отсутствующий или нерабочий системный инструмент — ошибка, никогда не «успех».

### 4.2. Иерархия правил `SingBoxBuilder.buildConfig`
- `log.level`: **`"warn"`** по умолчанию (без логирования каждого посещённого домена/IP); минимальная версия ядра `sing-box >= 1.12` проверяется в `install.sh`.
1. `sniff` → `hijack-dns` (порт `53` / протокол `dns`).
2. `reject` QUIC (`UDP 443` при `blockQuic`, через `action: "reject"`).
3. `ip_is_private` → `direct`.
4. **Блокировки доменов выше правил приложений:** `reject`-правила `domain_suffix` и более узкие домены внутри них (исключения), в порядке специфичности. Блокировка сильнее исключения «приложение напрямую»; более узкое исключение не затеняется более широкой блокировкой.
5. Приложения: `.app`-бандлы через `process_path_regex` (`^/Path/App\.app/.*`), CLI-бинарники через точный `process_path` (блокировка — через `action: "reject"`).
6. Остальные домены (`domain_suffix`): пользовательские правила и пресеты (`aiServicesProxy`, `ruDirect`) одним списком `DomainRules.compile`, по убыванию числа меток, при равной специфичности пользовательские раньше пресетов.
7. IP/CIDR-правила, затем rule-set'ы пресетов (реклама, РФ) — ниже пользовательских.
8. UDP вне правил идёт в `xray-upstream` (SOCKS5 UDP ASSOCIATE на `127.0.0.1:18088`, внутри VLESS); при пресете `udpProxy: false` — `{"network": "udp", "action": "reject"}` в конце списка: отклоняется только UDP, не подпавший ни под одно правило (UDP по правилам «Прокси» остаётся в туннеле).
9. `final`: **`"xray-upstream"`** (контролируется программными `ValueError`-инвариантами).

**Конфликты правил (проверены тестами `RoutingPolicyTests`).** Блок-домен × direct-приложение → блокировка. Proxy-приложение × direct-домен: маршрут идёт в туннель по правилу приложения, но DNS-запрос по правилу `dns.rules` уходит на `dns-direct` (имя виден DoH-серверу direct-резолвера) — DNS не знает о процессе. Профиль «Всё через VPN» не содержит ни одного публичного `direct` (кроме `ip_is_private`) и ни одного правила на `dns-direct`.

**IP/CIDR-правила (IPv4).** Нормализуются до сети/префикса, сортируются по убыванию длины префикса, группируются только соседние однотипные; `direct` короче `/8` запрещён. Диапазоны, которые никогда не входят в туннель (RFC1918, `127/8`, `169.254/16`, multicast, broadcast и IP активного релея — `route_exclude_address` / PF egress), определяет один источник `IPRuleReachability` (`NukeroSchema`): бэкенд пишет предупреждение в `IPRules.compile`, приложение показывает «Не действует» у такого правила при редактировании. `direct` на таком диапазоне уже выполнен и не помечается.

### 4.3. Нормализация `xray.json` для демона
`servers.json` хранит профиль провайдера как есть; рабочий `xray.json` собирается через `XrayConfigBuilder.prepareForDaemon` → `normalizeDaemonConfig` (при каждой записи демона и в `install.sh` для уже установленного конфига через `nukero internal normalize-xray`):
- `socks-in` → `{"auth": "noauth", "udp": true, "ip": "127.0.0.1"}` (`normalizeSocksInbound`).
- XHTTP/SplitHTTP (включая `extra.downloadSettings`): явный `xmux.maxConnections` ниже `XHTTP_XMUX_MIN_CONNECTIONS` (`6`) поднимается до `6` (`normalizeXhttpXmux`). С одним соединением все потоки идут через один TCP/H2 до relay, и одна потеря подвешивает их все (head-of-line blocking). Значения `0`/без `xmux` и конфиги с `maxConcurrency` (в Xray взаимоисключающ с `maxConnections`) не трогаются; `mode` провайдера сохраняется (замер `stream-up` против `auto` не дал выигрыша).
- TLS: `tlsSettings.allowInsecure: true` удаляется (`TLSVerification`). В Xray 26.11.9 он убран и роняет и запуск, и `xray run -test`; проверку сертификата отключить больше нельзя.

**Проверка TLS-сертификата (Xray 26.11.9).** Сертификат проверяется всегда: по системным корням (и, если задано, по имени `verifyPeerCertByName`) или по пину `pinnedPeerCertSha256` — SHA-256 DER-сертификата в hex; пин допускает самоподписанный сертификат, но только этот. Пин из ссылки (`pcs=`, `pinSHA256=` у Hysteria 2, `pinnedPeerCertSha256=`) и `vcn=` нормализуются в `TLSPinning` (`NukeroSchema`, общий для бэкенда и превью приложения): hex в любом регистре, с двоеточиями или без, до 8 через запятую; base64 отклоняется (у других клиентов это SPKI-пин, другой хэш). `insecure=1`/`allowInsecure=1` без пина проверку не отключает: профиль получает флаг `tlsInsecureIgnored`, приложение показывает значок «insecure» с объяснением, что для самоподписанного сертификата нужен пин. Нормализация применяется в трёх местах: строго при импорте (неверный пин — ошибка импорта), мягко при загрузке `servers.json` (одноразовая миграция профилей прежних версий, флаг сохраняется) и в `normalizeDaemonConfig`.

### 4.4. Движки вышестоящего прокси: Xray и AmneziaWG
За `127.0.0.1:18088` (SOCKS5 с UDP ASSOCIATE) и `127.0.0.1:18089` (HTTP CONNECT) работает ровно один движок под `GID 889`, а sing-box про него не знает: его outbound по-прежнему называется `xray-upstream`, PF, `nukero-exec` и браузер не меняются.

```
sing-box (GID 890) ── SOCKS5 127.0.0.1:18088 ──► com.nukero.xray  (nukero-xray, VLESS/TLS/Reality)
                                            └─► com.nukero.awg   (nukero-awg, AmneziaWG 3.1 по UDP)
                                                 │ PF nukero/egress: GID 889 → relay IP:port (tcp, udp)
```

- **Выбор движка.** Определяется полем `protocol` активного сервера (`amneziawg` → `awg`, иначе `xray`) и дублируется в `engine` файла `active_server.json`, чтобы `nukero-netwatch` и `install.sh` знали, какой LaunchDaemon поднимать (`UpstreamEngineRegistry.activeEngine`). `UpstreamEngineRegistry.startEngine` сначала останавливает и выключает (`launchctl disable` + `bootout`) другой движок — порты свободны, и после перезагрузки поднимется только нужный; `nukero off` и пауза Wi-Fi останавливают оба.
- **Почему userspace netstack.** `nukero-awg` — свой Go-помощник на официальном `github.com/amnezia-vpn/amneziawg-go/v3` с `tun/netstack` (gVisor): туннель живёт внутри процесса, без `utun`, без root и без маршрутов в системе, поэтому вписывается в ту же модель, что и Xray, — непривилегированный демон с одним разрешённым выходом через PF. Замер на шлюзе осуществимости: 549–827 Мбит/с на одном соединении, бинарь ~10 МБ.
- **Конфигурация.** `awg.json` (`0640 root:nukero-proxy`) собирает `AWGConfig.buildDaemonConfig`: listen только `127.0.0.1:18088/18089`, endpoint — IPv4-литерал из разрешённых адресов relay (тот же, что в `nukero/egress`), `allowedIPs` обязан содержать `0.0.0.0/0`, IPv6 отбрасывается (как и во всём Nukero). Импорт `.conf` строгий (`AWGConfig.parseConf`): `PostUp`/`PostDown`/`PreUp`/`PreDown`/`SaveConfig`/`Table`/`FwMark`/`ListenPort` игнорируются и никогда не исполняются, ошибки называют ключ, но не значение. Ключ `vpn://` (Amnezia) расшифровывается в `AmneziaKeyDecoder` (qCompress + zlib, лимит 1 МиБ); из нескольких контейнеров берётся AmneziaWG. Обычный WireGuard — тот же движок: `.conf` без единого параметра маскировки получает `protocol: "wireguard"` (`AWGConfig.isPlainWireGuard`), и amneziawg-go говорит на стандартном протоколе WireGuard (рукопожатие 148 байт, тип 1, без мусорных пакетов — `TestPlainWireGuardSendsStandardHandshake`). Числа и диапазоны маскировки (`h1`–`h4`, `s*`, `PersistentKeepalive`) хранятся строками `"N"`/`"A-B"`; если `PersistentKeepalive` не задан, демон держит 25 с (`daemon.DefaultKeepalive`), чтобы NAT не закрывал поток и рукопожатие шло сразу. Перед записью конфиг проверяет сам демон: `nukero-awg check -c`.
- **Статус.** Демон каждые 5 с (до первого рукопожатия — каждые 250 мс) атомарно пишет `/var/db/nukero/awg/status.json` (`pid`, `up`, `lastHandshakeUnix`, `handshakeRttMs`, байты, число TCP/UDP-потоков); каталог принадлежит `_nukero_proxy`. `nukero status --json` отдаёт блок `upstream` (`engine`, `running`, `pid`, `lastHandshakeAgeSec`), учитывая только статус-файл текущего `pid`. Активация AmneziaWG считается успешной, когда этот процесс отчитался о рукопожатии, начавшемся после перезапуска; иначе — полный откат, как у Xray.
- **Роуминг между сетями (`internal/roam`).** На macOS неподключённый UDP-сокет хранит маршрут сети, в которой открыт: после перехода дом → точка доступа движок слал пакеты в старую сеть (`sendmsg: can't assign requested address`, затем тишина), пока сокет не переоткрывался; возврат в исходную сеть «чинил» это сам. `nukero-awg` переоткрывает сокет на новом случайном порту (UAPI `listen_port=0` = `BindUpdate()`; ключи и сессия сохраняются, сервер следует за новым адресом) по трём сигналам: routing-socket (`AF_ROUTE`, без root) — смена IPv4-адреса или IPv4-маршрута по умолчанию на физическом интерфейсе (ARP-записи, ротация IPv6, маршруты `utun*` игнорируются), дебаунс 0,75 с; ошибка маршрута при отправке (`EADDRNOTAVAIL`/`ENETUNREACH`/`EHOSTUNREACH`/`ENETDOWN`, не чаще раза в 3 с, асинхронно — `Send` идёт под блокировкой устройства); страховка — инициация рукопожатия без ответа дольше 15 с с паузами 15 → 30 → 60 → 120 с (простой её не вызывает: keepalive по протоколу без ответа, а рукопожатия отвечаются). Правила PF к порту не привязаны (`from any … group 889 keep state (if-bound)`), поэтому смена порта их не затрагивает. Каждая перепривязка пишется в `nukero-awg.log` с причиной.
- **Probe и ограничение по активному серверу.** `server ping` проверяет AmneziaWG-серверы настоящим рукопожатием (`nukero-awg probe --bind-interface <en0>`, конфиг на stdin, в `GID 890`-воркере в обход `utun99`). Активный AmneziaWG-сервер напрямую не пингуется: второе рукопожатие тем же ключом перенесло бы endpoint пира на сервере и оборвало живой туннель. Его доступность берётся из статус-файла (рукопожатие моложе `AWG_HANDSHAKE_FRESH_SEC` = 180 с; при живом трафике AmneziaWG переподключается каждые 120 с, поэтому меньший порог давал бы ложные «обрывы»).
- **Hysteria 2 и anti-DPI (ADR 0008).** Hysteria 2 работает внутри Xray (`protocol: "hysteria"`, Salamander и `udphop` в `streamSettings.finalmask.udp`) — отдельного движка нет. Маскировка задаётся только в `finalmask` proxy-outbound, никогда через `freedom`: TLS Fragment (`finalmask.tcp`, только TCP-транспорты; у REALITY приложение предупреждает) и UDP Noise (`finalmask.udp`, только UDP-транспорты, между Salamander и `udphop`). Пользователь включает их в «Защита от DPI…» (`server update --stdin` `{"id","antiDpi"}` → `AntiDPI`): применимость проверяется по транспорту, итоговый конфиг — `xray run -test` (сам по себе, за релеем и как релей зависимых серверов), живой сервер переподключается с откатом при ошибке. Включение или смена маски сначала проходит предпроверку связи: кандидат и текущий профиль URL-тестируются одним пакетом в `GID 890`-воркере вне `StateLock`; маска, с которой сервер не отвечает, хотя без неё отвечает, отклоняется, а если сервер не отвечает в обоих случаях — ничего не сохраняется (`status: "unverified"`, применить можно только явным `force: true`, в приложении — «Применить без проверки»). Отключение маски не проверяется. Подробности — ADR 0008, п. 10. Выбор хранится override-ом `antiDpi` в профиле и заново накладывается при обновлении подписки. В 2-hop цепочке `finalmask` остаётся только на видимом цензору `relay-entry`: маски exit-узла снимаются, а его TLS Fragment переносится на релей, если у того нет своих.
- **Смена IP relay.** `server sync-pf` переписывает `awg.json` только если прежний IP исчез из DNS-ответа и перезапускает демон только когда он запущен (`ServerActivator.syncAWGDaemonConfig`).
- **Сборка.** Go-тулчейн закреплён по SHA-256 в `scripts/fetch-build-tools.sh` и лежит в кеше `~/Library/Caches/Nukero/build-tools/`, в бандл не попадает. `nukero_build_awg` собирает побайтно воспроизводимо (`-trimpath`, `-buildid=`, явное окружение `env -i`, проверка `go.sum` по `sum.golang.org`) и кладёт лицензии всех слинкованных модулей в `third_party/LICENSES/nukero-awg.THIRD_PARTY.txt`. `install.sh` только копирует готовый бинарь из бандла (`/usr/local/libexec/nukero-awg`, сверка по `awg.sha256`), Go в системе не нужен.

---

## 5. Безопасность Clash API, `sudoers`, логов и паузы Wi-Fi

### 5.1. Clash API и разделение прав
- `/usr/local/etc/nukero/sing-box.json`: **`0600 root:wheel`**.
- `/usr/local/etc/nukero/api_secret`: **`0640 root:admin`** (читается GUI без `sudo`).
- `/usr/local/etc/nukero/active_server.json`: **`0644 root:wheel`** (не-секретные метаданные).
- `/var/db/nukero/desired_state`: **`0644 root:wheel`** (`on` / `off`, синхронизируется с `launchctl enable/disable` и остановкой `com.nukero.pf`, `com.nukero.singbox` и активного движка (`com.nukero.xray` или `com.nukero.awg`), предотвращая фоновую работу движка и ложное включение при загрузке macOS).

### 5.2. Модель `sudoers` (ноль `*`) и блокировка состояния
`/etc/sudoers.d/nukero` проверяется через `visudo -cf` перед атомарным `mv` и разрешает исключительно точные команды:
- `--stdin` (с ограничением `maxStdinBytes` = 1 MiB в `BoundedStdin.read`): `rules apply --stdin`, `lan apply --stdin`, `server import --stdin`, `server import-vless --stdin`, `server activate --stdin`, `server delete --stdin`, `server update --stdin`, `server sub-import --stdin`, `server sub-refresh --stdin`, `server sub-delete --stdin`, `failover backups --stdin`.
- Точные команды без пользовательских аргументов: `on`, `on --force`, `off`, `pause 300`, `pause 900`, `resume-if-expired`, `dns-sync`, `status`, `status --json`, `status --json --fast`, `rules get`, `lan status --json`, `lan discover --json`, `server list`, `server list --json`, `server ping --json`, `server sub-list --json`, `server sync-pf`, `failover on`, `failover off`, `failover failback on`, `failover failback off`, `test`, `test --json`, `logs --json`, а также read-only `pfctl`. Экспорт серверов и резервные копии в `sudoers` не входят никогда (`tests/test_sudoers_contract.py`).
- Мутирующие команды (`on`, `on --force`, `off`, `pause`, `resume-if-expired`, `dns-sync`, `rules apply`, `lan apply`, `server import`, `server import-vless`, `server activate`, `server delete`, `server sync-pf`, `server update`, `server sub-import`, `server sub-refresh`, `server sub-delete`, `failover on`, `failover off`, `failover failback on`, `failover failback off`, `failover backups`) и прямые вызовы ядра из `nukero-netwatch` ([ADR 0003](docs/adr/0003-direct-core-calls-in-netwatch.md)) сериализуются через `StateLock.withLock` (`CoreRuntime`: неблокирующий `flock(LOCK_EX | LOCK_NB)` с повторным входом в пределах потока, проверкой `fstat`/`stat` inode, `O_NOFOLLOW | O_CLOEXEC`, `/var/run/nukero/state.lock`, таймаут 15с). Сетевая загрузка подписок (`sub-import`, `sub-refresh`, [ADR 0005](docs/adr/0005-subscriptions.md)) выполняется **вне** `StateLock` в непривилегированном воркере `nukero-gid890-exec --no-bypass` → `nukero-probe` (`nobody:nogroup`, без обходных GID `888/889/890`, с SSRF-фильтром и пиннингом IP через `curl --resolve`). Read-only `lan discover --json` не берёт lock, ограничивает скан до `/24` на физическом интерфейсе, использует неблокирующую UDP-пробу для ARP, прямой QU mDNS (`0x8000`) на `224.0.0.251:5353`, OUI/`Private MAC` и TCP-проверку (`5555`, `8008`, `8009`, `22`, `80`, `443`).
- Системная копия CLI — нативный Mach-O бинарник `/usr/local/bin/nukero` (`root:wheel 755`), собранный из `app/NukeroApp/Sources/NukeroCLI/` и установленный атомарно после проверки root-owned цепочки `/usr/local/bin` и `/usr/local/libexec`. Встроенный Python больше не используется.
- Модульная структура Swift-бэкенда (`app/NukeroApp/Package.swift`) организована как строгий ациклический граф таргетов (контролируется компилятором SwiftPM и `ContractTests`):
  - `NukeroSchema` (модели, `JSONValue`, `NukeroPaths`, `RoutingDefaults`, `SecretRedactor`) → `CoreRuntime` (`StateLock`, `AtomicFile`, `BoundedProcess`, `BoundedStdin`, `LogRotation`, `DesiredState`, `Launchctl`);
  - `SysNetCore` (`SystemDNS`, `PFEgress`, `PFControl`), `BypassProbeCore` (клиент к `nukero-gid890-exec` + `nukero-probe`, RFC 1035, IDNA, TCP RTT, `MDNSCodec`), `NetWatchCore` (чистые решения failover и captive-паузы);
  - `StateCore` (`PauseStateStore`, `DaemonStatusReader`, `UpstreamEngineRegistry`, `RelayEndpointResolver`, `IPProbes`, `NetworkConflicts`);
  - `RoutingCore` (`DomainRules`, `SingBoxBuilder`, `Explain`), `LanCore` (`LanAllowStore`, `LanDiscovery`), `ServerCore` (+ `CZlib`: парсеры URI/AWG/`vpn://`, `XrayConfigBuilder`, `AWGConfigBuilder`, `ServerStore`, `ServerActivator`);
  - `LifecycleCore` (`on`/`off`/`pause`/`resume-if-expired`/`dns-sync`), `SandboxCore` (`run`/`shell`/`watch`), `DiagnosticsCore` (`StatusReporter`, `LogTailer`, 16-точечный `AuditRunner`).

### 5.3. Санитизация и ротация диагностических логов (`nukero logs --json`)
Логи в `/var/log/nukero*.log` недоступны непривилегированному GUI напрямую (`640 root:wheel` / `_nukero_proxy`).
- `PFControl.getStatus()` (`SysNetCore`) объединяет чтение правил и счётчика блокировок в один вызов `pfctl -a nukero -s rules -v` через `BoundedProcess`.
- `LogTailer.tailFileLines()` (`DiagnosticsCore`) читает последние 150 строк бинарным `seek` с конца файла блоками по `8192` Б и декодирует UTF-8 только после разрезания по `0x0A`.
- Xray и AmneziaWG пишут логи через `launchd` (`StandardOutPath`/`StandardErrorPath`) без дублирующего файлового вывода; `LogRotation.rotateDaemonLogIfNeeded()` (`CoreRuntime`) ротирует логи > `8 MiB` в `.1` строго до `bootstrap`/`kickstart` с правами не шире `0640`.
- Команда `nukero logs --json` прогоняет хвост логов и состояние `pfctl`/`scutil --dns`/`ifconfig utun99` через `SecretRedactor.redact()` (`NukeroSchema`: маскирует `vless://`, `trojan://`, `ss://`, `vmess://`, `vpn://`, UUID, ключи Reality, AmneziaWG INI/UAPI ключи и `I1`–`I5`, `Bearer`-токены, JSON-поля `password`/`psk`/`privateKey`/`presharedKey`/`headerProtectionKey`/`token`/`auth`, query-параметры, `api_secret` и адреса/SNI серверов).

### 5.4. Fail-Safe пауза для Captive Portal (`nukero pause`) и Headless Watcher (`nukero-netwatch`)
- **Captive Portal 2.0 (`nukero pause`, [ADR 0002](docs/adr/0002-pause-watcher-in-netwatch.md))**: останавливает `sing-box` и активный движок (`xray`/`awg`), переводит якорь `nukero` на `/etc/pf.anchors/nukero-captive` (сохраняя `pfctl -E` токен и блокировку `GID 888/889/890`), восстанавливает DHCP DNS, записывает `pause_until` и случайный `pause_token` в `/var/run/nukero/` (`0644 root:wheel`) и проверяет, что `com.nukero.netwatch` запущен (fail-closed: при недоступности демона пауза откатывается).
- Таймер паузы ведёт `nukero-netwatch` (`NetWatchCore.PauseWatcher` + `DispatchSourceTimer`): проверяет дедлайн, детектирует сон через `mach_continuous_time - mach_absolute_time > 10 с` и `kIOMsgSystemHasPoweredOn`, опрашивает `captive.apple.com` прямым сокетом (без прокси и редиректов, двойной `Success`) и вызывает `nukero resume-if-expired`. При включении защиты `on` сбрасывает старые состояния PF (`pfctl -k`) по физическим IPv4/IPv6 адресам строго до запуска `xray`/`awg`/`sing-box`.
- **Headless-демон `nukero-netwatch` (`com.nukero.netwatch`)**: бинарник на Swift (`Sources/NukeroNetWatch/main.swift` — системные вызовы; решения — в тестируемой библиотеке `Sources/NetWatchCore/`, тесты `Tests/NetWatchCoreTests/`) с `SCDynamicStore` (`State:/Network/Global/IPv4`, `State:/Network/Global/DNS`); тот же бинарник с аргументом `sysnet` — разовый инструмент системного DNS и PF egress (`Sources/SysNetCore/`, тесты `Tests/SysNetCoreTests/`) и `IORegisterForSystemPower` (немедленный `IOAllowPowerChange` на сон, синхронизация через `2.5 с` после пробуждения). Выполняет `dns-sync` и `server sync-pf` последовательно (single-flight, таймаут `15 с` с `proc.terminate()`) только при `desired_state == on` и отсутствии активной captive-паузы, с `5 с` cooldown для DNS-событий. События за окно `2.5 с` объединяются (`NetWatchScheduler`): смена сети сразу после пробуждения сдвигает запуск, но не отменяет восстановление после сна (`resume-if-expired` при паузе, иначе `kickstart` упавших демонов активного движка и `sing-box`), которое всегда идёт перед синхронизацией.
- **Автопереключение серверов (владелец — `nukero-netwatch`, решение — [docs/adr/0001-failover-in-netwatch.md](docs/adr/0001-failover-in-netwatch.md))**. Решения принимает `FailoverMonitor` (чистое значение), выполняет `NetWatchFailover`; оба в `NetWatchCore`, таймер — на той же последовательной очереди, что и синхронизация.
  - Проба — HTTPS `generate_204` (Cloudflare и Google по очереди, таймаут `5 с`, успех — только `204`) через HTTP-вход движка `127.0.0.1:18089`: раз в `20 с`, при сбое раз в `5 с`; первая — через `15 с` после старта демона и через `5 с` после пробуждения или смены IPv4 (это и проверка готовности после сна). Без основного IPv4-интерфейса сбой не считается.
  - Сбой — не меньше 3 неудачных проб подряд за не меньше `15 с`. Ремонт: `kickstart` упавших демонов и `server sync-pf`; повторная проба — только если ремонт что-то изменил (`ipsChanged`, перезапуск). Затем `server ping --json`; кандидаты — доступные, кроме активного и исключённых владельцем (`excluded`); при заданном `order` сначала серверы в порядке владельца, остальные после них по автоматическому правилу, без него — **сначала другой движок** (AmneziaWG → Xray), потом по задержке; до 3 за цикл, каждая активация `{"id","origin":"failover"}` проверяется пробой. Если сервер сменил кто-то другой (приложение, человек), цикл прекращается. Нет рабочих — пауза `60 → 120 → 300 с` с взведённым kill-switch.
  - Возврат: предпочтительный сервер — `preferredId` в `servers.json` (последняя активация владельца; автоматические его не меняют, при отсутствии фиксируется покинутый сервер), зеркало `preferredServerId` в `active_server.json`. Каждое переключение рвёт все соединения, а на нестабильном канале основной AmneziaWG восстанавливается дольше всех, поэтому возврат осторожный: `15 мин` непрерывно здоровых проб на резервном сервере (сбой пробы или смена сети отсчитывают их заново и сбрасывают подтверждения), затем `server ping` раз в `2 мин`; после трёх ответов подряд активация `origin: failback` и проверка, при неудаче — сразу назад и удвоение интервала (от `5 мин` до `60 мин`), а возврат, проживший `15 мин`, интервал сбрасывает. Владелец может выключить автовозврат (`nukero failover failback off`): тогда резервный сервер остаётся до ручного переключения (в приложении — кнопка «Вернуться сейчас»).
  - Настройка — `/var/db/nukero/failover.json` (по умолчанию включено, `nukero failover on|off`; автовозврат — ключ `failback`, по умолчанию включён, `nukero failover failback on|off`; запасные серверы — ключи `order` (порядок владельца, `null` = автоматический) и `excluded` (никогда не выбираются автоматически), `nukero failover backups --stdin`; каждая команда сохраняет остальные ключи); состояние — `/var/run/nukero/failover_state.json`, которое `nukero status --json` отдаёт блоком `failover`. Приложение само ничего не переключает и в фоне туннель не проверяет: показывает фазу демона, паузу, работу на резервном сервере и уведомляет о новых переключениях.

---

## 6. Сборка, самообновление и структура `NukeroApp`

### 6.1. Релизный пайплайн GitHub Releases, CI и локальное обновление (`update.sh`)
- **Единый источник версии и сборки (бэкенд + фронтенд)**: файл `VERSION` в корне репозитория считывается в `scripts/frontend-common.sh`, `build_app.sh`, `update.sh` и `.github/workflows/release.yml` (CI падает при расхождении с тегом/`inputs.version`), записываясь в `CFBundleShortVersionString` до подписи бандла и входя в `frontend.sha256`. Скрипт [scripts/frontend-common.sh](scripts/frontend-common.sh) объединяет расчёт `frontend.sha256`, определение архитектуры (`ARCH="${NUKERO_ARCH:-$(uname -m)}"`) и сборку/подпись `Nukero.app`, а [scripts/backend-common.sh](scripts/backend-common.sh) отвечает за staging `Contents/Resources/backend/` и канонический расчёт `backend.sha256` (с исключением `__pycache__`, `*.pyc`, `nukero-xray`, `nukero-exec`; в хеш входит `scripts/fetch-third-party.sh`, поэтому смена закреплённой версии sing-box/Xray сама по себе предлагает пользователям обновить системный слой). В `.github/workflows/ci.yml` каждый `push`/`pull_request` проверяется через `py_compile`, `bash -n`, `pfctl -n`, `clang -Werror`, `go vet` + `go test -race` для `src/awg`, `unittest` (с собранным `nukero-awg` для кросс-языковых тестов), `swift test` и `swift build`.
- **GitHub Releases (`.github/workflows/release.yml` + `GitHubReleaseUpdater.swift`)**:
  - При пуше тега `v*` CI (`macos-15`) скачивает закреплённые по SHA-256 `sing-box` и `xray` (`scripts/fetch-third-party.sh`; на них же идут тесты и они же встраиваются в `backend/third_party/`) и Go-тулчейн (`scripts/fetch-build-tools.sh`, только для сборки `nukero-awg`), прогоняет Swift, Go и контрактные тесты, собирает `Nukero.app` и нативные Swift-бинарники бэкенда (`nukero-netwatch`, `nukero-cli`, `nukero-probe`), упаковывает системный бэкенд (`src/`, предсобранные `libexec/nukero-{exec,gid890-exec,netwatch,cli,probe,awg}`, `install.sh`, `scripts/`, `backend.sha256`) в `Contents/Resources/backend/`, пакует бандл через `ditto`, считает `.sha256` и подписывает архив приватным ключом **Ed25519** (`RELEASE_SIGNING_PRIVATE_KEY` → `.sig`).
  - Описание релиза начинается с раздела `## [X.Y.Z]` из [CHANGELOG.md](CHANGELOG.md) (без него релиз не публикуется), затем инструкции по установке и версии встроенных sing-box/Xray.
  - Цепочка поставки: `actions/checkout` закреплён по SHA коммита (обновления предлагает Dependabot, `.github/dependabot.yml`), права workflow по умолчанию пустые, `contents: write` есть только у job релиза, публикация идёт встроенным `gh release create` без сторонних actions, ввод `workflow_dispatch` передаётся через `env`.
  - Загрузка архива — `ResumableDownloader`: отдельный поток в туннеле может замереть без разрыва соединения, поэтому, если 15 с не пришло ни байта, попытка отменяется с resume data и продолжается с того же байта (HTTP `Range`) по новому соединению, до 6 попыток; `.sig`/`.sha256` качаются с тайм-аутом 20 с и тремя попытками.
  - Ключи подписи: приложение доверяет `GitHubReleaseUpdater.trustedPublicKeysBase64` = основной ключ (его приватная часть — секрет `RELEASE_SIGNING_PRIVATE_KEY`) + офлайн-запасные (`backupPublicKeysBase64`, создаются `scripts/generate-release-signing-key.sh`, в GitHub не хранятся). При потере/утечке основного: секрет меняется на запасной ключ, запасной становится основным, выведенный ключ удаляется, добавляется новый запасной — уже установленные копии примут такой релиз.
  - Приложение опрашивает `releases/latest` с `ETag` / `If-None-Match` (при `403` — `HEAD` redirect-фолбэк), сравнивает релиз с версией бандла на диске (если бандл заменили под запущенным процессом — статус `restartRequired` вместо обновления, чтобы не откатить его), проверяет Ed25519-подпись по любому из доверенных публичных ключей, `SHA-256`, версию в архиве (совпадает с релизом и новее установленной) и `codesign`, подготавливает staging на разделе `/Applications` и перезапускается через `nohup` (с логом в `~/Library/Logs/Nukero/github-update-relaunch.log`) без `open -n` и с таймаутом ожидания PID `10с`.
  - После запуска новой версии приложение сверяет встроенный `backend.sha256` с `/usr/local/etc/nukero/backend.sha256` и при расхождении предлагает обновить системный слой через Touch ID (`install.sh --backend-only`); в dev-режиме (при настроенном локальном `sourceRepoPath` с `update.sh`) эта проверка подавляется, чтобы не вызывать ложный индикатор после локального `./update.sh`.
- **Локальное двухэтапное обновление (`update.sh`)**:
  - `update.sh --check` выполняет `git fetch` с таймаутом `5с` (`GIT_TERMINAL_PROMPT=0`, bash-watchdog) и сравнивает `backend.sha256`, `frontend.sha256` и наличие нативных бинарников (`/usr/local/bin/nukero`, `nukero-netwatch`, `nukero-probe`, `nukero-gid890-exec`).
  - Сборка `.app` идёт от обычного пользователя в `/tmp`, `strip -x` на release Swift-бинарниках, `frontend.sha256`, `Resources/backend/` (`libexec/nukero-{exec,gid890-exec,netwatch,cli,probe,awg}`, кастомный минимальный `third_party/sing-box` по [ADR 0006](docs/adr/0006-custom-singbox-build.md) и `third_party/xray`) и `xattr -cr` выполняются **до** `codesign --force --deep --sign -`. Единый `backend.sha256` хеширует исходники всех Swift-таргетов бэкенда, C-утилит, Go-движка (без `*_test.go`) и скриптов закрепления версий.
  - Elevation через Touch ID (`osascript`) вызывается только при изменении бэкенда (`install.sh --backend-only`), при этом `install.sh` и `uninstall.sh` определяют `TARGET_USER` через `SUDO_USER` → `stat -f '%Su' /dev/console` → `id -un`.

### 6.2. Структура `app/NukeroApp`
```
app/NukeroApp/
├── Package.swift
├── build_app.sh
├── Resources/
│   ├── AppIcon.icns
│   └── Info.plist
├── Sources/
│   ├── CZlib/                       # Системная обёртка над libz для декодирования ключей Amnezia `vpn://`
│   ├── NukeroSchema/              # Единые Codable-модели, JSONValue, NukeroPaths, RoutingDefaults, SecretRedactor
│   ├── CoreRuntime/                 # StateLock, AtomicFile, BoundedProcess, BoundedStdin, LogRotation, DesiredState, Launchctl
│   ├── SysNetCore/                  # SystemDNS (networksetup), PFEgress (nukero/egress), PFControl, SysNetCLI
│   ├── BypassProbeCore/             # Клиент GID 890 (nukero-gid890-exec + nukero-probe), RFC 1035, IDNA, TCP RTT, MDNSCodec
│   ├── StateCore/                   # PauseStateStore, DaemonStatusReader, UpstreamEngineRegistry, RelayEndpointResolver, IPProbes, NetworkConflicts
│   ├── NetWatchCore/                # Чистые решения без I/O: NetWatchScheduler, NetWatchRecovery, FailoverMonitor, NetWatchFailover, PauseWatcher
│   ├── RoutingCore/                 # DomainRules, SingBoxBuilder, Explain, `rules apply`
│   ├── LanCore/                     # LanAllowStore (RFC1918), LanDiscovery (ARP/OUI/TCP/mDNS)
│   ├── ServerCore/                  # Парсеры URI/AWG/`vpn://`, XrayConfigBuilder, AWGConfigBuilder, ServerStore, ServerActivator, ServerCommands
│   ├── LifecycleCore/               # LifecycleController (`on`, `off`, `pause`, `resume-if-expired`, `dns-sync`)
│   ├── SandboxCore/                 # SandboxRunner (`run`, `shell`, `watch`), SandboxProxy
│   ├── DiagnosticsCore/             # StatusReporter, LogTailer, AuditRunner, AuditProbe (16-точечный аудит)
│   ├── NukeroCLI/                 # Нативный CLI `/usr/local/bin/nukero`
│   ├── NukeroProbe/               # Обходной воркер `GID 890` `/usr/local/libexec/nukero-probe`
│   ├── NukeroNetWatch/            # Headless LaunchDaemon: SCDynamicStore + IOKit + прямые вызовы LifecycleCore/ServerCore (ADR 0003)
│   └── NukeroApp/                 # SwiftUI GUI (зависит ТОЛЬКО от NukeroSchema; транспорт PrivilegedBackendTransport — ADR 0004)
│       ├── App/
│       │   ├── AppDelegate.swift        # signal(SIGPIPE, SIG_IGN), background MenuBar policy
│       │   └── NukeroApp.swift        # MenuBarExtra (условный TimelineView паузы) & Control Center window
│       ├── Models/
│       │   ├── AuditModels.swift        # AuditStatus (.pass/.degraded/.unknown/.fail), AuditReport
│       │   ├── DiagnosticsModels.swift  # DiagnosticsLogsSnapshot
│       │   ├── LanAllowModels.swift     # LanHostEntry, LanAllowStatus, LanDiscoveredDevice, LanDiscoverResponse, LanAllowValidator
│       │   ├── NavigationSection.swift  # Разделы сайдбара (название, SF Symbol)
│       │   ├── RulesModels.swift
│       │   ├── ServerModels.swift       # VlessPreviewParser, ServerImportFormat (vless/vpn/.conf/JSON), AmneziaWGConfPreview, ServerPingResult
│       │   ├── StatusModels.swift       # ProtectionState (+ .tunnelRecovering), SystemStatus (+ pauseUntil, netwatchActive, conflict fields, upstream: UpstreamEngineStatus, failover: FailoverStatus)
│       │   ├── TrafficAggregator.swift  # TrafficFilterRoute, GroupedTrafficEntry, TrafficAggregator
│       │   └── TrafficModels.swift      # ClashConnection (+ ruleDisplay/dnsDisplay/chainsDisplay), ByteFormatter
│       ├── Services/
│       │   ├── AppDiscoveryService.swift
│       │   ├── BrowserLauncherService.swift # Поиск Chromium-браузеров (синхронизирован с nukero-browser) и detached запуск
│       │   ├── CLIExecutor.swift        # stdinData + конкурентный Pipe + немедленный возврат при timeout
│       │   ├── GitHubReleaseUpdater.swift # Ed25519 + SHA-256 + ETag + backend.sha256 sync + nohup relaunch
│       │   ├── LaunchAtLoginManager.swift # Единый LaunchAgent ~/Library/LaunchAgents/com.nukero.app.plist
│       │   ├── LocalRepoUpdater.swift   # Запуск локального update.sh / --check
│       │   ├── ResumableDownloader.swift # Загрузка релиза: сторож 15 с без байтов → докачка по Range, до 6 попыток
│       │   ├── TrafficMonitorService.swift # WebSocket /connections & /traffic + connectionsVersion
│       │   └── NukeroService.swift    # CLI wrapper, локальные конфиги/интерфейсы, reusable URLSession 204 probe
│       ├── Resources/
│       │   ├── Localizable.xcstrings    # String Catalog: ключи — русский текст, переводы en и zh-Hans; копируется как есть (.copy), читает L10n
│       │   └── sakuga_toggle_frames.webp # 43 кадра спрайта SakugaToggle
│       ├── Utilities/
│       │   ├── AppRelauncher.swift      # Перезапуск приложения после смены языка (ждёт выхода, затем open)
│       │   ├── L10n.swift               # Язык интерфейса (системный или выбранный, читается при запуске) и L("ключ %@", …)
│       │   └── VGFormatters.swift       # Форматтеры PID/протоколов/байтов/времени/таймеров и ANSI-подсветка логов
│       ├── ViewModels/
│       │   ├── DiagnosticsController.swift    # Аудит, загрузка логов, генерация/копирование Markdown-отчёта
│       │   ├── LanAllowController.swift       # Опциональный GID 888 LAN allowlist + Wi-Fi discoverDevices()
│       │   ├── PauseSessionController.swift   # Captive Portal пауза, таймер и NSWorkspace willSleep/didWake
│       │   ├── RulesStore.swift               # Правила приложений/доменов, валидация, 1-click upsert
│       │   ├── ServerFailoverController.swift # Профили серверов, GID 890 ping, индикатор туннеля; настройка и состояние автопереключения netwatch
│       │   ├── NukeroViewModel.swift        # Главный фасад: хранимое состояние, сборка контроллеров, тосты
│       │   ├── NukeroViewModel+StatusPolling.swift   # Опрос статуса по видимости UI, NWPathMonitor, utun99, stateEpoch
│       │   ├── NukeroViewModel+Power.swift           # Двухфазное включение/выключение защиты
│       │   ├── NukeroViewModel+AppUpdate.swift       # Обновление из локального репозитория (sourceRepoPath)
│       │   ├── NukeroViewModel+SystemIntegration.swift # Браузер GID 888 и автозапуск через LaunchAgent
│       │   └── NukeroViewModel+DomainForwarding.swift  # Проброс состояния и действий доменных контроллеров
│       └── Views/
│           ├── Apps/ (AppPickerSheet.swift, AppsManagementView.swift, LanAllowSectionCard.swift — стабильный Binding по id + AppIconCache + LAN allowlist & Wi-Fi discovery)
│           ├── Common/ (DesignTokens.swift [VGPrimitives, VGTokens, VGComponentTokens], DesignSystem.swift [VGCard, VGLoadingStateView, VGErrorBanner, VGIconButtonStyle, VGSurfaceButtonStyle, AppIconCache], ToastView.swift)
│           ├── Dashboard/ (DashboardView.swift — статус изоляции (+ NetWatch), баннеры конфликтов (Happ/VPN/Proxy/FakeIP DNS) + --force; BackendSetupCard.swift — установка/обновление системных компонентов через Touch ID)
│           ├── Diagnostics/DiagnosticsView.swift # 16-точечный 4-статусный аудит + Darwin.getgroups GID 888 + логи + ViewThatFits
│           ├── MenuBar/ (MenuBarExtraView.swift — компактный поповер 316 pt; MenuBarShieldIcon.swift — кастомный 18×18 Kiri-Shield рендерер и MenuBarShieldLabel для 4 состояний)
│           ├── Sakuga/ (SakugaTheme.swift, SakugaControls.swift [SakugaButton, SakugaToggle, SakugaCompactToggle, SakugaCheckbox, SakugaTabs, SakugaProgress, SakugaCompactSpinner], SakugaFXEngine.swift, SakugaSpring.swift, SakugaStageOverlay.swift, SakugaToggleSprites.swift, SakugaWords.swift, SakugaSidebarItem.swift, SakugaWindowChromeAccessor.swift)
│           ├── Server/ServerConfigView.swift     # Единый список серверов (коды стран, без эмодзи), AddServerSheet, ReplaceServerConfigSheet, GID 890 Ping, Auto-Failover
│           ├── Server/ServerConfigInputField.swift # Одно поле импорта: вставка, «Выбрать файл…», drag-and-drop, локальное распознавание формата
│           ├── Traffic/ (TrafficMonitorView.swift, TrafficConnectionRows.swift, TrafficInspectorSheet.swift, TrafficRouteControls.swift)
│           ├── Update/ (AppUpdateSheetView.swift — компоновка листа; GitHubReleaseCard.swift, LocalRepoUpdateViews.swift, BackendSyncBanner.swift, UpdateSheetFooter.swift; UpdateStatusPresentation.swift — чистое сопоставление статус → иконка/тон/текст, UpdateStatusLine.swift)
│           ├── Websites/WebsitesManagementView.swift # Стабильный Binding по id + адаптивный LazyVGrid пресетов
│           └── MainContainerView.swift           # Бесшовный hiddenTitleBar + Sakuga-сайдбар + SakugaStageContainer + ReduceMotion
└── Tests/
    ├── NetWatchCoreTests/ (NetWatchCoreTests.swift, FailoverTests.swift — решения netwatch и автопереключение на виртуальных часах)
    ├── SysNetCoreTests/SysNetCoreTests.swift # Разбор networksetup, правило egress (реальный pfctl -n), CLI-контракт
    └── NukeroAppTests/
        ├── BackendSyncDecisionTests.swift        # Когда предлагать компоненты из приложения (с локальным репозиторием и без)
        ├── LocalizationTests.swift              # Каталог полон (en, zh-Hans, совпадают %@), русский текст только через L()
        ├── UpdateStatusPresentationTests.swift   # Статусы листа обновления (GitHub Releases, локальный репозиторий)
        └── NukeroAppTests.swift                # Unit-тесты (AuditStatus, LanAllowValidator, TrafficAggregator, DomainControllers, SakugaSpring, MenuBarShieldIcon, Ed25519, WCAG)
```

---

## 7. Карта системных путей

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
| Профили серверов | `/usr/local/etc/nukero/servers.json` | `root:wheel 600` | Хранилище профилей серверов (VLESS, Trojan, VMess, Shadowsocks, WireGuard, AmneziaWG) |
| Метаданные сервера | `/usr/local/etc/nukero/active_server.json` | `root:wheel 644` | Не-секретное имя/ID/хост и `engine` (`xray`/`awg`) |
| Бэкап системного DNS | `/usr/local/etc/nukero/dns_backup.json` | `root:wheel 644` | Исходные DNS до `nukero on` |
| Динамические правила | `/usr/local/etc/nukero/rules.json` | `root:wheel 644` | Правила приложений/доменов |
| Конфиг LAN allowlist | `/usr/local/etc/nukero/lan_allow.json` | `root:wheel 644` | Опциональный список RFC1918 хостов для `GID 888` |
| Таблица PF для `GID 888` | `/usr/local/etc/nukero/gid888_lan_allow.txt` | `root:wheel 644` | Runtime IP-список для `pfctl` и `nukero-exec` (0 Б при выкл.) |
| Хеш бэкенда | `/usr/local/etc/nukero/backend.sha256` | `root:wheel 644` | Эталон для `update.sh` и `GitHubReleaseUpdater` |
| Хеш Xray | `/usr/local/etc/nukero/xray.sha256` | `root:wheel 644` | Создаётся, только когда `install.sh` нашёл источник `xray` (`third_party/` или Homebrew). Эталон исходного бинарника `xray` для обновления `/usr/local/libexec/nukero-xray` |
| Хеш AmneziaWG | `/usr/local/etc/nukero/awg.sha256` | `root:wheel 644` | Эталон установленного `nukero-awg` для обновления из бандла |
| Настройка автопереключения | `/var/db/nukero/failover.json` | `root:wheel 644` | `{"enabled": bool, "failback": bool, "generation": int, "order": [id] | null, "excluded": [id]}`; нет файла или ключа — включено, порядок автоматический (`nukero failover on\|off`, `nukero failover failback on\|off`) |
| Состояние автопереключения | `/var/run/nukero/failover_state.json` | `root:wheel 644` | Фаза, последняя проба и переключение от `nukero-netwatch`; без секретов |
| Блокировка мутаций | `/var/run/nukero/state.lock` | `root 644` | Межпроцессный `flock` состояния CLI |
| Токен reference-count PF | `/var/run/nukero/pf.token` | `root 600` | Токен `pfctl -E` для корректного `-X` |
| Таймер паузы Wi-Fi | `/var/run/nukero/pause_until` | `root:wheel 644` | Unix-timestamp окончания паузы |
| Токен паузы Wi-Fi | `/var/run/nukero/pause_token` | `root:wheel 644` | Защита `nukero-netwatch` от гонок с `nukero off/on` |
| Системные логи сервисов | `/var/log/nukero*.log(.1)` | `root:wheel 640`; Xray и AmneziaWG — `_nukero_proxy:nukero-proxy 660` (после ротации `640`); `.1` — не шире `640` | Логи PF, sing-box, Xray, AmneziaWG, netwatch (ротация 8 MiB -> `.1`, права задаются явно, без учёта umask). Установка удаляет `.1`, доступные всем (наследие подробного уровня логов с доменами). На уровне `warn` sing-box всё равно пишет ERROR «connection download closed» с IP назначения — поэтому логи только для root |
| Трейсбеки CLI | `/var/log/nukero-cli.log` | `root 600` | Создаётся только при сбое CLI, проходит `SecretRedactor.redact` |
| Пользовательские логи GUI | `~/Library/Logs/Nukero/*.log` | `user:staff` | Логи запуска браузера и relaunch-обновлений |
| macOS Приложение | `/Applications/Nukero.app` | `user:admin 755` | Нативное SwiftUI GUI + `frontend.sha256` |
| LaunchAgent GUI | `~/Library/LaunchAgents/com.nukero.app.plist` | `user:staff` | Единый автозапуск приложения |
