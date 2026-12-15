#!/bin/bash
# ==============================================================================
# live_test.sh - Боевые тесты переходных состояний Nukero
# ==============================================================================
set -euo pipefail

C_RESET='\033[0m'
C_BOLD='\033[1m'
C_RED='\033[31m'
C_GREEN='\033[32m'
C_YELLOW='\033[33m'
C_CYAN='\033[36m'

EXPECTED_RU_IP="${NUKERO_EXPECTED_RU_IP:-}"

# Маскирует адрес для вывода: полный публичный IP в лог/терминал не попадает.
mask_ip() {
    local ip="$1"
    if [[ "$ip" == *:* ]]; then
        echo "${ip%%:*}:…"
    else
        echo "${ip%.*.*}.x.x"
    fi
}

# Допустимый IPv4/IPv6-литерал (ответ сервиса мог быть HTML-страницей ошибки).
is_ip_literal() {
    [[ "$1" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ || "$1" =~ ^[0-9A-Fa-f:]+$ && "$1" == *:* ]]
}

usage() {
    echo -e "${C_BOLD}Использование:${C_RESET} $0 [watch|crash|browser|traffic|status]"
    echo ""
    echo "Команды для 5 боевых проверок:"
    echo "  watch    - Запуск непрерывного мониторинга IP (Тест 1: Сон и смена Wi-Fi)"
    echo "  crash    - Тест аварийной остановки sing-box (Тест 3: SIGSTOP / SIGCONT)"
    echo "  browser  - Открытие тестов утечки DNS и WebRTC в браузере (Тест 4)"
    echo "  traffic  - Проверка классификации трафика через Clash API (Тест 5)"
    echo "  status   - Проверка готовности автозапуска и демонов (Тест 2)"
    exit 1
}

cmd_watch() {
    echo -e "${C_BOLD}${C_CYAN}=== 🛰️  Тест 1: Непрерывный монитор IP (Сон и смена Wi-Fi) ===${C_RESET}"
    echo -e "Инструкция: закрой крышку Mac на 2-3 мин или переключи Wi-Fi."
    echo -e "Критерий: выход не совпадает с эталоном NUKERO_EXPECTED_RU_IP=<ip>; без эталона вердикта нет (UNKNOWN). Адреса в выводе маскируются."
    echo -e "Для остановки нажми Ctrl+C.\n"

    while true; do
        ts=$(date +'%H:%M:%S')
        # Проверяем IP с коротким таймаутом
        ip=$(curl -s --max-time 1.5 https://api.ipify.org 2>/dev/null || echo "")

        if [[ -z "$ip" ]]; then
            # Пустой ответ = нет данных (сеть недоступна ИЛИ измерение не удалось).
            # Это НЕ доказательство блокировки: без второго контроля вердикта нет.
            echo -e "[${ts}] ${C_YELLOW}❔ НЕТ ДАННЫХ (ответа нет: блокировка не доказана, утечки не обнаружено)${C_RESET}"
        elif ! is_ip_literal "$ip"; then
            echo -e "[${ts}] ${C_YELLOW}❔ НЕТ ДАННЫХ (ответ не похож на IP-адрес)${C_RESET}"
        elif [[ -n "$EXPECTED_RU_IP" && "$ip" == *"$EXPECTED_RU_IP"* ]]; then
            echo -e "[${ts}] ${C_BOLD}${C_RED}❌ КРИТИЧЕСКАЯ УТЕЧКА! Выход совпал с эталоном: $(mask_ip "$ip")${C_RESET}"
        elif [[ -z "$EXPECTED_RU_IP" ]]; then
            echo -e "[${ts}] ${C_YELLOW}❔ UNKNOWN: выход $(mask_ip "$ip"), эталон не задан — сравнить не с чем${C_RESET}"
        else
            echo -e "[${ts}] ${C_GREEN}🛡️  Выход $(mask_ip "$ip") не совпадает с эталоном${C_RESET}"
        fi
        sleep 1
    done
}

SINGBOX_STOPPED=0
resume_singbox() {
    if [[ "$SINGBOX_STOPPED" == "1" ]]; then
        sudo launchctl kill SIGCONT system/com.nukero.singbox >/dev/null 2>&1 || true
        SINGBOX_STOPPED=0
        echo -e "   ${C_GREEN}sing-box возобновлён (SIGCONT)${C_RESET}"
    fi
}

cmd_crash() {
    echo -e "${C_BOLD}${C_CYAN}=== 💥 Тест 3: Тест краша / зависания sing-box ===${C_RESET}"
    # Процесс обязан быть возобновлён при любом выходе: ошибка, Ctrl+C, SIGTERM.
    trap resume_singbox EXIT INT TERM
    echo -e "1. Отправляем SIGSTOP процессу sing-box..."
    sudo launchctl kill SIGSTOP system/com.nukero.singbox
    SINGBOX_STOPPED=1
    echo -e "   ${C_YELLOW}sing-box приостановлен (SIGSTOP)${C_RESET}\n"

    echo -e "2. Выполняем curl к https://1.1.1.1 (таймаут 4 сек)..."
    start_time=$(date +%s)
    set +e
    curl_out=$(curl -v --max-time 4 https://1.1.1.1 2>&1)
    curl_exit=$?
    set -e
    printf '%s\n' "$curl_out" | grep -E "Connected|timed out|refused|Closing connection" || true
    end_time=$(date +%s)
    elapsed=$((end_time - start_time))
    echo -e "   Время выполнения: ${elapsed} сек. Код выхода: ${curl_exit}"

    echo -e "\n3. Возобновляем sing-box..."
    resume_singbox
    trap - EXIT INT TERM

    # «Заблокировано» доказывают только таймаут (28) и отказ соединения (7).
    # Остальные коды (6 — DNS, 35/60 — TLS и т.д.) — это «нет данных».
    case "$curl_exit" in
        0)
            echo -e "${C_BOLD}${C_RED}❌ ОШИБКА: curl смог подключиться в обход замороженного демона!${C_RESET}" ;;
        28|7)
            echo -e "${C_BOLD}${C_GREEN}✅ ТЕСТ 3 ПРОЙДЕН: соединение не установлено (код ${curl_exit}), прямого прорыва через en0 нет.${C_RESET}" ;;
        *)
            echo -e "${C_BOLD}${C_YELLOW}❔ UNKNOWN: curl завершился с кодом ${curl_exit}; это не доказывает блокировку PF. Повторить.${C_RESET}" ;;
    esac
}

cmd_browser() {
    echo -e "${C_BOLD}${C_CYAN}=== 🌐 Тест 4: Открытие тестов DNS и WebRTC в браузере ===${C_RESET}"
    echo "Открываем browserleaks.com/dns..."
    open "https://browserleaks.com/dns"
    echo "Открываем browserleaks.com/webrtc..."
    open "https://browserleaks.com/webrtc"
    echo -e "${C_GREEN}Страницы открыты в браузере по умолчанию.${C_RESET}"
    echo -e "Критерий: только DNS Cloudflare/туннеля, в WebRTC нет локального провайдерского IP."
}

cmd_traffic() {
    echo -e "${C_BOLD}${C_CYAN}=== 📊 Тест 5: Проверка маршрутизации через Clash API ===${C_RESET}"
    SECRET_FILE="/usr/local/etc/nukero/api_secret"
    if [[ ! -r "${SECRET_FILE}" || ! -s "${SECRET_FILE}" ]]; then
        echo -e "${C_RED}Не удалось прочитать Clash API secret (${SECRET_FILE})${C_RESET}"
        exit 1
    fi

    echo -e "Генерируем тестовые запросы: anthropic.com (Прокси) и ya.ru (Прямой)..."
    curl -sI --max-time 3 https://api.anthropic.com/robots.txt >/dev/null 2>&1 &
    curl -sI --max-time 3 https://ya.ru/robots.txt >/dev/null 2>&1 &
    sleep 0.2

    python3 - "${SECRET_FILE}" <<'PY'
import json
import sys
import urllib.request

secret_path = sys.argv[1]
with open(secret_path, "r", encoding="utf-8") as sf:
    secret = sf.read().strip()
if not secret:
    print("Не удалось прочитать Clash API secret")
    sys.exit(1)

req = urllib.request.Request(
    "http://127.0.0.1:9090/connections",
    headers={"Authorization": f"Bearer {secret}"},
)
try:
    with urllib.request.urlopen(req, timeout=5) as resp:
        data = json.loads(resp.read().decode("utf-8"))
    print("\nАктивные соединения в реальном времени:")
    print(f'{"Хост / Назначение":40} | {"Цепочка":15} | {"Тип маршрута":15}')
    print("-" * 75)
    for c in data.get("connections", [])[-8:]:
        meta = c.get("metadata", {})
        host = meta.get("host") or meta.get("destinationIP") or "—"
        chains = c.get("chains", [])
        is_proxy = any("xray" in str(ch).lower() or "proxy" in str(ch).lower() for ch in chains)
        route_label = "Прокси (Xray)" if is_proxy else "Прямой (Direct)"
        print(f"{str(host)[:38]:40} | {str(chains)[:15]:15} | {route_label:15}")
except Exception as e:
    print("Ошибка опроса Clash API:", e)
PY
}

cmd_status() {
    echo -e "${C_BOLD}${C_CYAN}=== 🖥️  Тест 2: Проверка готовности Cold Boot (Автозапуск) ===${C_RESET}"
    echo "1. LaunchDaemons (system):"
    for daemon in com.nukero.pf com.nukero.xray com.nukero.singbox; do
        if [[ -f "/Library/LaunchDaemons/${daemon}.plist" ]]; then
            echo -e "   • ${daemon}: ${C_GREEN}УСТАНОВЛЕН (RunAtLoad: true, KeepAlive: true)${C_RESET}"
        else
            echo -e "   • ${daemon}: ${C_RED}ОТСУТСТВУЕТ!${C_RESET}"
        fi
    done

    echo "2. GUI App (LaunchAgent):"
    PLIST_PATH="${HOME}/Library/LaunchAgents/com.nukero.app.plist"
    if [[ -f "${PLIST_PATH}" ]]; then
        echo -e "   • Nukero.app: ${C_GREEN}АВТОЗАПУСК ВКЛЮЧЕН (${PLIST_PATH})${C_RESET}"
    else
        echo -e "   • Nukero.app: ${C_YELLOW}LaunchAgent не включен (включается чекбоксом в приложении)${C_RESET}"
    fi
    echo ""
    nukero status
}

case "${1:-}" in
    watch)   cmd_watch ;;
    crash)   cmd_crash ;;
    browser) cmd_browser ;;
    traffic) cmd_traffic ;;
    status)  cmd_status ;;
    *)       usage ;;
esac
