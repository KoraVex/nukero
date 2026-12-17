# Архитектура Nukero

Как устроен Nukero и почему. Обзор продукта — в [README.md](README.md); решения с обоснованием — в [docs/adr/](docs/adr/).

| Вопрос | Документ |
|---|---|
| От чего защищает Nukero, зоны `GID 888/889/890` | [docs/architecture/threat-model-and-zones.md](docs/architecture/threat-model-and-zones.md) |
| Правила PF: kill-switch, `nukero/egress`, обходные пробы | [docs/architecture/packet-filter.md](docs/architecture/packet-filter.md) |
| Маршрутизация и DNS в sing-box, движки Xray и AmneziaWG | [docs/architecture/routing-and-dns.md](docs/architecture/routing-and-dns.md) |
| Clash API, `sudoers`, журналы, captive-пауза, `nukero-netwatch` | [docs/architecture/security-controls.md](docs/architecture/security-controls.md) |
| Модули Swift-пакета и приложения | [docs/architecture/swift-package.md](docs/architecture/swift-package.md) |
| Системные пути, владельцы и права файлов | [docs/architecture/system-paths.md](docs/architecture/system-paths.md) |
| Сборка, релиз, самообновление | [docs/development/build-and-release.md](docs/development/build-and-release.md) |
