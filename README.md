<p align="center">
  <img src="docs/assets/social-preview.png" alt="Nukero — VPN для macOS, который не моргает: kill-switch в ядре, без утечек IP и DNS" width="840" />
</p>

<h1 align="center">Nukero</h1>

<p align="center">
  <strong>VPN для macOS, который не моргает.</strong><br />
  Упал туннель — интернет закрыт. Настоящий IP, DNS и IPv6 не утекают ни на миг: ни при сне, ни при смене Wi-Fi, ни при сбое.
</p>

<p align="center">
  <b>Русский</b> · <a href="README.en.md">English</a>
</p>

<p align="center">
  <a href="https://github.com/KoraVex/nukero/releases/latest">
    <img src="https://img.shields.io/github/v/release/KoraVex/nukero?style=flat-square&color=CF2674&label=release" alt="Latest Release" />
  </a>
  <a href="https://github.com/KoraVex/nukero/actions/workflows/ci.yml">
    <img src="https://img.shields.io/github/actions/workflow/status/KoraVex/nukero/ci.yml?branch=main&style=flat-square&label=CI" alt="CI Status" />
  </a>
  <a href="https://koravex.github.io/nukero/">
    <img src="https://img.shields.io/badge/macOS-14%2B%20Apple%20Silicon-1D1A4A?style=flat-square&logo=apple&logoColor=white" alt="macOS 14+ Apple Silicon" />
  </a>
  <a href="LICENSE">
    <img src="https://img.shields.io/github/license/KoraVex/nukero?style=flat-square&color=5A4FD8" alt="MIT License" />
  </a>
  <a href="https://github.com/KoraVex/nukero/releases/latest">
    <img src="https://img.shields.io/github/downloads/KoraVex/nukero/total?style=flat-square&color=8F8DF7&label=downloads" alt="Downloads" />
  </a>
</p>

### Установка — одна команда

```bash
curl -fsSL https://github.com/KoraVex/nukero/releases/latest/download/install-app.sh | bash
```

Без `sudo`, Homebrew и Python: скрипт берёт последний релиз, проверяет подпись **Ed25519** и **SHA-256** и ставит `Nukero.app` в `/Applications`. Дальше приложение само проведёт через настройку: Touch ID → ссылка на сервер или подписку → «Включить». Другие способы — в разделе [Быстрый старт](#-быстрый-старт-и-обновление).

### Что вы получаете

- **Ноль утечек, а не «почти ноль».** Kill-switch живёт в ядре macOS (`Packet Filter`), а не в приложении: даже если VPN упал или процесс завис, трафик мимо туннеля не уйдёт. Если PF выключит чужая программа, Nukero включит его обратно за 15 секунд.
- **Все популярные протоколы в одном окне.** VLESS Reality, Trojan, VMess, Shadowsocks, Hysteria 2 (движок Xray) и WireGuard / AmneziaWG 3.1 (свой движок). Сервер добавляется ссылкой, ключом `vpn://`, файлом `.conf`, QR-кодом или подпиской.
- **Сервер упал — переключение само.** Фоновая служба чинит туннель и уходит на запасной сервер, даже когда окно приложения закрыто.
- **Российские сервисы — напрямую, остальное — через VPN.** Готовые наборы правил для сайтов и программ: Госуслуги и банки без VPN, AI-сервисы только через туннель. Звонки и игры (UDP) тоже идут через туннель.
- **Ничего не ломается.** AirDrop, Continuity и Xcode ↔ iPhone работают при включённой защите.
- **Проверка в один клик.** 16 проверок утечек простыми словами и обезличенный отчёт для поддержки.
- **Бесплатно и открыто.** MIT, нативное SwiftUI-приложение на русском, английском и китайском, обновления с проверкой подписи.

<p align="center">
  <a href="#-почему-nukero">Почему Nukero</a> ·
  <a href="#-быстрый-старт-и-обновление">Быстрый старт</a> ·
  <a href="ARCHITECTURE.md">Архитектура</a> ·
  <a href="CHANGELOG.md">История версий</a> ·
  <a href="SECURITY.md">Безопасность</a> ·
  <a href="CONTRIBUTING.md">Участие</a>
</p>

> Для разработчиков — [ARCHITECTURE.md](ARCHITECTURE.md) • [SECURITY.md](SECURITY.md) • [CONTRIBUTING.md](CONTRIBUTING.md). Технически Nukero — герметичный контур **Fail-Closed**: весь трафик, не проходящий через `utun99` или авторизованный узел `<ip>:<port>` в sub-anchor `nukero/egress`, сбрасывается ядром macOS. Текущая версия — в [VERSION](VERSION), изменения — в [CHANGELOG.md](CHANGELOG.md).
---

## 📌 В чём проблема («Моргание VPN»)?

1. **Микроразрывы туннеля**: при реконнекте, выходе из сна или смене сети (`Wi-Fi ↔ USB-модем`) туннель кратковременно падает.
2. **Мгновенный fallback**: сетевой стек macOS переводит маршрут по умолчанию на физический интерфейс (`en0`/`en5`).
3. **Утечка IPv6 и DNS**: `mDNSResponder` отправляет запросы на локальный DNS роутера (RFC1918), а браузеры и Swift-приложения при наличии IPv6 обходят IPv4-туннель по Happy Eyeballs.
4. **Итог**: компрометация сессий, сброс OAuth и блокировка аккаунтов AI-сервисов.

---

## 🛡️ Почему Nukero?

| Сценарий | Обычный VPN-клиент | Nukero |
|---|---|---|
| **Сон / смена Wi-Fi / падение прокси** | На долю секунды трафик уходит напрямую через `en0` («моргание VPN») | Ядро XNU `PF` держит жёсткий **Fail-Closed** барьер; утечка невозможна даже при краше демона; если PF выключит другая программа, `nukero-netwatch` за 15 с включит его снова |
| **IPv6 Happy Eyeballs & DNS** | Браузеры и `mDNSResponder` обходят IPv4-туннель | Полная блокировка публичного IPv6 и локального DNS `:53/:853` на уровне `PF` + DoH через туннель |
| **Протоколы и обход блокировок** | Обычно один движок или ручные конфиги | Два изолированных движка в одном клиенте: **Xray-core** (VLESS Reality, Trojan, VMess, SS, Hysteria 2 с port hopping) и **AmneziaWG 3.1 / WireGuard**; защита от DPI (TLS Fragment, UDP Noise) включается для отдельного сервера |
| **Отказ сервера** | Приходится вручную искать рабочий узел | Фоновая служба `nukero-netwatch` сама чинит туннель и переключается на резервный сервер (даже с закрытым окном) |
| **AirDrop и Xcode ↔ iPhone** | Часто ломаются жёстким kill-switch | Разрешён только link-local `fe80::/10` и ULA `fd00::/8` (без DNS и без выхода в публичный IPv6) |
| **Установка и обновления** | Homebrew, Python или неподписанные архивы | 1 команда без Homebrew и Python; релизы проверяются подписью **Ed25519** и **SHA-256** |

---

## 🖥️ Нативное macOS-приложение `Nukero.app`

Приложение на SwiftUI (macOS 14+) живёт в `/Applications/Nukero.app`: основное окно с разделами в боковой панели и значок-щит в строке меню. Интерфейс на русском, английском и упрощённом китайском (по умолчанию — язык системы). Все изменения системы приложение делает через CLI `nukero` с точным списком команд в `sudoers`.

1. **Строка меню**: переключатель защиты, активный сервер с выходным IP и быстрым выбором другого сервера, кнопка настроек (с отметкой доступного обновления) и меню `•••` с паузой для входа в Wi-Fi и «Проверить соединение» (задержка через живой туннель `127.0.0.1:18089`, без прав администратора). **Пауза Wi-Fi (Captive Portal)** на 5 минут держит `GID 888/889/890` закрытыми, ведёт обратный отсчёт и сама возвращает защиту, когда `captive.apple.com` отвечает или Mac засыпает.
2. **«Обзор»**: состояние защиты и её переключатель, сервер, выходной IP и время сессии; карточка «Интернет» — скорость и трафик за сессию по программам; карточка «Безопасность» — итог последней проверки утечек по четырём группам («Без VPN интернет закрыт», «Адреса сайтов не утекают», «Каждая часть работает в своей клетке», «Сайты видят сервер, а не вас»), предупреждение об остановившемся компоненте, автопереключение и порядок запасных серверов; короткие сводки ваших правил и подписки активного сервера. Баннеры появляются только при конфликтах с другими VPN, окончании подписки, сбоях и необходимости установить или обновить системные компоненты.
3. **«Серверы»**: группы «Свои серверы» и по одной на подписку (сворачиваются и переставляются), активный сервер закреплён сверху, полоса автопереключения. **«Добавить сервер»** (сервер добавляется и подключается удержанием кнопки «Подключить») принимает в одном поле ссылку `vless://`, `trojan://`, `vmess://`, `ss://`, `hysteria2://`/`hy2://`, `socks5://`/`http://`, ключ Amnezia `vpn://`, конфигурацию WireGuard/AmneziaWG (`.conf`), JSON Xray, обёртку Happ `happ://add/…`, URL подписки или QR-код — вставкой, файлом или перетаскиванием; режим **«Вручную»** собирает VLESS, Trojan, Shadowsocks или Hysteria 2 по полям и отдаёт ссылку в тот же импорт. Если провайдер сообщает о переезде подписки (`new-url`, `new-domain`, `fallback-url`), карточка подписки предлагает новый адрес — он меняется только после согласия и успешной загрузки ([ADR 0005](docs/adr/0005-subscriptions.md)). В меню сервера: «Переименовать…», «Заменить конфигурацию…», «Защита от DPI…» (TLS Fragment для TCP, UDP Noise для Hysteria 2 — с предпроверкой связи), «Экспортировать / QR…». Пинг идёт в обход `utun99` (`GID 890` + `IP_BOUND_IF`); у AmneziaWG — настоящее рукопожатие, а активный сервер оценивается по свежести рукопожатия демона. **Автопереключение** ведёт фоновая служба `nukero-netwatch`, поэтому оно работает и при закрытом приложении ([ADR 0001](docs/adr/0001-failover-in-netwatch.md)).
4. **«Приложения»**: только исключения — программы, которые идут мимо VPN или которым запрещена сеть (`process_path_regex` для `.app`, `process_path` для CLI); остальные идут через туннель. Правило применяется сразу, рядом — трафик программы за сессию. В свёрнутом разделе — **доступ песочницы `GID 888` к устройствам локальной сети**: отдельные RFC1918 IPv4 (роутер, ТВ-приставка) с поиском в текущей сети (`nukero lan discover --json`), DNS `:53/:853` при этом закрыт.
5. **«Сайты и домены»**: одна страница — наборы (*AI-сервисы через туннель*, *Сервисы РФ напрямую*, *UDP через туннель*, *Блокировка QUIC*, *Блокировка рекламы*), одно поле, чтобы найти или добавить сайт, сайты сгруппированы по режиму и применяются сразу; IP-правила и DNS (DoH). **Профили правил**: встроенные режимы, свои снимки, импорт и экспорт JSON и импорт профиля маршрутизации Happ с предпросмотром — что перенесено и что нет (режим «всё напрямую, кроме списка» не применяется никогда). Профилем можно **поделиться ссылкой `nukero://rules…` или QR-кодом** — без серверов и ключей; перед сохранением чужого профиля окно показывает, что изменится.
6. **«Монитор трафика»**: какие программы сейчас пользуются интернетом и каким путём (данные Clash API `127.0.0.1:9090`, поток закрывается при уходе со вкладки). Программа раскрывается до сайтов; у каждой строки — путь (туннель, напрямую, блок) и меню `⋯`: сменить путь одним действием с возможностью отменить, «Почему этим путём?», разорвать соединения. Список замирает, пока курсор над ним. **«История трафика»** — объём за 7 или 30 дней (всего, через VPN, напрямую, по серверам) по счётчикам sing-box; хранится только на этом Mac, без сайтов, адресов и программ.
7. **«Диагностика и логи»**: **«Проверка защиты»** — 16 проверок `nukero test --json` простыми словами в четырёх группах с общим итогом; проверки выхода сравнивают адрес туннеля с вашим настоящим IP только после явного согласия. **«Журналы»** — sing-box, движок Xray или AmneziaWG, `nukero-netwatch` и PF: уровни, подсказки к частым записям, свёртка повторов, поиск, копирование; секреты маскируются (`SecretRedactor`). **«Отчёт для поддержки…»** сохраняет обезличенный текстовый отчёт (адреса серверов, локальные IP и сети Wi-Fi заменены).
8. **«Настройки»**: «Основное» — запуск при входе, язык (после перезапуска, защита не прерывается), глобальная горячая клавиша, адрес и время ожидания для пинга серверов; «Вид» — тема, значок в Dock, сдержанные анимации, скорость в строке меню; «Уведомления» — обрыв туннеля, автопереключение, окончание подписки; «Данные» — зашифрованная резервная копия, история трафика (выключатель и очистка), автоотправка отчётов о сбоях, отзыв, повтор знакомства и **удаление Nukero**; «О программе» — версия, обновления, автопроверка обновлений, исходный код и лицензии компонентов.
9. **Обновления** («Настройки → О программе»; при доступном обновлении у пункта «Настройки» в боковой панели появляется отметка): готовый релиз с GitHub проверяется подписью **Ed25519** и **SHA-256**, откат версии запрещён, замена в `/Applications` атомарна; при изменении системной части приложение предлагает обновить её через Touch ID (`install.sh --backend-only`). При наличии локального репозитория — пересборка через `update.sh`. Подробности — [docs/development/build-and-release.md](docs/development/build-and-release.md).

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
- **Из приложения**: откройте **«Настройки → О программе → Обновления»** (скачивает готовый релиз с GitHub или собирает из локального репозитория). При включённой защите демоны перезапускаются на пару секунд; Kill-Switch при этом остаётся включённым.
- **Из терминала**:
  ```bash
  ./update.sh --relaunch
  ```
  Если приложение открыто, `update.sh` перезапустит его после замены и без `--relaunch`.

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
| `sudo nukero server ping --json [--stdin]` | Сквозной HTTPS URL-test (`generate_204`, задержка — второй запрос в том же соединении, как unified delay) для Xray; `--stdin` принимает `{"target":"gstatic|cloudflare","timeoutSec":5..15}` (активный через `127.0.0.1:18089`, остальные батчем в эфемерном `nukero-xray` с `sockopt.interface`) и handshake RTT для AmneziaWG через `GID 890` в обход `utun99`. |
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

# 5. Полное удаление из терминала (то же делает «Настройки → Данные → Удалить Nukero…»; бэкап servers.json сохраняется в ~/.nukero-backup/)
sudo ./uninstall.sh
```

## 📦 Сторонние компоненты
Готовый релиз содержит немодифицированный Xray-core из официального релиза и `sing-box`, собранный воспроизводимо из неизменённых исходников официального тега с минимальным набором build tags ([ADR 0006](docs/adr/0006-custom-singbox-build.md)) (точные версии, ссылки и SHA-256 — в `Contents/Resources/backend/third_party/VERSIONS` и описании релиза; тексты лицензий — в `third_party/LICENSES/`):
- [sing-box](https://github.com/SagerNet/sing-box) — GPL-3.0-or-later; исходный код соответствующей версии доступен по тегу в репозитории проекта.
- [Xray-core](https://github.com/XTLS/Xray-core) — MPL-2.0.
- `nukero-awg` собирается из `src/awg` (MIT) и статически включает [amneziawg-go](https://github.com/amnezia-vpn/amneziawg-go) (MIT), [gVisor](https://github.com/google/gvisor) (Apache-2.0) и модули `golang.org/x` (BSD-3-Clause); полный текст лицензий — в `third_party/LICENSES/nukero-awg.THIRD_PARTY.txt`.
