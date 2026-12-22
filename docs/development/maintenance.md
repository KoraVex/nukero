# Обслуживание Nukero

Что в Nukero устаревает само по себе и как это обновлять. Выпуск версии — в [release.md](release.md).

## Еженедельная проверка

Просмотреть [предупреждения Dependabot](https://github.com/KoraVex/nukero/security/dependabot) и [приватные отчёты об уязвимостях](https://github.com/KoraVex/nukero/security/advisories) с правами сопровождающего. Исправления безопасности Dependabot может предложить вне еженедельного расписания обновлений версий. Проверить изменения зависимостей и результаты CI до слияния.

```bash
scripts/check-updates.sh
```

Скрипт ничего не меняет. Он сравнивает закреплённые версии с последними у первоисточника. Код выхода `0` — всё актуально, `10` — что-то пора обновить, `1` — проверка не удалась (нет сети, лимит GitHub API). `--json` даёт тот же результат для автоматизации.

## Что обновлять

| Компонент | Где закреплён | Когда обновлять | Как |
|---|---|---|---|
| **sing-box** (TUN, маршрутизация) | `SINGBOX_VERSION`, `SINGBOX_MODULE_SUM` в `scripts/fetch-third-party.sh` | Исправления безопасности — сразу; остальные выпуски — со следующим релизом. Пре-релизы не берём. | Новая версия + `h1:`-хэш модуля, сверенный с `https://sum.golang.org/lookup/github.com/sagernet/sing-box@vX.Y.Z`. Прочитать changelog: изменения формата `sing-box.json` ломают генератор конфигурации. |
| **Xray-core** (VLESS, REALITY, XHTTP, Trojan, VMess, SS, Hysteria 2) | `XRAY_VERSION` + SHA-256 архива в `scripts/fetch-third-party.sh` | Так же, как sing-box. Удалённые опции (как `allowInsecure` в 26.11.9) требуют миграции профилей. | SHA-256 с официальной страницы релиза `XTLS/Xray-core`, сверить с `.dgst`. |
| **amneziawg-go** (AmneziaWG) и Go-зависимости `nukero-awg` (gVisor, `golang.org/x/*`) | `src/awg/go.mod`, `go.sum` | Dependabot открывает PR еженедельно; принимать после зелёного CI. | Смержить PR Dependabot, выполнить `go test -race`. |
| **Go** (сборка `nukero-awg`, `geoip`, sing-box; в приложение не входит) | `GO_VERSION`, `GO_SHA256` в `scripts/fetch-build-tools.sh`; `toolchain` в `src/awg/go.mod` и `src/geoip/go.mod` | Патч-версии Go с исправлениями безопасности — при следующем релизе. | SHA-256 с `go.dev/dl`. |
| **geosite-ru, реклама** (`geosite-ru.srs`, `geosite-category-ads-all.srs`) | `GEOSITE_COMMIT` + SHA-256 файлов в `scripts/fetch-third-party.sh` | Источник пересобирается почти каждый день, поэтому проверка всегда показывает «update». Обновлять раз в месяц или перед релизом. | Новый коммит ветки `rule-set` у `SagerNet/sing-geosite` и SHA-256 обоих файлов. |
| **geoip-ru** (собственная сборка из RIPE NCC, [ADR 0007](../adr/0007-bundled-rulesets.md)) | `RIR_SNAPSHOT_DATE`, `RIR_URL`, `RIR_SHA256`, `GEOIP_RU_SRS_SHA256` в `scripts/build-geoip-ru.sh` | Раз в месяц: проверка помечает снимок старше 35 дней. Адреса перераспределяются постоянно. | Взять датированный снимок `delegated-ripencc-extended-YYYYMMDD.bz2`, посчитать его SHA-256, собрать, записать SHA-256 результата. Сборка воспроизводима, поэтому второй запуск обязан дать тот же хэш. |
| **GitHub Actions** | SHA-пины в `.github/workflows/*.yml` | Dependabot, еженедельно. | Смержить PR после зелёного CI. |
| **Раннер `macos-15` и Swift** | `runs-on` в workflows | Когда GitHub объявит снятие образа с поддержки. | Поднять образ, прогнать CI. |

Установки из готового архива получают обновлённые компоненты в подписанном релизе. Сборка из локального репозитория может содержать изменения до публикации.

## Качество geoip-ru

Сборщик включает IPv4 из закреплённой статистики RIPE. Публичный IPv6 в туннеле не поддерживается. Страна регистрации блока не гарантирует местоположение сервиса. При обновлении проверяйте дату снимка, контрольные суммы и изменения состава диапазонов по [ADR 0007](../adr/0007-bundled-rulesets.md).

## Раз в квартал

- Резервный ключ подписи релизов (`backupPublicKeysBase64`) по-прежнему доступен офлайн; процедура ротации — `scripts/generate-release-signing-key.sh`.
- Приёмник отзывов ([services/feedback/README.md](../../services/feedback/README.md)) отвечает; при изменении кода — новая версия того же развёртывания.
- На тестовом Mac с работающей защитой выполнить `sudo nukero test --json`. Разобрать каждый `FAIL` и `UNKNOWN`. Без эталона реального IPv4 проверки сравнения адресов могут остаться неопределёнными. Сырой `status --json` может содержать секрет Clash API.
- Только с согласия владельца на раскрытие адреса можно выполнить `sudo nukero reference acquire --yes --json`. Внешний сервис `api.ipify.org` получит публичный IPv4 вне туннеля. После повторной проверки удалить локальный эталон командой `sudo nukero reference clear`.

## Локальная производительность AWG

Из корня репозитория в Bash с инструментами сборки macOS, без запуска установленного клиента и без ключей пользователя

```bash
(
  set -e
  source scripts/backend-common.sh
  T="$(nukero_ensure_build_tools_dir "$PWD")"
  export PATH="$T/go/bin:$PATH" GOTOOLCHAIN=local GOMODCACHE="$T/gomod" GOCACHE="$T/gocache"
  cd src/awg
  go test -run '^$' -bench '^BenchmarkSocksThroughput$' -benchtime=1x -count=20 ./internal/daemon
)
```

[Тест](../../src/awg/internal/daemon/e2e_test.go) прогревает соединение. `AlignedOffsets` использует согласованные смещения, `MixedOffsets` сохраняет сценарий с разными смещениями и переменными задержками повторной передачи. Сравнивайте выборки раздельно, при одинаковых условиях питания и нагрузки. Для p95 времени передачи используйте `ns/op` и указывайте число повторов. В результаты входят обе стороны локальной пары. Этот тест не измеряет скорость провайдера или расход энергии установленным приложением.
