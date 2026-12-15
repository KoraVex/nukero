# ADR 0007 — Локальные rule-sets (`.srs`) в бандле релиза

- Статус: принято (`v1.3.0-alpha`)
- Дата: 2026-12-15

## Контекст

Список из 30 встроенных российских доменов (`RoutingDefaults.ruDomains`) не покрывает длинный хвост локальных сайтов и IP-диапазонов РФ, а пользователям также нужна опциональная блокировка рекламы (`category-ads-all`). При этом онлайн-обновление rule-sets из сети расширило бы поверхность атаки (сетевые запросы, парсинг недоверенных бинарных файлов, новые команды `sudoers`, необходимость LKG-отката).

## Решение

1. **Только в бандле релиза (без онлайн-обновлений):**
   - Бинарные rule-sets `.srs` (совместимые с `sing-box 1.14.4`) скачиваются и проверяются по закреплённым SHA-256 при сборке релиза скриптом `scripts/fetch-rulesets.sh`, попадают в `Resources/backend/rulesets/*.srs` (участвуют в `backend.sha256`), и доставляются пользователю исключительно внутри подписанного Ed25519 релиза.
   - `install.sh` копирует их в `/usr/local/share/vpnguard/rulesets/` (`0644 root:wheel`).
   - Источник: `SagerNet/sing-geosite` и `SagerNet/sing-geoip` (официальный формат `.srs` sing-box, лицензия MIT/GPL-3.0, совместимая с поставкой рядом с `sing-box` GPL-3.0) — файлы `geosite-ru.srs`, `geoip-ru.srs`, `geosite-category-ads-all.srs`.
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
