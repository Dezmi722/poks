# shellcheck shell=bash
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
