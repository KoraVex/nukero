# ADR 0007 — Локальные rule-sets (`.srs`) в бандле релиза

- Статус: принято (`v1.3.0-alpha`)
- Дата: 2026-12-15

## Контекст

Список из 30 встроенных российских доменов (`RoutingDefaults.ruDomains`) не покрывает длинный хвост локальных сайтов и IP-диапазонов РФ, а пользователям также нужна опциональная блокировка рекламы (`category-ads-all`). При этом онлайн-обновление rule-sets из сети расширило бы поверхность атаки (сетевые запросы, парсинг недоверенных бинарных файлов, новые команды `sudoers`, необходимость LKG-отката).

## Решение

1. **Только в бандле релиза (без онлайн-обновлений):**
   - Бинарные rule-sets `.srs` (совместимые с `sing-box 1.14.4`, проверено реальным `sing-box check`) скачивает `scripts/fetch-third-party.sh` вместе с `sing-box` и Xray: URL закреплён на неизменяемый коммит ветки `rule-set` (`GEOSITE_COMMIT`, `GEOIP_COMMIT`), каждый файл сверяется с закреплённым SHA-256. Файлы лежат в `third_party/rulesets/` бандла; смена закрепления меняет `fetch-third-party.sh`, а значит и `backend.sha256`, поэтому обновление доходит до пользователей только подписанным Ed25519 релизом.
   - `install.sh` копирует их в `/usr/local/share/vpnguard/rulesets/` (`0644 root:wheel`) только если вся цепочка `/usr/local/share` принадлежит root и не доступна на запись группе/всем; иначе файлы пропускаются и действует встроенный список. `RulesetStore` дополнительно отвергает симлинки и файлы с правами записи для группы/всех.
   - Источник: `SagerNet/sing-geosite` (`geosite-category-ru` → `geosite-ru.srs`, `geosite-category-ads-all.srs`; данные `v2fly/domain-list-community`, MIT) и `SagerNet/sing-geoip` (`geoip-ru.srs`; данные MaxMind GeoLite2 через `Dreamacro/maxmind-geoip`, CC BY-SA 4.0 — атрибуция в `third_party/LICENSES/rulesets.NOTICE.txt`). Открытый вопрос: соответствие поставки GeoLite2-производных данных лицензии MaxMind проверяется владельцем; при сомнении `geoip-ru.srs` можно исключить, оставив `geosite-ru`.
   - `geosite-category-ru` содержит суффиксы `.ru`, `.su`, `.рф` и др.: при включённом пресете весь трафик к ним идёт напрямую. Пользовательские правила стоят выше и могут вернуть отдельные домены в туннель.
2. **Контракт `SingBoxBuilder`:**
   - В `route.rule_set` разрешается исключительно `"type": "local"`, `"format": "binary"` и пути строго внутри `/usr/local/share/vpnguard/rulesets/`. Тип `"remote"` запрещён (проверяется `RoutingCoreTests`).
   - Ссылки на `rule_set` добавляются **и в `dns.rules`, и в `route.rules`** (`geosite-ru` → `dns-direct` + `direct`, `geoip-ru` → `direct`, `geosite-category-ads-all` → `reject`).
   - Пользовательские правила доменов и IP/CIDR всегда размещаются **выше** `rule_set`.
   - Если `.srs` отсутствуют на диске, пресет `ruDirect` автоматически откатывается на встроенный `RoutingDefaults.ruDomains`.
3. **Обновление контракта ADR 0006:**
   - Кастомная сборка `sing-box` (`with_gvisor,with_clash_api`) поддерживает локальные бинарные `.srs` rule-sets и настраиваемый DoH (`type: https` с `tls.server_name`) без добавления новых build tags (`with_quic` по-прежнему не нужен).

## Последствия

- Нет новых команд в `sudoers`, нет фоновых загрузок rule-sets, нет необходимости в LKG-автооткате.
- Обновление списков доменов и IP происходит атомарно вместе с релизом VPNGuard.
