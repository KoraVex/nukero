# Выпуск версии

Публикация — только по команде владельца. Сам конвейер описан в [build-and-release.md](build-and-release.md), регулярное обновление компонентов — в [maintenance.md](maintenance.md).

## До тега

- [ ] Номер версии выбран: `VERSION`, `NukeroVersion.current` совпадают (`ContractTests`, `tests/test_release_contract.py`).
- [ ] В `CHANGELOG.md` секция `## [Unreleased]` переименована в `## [X.Y.Z] — ГГГГ-ММ-ДД`, над ней новая пустая `## [Unreleased]`. Без секции версии `release.yml` релиз не публикует. Непроверенное вживую названо в секции «Не проверено в этом релизе».
- [ ] На чистом `main` пройдены все [проверки](../../CONTRIBUTING.md#verification-checklist); `./update.sh --check --no-pull` — хеши совпадают; `sudo nukero test --json` — нет `FAIL`, каждый `UNKNOWN` объяснён (нет эталонного IP, нет IPv6).
- [ ] Изменённые функции проверены вручную. В примечаниях к выпуску перечислены непроверенные сценарии.
- [ ] Секрет `RELEASE_SIGNING_PRIVATE_KEY` соответствует `embeddedPublicKeyBase64`; офлайн-резерв (`backupPublicKeysBase64`) доступен вне GitHub.

## Выпуск

- [ ] Тег `vX.Y.Z` на проверенном коммите `main` (или `workflow_dispatch` с версией). `release.yml` сверяет тег с `VERSION`, собирает на `macos-15`, подписывает Ed25519 и публикует `Nukero-macos-arm64.zip`, `.sha256`, `.sig` и `install-app.sh`.
- [ ] На чистом Mac или после удаления: `curl -fsSL https://github.com/KoraVex/nukero/releases/latest/download/install-app.sh | bash` ставит приложение; архив с изменённым байтом и неверная подпись отклоняются.
- [ ] Встроенное обновление на предыдущей версии видит релиз; на новой — не предлагает его себе же.
- [ ] Страница релиза начинается с секции CHANGELOG и называет версии sing-box, Xray и источник `geoip-ru.srs`; `docs/site` показывает новую версию.

## Отзыв релиза

Пометить релиз предрелизом или удалить, чтобы `releases/latest` его не отдавал, и выпустить исправление новой версией. Номер и подпись не переиспользуются.
