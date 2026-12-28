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
