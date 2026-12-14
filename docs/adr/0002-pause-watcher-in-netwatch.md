# ADR 0002 — Таймер captive-паузы живёт в `vpnguard-netwatch`

- Статус: принято (Этап 4b переноса бэкенда на Swift)
- Дата: 2026-12-14

## Контекст

До этапа 4b команда `vpnguard pause <seconds>` переводила PF в профиль `vpnguard-captive`,
записывала `/var/run/vpnguard/pause_until` и `/var/run/vpnguard/pause_token`, а затем
отсоединяла фоновый Python-процесс `vpnguard.py pause-watcher` (`start_new_session=True`,
PID в `/var/run/vpnguard/pause_watcher.pid`).

У этой схемы три проблемы:

1. **Не переносится чисто на Swift.** `Foundation.Process` не вызывает `setsid()` и наследует
   пайпы `sudo`; держать отдельный отсоединённый процесс и PID-файл при уже работающем
   root LaunchDaemon `vpnguard-netwatch` (`KeepAlive`) — лишняя точка отказа.
2. **Ложные срабатывания детекции сна.** Python-вотчер сравнивал `CLOCK_REALTIME - CLOCK_MONOTONIC`
   (> 10 с), из-за чего скачок NTP-времени мог досрочно оборвать captive-паузу.
3. **Дублирование ответственности.** `vpnguard-netwatch` уже подписан на `IORegisterForSystemPower`
   и при пробуждении уже вызывает `resume-if-expired` (ADR 0001).

## Решение

1. **Единственный владелец таймера паузы — `vpnguard-netwatch`.**
   `vpnguard pause <60..3600>` не запускает фоновых процессов и не создаёт `pause_watcher.pid`.
   Он проверяет, что `system/com.vpnguard.netwatch` запущен (при необходимости включает и
   стартует его через `launchctl`), и только после этого переводит PF в режим `captive`,
   восстанавливает DNS и атомарно записывает `pause_until` и `pause_token` (`0644`).
   Если `vpnguard-netwatch` не удалось поднять — пауза не активируется (либо откатывается с
   возвратом защиты) и команда завершается ошибкой (**fail-closed**: никакой captive-паузы
   без гарантированного автовозврата).
2. **Чистые решения в `NetWatchCore`.**
   `PauseWatcherState` — чистое значение без часов и I/O, `NetWatchPauseWatcher` работает через
   протокол `PauseWatcherHost` (по аналогии с `FailoverMonitor` из ADR 0001) и тестируется
   с виртуальными часами.
3. **Детекция сна без зависимости от NTP.**
   Сон определяется двумя источниками:
   - приращение `(mach_continuous_time() - mach_absolute_time())` (через `mach_timebase_info`)
     более чем на 10 секунд между проверками;
   - немедленный сигнал `kIOMsgSystemHasPoweredOn` от `IORegisterForSystemPower` в `vpnguard-netwatch`.
   Файл `pause_until` остаётся wall-clock Unix timestamp (обратная совместимость с UI,
   `status --json` и `resume-if-expired`).
4. **Условия автовозврата и таймер.**
   Пока пауза не активна, таймер паузы в `vpnguard-netwatch` остановлен; появление
   `pause_until`/`pause_token` отслеживается через `DispatchSource.makeFileSystemObjectSource`
   на `/var/run/vpnguard` (плюс проверка при старте, пробуждении и тике failover).
   Пока пауза активна, на `syncQueue` работает `DispatchSourceTimer` (интервал 3 с, 2 с после
   первого успешного ответа `captive.apple.com`). Защита возвращается вызовом
   `/usr/local/bin/vpnguard on` (до 3 попыток с паузой 5 с; смена `pause_token` сбрасывает
   серию и продолжает ожидание) при выполнении любого из условий:
   - истечение таймера (`nowWall >= pause_until`);
   - выход из сна;
   - два подряд ответа HTTP 200 с `<BODY>Success</BODY>` или `<TITLE>Success</TITLE>` от
     `http://captive.apple.com/hotspot-detect.html` прямым TCP-сокетом (`SO_NOSIGPIPE`,
     без системных прокси и редиректов).
   При исчерпании попыток файлы `pause_until`/`pause_token` очищаются (под `StateLock`, только
   если токен не менялся), в лог пишется запись и отправляется уведомление пользователю.
5. **Судьба `pause_watcher.pid` и `vpnguard pause-watcher`.**
   - `pause_watcher.pid` больше не создаётся.
   - `vpnguard pause-watcher` сохраняется как no-op заглушка (код возврата `0`) на период миграции.
6. **Апгрейд и откат.**
   - При установке поверх `3.x` `install.sh` мягко останавливает живой legacy Python
     `pause-watcher` (`SIGTERM`) и удаляет `pause_watcher.pid`, сохраняя `pause_until` и
     `pause_token` — после перезапуска `vpnguard-netwatch` немедленно подхватывает активную паузу.
   - При откате на версию до этого изменения (`< 3.10.0`) старый `vpnguard-netwatch` не следит
     за паузой, поэтому перед откатом необходимо выполнить `sudo vpnguard on` (снять паузу).

## Последствия

- Нет отсоединённых процессов, утечки пайпов `sudo` и гонок за `pause_watcher.pid`.
- Детекция сна устойчива к корректировкам NTP и реагирует мгновенно на `kIOMsgSystemHasPoweredOn`.
- Логика паузы полностью покрывается быстрыми модульными тестами с виртуальными часами в
  `NetWatchCoreTests` и `LifecycleCoreTests`.
- `vpnguard-netwatch` становится обязательным условием для `vpnguard pause` (проверяется
  fail-closed до входа в `captive`-профиль).
