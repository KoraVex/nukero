<p align="center">
  <img src="docs/assets/social-preview.png" alt="Nukero — Fail-Closed VPN Kill-Switch for macOS" width="840" />
</p>

<h1 align="center">Nukero</h1>

<p align="center">
  <strong>Fail-Closed VPN Kill-Switch &amp; Split-Tunneling для macOS (Apple Silicon)</strong><br />
  XNU PF · sing-box TUN · Xray-core &amp; AmneziaWG 3.1 · Нативное SwiftUI-приложение
</p>

<p align="center">
  <a href="https://github.com/KoraVex/nukero/releases/latest">
    <img src="https://img.shields.io/github/v/release/KoraVex/nukero?style=flat-square&color=0f766e" alt="Latest Release" />
  </a>
  <a href="https://github.com/KoraVex/nukero/actions/workflows/ci.yml">
    <img src="https://img.shields.io/github/actions/workflow/status/KoraVex/nukero/ci.yml?branch=main&style=flat-square&label=CI" alt="CI Status" />
  </a>
  <a href="https://koravex.github.io/nukero/">
    <img src="https://img.shields.io/badge/macOS-14%2B%20Apple%20Silicon-111827?style=flat-square&logo=apple&logoColor=white" alt="macOS 14+ Apple Silicon" />
  </a>
  <a href="LICENSE">
    <img src="https://img.shields.io/github/license/KoraVex/nukero?style=flat-square&color=334155" alt="MIT License" />
  </a>
  <a href="https://koravex.github.io/nukero/">
    <img src="https://img.shields.io/badge/Landing-koravex.github.io-0f766e?style=flat-square" alt="Landing Page" />
  </a>
</p>

<p align="center">
  <a href="#-быстрый-старт-и-обновление">Быстрый старт</a> ·
  <a href="#-почему-nukero">Почему Nukero</a> ·
  <a href="ARCHITECTURE.md">Архитектура</a> ·
  <a href="CHANGELOG.md">История версий</a> ·
  <a href="SECURITY.md">Безопасность</a> ·
  <a href="CONTRIBUTING.md">Участие</a>
</p>

---

**Nukero** — системная защита от микроразрывов («моргания») VPN, утечек реального IPv4/IPv6 и незашифрованных DNS-запросов для macOS (`arm64`, macOS 14+).

Система реализует герметичный контур **Fail-Closed**: весь трафик, не проходящий через `utun99` или авторизованный узел `<ip>:<port>` в sub-anchor `nukero/egress`, сбрасывается ядром macOS (`Packet Filter`).

> Для разработчиков — [ARCHITECTURE.md](ARCHITECTURE.md) • [SECURITY.md](SECURITY.md) • [CONTRIBUTING.md](CONTRIBUTING.md)

**Коротко:** серверы VLESS, Trojan, VMess, Shadowsocks, Hysteria 2 (движок Xray), WireGuard / AmneziaWG 3.1 (свой движок) и подписки (`https://`, с выбором User-Agent для капризных панелей и предупреждением об окончании срока или трафика) добавляются одним полем — ссылкой, ключом `vpn://`, файлом `.conf` или QR-кодом; автопереключение на рабочий сервер в фоновой службе, даже без приложения; звонки и игры (UDP) через туннель; AirDrop/Continuity и Xcode ↔ iPhone при включённой защите; установка в 1 команду без `sudo` и Homebrew, пошаговый онбординг, экспорт обезличенного отчёта для поддержки; интерфейс на русском, английском и китайском. Текущая версия — в [VERSION](VERSION), что изменилось — в [CHANGELOG.md](CHANGELOG.md).

---

## 🛡️ Почему Nukero?

| Сценарий | Обычный VPN-клиент | Nukero |
|---|---|---|
| **Сон / смена Wi-Fi / падение прокси** | На долю секунды трафик уходит напрямую через `en0` («моргание VPN») | Ядро XNU `PF` держит жёсткий **Fail-Closed** барьер; утечка невозможна даже при краше демона |
| **IPv6 Happy Eyeballs & DNS** | Браузеры и `mDNSResponder` обходят IPv4-туннель | Полная блокировка публичного IPv6 и локального DNS `:53/:853` на уровне `PF` + DoH через туннель |
| **Протоколы и обход блокировок** | Обычно один движок или ручные конфиги | Два изолированных движка в одном клиенте: **Xray-core** (VLESS Reality, Trojan, VMess, SS, Hysteria 2 с port hopping) и **AmneziaWG 3.1 / WireGuard**; защита от DPI (TLS Fragment, UDP Noise) включается для отдельного сервера |
| **Отказ сервера** | Приходится вручную искать рабочий узел | Фоновая служба `nukero-netwatch` сама чинит туннель и переключается на резервный сервер (даже с закрытым окном) |
| **AirDrop и Xcode ↔ iPhone** | Часто ломаются жёстким kill-switch | Разрешён только link-local `fe80::/10` и ULA `fd00::/8` (без DNS и без выхода в публичный IPv6) |
| **Установка и обновления** | Homebrew, Python или неподписанные архивы | 1 команда без Homebrew и Python; релизы проверяются подписью **Ed25519** и **SHA-256** |

---

## 📌 В чём проблема («Моргание VPN»)?

1. **Микроразрывы туннеля**: при реконнекте, выходе из сна или смене сети (`Wi-Fi ↔ USB-модем`) туннель кратковременно падает.
2. **Мгновенный fallback**: сетевой стек macOS переводит маршрут по умолчанию на физический интерфейс (`en0`/`en5`).
3. **Утечка IPv6 и DNS**: `mDNSResponder` отправляет запросы на локальный DNS роутера (RFC1918), а браузеры и Swift-приложения при наличии IPv6 обходят IPv4-туннель по Happy Eyeballs.
4. **Итог**: компрометация сессий, сброс OAuth и блокировка аккаунтов AI-сервисов.

---

## 🏛️ Архитектура Triple-GID Jail & TUN

```
┌────────────────────────────────────────────────────────────────────────┐
│ macOS Приложения (Dock, Spotlight, LaunchServices)                     │
│ Claude.app, Cursor.app, Codex.app, Chrome, Terminal, CLI               │
└───────────────────────────────────┬────────────────────────────────────┘
                                    │ (Шлюз по умолчанию: utun99)
                                    ▼
┌────────────────────────────────────────────────────────────────────────┐
│ ЗОНА 3: Headless sing-box TUN Daemon (GID 890: nukero-tun, root)     │
│ • Интерфейс: utun99 (172.19.0.1/30, стек gVisor, auto_route)           │
│ • Hijack-DNS: DNS -> DoH 1.1.1.1 (через xray-upstream)                 │
│ • Прямой РФ-DNS: DoH (https://77.88.8.8:443/dns-query)                 │
│ • Split-Tunneling: rules.json (process_path_regex и process_path)      │
│ • Clash API: 127.0.0.1:9090 (секрет api_secret, 0640 root:admin)       │
└──────────────────┬─────────────────────────────────┬───────────────────┘
                   │ .ru / Госуслуги / LAN           │ Зарубежный / AI трафик
                   ▼                                 ▼
         [Прямой выход direct]          [Локальный сокет: 127.0.0.1:18088]
                   │                                 │
                   │                                 ▼
                   │   ┌─────────────────────────────────────────────────────────────┐
                   │   │ ЗОНА 2: Headless Xray-core (GID 889: _nukero_proxy)       │
                   │   │ • Вход: SOCKS5 (18088) и HTTP (18089) строго lo0 (127.0.0.1)│
                   │   │ • Протоколы: VLESS Reality (Vision), TLS (TCP/xhttp/WS/gRPC)│
                   │   │ • Выход: ТОЛЬКО sub-anchor nukero/egress (<ip>:<port>)    │
                   │   └───────────────────────┬─────────────────────────────────────┘
                   │                           │
                   ▼                           ▼
┌────────────────────────────────────────────────────────────────────────┐
│ ЯДРО macOS XNU PF (/etc/pf.anchors/nukero + nukero/egress)        │
│ • pass quick on lo0 all / pass quick on utun99 all                     │
│ • anchor "egress" (GID 889 -> { <ip> } port <port> proto {tcp, udp})   │
│ • pass out quick inet proto {tcp, udp} all group 890 (ТОЛЬКО IPv4)     │
│ • block return out quick proto {tcp, udp} to <lan_networks> port 53    │
│ • link-local IPv6 (fe80::/10): ICMPv6, mDNSv6, AirDrop/Continuity      │
│ • ULA IPv6 (fd00::/8 ↔ fd00::/8): Xcode ↔ iPhone (CoreDevice), без DNS │
│ • block return out quick inet6 all + block return out quick all        │
└────────────────────────────────────────────────────────────────────────┘
```

**ЗОНА 1 (GID 888: `nukero`)**: setuid-песочница `nukero-exec` (`04750 root:admin`) для явного запуска изолированных CLI-сессий (`nukero run`, `nukero shell`) и изолированного OAuth-браузера `nukero-browser` с профилем в `/var/db/nukero/browser-profile` (`0770 root:nukero`). Обычный пользователь исключён из группы `888`.

---

## 🖥️ Нативное macOS-приложение `Nukero.app`

Приложение на SwiftUI (macOS 14+, MVVM) устанавливается в `/Applications/Nukero.app` и работает как в основном окне, так и в Menu Bar. Интерфейс на русском, английском и упрощённом китайском: по умолчанию — язык системы (если его нет среди этих — английский), сменить можно в боковой панели («Язык»), приложение предложит перезапуститься, защита при этом не прерывается.

1. **Menu Bar (`MenuBarExtra`)**:
   - Компактный поповер (`316 pt`) из двух основных блоков: статус защиты с `SakugaToggle`, кнопкой настроек (с индикатором доступного обновления) и меню `•••` (пауза Wi-Fi 5 мин, выход), а также карточка активного сервера с `Exit IP` (кнопка копирования), локацией и inline-переключением серверов.
   - **Авторизация Wi-Fi (Captive Portal)** на 5 / 15 мин с обратным отсчётом `TimelineView`, сохранением блокировки `GID 888/889/890` (`/etc/pf.anchors/nukero-captive`), защищённым `pause_token`, детектом сна и досрочным автовозвратом по `captive.apple.com` (плюс сброс при `willSleep`).
   - Контекстные баннеры отображаются только при ошибках, конфликтах маршрутизации или активной паузе Wi-Fi; запуск изолированного браузера `nukero-browser` (`GID 888`) доступен через CLI (`nukero run` / `nukero-browser`).
2. **«Обзор» (Dashboard)**:
   - Статус демонов `nukero-xray` или `nukero-awg` (с возрастом последнего рукопожатия AmneziaWG), `nukero-singbox`, `nukero-netwatch`, `PF Kill-Switch` (счётчик заблокированных пакетов), выходного IP и краткая сводка аудита.
   - Карточка первого запуска / обновления системных компонентов (Touch ID), предупреждения о сетях только с IPv6 и проблемах DNS, уведомление о пропадании и восстановлении туннеля при закрытом окне.
   - Параллельный холодный старт (`refreshStatus --fast` + конкурентная загрузка правил/серверов) и гибридный мониторинг: `NWPathMonitor` мгновенно реагирует на появление/пропадание `utun99` (резервный нативный зонд каждые 15с), локальный `--fast` опрос каждые 45с, health-check прокси каждые 30с, пока открыто окно (индикатор; в фоне туннель проверяет `nukero-netwatch`) (системный `dns-sync` / `sync-pf` при смене сети и пробуждении выполняет headless-демон `nukero-netwatch`).
3. **«Приложения» (Apps)**:
   - Правила маршрутизации по `.app`-бандлу (`process_path_regex`) и CLI-бинарникам (`process_path`) с режимами `Туннель` / `Напрямую` / `Блок` и кешированием иконок (`AppIconCache`).
   - Опциональный **доступ песочницы (`GID 888`) к локальным устройствам**: точечный allowlist одиночных RFC1918 IPv4 (роутер, ТВ-приставка) через PF-таблицу `<gid888_lan_allow>` и `NO_PROXY` с автопоиском устройств в текущей Wi-Fi подсети (**«Найти в Wi-Fi»** → `nukero lan discover --json`), принудительной блокировкой DNS `:53/:853` и сохранением изоляции от WAN.
4. **«Сайты и домены» (Websites)**:
   - Профили правил: встроенные режимы, сохранённые снимки, импорт и экспорт JSON, а также **импорт профиля маршрутизации Happ** (`happ://routing/…` или JSON) с предпросмотром — что перенесено, что и так идёт мимо туннеля, что не переносится и почему (режим «всё напрямую, кроме списка» никогда не применяется).
   - Пользовательские домены с валидацией хостов, учётом специфичности поддоменов и системными пресетами (*AI-сервисы через туннель*, *Сервисы РФ напрямую*, *UDP через туннель* — звонки, игры, WebRTC; *Блокировка QUIC UDP:443*).
5. **«Монитор трафика» (Traffic Monitor)**:
   - Потоковый WebSocket к Clash API (`ws://127.0.0.1:9090/connections` и `/traffic`) с автозакрытием сокетов при уходе со вкладки.
   - Кешированная группировка потоков (не пересчитывается на 1-секундных тиках скорости), пауза при наведении (`onHover`), параллельное закрытие групп соединений, **Live Runtime Inspector** по клику на строку (цепочка `Процесс/Хост → Правило → DNS → Выход` с сохранением снимка для завершённых соединений) и **правила в 1 клик**.
6. **«Сервер» (Server Config & Upstream)**:
   - Единый список карточек серверов с пингом и кнопкой **«+ Добавить сервер»**: одно поле принимает ссылку `vless://`, `trojan://`, `vmess://`, `ss://`, `hysteria2://`/`hy2://` или `socks5://`/`http://`, ключ Amnezia `vpn://`, конфигурацию WireGuard или AmneziaWG (`.conf`) или JSON Xray (а также обёртку Happ `happ://add/…` — подставляется исходная ссылка) — вставкой, через «Выбрать файл…» (`.conf`, `.vpn`, `.txt`, `.json`) или перетаскиванием файла; формат распознаётся по началу текста, ключи проверяет системный компонент. Название можно задать сразу (для файла `.conf` оно подставляется из имени файла) или потом через «Переименовать…» в контекстном меню сервера. «Заменить конфигурацию…» там же меняет его настройки на месте (активный сервер применяется сразу, с откатом при ошибке).
   - **Пинг серверов** в обход `utun99` (`GID 890` + `IP_BOUND_IF`; для AmneziaWG — настоящее рукопожатие, активный сервер не пингуется, а оценивается по свежести его рукопожатия), и **автопереключение** между серверами обоих движков — его ведёт фоновая служба `nukero-netwatch`, поэтому оно работает при закрытом приложении и до входа в систему: ≈15 с без ответа → перезапуск упавшего движка и ре-синк `nukero/egress` → другой сервер (сначала другой протокол: AmneziaWG → Xray) → возврат на выбранный вами сервер, когда он снова отвечает; если рабочих серверов нет, пауза 1–5 мин с активным Kill-Switch. Приложение показывает, что делает служба, и уведомляет о переключениях.
   - **Защита от DPI…** в контекстном меню сервера: TLS Fragment для TCP-транспортов (с предупреждением для REALITY) и UDP Noise для Hysteria 2. Перед сохранением Nukero проверяет связь с сервером с новыми настройками и не сохраняет маску, с которой сервер перестаёт отвечать; отключение защиты применяется сразу.
   - **TLS-сертификаты (Xray 26):** пин из ссылки (`pcs=`, `pinSHA256=`) позволяет подключаться к серверу с самоподписанным сертификатом — только с этим; `insecure=1` без пина проверку не отключает (значок «insecure» с объяснением).
   - Транзакционное переключение: при выключенном VPN обновляет конфиги без запуска демонов; при активном проверяет `18088/18089` + `utun99` и полностью откатывает конфиги, `nukero/egress` и демоны на `.bak` при сбое.
7. **«Диагностика и логи» (Diagnostics)**:
   - Две под-вкладки: **«Аудит утечек»** (16-точечный чек-лист `nukero test --json` со статусами `PASS` / `DEGRADED` / `UNKNOWN` / `FAIL`, проверкой конфликтующих VPN/прокси/FakeIP DNS и живой проверкой `Darwin.getgroups` на отсутствие `GID 888` в сессии) и **«Системные логи»** (последние 150 строк `sing-box`, `Xray`, `AmneziaWG`, `PF / Boot` через быстрый бинарный `seek` с безопасной ротацией на `8 MiB`, состояние `PF Rules` / `scutil --dns` / `utun99`, асинхронный рендер с подсветкой всех совпадений, маскированием секретов и экспортом отчёта в Markdown).
8. **Встроенное обновление (`Обновление…`)**:
   - **GitHub Releases**: тихая проверка `api.github.com/repos/KoraVex/nukero/releases/latest` (с `ETag` / `If-None-Match` и `403` redirect-фолбэком), скачивание `Nukero-macos-arm64.zip` с плавным прогрессом, проверка подписи **Ed25519** (основной или офлайн-запасной ключ) + **SHA-256** и защита от отката версии, атомарный staging в `/Applications` и перезапуск (`~/Library/Logs/Nukero/github-update-relaunch.log`). При изменении встроенного `backend.sha256` предлагает обновить системные демоны через Touch ID (`install.sh --backend-only`).
   - **Режим разработчика (`update.sh`)**: локальная пересборка из репозитория (при наличии `update.sh`) с проверкой `frontend.sha256`, `backend.sha256` и TCC preflight для защищённых папок (`Desktop` / `Documents` / `Downloads`).

---

## 🚀 Быстрый старт и обновление

### 1. Требования
* macOS 14.0 (Sonoma) или новее, только Apple Silicon (`arm64`). На Intel-маках приложение не запустится.
* Command Line Tools **не нужны**: консольная утилита `/usr/local/bin/nukero`, обходной воркер `nukero-probe` и служба `nukero-netwatch` — нативные Swift-бинарники без Python и внешних рантаймов. Для сборки из исходников (`update.sh`, `build_app.sh`) закреплённые sing-box и Xray скачиваются в `~/Library/Caches/Nukero/third_party/`, а Go-тулчейн для `nukero-awg` — в `~/Library/Caches/Nukero/build-tools/` (при первой сборке после смены закреплённых версий нужна сеть).
* Homebrew **не нужен** для готового релиза: в него встроены проверенный по SHA-256 `Xray-core` и кастомный минимальный `sing-box` (35 МБ вместо 84 МБ, собирается воспроизводимо из Go-модуля с проверкой `GOSUMDB` и `h1:`-хэша, [ADR 0006](docs/adr/0006-custom-singbox-build.md)). Сборка из исходников (`update.sh`) использует те же кешированные артефакты, Homebrew не используется.

### 2. Первичная установка

#### Вариант А: Готовый релиз из GitHub Releases (без Xcode и Git)

**В 1 команду (рекомендуется, без `sudo`):** скрипт сам определяет последний релиз, проверяет **SHA-256** и подпись **Ed25519**, устанавливает `/Applications/Nukero.app` и снимает карантин Gatekeeper:
```bash
curl -fsSL https://github.com/KoraVex/nukero/releases/latest/download/install-app.sh | bash
```
*(Для проверки подписи Ed25519 требуются Apple Command Line Tools: `xcode-select --install`.)*

**Вручную из ZIP:**
1. Скачайте `Nukero-macos-arm64.zip` на странице **Releases**, распакуйте и перенесите `Nukero.app` в `/Applications`.
2. Поскольку сборка подписана ad-hoc (без платного сертификата Apple Developer ID), на macOS 15+ Control-клик → «Открыть» не снимает блокировку Gatekeeper: откройте **Системные настройки → Конфиденциальность и безопасность → «Всё равно открыть»** (или выполните `xattr -dr com.apple.quarantine /Applications/Nukero.app`).
3. Откройте `Nukero.app` и пройдите короткий онбординг: нажмите **«Установить (Touch ID)»**, добавьте сервер или подписку (ссылка `vless://`/`trojan://`/`vmess://`/`ss://`, ключ `vpn://`, файл `.conf`, URL подписки `https://` или QR-код) и включите защиту.

Последующие обновления приходят внутри приложения: архив под архитектуру вашего Mac проверяется подписью **Ed25519** и **SHA-256**, версия внутри архива должна совпадать с релизом и быть новее установленной (защита от отката). Версия сравнивается с приложением на диске: если его заменили, пока оно было открыто, Nukero попросит перезапуска, а не предложит «обновиться» на старый релиз. После обновления приложение предложит синхронизировать системные компоненты через Touch ID.

#### Вариант Б: Сборка из исходников
```bash
git clone https://github.com/KoraVex/nukero.git Nukero
cd Nukero

# Обязательно: те же закреплённые и проверенные по SHA-256 sing-box и Xray, что в релизе
scripts/fetch-third-party.sh third_party arm64

# Сборка и установка /Applications/Nukero.app (заодно собирает nukero-awg закреплённым
# Go-тулчейном из scripts/fetch-build-tools.sh: он кешируется в ~/Library/Caches/Nukero/build-tools/)
./app/NukeroApp/build_app.sh

# Установка системных демонов, PF, CLI и hardened sudoers (nukero-awg берётся из собранного приложения)
sudo ./install.sh
```

> **После самой первой установки**: выйдите из сеанса macOS или перезагрузите Mac, чтобы активные сессии сбросили кэшированную группу `888(nukero)`. Если в `xray.json` остался шаблон `REPLACE_WITH_UUID`, установщик оставит защиту выключенной (`desired_state=off`) до настройки сервера.

### 3. Последующие обновления (в 1 клик или из терминала)
- **Из приложения**: нажмите **«Обновление…»** в боковой панели (скачивает готовый релиз с GitHub или собирает из локального репозитория). При включённой защите демоны перезапускаются на пару секунд; Kill-Switch при этом остаётся включённым.
- **Из терминала**:
  ```bash
  ./update.sh --relaunch
  ```
  Если приложение открыто, `update.sh` перезапустит его после замены и без `--relaunch`.

---

## 💻 Управление через CLI (`nukero`)

| Команда | Описание |
|---|---|
| `nukero status [--json] [--fast]` | Статус безопасности (`isProtectionOn`, `pfActive`, `utunActive`, `coresAlive`, `netwatchActive`, `captivePauseActive`), конфликтов (`conflictingTunnels`, `foreignSystemProxies`, `conflictingDns`, `dnsWarnings`), демонов, `utun99`, Clash API, `pauseUntil` и блок `failover` (настройка и состояние автопереключения). |
| `sudo nukero on [--force]` | Проверка на конфликтующие VPN-туннели/прокси/FakeIP DNS (`--force` обходит), подготовка конфигов, запись `desired_state=on`, армирование PF, сброс старых PF-состояний (`pfctl -k`), ротация логов, запуск Xray/sing-box, синхронизация DNS `1.1.1.1`. |
| `sudo nukero off` | Сброс PF (до снятия токена `-X`), остановка и `launchctl disable` для `sing-box` и движка (`Xray`/`AmneziaWG`), запись `desired_state=off`, восстановление исходного DNS. Итог сверяется с ядром и списком процессов: если якорь PF ещё взведён или демон жив, код выхода `1` и строка `[!]` с причиной. |
| `sudo nukero pause <300\|900>` | Режим авторизации Wi-Fi (Captive Portal): сохраняет PF-блокировку `GID 888/889/890`, восстанавливает DHCP DNS, следит за `captive.apple.com` и сном с `pause_token`. |
| `sudo nukero resume-if-expired` | Немедленный возврат защиты, если время `pause_until` уже истекло. |
| `sudo nukero dns-sync` | Идемпотентная синхронизация DNS (`1.1.1.1`) на активных физических `en*`-интерфейсах (`flush_dns_cache` только при изменениях). |
| `sudo nukero test [--json]` | 16-точечный активный аудит утечек (`PASS`/`DEGRADED`/`UNKNOWN`/`FAIL`: PF, GID 888/889/890, DNS, IPv6, `utun99`, `netwatch`, сессия `getgroups()`, конфликтующие VPN/прокси/FakeIP DNS, LAN-барьер). |
| `nukero explain <target> [--json]` | Static Policy разбор маршрутизации (PF/GID + `rules.json` + перекрытые правила) для домена, URL или приложения. |
| `sudo nukero logs --json` | Последние 150 строк логов (быстрый `seek` с конца) + `pfctl`/`scutil --dns`/`ifconfig utun99` с маскированием секретов. |
| `sudo nukero rules get` | Вывод текущего `rules.json`. |
| `sudo nukero rules apply [--stdin \| <path>]` | Валидация и атомарное применение `rules.json` с откатом на `.bak`. |
| `sudo nukero lan status [--json]` | Статус опционального LAN allowlist (`GID 888`), активная таблица PF и `default_gateway`. |
| `sudo nukero reference acquire --yes [--json]` / `reference clear` | Явный эталон: ваш реальный IPv4 запрашивается у `api.ipify.org` через воркер GID 890 (адрес уходит внешнему сервису, поэтому нужен `--yes`). Хранится в `/var/run/nukero/reference_ip.json` (`0600`), до 1 часа, сбрасывается при смене сети. Без эталона проверки выхода (11, 12) дают `UNKNOWN`; автоматически он не запрашивается. |
| `sudo nukero lan discover [--json]` | Read-only поиск локальных RFC1918 Wi-Fi устройств (ARP + QU mDNS `224.0.0.251:5353` + OUI + порты `5555/8008/8009/22/80/443`, до `/24`). |
| `sudo nukero lan apply [--stdin \| <path>]` | Валидация RFC1918 IPv4, атомарное обновление `lan_allow.json` / `gid888_lan_allow.txt`, `pfctl -T replace`/`-T flush` и `pfctl -k` с откатом. |
| `sudo nukero server list [--json]` | Список настроенных upstream-профилей. |
| `sudo nukero server ping --json` | Сквозной HTTPS URL-test (`generate_204`, задержка — второй запрос в том же соединении, как unified delay) для Xray (активный через `127.0.0.1:18089`, остальные батчем в эфемерном `nukero-xray` с `sockopt.interface`) и handshake RTT для AmneziaWG через `GID 890` в обход `utun99`. |
| `sudo nukero failover on\|off` · `sudo nukero failover failback on\|off` · `sudo nukero failover backups --stdin` · `nukero failover [status] [--json]` | Настройка автопереключения, которое выполняет `nukero-netwatch` (по умолчанию включено), автовозврата на основной сервер (по умолчанию включён, осторожный), порядка и исключений запасных серверов (`{"order": [id] | null, "excluded": [id]}`) и текущее состояние. |
| `sudo nukero server sync-pf` | Прямой UDP DNS ре-синк релея (`GID 890`) и обновление `nukero/egress` (+ `sing-box.json` при смене IP). |
| `sudo nukero server import [--stdin \| <path>]` | Импорт сервера в любом поддерживаемом формате: `vless://`, `trojan://` (TLS/Reality), `hysteria2://`/`hy2://` (Salamander, port hopping `mport=` или `host:20000-30000`), `socks5://`/`http://`, `vmess://` (v2rayN base64-JSON и URL-форма, только AEAD — `alterId 0`), `ss://` (SIP002 и старый base64; шифры AEAD и 2022, без плагинов), ключ Amnezia `vpn://`, конфигурация WireGuard или AmneziaWG (`.conf`, хуки `PostUp`/`PostDown` не исполняются; без параметров маскировки профиль считается WireGuard) или Xray JSON; формат определяется автоматически. JSON `{"config": "...", "name": "..."}` на stdin задаёт название профиля (у `.conf` своего названия нет; при импорте из файла `.conf` профиль называется по имени файла). |
| `sudo nukero server import-vless [--stdin \| <path>]` | Прежнее имя `server import` (для совместимости). |
| `sudo nukero server activate [--stdin \| <id>]` | Транзакционное переключение активного сервера с проверкой `18088/18089/utun99` (или offline без запуска демонов) и откатом при сбое. |
| `sudo nukero server delete [--stdin \| <id>]` | Удаление неактивного профиля сервера. |
| `sudo nukero server update [--stdin \| <path>]` | Обновление из сырого Xray JSON с синхронизацией в `servers.json`; JSON `{"id": "...", "config": "..."}` заменяет конфигурацию указанного профиля (любой формат) с сохранением его ID и имени; `{"id": "...", "name": "..."}` переименовывает профиль (1–64 символа, туннель не перезапускается); `{"id": "...", "antiDpi": {...}}` включает или выключает TLS Fragment / UDP Noise с предпроверкой связи (`"force": true` — без неё). |
| `nukero run [--no-socks] <команда...>` | Запуск команды в изолированной песочнице `GID 888` (`nukero-exec`; раздельные профили для Cursor и VS Code; `--no-socks` убирает `ALL_PROXY`). |
| `nukero shell [--no-socks]` | Интерактивная защищённая оболочка `GID 888`. |
| `nukero watch [--interval <сек>]` | Консольный мониторинг состояния локального прокси (по умолчанию каждые 5с). |
| `sudo nukero server export --stdin` | Экспорт профиля (`uri`, `awg-conf`, `xray-json`) через пароль администратора (намеренно отсутствует в `sudoers`). |
| `sudo nukero backup <export\|restore> --stdin` | Зашифрованный бэкап `.nukero-backup` (AES-256-GCM + PBKDF2-HMAC-SHA256 ≥ 600 000 итераций; через пароль администратора). |

### ⚡ Автоматизация через Apple Shortcuts («Команды»)

Вместо отдельных App Intents можно управлять Nukero из стандартного приложения **Команды (Shortcuts)** и Spotlight через действие **«Запустить shell-скрипт»**:
- Включить защиту: `sudo -n /usr/local/bin/nukero on`
- Выключить защиту: `sudo -n /usr/local/bin/nukero off`
- Пауза Wi-Fi (5 мин): `sudo -n /usr/local/bin/nukero pause 300`

Эти команды входят в точный белый список `/etc/sudoers.d/nukero` и выполняются мгновенно без ввода пароля.

---

## 🧪 Тестирование и удаление

```bash
# 1. Контрактные тесты shell-скриптов и конфигов (как в CI; живые test_launcher.py и test_proxy.py без включённой защиты пропускаются)
python3 -m unittest discover -s tests -v

# 2. Swift unit- и контрактные тесты и Release-сборка (NukeroApp + nukero-cli + nukero-netwatch + nukero-probe)
swift test --package-path app/NukeroApp
swift build --package-path app/NukeroApp -c release --arch arm64

# 3. Go-тесты движка AmneziaWG (закреплённый Go-тулчейн; полный набор проверок — CONTRIBUTING.md)
(cd src/awg && T="$(source ../../scripts/backend-common.sh && nukero_ensure_build_tools_dir "$PWD/../..")" && PATH="$T/go/bin:$PATH" GOTOOLCHAIN=local GOMODCACHE="$T/gomod" GOCACHE="$T/gocache" go test -race ./...)

# 4. Живой 16-точечный аудит безопасности
sudo nukero test

# 5. Полное удаление (останавливает приложение/watcher, выгружает LaunchDaemons/Agent и сохраняет бэкап servers.json в ~/.nukero-backup/)
sudo ./uninstall.sh
```

## 📦 Сторонние компоненты
Готовый релиз содержит немодифицированные бинарники из официальных релизов (точные версии, ссылки и SHA-256 — в `Contents/Resources/backend/third_party/VERSIONS` и описании релиза; тексты лицензий — в `third_party/LICENSES/`):
- [sing-box](https://github.com/SagerNet/sing-box) — GPL-3.0-or-later; исходный код соответствующей версии доступен по тегу в репозитории проекта.
- [Xray-core](https://github.com/XTLS/Xray-core) — MPL-2.0.
- `nukero-awg` собирается из `src/awg` (MIT) и статически включает [amneziawg-go](https://github.com/amnezia-vpn/amneziawg-go) (MIT), [gVisor](https://github.com/google/gvisor) (Apache-2.0) и модули `golang.org/x` (BSD-3-Clause); полный текст лицензий — в `third_party/LICENSES/nukero-awg.THIRD_PARTY.txt`.
