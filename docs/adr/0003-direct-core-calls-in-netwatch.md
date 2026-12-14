# ADR 0003 — Прямые вызовы Swift-ядра из `vpnguard-netwatch`

- Статус: принято (Этап 6 пост-миграционных улучшений)
- Дата: 2026-12-14

## Контекст

После переноса всего бэкенда на нативный Swift (`4.0.0`) фоновая служба `vpnguard-netwatch`
продолжала запускать `/usr/local/bin/vpnguard` как дочерний процесс (`Foundation.Process`) для
шести операций:

- `on` (возврат защиты после captive-паузы, ADR 0002);
- `resume-if-expired` (проверка истёкшей паузы после пробуждения);
- `dns-sync` и `server sync-pf` (синхронизация сети и пробуждения);
- `server ping --json` и `server activate --stdin` (автопереключение серверов, ADR 0001).

Поскольку `vpnguard-netwatch` уже работает как root LaunchDaemon и весь код ядра доступен в
статических Swift-библиотеках (`LifecycleCore`, `ServerCore`, `SysNetCore`, `CoreRuntime`),
спавн дочернего CLI-процесса давал лишние накладные расходы, требовал управления пайпами
`Foundation.Process` и создавал ненужную зависимость демона от внешнего пути `/usr/local/bin/vpnguard`.

## Решение

1. **`NetWatchCore` остаётся чистой библиотекой решений.**
   Граф зависимостей `NetWatchCore` не меняется: только `VPNGuardSchema` и `CoreRuntime`
   (проверяется `ContractTests`). Логика `NetWatchScheduler`, `NetWatchRecovery`,
   `FailoverMonitor`, `NetWatchFailover` и `NetWatchPauseWatcher` по-прежнему работает через
   протоколы (`NetWatchHost`, `FailoverHost`, `PauseWatcherHost`) и тестируется на виртуальных часах.
2. **Исполняемый таргет `VPNGuardNetWatch` вызывает ядро напрямую.**
   `VPNGuardNetWatch` линкует `LifecycleCore` и `ServerCore` и на последовательной очереди
   `syncQueue` вызывает `LifecycleController.turnOn(force: false)`,
   `LifecycleController.resumeIfExpired()`, `LifecycleController.dnsSync()`,
   `ServerCommands.syncPF()`, `ServerCommands.pingServers(...)` и
   `ServerCommands.activateServer(rawInput:fromStdin:)` напрямую в своём процессе.
   Все мутирующие вызовы, как и прежде, берут межпроцессный `StateLock` (`/var/run/vpnguard/state.lock`),
   поэтому параллельные команды от CLI/приложения и от `vpnguard-netwatch` остаются строго сериализованы.
3. **Отказ от `Foundation.Process` в `VPNGuardNetWatch`.**
   Оставшиеся системные вызовы (`launchctl print` / `launchctl kickstart`) переведены на
   `BoundedProcess` (`posix_spawn` + `SETPGROUP` + `killpg` по таймауту). Таргет `VPNGuardNetWatch`
   включён в автоматическую проверку отсутствия `Process()`, `try!`, `fatalError()` и `as!`.

## Последствия

- **Плюсы:** нулевой спавн `/usr/local/bin/vpnguard` при смене сети, пробуждении, failover и
  завершении паузы; единая модель `BoundedProcess` во всех root-таргетах; нет зависимости демона
  от состояния `/usr/local/bin/vpnguard` на диске.
- **Компромисс:** размер бинарника `vpnguard-netwatch` увеличивается примерно на 2 МБ из-за
  статической линковки `LifecycleCore`/`ServerCore` (на порядок меньше удалённого CPython 56 МБ).
