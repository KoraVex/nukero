# Архитектура Nukero

Как устроен Nukero и почему. Обзор продукта — в [README.md](README.md); решения с обоснованием — в [docs/adr/](docs/adr/).

| Вопрос | Документ |
|---|---|
| От чего защищает Nukero, зоны `GID 888/889/890` | [docs/architecture/threat-model-and-zones.md](docs/architecture/threat-model-and-zones.md) |
| Правила PF: kill-switch, `nukero/egress`, обходные пробы | [docs/architecture/packet-filter.md](docs/architecture/packet-filter.md) |
| Маршрутизация и DNS в sing-box, движки Xray и AmneziaWG | [docs/architecture/routing-and-dns.md](docs/architecture/routing-and-dns.md) |
| Clash API, `sudoers`, журналы, хранение и восстановление | [docs/architecture/security-controls.md](docs/architecture/security-controls.md) |
| Сеть, пауза Wi-Fi, контроль PF, автопереключение и подписки | [NetWatch](docs/architecture/netwatch.md) |
| Модули Swift-пакета и приложения | [docs/architecture/swift-package.md](docs/architecture/swift-package.md) |
| Системные пути, владельцы и права файлов | [docs/architecture/system-paths.md](docs/architecture/system-paths.md) |
| Сборка, релиз, самообновление | [docs/development/build-and-release.md](docs/development/build-and-release.md) |

## Как работать с проектом

[Локальные проверки](CONTRIBUTING.md#verification-checklist) · [Обслуживание зависимостей](docs/development/maintenance.md) · [Выпуск и проверка архива](docs/development/release.md) · [Приёмник отзывов](services/feedback/README.md)

## Принятые решения

Главы выше описывают рабочее дерево. В ADR сохранены основания решений и контекст на момент их принятия.

- [ADR 0001 — Автопереключение серверов живёт в `nukero-netwatch`](docs/adr/0001-failover-in-netwatch.md)
- [ADR 0002 — Таймер captive-паузы живёт в `nukero-netwatch`](docs/adr/0002-pause-watcher-in-netwatch.md)
- [ADR 0003 — Прямые вызовы Swift-ядра из `nukero-netwatch`](docs/adr/0003-direct-core-calls-in-netwatch.md)
- [ADR 0004 — Протокол `PrivilegedBackendTransport` в `NukeroApp`](docs/adr/0004-privileged-backend-transport.md)
- [ADR 0005 — Подписки (`Subscription URLs`): безопасность, загрузка и обновление](docs/adr/0005-subscriptions.md)
- [ADR 0006 — Кастомная герметичная сборка `sing-box` из исходников](docs/adr/0006-custom-singbox-build.md)
- [ADR 0007 — Локальные rule-sets (`.srs`) в бандле релиза](docs/adr/0007-bundled-rulesets.md)
- [ADR 0008 — Anti-DPI (`finalmask`) и Hysteria 2 в Xray 26.11.9](docs/adr/0008-finalmask-and-hysteria2.md)
- [ADR 0009 — Отзывы, отчёты о сбоях и сводка работоспособности](docs/adr/0009-feedback-and-crash-reports.md)
