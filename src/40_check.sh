# shellcheck shell=bash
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

# Broadcasts formatted read-only defense outputs directly into open /dev/pts/[0-9]*
# terminals on each of the 7 VMs (and directly to current terminal on ISP).
show_defense_outputs() {
    log_stage "ВЫВОД ПРОВЕРОЧНЫХ РЕЗУЛЬТАТОВ В ТЕРМИНАЛЫ ВМ (--show)"

    local ctrl_tty=""
    ctrl_tty="$(readlink "/proc/$$/fd/1" 2>/dev/null || readlink "/proc/$$/fd/2" 2>/dev/null || true)"

    # Order non-control nodes first so CONTROL_NODE (ISP) prints last on the active screen
    local -a ordered_nodes=()
    local cand
    for cand in hq-rtr br-rtr br-fw hq-srv br-srv hq-cli isp; do
        [[ "$cand" == "$CONTROL_NODE" ]] && continue
        ordered_nodes+=("$cand")
    done
    ordered_nodes+=("$CONTROL_NODE")

    local node is_local out sent_cnt
    for node in "${ordered_nodes[@]}"; do
        should_run_node "$node" || continue

        if [[ "$node" != "$CONTROL_NODE" ]] && ! resolve_node_auth "$node"; then
            log_warn "Узел ${node} недоступен по SSH — вывод в терминал пропущен"
            continue
        fi

        is_local="0"
        if [[ "$node" == "$CONTROL_NODE" ]]; then
            is_local="1"
        fi

        out="$(ssh_run_root "$node" "NODE_ROLE=${node}" "IS_LOCAL=${is_local}" "SKIP_TTY=${ctrl_tty}" <<'EOF' || true
b_grn=$'\033[1;32m'
b_cyn=$'\033[1;36m'
b_blu=$'\033[1;34m'
b_rst=$'\033[0m'

sec() {
    printf '\n%s=== %s ===%s\n' "$b_cyn" "$1" "$b_rst"
}

report="$({
    printf '%s======================================================================%s\n' "$b_blu" "$b_rst"
    printf '%s>>> [%s] %s — КОНТРОЛЬНЫЕ РЕЗУЛЬТАТЫ УЗЛА%s\n' "$b_grn" "${NODE_ROLE^^}" "$(hostname 2>/dev/null || true)" "$b_rst"
    printf '%s======================================================================%s\n' "$b_blu" "$b_rst"

    case "$NODE_ROLE" in
        isp)
            sec "HOSTNAME (hostnamectl)"
            hostnamectl 2>&1 || true
            sec "IP (ip -br a)"
            ip -br a 2>&1 || true
            sec "NFTABLES (nft list ruleset)"
            nft list ruleset 2>&1 || true
            sec "CHRONY NTP (chronyc sources)"
            chronyc sources 2>&1 || true
            ;;
        hq-rtr)
            sec "HOSTNAME (hostnamectl)"
            hostnamectl 2>&1 || true
            sec "IP (ip -br a)"
            ip -br a 2>&1 || true
            sec "USER (id net_admin)"
            id net_admin 2>&1 || true
            sec "OVS (ovs-vsctl show)"
            ovs-vsctl show 2>&1 || true
            sec "OSPF NEIGHBORS (vtysh -c 'show ip ospf neighbor')"
            vtysh -c "show ip ospf neighbor" 2>&1 || true
            sec "OSPF ROUTES (vtysh -c 'show ip route ospf')"
            vtysh -c "show ip route ospf" 2>&1 || true
            sec "DHCP (systemctl is-active isc-dhcp-server)"
            systemctl is-active isc-dhcp-server 2>&1 || true
            ;;
        br-rtr)
            sec "HOSTNAME (hostnamectl)"
            hostnamectl 2>&1 || true
            sec "IP (ip -br a)"
            ip -br a 2>&1 || true
            sec "USER (id net_admin)"
            id net_admin 2>&1 || true
            sec "OSPF NEIGHBORS (vtysh -c 'show ip ospf neighbor')"
            vtysh -c "show ip ospf neighbor" 2>&1 || true
            sec "OSPF ROUTES (vtysh -c 'show ip route ospf')"
            vtysh -c "show ip route ospf" 2>&1 || true
            sec "CHRONY NTP (chronyc sources)"
            chronyc sources 2>&1 || true
            ;;
        br-fw)
            sec "HOSTNAME (hostnamectl)"
            hostnamectl 2>&1 || true
            sec "IP (ip -br a)"
            ip -br a 2>&1 || true
            sec "ROUTES (ip r)"
            ip r 2>&1 || true
            sec "OSPF NEIGHBORS (vtysh -c 'show ip ospf neighbor')"
            vtysh -c "show ip ospf neighbor" 2>&1 || true
            sec "NFTABLES (nft list ruleset)"
            nft list ruleset 2>&1 || true
            sec "DNS RESOLVER (cat /etc/resolv.conf)"
            cat /etc/resolv.conf 2>&1 || true
            ;;
        hq-srv)
            sec "HOSTNAME (hostnamectl)"
            hostnamectl 2>&1 || true
            sec "IP (ip -br a)"
            ip -br a 2>&1 || true
            sec "USER (id sshuser)"
            id sshuser 2>&1 || true
            sec "PORTS (ss -tulpn | grep -E '2027|53|80|3306')"
            { ss -tulpn | grep -E '2027|53|80|3306'; } 2>&1 || true
            sec "DNS A & PTR (dig @192.168.100.2)"
            dig @192.168.100.2 hq-srv.au-team.irpo +short 2>&1 || true
            dig @192.168.100.2 -x 192.168.100.2 +short 2>&1 || true
            sec "CHRONY NTP (chronyc sources)"
            chronyc sources 2>&1 || true
            sec "SERVICES (systemctl is-active dnsmasq apache2 mariadb)"
            systemctl is-active dnsmasq apache2 mariadb 2>&1 || true
            ;;
        br-srv)
            sec "HOSTNAME (hostnamectl)"
            hostnamectl 2>&1 || true
            sec "IP (ip -br a)"
            ip -br a 2>&1 || true
            sec "USER (id sshuser)"
            id sshuser 2>&1 || true
            sec "PORTS (ss -tulpn | grep 2027)"
            { ss -tulpn | grep 2027; } 2>&1 || true
            sec "SAMBA AD USERS (samba-tool user list)"
            samba-tool user list 2>&1 || true
            sec "SAMBA PASSWORD POLICY (samba-tool domain passwordsettings show)"
            samba-tool domain passwordsettings show 2>&1 || true
            sec "DOCKER (docker ps)"
            docker ps 2>&1 || true
            sec "ANSIBLE (ansible all -m ping)"
            ansible all -m ping 2>&1 || true
            sec "CHRONY NTP (chronyc sources)"
            chronyc sources 2>&1 || true
            ;;
        hq-cli)
            sec "HOSTNAME (hostnamectl)"
            hostnamectl 2>&1 || true
            sec "IP (ip -br a)"
            ip -br a 2>&1 || true
            sec "CHRONY NTP (chronyc sources)"
            chronyc sources 2>&1 || true
            sec "DOMAIN REALM (realm list)"
            realm list 2>&1 || true
            sec "DOMAIN USER (id hquser1@au-team.irpo)"
            id hquser1@au-team.irpo 2>&1 || true
            sec "SUDOERS (sudo -l -U hquser1@au-team.irpo)"
            sudo -l -U hquser1@au-team.irpo 2>&1 || true
            sec "PING BR-SRV (ping -c2 172.16.20.2)"
            ping -c2 172.16.20.2 2>&1 || true
            ;;
    esac
    printf '%s======================================================================%s\n' "$b_blu" "$b_rst"
})"

remote_tty="$(readlink "/proc/$$/fd/1" 2>/dev/null || readlink "/proc/$$/fd/2" 2>/dev/null || true)"
sent=0
for pts in /dev/pts/[0-9]*; do
    [[ -c "$pts" ]] || continue
    [[ -n "${SKIP_TTY:-}" && "$pts" == "$SKIP_TTY" ]] && continue
    [[ -n "$remote_tty" && "$pts" == "$remote_tty" ]] && continue
    if printf '\n%s\n' "$report" | timeout 2 tee "$pts" >/dev/null 2>&1; then
        sent=$((sent + 1))
    fi
done

if [[ "${IS_LOCAL:-0}" == "1" ]]; then
    printf '%s\n' "$report"
else
    printf 'SENT:%d\n' "$sent"
fi
EOF
)" || true

        if [[ "$is_local" == "1" ]]; then
            printf '\n%s\n' "$out"
            log_ok "${node}: проверочный отчёт выведен в текущий терминал"
        else
            sent_cnt="${out#SENT:}"
            if [[ "$sent_cnt" =~ ^[1-9][0-9]*$ ]]; then
                log_ok "${node}: проверочный отчёт отправлен в открытые терминалы (/dev/pts/*: ${sent_cnt})"
            else
                log_info "${node}: открытых терминалов /dev/pts/* не обнаружено (пропущено)"
            fi
        fi
    done
}
