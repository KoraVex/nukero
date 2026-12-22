# ADR 0006 — Кастомная герметичная сборка `sing-box` из исходников

- Статус: принято (Фаза D)
- Дата: 2026-12-14

## Контекст

Официальный релизный бинарник `sing-box 1.14.4` для `darwin/arm64` весит ≈84 МБ, что составляет более половины всего бандла `Nukero.app` (≈137 МБ, ZIP ≈50.5 МБ). Причина такого веса — широкий набор upstream build tags (`with_gvisor`, `with_quic`, `with_dhcp`, `with_wireguard`, `with_utls`, `with_acme`, `with_clash_api`, `with_tailscale`, `with_ccm`, `with_ocm`, `with_cloudflared`, `with_naive_outbound` / cronet, `with_usbip`, `with_openvpn`, `with_openconnect`).

Nukero использует `sing-box` исключительно как локальный TUN-маршрутизатор (`utun99`):
- **Inbound:** `tun` (`stack: gvisor`, `auto_route`, `strict_route`, `route_exclude_address`).
- **Outbounds:** `socks` (`xray-upstream` → `127.0.0.1:18088`), `direct`, а также route-действия `reject`, `sniff`, `hijack-dns`.
- **DNS:** `type: https` (DoH для `1.1.1.1` через `xray-upstream` и `77.88.8.8` напрямую), стандартный TLS (без uTLS и без `h3`/`quic`).
- **Experimental:** `clash_api` (`127.0.0.1:9090`, HTTP + WebSocket для монитора трафика).

## Решение

1. **Минимальный набор build tags:**
   `with_gvisor,with_clash_api,badlinkname,tfogo_checklinkname0`
   и `-ldflags="-checklinkname=0 -s -w -buildid= -X github.com/sagernet/sing-box/constant.Version=${SINGBOX_VERSION}"`.
   - `with_utls` не требуется (uTLS нужен только для TLS-outbound’ов прокси; DoH использует стандартный `crypto/tls`).
   - `with_quic` не требуется, пока DNS не использует `h3`/`quic`.
2. **Герметичная воспроизводимая сборка (`nukero_build_singbox` в `scripts/backend-common.sh`):**
   - Используется тот же закреплённый Go-тулчейн из `scripts/fetch-build-tools.sh`, что и для `nukero-awg`.
   - Исходники загружаются через `go mod download github.com/sagernet/sing-box@v${SINGBOX_VERSION}` с включённым `GOSUMDB="sum.golang.org"` и обязательной сверкой закреплённого `h1:`-хэша модуля (`SINGBOX_MODULE_SUM`) вместо GitHub tarball.
   - Сборка выполняется в чистом окружении `env -i` (`CGO_ENABLED=0`, `GOTOOLCHAIN=local`, `-trimpath`, `GOENV=off`, `GOWORK=off`), байт-воспроизводимо.
   - Рядом с бинарником формируются `third_party/LICENSES/sing-box.LICENSE` (GPL-3.0-or-later из скачанного модуля), `third_party/LICENSES/sing-box.THIRD_PARTY.txt` (лицензии всех слинкованных Go-модулей) и запись в `third_party/VERSIONS` с версией, `h1:`-хэшем, URL исходников и точными build tags.
3. **Разделение ролей скриптов:**
   - `scripts/fetch-third-party.sh` проверяет Xray и списки доменов, вызывает `nukero_build_singbox` из `scripts/backend-common.sh`, затем `scripts/build-geoip-ru.sh`. `nukero_ensure_third_party_dir` выбирает подготовленный каталог или кеш и запускает подготовку при необходимости.
4. **Контракт в `RoutingCoreTests`:**
   - Тест проверяет, что `SingBoxBuilder.buildConfig` порождает только разрешённые типы (`tun`/`gvisor`, `socks`/`direct`, DNS `https`/`tls`/`local`, `clash_api`) и никогда не использует типы, требующие отключённых тегов (`wireguard`, `tailscale`, `naive`, `quic`/`h3`, `utls`, `acme`, `dhcp`, `openvpn`, `openconnect`).

## Последствия

- Цель минимального набора тегов — уменьшить размер приложения и ZIP. Размер зависит от версии и состава выпуска.
- Устраняется зависимость от prebuilt-тарбола `sing-box` (cgo/cronet) и уменьшается поверхность атаки бинарника.
- Если новая функция требует дополнительных тегов, пересмотреть `SINGBOX_BUILD_TAGS` в `scripts/fetch-third-party.sh` и контракт в `RoutingCoreTests`.
