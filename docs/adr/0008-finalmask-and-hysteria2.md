# ADR 0008 — Anti-DPI (`finalmask`) и Hysteria 2 в Xray 26.11.9

- Статус: принято (`v1.3.0`)
- Дата: 2026-12-15

## Контекст

1. В Xray 26.11.9 устарел механизм `fragment`/`noises` внутри `freedom`-outbound (`This feature "fragment" in Freedom is deprecated... migrated to "streamSettings.finalmask.tcp"`). Ослаблять инвариант «в `xray.json` нет `freedom`/`direct`» не требуется.
2. Xray 26.11.9 нативно поддерживает Hysteria 2 (`protocol: "hysteria"` + `streamSettings.network: "hysteria"`), обфускацию Salamander (`finalmask.udp[].type = "salamander"`) и port hopping (`finalmask.udp[].type = "udphop"`). Отдельный движок `nukero-hy2` и тег `with_quic` в `sing-box` не нужны.

## Подтверждённая схема Xray 26.11.9 (Шаг 0 — live spike)

Проверено позитивными и негативными тестами против `/usr/local/libexec/nukero-xray run -test -c stdin:`:

1. **TCP TLS Fragment (`streamSettings.finalmask.tcp`):**
   ```json
   "finalmask": {
     "tcp": [
       {
         "type": "fragment",
         "settings": {
           "packets": "tlshello",
           "length": "100-200",
           "interval": "10-20"
         }
       }
     ]
   }
   ```
   - `length` и `interval` валидируются Xray как `Int32Range` (`"N"` или `"N-M"`).
   - Для REALITY фрагментация не нужна и может мешать рукопожатию (UI показывает предупреждение).
   - В 2-hop цепочке `finalmask` размещается на `relay-entry`.

2. **UDP Noise (`streamSettings.finalmask.udp`):**
   ```json
   "finalmask": {
     "udp": [
       {
         "type": "noise",
         "settings": {
           "reset": 0,
           "noise": [{ "rand": "10-20", "delay": "10-16" }]
         }
       }
     ]
   }
   ```

3. **Hysteria 2 + Salamander + Port Hopping (`udphop`):**
   - Outbound: `"protocol": "hysteria"`, `"settings": { "version": 2, "address": "<host>", "port": <port> }`.
   - Transport: `"network": "hysteria"`, `"hysteriaSettings": { "version": 2, "auth": "<auth>" }`, `"security": "tls"`, `"tlsSettings": { "serverName": "<sni>" }` (+ `"pinnedPeerCertSha256"` из `pinSHA256=`; `allowInsecure` в Xray 26.11.9 удалён, `insecure=1` без пина проверку не отключает — см. `TLSVerification`, [нормализация `xray.json`](../architecture/routing-and-dns.md#нормализация-xrayjson-для-демона)).
   - Salamander: `finalmask.udp` элемент `{"type": "salamander", "settings": {"password": "<obfs-password>"}}`.
   - Port hopping (`mport=start-end`): `finalmask.udp` элемент `{"type": "udphop", "settings": {"mode": "intervalremote", "interval": "15-30", "remotePorts": "<start>-<end>"}}`.
   - Hysteria 2 как exit-узел в 2-hop за TCP-релеем не поддерживается в первой версии (явная ошибка в `buildChainedConfig`).

4. **PF `nukero/egress` для Hysteria 2 с port hopping:**
   - При наличии `portRange` у активного Hy2-сервера `PFEgress` генерирует UDP-правило диапазона:
     `pass out quick proto udp from any to { <relay IPs> } port <start>:<end> group 889 keep state (if-bound)`
   - Жёсткая валидация: `1 <= start < end <= 65535`, ширина диапазона `end - start <= 10000` портов, IP-адреса всегда запиннены.

## Дополнение v1.4.2 — пользовательские маски, многопортовый адрес, 2-hop

5. **Где разрешён `finalmask`:** только в `streamSettings` proxy-outbound (или `relay-entry` в цепочке). Пишут его ровно четыре модуля: `ShareLink` (`fragment=`), `Hysteria2URIParser`, `XrayConfigBuilder` (цепочка) и `AntiDPI` (выбор пользователя) — контрактный тест `testFinalmaskIsOnlyWrittenByAllowedModules`.
6. **Применимость по транспорту:** TLS Fragment — только TCP-транспорты (`tcp`/`ws`/`grpc`/`xhttp`/`httpupgrade`); UDP Noise — только UDP (Hysteria 2). Xray 26.11.9 молча принимает `noise` и на TCP-outbound, где он бессмыслен, поэтому проверка — наша (`AntiDPI.validatedOverride`), а не Xray. Порядок `finalmask.udp`: `salamander` → `noise` → `udphop` (шум — содержимое до первого пакета, `udphop` — уровень сокета); `xray run -test` такую схему принимает.
7. **Хранение выбора:** override `antiDpi` (`{"tlsFragment": {...}|null, "udpNoise": {...}|null}`) в профиле; отсутствующий ключ — «как прислал провайдер». При обновлении подписки override заново накладывается на новый `xrayConfig`; если транспорт сменился и маска больше не подходит, побеждает конфиг провайдера.
8. **2-hop:** handshake exit-узла идёт внутри туннеля релея, цензор его не видит — маски exit снимаются; TLS Fragment exit переносится на `relay-entry`, если у релея нет своих масок и он не Hysteria 2.
9. **Многопортовый адрес Hysteria 2:** `host:20000-30000` → порт набора `20000`, диапазон `20000-30000`; `host:443,20000-30000` → порт `443` + диапазон. Больше одного диапазона или одиночного порта, а также расхождение с `mport=` — явная ошибка (PF закрепляет один диапазон).
10. **Предпроверка связи перед сохранением маски.** `xray run -test` проверяет только схему, поэтому включение или смена маски (`server update --stdin` `{"id","antiDpi"[,"force"]}`) сначала URL-тестирует кандидата и текущий профиль одним пакетом через GID 890 worker — в той форме, в какой их запустит демон (`extractProbeOutbounds` строится из `buildChainedConfig`). Решение (`antiDPIPreflightVerdict`): кандидат проходит → применить; кандидат не проходит, текущий проходит → отказ; оба не проходят → `status: "unverified"`, ничего не сохранено, применить можно только явным `force: true`. Проверка идёт вне `StateLock`; под замком изменение применяется, только если конфиг сервера и его релея не изменился за время проверки. Отключение маски не проверяется — путь назад всегда открыт.
11. **Шум и salamander совместимы:** сквозной тест на Xray 26.11.9 — клиент с `noise` (до или после `salamander`) подключается к серверу, у которого только `salamander`; шумовые пакеты сервер отбрасывает как неразборчивые.

## Последствия

- Инвариант «ноль `freedom`/`direct` в `xray.json`» полностью сохранён.
- Единый источник истины для PF `nukero/egress`, `active_server.json` и `server sync-pf` — `RelayEndpointResolver`.
