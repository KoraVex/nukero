# Спецификация пакетного фильтра XNU PF

## Основной анкор `/etc/pf.anchors/nukero`

Точный порядок задают [основной профиль](../../src/pf/nukero.pf.conf) и [профиль авторизации Wi-Fi](../../src/pf/nukero-captive.pf.conf). В основном профиле специальные ограничения групп стоят перед общими разрешениями.

| Порядок | Исходящий трафик |
|---|---|
| GID 888 | TCP к локальным портам 10808/10809 закрыт. Разрешены локальные TCP/UDP и доступ к IPv4 из `gid888_lan_allow` по TCP/UDP/ICMP с запретом TCP/UDP 53 и 853. Остальное блокируется. |
| GID 889 | Локальные ответы с TCP 18088/18089 и UDP 18088. Затем блокировка прочего loopback, `anchor "egress" out all group 889` и запрет оставшегося трафика группы. |
| GID 890 | Разрешены IPv4 TCP/UDP. Точные назначения для обходных проверок ограничивает код. |
| Общие разрешения | `lo0` и `utun99`. Для IPv4 есть исключения DHCP, multicast и broadcast. На других интерфейсах локальный обмен требует, чтобы оба адреса входили в `lan_networks`. Ранее закрываются TCP/UDP 53 и 853 к LAN. |
| IPv6 и остаток | Локальный ICMPv6 и mDNS в пределах правил профиля. TCP/UDP внутри `fe80::/10` или внутри `fd00::/8` с запретом 53/853. Прочий исходящий IPv6 и оставшийся исходящий трафик блокируются. |

При паузе для GID 888 остаётся локальный TCP/UDP. Остальной выход этой группы и выход GID 889/890 блокируются. Прочие приложения получают прямой выход.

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
При внешнем отключении PF, выгрузке основного правила или очистке якоря [NetWatch](netwatch.md) может обнаружить и исправить потерю защиты.
- `PFControl.killSwitchHealth` проверяет `Status: Enabled`, ссылку на `nukero` в загруженных правилах и завершающее `block return out quick all` в якоре. Если прочитать состояние не удалось, результат неизвестен и автоматическое восстановление не запускается.
- При снятом kill-switch `LifecycleController.ensureKillSwitchArmed` под `StateLock` заново проверяет `desired_state` (строго `on`, отсутствующий файл — не желание) и паузу, чтобы не отменить одновременный `nukero off`, затем запускает `nukero-pf-boot.sh on --no-dns-sync` (порядок блокировок: состояние → PF), сбрасывает прямые состояния физических интерфейсов (`killNonTunnelPFStates`, как в `nukero on`) и проверяет результат.
- Пишет в `nukero-netwatch.log` строки `Kill-switch:`; уведомление о перевзводе — не чаще раза в 10 минут, о неудаче — один раз за серию; повторы после неудачи — через 15, 30, 60, 120, 300 с.
- Между внешним снятием фильтра и восстановлением возможен прямой выход. Период таймера не гарантирует срок восстановления. Для штатного выключения используйте `sudo nukero off` или приложение.

## Обходные проверки через `GID 890 + IP_BOUND_IF = 25`
При включённом `utun99` обычный трафик уходит в туннель до проверки PF. Чтобы измерить реальную задержку серверов (`server ping --json`) или напрямую отрезолвить домен релея (`server sync-pf`, `server activate`, `on`), `BypassProbeClient` запускает через трамплин `nukero-gid890-exec` непривилегированный Swift-воркер `nukero-probe` (`setgroups([890])` → `setregid(890, 890)` → `setreuid(nobody, nobody)`), который привязывает сокеты к физическому интерфейсу (из `netstat -rn -f inet`, исключая `utun*`/`lo*`/`awdl*`) через `setsockopt(IPPROTO_IP, 25, ...)` и завершается по жёсткому таймауту `BoundedProcess` (`killpg(SIGKILL)` + `waitpid`).
- `server ping` для Xray принимает только HTTP 204 от выбранного HTTPS-адреса Google или Cloudflare. На холодный запрос отводится 5–15 с, на повторный в открытом соединении — 2,5 с. При успехе второго используется его задержка. Работающий активный Xray проверяется через `127.0.0.1:18089`, прочие — через временный Xray с конфигурацией на stdin и привязкой к интерфейсу. Для цепочки из двух серверов внешний адрес определяется входным релеем. Особенности AWG описаны в [разделе о движках](routing-and-dns.md).
- `server sync-pf` отправляет прямой RFC 1035 UDP A-запрос на `1.1.1.1:53` / `8.8.8.8:53`, обновляет `pf.egress.conf`, а при смене IP релея обновляет `servers.json`, `active_server.json`, `route_exclude_address` в `sing-box.json` и перезапускает `sing-box`.
- `ServerActivator.activate()` резолвит домен напрямую через `nukero-probe`, при выключенном VPN или действующей паузе сохраняет конфиги без `launchctl kickstart`, а при включённом VPN проверяет слушатели `18088`/`18089` и `utun99`, при сбое запускает откат конфигураций, `nukero/egress` и служб. Результат `recovering` означает, что полное восстановление пока не подтверждено.
