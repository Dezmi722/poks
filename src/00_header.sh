#!/usr/bin/env bash
# ==============================================================================
# POKS Exam Orchestrator — МДК 02.02 (Демоэкзамен 2027, Модули 1–2 = 51 балл)
# Target OS: Debian GNU/Linux 13 (Trixie) | 7 VMs in PNETLab
# Nodes: ISP, HQ-RTR, BR-RTR, BR-FW, HQ-SRV, BR-SRV, HQ-CLI
# ==============================================================================

set -Eeuo pipefail
umask 077

readonly POKS_VERSION="1.0.0"
SELF_SCRIPT_PATH="$(readlink -f "${BASH_SOURCE[0]}" 2>/dev/null || printf '%s' "${BASH_SOURCE[0]}")"
readonly SELF_SCRIPT_PATH

# --- Topology & Addressing Constants (strictly per Exam Spec Table 1) ---------
readonly DOMAIN_LOWER="au-team.irpo"
readonly DOMAIN_REALM="AU-TEAM.IRPO"
readonly DOMAIN_SHORT="AU-TEAM"

readonly IP_ISP_HQ="172.16.1.1"
readonly IP_ISP_BR="172.16.2.1"

readonly IP_HQRTR_WAN="172.16.1.2"
readonly IP_HQRTR_V100="192.168.100.1"
readonly IP_HQRTR_V200="192.168.200.1"
readonly IP_HQRTR_V999="192.168.99.1"
readonly IP_HQRTR_GRE="10.10.10.1"

readonly IP_BRRTR_WAN="172.16.2.2"
readonly IP_BRRTR_LAN="172.16.10.1"
readonly IP_BRRTR_GRE="10.10.10.2"

readonly IP_BRFW_WAN="172.16.10.2"
readonly IP_BRFW_LAN="172.16.20.1"

readonly IP_HQSRV="192.168.100.2"
readonly IP_BRSRV="172.16.20.2"
readonly IP_HQCLI="192.168.200.2"

# --- Credentials --------------------------------------------------------------
readonly EXAM_PASS='P@ssw0rd'
readonly DEFAULT_BOOTSTRAP_PASS='Test123'
readonly SSH_HARDENED_PORT="2027"
readonly SSH_BANNER_TEXT="Authorized access only"

# --- Runtime Options (overridable via CLI flags) ------------------------------
ACTION_MODE="apply"          # apply | mod1 | mod2 | check | show | reset | wipe
ONLY_NODE=""                 # optional single target node filter
ISO_URL="${POKS_ISO_URL:-http://192.168.227.92:8081/Additional.iso}"
POKS_TZ="${POKS_TZ:-Asia/Krasnoyarsk}"
BOOTSTRAP_PASS="${POKS_ROOT_PASS:-$DEFAULT_BOOTSTRAP_PASS}"
CONTROL_NODE="${POKS_FROM:-auto}"
SKIP_BROWSER=0
LIVE_TTY=1
AUTO_WIPE=1

# --- Ephemeral Runtime Workspace on Control Node ------------------------------
POKS_TMP=""
HQCLI_LIVE_IP="$IP_HQCLI"
HQCLI_MAC=""

# --- Colorized Logging --------------------------------------------------------
if [[ -t 1 ]]; then
    readonly C_RST=$'\033[0m'
    readonly C_BLD=$'\033[1m'
    readonly C_GRN=$'\033[1;32m'
    readonly C_YLW=$'\033[1;33m'
    readonly C_RED=$'\033[1;31m'
    readonly C_CYN=$'\033[1;36m'
    readonly C_BLU=$'\033[1;34m'
else
    readonly C_RST=""
    readonly C_BLD=""
    readonly C_GRN=""
    readonly C_YLW=""
    readonly C_RED=""
    readonly C_CYN=""
    readonly C_BLU=""
fi

log_info()  { printf '%s[INFO]%s  %s\n' "$C_CYN" "$C_RST" "$*"; }
log_ok()    { printf '%s[ OK ]%s  %s\n' "$C_GRN" "$C_RST" "$*"; }
log_warn()  { printf '%s[WARN]%s  %s\n' "$C_YLW" "$C_RST" "$*" >&2; }
log_err()   { printf '%s[ERR ]%s  %s\n' "$C_RED" "$C_RST" "$*" >&2; }
log_stage() {
    printf '\n%s======================================================================%s\n' "$C_BLU" "$C_RST"
    printf '%s>>> %s%s\n' "$C_BLD" "$*" "$C_RST"
    printf '%s======================================================================%s\n' "$C_BLU" "$C_RST"
}

die() {
    log_err "$*"
    exit 1
}

usage() {
    cat <<EOF
POKS Orchestrator v${POKS_VERSION} (МДК 02.02 — Модуль 1 + Модуль 2, 51 балл)

Использование:
  bash poks.sh [ОПЦИИ]

Режимы запуска:
  (без флагов) / --apply   Полная живая настройка Модуля 1 + Модуля 2 с автонабором
                           команд в терминалах всех 7 ВМ, финальным self-check и
                           автоматической полной зачисткой всех следов запуска
  --mod1                   Выполнить только Модуль 1 (27 баллов, живой ввод в терминалы)
  --mod2                   Выполнить только Модуль 2 (24 балла, живой ввод в терминалы)
  --only <node>            Применить выбранный режим только к одной ВМ
                           (isp|hq-rtr|br-rtr|br-fw|hq-srv|br-srv|hq-cli)
  --check                  Read-only self-check всех 7 ВМ (таблица PASS/FAIL)
  --show                   Допечатать проверочные команды М1–М2 в открытые терминалы
                           всех 7 ВМ (без очистки истории прокрутки настройки)
  --reset                  Безопасный откат лабы в исходное bootstrap-состояние
                           (для повторных прогонов дома в PNETLab)
  --wipe-traces            Отдельная уборка всех следов запуска и обновление окон
                           терминалов (в стандартном режиме вызывается автоматически)

Параметры:
  --iso-url <URL>          URL образа Additional.iso
                           (по умолчанию: ${ISO_URL})
  --tz <Region/City>       Часовой пояс (по умолчанию: ${POKS_TZ})
  --root-pass <PASS>       Первичный пароль root на чистых ВМ (по умолчанию: Test123)
  --from <node>            Явно указать ВМ запуска (по умолчанию: auto, реком. isp)
  --skip-browser           Пропустить скачивание Яндекс Браузера (для быстрых тестов)
  --fast-silent            Тихий фоновый режим по SSH без живого автонабора в TTY
  --keep-traces            Не удалять poks.sh и лог этапов на ISP после завершения
  -h, --help               Показать эту справку
EOF
}

normalize_node_name() {
    local raw="${1,,}"
    case "$raw" in
        isp|hq-rtr|br-rtr|br-fw|hq-srv|br-srv|hq-cli)
            printf '%s' "$raw"
            ;;
        *)
            die "Неизвестное имя узла: '$1' (допустимы: isp, hq-rtr, br-rtr, br-fw, hq-srv, br-srv, hq-cli)"
            ;;
    esac
}

should_run_node() {
    local target="$1"
    if [[ -z "$ONLY_NODE" || "$ONLY_NODE" == "$target" ]]; then
        return 0
    fi
    return 1
}

parse_cli_args() {
    while (($# > 0)); do
        case "$1" in
            --apply)
                ACTION_MODE="apply"
                shift
                ;;
            --mod1)
                ACTION_MODE="mod1"
                shift
                ;;
            --mod2)
                ACTION_MODE="mod2"
                shift
                ;;
            --check)
                ACTION_MODE="check"
                shift
                ;;
            --show)
                ACTION_MODE="show"
                shift
                ;;
            --reset)
                ACTION_MODE="reset"
                shift
                ;;
            --wipe-traces)
                ACTION_MODE="wipe"
                shift
                ;;
            --clean)
                die "Флаг --clean разделён для безопасности: используй --reset (откат лабы) или --wipe-traces (уборка следов без трогания сервисов)."
                ;;
            --only)
                (($# >= 2)) || die "Флаг --only требует имя ВМ"
                ONLY_NODE="$(normalize_node_name "$2")"
                shift 2
                ;;
            --iso-url)
                (($# >= 2)) || die "Флаг --iso-url требует URL"
                ISO_URL="$2"
                shift 2
                ;;
            --tz)
                (($# >= 2)) || die "Флаг --tz требует часовой пояс (например Asia/Krasnoyarsk)"
                POKS_TZ="$2"
                shift 2
                ;;
            --root-pass)
                (($# >= 2)) || die "Флаг --root-pass требует пароль"
                BOOTSTRAP_PASS="$2"
                shift 2
                ;;
            --from)
                (($# >= 2)) || die "Флаг --from требует имя ВМ"
                CONTROL_NODE="$(normalize_node_name "$2")"
                shift 2
                ;;
            --skip-browser)
                SKIP_BROWSER=1
                shift
                ;;
            --fast-silent)
                LIVE_TTY=0
                shift
                ;;
            --keep-traces)
                AUTO_WIPE=0
                shift
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            *)
                die "Неизвестный аргумент: '$1' (см. --help)"
                ;;
        esac
    done
}
