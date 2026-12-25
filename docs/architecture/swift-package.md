# Swift-пакет `app/NukeroApp`

Один SwiftPM-пакет (`app/NukeroApp/Package.swift`) собирает и приложение, и Swift-часть системных служб. Здесь — модули и их ответственность; конкретные файлы ищутся по коду, их список здесь не ведётся.

## Исполняемые цели

| Цель | Устанавливается как | Что делает |
|---|---|---|
| `NukeroApp` | `/Applications/Nukero.app` | SwiftUI-приложение и строка меню. Зависит **только** от `NukeroSchema`; с привилегированным бэкендом говорит через `PrivilegedBackendTransport` (сейчас `SudoCLIExecutor`, [ADR 0004](../adr/0004-privileged-backend-transport.md)). |
| `NukeroCLI` | `/usr/local/bin/nukero` | Root-CLI: все изменения состояния системы (`on`, `off`, `server …`, `rules apply` и т. д.). `main.swift` только разбирает первую команду; обработчики лежат по областям в `*Commands.swift`, общий ввод-вывод — в `CLISupport.swift`. |
| `NukeroNetWatch` | `/usr/local/libexec/nukero-netwatch` | Фоновая служба: сон и смена сети (`SCDynamicStore`, `IOKit`), восстановление демонов, самовосстановление PF kill-switch, captive-пауза, автопереключение. Вызывает `LifecycleCore` и `ServerCore` напрямую ([ADR 0003](../adr/0003-direct-core-calls-in-netwatch.md)). |
| `NukeroProbe` | `/usr/local/libexec/nukero-probe` | Процесс `nobody`. Для прямых проб получает GID 890. Подписки загружает в режиме `--no-bypass` без групп 888/889/890. |

## Библиотеки бэкенда

Порядок зависимостей проверяют SwiftPM и `ContractTests`:
`NukeroSchema` → `CoreRuntime` → `SysNetCore` / `BypassProbeCore` / `NetWatchCore` → `StateCore` → `RoutingCore` / `LanCore` / `ServerCore` → `LifecycleCore` / `SandboxCore` → `DiagnosticsCore`.

| Модуль | Ответственность |
|---|---|
| `NukeroSchema` | Общие `Codable`-модели и константы: `JSONValue`, `NukeroPaths`, `NukeroConstants`, `RoutingDefaults`, `SecretRedactor`, `HappLink`. |
| `CoreRuntime` | Безопасный рантайм: `StateLock`, `AtomicFile`, `BoundedProcess`, `BoundedStdin`, `LogRotation`, `DesiredState`, `Launchctl`. |
| `SysNetCore` | Системная сеть: `SystemDNS`, `PFControl`, `PFEgress` (`nukero/egress`). |
| `BypassProbeCore` | Клиент обходного воркера (`BypassProbeClient` → `nukero-gid890-exec` → `nukero-probe`), DNS по RFC 1035, IDNA, TCP RTT, mDNS. |
| `NetWatchCore` | Чистые решения фоновой службы без I/O: расписание, восстановление, автопереключение (`FailoverMonitor`, `NetWatchFailover`), captive-пауза (`NetWatchPauseWatcher`), самовосстановление kill-switch (`KillSwitchGuard`), обновление подписок. Тестируется на виртуальных часах. |
| `StateCore` | Чтение состояния: пауза, статус демонов, выбор движка, адрес входного релея, сетевые конфликты. |
| `RoutingCore` | Правила и конфиг sing-box: `DomainRules` (включая `nukero explain`), `IPRules`, `RulesetStore`, `SingBoxBuilder`. |
| `LanCore` | Доступ песочницы к локальным устройствам: `LanAllowStore`, `LanDiscovery`. |
| `ServerCore` (+ `CZlib`) | Импорт и хранение серверов: парсеры ссылок, `vpn://` и `.conf`, `XrayConfigBuilder`, `AWGConfig`, `ServerStore`, `ServerActivator`, подписки. |
| `LifecycleCore` | `LifecycleController`: `on`, `off`, `pause`, `resume-if-expired`, `dns-sync`. |
| `SandboxCore` | Песочница `GID 888`: `SandboxRunner` (`run`, `shell`, `watch`), `SandboxProxy`. |
| `DiagnosticsCore` | `StatusReporter`, `LogTailer`, 16-точечный аудит (`AuditRunner`, `AuditProbe`), эталонный IP. |

Во всех `*Core`, CLI и `NukeroNetWatch` запрещены `Process()`, `try!`, `fatalError()` и `as!` (`ContractTests`); подпроцессы — только через `BoundedProcess`.

## Приложение `Sources/NukeroApp`

| Папка | Ответственность |
|---|---|
| `App/` | Точка входа, `AppDelegate` (политика Dock, тема), окно и `MenuBarExtra`. |
| `ViewModels/` | `NukeroViewModel` — фасад для экранов; доменные контроллеры: `DiagnosticsController`, `LanAllowController`, `PauseSessionController`, `RulesStore`, `ServerFailoverController`. |
| `Services/` | Внешний мир: вызовы CLI (`NukeroService`, `CLIExecutor`), обновления (`GitHubReleaseUpdater`, `LocalRepoUpdater`, `ResumableDownloader`, `UpdateTransaction`, `BackendPayload`), Clash API (`TrafficMonitorService`) и запись истории трафика (`TrafficHistoryRecorder`), «Проверить соединение» (`ConnectionCheck` в `ConnectionCheckService.swift`), профили правил (`RuleProfilesStore`), автозапуск, хоткей, отзывы, удаление (`AppUninstaller`). |
| `Models/` | Модели и чистая логика экранов: аудит простыми словами (`AuditPresentation`), разбор журналов (`LogParsing`), группировка трафика, разделы боковой панели. |
| `Utilities/` | Локализация (`L10n`), форматтеры, настройки приложения (`AppPreferences.swift`), отчёт для поддержки, импорт Happ, deep link `nukero://` (`DeepLinkParser`, ссылка профиля правил `RuleProfileShareLink`), QR, отзывы. |
| `Views/` | Экраны по разделам боковой панели: `Dashboard` («Обзор»), `Server`, `Apps`, `Websites`, `Traffic`, `Diagnostics`, `Settings`; плюс `MenuBar` (`MenuBarExtraView` собирает окно из `MenuBarStatusRow`, `MenuBarServerCard`, `MenuBarServerList` и `MenuBarBanners`; размер, обрезка и видимость окна — `MenuBarWindowAnchor`), `Onboarding`, `Update`, `Feedback`, общие компоненты `Common` и дизайн-система `Sakuga`. |
| `Resources/` | `Localizable.xcstrings` (ключи — русский текст, переводы `en` и `zh-Hans`), спрайты переключателя. |

Текст интерфейса — только через `L("ключ")`; полноту каталога проверяет `LocalizationTests`.

### Фоновая работа интерфейса

`NukeroViewModel+StatusPolling` обновляет быстрый статус раз в 45 с при видимом интерфейсе. При скрытом интерфейсе таймер работает с интервалом 180 с только при активном фильтре или паузе. Изменения сети отслеживает `NWPathMonitor`. Проверка наличия `utun99` раз в 15 с служит подстраховкой при показе интерфейса или восстановлении туннеля. Проба здоровья интерфейса раз в 30 с работает только при видимом интерфейсе. [Системная защита](netwatch.md) работает независимо.

При включённой истории `TrafficHistoryRecorder` собирает счётчики каждые 30 с. Обычные записи изменений на диск разделены как минимум 180 с. При завершении приложение пытается сохранить остаток принудительно. После аварийного выхода последние несохранённые данные могут отсутствовать.

## Тесты

У каждой библиотеки бэкенда своя цель `<Модуль>Tests`; `ContractTests` проверяют границы модулей, запреты в коде, `sudoers` и версию; `NukeroAppTests` — логику приложения и локализацию. Запуск — [проверки](../../CONTRIBUTING.md#verification-checklist).
