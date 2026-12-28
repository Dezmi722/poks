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
        apt-get update -qq
        DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
            -o Dpkg::Options::="--force-confdef" \
            -o Dpkg::Options::="--force-confold" \
            "${missing[@]}"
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

# Builds a self-contained local ProxyCommand wrapper script in $POKS_TMP
# for hopping through <hop_node>, chaining any prior proxy wrapper automatically.
build_hop_wrapper() {
    local hop_node="$1"
    local prev_wrapper="${2:-}"
    resolve_node_auth "$hop_node"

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
        build_hop_wrapper "$hop" "$prev"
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
    SSHPASS="$pass" setsid -w sshpass -e ssh -n "${opts[@]}" -p "$port" "${user}@${ip}" "true" </dev/null >/dev/null 2>&1
}

resolve_node_auth() {
    local node="$1"
    if [[ "$node" == "$CONTROL_NODE" ]]; then
        NODE_AUTH_PORT["$node"]="local"
        NODE_AUTH_USER["$node"]="root"
        NODE_AUTH_PASS["$node"]=""
        return 0
    fi

    prepare_proxy_for_node "$node"
    local proxy_wrapper="$LAST_PROXY_WRAPPER"
    local ip
    ip="$(node_target_ip "$node")"

    # Verify cached credential first if available
    if [[ -n "${NODE_AUTH_PORT[$node]:-}" ]]; then
        if ssh_try_cred "$ip" "${NODE_AUTH_PORT[$node]}" "${NODE_AUTH_USER[$node]}" "${NODE_AUTH_PASS[$node]}" "$proxy_wrapper"; then
            return 0
        fi
        invalidate_node_auth "$node"
    fi

    # Candidate triples: "port|user|pass"
    local -a candidates=()
    case "$node" in
        hq-srv|br-srv)
            candidates=(
                "${SSH_HARDENED_PORT}|sshuser|${EXAM_PASS}"
                "22|sshuser|${EXAM_PASS}"
                "22|root|${BOOTSTRAP_PASS}"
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

    resolve_node_auth "$node" || die "Нет SSH-доступа к узлу '${node}' (проверь первичный bootstrap сети и PermitRootLogin yes)."

    prepare_proxy_for_node "$node"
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

    SSHPASS="$pass" setsid -w sshpass -e ssh "${opts[@]}" -p "$port" "${user}@${ip}" "$remote_cmd"
}

# Streams binary stdin (e.g. tar archive) directly into a root command on <node>.
ssh_pipe_root() {
    local node="$1"
    local cmd_str="$2"

    if [[ "$node" == "$CONTROL_NODE" ]]; then
        bash -ec "$cmd_str"
        return $?
    fi

    resolve_node_auth "$node" || die "Нет SSH-доступа к узлу '${node}'"

    prepare_proxy_for_node "$node"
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

# Ensures Additional.iso is mounted or staged on Control Node when relay is needed.
ensure_control_iso_mount() {
    local mnt="/mnt/poks_iso"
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

# Stages `web/` (dump.sql, index.php, logo.png) onto HQ-SRV:/root/Additional_web
stage_web_assets_to_hqsrv() {
    local has_local
    has_local="$(ssh_run_root hq-srv <<'EOF'
mkdir -p /mnt/iso /root/Additional_web
if [[ -f /mnt/iso/web/dump.sql ]]; then
    cp -f /mnt/iso/web/* /root/Additional_web/
    echo "READY"
    exit 0
fi
if [[ -b /dev/sr0 ]] && mount -o ro /dev/sr0 /mnt/iso 2>/dev/null; then
    if [[ -f /mnt/iso/web/dump.sql ]]; then
        cp -f /mnt/iso/web/* /root/Additional_web/
        echo "READY"
        exit 0
    fi
    umount /mnt/iso 2>/dev/null || true
fi
if [[ -s /root/Additional.iso ]] && mount -o loop,ro /root/Additional.iso /mnt/iso 2>/dev/null; then
    if [[ -f /mnt/iso/web/dump.sql ]]; then
        cp -f /mnt/iso/web/* /root/Additional_web/
        echo "READY"
        exit 0
    fi
fi
if [[ -f /root/Additional_web/dump.sql && -f /root/Additional_web/index.php ]]; then
    echo "READY"
    exit 0
fi
echo "NEED_RELAY"
EOF
)"
    if [[ "$has_local" == "READY" ]]; then
        log_ok "Файлы web/* обнаружены локально на HQ-SRV"
        return 0
    fi

    log_info "Передача каталога web/* (21 КБ) из Additional.iso на HQ-SRV..."
    local mnt
    mnt="$(ensure_control_iso_mount)"
    tar -C "${mnt}/web" -cf - . \
        | ssh_pipe_root hq-srv "mkdir -p /root/Additional_web && tar -C /root/Additional_web -xf - && test -f /root/Additional_web/dump.sql && test -f /root/Additional_web/index.php"
    log_ok "Каталог web/* доставлен на HQ-SRV"
}

# Stages `compose.yaml` + `docker/*.tar` onto BR-SRV:/mnt/iso (or /root/Additional_docker)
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
if [[ -f /root/Additional_docker/compose.yaml && -f /root/Additional_docker/docker/site_latest.tar ]]; then
    echo "READY:/root/Additional_docker"
    exit 0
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
        log_ok "Образы Docker и compose.yaml готовы на BR-SRV (${status#READY:})"
        return 0
    fi

    log_info "Потоковая передача compose.yaml и docker/*.tar с ${CONTROL_NODE} на BR-SRV..."
    local mnt
    mnt="$(ensure_control_iso_mount)"
    tar -C "$mnt" -cf - compose.yaml docker/mariadb_latest.tar docker/site_latest.tar \
        | ssh_pipe_root br-srv "mkdir -p /root/Additional_docker && tar -C /root/Additional_docker -xf - && test -f /root/Additional_docker/compose.yaml && test -f /root/Additional_docker/docker/site_latest.tar && test -f /root/Additional_docker/docker/mariadb_latest.tar"
    log_ok "Docker-артефакты доставлены на BR-SRV"
}
