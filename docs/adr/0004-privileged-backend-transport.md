# ADR 0004 — Протокол `PrivilegedBackendTransport` в `VPNGuardApp`

- Статус: принято (Этап 6 пост-миграционных улучшений)
- Дата: 2026-12-14

## Контекст

`VPNGuardApp` работает от имени обычного пользователя (ad-hoc подпись) и выполняет привилегированные
операции через `/usr/bin/sudo -n /usr/local/bin/vpnguard` (`CLIExecutor`), опираясь на строгие
правила `/etc/sudoers.d/vpnguard`.

В будущем при переходе на Apple Developer ID + нотаризацию привилегированный слой планируется
перевести на `SMAppService` LaunchDaemon / XPC-помощник без `sudoers`. Чтобы этот переход не
потребовал переписывать `VPNGuardService`, контроллеры и ViewModel, нужен явный транспортный слой.

## Решение

1. **Единый протокол `PrivilegedBackendTransport`.**
   В `VPNGuardApp/Services/PrivilegedBackendTransport.swift` вводится протокол
   `PrivilegedBackendTransport: Sendable` с описанием вида транспорта
   (`PrivilegedBackendTransportKind`: `.sudoCLI`, `.xpcHelper`) и асинхронным методом
   `execute(arguments:stdinData:timeout:) async -> CLIResult`.
2. **Обратная совместимость и реализация по умолчанию.**
   - `SudoCLIExecutor` (`typealias` для `CLIExecutor`) реализует `PrivilegedBackendTransport`
     с `transportKind == .sudoCLI`.
   - `CLIExecuting` сохраняется как `typealias PrivilegedBackendTransport`, чтобы существующие
     тесты и контракт `tests/test_sudoers_contract.py` работали без изменений.
   - `PrivilegedBackendTransportFactory.makeDefault()` возвращает активный транспорт (сейчас
     `SudoCLIExecutor.shared`; после внедрения Developer ID + `SMAppService` сможет выбирать
     `XPCBackendTransport`).
3. **Изоляция границ GUI.**
   `VPNGuardApp` по-прежнему зависит исключительно от `VPNGuardSchema` (контролируется
   `ContractTests`) и никогда не линкует root-таргеты бэкенда.

## Последствия

- Переход на `SMAppService` XPC сводится к добавлению реализации `XPCBackendTransport` и
  переключению фабрики `PrivilegedBackendTransportFactory`, не затрагивая бизнес-логику приложения.
