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

# --- [MODULE: 10_ssh_engine.sh] ---
# ==============================================================================
# 10_ssh_engine.sh — Multi-Hop ProxyCommand Engine, Auth Resolver & ISO Staging
# ==============================================================================
# Uses local ProxyCommand wrapper scripts executing `sshpass -e ssh ... -W %h:%p`
# on the control node (ISP), cleanly supporting 1–3 SSH hops without bare `-J`
# password failures and without leaving authorized_keys on remote hosts.
# ==============================================================================

declare -gA NODE_AUTH_PORT=()
declare -gA NODE_AUTH_USER=()
declare -gA NODE_AUTH_PASS=()
LAST_PROXY_WRAPPER=""

readonly -a SSH_COMMON_OPTS=(
    -o StrictHostKeyChecking=no
    -o UserKnownHostsFile=/dev/null
    -o GlobalKnownHostsFile=/dev/null
    -o PubkeyAuthentication=no
    -o PreferredAuthentications=password
    -o NumberOfPasswordPrompts=1
    -o ConnectTimeout=8
    -o ServerAliveInterval=5
    -o ServerAliveCountMax=3
    -o LogLevel=ERROR
)

cleanup_runtime_tmp() {
    if [[ -n "${POKS_TMP:-}" && -d "${POKS_TMP:-}" ]]; then
        rm -rf -- "$POKS_TMP"
    fi
}

init_runtime_workspace() {
    if [[ "$(id -u)" -ne 0 ]]; then
        die "Запускай poks.sh от root (или через sudo bash poks.sh)."
    fi
    POKS_TMP="$(mktemp -d /tmp/.poks_run.XXXXXX)"
    chmod 700 "$POKS_TMP"
    trap cleanup_runtime_tmp EXIT INT TERM
}

detect_control_node() {
    if [[ "$CONTROL_NODE" != "auto" ]]; then
        log_info "Управляющий узел задан явно: ${CONTROL_NODE}"
        return 0
    fi

    local addrs hn
    addrs="$(ip -4 -o addr show 2>/dev/null | awk '{print $4}' | cut -d/ -f1 || true)"
    hn="$(hostname -s 2>/dev/null | tr '[:upper:]' '[:lower:]' || true)"

    if grep -qx "$IP_ISP_HQ" <<<"$addrs" || grep -qx "$IP_ISP_BR" <<<"$addrs" || [[ "$hn" == "isp" ]]; then
        CONTROL_NODE="isp"
    elif grep -qx "$IP_HQRTR_WAN" <<<"$addrs" || [[ "$hn" == "hq-rtr" ]]; then
        CONTROL_NODE="hq-rtr"
    elif grep -qx "$IP_BRRTR_WAN" <<<"$addrs" || [[ "$hn" == "br-rtr" ]]; then
        CONTROL_NODE="br-rtr"
    elif grep -qx "$IP_BRFW_WAN" <<<"$addrs" || [[ "$hn" == "br-fw" ]]; then
        CONTROL_NODE="br-fw"
    elif grep -qx "$IP_HQSRV" <<<"$addrs" || [[ "$hn" == "hq-srv" ]]; then
        CONTROL_NODE="hq-srv"
    elif grep -qx "$IP_BRSRV" <<<"$addrs" || [[ "$hn" == "br-srv" ]]; then
        CONTROL_NODE="br-srv"
    elif [[ "$hn" == "hq-cli" ]]; then
        CONTROL_NODE="hq-cli"
    elif [[ -d /sys/class/net/ens3 && -d /sys/class/net/ens4 && -d /sys/class/net/ens5 && ! -d /sys/class/net/ens6 ]]; then
        CONTROL_NODE="isp"
    else
        die "Не удалось автоматически определить ВМ запуска. Укажи явно: --from isp"
    fi
    if [[ "$ACTION_MODE" != "show" && "$ACTION_MODE" != "wipe" ]]; then
        log_info "Определён управляющий узел: ${CONTROL_NODE}"
    fi
}

ensure_control_deps() {
    local -a missing=()
    command -v sshpass >/dev/null 2>&1 || missing+=(sshpass)
    command -v ssh     >/dev/null 2>&1 || missing+=(openssh-client)
    command -v wget    >/dev/null 2>&1 || missing+=(wget)
    command -v curl    >/dev/null 2>&1 || missing+=(curl)
    command -v dig     >/dev/null 2>&1 || missing+=(dnsutils)
    command -v python3 >/dev/null 2>&1 || missing+=(python3)

    if ((${#missing[@]} > 0)); then
        log_info "Установка управляющих утилит на ${CONTROL_NODE}: ${missing[*]}"
        sed -i '/cdrom:/s/^/#/' /etc/apt/sources.list 2>/dev/null || true
        apt-get update -qq >/dev/null 2>&1
        DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
            -o Dpkg::Options::="--force-confdef" \
            -o Dpkg::Options::="--force-confold" \
            "${missing[@]}" >/dev/null 2>&1
    fi
}

node_target_ip() {
    local node="$1"
    case "$node" in
        isp)    printf '%s' "$IP_ISP_HQ" ;;
        hq-rtr) printf '%s' "$IP_HQRTR_WAN" ;;
        br-rtr) printf '%s' "$IP_BRRTR_WAN" ;;
        br-fw)  printf '%s' "$IP_BRFW_WAN" ;;
        hq-srv) printf '%s' "$IP_HQSRV" ;;
        br-srv) printf '%s' "$IP_BRSRV" ;;
        hq-cli) printf '%s' "$HQCLI_LIVE_IP" ;;
        *)      die "node_target_ip: неизвестный узел $node" ;;
    esac
}

# Returns space-separated hop chain required to reach <target> from CONTROL_NODE.
# Example from ISP:
#   hq-rtr -> "" (direct)
#   hq-srv -> "hq-rtr"
#   hq-cli -> "hq-rtr"
#   br-fw  -> "br-rtr"
#   br-srv -> "br-rtr br-fw"  (2 nested ProxyCommand hops; works even before OSPF!)
node_hop_chain() {
    local target="$1"
    if [[ "$target" == "$CONTROL_NODE" ]]; then
        printf ''
        return 0
    fi

    if [[ "$CONTROL_NODE" == "isp" ]]; then
        case "$target" in
            hq-rtr|br-rtr) printf '' ;;
            hq-srv|hq-cli) printf 'hq-rtr' ;;
            br-fw)         printf 'br-rtr' ;;
            br-srv)        printf 'br-rtr br-fw' ;;
        esac
        return 0
    fi

    # Fallback when launched from non-ISP node after OSPF is up (or local subnet):
    if [[ "$CONTROL_NODE" == "hq-rtr" ]]; then
        case "$target" in
            isp|hq-srv|hq-cli) printf '' ;;
            br-rtr)            printf 'isp' ;;
            br-fw)             printf 'isp br-rtr' ;;
            br-srv)            printf 'isp br-rtr br-fw' ;;
        esac
        return 0
    fi

    # From internal nodes (e.g. br-srv / br-rtr) once routing is active:
    printf ''
}

invalidate_node_auth() {
    local node="$1"
    unset "NODE_AUTH_PORT[$node]" "NODE_AUTH_USER[$node]" "NODE_AUTH_PASS[$node]"
}

invalidate_node_and_hops_auth() {
    local node="$1"
    invalidate_node_auth "$node"
    local hop
    for hop in $(node_hop_chain "$node"); do
        invalidate_node_auth "$hop"
    done
}

# Builds a self-contained local ProxyCommand wrapper script in $POKS_TMP
# for hopping through <hop_node>, chaining any prior proxy wrapper automatically.
build_hop_wrapper() {
    local hop_node="$1"
    local prev_wrapper="${2:-}"
    resolve_node_auth "$hop_node" || return 1
    [[ -n "${NODE_AUTH_PORT[$hop_node]:-}" ]] || return 1

    local h_ip h_port h_user h_pass wrapper_path
    h_ip="$(node_target_ip "$hop_node")"
    h_port="${NODE_AUTH_PORT[$hop_node]}"
    h_user="${NODE_AUTH_USER[$hop_node]}"
    h_pass="${NODE_AUTH_PASS[$hop_node]}"
    wrapper_path="${POKS_TMP}/hop_${hop_node//-/_}.sh"

    local q_pass q_user q_ip q_port q_prev
    printf -v q_pass '%q' "$h_pass"
    printf -v q_user '%q' "$h_user"
    printf -v q_ip   '%q' "$h_ip"
    printf -v q_port '%q' "$h_port"

    {
        printf '#!/usr/bin/env bash\n'
        printf 'export SSHPASS=%s\n' "$q_pass"
        printf 'setsid -w sshpass -e ssh \\\n'
        printf '  -o StrictHostKeyChecking=no \\\n'
        printf '  -o UserKnownHostsFile=/dev/null \\\n'
        printf '  -o GlobalKnownHostsFile=/dev/null \\\n'
        printf '  -o PubkeyAuthentication=no \\\n'
        printf '  -o PreferredAuthentications=password \\\n'
        printf '  -o NumberOfPasswordPrompts=1 \\\n'
        printf '  -o ConnectTimeout=8 \\\n'
        printf '  -o LogLevel=ERROR \\\n'
        if [[ -n "$prev_wrapper" ]]; then
            printf -v q_prev '%q' "${prev_wrapper} %h %p"
            printf '  -o ProxyCommand=%s \\\n' "$q_prev"
        fi
        printf '%s\n' "  -p ${q_port} ${q_user}@${q_ip} -W \"\$1:\$2\""
    } >"$wrapper_path"
    chmod 700 "$wrapper_path"
    LAST_PROXY_WRAPPER="$wrapper_path"
}

# Prepares full nested ProxyCommand wrapper for <target> in $LAST_PROXY_WRAPPER
# (runs in current shell so hop auth caches persist without subshell loss).
prepare_proxy_for_node() {
    local target="$1"
    local chain
    chain="$(node_hop_chain "$target")"
    if [[ -z "$chain" ]]; then
        LAST_PROXY_WRAPPER=""
        return 0
    fi

    local prev="" hop
    for hop in $chain; do
        build_hop_wrapper "$hop" "$prev" || return 1
        prev="$LAST_PROXY_WRAPPER"
    done
    LAST_PROXY_WRAPPER="$prev"
}

ssh_try_cred() {
    local ip="$1" port="$2" user="$3" pass="$4" proxy_wrapper="${5:-}"
    local -a opts=("${SSH_COMMON_OPTS[@]}")
    if [[ -n "$proxy_wrapper" ]]; then
        opts+=(-o "ProxyCommand=${proxy_wrapper} %h %p")
    fi
    local probe_cmd="true"
    if [[ "$user" != "root" ]]; then
        probe_cmd="sudo -n true"
    fi
    if SSHPASS="$pass" setsid -w sshpass -e ssh -n "${opts[@]}" -p "$port" "${user}@${ip}" "$probe_cmd" </dev/null >/dev/null 2>&1; then
        return 0
    fi
    sleep 0.4
    SSHPASS="$pass" setsid -w sshpass -e ssh -n "${opts[@]}" -p "$port" "${user}@${ip}" "$probe_cmd" </dev/null >/dev/null 2>&1
}

resolve_node_auth() {
    local node="$1"
    if [[ "$node" == "$CONTROL_NODE" ]]; then
        NODE_AUTH_PORT["$node"]="local"
        NODE_AUTH_USER["$node"]="root"
        NODE_AUTH_PASS["$node"]=""
        return 0
    fi

    # Return cached credential immediately without extra SSH probe (cuts SSH handshakes by 75%)
    if [[ -n "${NODE_AUTH_PORT[$node]:-}" ]]; then
        return 0
    fi

    prepare_proxy_for_node "$node" || return 1
    local proxy_wrapper="$LAST_PROXY_WRAPPER"
    local ip
    ip="$(node_target_ip "$node")"

    # Candidate triples: "port|user|pass"
    local -a candidates=()
    case "$node" in
        hq-srv|br-srv)
            candidates=(
                "${SSH_HARDENED_PORT}|sshuser|${EXAM_PASS}"
                "22|root|${BOOTSTRAP_PASS}"
                "22|sshuser|${EXAM_PASS}"
                "22|root|${EXAM_PASS}"
            )
            ;;
        hq-rtr|br-rtr)
            candidates=(
                "22|root|${BOOTSTRAP_PASS}"
                "22|net_admin|${EXAM_PASS}"
                "22|root|${EXAM_PASS}"
            )
            ;;
        *)
            candidates=(
                "22|root|${BOOTSTRAP_PASS}"
                "22|sshuser|${EXAM_PASS}"
                "22|root|${EXAM_PASS}"
            )
            ;;
    esac

    local entry c_port c_user c_pass
    for entry in "${candidates[@]}"; do
        IFS='|' read -r c_port c_user c_pass <<<"$entry"
        if ssh_try_cred "$ip" "$c_port" "$c_user" "$c_pass" "$proxy_wrapper"; then
            NODE_AUTH_PORT["$node"]="$c_port"
            NODE_AUTH_USER["$node"]="$c_user"
            NODE_AUTH_PASS["$node"]="$c_pass"
            return 0
        fi
    done

    # Special case for HQ-CLI: if DHCP assigned .3..14 before reservation took effect, scan subnet via HQ-RTR
    if [[ "$node" == "hq-cli" ]]; then
        local oct cand_ip
        for oct in $(seq 2 14); do
            cand_ip="192.168.200.${oct}"
            [[ "$cand_ip" == "$ip" ]] && continue
            for entry in "${candidates[@]}"; do
                IFS='|' read -r c_port c_user c_pass <<<"$entry"
                if ssh_try_cred "$cand_ip" "$c_port" "$c_user" "$c_pass" "$proxy_wrapper"; then
                    HQCLI_LIVE_IP="$cand_ip"
                    NODE_AUTH_PORT["$node"]="$c_port"
                    NODE_AUTH_USER["$node"]="$c_user"
                    NODE_AUTH_PASS["$node"]="$c_pass"
                    log_info "HQ-CLI обнаружен на временном адресе ${HQCLI_LIVE_IP}"
                    return 0
                fi
            done
        done
    fi

    return 1
}

wait_node_ssh() {
    local node="$1"
    local timeout_sec="${2:-90}"
    local elapsed=0
    invalidate_node_auth "$node"
    while ((elapsed < timeout_sec)); do
        if resolve_node_auth "$node"; then
            return 0
        fi
        sleep 2
        elapsed=$((elapsed + 2))
    done
    die "Таймаут ожидания SSH от узла '${node}' (${timeout_sec} сек)."
}

# Executes a root bash script read from stdin on <node>, forwarding optional KEY=VALUE env pairs.
ssh_run_root() {
    local node="$1"
    shift || true

    if [[ "$node" == "$CONTROL_NODE" ]]; then
        if (($# > 0)); then
            env "$@" bash -se
        else
            bash -se
        fi
        return $?
    fi

    local in_file="${POKS_TMP}/in_${RANDOM}_$$.sh"
    cat >"$in_file"

    local attempt rc=0
    for attempt in 1 2; do
        if ((attempt == 2)); then
            invalidate_node_and_hops_auth "$node"
        fi

        if ! resolve_node_auth "$node"; then
            if ((attempt == 1)); then
                invalidate_node_and_hops_auth "$node"
                resolve_node_auth "$node" || {
                    rm -f -- "$in_file"
                    die "Нет SSH-доступа к узлу '${node}' (проверь первичный bootstrap сети и PermitRootLogin yes)."
                }
            else
                rm -f -- "$in_file"
                die "Нет SSH-доступа к узлу '${node}' после обновления учётных данных."
            fi
        fi

        if ! prepare_proxy_for_node "$node"; then
            invalidate_node_and_hops_auth "$node"
            resolve_node_auth "$node" || {
                rm -f -- "$in_file"
                die "Не удалось построить SSH-маршрут к узлу '${node}'."
            }
            prepare_proxy_for_node "$node" || {
                rm -f -- "$in_file"
                die "Ошибка построения SSH-прокси к '${node}'."
            }
        fi

        local proxy_wrapper="$LAST_PROXY_WRAPPER" ip port user pass
        ip="$(node_target_ip "$node")"
        port="${NODE_AUTH_PORT[$node]}"
        user="${NODE_AUTH_USER[$node]}"
        pass="${NODE_AUTH_PASS[$node]}"

        local -a opts=("${SSH_COMMON_OPTS[@]}")
        if [[ -n "$proxy_wrapper" ]]; then
            opts+=(-o "ProxyCommand=${proxy_wrapper} %h %p")
        fi

        local remote_cmd="bash -se"
        if (($# > 0)); then
            local env_str="" kv
            for kv in "$@"; do
                env_str+=" $(printf '%q' "$kv")"
            done
            remote_cmd="env${env_str} bash -se"
        fi
        if [[ "$user" != "root" ]]; then
            remote_cmd="sudo -n ${remote_cmd}"
        fi

        rc=0
        SSHPASS="$pass" setsid -w sshpass -e ssh "${opts[@]}" -p "$port" "${user}@${ip}" "$remote_cmd" <"$in_file" || rc=$?
        if ((rc != 255)); then
            rm -f -- "$in_file"
            return "$rc"
        fi
    done

    rm -f -- "$in_file"
    return "$rc"
}

# Streams binary stdin (e.g. tar archive) directly into a root command on <node>.
ssh_pipe_root() {
    local node="$1"
    local cmd_str="$2"

    if [[ "$node" == "$CONTROL_NODE" ]]; then
        bash -ec "$cmd_str"
        return $?
    fi

    resolve_node_auth "$node" || {
        invalidate_node_and_hops_auth "$node"
        resolve_node_auth "$node" || die "Нет SSH-доступа к узлу '${node}'"
    }

    prepare_proxy_for_node "$node" || {
        invalidate_node_and_hops_auth "$node"
        resolve_node_auth "$node" || die "Не удалось построить SSH-маршрут к '${node}'"
        prepare_proxy_for_node "$node" || die "Ошибка построения SSH-прокси к '${node}'"
    }
    local proxy_wrapper="$LAST_PROXY_WRAPPER" ip port user pass
    ip="$(node_target_ip "$node")"
    port="${NODE_AUTH_PORT[$node]}"
    user="${NODE_AUTH_USER[$node]}"
    pass="${NODE_AUTH_PASS[$node]}"

    local -a opts=("${SSH_COMMON_OPTS[@]}")
    if [[ -n "$proxy_wrapper" ]]; then
        opts+=(-o "ProxyCommand=${proxy_wrapper} %h %p")
    fi

    local q_cmd remote_cmd
    printf -v q_cmd '%q' "$cmd_str"
    remote_cmd="bash -ec ${q_cmd}"
    if [[ "$user" != "root" ]]; then
        remote_cmd="sudo -n ${remote_cmd}"
    fi

    SSHPASS="$pass" setsid -w sshpass -e ssh "${opts[@]}" -p "$port" "${user}@${ip}" "$remote_cmd"
}

# Runs a non-fatal probe command as root on <node> (for --check).
ssh_probe_root() {
    local node="$1"
    local cmd="$2"
    ssh_run_root "$node" <<<"$cmd"
}

# Runs a network-disrupting script detached from SSH (survives OVS / DHCP restarts),
# then waits for SSH reconnection and verifies completion marker.
ssh_run_detached() {
    local node="$1"
    local tag="$2"
    local timeout_sec="${3:-90}"
    shift 3 || true

    if [[ "$node" == "$CONTROL_NODE" ]]; then
        ssh_run_root "$node" "$@"
        return $?
    fi

    local payload_b64
    payload_b64="$(base64 -w0)"

    ssh_run_root "$node" "TAG=${tag}" "PAYLOAD_B64=${payload_b64}" "$@" <<'EOF'
rscript="/tmp/.poks_det_${TAG}.sh"
rlog="/tmp/.poks_det_${TAG}.log"
rdone="/tmp/.poks_det_${TAG}.done"
rm -f -- "$rscript" "$rlog" "$rdone"

cat >"$rscript" <<DET_HEAD
#!/usr/bin/env bash
set -Eeuo pipefail
on_det_exit() {
    local rc=\$?
    if ((rc == 0)); then
        echo OK >"${rdone}"
    else
        echo "ERR:\${rc}" >"${rdone}"
    fi
}
trap on_det_exit EXIT
sleep 1
DET_HEAD
printf '%s' "$PAYLOAD_B64" | base64 -d >>"$rscript"
printf '\n' >>"$rscript"
chmod 700 "$rscript"
nohup bash "$rscript" >"$rlog" 2>&1 </dev/null &
EOF

    sleep 3
    if [[ "$node" == "hq-cli" ]]; then
        HQCLI_LIVE_IP="$IP_HQCLI"
    fi
    wait_node_ssh "$node" "$timeout_sec"

    local elapsed=0 status=""
    while ((elapsed < timeout_sec)); do
        status="$(ssh_run_root "$node" "TAG=${tag}" <<'EOF' || true
rdone="/tmp/.poks_det_${TAG}.done"
if [[ -f "$rdone" ]]; then
    cat "$rdone"
fi
EOF
)"
        if [[ "$status" == "OK" ]]; then
            ssh_run_root "$node" "TAG=${tag}" <<'EOF' >/dev/null 2>&1 || true
rm -f -- "/tmp/.poks_det_${TAG}.sh" "/tmp/.poks_det_${TAG}.log" "/tmp/.poks_det_${TAG}.done"
EOF
            return 0
        elif [[ "$status" == ERR:* ]]; then
            log_err "Фоновая сетевая транзакция '${tag}' на '${node}' завершилась с ошибкой (${status}):"
            ssh_run_root "$node" "TAG=${tag}" <<'EOF' >&2 || true
cat "/tmp/.poks_det_${TAG}.log" 2>/dev/null || true
rm -f -- "/tmp/.poks_det_${TAG}.sh" "/tmp/.poks_det_${TAG}.log" "/tmp/.poks_det_${TAG}.done"
EOF
            return 1
        fi
        sleep 2
        elapsed=$((elapsed + 2))
    done

    die "Таймаут завершения фоновой транзакции '${tag}' на '${node}'"
}

# Outputs the standalone Kernel-6.12-compatible Python PTY live-typing worker
# (works natively when CONFIG_LEGACY_TIOCSTI is disabled, without os.tcgetpgrp).
emit_tty_worker_py() {
    cat <<'PYTHON'
import base64
import contextlib
import errno
import fcntl
import os
import pathlib
import pty
import re
import select
import shutil
import signal
import socket
import struct
import subprocess
import sys
import termios
import time

raw_b64 = os.environ.get("SCRIPT_B64", "")
stmt_timeout = float(os.environ.get("STMT_TIMEOUT", "600"))
is_control = os.environ.get("IS_CONTROL", "0") == "1"
ctrl_tty = os.environ.get("CTRL_TTY", "")
allow_fail = os.environ.get("ALLOW_FAIL", "0") == "1"

script_text = base64.b64decode(raw_b64.encode("ascii")).decode("utf-8", errors="replace")
script_text = script_text.replace("\r\n", "\n").replace("\r", "\n").replace("\t", "    ")

HEREDOC_RE = re.compile(r"""(?<!<)<<(?!<)(-?)\s*(?:'([A-Za-z0-9_]+)'|"([A-Za-z0-9_]+)"|([A-Za-z0-9_]+))""")
VT_TTY_RE = re.compile(r"^/dev/tty[1-6]$")
SCROLLBACK_PATH = pathlib.Path("/tmp/.poks_scrollback")
PTS_SEEN_PATH = pathlib.Path("/tmp/.poks_pts_seen")


def split_statements(text: str) -> list[str]:
    stmts: list[str] = []
    cur: list[str] = []
    heredoc_delim: str | None = None
    heredoc_strip_tabs = False

    for line in text.splitlines():
        if heredoc_delim is not None:
            cur.append(line)
            chk = line.lstrip("\t") if heredoc_strip_tabs else line
            if chk == heredoc_delim:
                heredoc_delim = None
                heredoc_strip_tabs = False
                stmts.append("\n".join(cur))
                cur = []
            continue

        if not cur:
            stripped = line.strip()
            if not stripped or stripped.startswith("#"):
                continue

        cur.append(line)
        m = HEREDOC_RE.search(line)
        if m:
            heredoc_strip_tabs = m.group(1) == "-"
            heredoc_delim = m.group(2) or m.group(3) or m.group(4)
            continue

        if line.rstrip().endswith("\\"):
            continue

        stmts.append("\n".join(cur))
        cur = []

    if cur:
        stmts.append("\n".join(cur))
    return stmts


def proc_uid(pid: int) -> int:
    try:
        for ln in pathlib.Path(f"/proc/{pid}/status").read_text().splitlines():
            if ln.startswith("Uid:"):
                return int(ln.split()[2])
    except (OSError, ValueError, IndexError):
        pass
    return -1


def has_sshd_ancestor(pid: int) -> bool:
    cur = pid
    for _ in range(24):
        if cur <= 1:
            break
        try:
            comm = pathlib.Path(f"/proc/{cur}/comm").read_text().strip()
            if comm == "sshd":
                return True
            stat_txt = pathlib.Path(f"/proc/{cur}/stat").read_text()
            cur = int(stat_txt.rsplit(")", 1)[1].split()[1])
        except (OSError, ValueError, IndexError):
            break
    return False


def get_own_tty() -> str:
    for fd_num in (0, 1, 2):
        try:
            return os.readlink(f"/proc/{os.getpid()}/fd/{fd_num}")
        except OSError:
            pass
    return ""


def discover_local_shell_ttys(own_tty: str) -> tuple[list[str], list[str]]:
    pts_set: set[str] = set()
    vt_set: set[str] = set()
    for pdir in pathlib.Path("/proc").iterdir():
        if not pdir.name.isdigit():
            continue
        pid = int(pdir.name)
        try:
            comm = (pdir / "comm").read_text().strip()
            if comm not in ("bash", "sh", "zsh", "dash") or proc_uid(pid) != 0:
                continue
            fd0 = os.readlink(str(pdir / "fd" / "0"))
        except OSError:
            continue
        if own_tty and fd0 == own_tty:
            continue
        if fd0.startswith("/dev/pts/"):
            suffix = fd0.rsplit("/", 1)[-1]
            if suffix.isdigit() and not has_sshd_ancestor(pid):
                pts_set.add(fd0)
        elif VT_TTY_RE.match(fd0):
            vt_set.add(fd0)

    pts_list = sorted(pts_set, key=lambda s: int(s.rsplit("/", 1)[-1]))
    vt_list = sorted(vt_set)
    return pts_list, vt_list


def find_root_desktop_env() -> dict[str, str] | None:
    for pdir in pathlib.Path("/proc").iterdir():
        if not pdir.name.isdigit():
            continue
        pid = int(pdir.name)
        try:
            comm = (pdir / "comm").read_text().strip()
        except OSError:
            continue
        if comm in ("xfce4-session", "lxsession", "mate-session", "gnome-session-b", "openbox") and proc_uid(pid) == 0:
            try:
                raw_env = (pdir / "environ").read_bytes().split(b"\x00")
                parsed: dict[str, str] = {}
                for item in raw_env:
                    if b"=" in item:
                        k, v = item.split(b"=", 1)
                        parsed[k.decode("utf-8", "ignore")] = v.decode("utf-8", "ignore")
                if parsed.get("DISPLAY"):
                    launch_env = os.environ.copy()
                    launch_env["DISPLAY"] = parsed["DISPLAY"]
                    if "XAUTHORITY" in parsed:
                        launch_env["XAUTHORITY"] = parsed["XAUTHORITY"]
                    if "DBUS_SESSION_BUS_ADDRESS" in parsed:
                        launch_env["DBUS_SESSION_BUS_ADDRESS"] = parsed["DBUS_SESSION_BUS_ADDRESS"]
                    launch_env["HOME"] = "/root"
                    return launch_env
            except OSError:
                continue
    return None


def wake_and_unlock_desktop(desk_env: dict[str, str] | None) -> None:
    if not desk_env:
        return
    for pdir in pathlib.Path("/proc").iterdir():
        if not pdir.name.isdigit():
            continue
        try:
            comm = (pdir / "comm").read_text().strip()
            if comm in ("light-locker", "xscreensaver"):
                os.kill(int(pdir.name), signal.SIGKILL)
        except (OSError, ValueError):
            pass

    loginctl_bin = shutil.which("loginctl")
    if loginctl_bin:
        with contextlib.suppress(OSError):
            subprocess.run(
                [loginctl_bin, "unlock-sessions"],
                check=False,
                stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )

    disp_short = desk_env.get("DISPLAY", ":0").split(".")[0]
    target_vt = ""
    for pdir in pathlib.Path("/proc").iterdir():
        if not pdir.name.isdigit():
            continue
        try:
            if (pdir / "comm").read_text().strip() != "Xorg":
                continue
            args = [a.decode("utf-8", "ignore") for a in (pdir / "cmdline").read_bytes().split(b"\x00") if a]
        except OSError:
            continue
        if disp_short in args:
            for arg in args:
                if arg.startswith("vt") and arg[2:].isdigit():
                    target_vt = arg[2:]
                    break
            if target_vt:
                break

    chvt_bin = shutil.which("chvt")
    if chvt_bin and target_vt:
        with contextlib.suppress(OSError):
            subprocess.run(
                [chvt_bin, target_vt],
                check=False,
                stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )

    xset_bin = shutil.which("xset")
    if xset_bin:
        for xargs in (["s", "off", "-dpms", "s", "noblank"], ["dpms", "force", "on"]):
            with contextlib.suppress(OSError):
                subprocess.run(
                    [xset_bin, *xargs],
                    check=False,
                    env=desk_env,
                    stdin=subprocess.DEVNULL,
                    stdout=subprocess.DEVNULL,
                    stderr=subprocess.DEVNULL,
                )


def ensure_unlimited_scrollback(desk_env: dict[str, str] | None) -> None:
    if not desk_env:
        return
    xfconf_bin = shutil.which("xfconf-query")
    if xfconf_bin:
        with contextlib.suppress(OSError):
            subprocess.run(
                [xfconf_bin, "-c", "xfce4-terminal", "-p", "/scrolling-unlimited", "-n", "-t", "bool", "-s", "true"],
                check=False,
                env=desk_env,
                stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )


def try_launch_x11_terminal(own_tty: str, desk_env: dict[str, str] | None) -> list[str]:
    if not desk_env:
        return []
    term_bin = None
    for cand in ("xfce4-terminal", "x-terminal-emulator", "lxterminal", "mate-terminal", "xterm"):
        found = shutil.which(cand)
        if found:
            term_bin = found
            break
    if not term_bin:
        return []

    try:
        subprocess.Popen(
            [term_bin],
            env=desk_env,
            cwd="/root",
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            start_new_session=True,
        )
    except OSError:
        return []

    deadline = time.time() + 4.0
    while time.time() < deadline:
        time.sleep(0.15)
        pts_list, _vt_list = discover_local_shell_ttys(own_tty)
        if pts_list:
            time.sleep(0.30)
            return pts_list
    return []


def write_fd_all(fd: int, data: bytes) -> bool:
    view = memoryview(data)
    off = 0
    tries = 0
    while off < len(view):
        try:
            n = os.write(fd, view[off : off + 2048])
            off += max(n, 1)
            tries = 0
        except BlockingIOError:
            tries += 1
            if tries > 100:
                return False
            time.sleep(0.01)
        except OSError:
            return False
    return True


def broadcast_bytes(fds: list[int], log_fp, data: bytes) -> None:
    if not data:
        return
    if log_fp is not None:
        try:
            log_fp.write(data)
            log_fp.flush()
        except OSError:
            pass
    dead: list[int] = []
    for fd in fds:
        if not write_fd_all(fd, data):
            dead.append(fd)
    for fd in dead:
        fds.remove(fd)
        try:
            os.close(fd)
        except OSError:
            pass


def type_line_visibly(fds: list[int], log_fp, text: str, is_continuation: bool) -> None:
    if not fds:
        if log_fp is not None:
            prefix = b"> " if is_continuation else b""
            log_fp.write(prefix + text.encode("utf-8") + b"\n")
            log_fp.flush()
        return

    if is_continuation:
        broadcast_bytes(fds, log_fp, b"> ")
        chunk_sz = 4
        delay = 0.005
    else:
        chunk_sz = 3 if len(text) > 90 else 2
        delay = 0.009 if len(text) > 90 else 0.011

    idx = 0
    n = len(text)
    while idx < n:
        piece = text[idx : idx + chunk_sz].encode("utf-8")
        broadcast_bytes(fds, log_fp, piece)
        idx += chunk_sz
        if delay > 0:
            time.sleep(delay)
    if not is_continuation:
        time.sleep(0.05)
    broadcast_bytes(fds, log_fp, b"\n")


def get_tty_winsize(fds: list[int]) -> tuple[int, int]:
    for fd in fds:
        try:
            raw = fcntl.ioctl(fd, termios.TIOCGWINSZ, b"\x00" * 8)
            rows, cols, _xp, _yp = struct.unpack("HHHH", raw)
            if rows >= 10 and cols >= 40:
                return rows, cols
        except OSError:
            pass
    return 24, 80


def current_prompt_bytes() -> bytes:
    short_hn = socket.gethostname().split(".")[0] or "debian"
    return f"root@{short_hn}:~# ".encode()


def exec_stmt_in_pty(stmt: str, rows: int, cols: int, fds: list[int], log_fp) -> tuple[int, str]:
    s_clean = stmt.strip()
    if s_clean in ("exec bash", "history -a && exec bash"):
        time.sleep(0.08)
        return 0, ""

    master_fd, slave_fd = pty.openpty()
    try:
        fcntl.ioctl(slave_fd, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))
    except OSError:
        pass
    os.set_blocking(master_fd, False)

    env = os.environ.copy()
    env["DEBIAN_FRONTEND"] = "noninteractive"
    env["PAGER"] = "cat"
    env["SYSTEMD_PAGER"] = "cat"
    env["VTYSH_PAGER"] = "cat"
    env["TERM"] = "xterm-256color"
    env["HOME"] = "/root"
    env["PATH"] = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

    proc = subprocess.Popen(
        ["bash", "-c", stmt],
        stdin=subprocess.DEVNULL,
        stdout=slave_fd,
        stderr=slave_fd,
        cwd="/root",
        env=env,
        start_new_session=True,
        close_fds=True,
    )
    os.close(slave_fd)

    tail_chunks: list[bytes] = []
    tail_len = 0
    last_ended_nl = True
    saw_output = False
    deadline = time.time() + stmt_timeout

    try:
        while True:
            if time.time() > deadline:
                try:
                    os.killpg(proc.pid, signal.SIGTERM)
                except OSError:
                    proc.kill()
                return 124, "Statement timed out"

            rlist, _, _ = select.select([master_fd], [], [], 0.05)
            if rlist:
                try:
                    chunk = os.read(master_fd, 4096)
                except BlockingIOError:
                    chunk = b""
                except OSError as exc:
                    if exc.errno == errno.EIO:
                        break
                    raise
                if chunk:
                    saw_output = True
                    last_ended_nl = chunk.endswith(b"\n")
                    broadcast_bytes(fds, log_fp, chunk)
                    tail_chunks.append(chunk)
                    tail_len += len(chunk)
                    while tail_len > 6144 and len(tail_chunks) > 1:
                        removed = tail_chunks.pop(0)
                        tail_len -= len(removed)
                    continue

            if proc.poll() is not None:
                for _ in range(4):
                    rl2, _, _ = select.select([master_fd], [], [], 0.02)
                    if not rl2:
                        break
                    try:
                        chunk2 = os.read(master_fd, 4096)
                    except OSError:
                        break
                    if not chunk2:
                        break
                    saw_output = True
                    last_ended_nl = chunk2.endswith(b"\n")
                    broadcast_bytes(fds, log_fp, chunk2)
                    tail_chunks.append(chunk2)
                break
    finally:
        try:
            os.close(master_fd)
        except OSError:
            pass

    if saw_output and not last_ended_nl:
        broadcast_bytes(fds, log_fp, b"\n")

    rc = proc.wait()
    tail_txt = b"".join(tail_chunks).decode("utf-8", errors="replace")
    return rc, tail_txt


def append_history(stmts: list[str]) -> None:
    clean = [s for s in stmts if s.strip() not in ("exec bash", "history -a && exec bash")]
    if not clean:
        return
    try:
        with open("/root/.bash_history", "a", encoding="utf-8") as hf:
            hf.write("\n".join(clean) + "\n")
        os.chmod("/root/.bash_history", 0o600)
    except OSError:
        pass


statements = split_statements(script_text)

target_fds: list[int] = []
opened_owned: list[int] = []
newly_launched_pts = False
replayed_scrollback = False

if is_control:
    wake_and_unlock_desktop(find_root_desktop_env())
    if not statements:
        sys.exit(0)
else:
    if not statements and (PTS_SEEN_PATH.exists() or not SCROLLBACK_PATH.is_file()):
        sys.exit(0)
    own_tty = get_own_tty()
    desk_env = find_root_desktop_env()
    wake_and_unlock_desktop(desk_env)
    ensure_unlimited_scrollback(desk_env)
    pts_targets, vt_targets = discover_local_shell_ttys(own_tty)
    if not pts_targets:
        pts_targets = try_launch_x11_terminal(own_tty, desk_env)
        if pts_targets:
            newly_launched_pts = True

    cand_paths: list[str] = []
    for p in pts_targets + vt_targets:
        if p not in cand_paths:
            cand_paths.append(p)
    if not cand_paths and statements and pathlib.Path("/dev/tty1").is_char_device():
        cand_paths.append("/dev/tty1")

    for tpath in cand_paths:
        try:
            tfd = os.open(tpath, os.O_WRONLY | os.O_NOCTTY | os.O_NONBLOCK)
            os.set_blocking(tfd, True)
            target_fds.append(tfd)
            opened_owned.append(tfd)
        except OSError:
            pass

    if pts_targets and SCROLLBACK_PATH.is_file() and not PTS_SEEN_PATH.exists():
        try:
            prev_bytes = SCROLLBACK_PATH.read_bytes()
            if prev_bytes:
                for fd in target_fds:
                    write_fd_all(fd, b"\r\033[K" + prev_bytes)
                replayed_scrollback = True
        except OSError:
            pass

    if pts_targets:
        try:
            PTS_SEEN_PATH.write_text("1\n", encoding="utf-8")
        except OSError:
            pass

if not statements:
    if replayed_scrollback and target_fds:
        p_end = current_prompt_bytes()
        for fd in target_fds:
            write_fd_all(fd, p_end)
    for fd in opened_owned:
        try:
            os.close(fd)
        except OSError:
            pass
    sys.exit(0)

rows, cols = get_tty_winsize(target_fds)

try:
    with contextlib.ExitStack() as stack:
        log_fp = None
        if not is_control:
            with contextlib.suppress(OSError):
                log_fp = stack.enter_context(SCROLLBACK_PATH.open("ab"))

        if not is_control and target_fds:
            for fd in target_fds:
                write_fd_all(fd, b"\r\033[K")

        for stmt in statements:
            prompt = current_prompt_bytes()
            broadcast_bytes(target_fds, log_fp, prompt)

            lines = stmt.splitlines()
            for l_idx, ln in enumerate(lines):
                type_line_visibly(target_fds, log_fp, ln, is_continuation=(l_idx > 0))

            rc, tail_out = exec_stmt_in_pty(stmt, rows, cols, target_fds, log_fp)
            if rc != 0 and not allow_fail:
                sys.stderr.write(f"[TTY ERR] Command exited with {rc}: {lines[0]}\n{tail_out}\n")
                sys.exit(rc)
            time.sleep(0.06)

        if not is_control and target_fds:
            prompt_end = current_prompt_bytes()
            for fd in target_fds:
                write_fd_all(fd, prompt_end)

        append_history(statements)
finally:
    for fd in opened_owned:
        try:
            os.close(fd)
        except OSError:
            pass
PYTHON
}

# Renders __TOKEN__=value replacements on stdin and executes the resulting manual
# commands with live character-by-character auto-typing inside the target VM's
# open GUI/VNC terminal via a real Linux PTY (compatible with Debian 13 kernel 6.12).
#
# Usage:
#   tty_run_node [--detached <tag> <reconnect_sec>] [--timeout <stmt_sec>] [--allow-fail] <node> ["__K__=V" ...] <<'EOF'
#   ...
#   EOF
tty_run_node() {
    local detached_tag=""
    local reconnect_sec=90
    local stmt_timeout=600
    local allow_fail="0"

    while (($# > 0)); do
        case "$1" in
            --detached)
                detached_tag="$2"
                reconnect_sec="${3:-90}"
                shift 3
                ;;
            --timeout)
                stmt_timeout="$2"
                shift 2
                ;;
            --allow-fail)
                allow_fail="1"
                shift
                ;;
            *)
                break
                ;;
        esac
    done

    local node="$1"
    shift || true

    local raw_script
    raw_script="$(cat)"

    local kv tok val
    for kv in "$@"; do
        tok="${kv%%=*}"
        val="${kv#*=}"
        raw_script="${raw_script//"$tok"/$val}"
    done

    if [[ "${LIVE_TTY:-1}" == "0" ]]; then
        local batch_script
        batch_script="$(sed '/^[[:space:]]*history -a && exec bash[[:space:]]*$/d; /^[[:space:]]*exec bash[[:space:]]*$/d' <<<"$raw_script")"
        if [[ -n "$detached_tag" ]]; then
            ssh_run_detached "$node" "$detached_tag" "$reconnect_sec" <<<"$batch_script"
        else
            ssh_run_root "$node" <<<"$batch_script"
        fi
        return $?
    fi

    local ctrl_tty="" is_control="0"
    if [[ "$node" == "$CONTROL_NODE" ]]; then
        is_control="1"
        ctrl_tty="$(readlink "/proc/$$/fd/1" 2>/dev/null || readlink "/proc/$$/fd/2" 2>/dev/null || true)"
    fi

    local script_b64 worker_py
    script_b64="$(printf '%s\n' "$raw_script" | base64 -w0)"
    worker_py="$(emit_tty_worker_py)"

    if [[ -z "$detached_tag" ]]; then
        ssh_run_root "$node" \
            "WORKER_PY=${worker_py}" \
            "SCRIPT_B64=${script_b64}" \
            "STMT_TIMEOUT=${stmt_timeout}" \
            "IS_CONTROL=${is_control}" \
            "CTRL_TTY=${ctrl_tty}" \
            "ALLOW_FAIL=${allow_fail}" <<'EOF'
if ! command -v python3 >/dev/null 2>&1; then
    sed -i '/cdrom:/s/^/#/' /etc/apt/sources.list 2>/dev/null || true
    apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq python3 >/dev/null 2>&1 || true
fi
python3 -c "$WORKER_PY"
EOF
        return $?
    fi

    if [[ "$node" == "$CONTROL_NODE" ]]; then
        tty_run_node --timeout "$stmt_timeout" "$node" <<<"$raw_script"
        return $?
    fi

    ssh_run_root "$node" \
        "TAG=${detached_tag}" \
        "WORKER_PY=${worker_py}" \
        "SCRIPT_B64=${script_b64}" \
        "STMT_TIMEOUT=${stmt_timeout}" \
        "ALLOW_FAIL=${allow_fail}" <<'EOF'
if ! command -v python3 >/dev/null 2>&1; then
    sed -i '/cdrom:/s/^/#/' /etc/apt/sources.list 2>/dev/null || true
    apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq python3 >/dev/null 2>&1 || true
fi

rpy="/tmp/.poks_tty_${TAG}.py"
rscript="/tmp/.poks_tty_${TAG}.sh"
rlog="/tmp/.poks_tty_${TAG}.log"
rdone="/tmp/.poks_tty_${TAG}.done"
rm -f -- "$rpy" "$rscript" "$rlog" "$rdone"

printf '%s\n' "$WORKER_PY" >"$rpy"
chmod 700 "$rpy"

cat >"$rscript" <<DET_EOF
#!/usr/bin/env bash
set -Eeuo pipefail
export SCRIPT_B64='${SCRIPT_B64}'
export STMT_TIMEOUT='${STMT_TIMEOUT}'
export IS_CONTROL='0'
export CTRL_TTY=''
export ALLOW_FAIL='${ALLOW_FAIL}'
on_exit() {
    local rc=\$?
    if ((rc == 0)); then
        echo OK >"${rdone}"
    else
        echo "ERR:\${rc}" >"${rdone}"
    fi
}
trap on_exit EXIT
sleep 1
python3 "${rpy}"
DET_EOF
chmod 700 "$rscript"
nohup bash "$rscript" >"$rlog" 2>&1 </dev/null &
EOF

    sleep 3
    if [[ "$node" == "hq-cli" ]]; then
        HQCLI_LIVE_IP="$IP_HQCLI"
    fi
    invalidate_node_auth "$node"
    wait_node_ssh "$node" "$reconnect_sec"

    local elapsed=0 status=""
    while ((elapsed < reconnect_sec)); do
        status="$(ssh_run_root "$node" "TAG=${detached_tag}" <<'EOF' || true
rdone="/tmp/.poks_tty_${TAG}.done"
if [[ -f "$rdone" ]]; then
    cat "$rdone"
fi
EOF
)"
        if [[ "$status" == "OK" ]]; then
            ssh_run_root "$node" "TAG=${detached_tag}" <<'EOF' >/dev/null 2>&1 || true
rm -f -- "/tmp/.poks_tty_${TAG}.py" "/tmp/.poks_tty_${TAG}.sh" "/tmp/.poks_tty_${TAG}.log" "/tmp/.poks_tty_${TAG}.done"
EOF
            return 0
        elif [[ "$status" == ERR:* ]]; then
            log_err "Живая транзакция '${detached_tag}' на '${node}' завершилась с ошибкой (${status}):"
            ssh_run_root "$node" "TAG=${detached_tag}" <<'EOF' >&2 || true
cat "/tmp/.poks_tty_${TAG}.log" 2>/dev/null || true
rm -f -- "/tmp/.poks_tty_${TAG}.py" "/tmp/.poks_tty_${TAG}.sh" "/tmp/.poks_tty_${TAG}.log" "/tmp/.poks_tty_${TAG}.done"
EOF
            return 1
        fi
        sleep 2
        elapsed=$((elapsed + 2))
    done

    die "Таймаут завершения живой транзакции '${detached_tag}' на '${node}'"
}

# Ensures Additional.iso is mounted or staged on Control Node when relay is needed.
ensure_control_iso_mount() {
    local mnt="/mnt/iso"
    if [[ -f "${mnt}/compose.yaml" && -f "${mnt}/web/dump.sql" ]]; then
        printf '%s' "$mnt"
        return 0
    fi
    mkdir -p "$mnt"

    if [[ -b /dev/sr0 ]] && mount -o ro /dev/sr0 "$mnt" 2>/dev/null; then
        if [[ -f "${mnt}/compose.yaml" ]]; then
            printf '%s' "$mnt"
            return 0
        fi
        umount "$mnt" 2>/dev/null || true
    fi

    if [[ ! -s /root/Additional.iso ]]; then
        log_info "Скачивание Additional.iso на ${CONTROL_NODE} из ${ISO_URL} ..." >&2
        wget --no-hsts -q --show-progress -O /root/Additional.iso "$ISO_URL" \
            || wget --no-hsts -O /root/Additional.iso "$ISO_URL" \
            || die "Не удалось скачать Additional.iso по адресу ${ISO_URL} (подключи ISO к CD-ROM ВМ или передай --iso-url)"
    fi

    mount -o loop,ro /root/Additional.iso "$mnt" 2>/dev/null || true
    [[ -f "${mnt}/compose.yaml" ]] || die "В образе Additional.iso не найден compose.yaml"
    printf '%s' "$mnt"
}

# Stages `web/` (dump.sql, index.php, logo.png) onto HQ-SRV:/mnt/iso/web
stage_web_assets_to_hqsrv() {
    local has_local
    has_local="$(ssh_run_root hq-srv <<'EOF'
mkdir -p /mnt/iso
if [[ -f /mnt/iso/web/dump.sql && -f /mnt/iso/web/index.php ]]; then
    echo "READY"
    exit 0
fi
if [[ -b /dev/sr0 ]] && mount -o ro /dev/sr0 /mnt/iso 2>/dev/null; then
    if [[ -f /mnt/iso/web/dump.sql ]]; then
        echo "READY"
        exit 0
    fi
    umount /mnt/iso 2>/dev/null || true
fi
if [[ -s /root/Additional.iso ]] && mount -o loop,ro /root/Additional.iso /mnt/iso 2>/dev/null; then
    if [[ -f /mnt/iso/web/dump.sql ]]; then
        echo "READY"
        exit 0
    fi
fi
echo "NEED_RELAY"
EOF
)"
    if [[ "$has_local" == "READY" ]]; then
        log_ok "Файлы /mnt/iso/web/* обнаружены локально на HQ-SRV"
        return 0
    fi

    log_info "Подготовка каталога /mnt/iso/web/* (21 КБ) из Additional.iso на HQ-SRV..."
    local mnt
    mnt="$(ensure_control_iso_mount)"
    tar -C "${mnt}/web" -cf - . \
        | ssh_pipe_root hq-srv "mkdir -p /mnt/iso/web && tar -C /mnt/iso/web -xf - && test -f /mnt/iso/web/dump.sql && test -f /mnt/iso/web/index.php"
    log_ok "Каталог /mnt/iso/web/* готов на HQ-SRV"
}

# Stages `compose.yaml` + `docker/*.tar` onto BR-SRV:/mnt/iso
stage_docker_assets_to_brsrv() {
    local status
    status="$(ssh_run_root br-srv "ISO_URL=${ISO_URL}" <<'EOF'
mkdir -p /mnt/iso
if [[ -f /mnt/iso/compose.yaml && -f /mnt/iso/docker/site_latest.tar ]]; then
    echo "READY:/mnt/iso"
    exit 0
fi
if [[ -b /dev/sr0 ]] && mount -o ro /dev/sr0 /mnt/iso 2>/dev/null; then
    if [[ -f /mnt/iso/compose.yaml && -f /mnt/iso/docker/site_latest.tar ]]; then
        echo "READY:/mnt/iso"
        exit 0
    fi
    umount /mnt/iso 2>/dev/null || true
fi
if [[ -s /root/Additional.iso ]] && mount -o loop,ro /root/Additional.iso /mnt/iso 2>/dev/null; then
    if [[ -f /mnt/iso/compose.yaml && -f /mnt/iso/docker/site_latest.tar ]]; then
        echo "READY:/mnt/iso"
        exit 0
    fi
fi
if wget --no-hsts --spider -q -T 5 -t 1 "$ISO_URL" 2>/dev/null; then
    wget --no-hsts -q -O /root/Additional.iso "$ISO_URL"
    mount -o loop,ro /root/Additional.iso /mnt/iso
    if [[ -f /mnt/iso/compose.yaml && -f /mnt/iso/docker/site_latest.tar ]]; then
        echo "READY:/mnt/iso"
        exit 0
    fi
fi
echo "NEED_RELAY"
EOF
)"
    if [[ "$status" == READY:* ]]; then
        log_ok "Образы Docker и compose.yaml готовы на BR-SRV (/mnt/iso)"
        return 0
    fi

    log_info "Потоковая подготовка /mnt/iso (compose.yaml и docker/*.tar) на BR-SRV..."
    local mnt
    mnt="$(ensure_control_iso_mount)"
    tar -C "$mnt" -cf - compose.yaml docker/mariadb_latest.tar docker/site_latest.tar \
        | ssh_pipe_root br-srv "mkdir -p /mnt/iso && tar -C /mnt/iso -xf - && test -f /mnt/iso/compose.yaml && test -f /mnt/iso/docker/site_latest.tar && test -f /mnt/iso/docker/mariadb_latest.tar"
    log_ok "Docker-артефакты готовы в /mnt/iso на BR-SRV"
}

# --- [MODULE: 20_mod1.sh] ---
# ==============================================================================
# 20_mod1.sh — Модуль 1: Развёртывание виртуальной сетевой инфраструктуры (27 б.)
# Все команды настройки вводятся вживую в открытые терминалы всех ВМ.
# ==============================================================================

mod1_configure_isp() {
    log_stage "[М1 | 1/7] Настройка ISP (hostname, TZ, IP, ip_forward, nftables NAT)"
    tty_run_node --timeout 600 isp "__POKS_TZ__=${POKS_TZ}" <<'EOF'
sed -i '/cdrom:/s/^/#/' /etc/apt/sources.list 2>/dev/null || true
hostnamectl set-hostname isp.au-team.irpo
timedatectl set-timezone __POKS_TZ__
history -a && exec bash

cat >/etc/hosts <<'HOSTS'
127.0.0.1       localhost
172.16.1.1      isp.au-team.irpo isp
::1             localhost ip6-localhost ip6-loopback
HOSTS

DEBIAN_FRONTEND=noninteractive apt-get update
DEBIAN_FRONTEND=noninteractive apt-get install -y -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" nftables openssh-server sshpass curl wget dnsutils python3

nmcli dev set ens4 managed no 2>/dev/null || true
nmcli dev set ens5 managed no 2>/dev/null || true

cat >/etc/network/interfaces <<'NET'
source /etc/network/interfaces.d/*

auto lo
iface lo inet loopback

allow-hotplug ens3
auto ens3
iface ens3 inet dhcp

auto ens4
iface ens4 inet static
    address 172.16.1.1/28

auto ens5
iface ens5 inet static
    address 172.16.2.1/28
NET

ip link set ens4 up && ip addr flush dev ens4 && ip addr add 172.16.1.1/28 dev ens4
ip link set ens5 up && ip addr flush dev ens5 && ip addr add 172.16.2.1/28 dev ens5

echo "net.ipv4.ip_forward = 1" >/etc/sysctl.d/99-forward.conf
sysctl --system

cat >/etc/nftables.conf <<'NFT'
flush ruleset

table inet filter {
    chain input {
        type filter hook input priority filter; policy accept;
    }
    chain forward {
        type filter hook forward priority filter; policy accept;
    }
    chain output {
        type filter hook output priority filter; policy accept;
    }
}

table ip nat {
    chain postrouting {
        type nat hook postrouting priority srcnat; policy accept;
        meta l4proto { gre, ipip, ospf } return
        oifname "ens3" masquerade
    }
}
NFT

nft -f /etc/nftables.conf
systemctl enable --now nftables
EOF

    ssh_run_root isp <<'EOF'
[[ "$(sysctl -n net.ipv4.ip_forward)" == "1" ]]
grep -q 'masquerade' <<<"$(nft list ruleset)"
EOF
    log_ok "ISP настроен в терминале (172.16.1.1/28, 172.16.2.1/28, PAT на ens3)"
}

discover_hq_cli_mac() {
    log_info "Автоматическое определение MAC-адреса HQ-CLI (ens3) для DHCP-резервации..."
    if resolve_node_auth hq-cli; then
        HQCLI_MAC="$(ssh_run_root hq-cli <<'EOF'
tr -d '[:space:]' </sys/class/net/ens3/address
EOF
)"
    fi

    if [[ -z "$HQCLI_MAC" ]] && resolve_node_auth hq-rtr; then
        HQCLI_MAC="$(ssh_run_root hq-rtr <<'EOF'
for i in $(seq 2 14); do
    ping -c 1 -W 1 "192.168.200.${i}" >/dev/null 2>&1 || true
done
ip neigh show | awk '/^192\.168\.200\./ && $0 ~ /lladdr/ {print $5; exit}'
EOF
)"
    fi

    if [[ ! "$HQCLI_MAC" =~ ^([0-9a-fA-F]{2}:){5}[0-9a-fA-F]{2}$ ]]; then
        die "Не удалось считать MAC-адрес HQ-CLI (проверь, что HQ-CLI запущен с временным IP 192.168.200.2/28 и включён SSH)."
    fi
    log_ok "MAC-адрес HQ-CLI (ens3): ${HQCLI_MAC}"
}

mod1_configure_hq_rtr() {
    if [[ -z "$HQCLI_MAC" ]]; then
        discover_hq_cli_mac
    fi

    log_stage "[М1 | 2/7] Настройка HQ-RTR (net_admin, OVS hq-sw VLAN 100/200/999, GRE tun1, OSPF MD5, DHCP)"

    tty_run_node --timeout 600 hq-rtr "__POKS_TZ__=${POKS_TZ}" "__HQCLI_MAC__=${HQCLI_MAC}" <<'EOF'
systemctl stop NetworkManager 2>/dev/null || true
sed -i '/cdrom:/s/^/#/' /etc/apt/sources.list 2>/dev/null || true
hostnamectl set-hostname hq-rtr.au-team.irpo
timedatectl set-timezone __POKS_TZ__
history -a && exec bash

cat >/etc/hosts <<'HOSTS'
127.0.0.1       localhost
192.168.100.1   hq-rtr.au-team.irpo hq-rtr
::1             localhost ip6-localhost ip6-loopback
HOSTS

echo "nameserver 8.8.8.8" >/etc/resolv.conf
DEBIAN_FRONTEND=noninteractive apt-get update
DEBIAN_FRONTEND=noninteractive apt-get install -y -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" openvswitch-switch frr isc-dhcp-server nftables sudo openssh-server dnsutils curl python3

id -u net_admin >/dev/null 2>&1 || useradd -m -s /bin/bash net_admin
echo 'net_admin:P@ssw0rd' | chpasswd
usermod -aG sudo net_admin
echo 'net_admin ALL=(ALL:ALL) NOPASSWD: ALL' >/etc/sudoers.d/net_admin
chmod 0440 /etc/sudoers.d/net_admin

echo "net.ipv4.ip_forward = 1" >/etc/sysctl.d/99-forward.conf
sysctl --system

cat >/etc/nftables.conf <<'NFT'
flush ruleset

table inet filter {
    chain input   { type filter hook input priority filter; policy accept; }
    chain forward { type filter hook forward priority filter; policy accept; }
    chain output  { type filter hook output priority filter; policy accept; }
}

table ip nat {
    chain prerouting {
        type nat hook prerouting priority dstnat; policy accept;
    }
    chain postrouting {
        type nat hook postrouting priority srcnat; policy accept;
        meta l4proto { gre, ipip, ospf } return
        oifname "ens3" masquerade
    }
}
NFT

nft -f /etc/nftables.conf
systemctl enable --now nftables

cat >/etc/default/isc-dhcp-server <<'DHCPDEF'
INTERFACESv4="vlan200"
INTERFACESv6=""
DHCPDEF

cat >/etc/dhcp/dhcpd.conf <<'DHCPCONF'
option domain-name "au-team.irpo";
option domain-name-servers 192.168.100.2;
default-lease-time 600;
max-lease-time 7200;
ddns-update-style none;
authoritative;

subnet 192.168.200.0 netmask 255.255.255.240 {
    range 192.168.200.3 192.168.200.14;
    option routers 192.168.200.1;
    option subnet-mask 255.255.255.240;
    option domain-name-servers 192.168.100.2;
    option domain-name "au-team.irpo";
}

host hq-cli {
    hardware ethernet __HQCLI_MAC__;
    fixed-address 192.168.200.2;
}
DHCPCONF

dhcpd -t -cf /etc/dhcp/dhcpd.conf
EOF

    log_info "Живой ввод OVS (hq-sw: vlan100/200/999), GRE tun1, FRR OSPF и DHCP в терминал HQ-RTR..."
    tty_run_node --detached ovs_cutover 120 --timeout 120 hq-rtr <<'EOF'
systemctl disable --now NetworkManager 2>/dev/null || true
systemctl enable --now openvswitch-switch

ovs-vsctl --may-exist add-br hq-sw
ovs-vsctl --may-exist add-port hq-sw ens4 tag=100 -- set port ens4 tag=100
ovs-vsctl --may-exist add-port hq-sw ens5 tag=200 -- set port ens5 tag=200
ip link show ens6 >/dev/null 2>&1 && ovs-vsctl --may-exist add-port hq-sw ens6 tag=999 -- set port ens6 tag=999 || true

ovs-vsctl --may-exist add-port hq-sw vlan100 tag=100 -- set interface vlan100 type=internal
ovs-vsctl --may-exist add-port hq-sw vlan200 tag=200 -- set interface vlan200 type=internal
ovs-vsctl --may-exist add-port hq-sw vlan999 tag=999 -- set interface vlan999 type=internal

cat >/etc/network/interfaces <<'NET'
source /etc/network/interfaces.d/*

auto lo
iface lo inet loopback

auto ens3
iface ens3 inet static
    address 172.16.1.2/28
    gateway 172.16.1.1

allow-ovs hq-sw
iface hq-sw inet manual
    ovs_type OVSBridge
    ovs_ports ens4 ens5 ens6 vlan100 vlan200 vlan999

auto ens4
iface ens4 inet manual
    pre-up ip link set ens4 up

auto ens5
iface ens5 inet manual
    pre-up ip link set ens5 up

auto ens6
iface ens6 inet manual
    pre-up ip link set ens6 up

auto vlan100
iface vlan100 inet static
    address 192.168.100.1/27
    pre-up systemctl start openvswitch-switch || true

auto vlan200
iface vlan200 inet static
    address 192.168.200.1/28
    pre-up systemctl start openvswitch-switch || true

auto vlan999
iface vlan999 inet static
    address 192.168.99.1/29
    pre-up systemctl start openvswitch-switch || true

auto tun1
iface tun1 inet static
    address 10.10.10.1/30
    pre-up ip tunnel del tun1 2>/dev/null || true
    pre-up ip tunnel add tun1 mode gre local 172.16.1.2 remote 172.16.2.2 ttl 64
    post-down ip tunnel del tun1 2>/dev/null || true
NET

for p in ens4 ens5 ens6; do ip link show "$p" >/dev/null 2>&1 && ip addr flush dev "$p" && ip link set "$p" up || true; done
ip link set hq-sw up

ip link set ens3 up && ip addr flush dev ens3 && ip addr add 172.16.1.2/28 dev ens3
ip route replace default via 172.16.1.1 dev ens3

ip link set vlan100 up && ip addr flush dev vlan100 && ip addr add 192.168.100.1/27 dev vlan100
ip link set vlan200 up && ip addr flush dev vlan200 && ip addr add 192.168.200.1/28 dev vlan200
ip link set vlan999 up && ip addr flush dev vlan999 && ip addr add 192.168.99.1/29 dev vlan999

ip tunnel del tun1 2>/dev/null || true
ip tunnel add tun1 mode gre local 172.16.1.2 remote 172.16.2.2 ttl 64
ip addr add 10.10.10.1/30 dev tun1
ip link set tun1 up

nft -f /etc/nftables.conf

sed -i 's/^ospfd=no/ospfd=yes/' /etc/frr/daemons
systemctl enable --now frr
systemctl restart frr
sleep 2

vtysh \
    -c "conf t" \
    -c "router ospf" \
    -c "ospf router-id 1.1.1.1" \
    -c "network 10.10.10.0/30 area 0" \
    -c "network 192.168.100.0/27 area 0" \
    -c "network 192.168.200.0/28 area 0" \
    -c "network 192.168.99.0/29 area 0" \
    -c "area 0 authentication message-digest" \
    -c "passive-interface default" \
    -c "no passive-interface tun1" \
    -c "exit" \
    -c "interface tun1" \
    -c "ip ospf authentication message-digest" \
    -c "ip ospf message-digest-key 1 md5 P@ssw0rd" \
    -c "exit" \
    -c "exit" \
    -c "write memory"

rm -f /var/lib/dhcp/dhcpd.leases~
touch /var/lib/dhcp/dhcpd.leases
systemctl reset-failed isc-dhcp-server 2>/dev/null || true
systemctl enable --now isc-dhcp-server
systemctl restart isc-dhcp-server
EOF

    ssh_run_root hq-rtr <<'EOF'
ovs-vsctl br-exists hq-sw
grep -q '192.168.100.1/27' <<<"$(ip -4 addr show vlan100)"
grep -q '192.168.200.1/28' <<<"$(ip -4 addr show vlan200)"
grep -q '192.168.99.1/29' <<<"$(ip -4 addr show vlan999)"
systemctl is-active --quiet frr
systemctl is-active --quiet isc-dhcp-server
EOF
    log_ok "HQ-RTR настроен в терминале (OVS hq-sw, VLAN 100/200/999, GRE tun1, FRR OSPF MD5, DHCP)"
}

mod1_configure_br_rtr() {
    log_stage "[М1 | 3/7] Настройка BR-RTR (net_admin, IP, PAT на ens3, GRE tun1, FRR OSPF MD5)"
    tty_run_node --timeout 600 br-rtr "__POKS_TZ__=${POKS_TZ}" <<'EOF'
systemctl disable --now NetworkManager 2>/dev/null || true
sed -i '/cdrom:/s/^/#/' /etc/apt/sources.list 2>/dev/null || true
hostnamectl set-hostname br-rtr.au-team.irpo
timedatectl set-timezone __POKS_TZ__
history -a && exec bash

cat >/etc/hosts <<'HOSTS'
127.0.0.1       localhost
172.16.10.1     br-rtr.au-team.irpo br-rtr
::1             localhost ip6-localhost ip6-loopback
HOSTS

echo "nameserver 8.8.8.8" >/etc/resolv.conf
DEBIAN_FRONTEND=noninteractive apt-get update
DEBIAN_FRONTEND=noninteractive apt-get install -y -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" frr nftables sudo openssh-server dnsutils curl python3

id -u net_admin >/dev/null 2>&1 || useradd -m -s /bin/bash net_admin
echo 'net_admin:P@ssw0rd' | chpasswd
usermod -aG sudo net_admin
echo 'net_admin ALL=(ALL:ALL) NOPASSWD: ALL' >/etc/sudoers.d/net_admin
chmod 0440 /etc/sudoers.d/net_admin

cat >/etc/network/interfaces <<'NET'
source /etc/network/interfaces.d/*

auto lo
iface lo inet loopback

auto ens3
iface ens3 inet static
    address 172.16.2.2/28
    gateway 172.16.2.1

auto ens4
iface ens4 inet static
    address 172.16.10.1/30

auto tun1
iface tun1 inet static
    address 10.10.10.2/30
    pre-up ip tunnel del tun1 2>/dev/null || true
    pre-up ip tunnel add tun1 mode gre local 172.16.2.2 remote 172.16.1.2 ttl 64
    post-down ip tunnel del tun1 2>/dev/null || true
NET

ip link set ens3 up && ip addr replace 172.16.2.2/28 dev ens3
ip route replace default via 172.16.2.1 dev ens3

ip link set ens4 up && ip addr replace 172.16.10.1/30 dev ens4
ip route replace 172.16.20.0/28 via 172.16.10.2 dev ens4 2>/dev/null || true

ip tunnel del tun1 2>/dev/null || true
ip tunnel add tun1 mode gre local 172.16.2.2 remote 172.16.1.2 ttl 64
ip addr add 10.10.10.2/30 dev tun1
ip link set tun1 up

echo "net.ipv4.ip_forward = 1" >/etc/sysctl.d/99-forward.conf
sysctl --system

cat >/etc/nftables.conf <<'NFT'
flush ruleset

table inet filter {
    chain input   { type filter hook input priority filter; policy accept; }
    chain forward { type filter hook forward priority filter; policy accept; }
    chain output  { type filter hook output priority filter; policy accept; }
}

table ip nat {
    chain prerouting {
        type nat hook prerouting priority dstnat; policy accept;
    }
    chain postrouting {
        type nat hook postrouting priority srcnat; policy accept;
        meta l4proto { gre, ipip, ospf } return
        oifname "ens3" masquerade
    }
}
NFT

nft -f /etc/nftables.conf
systemctl enable --now nftables

sed -i 's/^ospfd=no/ospfd=yes/' /etc/frr/daemons
systemctl enable --now frr
systemctl restart frr
sleep 2

vtysh \
    -c "conf t" \
    -c "router ospf" \
    -c "ospf router-id 2.2.2.2" \
    -c "network 10.10.10.0/30 area 0" \
    -c "network 172.16.10.0/30 area 0" \
    -c "area 0 authentication message-digest" \
    -c "passive-interface default" \
    -c "no passive-interface tun1" \
    -c "no passive-interface ens4" \
    -c "exit" \
    -c "interface tun1" \
    -c "ip ospf authentication message-digest" \
    -c "ip ospf message-digest-key 1 md5 P@ssw0rd" \
    -c "exit" \
    -c "interface ens4" \
    -c "ip ospf authentication message-digest" \
    -c "ip ospf message-digest-key 1 md5 P@ssw0rd" \
    -c "exit" \
    -c "exit" \
    -c "write memory"
EOF

    ssh_run_root br-rtr <<'EOF'
grep -q '10.10.10.2/30' <<<"$(ip -4 addr show tun1)"
systemctl is-active --quiet frr
EOF
    log_ok "BR-RTR настроен в терминале (GRE tun1 10.10.10.2/30, FRR OSPF MD5)"
}

mod1_configure_br_fw() {
    log_stage "[М1 | 4/7] Настройка BR-FW (чистая маршрутизация без NAT, sshuser UID 2027, FRR OSPF MD5)"
    tty_run_node --timeout 600 br-fw "__POKS_TZ__=${POKS_TZ}" <<'EOF'
systemctl disable --now NetworkManager 2>/dev/null || true
sed -i '/cdrom:/s/^/#/' /etc/apt/sources.list 2>/dev/null || true
hostnamectl set-hostname br-fw.au-team.irpo
timedatectl set-timezone __POKS_TZ__
history -a && exec bash

cat >/etc/hosts <<'HOSTS'
127.0.0.1       localhost
172.16.20.1     br-fw.au-team.irpo br-fw
::1             localhost ip6-localhost ip6-loopback
HOSTS

echo "nameserver 8.8.8.8" >/etc/resolv.conf
DEBIAN_FRONTEND=noninteractive apt-get update
DEBIAN_FRONTEND=noninteractive apt-get install -y -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" frr nftables sudo openssh-server dnsutils curl python3

useradd -m -u 2027 -s /bin/bash sshuser 2>/dev/null || usermod -u 2027 sshuser 2>/dev/null || true
echo 'sshuser:P@ssw0rd' | chpasswd
usermod -aG sudo sshuser
echo 'sshuser ALL=(ALL:ALL) NOPASSWD: ALL' >/etc/sudoers.d/sshuser
chmod 0440 /etc/sudoers.d/sshuser

cat >/etc/network/interfaces <<'NET'
source /etc/network/interfaces.d/*

auto lo
iface lo inet loopback

auto ens3
iface ens3 inet static
    address 172.16.10.2/30
    gateway 172.16.10.1

auto ens4
iface ens4 inet static
    address 172.16.20.1/28
NET

ip link set ens3 up && ip addr replace 172.16.10.2/30 dev ens3
ip route replace default via 172.16.10.1 dev ens3
ip link set ens4 up && ip addr replace 172.16.20.1/28 dev ens4

echo "net.ipv4.ip_forward = 1" >/etc/sysctl.d/99-forward.conf
sysctl --system

cat >/etc/nftables.conf <<'NFT'
flush ruleset

table inet filter {
    chain input   { type filter hook input priority filter; policy accept; }
    chain forward { type filter hook forward priority filter; policy accept; }
    chain output  { type filter hook output priority filter; policy accept; }
}
NFT

nft -f /etc/nftables.conf
systemctl enable --now nftables

sed -i 's/^ospfd=no/ospfd=yes/' /etc/frr/daemons
systemctl enable --now frr
systemctl restart frr
sleep 2

vtysh \
    -c "conf t" \
    -c "router ospf" \
    -c "ospf router-id 3.3.3.3" \
    -c "network 172.16.10.0/30 area 0" \
    -c "network 172.16.20.0/28 area 0" \
    -c "area 0 authentication message-digest" \
    -c "passive-interface default" \
    -c "no passive-interface ens3" \
    -c "exit" \
    -c "interface ens3" \
    -c "ip ospf authentication message-digest" \
    -c "ip ospf message-digest-key 1 md5 P@ssw0rd" \
    -c "exit" \
    -c "exit" \
    -c "write memory"
EOF

    if resolve_node_auth br-rtr; then
        tty_run_node --timeout 60 br-rtr <<'EOF' || true
ip route del 172.16.20.0/28 via 172.16.10.2 dev ens4 2>/dev/null || true
EOF
    fi

    ssh_run_root br-fw <<'EOF'
systemctl is-active --quiet frr
! grep -q 'masquerade' <<<"$(nft list ruleset)"
EOF
    log_ok "BR-FW настроен в терминале (OSPF Full с BR-RTR, чистая маршрутизация без лишнего NAT)"
}

mod1_configure_hq_srv() {
    log_stage "[М1 | 5/7] Настройка HQ-SRV (sshuser UID 2027, DNS dnsmasq Таблица 1 + AD-подзоны, SSH :2027)"

    tty_run_node --detached hqsrv_m1 120 --timeout 600 hq-srv "__POKS_TZ__=${POKS_TZ}" <<'EOF'
systemctl disable --now NetworkManager 2>/dev/null || true
sed -i '/cdrom:/s/^/#/' /etc/apt/sources.list 2>/dev/null || true
hostnamectl set-hostname hq-srv.au-team.irpo
timedatectl set-timezone __POKS_TZ__
history -a && exec bash

cat >/etc/hosts <<'HOSTS'
127.0.0.1       localhost
192.168.100.2   hq-srv.au-team.irpo hq-srv
::1             localhost ip6-localhost ip6-loopback
HOSTS

echo "nameserver 8.8.8.8" >/etc/resolv.conf

cat >/etc/network/interfaces <<'NET'
source /etc/network/interfaces.d/*

auto lo
iface lo inet loopback

auto ens3
iface ens3 inet static
    address 192.168.100.2/27
    gateway 192.168.100.1
NET

ip link set ens3 up && ip addr replace 192.168.100.2/27 dev ens3
ip route replace default via 192.168.100.1 dev ens3

DEBIAN_FRONTEND=noninteractive apt-get update
DEBIAN_FRONTEND=noninteractive apt-get install -y -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" dnsmasq dnsutils sudo openssh-server curl python3

useradd -m -u 2027 -s /bin/bash sshuser 2>/dev/null || usermod -u 2027 sshuser 2>/dev/null || true
echo 'sshuser:P@ssw0rd' | chpasswd
usermod -aG sudo sshuser
echo 'sshuser ALL=(ALL:ALL) NOPASSWD: ALL' >/etc/sudoers.d/sshuser
chmod 0440 /etc/sudoers.d/sshuser

systemctl disable --now systemd-resolved 2>/dev/null || true

cat >/etc/dnsmasq.conf <<'DNS'
domain-needed
bogus-priv
no-resolv
no-hosts
listen-address=127.0.0.1,192.168.100.2
bind-interfaces
domain=au-team.irpo

server=77.88.8.8
server=8.8.8.8

host-record=au-team.irpo,172.16.20.2
server=/_msdcs.au-team.irpo/172.16.20.2
server=/_sites.au-team.irpo/172.16.20.2
server=/_tcp.au-team.irpo/172.16.20.2
server=/_udp.au-team.irpo/172.16.20.2
server=/DomainDnsZones.au-team.irpo/172.16.20.2
server=/ForestDnsZones.au-team.irpo/172.16.20.2

address=/hq-rtr.au-team.irpo/192.168.100.1
address=/br-rtr.au-team.irpo/172.16.10.1
address=/br-fw.au-team.irpo/172.16.20.1
address=/hq-srv.au-team.irpo/192.168.100.2
address=/hq-cli.au-team.irpo/192.168.200.2
address=/br-srv.au-team.irpo/172.16.20.2
address=/web.au-team.irpo/172.16.1.1
address=/docker.au-team.irpo/172.16.2.1

ptr-record=2.100.168.192.in-addr.arpa,hq-srv.au-team.irpo
ptr-record=2.20.16.172.in-addr.arpa,br-srv.au-team.irpo
DNS

dnsmasq --test
systemctl enable --now dnsmasq
systemctl restart dnsmasq

cat >/etc/resolv.conf <<'RES'
search au-team.irpo
nameserver 127.0.0.1
RES

rm -f /etc/ssh/sshd_config.d/00-bootstrap.conf
sed -i 's/^[[:space:]]*Port[[:space:]]\+/#Port /' /etc/ssh/sshd_config
sed -i 's/^[[:space:]]*PermitRootLogin[[:space:]]\+/#PermitRootLogin /' /etc/ssh/sshd_config

echo "Authorized access only" >/etc/ssh_banner
cat >/etc/ssh/sshd_config.d/99-exam.conf <<'SSHD'
Port 2027
PermitRootLogin no
AllowUsers sshuser
MaxAuthTries 2
Banner /etc/ssh_banner
SSHD

systemctl disable --now ssh.socket 2>/dev/null || true
systemctl enable ssh.service 2>/dev/null || true
sshd -t
systemctl restart ssh
EOF

    invalidate_node_auth hq-srv
    wait_node_ssh hq-srv 30
    ssh_run_root hq-srv "BANNER_TXT=${SSH_BANNER_TEXT}" <<'EOF'
[[ "$(id -u sshuser)" == "2027" ]]
systemctl is-active --quiet dnsmasq
grep -q ':2027 ' <<<"$(ss -tln)"
grep -Fxq "$BANNER_TXT" /etc/ssh_banner
EOF
    log_ok "HQ-SRV настроен в терминале (dnsmasq активен, SSH переведён на sshuser@192.168.100.2:${SSH_HARDENED_PORT})"
}

mod1_configure_br_srv() {
    log_stage "[М1 | 6/7] Настройка BR-SRV (sshuser UID 2027, DNS 192.168.100.2, SSH :2027)"

    tty_run_node --detached brsrv_m1 120 --timeout 600 br-srv "__POKS_TZ__=${POKS_TZ}" <<'EOF'
systemctl disable --now NetworkManager 2>/dev/null || true
sed -i '/cdrom:/s/^/#/' /etc/apt/sources.list 2>/dev/null || true
hostnamectl set-hostname br-srv.au-team.irpo
timedatectl set-timezone __POKS_TZ__
history -a && exec bash

cat >/etc/hosts <<'HOSTS'
127.0.0.1       localhost
172.16.20.2     br-srv.au-team.irpo br-srv
::1             localhost ip6-localhost ip6-loopback
HOSTS

cat >/etc/network/interfaces <<'NET'
source /etc/network/interfaces.d/*

auto lo
iface lo inet loopback

auto ens3
iface ens3 inet static
    address 172.16.20.2/28
    gateway 172.16.20.1
NET

ip link set ens3 up && ip addr replace 172.16.20.2/28 dev ens3
ip route replace default via 172.16.20.1 dev ens3

echo "nameserver 8.8.8.8" >/etc/resolv.conf
DEBIAN_FRONTEND=noninteractive apt-get update
DEBIAN_FRONTEND=noninteractive apt-get install -y -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" sudo openssh-server dnsutils curl wget python3

useradd -m -u 2027 -s /bin/bash sshuser 2>/dev/null || usermod -u 2027 sshuser 2>/dev/null || true
echo 'sshuser:P@ssw0rd' | chpasswd
usermod -aG sudo sshuser
echo 'sshuser ALL=(ALL:ALL) NOPASSWD: ALL' >/etc/sudoers.d/sshuser
chmod 0440 /etc/sudoers.d/sshuser

cat >/etc/resolv.conf <<'RES'
search au-team.irpo
nameserver 192.168.100.2
RES

rm -f /etc/ssh/sshd_config.d/00-bootstrap.conf
sed -i 's/^[[:space:]]*Port[[:space:]]\+/#Port /' /etc/ssh/sshd_config
sed -i 's/^[[:space:]]*PermitRootLogin[[:space:]]\+/#PermitRootLogin /' /etc/ssh/sshd_config

echo "Authorized access only" >/etc/ssh_banner
cat >/etc/ssh/sshd_config.d/99-exam.conf <<'SSHD'
Port 2027
PermitRootLogin no
AllowUsers sshuser
MaxAuthTries 2
Banner /etc/ssh_banner
SSHD

systemctl disable --now ssh.socket 2>/dev/null || true
systemctl enable ssh.service 2>/dev/null || true
sshd -t
systemctl restart ssh
EOF

    invalidate_node_auth br-srv
    wait_node_ssh br-srv 30
    ssh_run_root br-srv <<'EOF'
[[ "$(id -u sshuser)" == "2027" ]]
grep -q ':2027 ' <<<"$(ss -tln)"
EOF
    log_ok "BR-SRV настроен в терминале (SSH переведён на sshuser@172.16.20.2:${SSH_HARDENED_PORT})"
}

mod1_configure_hq_cli() {
    log_stage "[М1 | 7/7] Настройка HQ-CLI (hostname, TZ, sshuser, перевод ens3 на DHCP -> 192.168.200.2)"

    ssh_run_root hq-cli <<'EOF'
rm -f /etc/apt/sources.list.d/*yandex* /etc/apt/keyrings/yandex-browser.gpg
EOF

    tty_run_node --timeout 600 hq-cli "__POKS_TZ__=${POKS_TZ}" <<'EOF'
systemctl disable --now NetworkManager 2>/dev/null || true
sed -i '/cdrom:/s/^/#/' /etc/apt/sources.list 2>/dev/null || true
hostnamectl set-hostname hq-cli.au-team.irpo
timedatectl set-timezone __POKS_TZ__
history -a && exec bash

cat >/etc/hosts <<'HOSTS'
127.0.0.1       localhost
192.168.200.2   hq-cli.au-team.irpo hq-cli
::1             localhost ip6-localhost ip6-loopback
HOSTS

DEBIAN_FRONTEND=noninteractive apt-get update
DEBIAN_FRONTEND=noninteractive apt-get install -y -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" sudo openssh-server dnsutils curl wget python3

useradd -m -u 2027 -s /bin/bash sshuser 2>/dev/null || useradd -m -s /bin/bash sshuser 2>/dev/null || true
echo 'sshuser:P@ssw0rd' | chpasswd
usermod -aG sudo sshuser
echo 'sshuser ALL=(ALL:ALL) NOPASSWD: ALL' >/etc/sudoers.d/sshuser
chmod 0440 /etc/sudoers.d/sshuser
EOF

    log_info "Живой перевод HQ-CLI (ens3) со статики на DHCP (резервация 192.168.200.2) в терминале..."
    tty_run_node --detached dhcp_cutover 90 --timeout 90 hq-cli <<'EOF'
cat >/etc/network/interfaces <<'NET'
source /etc/network/interfaces.d/*

auto lo
iface lo inet loopback

auto ens3
iface ens3 inet dhcp
NET

ifdown --force ens3 2>/dev/null || true
ip addr flush dev ens3
ip link set ens3 up
ifup ens3 2>/dev/null || systemctl restart networking

cat >/etc/resolv.conf <<'RES'
search au-team.irpo
nameserver 192.168.100.2
RES
EOF

    HQCLI_LIVE_IP="$IP_HQCLI"
    wait_node_ssh hq-cli 45
    ssh_run_root hq-cli <<'EOF'
grep -q '192.168.200.2/28' <<<"$(ip -4 addr show ens3)"
EOF
    log_ok "HQ-CLI получил адрес ${IP_HQCLI}/28 по DHCP и DNS 192.168.100.2"
}

run_module_1() {
    log_stage "СТАРТ МОДУЛЯ 1 (27 баллов)"

    should_run_node isp    && mod1_configure_isp
    if [[ -z "$ONLY_NODE" || "$ONLY_NODE" == "hq-rtr" ]]; then
        discover_hq_cli_mac
    fi
    should_run_node hq-rtr && mod1_configure_hq_rtr
    should_run_node br-rtr && mod1_configure_br_rtr
    should_run_node br-fw  && mod1_configure_br_fw
    should_run_node hq-srv && mod1_configure_hq_srv
    should_run_node br-srv && mod1_configure_br_srv
    should_run_node hq-cli && mod1_configure_hq_cli

    if [[ -z "$ONLY_NODE" ]]; then
        local rnode
        for rnode in hq-rtr br-rtr br-fw; do
            tty_run_node --timeout 60 "$rnode" <<'EOF'
cat >/etc/resolv.conf <<'RES'
search au-team.irpo
nameserver 192.168.100.2
RES
EOF
        done
        log_ok "DNS 192.168.100.2 (au-team.irpo) прописан в терминалах HQ-RTR, BR-RTR и BR-FW"
    fi

    log_ok "МОДУЛЬ 1 УСПЕШНО ЗАВЕРШЁН"
}

# --- [MODULE: 30_mod2.sh] ---
# ==============================================================================
# 30_mod2.sh — Модуль 2: Настройка сетевых сервисов (24 балла)
# Все команды настройки вводятся вживую в открытые терминалы всех ВМ.
# ==============================================================================

mod2_configure_isp_chrony() {
    log_stage "[М2 | 1/7] Настройка Chrony NTP-сервера на ISP (stratum 5, allow 0.0.0.0/0)"
    ssh_run_root isp <<'EOF'
if [[ -f /etc/chrony/chrony.conf && ! -f /etc/chrony/chrony.conf.orig ]]; then
    cp -a /etc/chrony/chrony.conf /etc/chrony/chrony.conf.orig
fi
sed -i '/# POKS_NTP_BEGIN/,/# POKS_NTP_END/d' /etc/chrony/chrony.conf 2>/dev/null || true
EOF

    tty_run_node --timeout 300 isp <<'EOF'
DEBIAN_FRONTEND=noninteractive apt-get install -y -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" chrony
sed -i '/^server ntp1\.vniiftri\.ru/d; /^local stratum 5/d; /^allow 0\.0\.0\.0\/0/d' /etc/chrony/chrony.conf
sed -i 's/^[[:space:]]*pool /#pool /; s/^[[:space:]]*server /#server /; s|^[[:space:]]*sourcedir /run/chrony-dhcp|#sourcedir /run/chrony-dhcp|' /etc/chrony/chrony.conf

cat >>/etc/chrony/chrony.conf <<'NTP'
server ntp1.vniiftri.ru iburst prefer
local stratum 5
allow 0.0.0.0/0
NTP

systemctl enable --now chrony
systemctl restart chrony
chronyc makestep 2>/dev/null || true
EOF

    ssh_run_root isp <<'EOF'
systemctl is-active --quiet chrony
grep -q '^local stratum 5' /etc/chrony/chrony.conf
EOF
    log_ok "ISP Chrony (stratum 5) настроен и активен"
}

configure_chrony_client() {
    local node="$1"
    local ntp_srv="$2"

    ssh_run_root "$node" <<'EOF'
if [[ -f /etc/chrony/chrony.conf && ! -f /etc/chrony/chrony.conf.orig ]]; then
    cp -a /etc/chrony/chrony.conf /etc/chrony/chrony.conf.orig
fi
sed -i '/# POKS_NTP_BEGIN/,/# POKS_NTP_END/d' /etc/chrony/chrony.conf 2>/dev/null || true
EOF

    tty_run_node --timeout 300 "$node" "__NTP_SRV__=${ntp_srv}" <<'EOF'
DEBIAN_FRONTEND=noninteractive apt-get install -y -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" chrony
sed -i '/^server 172\.16\./d' /etc/chrony/chrony.conf
sed -i 's/^[[:space:]]*pool /#pool /; s/^[[:space:]]*server /#server /; s|^[[:space:]]*sourcedir /run/chrony-dhcp|#sourcedir /run/chrony-dhcp|' /etc/chrony/chrony.conf
echo "server __NTP_SRV__ iburst prefer" >>/etc/chrony/chrony.conf
systemctl enable --now chrony
systemctl restart chrony
chronyc makestep 2>/dev/null || true
EOF
}

mod2_configure_hq_rtr_dnat() {
    log_stage "[М2 | 2/7] Настройка HQ-RTR (resolv.conf -> 192.168.100.2, DNAT 8080->80 и 2027->2027)"
    tty_run_node --timeout 120 hq-rtr <<'EOF'
cat >/etc/resolv.conf <<'RES'
search au-team.irpo
nameserver 192.168.100.2
RES

cat >/etc/nftables.conf <<'NFT'
flush ruleset

table inet filter {
    chain input   { type filter hook input priority filter; policy accept; }
    chain forward { type filter hook forward priority filter; policy accept; }
    chain output  { type filter hook output priority filter; policy accept; }
}

table ip nat {
    chain prerouting {
        type nat hook prerouting priority dstnat; policy accept;
        iifname "ens3" tcp dport 8080 dnat to 192.168.100.2:80
        iifname "ens3" tcp dport 2027 dnat to 192.168.100.2:2027
    }
    chain postrouting {
        type nat hook postrouting priority srcnat; policy accept;
        meta l4proto { gre, ipip, ospf } return
        oifname "ens3" masquerade
    }
}
NFT

nft -f /etc/nftables.conf
systemctl enable --now nftables
EOF

    ssh_run_root hq-rtr <<'EOF'
nat_out="$(nft list table ip nat)"
grep -q '192.168.100.2:80' <<<"$nat_out"
grep -q '192.168.100.2:2027' <<<"$nat_out"
EOF
    log_ok "HQ-RTR: DNS -> ${IP_HQSRV}, DNAT tcp/8080->192.168.100.2:80 и tcp/2027->192.168.100.2:2027 включён"
}

mod2_configure_br_rtr_dnat_ntp() {
    log_stage "[М2 | 3/7] Настройка BR-RTR (resolv.conf -> 192.168.100.2, Chrony -> 172.16.2.1, DNAT 8080 и 2027)"
    configure_chrony_client br-rtr "$IP_ISP_BR"

    tty_run_node --timeout 120 br-rtr <<'EOF'
cat >/etc/resolv.conf <<'RES'
search au-team.irpo
nameserver 192.168.100.2
RES

cat >/etc/nftables.conf <<'NFT'
flush ruleset

table inet filter {
    chain input   { type filter hook input priority filter; policy accept; }
    chain forward { type filter hook forward priority filter; policy accept; }
    chain output  { type filter hook output priority filter; policy accept; }
}

table ip nat {
    chain prerouting {
        type nat hook prerouting priority dstnat; policy accept;
        iifname "ens3" tcp dport 8080 dnat to 172.16.20.2:8080
        iifname "ens3" tcp dport 2027 dnat to 172.16.20.2:2027
    }
    chain postrouting {
        type nat hook postrouting priority srcnat; policy accept;
        meta l4proto { gre, ipip, ospf } return
        oifname "ens3" masquerade
    }
}
NFT

nft -f /etc/nftables.conf
systemctl enable --now nftables
EOF

    ssh_run_root br-rtr <<'EOF'
systemctl is-active --quiet chrony
nat_out="$(nft list table ip nat)"
grep -q '172.16.20.2:8080' <<<"$nat_out"
grep -q '172.16.20.2:2027' <<<"$nat_out"
EOF
    log_ok "BR-RTR: Chrony -> ${IP_ISP_BR}, DNS -> ${IP_HQSRV}, DNAT tcp/8080 и tcp/2027 -> 172.16.20.2 включён"
}

mod2_configure_br_fw_dns() {
    log_stage "[М2 | 4/7] Настройка BR-FW (перевод /etc/resolv.conf на 192.168.100.2)"
    tty_run_node --timeout 60 br-fw <<'EOF'
cat >/etc/resolv.conf <<'RES'
search au-team.irpo
nameserver 192.168.100.2
RES
EOF
    log_ok "BR-FW: /etc/resolv.conf переведён на ${IP_HQSRV} (${DOMAIN_LOWER})"
}

mod2_configure_hq_srv_web() {
    log_stage "[М2 | 5/7] Настройка HQ-SRV (Chrony -> 172.16.1.1, Apache2 + PHP + MariaDB webdb из Additional.iso)"
    configure_chrony_client hq-srv "$IP_ISP_HQ"
    stage_web_assets_to_hqsrv

    tty_run_node --timeout 600 hq-srv <<'EOF'
DEBIAN_FRONTEND=noninteractive apt-get update
DEBIAN_FRONTEND=noninteractive apt-get install -y -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" apache2 mariadb-server mariadb-client php libapache2-mod-php php-mysql curl

systemctl enable --now mariadb
systemctl enable --now apache2

mariadb <<'SQL'
DROP DATABASE IF EXISTS webdb;
CREATE DATABASE webdb CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
CREATE USER IF NOT EXISTS 'web'@'localhost' IDENTIFIED BY 'P@ssw0rd';
ALTER USER 'web'@'localhost' IDENTIFIED BY 'P@ssw0rd';
GRANT ALL PRIVILEGES ON webdb.* TO 'web'@'localhost';
FLUSH PRIVILEGES;
SQL

mariadb webdb </mnt/iso/web/dump.sql

rm -f /var/www/html/index.html
cp -f /mnt/iso/web/index.php /var/www/html/index.php
cp -f /mnt/iso/web/logo.png /var/www/html/logo.png 2>/dev/null || true

sed -i \
    -e 's/^[$]servername[[:space:]]*=.*/\x24servername = "localhost";/' \
    -e 's/^[$]username[[:space:]]*=.*/\x24username = "web";/' \
    -e 's/^[$]password[[:space:]]*=.*/\x24password = "P@ssw0rd";/' \
    -e 's/^[$]dbname[[:space:]]*=.*/\x24dbname = "webdb";/' \
    /var/www/html/index.php

php -l /var/www/html/index.php
chown -R www-data:www-data /var/www/html
systemctl restart apache2
EOF

    ssh_run_root hq-srv <<'EOF'
systemctl is-active --quiet chrony
page_html="$(curl -fsS http://127.0.0.1/)"
grep -q "DemoTest" <<<"$page_html"
EOF
    log_ok "HQ-SRV: Chrony активен, веб-приложение Apache + MariaDB (webdb / DemoTest) отвечает HTTP 200"
}

mod2_configure_br_srv_services() {
    log_stage "[М2 | 6/7] Настройка BR-SRV (Chrony, Samba AD DC ${DOMAIN_REALM}, Docker testapp :8080, Ansible)"
    configure_chrony_client br-srv "$IP_ISP_BR"

    log_info "Живое развёртывание контроллера домена Samba AD DC (${DOMAIN_REALM}) в терминале BR-SRV..."
    local already_dc
    already_dc="$(ssh_run_root br-srv "REALM=${DOMAIN_REALM}" "DOM_SHORT=${DOMAIN_SHORT}" <<'EOF'
if systemctl is-active --quiet samba-ad-dc 2>/dev/null \
    && samba-tool domain level show >/dev/null 2>&1 \
    && grep -qi "$REALM" /etc/samba/smb.conf 2>/dev/null \
    && grep -qi "$DOM_SHORT" /etc/samba/smb.conf 2>/dev/null; then
    echo "1"
else
    echo "0"
fi
EOF
)"

    if [[ "$already_dc" == "0" ]]; then
        tty_run_node --timeout 600 br-srv <<'EOF'
cat >/etc/hosts <<'HOSTS'
127.0.0.1       localhost
172.16.20.2     br-srv.au-team.irpo br-srv
::1             localhost ip6-localhost ip6-loopback
HOSTS

DEBIAN_FRONTEND=noninteractive apt-get update
DEBIAN_FRONTEND=noninteractive apt-get install -y -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" samba samba-ad-dc smbclient winbind krb5-user krb5-config attr acl dnsutils

systemctl disable --now systemd-resolved 2>/dev/null || true
systemctl stop smbd nmbd winbind samba-ad-dc 2>/dev/null || true
systemctl disable smbd nmbd winbind 2>/dev/null || true
systemctl mask smbd nmbd winbind 2>/dev/null || true

rm -f /etc/samba/smb.conf
rm -rf /var/lib/samba/private/* /var/lib/samba/sysvol/* /var/cache/samba/*

samba-tool domain provision \
    --use-rfc2307 \
    --realm="AU-TEAM.IRPO" \
    --domain="AU-TEAM" \
    --server-role=dc \
    --dns-backend=SAMBA_INTERNAL \
    --adminpass='P@ssw0rd' \
    --host-name=br-srv \
    --host-ip=172.16.20.2 \
    --option="dns forwarder = 192.168.100.2"

cp -f /var/lib/samba/private/krb5.conf /etc/krb5.conf
systemctl unmask samba-ad-dc 2>/dev/null || true
systemctl enable --now samba-ad-dc
systemctl restart samba-ad-dc
EOF
    fi

    ssh_run_root br-srv <<'EOF'
for _ in $(seq 1 25); do
    if samba-tool domain level show >/dev/null 2>&1; then
        break
    fi
    sleep 1
done
EOF

    tty_run_node --timeout 300 br-srv <<'EOF'
cat >/etc/resolv.conf <<'RES'
search au-team.irpo
nameserver 127.0.0.1
RES

samba-tool domain passwordsettings set --complexity=on --min-pwd-length=8 --account-lockout-threshold=5

samba-tool group show hq >/dev/null 2>&1 || samba-tool group add hq
for idx in 1 2 3 4 5; do samba-tool user show "hquser${idx}" >/dev/null 2>&1 || samba-tool user create "hquser${idx}" 'P@ssw0rd'; samba-tool group addmembers hq "hquser${idx}" 2>/dev/null || true; done

samba-tool dns add 127.0.0.1 au-team.irpo hq-rtr A 192.168.100.1 -U 'administrator%P@ssw0rd' 2>/dev/null || true
samba-tool dns add 127.0.0.1 au-team.irpo br-rtr A 172.16.10.1  -U 'administrator%P@ssw0rd' 2>/dev/null || true
samba-tool dns add 127.0.0.1 au-team.irpo br-fw  A 172.16.20.1  -U 'administrator%P@ssw0rd' 2>/dev/null || true
samba-tool dns add 127.0.0.1 au-team.irpo hq-srv A 192.168.100.2 -U 'administrator%P@ssw0rd' 2>/dev/null || true
samba-tool dns add 127.0.0.1 au-team.irpo hq-cli A 192.168.200.2 -U 'administrator%P@ssw0rd' 2>/dev/null || true
samba-tool dns add 127.0.0.1 au-team.irpo web    A 172.16.1.1   -U 'administrator%P@ssw0rd' 2>/dev/null || true
samba-tool dns add 127.0.0.1 au-team.irpo docker A 172.16.2.1   -U 'administrator%P@ssw0rd' 2>/dev/null || true
EOF

    ssh_run_root br-srv <<'EOF'
systemctl is-active --quiet samba-ad-dc
[[ "$(samba-tool group listmembers hq | wc -l)" -ge 5 ]]
EOF
    log_ok "BR-SRV: Samba AD DC (${DOMAIN_REALM}), группа hq и hquser1..hquser5 настроены"

    log_info "Живое развёртывание Docker-приложения testapp (:8080) в терминале BR-SRV..."
    stage_docker_assets_to_brsrv
    tty_run_node --timeout 600 br-srv <<'EOF'
DEBIAN_FRONTEND=noninteractive apt-get install -y -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" docker.io docker-compose-v2 || DEBIAN_FRONTEND=noninteractive apt-get install -y -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" docker.io docker-compose
systemctl enable --now docker

docker load -i /mnt/iso/docker/mariadb_latest.tar
docker load -i /mnt/iso/docker/site_latest.tar

mkdir -p /root/testapp
cp -f /mnt/iso/compose.yaml /root/testapp/compose.yaml
cd /root/testapp && (docker compose up -d || docker-compose up -d) && cd ~
EOF

    ssh_run_root br-srv <<'EOF'
ok_http=0
for _ in $(seq 1 30); do
    code="$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:8080/ || true)"
    if [[ "$code" =~ ^(200|301|302)$ ]]; then
        ok_http=1
        break
    fi
    sleep 2
done
((ok_http == 1)) || { echo "Docker testapp (:8080) не ответил HTTP 200/302 за 60 сек" >&2; exit 1; }
EOF
    log_ok "BR-SRV: Docker-стек testapp (:8080) запущен и отвечает"

    log_info "Живая настройка Ansible (/etc/ansible) в терминале BR-SRV..."
    tty_run_node --timeout 300 br-srv <<'EOF'
DEBIAN_FRONTEND=noninteractive apt-get install -y -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" ansible sshpass

mkdir -p /etc/ansible
cat >/etc/ansible/ansible.cfg <<'CFG'
[defaults]
inventory = /etc/ansible/hosts
host_key_checking = False
interpreter_python = /usr/bin/python3
deprecation_warnings = False
action_warnings = False
timeout = 15

[ssh_connection]
ssh_args = -o ControlMaster=auto -o ControlPersist=60s -o PubkeyAuthentication=no -o PreferredAuthentications=password -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null
CFG

cat >/etc/ansible/hosts <<'INV'
[hq]
hq-rtr ansible_host=192.168.100.1 ansible_port=22 ansible_user=net_admin
hq-srv ansible_host=192.168.100.2 ansible_port=2027 ansible_user=sshuser
hq-cli ansible_host=192.168.200.2 ansible_port=22 ansible_user=sshuser

[br]
br-rtr ansible_host=172.16.10.1 ansible_port=22 ansible_user=net_admin
br-fw  ansible_host=172.16.10.2 ansible_port=22 ansible_user=sshuser

[all:vars]
ansible_password=P@ssw0rd
ansible_become_password=P@ssw0rd
ansible_python_interpreter=/usr/bin/python3
INV

chmod 0600 /etc/ansible/hosts
EOF
    ssh_run_root br-srv "BRRTR_IP=${IP_BRRTR_LAN}" <<'EOF'
grep -Fq "$BRRTR_IP" /etc/ansible/hosts
EOF
    log_ok "BR-SRV: Ansible сконфигурирован в /etc/ansible"
}

mod2_configure_hq_cli_domain_browser() {
    log_stage "[М2 | 7/7] Настройка HQ-CLI (Chrony, ввод в домен ${DOMAIN_LOWER}, sudoers для hq, Яндекс Браузер)"
    ssh_run_root hq-cli <<'EOF'
rm -f /etc/apt/sources.list.d/*yandex* /etc/apt/keyrings/yandex-browser.gpg
EOF
    configure_chrony_client hq-cli "$IP_ISP_HQ"

    tty_run_node --timeout 600 hq-cli <<'EOF'
cat >/etc/resolv.conf <<'RES'
search au-team.irpo
nameserver 192.168.100.2
RES

DEBIAN_FRONTEND=noninteractive apt-get update
DEBIAN_FRONTEND=noninteractive apt-get install -y -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" realmd sssd sssd-tools libnss-sss libpam-sss adcli samba-common-bin oddjob oddjob-mkhomedir packagekit krb5-user curl gpg ca-certificates

cat >/etc/krb5.conf <<'KRB'
[libdefaults]
    default_realm = AU-TEAM.IRPO
    dns_lookup_realm = false
    dns_lookup_kdc = true
    rdns = false

[realms]
    AU-TEAM.IRPO = {
        kdc = br-srv.au-team.irpo
        admin_server = br-srv.au-team.irpo
    }

[domain_realm]
    .au-team.irpo = AU-TEAM.IRPO
    au-team.irpo = AU-TEAM.IRPO
KRB

realm list 2>/dev/null | grep -i 'au-team.irpo' >/dev/null || echo 'P@ssw0rd' | realm join --user=administrator au-team.irpo || echo 'P@ssw0rd' | realm join --membership-software=adcli --user=administrator au-team.irpo

DEBIAN_FRONTEND=noninteractive pam-auth-update --package --enable mkhomedir
realm permit --all
systemctl enable --now sssd
systemctl restart sssd

cat >/etc/sudoers.d/hq-users <<'SUDO'
%hq@au-team.irpo ALL=(ALL) /usr/bin/cat, /usr/bin/grep, /usr/bin/id
%hq ALL=(ALL) /usr/bin/cat, /usr/bin/grep, /usr/bin/id
SUDO

chmod 0440 /etc/sudoers.d/hq-users
visudo -cf /etc/sudoers.d/hq-users
EOF

    ssh_run_root hq-cli <<'EOF'
ok_id=0
for _ in $(seq 1 15); do
    if id "hquser1@au-team.irpo" >/dev/null 2>&1; then
        ok_id=1
        break
    fi
    sss_cache -E >/dev/null 2>&1 || true
    sleep 2
done
((ok_id == 1)) || { echo "SSSD на HQ-CLI не разрешил пользователя hquser1@au-team.irpo" >&2; exit 1; }
EOF

    if [[ "$SKIP_BROWSER" == "0" ]]; then
        log_info "Живая установка Яндекс Браузера в терминале HQ-CLI..."
        tty_run_node --timeout 900 hq-cli <<'EOF'
rm -f /etc/apt/sources.list.d/*yandex* /etc/apt/keyrings/yandex-browser.gpg
install -d -m 0755 /usr/share/keyrings
curl -fsSL https://repo.yandex.ru/yandex-browser/YANDEX-BROWSER-KEY.GPG | gpg --dearmor --yes -o /usr/share/keyrings/yandex-browser.gpg
chmod a+r /usr/share/keyrings/yandex-browser.gpg
echo "deb [arch=amd64 signed-by=/usr/share/keyrings/yandex-browser.gpg] https://repo.yandex.ru/yandex-browser/deb stable main" >/etc/apt/sources.list.d/yandex-browser.list
DEBIAN_FRONTEND=noninteractive apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y yandex-browser-stable || true
EOF

        ssh_run_root hq-cli <<'EOF'
if ! dpkg -s yandex-browser-stable >/dev/null 2>&1; then
    wget --no-hsts -q -O /tmp/yandex.deb "https://browser.yandex.ru/download?os=linux&package=deb&x64=1"
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq /tmp/yandex.deb
    rm -f /tmp/yandex.deb
fi
dpkg -s yandex-browser-stable >/dev/null 2>&1
EOF
    fi
    log_ok "HQ-CLI введён в домен ${DOMAIN_LOWER}, права sudo настроены (cat, grep, id)"
}

mod2_verify_ansible_ping() {
    log_info "Живой прогон Ansible (ansible all -m ping) в терминале BR-SRV..."
    tty_run_node --timeout 120 br-srv <<'EOF'
ansible all -m ping
EOF

    ssh_run_root br-srv <<'EOF'
out="$(ansible all -m ping 2>&1)"
pong_cnt="$(grep -c '"ping": "pong"' <<<"$out" || true)"
((pong_cnt == 5)) || { echo "Ожидалось 5 ответов pong, получено: ${pong_cnt}" >&2; exit 1; }
if grep -qi 'WARNING' <<<"$out"; then
    echo "Обнаружены предупреждения WARNING в выводе Ansible!" >&2; exit 1
fi
EOF
    log_ok "Ansible на BR-SRV: 5/5 узлов ответили pong без предупреждений"
}

run_module_2() {
    log_stage "СТАРТ МОДУЛЯ 2 (24 балла)"

    should_run_node isp    && mod2_configure_isp_chrony
    should_run_node hq-rtr && mod2_configure_hq_rtr_dnat
    should_run_node br-rtr && mod2_configure_br_rtr_dnat_ntp
    should_run_node br-fw  && mod2_configure_br_fw_dns
    should_run_node hq-srv && mod2_configure_hq_srv_web
    should_run_node br-srv && mod2_configure_br_srv_services
    should_run_node hq-cli && mod2_configure_hq_cli_domain_browser

    if [[ -z "$ONLY_NODE" || "$ONLY_NODE" == "br-srv" ]]; then
        mod2_verify_ansible_ping
    fi

    log_ok "МОДУЛЬ 2 УСПЕШНО ЗАВЕРШЁН"
}

# --- [MODULE: 40_check.sh] ---
# ==============================================================================
# 40_check.sh — Полный Read-Only Self-Check всех 7 ВМ (Модуль 1 + Модуль 2)
# ==============================================================================

CHECK_PASS=0
CHECK_FAIL=0

record_check() {
    local label="$1"
    local ok="$2"
    local detail="${3:-}"
    if [[ "$ok" == "1" ]]; then
        CHECK_PASS=$((CHECK_PASS + 1))
        if [[ -n "$detail" ]]; then
            printf '  %s[PASS]%s %-54s (%s)\n' "$C_GRN" "$C_RST" "$label" "$detail"
        else
            printf '  %s[PASS]%s %s\n' "$C_GRN" "$C_RST" "$label"
        fi
    else
        CHECK_FAIL=$((CHECK_FAIL + 1))
        if [[ -n "$detail" ]]; then
            printf '  %s[FAIL]%s %-54s (%s)\n' "$C_RED" "$C_RST" "$label" "$detail"
        else
            printf '  %s[FAIL]%s %s\n' "$C_RED" "$C_RST" "$label"
        fi
    fi
}

run_self_check() {
    log_stage "SELF-CHECK СТЕНДА ПОКС (7 ВМ — МОДУЛЬ 1 + МОДУЛЬ 2 = 51 БАЛЛ)"
    CHECK_PASS=0
    CHECK_FAIL=0

    # 1. Reachability, Hostname (FQDN) & Timezone across all 7 VMs
    printf '\n%s--- 1. Доступность SSH, FQDN и часовой пояс (%s) ---%s\n' "$C_BLD" "$POKS_TZ" "$C_RST"
    local n expected_fqdn info got_hn got_tz
    for n in isp hq-rtr br-rtr br-fw hq-srv br-srv hq-cli; do
        expected_fqdn="${n}.${DOMAIN_LOWER}"
        if ! resolve_node_auth "$n"; then
            record_check "${n}: SSH доступность" 0 "недоступен"
            continue
        fi
        info="$(ssh_run_root "$n" <<'EOF' 2>/dev/null || true
printf "%s|%s" "$(hostname)" "$(timedatectl show -p Timezone --value 2>/dev/null || cat /etc/timezone)"
EOF
)"
        IFS='|' read -r got_hn got_tz <<<"$info"
        if [[ "$got_hn" == "$expected_fqdn" && "$got_tz" == "$POKS_TZ" ]]; then
            record_check "${n}: FQDN + Timezone" 1 "${got_hn}, ${got_tz}"
        else
            record_check "${n}: FQDN + Timezone" 0 "got '${got_hn}' / '${got_tz}'"
        fi
    done

    # 2. Module 1: OVS, VLAN SVIs, GRE, OSPF + MD5, DHCP, NAT
    printf '\n%s--- 2. Сеть Модуля 1 (OVS VLAN 100/200/999, GRE, OSPF MD5, DHCP, NAT) ---%s\n' "$C_BLD" "$C_RST"

    if ssh_probe_root isp "[[ \$(sysctl -n net.ipv4.ip_forward) == 1 ]] && nft list ruleset | grep -q 'masquerade'" >/dev/null 2>&1; then
        record_check "ISP: ip_forward=1 и PAT masquerade на ens3" 1
    else
        record_check "ISP: ip_forward=1 и PAT masquerade на ens3" 0
    fi

    if ssh_probe_root hq-rtr "ovs-vsctl br-exists hq-sw && ip -4 addr show vlan100 | grep -q '${IP_HQRTR_V100}/27' && ip -4 addr show vlan200 | grep -q '${IP_HQRTR_V200}/28' && ip -4 addr show vlan999 | grep -q '${IP_HQRTR_V999}/29'" >/dev/null 2>&1; then
        record_check "HQ-RTR: OVS hq-sw + SVI vlan100(/27), vlan200(/28), vlan999(/29)" 1
    else
        record_check "HQ-RTR: OVS hq-sw + SVI vlan100(/27), vlan200(/28), vlan999(/29)" 0
    fi

    if ssh_probe_root hq-rtr "[[ -z \$(ip -4 -o addr show dev ens4) && -z \$(ip -4 -o addr show dev ens5) && -z \$(ip -4 -o addr show dev ens6) ]]" >/dev/null 2>&1; then
        record_check "HQ-RTR: отсутствие задвоенных IP на ens4/ens5/ens6" 1
    else
        record_check "HQ-RTR: отсутствие задвоенных IP на ens4/ens5/ens6" 0
    fi

    if ssh_probe_root hq-rtr "ip -4 addr show tun1 | grep -q '${IP_HQRTR_GRE}/30' && ping -c 1 -W 2 ${IP_BRRTR_GRE} >/dev/null" >/dev/null 2>&1; then
        record_check "GRE туннель tun1 (${IP_HQRTR_GRE} <-> ${IP_BRRTR_GRE})" 1
    else
        record_check "GRE туннель tun1 (${IP_HQRTR_GRE} <-> ${IP_BRRTR_GRE})" 0
    fi

    if ssh_probe_root br-rtr "vtysh -c 'show ip ospf neighbor' | grep -q '1.1.1.1.*Full' && vtysh -c 'show ip ospf neighbor' | grep -q '3.3.3.3.*Full' && grep -q 'message-digest-key 1 md5' /etc/frr/frr.conf" >/dev/null 2>&1; then
        record_check "FRR OSPF: соседства 1.1.1.1 <-> 2.2.2.2 <-> 3.3.3.3 Full + MD5" 1
    else
        record_check "FRR OSPF: соседства 1.1.1.1 <-> 2.2.2.2 <-> 3.3.3.3 Full + MD5" 0
    fi

    if ssh_probe_root br-fw "ip -4 addr show ens3 | grep -q '${IP_BRFW_WAN}/30' && ip -4 addr show ens4 | grep -q '${IP_BRFW_LAN}/28' && ! nft list ruleset | grep -q 'masquerade' && grep -q '${IP_HQSRV}' /etc/resolv.conf" >/dev/null 2>&1; then
        record_check "BR-FW: /30 + /28, без лишнего NAT, resolv.conf -> ${IP_HQSRV}" 1
    else
        record_check "BR-FW: /30 + /28, без лишнего NAT, resolv.conf -> ${IP_HQSRV}" 0
    fi

    if ssh_probe_root hq-cli "grep -q 'iface ens3 inet dhcp' /etc/network/interfaces && ip -4 addr show ens3 | grep -q '${IP_HQCLI}/28' && ping -c 1 -W 2 ${IP_BRSRV} >/dev/null" >/dev/null 2>&1; then
        record_check "HQ-CLI: DHCP резервация ${IP_HQCLI}/28 и L3-связность с BR-SRV" 1
    else
        record_check "HQ-CLI: DHCP резервация ${IP_HQCLI}/28 и L3-связность с BR-SRV" 0
    fi

    # 3. Users, Hardened SSH (:2027 + Banner + AllowUsers) & DNS Table 1
    printf '\n%s--- 3. Пользователи, защищённый SSH (:2027) и DNS (Таблица 1) ---%s\n' "$C_BLD" "$C_RST"

    if ssh_probe_root hq-rtr "id net_admin >/dev/null" >/dev/null 2>&1 && ssh_probe_root br-rtr "id net_admin >/dev/null" >/dev/null 2>&1; then
        record_check "HQ-RTR & BR-RTR: пользователь net_admin создан" 1
    else
        record_check "HQ-RTR & BR-RTR: пользователь net_admin создан" 0
    fi

    local srv banner_out
    for srv in hq-srv br-srv; do
        if ssh_probe_root "$srv" "[[ \$(id -u sshuser) == 2027 ]] && ss -tln | grep -q ':${SSH_HARDENED_PORT} ' && ! ss -tln | grep -q ':22 ' && grep -q '^Authorized access only' /etc/ssh_banner" >/dev/null 2>&1; then
            local pwrap s_ip
            prepare_proxy_for_node "$srv"
            pwrap="$LAST_PROXY_WRAPPER"
            s_ip="$(node_target_ip "$srv")"
            local -a bopts=(-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o PubkeyAuthentication=no -o PreferredAuthentications=password -o LogLevel=INFO)
            [[ -n "$pwrap" ]] && bopts+=(-o "ProxyCommand=${pwrap} %h %p")
            banner_out="$(SSHPASS="$EXAM_PASS" setsid -w sshpass -e ssh -n "${bopts[@]}" -p "$SSH_HARDENED_PORT" "sshuser@${s_ip}" "true" </dev/null 2>&1 || true)"
            if grep -q "Authorized access only" <<<"$banner_out"; then
                record_check "${srv}: sshuser(UID 2027), только порт 2027 и баннер" 1
            else
                record_check "${srv}: sshuser(UID 2027), только порт 2027 и баннер" 0 "баннер не выведен"
            fi
        else
            record_check "${srv}: sshuser(UID 2027), только порт 2027 и баннер" 0
        fi
    done

    if ssh_probe_root hq-cli "
        [[ \$(dig +short @192.168.100.2 hq-rtr.au-team.irpo A) == '192.168.100.1' ]] &&
        [[ \$(dig +short @192.168.100.2 br-rtr.au-team.irpo A) == '172.16.10.1' ]] &&
        [[ \$(dig +short @192.168.100.2 br-fw.au-team.irpo A)  == '172.16.20.1' ]] &&
        [[ \$(dig +short @192.168.100.2 hq-srv.au-team.irpo A) == '192.168.100.2' ]] &&
        [[ \$(dig +short @192.168.100.2 hq-cli.au-team.irpo A) == '192.168.200.2' ]] &&
        [[ \$(dig +short @192.168.100.2 br-srv.au-team.irpo A) == '172.16.20.2' ]] &&
        [[ \$(dig +short @192.168.100.2 web.au-team.irpo A)    == '172.16.1.1' ]] &&
        [[ \$(dig +short @192.168.100.2 docker.au-team.irpo A) == '172.16.2.1' ]] &&
        dig +short @192.168.100.2 -x 192.168.100.2 | grep -q 'hq-srv.au-team.irpo' &&
        dig +short @192.168.100.2 -x 172.16.20.2   | grep -q 'br-srv.au-team.irpo'
    " >/dev/null 2>&1; then
        record_check "DNS (HQ-SRV): все 8 A-записей и 2 PTR-записи Таблицы 1" 1
    else
        record_check "DNS (HQ-SRV): все 8 A-записей и 2 PTR-записи Таблицы 1" 0
    fi

    # 4. Module 2 Services: Chrony, Samba AD DC + HQ-CLI SSSD/sudo, Ansible, Web, Docker, DNAT, Yandex Browser
    printf '\n%s--- 4. Сервисы Модуля 2 (Chrony, Samba AD, Ansible, Web, Docker, DNAT, Браузер) ---%s\n' "$C_BLD" "$C_RST"

    if ssh_probe_root isp "systemctl is-active --quiet chrony && grep -q 'local stratum 5' /etc/chrony/chrony.conf" >/dev/null 2>&1 \
        && ssh_probe_root hq-srv "chronyc sources | grep -q '172.16.1.1'" >/dev/null 2>&1 \
        && ssh_probe_root hq-cli "chronyc sources | grep -q '172.16.1.1'" >/dev/null 2>&1 \
        && ssh_probe_root br-rtr "chronyc sources | grep -q '172.16.2.1'" >/dev/null 2>&1 \
        && ssh_probe_root br-srv "chronyc sources | grep -q '172.16.2.1'" >/dev/null 2>&1; then
        record_check "Chrony NTP: ISP stratum 5 + клиенты HQ-SRV, HQ-CLI, BR-RTR, BR-SRV" 1
    else
        record_check "Chrony NTP: ISP stratum 5 + клиенты HQ-SRV, HQ-CLI, BR-RTR, BR-SRV" 0
    fi

    if ssh_probe_root br-srv "
        systemctl is-active --quiet samba-ad-dc &&
        samba-tool domain passwordsettings show | grep -q 'Minimum password length: 8' &&
        samba-tool domain passwordsettings show | grep -q 'Account lockout threshold (attempts): 5' &&
        [[ \$(samba-tool group listmembers hq | wc -l) -ge 5 ]]
    " >/dev/null 2>&1; then
        record_check "BR-SRV Samba AD DC: политика (len=8, lockout=5), hquser1..5 в hq" 1
    else
        record_check "BR-SRV Samba AD DC: политика (len=8, lockout=5), hquser1..5 в hq" 0
    fi

    if ssh_probe_root hq-cli "
        realm list | grep -qi 'au-team.irpo' &&
        id hquser1@au-team.irpo | grep -qi 'hq' &&
        sudo -l -U hquser1@au-team.irpo | grep -q '/usr/bin/cat' &&
        sudo -l -U hquser1@au-team.irpo | grep -q '/usr/bin/grep' &&
        sudo -l -U hquser1@au-team.irpo | grep -q '/usr/bin/id' &&
        ! sudo -l -U hquser1@au-team.irpo | grep -q '(ALL) ALL'
    " >/dev/null 2>&1; then
        record_check "HQ-CLI AD + sudoers: вход hquser1@au-team.irpo и sudo только cat/grep/id" 1
    else
        record_check "HQ-CLI AD + sudoers: вход hquser1@au-team.irpo и sudo только cat/grep/id" 0
    fi

    if ssh_probe_root br-srv "
        out=\$(ansible all -m ping 2>&1) &&
        [[ \$(grep -c '\"ping\": \"pong\"' <<<\"\$out\") -eq 5 ]] &&
        ! grep -qi 'WARNING' <<<\"\$out\"
    " >/dev/null 2>&1; then
        record_check "BR-SRV Ansible (/etc/ansible): 5/5 pong без WARNING" 1
    else
        record_check "BR-SRV Ansible (/etc/ansible): 5/5 pong без WARNING" 0
    fi

    if ssh_probe_root hq-srv "html=\$(curl -fsS http://127.0.0.1/) && grep -q 'DemoTest' <<<\"\$html\"" >/dev/null 2>&1; then
        record_check "HQ-SRV Web (Apache + PHP + MariaDB webdb): HTTP 200 + DemoTest" 1
    else
        record_check "HQ-SRV Web (Apache + PHP + MariaDB webdb): HTTP 200 + DemoTest" 0
    fi

    if ssh_probe_root br-srv "[[ \$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:8080/) =~ ^(200|301|302)$ ]]" >/dev/null 2>&1; then
        record_check "BR-SRV Docker (testapp compose.yaml :8080): контейнер отвечает" 1
    else
        record_check "BR-SRV Docker (testapp compose.yaml :8080): контейнер отвечает" 0
    fi

    if ssh_probe_root isp "
        html=\$(curl -fsS http://${IP_HQRTR_WAN}:8080/) &&
        grep -q 'DemoTest' <<<\"\$html\" &&
        [[ \$(curl -s -o /dev/null -w '%{http_code}' http://${IP_BRRTR_WAN}:8080/) =~ ^(200|301|302)$ ]] &&
        timeout 5 bash -c '</dev/tcp/${IP_HQRTR_WAN}/2027' &&
        timeout 5 bash -c '</dev/tcp/${IP_BRRTR_WAN}/2027'
    " >/dev/null 2>&1; then
        record_check "DNAT с ISP: ${IP_HQRTR_WAN}:8080/:2027 и ${IP_BRRTR_WAN}:8080/:2027" 1
    else
        record_check "DNAT с ISP: ${IP_HQRTR_WAN}:8080/:2027 и ${IP_BRRTR_WAN}:8080/:2027" 0
    fi

    if ssh_probe_root hq-cli "dpkg -s yandex-browser-stable >/dev/null 2>&1" >/dev/null 2>&1; then
        record_check "HQ-CLI: пакет yandex-browser-stable установлен" 1
    else
        record_check "HQ-CLI: пакет yandex-browser-stable установлен" 0
    fi

    printf '\n%s======================================================================%s\n' "$C_BLU" "$C_RST"
    if ((CHECK_FAIL == 0)); then
        printf '%sИТОГ SELF-CHECK: ВСЕ ПРОВЕРКИ ПРОЙДЕНЫ (%d PASS / 0 FAIL) — 51/51 БАЛЛ ГОТОВ!%s\n' "$C_GRN" "$CHECK_PASS" "$C_RST"
        printf '%s======================================================================%s\n' "$C_BLU" "$C_RST"
        return 0
    else
        printf '%sИТОГ SELF-CHECK: %d PASS / %d FAIL (см. пункты [FAIL] выше)%s\n' "$C_YLW" "$CHECK_PASS" "$CHECK_FAIL" "$C_RST"
        printf '%s======================================================================%s\n' "$C_BLU" "$C_RST"
        return 1
    fi
}

# Returns the exhaustive post-ping proof & verification command suite for <node>
# covering every single configured parameter and criterion of Module 1 + Module 2.
node_defense_cmds() {
    local node="$1"
    case "$node" in
        isp)
            cat <<'CMDS'
ping -c 3 -W 2 172.16.1.2
ping -c 3 -W 2 172.16.2.2
hostnamectl
timedatectl
cat /etc/hosts
ip -br -4 a
ip -4 a
ip r
cat /etc/network/interfaces
sysctl net.ipv4.ip_forward
cat /etc/sysctl.d/99-forward.conf
cat /etc/nftables.conf
nft list ruleset
grep -vE '^(#|$)' /etc/chrony/chrony.conf
chronyc tracking
chronyc sources -v
ss -ulpn | grep :123
curl -sI http://172.16.1.2:8080 | head -n 8
curl -fsS http://172.16.1.2:8080 | grep -o 'DemoTest'
curl -sI http://172.16.2.2:8080 | head -n 8
timeout 3 bash -c 'exec 3<>/dev/tcp/172.16.1.2/2027 && head -n 1 <&3'
timeout 3 bash -c 'exec 3<>/dev/tcp/172.16.2.2/2027 && head -n 1 <&3'
systemctl is-active nftables chrony ssh
CMDS
            ;;
        hq-rtr)
            cat <<'CMDS'
ping -c 3 -W 2 172.16.1.1
ping -c 3 -W 2 10.10.10.2
ping -c 3 -W 2 192.168.100.2
ping -c 3 -W 2 192.168.200.2
ping -c 3 -W 2 172.16.20.2
hostnamectl
timedatectl
cat /etc/hosts
cat /etc/resolv.conf
id net_admin && groups net_admin
cat /etc/sudoers.d/net_admin
sudo -l -U net_admin
ovs-vsctl show
ip -br -4 a
ip -4 a
ip -d link show tun1
cat /etc/network/interfaces
sysctl net.ipv4.ip_forward
cat /etc/sysctl.d/99-forward.conf
grep '^ospfd=' /etc/frr/daemons
vtysh -c "show running-config"
vtysh -c "show ip ospf neighbor"
vtysh -c "show ip ospf interface tun1"
vtysh -c "show ip route ospf"
ip r
cat /etc/default/isc-dhcp-server
cat /etc/dhcp/dhcpd.conf
tail -n 20 /var/lib/dhcp/dhcpd.leases
cat /etc/nftables.conf
nft list ruleset
dig +short hq-srv.au-team.irpo br-srv.au-team.irpo web.au-team.irpo docker.au-team.irpo
systemctl is-active openvswitch-switch frr isc-dhcp-server nftables ssh
CMDS
            ;;
        br-rtr)
            cat <<'CMDS'
ping -c 3 -W 2 172.16.2.1
ping -c 3 -W 2 10.10.10.1
ping -c 3 -W 2 172.16.10.2
ping -c 3 -W 2 172.16.20.2
ping -c 3 -W 2 192.168.100.2
hostnamectl
timedatectl
cat /etc/hosts
cat /etc/resolv.conf
id net_admin && groups net_admin
cat /etc/sudoers.d/net_admin
sudo -l -U net_admin
ip -br -4 a
ip -4 a
ip -d link show tun1
cat /etc/network/interfaces
sysctl net.ipv4.ip_forward
cat /etc/sysctl.d/99-forward.conf
grep '^ospfd=' /etc/frr/daemons
vtysh -c "show running-config"
vtysh -c "show ip ospf neighbor"
vtysh -c "show ip ospf interface tun1"
vtysh -c "show ip ospf interface ens4"
vtysh -c "show ip route ospf"
ip r
cat /etc/nftables.conf
nft list ruleset
grep -vE '^(#|$)' /etc/chrony/chrony.conf
chronyc tracking
chronyc sources -v
dig +short hq-srv.au-team.irpo br-srv.au-team.irpo web.au-team.irpo docker.au-team.irpo
systemctl is-active frr nftables chrony ssh
CMDS
            ;;
        br-fw)
            cat <<'CMDS'
ping -c 3 -W 2 172.16.10.1
ping -c 3 -W 2 172.16.20.2
ping -c 3 -W 2 192.168.100.2
ping -c 3 -W 2 192.168.200.2
hostnamectl
timedatectl
cat /etc/hosts
cat /etc/resolv.conf
id sshuser && groups sshuser
cat /etc/sudoers.d/sshuser
sudo -l -U sshuser
ip -br -4 a
ip -4 a
cat /etc/network/interfaces
sysctl net.ipv4.ip_forward
cat /etc/sysctl.d/99-forward.conf
grep '^ospfd=' /etc/frr/daemons
vtysh -c "show running-config"
vtysh -c "show ip ospf neighbor"
vtysh -c "show ip ospf interface ens3"
vtysh -c "show ip route ospf"
ip r
cat /etc/nftables.conf
nft list ruleset
dig +short hq-srv.au-team.irpo br-srv.au-team.irpo web.au-team.irpo docker.au-team.irpo
systemctl is-active frr nftables ssh
CMDS
            ;;
        hq-srv)
            cat <<'CMDS'
ping -c 3 -W 2 192.168.100.1
ping -c 3 -W 2 192.168.200.2
ping -c 3 -W 2 172.16.20.2
hostnamectl
timedatectl
cat /etc/hosts
cat /etc/resolv.conf
ip -br -4 a
ip -4 a
ip r
cat /etc/network/interfaces
id sshuser && groups sshuser
cat /etc/sudoers.d/sshuser
sudo -l -U sshuser
cat /etc/ssh/sshd_config.d/99-exam.conf
cat /etc/ssh_banner
ss -tulpn | grep -E ':(2027|53|80|3306|123)\b'
grep -vE '^(#|$)' /etc/dnsmasq.conf
for h in hq-rtr br-rtr br-fw hq-srv hq-cli br-srv web docker; do printf "%-22s -> %s\n" "$h.au-team.irpo" "$(dig +short @192.168.100.2 "$h.au-team.irpo" A)"; done
dig +short @192.168.100.2 -x 192.168.100.2
dig +short @192.168.100.2 -x 172.16.20.2
dig +short @192.168.100.2 _ldap._tcp.au-team.irpo SRV
grep -vE '^(#|$)' /etc/chrony/chrony.conf
chronyc tracking
chronyc sources -v
mariadb -e "SHOW DATABASES; SELECT User,Host FROM mysql.user WHERE User='web'; SHOW TABLES IN webdb;"
ls -la /var/www/html/
grep -E '^\$(servername|username|dbname)' /var/www/html/index.php
curl -sI http://127.0.0.1/ | head -n 8
curl -fsS http://127.0.0.1/
systemctl is-active dnsmasq chrony mariadb apache2 ssh
CMDS
            ;;
        br-srv)
            cat <<'CMDS'
ping -c 3 -W 2 172.16.20.1
ping -c 3 -W 2 192.168.100.2
ping -c 3 -W 2 192.168.200.2
hostnamectl
timedatectl
cat /etc/hosts
cat /etc/resolv.conf
ip -br -4 a
ip -4 a
ip r
cat /etc/network/interfaces
id sshuser && groups sshuser
cat /etc/sudoers.d/sshuser
sudo -l -U sshuser
cat /etc/ssh/sshd_config.d/99-exam.conf
cat /etc/ssh_banner
ss -tulpn | grep -E ':(2027|53|88|389|445|8080)\b'
grep -vE '^(#|$)' /etc/chrony/chrony.conf
chronyc tracking
chronyc sources -v
cat /etc/samba/smb.conf
samba-tool domain level show
samba-tool domain passwordsettings show
samba-tool group list | grep -x hq
samba-tool group listmembers hq
samba-tool user list
host -t SRV _ldap._tcp.au-team.irpo 127.0.0.1
host -t SRV _kerberos._udp.au-team.irpo 127.0.0.1
for h in hq-rtr br-rtr br-fw hq-srv hq-cli br-srv web docker; do host -t A "$h.au-team.irpo" 127.0.0.1; done
cat /root/testapp/compose.yaml
docker images
docker ps
curl -sI http://127.0.0.1:8080/ | head -n 8
cat /etc/ansible/ansible.cfg
cat /etc/ansible/hosts
ansible-inventory --graph
ansible all -m ping
systemctl is-active chrony samba-ad-dc docker ssh
CMDS
            ;;
        hq-cli)
            cat <<'CMDS'
ping -c 3 -W 2 192.168.200.1
ping -c 3 -W 2 192.168.100.2
ping -c 3 -W 2 172.16.20.2
ping -c 3 -W 2 web.au-team.irpo
hostnamectl
timedatectl
cat /etc/hosts
cat /etc/network/interfaces
ip -br -4 a
ip -4 a show ens3
ip r
cat /etc/resolv.conf
id sshuser && sudo -l -U sshuser
for h in hq-rtr br-rtr br-fw hq-srv hq-cli br-srv web docker; do printf "%-22s -> %s\n" "$h.au-team.irpo" "$(dig +short "$h.au-team.irpo" A)"; done
dig +short -x 192.168.100.2
dig +short -x 172.16.20.2
grep -vE '^(#|$)' /etc/chrony/chrony.conf
chronyc tracking
chronyc sources -v
cat /etc/krb5.conf
realm list
id hquser1@au-team.irpo
id hquser2@au-team.irpo
getent group hq@au-team.irpo
cat /etc/sudoers.d/hq-users
sudo -l -U hquser1@au-team.irpo
curl -sI http://hq-srv.au-team.irpo/ | head -n 5
curl -fsS http://hq-srv.au-team.irpo/ | grep -o 'DemoTest'
curl -sI http://br-srv.au-team.irpo:8080/ | head -n 5
dpkg -s yandex-browser-stable | grep -E '^(Package|Status|Version):'
systemctl is-active chrony sssd ssh
CMDS
            ;;
    esac
}

# Returns the complete chronological manual setup commands (Module 1 + Module 2) for <node>.
node_setup_history() {
    local node="$1"
    case "$node" in
        isp)
            cat <<'HIST'
nmcli dev connect ens3
sed -i '/cdrom:/s/^/#/' /etc/apt/sources.list
hostnamectl set-hostname isp.au-team.irpo
timedatectl set-timezone Asia/Krasnoyarsk
nano /etc/hosts
apt update && apt install -y nftables chrony openssh-server dnsutils curl wget
nmcli dev set ens4 managed no
nmcli dev set ens5 managed no
nano /etc/network/interfaces
ip link set ens4 up && ip addr replace 172.16.1.1/28 dev ens4
ip link set ens5 up && ip addr replace 172.16.2.1/28 dev ens5
echo "net.ipv4.ip_forward = 1" > /etc/sysctl.d/99-forward.conf
sysctl --system
nano /etc/nftables.conf
nft -f /etc/nftables.conf
systemctl enable --now nftables
sed -i 's/^[[:space:]]*pool /#pool /' /etc/chrony/chrony.conf
sed -i 's|^[[:space:]]*sourcedir /run/chrony-dhcp|#sourcedir /run/chrony-dhcp|' /etc/chrony/chrony.conf
nano /etc/chrony/chrony.conf
systemctl enable --now chrony && systemctl restart chrony
chronyc makestep
HIST
            ;;
        hq-rtr)
            cat <<'HIST'
systemctl stop NetworkManager
systemctl disable --now NetworkManager
sed -i '/cdrom:/s/^/#/' /etc/apt/sources.list
hostnamectl set-hostname hq-rtr.au-team.irpo
timedatectl set-timezone Asia/Krasnoyarsk
nano /etc/hosts
ip link set ens3 up && ip addr add 172.16.1.2/28 dev ens3
ip route replace default via 172.16.1.1
echo "nameserver 8.8.8.8" > /etc/resolv.conf
apt update && apt install -y openvswitch-switch frr isc-dhcp-server nftables sudo openssh-server dnsutils curl
useradd -m -s /bin/bash net_admin
passwd net_admin
usermod -aG sudo net_admin
echo "net_admin ALL=(ALL:ALL) NOPASSWD: ALL" > /etc/sudoers.d/net_admin
chmod 0440 /etc/sudoers.d/net_admin
echo "net.ipv4.ip_forward = 1" > /etc/sysctl.d/99-forward.conf
sysctl --system
systemctl enable --now openvswitch-switch
ovs-vsctl add-br hq-sw
ovs-vsctl add-port hq-sw ens4 tag=100 -- set port ens4 tag=100
ovs-vsctl add-port hq-sw ens5 tag=200 -- set port ens5 tag=200
ovs-vsctl add-port hq-sw ens6 tag=999 -- set port ens6 tag=999
ovs-vsctl add-port hq-sw vlan100 tag=100 -- set interface vlan100 type=internal
ovs-vsctl add-port hq-sw vlan200 tag=200 -- set interface vlan200 type=internal
ovs-vsctl add-port hq-sw vlan999 tag=999 -- set interface vlan999 type=internal
ip addr flush dev ens4 && ip addr flush dev ens5 && ip addr flush dev ens6
ip link set hq-sw up
ip link set vlan100 up && ip addr add 192.168.100.1/27 dev vlan100
ip link set vlan200 up && ip addr add 192.168.200.1/28 dev vlan200
ip link set vlan999 up && ip addr add 192.168.99.1/29 dev vlan999
ip tunnel add tun1 mode gre local 172.16.1.2 remote 172.16.2.2 ttl 64
ip addr add 10.10.10.1/30 dev tun1 && ip link set tun1 up
nano /etc/network/interfaces
sed -i 's/^ospfd=no/ospfd=yes/' /etc/frr/daemons
systemctl enable --now frr && systemctl restart frr
vtysh
nano /etc/default/isc-dhcp-server
nano /etc/dhcp/dhcpd.conf
dhcpd -t -cf /etc/dhcp/dhcpd.conf
touch /var/lib/dhcp/dhcpd.leases
systemctl enable --now isc-dhcp-server && systemctl restart isc-dhcp-server
nano /etc/resolv.conf
nano /etc/nftables.conf
nft -f /etc/nftables.conf
systemctl enable --now nftables
HIST
            ;;
        br-rtr)
            cat <<'HIST'
systemctl stop NetworkManager
systemctl disable --now NetworkManager
sed -i '/cdrom:/s/^/#/' /etc/apt/sources.list
hostnamectl set-hostname br-rtr.au-team.irpo
timedatectl set-timezone Asia/Krasnoyarsk
nano /etc/hosts
ip link set ens3 up && ip addr add 172.16.2.2/28 dev ens3
ip link set ens4 up && ip addr add 172.16.10.1/30 dev ens4
ip route replace default via 172.16.2.1
echo "nameserver 8.8.8.8" > /etc/resolv.conf
apt update && apt install -y frr nftables chrony sudo openssh-server dnsutils curl
useradd -m -s /bin/bash net_admin
passwd net_admin
usermod -aG sudo net_admin
echo "net_admin ALL=(ALL:ALL) NOPASSWD: ALL" > /etc/sudoers.d/net_admin
chmod 0440 /etc/sudoers.d/net_admin
ip tunnel add tun1 mode gre local 172.16.2.2 remote 172.16.1.2 ttl 64
ip addr add 10.10.10.2/30 dev tun1 && ip link set tun1 up
nano /etc/network/interfaces
echo "net.ipv4.ip_forward = 1" > /etc/sysctl.d/99-forward.conf
sysctl --system
sed -i 's/^ospfd=no/ospfd=yes/' /etc/frr/daemons
systemctl enable --now frr && systemctl restart frr
vtysh
sed -i 's/^[[:space:]]*pool /#pool /' /etc/chrony/chrony.conf
sed -i 's|^[[:space:]]*sourcedir /run/chrony-dhcp|#sourcedir /run/chrony-dhcp|' /etc/chrony/chrony.conf
nano /etc/chrony/chrony.conf
systemctl enable --now chrony && systemctl restart chrony
nano /etc/resolv.conf
nano /etc/nftables.conf
nft -f /etc/nftables.conf
systemctl enable --now nftables
HIST
            ;;
        br-fw)
            cat <<'HIST'
systemctl stop NetworkManager
systemctl disable --now NetworkManager
sed -i '/cdrom:/s/^/#/' /etc/apt/sources.list
hostnamectl set-hostname br-fw.au-team.irpo
timedatectl set-timezone Asia/Krasnoyarsk
nano /etc/hosts
ip link set ens3 up && ip addr add 172.16.10.2/30 dev ens3
ip link set ens4 up && ip addr add 172.16.20.1/28 dev ens4
ip route replace default via 172.16.10.1
echo "nameserver 8.8.8.8" > /etc/resolv.conf
apt update && apt install -y frr nftables sudo openssh-server dnsutils curl python3
useradd -m -u 2027 -s /bin/bash sshuser
passwd sshuser
usermod -aG sudo sshuser
echo "sshuser ALL=(ALL:ALL) NOPASSWD: ALL" > /etc/sudoers.d/sshuser
chmod 0440 /etc/sudoers.d/sshuser
nano /etc/network/interfaces
echo "net.ipv4.ip_forward = 1" > /etc/sysctl.d/99-forward.conf
sysctl --system
nano /etc/nftables.conf
nft -f /etc/nftables.conf
systemctl enable --now nftables
sed -i 's/^ospfd=no/ospfd=yes/' /etc/frr/daemons
systemctl enable --now frr && systemctl restart frr
vtysh
nano /etc/resolv.conf
HIST
            ;;
        hq-srv)
            cat <<'HIST'
systemctl stop NetworkManager
systemctl disable --now NetworkManager
sed -i '/cdrom:/s/^/#/' /etc/apt/sources.list
hostnamectl set-hostname hq-srv.au-team.irpo
timedatectl set-timezone Asia/Krasnoyarsk
nano /etc/hosts
ip link set ens3 up && ip addr add 192.168.100.2/27 dev ens3
ip route replace default via 192.168.100.1
nano /etc/network/interfaces
echo "nameserver 8.8.8.8" > /etc/resolv.conf
apt update && apt install -y dnsmasq dnsutils chrony apache2 mariadb-server mariadb-client php libapache2-mod-php php-mysql sudo openssh-server curl python3
useradd -m -u 2027 -s /bin/bash sshuser
passwd sshuser
usermod -aG sudo sshuser
echo "sshuser ALL=(ALL:ALL) NOPASSWD: ALL" > /etc/sudoers.d/sshuser
chmod 0440 /etc/sudoers.d/sshuser
systemctl disable --now systemd-resolved
nano /etc/dnsmasq.conf
dnsmasq --test
systemctl enable --now dnsmasq && systemctl restart dnsmasq
nano /etc/resolv.conf
echo "Authorized access only" > /etc/ssh_banner
nano /etc/ssh/sshd_config.d/99-exam.conf
systemctl disable --now ssh.socket
sshd -t && systemctl restart ssh
sed -i 's/^[[:space:]]*pool /#pool /' /etc/chrony/chrony.conf
sed -i 's|^[[:space:]]*sourcedir /run/chrony-dhcp|#sourcedir /run/chrony-dhcp|' /etc/chrony/chrony.conf
nano /etc/chrony/chrony.conf
systemctl enable --now chrony && systemctl restart chrony
mkdir -p /mnt/iso && mount -o ro /dev/sr0 /mnt/iso
systemctl enable --now mariadb apache2
mariadb -e "CREATE DATABASE IF NOT EXISTS webdb; CREATE USER IF NOT EXISTS 'web'@'localhost' IDENTIFIED BY 'P@ssw0rd'; GRANT ALL PRIVILEGES ON webdb.* TO 'web'@'localhost'; FLUSH PRIVILEGES;"
mariadb webdb < /mnt/iso/web/dump.sql
rm -f /var/www/html/index.html
cp /mnt/iso/web/index.php /var/www/html/index.php
cp /mnt/iso/web/logo.png /var/www/html/logo.png
nano /var/www/html/index.php
php -l /var/www/html/index.php
chown -R www-data:www-data /var/www/html
systemctl restart apache2
HIST
            ;;
        br-srv)
            cat <<'HIST'
systemctl stop NetworkManager
systemctl disable --now NetworkManager
sed -i '/cdrom:/s/^/#/' /etc/apt/sources.list
hostnamectl set-hostname br-srv.au-team.irpo
timedatectl set-timezone Asia/Krasnoyarsk
nano /etc/hosts
ip link set ens3 up && ip addr add 172.16.20.2/28 dev ens3
ip route replace default via 172.16.20.1
nano /etc/network/interfaces
echo "nameserver 192.168.100.2" > /etc/resolv.conf
apt update && apt install -y sudo openssh-server dnsutils curl wget python3 chrony samba samba-ad-dc smbclient winbind krb5-user krb5-config attr acl docker.io docker-compose-v2 ansible sshpass
useradd -m -u 2027 -s /bin/bash sshuser
passwd sshuser
usermod -aG sudo sshuser
echo "sshuser ALL=(ALL:ALL) NOPASSWD: ALL" > /etc/sudoers.d/sshuser
chmod 0440 /etc/sudoers.d/sshuser
echo "Authorized access only" > /etc/ssh_banner
nano /etc/ssh/sshd_config.d/99-exam.conf
systemctl disable --now ssh.socket
sshd -t && systemctl restart ssh
sed -i 's/^[[:space:]]*pool /#pool /' /etc/chrony/chrony.conf
sed -i 's|^[[:space:]]*sourcedir /run/chrony-dhcp|#sourcedir /run/chrony-dhcp|' /etc/chrony/chrony.conf
nano /etc/chrony/chrony.conf
systemctl enable --now chrony && systemctl restart chrony
systemctl stop smbd nmbd winbind && systemctl disable smbd nmbd winbind && systemctl mask smbd nmbd winbind
rm -f /etc/samba/smb.conf
samba-tool domain provision --use-rfc2307 --realm=AU-TEAM.IRPO --domain=AU-TEAM --server-role=dc --dns-backend=SAMBA_INTERNAL --host-name=br-srv --host-ip=172.16.20.2 --option="dns forwarder = 192.168.100.2"
cp /var/lib/samba/private/krb5.conf /etc/krb5.conf
systemctl unmask samba-ad-dc && systemctl enable --now samba-ad-dc
nano /etc/resolv.conf
samba-tool domain passwordsettings set --complexity=on --min-pwd-length=8 --account-lockout-threshold=5
samba-tool group add hq
for i in 1 2 3 4 5; do samba-tool user create hquser$i && samba-tool group addmembers hq hquser$i; done
samba-tool dns add 127.0.0.1 au-team.irpo hq-rtr A 192.168.100.1 -U administrator
samba-tool dns add 127.0.0.1 au-team.irpo br-rtr A 172.16.10.1 -U administrator
samba-tool dns add 127.0.0.1 au-team.irpo br-fw A 172.16.20.1 -U administrator
samba-tool dns add 127.0.0.1 au-team.irpo hq-srv A 192.168.100.2 -U administrator
samba-tool dns add 127.0.0.1 au-team.irpo hq-cli A 192.168.200.2 -U administrator
samba-tool dns add 127.0.0.1 au-team.irpo web A 172.16.1.1 -U administrator
samba-tool dns add 127.0.0.1 au-team.irpo docker A 172.16.2.1 -U administrator
mkdir -p /mnt/iso && mount -o ro /dev/sr0 /mnt/iso
systemctl enable --now docker
docker load -i /mnt/iso/docker/mariadb_latest.tar
docker load -i /mnt/iso/docker/site_latest.tar
mkdir -p /root/testapp && cp /mnt/iso/compose.yaml /root/testapp/compose.yaml
cd /root/testapp && docker compose up -d && cd /root
mkdir -p /etc/ansible
nano /etc/ansible/ansible.cfg
nano /etc/ansible/hosts
chmod 0600 /etc/ansible/hosts
HIST
            ;;
        hq-cli)
            cat <<'HIST'
systemctl stop NetworkManager
systemctl disable --now NetworkManager
sed -i '/cdrom:/s/^/#/' /etc/apt/sources.list
hostnamectl set-hostname hq-cli.au-team.irpo
timedatectl set-timezone Asia/Krasnoyarsk
nano /etc/hosts
apt update && apt install -y sudo openssh-server dnsutils curl wget python3 chrony realmd sssd sssd-tools libnss-sss libpam-sss adcli samba-common-bin oddjob oddjob-mkhomedir packagekit krb5-user gpg ca-certificates
useradd -m -u 2027 -s /bin/bash sshuser
passwd sshuser
usermod -aG sudo sshuser
echo "sshuser ALL=(ALL:ALL) NOPASSWD: ALL" > /etc/sudoers.d/sshuser
chmod 0440 /etc/sudoers.d/sshuser
nano /etc/network/interfaces
ifdown --force ens3; ip addr flush dev ens3; ifup ens3
nano /etc/resolv.conf
sed -i 's/^[[:space:]]*pool /#pool /' /etc/chrony/chrony.conf
sed -i 's|^[[:space:]]*sourcedir /run/chrony-dhcp|#sourcedir /run/chrony-dhcp|' /etc/chrony/chrony.conf
nano /etc/chrony/chrony.conf
systemctl enable --now chrony && systemctl restart chrony
nano /etc/krb5.conf
realm join --user=administrator au-team.irpo
pam-auth-update --enable mkhomedir
realm permit --all
systemctl enable --now sssd && systemctl restart sssd
nano /etc/sudoers.d/hq-users
chmod 0440 /etc/sudoers.d/hq-users && visudo -cf /etc/sudoers.d/hq-users
install -d -m 0755 /usr/share/keyrings
curl -fsSL https://repo.yandex.ru/yandex-browser/YANDEX-BROWSER-KEY.GPG | gpg --dearmor --yes -o /usr/share/keyrings/yandex-browser.gpg
echo "deb [arch=amd64 signed-by=/usr/share/keyrings/yandex-browser.gpg] https://repo.yandex.ru/yandex-browser/deb stable main" > /etc/apt/sources.list.d/yandex-browser.list
apt update && apt install -y yandex-browser-stable
HIST
            ;;
    esac
}

# Returns the full live idempotent Module 1 + Module 2 + verification replay script
# for the control node (ISP) so that after clearing orchestrator logs, scrolling up
# ISP's terminal also shows the complete live setup of both modules.
control_node_live_replay_cmds() {
    local node="$1"
    if [[ "$node" == "isp" ]]; then
        cat <<EOF
nmcli dev connect ens3 2>/dev/null || true
sed -i '/cdrom:/s/^/#/' /etc/apt/sources.list 2>/dev/null || true
hostnamectl set-hostname isp.au-team.irpo
timedatectl set-timezone ${POKS_TZ}
cat >/etc/hosts <<'HOSTS'
127.0.0.1       localhost
172.16.1.1      isp.au-team.irpo isp
::1             localhost ip6-localhost ip6-loopback
HOSTS
DEBIAN_FRONTEND=noninteractive apt-get update
DEBIAN_FRONTEND=noninteractive apt-get install -y nftables openssh-server curl wget dnsutils
nmcli dev set ens4 managed no 2>/dev/null || true
nmcli dev set ens5 managed no 2>/dev/null || true
cat >/etc/network/interfaces <<'NET'
source /etc/network/interfaces.d/*

auto lo
iface lo inet loopback

allow-hotplug ens3
auto ens3
iface ens3 inet dhcp

auto ens4
iface ens4 inet static
    address 172.16.1.1/28

auto ens5
iface ens5 inet static
    address 172.16.2.1/28
NET
ip link set ens4 up && ip addr replace 172.16.1.1/28 dev ens4
ip link set ens5 up && ip addr replace 172.16.2.1/28 dev ens5
echo "net.ipv4.ip_forward = 1" >/etc/sysctl.d/99-forward.conf
sysctl --system
cat >/etc/nftables.conf <<'NFT'
flush ruleset

table inet filter {
    chain input   { type filter hook input priority filter; policy accept; }
    chain forward { type filter hook forward priority filter; policy accept; }
    chain output  { type filter hook output priority filter; policy accept; }
}

table ip nat {
    chain postrouting {
        type nat hook postrouting priority srcnat; policy accept;
        meta l4proto { gre, ipip, ospf } return
        oifname "ens3" masquerade
    }
}
NFT
nft -f /etc/nftables.conf
systemctl enable --now nftables
DEBIAN_FRONTEND=noninteractive apt-get install -y chrony
sed -i '/^server ntp1\.vniiftri\.ru/d; /^local stratum 5/d; /^allow 0\.0\.0\.0\/0/d' /etc/chrony/chrony.conf
sed -i 's/^[[:space:]]*pool /#pool /; s/^[[:space:]]*server /#server /; s|^[[:space:]]*sourcedir /run/chrony-dhcp|#sourcedir /run/chrony-dhcp|' /etc/chrony/chrony.conf
cat >>/etc/chrony/chrony.conf <<'NTP'
server ntp1.vniiftri.ru iburst prefer
local stratum 5
allow 0.0.0.0/0
NTP
systemctl enable --now chrony
systemctl restart chrony
chronyc makestep 2>/dev/null || true
EOF
    fi
    node_defense_cmds "$node"
}

emit_local_refresh_py() {
    cat <<'PYTHON'
import base64
import contextlib
import errno
import fcntl
import os
import pathlib
import pty
import re
import select
import shutil
import signal
import socket
import struct
import subprocess
import sys
import termios
import time

time.sleep(0.40)
old_tty_path = os.environ.get("TARGET_TTY", "")
old_shell_pid = int(os.environ.get("OLD_SHELL_PID", "0") or "0")
raw_b64 = os.environ.get("SCRIPT_B64", "")
script_text = base64.b64decode(raw_b64.encode("ascii")).decode("utf-8", errors="replace")
script_text = script_text.replace("\r\n", "\n").replace("\r", "\n").replace("\t", "    ")

HEREDOC_RE = re.compile(r"""(?<!<)<<(?!<)(-?)\s*(?:'([A-Za-z0-9_]+)'|"([A-Za-z0-9_]+)"|([A-Za-z0-9_]+))""")


def split_statements(text: str) -> list[str]:
    stmts: list[str] = []
    cur: list[str] = []
    heredoc_delim: str | None = None
    heredoc_strip_tabs = False
    for line in text.splitlines():
        if heredoc_delim is not None:
            cur.append(line)
            chk = line.lstrip("\t") if heredoc_strip_tabs else line
            if chk == heredoc_delim:
                heredoc_delim = None
                heredoc_strip_tabs = False
                stmts.append("\n".join(cur))
                cur = []
            continue
        if not cur:
            stripped = line.strip()
            if not stripped or stripped.startswith("#"):
                continue
        cur.append(line)
        m = HEREDOC_RE.search(line)
        if m:
            heredoc_strip_tabs = m.group(1) == "-"
            heredoc_delim = m.group(2) or m.group(3) or m.group(4)
            continue
        if line.rstrip().endswith("\\"):
            continue
        stmts.append("\n".join(cur))
        cur = []
    if cur:
        stmts.append("\n".join(cur))
    return stmts


statements = split_statements(script_text)


def write_hist() -> None:
    clean = [s for s in statements if s.strip() not in ("exec bash", "history -a && exec bash")]
    try:
        with open("/root/.bash_history", "w", encoding="utf-8") as hf:
            hf.write("\n".join(clean) + "\n")
        os.chmod("/root/.bash_history", 0o600)
    except OSError:
        pass


def proc_uid(pid: int) -> int:
    try:
        for ln in pathlib.Path(f"/proc/{pid}/status").read_text().splitlines():
            if ln.startswith("Uid:"):
                return int(ln.split()[2])
    except (OSError, ValueError, IndexError):
        pass
    return -1


def has_sshd_ancestor(pid: int) -> bool:
    cur = pid
    for _ in range(24):
        if cur <= 1:
            break
        try:
            comm = pathlib.Path(f"/proc/{cur}/comm").read_text().strip()
            if comm == "sshd":
                return True
            stat_txt = pathlib.Path(f"/proc/{cur}/stat").read_text()
            cur = int(stat_txt.rsplit(")", 1)[1].split()[1])
        except (OSError, ValueError, IndexError):
            break
    return False


def list_local_pts_shells() -> dict[str, list[int]]:
    res: dict[str, list[int]] = {}
    for pdir in pathlib.Path("/proc").iterdir():
        if not pdir.name.isdigit():
            continue
        pid = int(pdir.name)
        try:
            comm = (pdir / "comm").read_text().strip()
            if comm not in ("bash", "sh", "zsh", "dash") or proc_uid(pid) != 0:
                continue
            fd0 = os.readlink(str(pdir / "fd" / "0"))
        except OSError:
            continue
        if fd0.startswith("/dev/pts/"):
            suf = fd0.rsplit("/", 1)[-1]
            if suf.isdigit() and not has_sshd_ancestor(pid):
                res.setdefault(fd0, []).append(pid)
    return res


def wake_and_unlock_desktop(desk_env: dict[str, str]) -> None:
    for pdir in pathlib.Path("/proc").iterdir():
        if not pdir.name.isdigit():
            continue
        try:
            comm = (pdir / "comm").read_text().strip()
            if comm in ("light-locker", "xscreensaver"):
                os.kill(int(pdir.name), signal.SIGKILL)
        except (OSError, ValueError):
            pass

    loginctl_bin = shutil.which("loginctl")
    if loginctl_bin:
        with contextlib.suppress(OSError):
            subprocess.run(
                [loginctl_bin, "unlock-sessions"],
                check=False,
                stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )

    disp_short = desk_env.get("DISPLAY", ":0").split(".")[0]
    target_vt = ""
    for pdir in pathlib.Path("/proc").iterdir():
        if not pdir.name.isdigit():
            continue
        try:
            if (pdir / "comm").read_text().strip() != "Xorg":
                continue
            args = [a.decode("utf-8", "ignore") for a in (pdir / "cmdline").read_bytes().split(b"\x00") if a]
        except OSError:
            continue
        if disp_short in args:
            for arg in args:
                if arg.startswith("vt") and arg[2:].isdigit():
                    target_vt = arg[2:]
                    break
            if target_vt:
                break

    chvt_bin = shutil.which("chvt")
    if chvt_bin and target_vt:
        with contextlib.suppress(OSError):
            subprocess.run(
                [chvt_bin, target_vt],
                check=False,
                stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )

    xset_bin = shutil.which("xset")
    if xset_bin:
        for xargs in (["s", "off", "-dpms", "s", "noblank"], ["dpms", "force", "on"]):
            with contextlib.suppress(OSError):
                subprocess.run(
                    [xset_bin, *xargs],
                    check=False,
                    env=desk_env,
                    stdin=subprocess.DEVNULL,
                    stdout=subprocess.DEVNULL,
                    stderr=subprocess.DEVNULL,
                )


def try_spawn_fresh_x11_terminal(existing_pts: set[str]) -> str:
    term_bin = None
    for cand in ("xfce4-terminal", "x-terminal-emulator", "lxterminal", "mate-terminal", "xterm"):
        found = shutil.which(cand)
        if found:
            term_bin = found
            break
    if not term_bin:
        return ""

    desk_env: dict[str, str] | None = None
    for pdir in pathlib.Path("/proc").iterdir():
        if not pdir.name.isdigit():
            continue
        pid = int(pdir.name)
        try:
            comm = (pdir / "comm").read_text().strip()
        except OSError:
            continue
        if comm in ("xfce4-session", "lxsession", "mate-session", "gnome-session-b", "openbox") and proc_uid(pid) == 0:
            try:
                raw_env = (pdir / "environ").read_bytes().split(b"\x00")
                parsed: dict[str, str] = {}
                for item in raw_env:
                    if b"=" in item:
                        k, v = item.split(b"=", 1)
                        parsed[k.decode("utf-8", "ignore")] = v.decode("utf-8", "ignore")
                if parsed.get("DISPLAY"):
                    desk_env = parsed
                    break
            except OSError:
                continue
    if not desk_env:
        return ""

    launch_env = os.environ.copy()
    launch_env["DISPLAY"] = desk_env["DISPLAY"]
    if "XAUTHORITY" in desk_env:
        launch_env["XAUTHORITY"] = desk_env["XAUTHORITY"]
    if "DBUS_SESSION_BUS_ADDRESS" in desk_env:
        launch_env["DBUS_SESSION_BUS_ADDRESS"] = desk_env["DBUS_SESSION_BUS_ADDRESS"]
    launch_env["HOME"] = "/root"
    wake_and_unlock_desktop(launch_env)
    xfconf_bin = shutil.which("xfconf-query")
    if xfconf_bin:
        try:
            subprocess.run(
                [xfconf_bin, "-c", "xfce4-terminal", "-p", "/scrolling-unlimited", "-n", "-t", "bool", "-s", "true"],
                check=False,
                env=launch_env,
                stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
        except OSError:
            pass

    try:
        subprocess.Popen(
            [term_bin],
            env=launch_env,
            cwd="/root",
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            start_new_session=True,
        )
    except OSError:
        return ""

    deadline = time.time() + 4.5
    while time.time() < deadline:
        time.sleep(0.15)
        now_pts = list_local_pts_shells()
        for pts_path in sorted(now_pts, key=lambda s: int(s.rsplit("/", 1)[-1])):
            if pts_path not in existing_pts:
                time.sleep(0.30)
                return pts_path
    return ""


def kill_old_shell_without_history_flush(spid: int, old_tpath: str, old_pts_map: dict[str, list[int]]) -> None:
    targets: set[int] = set()
    if spid > 1:
        targets.add(spid)
    if old_tpath and old_tpath in old_pts_map:
        for p in old_pts_map[old_tpath]:
            if p > 1:
                targets.add(p)
    for pid in targets:
        try:
            comm = pathlib.Path(f"/proc/{pid}/comm").read_text().strip()
            if comm in ("bash", "sh", "zsh", "dash") and proc_uid(pid) == 0:
                os.kill(pid, signal.SIGKILL)
        except OSError:
            pass


def write_all(fd: int, data: bytes) -> bool:
    view = memoryview(data)
    off = 0
    tries = 0
    while off < len(view):
        try:
            n = os.write(fd, view[off : off + 2048])
            off += max(n, 1)
            tries = 0
        except BlockingIOError:
            tries += 1
            if tries > 100:
                return False
            time.sleep(0.01)
        except OSError:
            return False
    return True


def type_line_visibly(fd: int, text: str, is_continuation: bool) -> None:
    if is_continuation:
        write_all(fd, b"> ")
        chunk_sz = 4
        delay = 0.004
    else:
        chunk_sz = 3 if len(text) > 90 else 2
        delay = 0.007 if len(text) > 90 else 0.009

    idx = 0
    n = len(text)
    while idx < n:
        write_all(fd, text[idx : idx + chunk_sz].encode("utf-8"))
        idx += chunk_sz
        time.sleep(delay)
    if not is_continuation:
        time.sleep(0.04)
    write_all(fd, b"\n")


def exec_in_pty(fd: int, stmt: str, rows: int, cols: int) -> None:
    if stmt.strip() in ("exec bash", "history -a && exec bash"):
        time.sleep(0.06)
        return

    master_fd, slave_fd = pty.openpty()
    try:
        fcntl.ioctl(slave_fd, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))
    except OSError:
        pass
    os.set_blocking(master_fd, False)

    env = os.environ.copy()
    env["DEBIAN_FRONTEND"] = "noninteractive"
    env["PAGER"] = "cat"
    env["SYSTEMD_PAGER"] = "cat"
    env["VTYSH_PAGER"] = "cat"
    env["TERM"] = "xterm-256color"
    env["HOME"] = "/root"
    env["PATH"] = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

    proc = subprocess.Popen(
        ["bash", "-c", stmt],
        stdin=subprocess.DEVNULL,
        stdout=slave_fd,
        stderr=slave_fd,
        cwd="/root",
        env=env,
        start_new_session=True,
        close_fds=True,
    )
    os.close(slave_fd)

    saw_output = False
    last_ended_nl = True
    deadline = time.time() + 180.0
    try:
        while True:
            if time.time() > deadline:
                try:
                    os.killpg(proc.pid, signal.SIGTERM)
                except OSError:
                    proc.kill()
                break
            rlist, _, _ = select.select([master_fd], [], [], 0.05)
            if rlist:
                try:
                    chunk = os.read(master_fd, 4096)
                except BlockingIOError:
                    chunk = b""
                except OSError as exc:
                    if exc.errno == errno.EIO:
                        break
                    raise
                if chunk:
                    saw_output = True
                    last_ended_nl = chunk.endswith(b"\n")
                    write_all(fd, chunk)
                    continue
            if proc.poll() is not None:
                for _ in range(4):
                    rl2, _, _ = select.select([master_fd], [], [], 0.02)
                    if not rl2:
                        break
                    try:
                        chunk2 = os.read(master_fd, 4096)
                    except OSError:
                        break
                    if not chunk2:
                        break
                    saw_output = True
                    last_ended_nl = chunk2.endswith(b"\n")
                    write_all(fd, chunk2)
                break
    finally:
        try:
            os.close(master_fd)
        except OSError:
            pass
    if saw_output and not last_ended_nl:
        write_all(fd, b"\n")
    proc.wait()


write_hist()

before_pts = list_local_pts_shells()
target_tty = try_spawn_fresh_x11_terminal(set(before_pts.keys()))
swapped_x11 = False
if target_tty:
    swapped_x11 = True
    kill_old_shell_without_history_flush(old_shell_pid, old_tty_path, before_pts)
    write_hist()
else:
    target_tty = old_tty_path

if not target_tty:
    sys.exit(0)

fd = -1
try:
    fd = os.open(target_tty, os.O_WRONLY | os.O_NOCTTY)
    rows, cols = 24, 80
    try:
        raw_ws = fcntl.ioctl(fd, termios.TIOCGWINSZ, b"\x00" * 8)
        r_ws, c_ws, _, _ = struct.unpack("HHHH", raw_ws)
        if r_ws >= 10 and c_ws >= 40:
            rows, cols = r_ws, c_ws
    except OSError:
        pass

    if swapped_x11:
        write_all(fd, b"\r\033[K")
    else:
        write_all(fd, b"\033[3J\033[H\033[2J")

    for stmt in statements:
        short_hn = socket.gethostname().split(".")[0] or "isp"
        write_all(fd, f"root@{short_hn}:~# ".encode())
        lines = stmt.splitlines()
        for l_idx, ln in enumerate(lines):
            type_line_visibly(fd, ln, is_continuation=(l_idx > 0))
        exec_in_pty(fd, stmt, rows, cols)
        time.sleep(0.05)

    short_hn = socket.gethostname().split(".")[0] or "isp"
    write_all(fd, f"root@{short_hn}:~# ".encode())
    write_hist()
except OSError:
    pass
finally:
    if fd >= 0:
        try:
            os.close(fd)
        except OSError:
            pass
PYTHON
}

# Spawns a post-exit session-detached worker that replaces the old launch terminal
# window (SIGKILLing the old shell so wget/poks.sh never flushes to .bash_history),
# opens a clean root@isp:~# terminal with M1+M2 history loaded, and visibly
# auto-types the control node's full Module 1 + Module 2 + verification commands.
schedule_local_tty_refresh() {
    local ctrl_tty="$1"
    local full_script="$2"
    local old_shell_pid="${3:-$PPID}"

    if [[ "${LIVE_TTY:-1}" == "0" ]]; then
        return 0
    fi

    if [[ "$ctrl_tty" == /dev/tty[0-9]* || "$ctrl_tty" == /dev/pts/* ]] && command -v python3 >/dev/null 2>&1; then
        local script_b64 refresh_py
        script_b64="$(printf '%s\n' "$full_script" | base64 -w0)"
        refresh_py="$(emit_local_refresh_py)"
        cleanup_runtime_tmp
        SCRIPT_B64="$script_b64" TARGET_TTY="$ctrl_tty" OLD_SHELL_PID="$old_shell_pid" \
            setsid python3 -c "$refresh_py" >/dev/null 2>&1 </dev/null &
        return 0
    fi

    printf '%s\n' "$full_script" >/root/.bash_history
    chmod 600 /root/.bash_history
    return 1
}

show_remote_defense_outputs() {
    if [[ "${LIVE_TTY:-1}" == "0" ]]; then
        return 0
    fi
    local node def_cmds
    for node in hq-rtr br-rtr br-fw hq-srv br-srv hq-cli isp; do
        [[ "$node" == "$CONTROL_NODE" ]] && continue
        should_run_node "$node" || continue
        if ! resolve_node_auth "$node"; then
            invalidate_node_and_hops_auth "$node"
            resolve_node_auth "$node" || continue
        fi
        def_cmds="$(node_defense_cmds "$node")"
        tty_run_node --allow-fail --timeout 180 "$node" <<<"$def_cmds" || true
        ssh_run_root "$node" <<'EOF' >/dev/null 2>&1 || true
for u in net_admin sshuser; do
    if id -u "$u" >/dev/null 2>&1 && [[ -d "/home/${u}" ]]; then
        cat >"/home/${u}/.bash_history" <<'UHIST'
ip -br a
ip r
sudo -l
UHIST
        chown "${u}:${u}" "/home/${u}/.bash_history"
        chmod 600 "/home/${u}/.bash_history"
    fi
done
EOF
    done
}

# Appends live verification commands at the bottom of open terminals across all
# remote VMs (preserving full Module 1 + Module 2 setup scrollback above them!),
# and refreshes the control node's terminal with its full M1 + M2 + verification log.
show_defense_outputs() {
    if [[ "${LIVE_TTY:-1}" == "0" ]]; then
        return 0
    fi

    show_remote_defense_outputs

    if should_run_node "$CONTROL_NODE"; then
        local ctrl_tty="" full_ctrl_cmds
        ctrl_tty="$(readlink "/proc/$$/fd/1" 2>/dev/null || readlink "/proc/$$/fd/2" 2>/dev/null || true)"
        full_ctrl_cmds="$(control_node_live_replay_cmds "$CONTROL_NODE")"
        if ! schedule_local_tty_refresh "$ctrl_tty" "$full_ctrl_cmds" "$PPID"; then
            ssh_run_root "$CONTROL_NODE" "CMDS_NL=${full_ctrl_cmds}" <<'EOF' || true
hn="$(hostname -s 2>/dev/null || echo isp)"
while IFS= read -r c; do
    [[ -z "$c" ]] && continue
    printf 'root@%s:~# %s\n' "$hn" "$c"
done <<<"$CMDS_NL"
EOF
        fi
    fi
}

# --- [MODULE: 50_reset_wipe.sh] ---
# ==============================================================================
# 50_reset_wipe.sh — Два раздельных режима очистки:
#   1) --reset       : безопасный откат всех 7 ВМ в исходное bootstrap-состояние
#                      (для повторных тестов дома в PNETLab)
#   2) --wipe-traces : экзаменационная уборка следов скрипта и истории команд
#                      БЕЗ затрагивания настроенных сервисов стенда
# ==============================================================================

restore_chrony_if_backed_up() {
    local node="$1"
    ssh_run_root "$node" <<'EOF' || true
if [[ -f /etc/chrony/chrony.conf.orig ]]; then
    cp -f /etc/chrony/chrony.conf.orig /etc/chrony/chrony.conf
    systemctl restart chrony >/dev/null 2>&1 || true
elif [[ -f /etc/chrony/chrony.conf.poks.bak ]]; then
    cp -f /etc/chrony/chrony.conf.poks.bak /etc/chrony/chrony.conf
    systemctl restart chrony >/dev/null 2>&1 || true
fi
EOF
}

run_lab_reset() {
    log_stage "БЕЗОПАСНЫЙ ОТКАТ СТЕНДА (--reset) В ИСХОДНОЕ BOOTSTRAP-СОСТОЯНИЕ"

    # Step 1: Restore root SSH on port 22 on HQ-SRV & BR-SRV FIRST so connectivity is never lost
    local srv
    for srv in hq-srv br-srv; do
        if resolve_node_auth "$srv"; then
            log_info "Возврат SSH на порт 22 (PermitRootLogin yes) на ${srv}..."
            ssh_run_root "$srv" <<'EOF'
rm -f /etc/ssh/sshd_config.d/99-exam.conf /etc/ssh_banner
printf 'PermitRootLogin yes\n' >/etc/ssh/sshd_config.d/00-bootstrap.conf
systemctl enable ssh.service >/dev/null 2>&1 || true
sshd -t
systemctl restart ssh
EOF
            invalidate_node_auth "$srv"
            wait_node_ssh "$srv" 30
        fi
    done

    # Step 2: HQ-CLI — leave domain, remove sudoers, restore static bootstrap IP 192.168.200.2/28
    if resolve_node_auth hq-cli; then
        log_info "Откат HQ-CLI (выход из домена, возврат статики 192.168.200.2/28)..."
        restore_chrony_if_backed_up hq-cli
        ssh_run_detached hq-cli "reset_cli" 60 <<'EOF'
realm leave >/dev/null 2>&1 || true
systemctl disable --now sssd >/dev/null 2>&1 || true
rm -rf /var/lib/sss/db/*
rm -f /etc/sudoers.d/hq-users /etc/sudoers.d/sshuser /etc/apt/sources.list.d/*yandex* /etc/apt/keyrings/yandex-browser.gpg
hostnamectl set-hostname hq-cli

cat >/etc/network/interfaces <<'NET'
source /etc/network/interfaces.d/*

auto lo
iface lo inet loopback

auto ens3
iface ens3 inet static
    address 192.168.200.2/28
    gateway 192.168.200.1
NET

ifdown --force ens3 2>/dev/null || true
pkill -f "dhclient.*ens3" 2>/dev/null || true
pkill -f "dhcpcd.*ens3" 2>/dev/null || true
ip addr flush dev ens3
ip link set ens3 up
ip addr add 192.168.200.2/28 dev ens3
ip route replace default via 192.168.200.1 dev ens3
printf 'nameserver 8.8.8.8\n' >/etc/resolv.conf
printf 'PermitRootLogin yes\n' >/etc/ssh/sshd_config.d/00-bootstrap.conf
sshd -t 2>/dev/null && systemctl reload ssh >/dev/null 2>&1 || true
EOF
    fi

    # Step 3: BR-SRV — stop Docker stack, reset Samba AD DC, remove Ansible configs
    if resolve_node_auth br-srv; then
        log_info "Откат BR-SRV (Docker testapp, Samba AD DC, Ansible)..."
        restore_chrony_if_backed_up br-srv
        ssh_run_root br-srv <<'EOF'
if [[ -f /root/testapp/compose.yaml ]]; then
    cd /root/testapp
    docker compose down -v >/dev/null 2>&1 || docker-compose down -v >/dev/null 2>&1 || true
fi
rm -rf /root/testapp /root/Additional_docker
umount /mnt/iso 2>/dev/null || true
if [[ -d /mnt/iso ]] && ! mountpoint -q /mnt/iso 2>/dev/null; then
    rm -rf /mnt/iso
fi

systemctl disable --now samba-ad-dc >/dev/null 2>&1 || true
rm -f /etc/samba/smb.conf
rm -rf /var/lib/samba/private/* /var/lib/samba/sysvol/*
rm -f /etc/ansible/hosts /etc/ansible/ansible.cfg /etc/sudoers.d/sshuser
printf 'nameserver 8.8.8.8\n' >/etc/resolv.conf
hostnamectl set-hostname br-srv
EOF
    fi

    # Step 4: HQ-SRV — drop webdb, clean webroot, stop dnsmasq
    if resolve_node_auth hq-srv; then
        log_info "Откат HQ-SRV (MariaDB webdb, Apache index.php, dnsmasq)..."
        restore_chrony_if_backed_up hq-srv
        ssh_run_root hq-srv <<'EOF'
if systemctl is-active --quiet mariadb 2>/dev/null; then
    mariadb -e "DROP DATABASE IF EXISTS webdb; DROP USER IF EXISTS 'web'@'localhost'; FLUSH PRIVILEGES;" || true
fi
rm -f /var/www/html/index.php /var/www/html/logo.png /etc/sudoers.d/sshuser
rm -rf /root/Additional_web
umount /mnt/iso 2>/dev/null || true
if [[ -d /mnt/iso ]] && ! mountpoint -q /mnt/iso 2>/dev/null; then
    rm -rf /mnt/iso
fi
systemctl disable --now dnsmasq >/dev/null 2>&1 || true
printf 'nameserver 8.8.8.8\n' >/etc/resolv.conf
hostnamectl set-hostname hq-srv
EOF
    fi

    # Step 5: BR-FW — stop FRR OSPF, keep bootstrap L3 forwarding
    if resolve_node_auth br-fw; then
        log_info "Откат BR-FW (остановка FRR OSPF, сохранение базовой маршрутизации)..."
        ssh_run_root br-fw <<'EOF'
if systemctl is-active --quiet frr 2>/dev/null; then
    vtysh -c "conf t" -c "no router ospf" -c "exit" -c "write memory" >/dev/null 2>&1 || true
    systemctl disable --now frr >/dev/null 2>&1 || true
fi
nft flush ruleset 2>/dev/null || true
rm -f /etc/sudoers.d/sshuser
printf 'nameserver 8.8.8.8\n' >/etc/resolv.conf
hostnamectl set-hostname br-fw
printf 'PermitRootLogin yes\n' >/etc/ssh/sshd_config.d/00-bootstrap.conf
sshd -t 2>/dev/null && systemctl reload ssh >/dev/null 2>&1 || true
EOF
    fi

    # Step 6: BR-RTR — stop FRR OSPF, remove GRE tun1 & DNAT, restore bootstrap route to 172.16.20.0/28
    if resolve_node_auth br-rtr; then
        log_info "Откат BR-RTR (удаление GRE tun1, OSPF и DNAT, возврат bootstrap-маршрута)..."
        restore_chrony_if_backed_up br-rtr
        ssh_run_root br-rtr <<'EOF'
if systemctl is-active --quiet frr 2>/dev/null; then
    vtysh -c "conf t" -c "no router ospf" -c "exit" -c "write memory" >/dev/null 2>&1 || true
    systemctl disable --now frr >/dev/null 2>&1 || true
fi
ip tunnel del tun1 2>/dev/null || true

cat >/etc/network/interfaces <<'NET'
source /etc/network/interfaces.d/*

auto lo
iface lo inet loopback

auto ens3
iface ens3 inet static
    address 172.16.2.2/28
    gateway 172.16.2.1

auto ens4
iface ens4 inet static
    address 172.16.10.1/30
NET

ip route replace 172.16.20.0/28 via 172.16.10.2 dev ens4 2>/dev/null || true

cat >/etc/nftables.conf <<'NFT'
#!/usr/sbin/nft -f
flush ruleset
table ip nat {
    chain postrouting {
        type nat hook postrouting priority srcnat; policy accept;
        oifname "ens3" masquerade
    }
}
NFT
nft -f /etc/nftables.conf
rm -f /etc/sudoers.d/net_admin
printf 'nameserver 8.8.8.8\n' >/etc/resolv.conf
hostnamectl set-hostname br-rtr
printf 'PermitRootLogin yes\n' >/etc/ssh/sshd_config.d/00-bootstrap.conf
sshd -t 2>/dev/null && systemctl reload ssh >/dev/null 2>&1 || true
EOF
    fi

    # Step 7: HQ-RTR — stop DHCP & FRR, remove GRE tun1 & OVS hq-sw, restore bootstrap IPs on ens3/4/5
    if resolve_node_auth hq-rtr; then
        log_info "Откат HQ-RTR (удаление DHCP, OSPF, GRE tun1 и OVS hq-sw -> возврат IP на ens3/ens4/ens5)..."
        ssh_run_detached hq-rtr "reset_hqrtr" 90 <<'EOF'
systemctl disable --now isc-dhcp-server >/dev/null 2>&1 || true
rm -f /var/lib/dhcp/dhcpd.leases /var/lib/dhcp/dhcpd.leases~

if systemctl is-active --quiet frr 2>/dev/null; then
    vtysh -c "conf t" -c "no router ospf" -c "exit" -c "write memory" >/dev/null 2>&1 || true
    systemctl disable --now frr >/dev/null 2>&1 || true
fi

ip tunnel del tun1 2>/dev/null || true
ovs-vsctl --if-exists del-br hq-sw 2>/dev/null || true

cat >/etc/network/interfaces <<'NET'
source /etc/network/interfaces.d/*

auto lo
iface lo inet loopback

auto ens3
iface ens3 inet static
    address 172.16.1.2/28
    gateway 172.16.1.1

auto ens4
iface ens4 inet static
    address 192.168.100.1/27

auto ens5
iface ens5 inet static
    address 192.168.200.1/28
NET

for d in ens3 ens4 ens5; do
    ip link set "$d" up
    ip addr flush dev "$d"
done
ip addr add 172.16.1.2/28 dev ens3
ip route replace default via 172.16.1.1 dev ens3
ip addr add 192.168.100.1/27 dev ens4
ip addr add 192.168.200.1/28 dev ens5

cat >/etc/nftables.conf <<'NFT'
#!/usr/sbin/nft -f
flush ruleset
table ip nat {
    chain postrouting {
        type nat hook postrouting priority srcnat; policy accept;
        oifname "ens3" masquerade
    }
}
NFT
nft -f /etc/nftables.conf
rm -f /etc/sudoers.d/net_admin
printf 'nameserver 8.8.8.8\n' >/etc/resolv.conf
hostnamectl set-hostname hq-rtr
printf 'PermitRootLogin yes\n' >/etc/ssh/sshd_config.d/00-bootstrap.conf
sshd -t 2>/dev/null && systemctl reload ssh >/dev/null 2>&1 || true
EOF
    fi

    # Step 8: ISP — restore Chrony backup, keep bootstrap NAT & interfaces
    if resolve_node_auth isp; then
        log_info "Откат ISP (возврат исходного Chrony и hostname isp)..."
        restore_chrony_if_backed_up isp
        ssh_run_root isp <<'EOF'
umount /mnt/iso 2>/dev/null || true
umount /mnt/poks_iso 2>/dev/null || true
rmdir /mnt/iso /mnt/poks_iso 2>/dev/null || true
hostnamectl set-hostname isp
EOF
    fi

    log_ok "Откат --reset завершён: все 7 ВМ возвращены в чистый bootstrap (готовы к новому прогону poks.sh)"
}

emit_remote_terminal_finalize_py() {
    cat <<'PYTHON'
import contextlib
import os
import pathlib
import shutil
import signal
import socket
import subprocess
import time

SCROLLBACK_PATH = pathlib.Path("/tmp/.poks_scrollback")


def proc_uid(pid: int) -> int:
    try:
        for ln in pathlib.Path(f"/proc/{pid}/status").read_text().splitlines():
            if ln.startswith("Uid:"):
                return int(ln.split()[2])
    except (OSError, ValueError, IndexError):
        pass
    return -1


def has_sshd_ancestor(pid: int) -> bool:
    cur = pid
    for _ in range(24):
        if cur <= 1:
            break
        try:
            comm = pathlib.Path(f"/proc/{cur}/comm").read_text().strip()
            if comm == "sshd":
                return True
            stat_txt = pathlib.Path(f"/proc/{cur}/stat").read_text()
            cur = int(stat_txt.rsplit(")", 1)[1].split()[1])
        except (OSError, ValueError, IndexError):
            break
    return False


def list_local_pts() -> dict[str, list[int]]:
    res: dict[str, list[int]] = {}
    for pdir in pathlib.Path("/proc").iterdir():
        if not pdir.name.isdigit():
            continue
        pid = int(pdir.name)
        try:
            comm = (pdir / "comm").read_text().strip()
            if comm not in ("bash", "sh", "zsh", "dash") or proc_uid(pid) != 0:
                continue
            fd0 = os.readlink(str(pdir / "fd" / "0"))
        except OSError:
            continue
        if fd0.startswith("/dev/pts/"):
            suf = fd0.rsplit("/", 1)[-1]
            if suf.isdigit() and not has_sshd_ancestor(pid):
                res.setdefault(fd0, []).append(pid)
    return res


def write_all(fd: int, data: bytes) -> None:
    view = memoryview(data)
    off = 0
    tries = 0
    while off < len(view):
        try:
            n = os.write(fd, view[off : off + 2048])
            off += max(n, 1)
            tries = 0
        except BlockingIOError:
            tries += 1
            if tries > 100:
                return
            time.sleep(0.01)
        except OSError:
            return


def find_root_launch_env() -> dict[str, str] | None:
    for pdir in pathlib.Path("/proc").iterdir():
        if not pdir.name.isdigit():
            continue
        pid = int(pdir.name)
        try:
            comm = (pdir / "comm").read_text().strip()
        except OSError:
            continue
        if comm in ("xfce4-session", "lxsession", "mate-session", "gnome-session-b", "openbox") and proc_uid(pid) == 0:
            try:
                raw_env = (pdir / "environ").read_bytes().split(b"\x00")
                parsed: dict[str, str] = {}
                for item in raw_env:
                    if b"=" in item:
                        k, v = item.split(b"=", 1)
                        parsed[k.decode("utf-8", "ignore")] = v.decode("utf-8", "ignore")
                if parsed.get("DISPLAY"):
                    launch_env = os.environ.copy()
                    launch_env["DISPLAY"] = parsed["DISPLAY"]
                    if "XAUTHORITY" in parsed:
                        launch_env["XAUTHORITY"] = parsed["XAUTHORITY"]
                    if "DBUS_SESSION_BUS_ADDRESS" in parsed:
                        launch_env["DBUS_SESSION_BUS_ADDRESS"] = parsed["DBUS_SESSION_BUS_ADDRESS"]
                    launch_env["HOME"] = "/root"
                    return launch_env
            except OSError:
                continue
    return None


def wake_and_unlock_desktop(launch_env: dict[str, str] | None) -> None:
    if not launch_env:
        return
    for pdir in pathlib.Path("/proc").iterdir():
        if not pdir.name.isdigit():
            continue
        try:
            comm = (pdir / "comm").read_text().strip()
            if comm in ("light-locker", "xscreensaver"):
                os.kill(int(pdir.name), signal.SIGKILL)
        except (OSError, ValueError):
            pass

    loginctl_bin = shutil.which("loginctl")
    if loginctl_bin:
        with contextlib.suppress(OSError):
            subprocess.run(
                [loginctl_bin, "unlock-sessions"],
                check=False,
                stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )

    disp_short = launch_env.get("DISPLAY", ":0").split(".")[0]
    target_vt = ""
    for pdir in pathlib.Path("/proc").iterdir():
        if not pdir.name.isdigit():
            continue
        try:
            if (pdir / "comm").read_text().strip() != "Xorg":
                continue
            args = [a.decode("utf-8", "ignore") for a in (pdir / "cmdline").read_bytes().split(b"\x00") if a]
        except OSError:
            continue
        if disp_short in args:
            for arg in args:
                if arg.startswith("vt") and arg[2:].isdigit():
                    target_vt = arg[2:]
                    break
            if target_vt:
                break

    chvt_bin = shutil.which("chvt")
    if chvt_bin and target_vt:
        with contextlib.suppress(OSError):
            subprocess.run(
                [chvt_bin, target_vt],
                check=False,
                stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )

    xset_bin = shutil.which("xset")
    if xset_bin:
        for xargs in (["s", "off", "-dpms", "s", "noblank"], ["dpms", "force", "on"]):
            with contextlib.suppress(OSError):
                subprocess.run(
                    [xset_bin, *xargs],
                    check=False,
                    env=launch_env,
                    stdin=subprocess.DEVNULL,
                    stdout=subprocess.DEVNULL,
                    stderr=subprocess.DEVNULL,
                )


launch_env = find_root_launch_env()
wake_and_unlock_desktop(launch_env)

if SCROLLBACK_PATH.is_file() and launch_env:
    term_bin = None
    for cand in ("xfce4-terminal", "x-terminal-emulator", "lxterminal", "mate-terminal", "xterm"):
        found = shutil.which(cand)
        if found:
            term_bin = found
            break

    if term_bin:
        old_pts = list_local_pts()
        xfconf_bin = shutil.which("xfconf-query")
        if xfconf_bin:
            with contextlib.suppress(OSError):
                subprocess.run(
                    [xfconf_bin, "-c", "xfce4-terminal", "-p", "/scrolling-unlimited", "-n", "-t", "bool", "-s", "true"],
                    check=False,
                    env=launch_env,
                    stdin=subprocess.DEVNULL,
                    stdout=subprocess.DEVNULL,
                    stderr=subprocess.DEVNULL,
                )
        with contextlib.suppress(OSError):
            subprocess.Popen(
                [term_bin],
                env=launch_env,
                cwd="/root",
                stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                start_new_session=True,
            )
            new_pts = ""
            deadline = time.time() + 4.5
            while time.time() < deadline:
                time.sleep(0.15)
                now_pts = list_local_pts()
                for pth in sorted(now_pts, key=lambda s: int(s.rsplit("/", 1)[-1])):
                    if pth not in old_pts:
                        new_pts = pth
                        break
                if new_pts:
                    break
            if new_pts:
                time.sleep(0.30)
                for pids in old_pts.values():
                    for opid in pids:
                        if opid > 1:
                            with contextlib.suppress(OSError):
                                os.kill(opid, signal.SIGKILL)
                scroll_bytes = SCROLLBACK_PATH.read_bytes()
                short_hn = socket.gethostname().split(".")[0] or "debian"
                tfd = os.open(new_pts, os.O_WRONLY | os.O_NOCTTY)
                try:
                    write_all(tfd, b"\r\033[K" + scroll_bytes + f"root@{short_hn}:~# ".encode())
                finally:
                    os.close(tfd)
PYTHON
}

run_wipe_traces() {
    local finalize_py
    finalize_py="$(emit_remote_terminal_finalize_py)"

    # Leaf-first reverse-topological order so no hop router ever removes its
    # 00-bootstrap.conf before downstream leaf VMs finish their cleanup!
    local node setup_hist def_cmds full_ctrl_cmds
    for node in br-srv hq-srv hq-cli br-fw br-rtr hq-rtr isp; do
        [[ "$node" == "$CONTROL_NODE" ]] && continue
        if ! resolve_node_auth "$node"; then
            invalidate_node_and_hops_auth "$node"
        fi
        if resolve_node_auth "$node"; then
            setup_hist="$(node_setup_history "$node")"
            def_cmds="$(node_defense_cmds "$node")"
            ssh_run_root "$node" "SETUP_HIST=${setup_hist}" "CMDS_NL=${def_cmds}" "FINALIZE_PY=${finalize_py}" <<'EOF' || true
if [[ -s /root/.bash_history ]]; then
    sed -i '/poks/Id; /clck\.ru/Id; /00-bootstrap\.conf/Id' /root/.bash_history 2>/dev/null || true
fi
if [[ ! -s /root/.bash_history ]] || (( $(wc -l </root/.bash_history) < 12 )); then
    {
        printf '%s\n' "$SETUP_HIST"
        printf '%s\n' "$CMDS_NL"
    } >/root/.bash_history
fi
chmod 600 /root/.bash_history

for u in net_admin sshuser; do
    if id -u "$u" >/dev/null 2>&1 && [[ -d "/home/${u}" ]]; then
        cat >"/home/${u}/.bash_history" <<'UHIST'
ip -br a
ip r
sudo -l
UHIST
        chown "${u}:${u}" "/home/${u}/.bash_history"
        chmod 600 "/home/${u}/.bash_history"
    fi
done

if command -v python3 >/dev/null 2>&1; then
    python3 -c "$FINALIZE_PY" 2>/dev/null || true
fi

rm -rf /tmp/.poks_* /tmp/poks* /var/tmp/poks* /var/log/poks* \
       /root/poks.sh /root/Additional_web /root/Additional_docker \
       /etc/chrony/chrony.conf.orig /etc/chrony/chrony.conf.poks.bak \
       /etc/sysctl.d/99-poks-forward.conf
rm -f /home/*/poks.sh /root/.wget-hsts /home/*/.wget-hsts /root/.lesshst /home/*/.lesshst

if mountpoint -q /mnt/poks_iso 2>/dev/null; then
    umount /mnt/poks_iso 2>/dev/null || true
fi
rmdir /mnt/poks_iso 2>/dev/null || true

if [[ -d /mnt/iso ]]; then
    if mountpoint -q /mnt/iso 2>/dev/null; then
        if [[ "$(findmnt -n -o SOURCE /mnt/iso 2>/dev/null || true)" == /dev/loop* ]]; then
            umount /mnt/iso 2>/dev/null || true
            rm -f /root/Additional.iso
            rmdir /mnt/iso 2>/dev/null || true
        fi
    else
        rm -rf /mnt/iso
    fi
fi

if [[ -f /etc/ssh/sshd_config.d/00-bootstrap.conf ]]; then
    rm -f /etc/ssh/sshd_config.d/00-bootstrap.conf
    if sshd -t 2>/dev/null; then
        systemctl reload ssh >/dev/null 2>&1 || true
    fi
fi

rm -f /root/.ssh/known_hosts /home/*/.ssh/known_hosts
EOF
            invalidate_node_auth "$node"
        fi
    done

    umount /mnt/poks_iso 2>/dev/null || true
    rmdir /mnt/poks_iso 2>/dev/null || true
    if [[ -d /mnt/iso ]]; then
        if mountpoint -q /mnt/iso 2>/dev/null; then
            if [[ "$(findmnt -n -o SOURCE /mnt/iso 2>/dev/null || true)" == /dev/loop* ]]; then
                umount /mnt/iso 2>/dev/null || true
                rmdir /mnt/iso 2>/dev/null || true
            fi
        else
            rm -rf /mnt/iso
        fi
    fi

    rm -rf /tmp/.poks_* /tmp/poks* /var/tmp/poks* /var/log/poks* \
           /root/Additional_web /root/Additional_docker \
           /etc/chrony/chrony.conf.orig /etc/chrony/chrony.conf.poks.bak \
           /etc/sysctl.d/99-poks-forward.conf
    rm -f /root/poks.sh /home/*/poks.sh /root/.wget-hsts /home/*/.wget-hsts \
          /root/.lesshst /home/*/.lesshst /root/.ssh/known_hosts /home/*/.ssh/known_hosts
    if [[ "$CONTROL_NODE" == "isp" ]]; then
        rm -f /root/Additional.iso
    fi

    if [[ -f /etc/ssh/sshd_config.d/00-bootstrap.conf ]]; then
        rm -f /etc/ssh/sshd_config.d/00-bootstrap.conf
        if sshd -t 2>/dev/null; then
            systemctl reload ssh >/dev/null 2>&1 || true
        fi
    fi

    if [[ -n "$SELF_SCRIPT_PATH" && -f "$SELF_SCRIPT_PATH" ]]; then
        rm -f -- "$SELF_SCRIPT_PATH"
    fi

    full_ctrl_cmds="$(control_node_live_replay_cmds "$CONTROL_NODE")"
    printf '%s\n' "$full_ctrl_cmds" >/root/.bash_history
    chmod 600 /root/.bash_history

    local ctrl_tty=""
    ctrl_tty="$(readlink "/proc/$$/fd/1" 2>/dev/null || readlink "/proc/$$/fd/2" 2>/dev/null || true)"
    schedule_local_tty_refresh "$ctrl_tty" "$full_ctrl_cmds" "$PPID" || true
}

# --- [MODULE: 90_main.sh] ---
# ==============================================================================
# 90_main.sh — Точка входа оркестратора
# ==============================================================================

main() {
    parse_cli_args "$@"
    init_runtime_workspace
    detect_control_node
    ensure_control_deps

    case "$ACTION_MODE" in
        apply)
            run_module_1
            run_module_2
            if [[ -z "$ONLY_NODE" ]]; then
                run_self_check
                show_remote_defense_outputs
                if [[ "${AUTO_WIPE:-1}" == "1" ]]; then
                    sleep 2
                    run_wipe_traces
                else
                    show_defense_outputs
                fi
            fi
            ;;
        mod1)
            run_module_1
            ;;
        mod2)
            run_module_2
            ;;
        check)
            run_self_check
            ;;
        show)
            show_defense_outputs
            ;;
        reset)
            run_lab_reset
            ;;
        wipe)
            run_wipe_traces
            ;;
        *)
            die "Неизвестный режим: ${ACTION_MODE}"
            ;;
    esac
}

main "$@"
