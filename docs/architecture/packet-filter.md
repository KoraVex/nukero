# Спецификация пакетного фильтра XNU PF

## Основной анкор `/etc/pf.anchors/nukero`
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

## Динамический sub-anchor `nukero/egress` (`/usr/local/etc/nukero/pf.egress.conf`)
```pf
pass out quick proto { tcp, udp } from any to { <ip1>, <ip2> } port <port> group 889 keep state (if-bound)
# Hysteria 2 с port hopping (ADR 0008): только UDP, диапазон (ширина ≤ 10 000) + порт набора вне диапазона
pass out quick proto udp from any to { <ip1> } port <start>:<end> group 889 keep state (if-bound)
pass out quick proto udp from any to { <ip1> } port <port> group 889 keep state (if-bound)
```
Правило собирает `PFEgress.rule()` (`SysNetCore`); синтаксис обеих форм проверяется реальным `pfctl -n` (`SysNetCoreTests`, `tests/test_pf_syntax.py`). Диапазон берётся из `portRange` профиля: `mport=start-end` или многопортовая запись адреса `host:20000-30000` / `host:443,20000-30000` (`Hysteria2URIParser.splitMultiPortAuthority`; два диапазона или конфликт с `mport` — явная ошибка).
Загружается через `pfctl -a nukero/egress -f /usr/local/etc/nukero/pf.egress.conf` при старте в [nukero-pf-boot.sh](../../src/pf/nukero-pf-boot.sh), при переключении серверов и при `nukero server sync-pf`. При старте `nukero-pf-boot.sh` также синхронизирует таблицу `<gid888_lan_allow>` из `/usr/local/etc/nukero/gid888_lan_allow.txt` (`-T replace` или `-T flush`, если файл пустой/отсутствует, а также `-T flush` в режиме `captive`). При выключении (`off`/`flush`/`stop`) анкоры `nukero/egress` и `nukero` сбрасываются строго **до** снятия PF-токена `pfctl -X` и удаления `/var/run/nukero/pf.token`; при включении существующий токен переиспользуется только при `Status: Enabled` в `pfctl -s info`.

При установке и удалении скрипт меняет только собственный блок между `# BEGIN Nukero managed anchor` и `# END Nukero managed anchor` либо точно распознанный прежний блок. Изменение проходит под блокировкой PF с проверкой синтаксиса и загруженных правил. При ошибке чужая параллельная правка сохраняется.

## Самовосстановление kill-switch (`nukero-netwatch`)
PF может снять не только Nukero: `pfctl -d`, другая программа, перезагрузившая `/etc/pf.conf` без строки якоря, или сброс анкора. Самовосстановление якоря в `/etc/pf.conf` в `nukero-pf-boot.sh` работает только при загрузке, поэтому во время работы за kill-switch следит `KillSwitchGuard` (`NetWatchCore`) в `nukero-netwatch`:
- Раз в 15 с (первая проверка через 15 с после старта, когда `com.nukero.pf` уже отработал), только при `desired_state == on` и без файлов паузы. Проверка только читает: `PFControl.killSwitchHealth` — `Status: Enabled`, строка `anchor "nukero"` в загруженном основном наборе (`pfctl -sr`, а не текст `/etc/pf.conf`) и `block return out quick all` в анкоре `nukero`. Если `pfctl` не ответил, состояние неизвестно и ничего не меняется.
- При снятом kill-switch `LifecycleController.ensureKillSwitchArmed` под `StateLock` заново проверяет `desired_state` (строго `on`, отсутствующий файл — не желание) и паузу, чтобы не отменить одновременный `nukero off`, затем запускает `nukero-pf-boot.sh on --no-dns-sync` (порядок блокировок: состояние → PF), сбрасывает прямые состояния физических интерфейсов (`killNonTunnelPFStates`, как в `nukero on`) и проверяет результат.
- Пишет в `nukero-netwatch.log` строки `Kill-switch:`; уведомление о перевзводе — не чаще раза в 10 минут, о неудаче — один раз за серию; повторы после неудачи — через 15, 30, 60, 120, 300 с.
- Отключить защиту можно только через `nukero off` (или приложение): ручной `pfctl -d` при `desired_state == on` netwatch отменит в течение 15 с.

## Обходные проверки через `GID 890 + IP_BOUND_IF = 25`
При включённом `utun99` обычный трафик уходит в туннель до проверки PF. Чтобы измерить реальную задержку серверов (`server ping --json`) или напрямую отрезолвить домен релея (`server sync-pf`, `server activate`, `on`), `BypassProbeClient` запускает через трамплин `nukero-gid890-exec` не-привилегированный Swift-воркер `nukero-probe` (`setgroups([890])` → `setgid(890)` → `setuid(nobody)`), который привязывает сокеты к физическому интерфейсу (из `netstat -rn -f inet`, исключая `utun*`/`lo*`/`awdl*`) через `setsockopt(IPPROTO_IP, 25, ...)` и завершается по жёсткому таймауту `BoundedProcess` (`killpg(SIGKILL)` + `waitpid`).
- `server ping --json` для Xray-серверов выполняет сквозной HTTPS URL-test (`https://www.gstatic.com/generate_204`, принимается только `204`) по схеме unified delay: холодный запрос доказывает весь путь (при таймауте — одна повторная попытка в новом соединении), а задержкой считается второй запрос по тому же keep-alive соединению — один RTT через туннель, сопоставимый с RTT хендшейка AmneziaWG (холодная цифра — только если второй запрос не ответил); активный запущенный Xray проверяется напрямую через `127.0.0.1:18089`, а остальные Xray-серверы (включая 2-hop цепочки `relayServerId`; outbounds цепочки берутся из `XrayConfigBuilder.buildChainedConfig`, то есть в точности в той форме и с теми масками, что у демона) — параллельно батчами по 16 в одном эфемерном `nukero-xray run -c stdin:` (`XrayURLProber`, ноль секретов на диске, подмена `address` на `resolvedIps` с сохранением TLS SNI и `streamSettings.sockopt.interface` на физический интерфейс). AmneziaWG-серверы проверяются через `nukero-awg probe` (активный — из `status.json`, см. §4.4).
- `server sync-pf` отправляет прямой RFC 1035 UDP A-запрос на `1.1.1.1:53` / `8.8.8.8:53`, обновляет `pf.egress.conf`, а при смене IP релея обновляет `servers.json`, `active_server.json`, `route_exclude_address` в `sing-box.json` и перезапускает `sing-box`.
- `ServerActivator.activate()` резолвит домен напрямую через `nukero-probe`, при выключенном VPN лишь сохраняет конфиги без `launchctl kickstart`, а при включённом VPN проверяет слушатели `18088`/`18089` и `utun99`, выполняя полный откат конфигов, `nukero/egress` и перезапуск демонов при сбое.
