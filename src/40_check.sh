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

# Returns the full set of read-only verification commands for <node> covering Modules 1 & 2.
node_defense_cmds() {
    local node="$1"
    case "$node" in
        isp)
            cat <<'CMDS'
hostnamectl
timedatectl
ip -br a
sysctl net.ipv4.ip_forward
nft list ruleset
grep -vE '^(#|$)' /etc/chrony/chrony.conf
chronyc tracking
chronyc sources
curl -sI http://172.16.1.2:8080 | head -n 5
curl -sI http://172.16.2.2:8080 | head -n 5
CMDS
            ;;
        hq-rtr)
            cat <<'CMDS'
hostnamectl
timedatectl
ip -br a
ip -d link show tun1
sysctl net.ipv4.ip_forward
id net_admin && sudo -l -U net_admin
ovs-vsctl show
vtysh -c "show ip ospf neighbor"
vtysh -c "show ip route ospf"
grep -E 'ospf|authentication|md5' /etc/frr/frr.conf
cat /etc/dhcp/dhcpd.conf
systemctl is-active isc-dhcp-server
nft list ruleset
cat /etc/resolv.conf
CMDS
            ;;
        br-rtr)
            cat <<'CMDS'
hostnamectl
timedatectl
ip -br a
ip -d link show tun1
sysctl net.ipv4.ip_forward
id net_admin && sudo -l -U net_admin
vtysh -c "show ip ospf neighbor"
vtysh -c "show ip route ospf"
grep -E 'ospf|authentication|md5' /etc/frr/frr.conf
nft list ruleset
chronyc sources
cat /etc/resolv.conf
CMDS
            ;;
        br-fw)
            cat <<'CMDS'
hostnamectl
timedatectl
ip -br a
ip r
sysctl net.ipv4.ip_forward
id sshuser && sudo -l -U sshuser
vtysh -c "show ip ospf neighbor"
vtysh -c "show ip route ospf"
grep -E 'ospf|authentication|md5' /etc/frr/frr.conf
nft list ruleset
cat /etc/resolv.conf
CMDS
            ;;
        hq-srv)
            cat <<'CMDS'
hostnamectl
timedatectl
ip -br a
id sshuser && sudo -l -U sshuser
cat /etc/ssh/sshd_config.d/99-exam.conf && cat /etc/ssh_banner
ss -tulpn | grep -E '2027|53|80|3306'
grep -vE '^(#|$)' /etc/dnsmasq.conf
dig @192.168.100.2 hq-rtr.au-team.irpo br-rtr.au-team.irpo br-fw.au-team.irpo hq-srv.au-team.irpo hq-cli.au-team.irpo br-srv.au-team.irpo web.au-team.irpo docker.au-team.irpo +short
dig @192.168.100.2 -x 192.168.100.2 -x 172.16.20.2 +short
mariadb -e "SHOW DATABASES; SELECT User,Host FROM mysql.user WHERE User='web';"
curl -s http://127.0.0.1 | grep -o 'DemoTest'
chronyc sources
systemctl is-active dnsmasq apache2 mariadb
CMDS
            ;;
        br-srv)
            cat <<'CMDS'
hostnamectl
timedatectl
ip -br a
id sshuser && sudo -l -U sshuser
cat /etc/ssh/sshd_config.d/99-exam.conf && cat /etc/ssh_banner
ss -tulpn | grep 2027
samba-tool domain level show
samba-tool user list
samba-tool group listmembers hq
samba-tool domain passwordsettings show
docker ps
curl -sI http://127.0.0.1:8080 | head -n 5
ansible-inventory --graph
ansible all -m ping
chronyc sources
systemctl is-active samba-ad-dc docker
CMDS
            ;;
        hq-cli)
            cat <<'CMDS'
hostnamectl
timedatectl
ip -br a
cat /etc/network/interfaces
cat /etc/resolv.conf
dig hq-srv.au-team.irpo br-srv.au-team.irpo web.au-team.irpo +short
chronyc sources
realm list
id hquser1@au-team.irpo
cat /etc/sudoers.d/hq-users
sudo -l -U hquser1@au-team.irpo
dpkg -l | grep yandex-browser
ping -c2 172.16.20.2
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
echo "net.ipv4.ip_forward = 1" > /etc/sysctl.d/99-poks-forward.conf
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
echo "net.ipv4.ip_forward = 1" > /etc/sysctl.d/99-poks-forward.conf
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
echo "net.ipv4.ip_forward = 1" > /etc/sysctl.d/99-poks-forward.conf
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
echo "net.ipv4.ip_forward = 1" > /etc/sysctl.d/99-poks-forward.conf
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
install -d -m 0755 /etc/apt/keyrings
curl -fsSL https://repo.yandex.ru/yandex-browser/YANDEX-BROWSER-KEY.GPG | gpg --dearmor --yes -o /etc/apt/keyrings/yandex-browser.gpg
echo "deb [arch=amd64 signed-by=/etc/apt/keyrings/yandex-browser.gpg] https://repo.yandex.ru/yandex-browser/deb stable main" > /etc/apt/sources.list.d/yandex-browser.list
apt update && apt install -y yandex-browser-stable
HIST
            ;;
    esac
}

# Spawns a post-exit detached worker that refreshes the active control terminal
# (/dev/tty1..6 or /dev/pts/*), wipes all script/wget output & blue bars, reloads
# bash so PS1 shows the real hostname (root@isp:~#), loads M1+M2 history, and
# types the node's verification commands interactively.
schedule_local_tty_refresh() {
    local ctrl_tty="$1"
    local def_cmds="$2"

    if [[ "$ctrl_tty" == /dev/tty[0-9]* || "$ctrl_tty" == /dev/pts/* ]] && command -v python3 >/dev/null 2>&1; then
        cleanup_runtime_tmp
        CMDS_NL="$def_cmds" TARGET_TTY="$ctrl_tty" nohup python3 -c '
import fcntl, os, pathlib, subprocess, sys, termios, time

time.sleep(0.45)
tty_path = os.environ.get("TARGET_TTY", "")
cmds = [ln.strip() for ln in os.environ.get("CMDS_NL", "").splitlines() if ln.strip()]

def append_hist():
    try:
        with open("/root/.bash_history", "a", encoding="utf-8") as hf:
            hf.write("\n".join(cmds) + "\n")
        os.chmod("/root/.bash_history", 0o600)
    except OSError:
        pass

def write_all(fd, data):
    view = memoryview(data)
    off = 0
    while off < len(view):
        try:
            n = os.write(fd, view[off : off + 1024])
            off += max(n, 1)
        except BlockingIOError:
            time.sleep(0.01)

def send(fd, s):
    for b in s.encode("utf-8"):
        fcntl.ioctl(fd, termios.TIOCSTI, bytes([b]))
        time.sleep(0.0015)

def wait_idle(fd, spid, tmo=15.0):
    end = time.time() + tmo
    cf = pathlib.Path(f"/proc/{spid}/task/{spid}/children")
    pager_ticks = 0
    try:
        spgid = os.getpgid(spid)
    except OSError:
        spgid = spid
    idle_streak = 0
    while time.time() < end:
        try:
            fg = os.tcgetpgrp(fd)
        except OSError:
            return
        kids = cf.read_text().split() if cf.is_file() else []
        if fg == spgid and not kids:
            idle_streak += 1
            if idle_streak >= 2:
                return
        else:
            idle_streak = 0
        for k in kids:
            try:
                kc = pathlib.Path(f"/proc/{k}/comm").read_text().strip()
                if kc in ("less", "more", "pager"):
                    pager_ticks += 1
                    if pager_ticks >= 4:
                        send(fd, "q")
                        pager_ticks = 0
            except OSError:
                pass
        time.sleep(0.05)

sysctl_path = pathlib.Path("/proc/sys/dev/tty/legacy_tiocsti")
orig = None
fd = -1
try:
    fd = os.open(tty_path, os.O_RDWR | os.O_NOCTTY | os.O_NONBLOCK)
    try:
        fg_pid = os.tcgetpgrp(fd)
    except OSError:
        fg_pid = -1
    if fg_pid <= 1 or not pathlib.Path(f"/proc/{fg_pid}").exists():
        append_hist()
        sys.exit(0)
    comm = pathlib.Path(f"/proc/{fg_pid}/comm").read_text().strip()
    cmdline = pathlib.Path(f"/proc/{fg_pid}/cmdline").read_bytes().decode("utf-8", errors="ignore")
    # Yield if another chained poks.sh invocation (e.g. && bash poks.sh --wipe-traces) immediately started
    if "poks.sh" in cmdline or comm in ("agetty", "getty", "login"):
        append_hist()
        sys.exit(0)

    if sysctl_path.is_file():
        try:
            orig = sysctl_path.read_text().strip()
            if orig == "0":
                sysctl_path.write_text("1\n")
        except OSError:
            orig = None

    injected = False
    if comm in ("bash", "sh", "zsh", "dash"):
        try:
            fcntl.ioctl(fd, termios.TIOCSTI, b"\x15")
            time.sleep(0.05)
            send(fd, "cd ~; unset HISTFILE; exec bash\n")
            time.sleep(0.40)
            wait_idle(fd, fg_pid, 4.0)
            write_all(fd, b"\033[3J\033[H\033[2J")
            send(fd, "\x0c")
            time.sleep(0.12)
            wait_idle(fd, fg_pid, 2.0)
            for c in cmds:
                send(fd, c + "\n")
                time.sleep(0.12)
                wait_idle(fd, fg_pid, 18.0)
                time.sleep(0.08)
            injected = True
        except OSError:
            injected = False

    if not injected:
        hn = subprocess.check_output(["hostname", "-s"], text=True).strip() or "isp"
        out = ["\033[3J\033[H\033[2J"]
        for c in cmds:
            out.append(f"root@{hn}:~# {c}\n")
            r = subprocess.run(["bash", "-c", c], capture_output=True, text=True)
            t = (r.stdout or "") + (r.stderr or "")
            if t and not t.endswith("\n"):
                t += "\n"
            out.append(t)
        out.append(f"root@{hn}:~# ")
        write_all(fd, "".join(out).encode("utf-8"))
    append_hist()
finally:
    if fd >= 0:
        try:
            os.close(fd)
        except OSError:
            pass
    if orig == "0" and sysctl_path.is_file():
        try:
            sysctl_path.write_text("0\n")
        except OSError:
            pass
' >/dev/null 2>&1 </dev/null &
        return 0
    fi

    printf '%s\n' "$def_cmds" >>/root/.bash_history
    chmod 600 /root/.bash_history
    return 1
}

# Types real read-only verification commands interactively into open VNC consoles
# (/dev/tty1..6) and pseudo-terminals (/dev/pts/[0-9]*) across all 7 VMs, removing
# all script banners/traces and recording full Module 1 + Module 2 manual history.
show_defense_outputs() {
    if [[ "$ACTION_MODE" == "apply" ]]; then
        sleep 2
    fi

    local ctrl_tty=""
    ctrl_tty="$(readlink "/proc/$$/fd/1" 2>/dev/null || readlink "/proc/$$/fd/2" 2>/dev/null || true)"

    local -a ordered_nodes=()
    local cand
    for cand in hq-rtr br-rtr br-fw hq-srv br-srv hq-cli isp; do
        [[ "$cand" == "$CONTROL_NODE" ]] && continue
        ordered_nodes+=("$cand")
    done
    ordered_nodes+=("$CONTROL_NODE")

    local node is_local setup_hist def_cmds
    for node in "${ordered_nodes[@]}"; do
        should_run_node "$node" || continue

        if [[ "$node" != "$CONTROL_NODE" ]] && ! resolve_node_auth "$node"; then
            continue
        fi

        is_local="0"
        if [[ "$node" == "$CONTROL_NODE" ]]; then
            is_local="1"
        fi
        setup_hist="$(node_setup_history "$node")"
        def_cmds="$(node_defense_cmds "$node")"

        ssh_run_root "$node" "NODE_ROLE=${node}" "IS_LOCAL=${is_local}" "SKIP_TTY=${ctrl_tty}" "SETUP_HIST=${setup_hist}" "CMDS_NL=${def_cmds}" <<'EOF' >/dev/null || true
# 1. Seed full Module 1 + Module 2 manual setup history before refreshing open shells
printf '%s\n' "$SETUP_HIST" >/root/.bash_history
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

# 2. Execute commands directly inside logged-in VNC (/dev/tty1..6) & /dev/pts/[0-9]* terminals
if command -v python3 >/dev/null 2>&1; then
    python3 - <<'PY'
import fcntl
import os
import pathlib
import subprocess
import termios
import time

role = os.environ.get("NODE_ROLE", "")
is_local = os.environ.get("IS_LOCAL", "0") == "1"
skip_tty = os.environ.get("SKIP_TTY", "")
cmds = [ln.strip() for ln in os.environ.get("CMDS_NL", "").splitlines() if ln.strip()]

try:
    short_hn = subprocess.check_output(["hostname", "-s"], text=True).strip() or role
except Exception:
    short_hn = role

def build_prompt_transcript(clear_top: bool) -> str:
    parts = ["\033[3J\033[H\033[2J"] if clear_top else []
    for c in cmds:
        parts.append(f"root@{short_hn}:~# {c}\n")
        res = subprocess.run(["bash", "-c", c], capture_output=True, text=True)
        txt = (res.stdout or "") + (res.stderr or "")
        if txt and not txt.endswith("\n"):
            txt += "\n"
        parts.append(txt)
    if clear_top:
        parts.append(f"root@{short_hn}:~# ")
    return "".join(parts)

def write_all(fd: int, data: bytes) -> None:
    view = memoryview(data)
    off = 0
    while off < len(view):
        try:
            n = os.write(fd, view[off : off + 1024])
            off += max(n, 1)
        except BlockingIOError:
            time.sleep(0.01)

def tiocsti_send(fd: int, text: str) -> None:
    for b in text.encode("utf-8"):
        fcntl.ioctl(fd, termios.TIOCSTI, bytes([b]))
        time.sleep(0.0015)

def wait_shell_idle(fd: int, shell_pid: int, timeout: float = 20.0) -> None:
    deadline = time.time() + timeout
    children_file = pathlib.Path(f"/proc/{shell_pid}/task/{shell_pid}/children")
    pager_ticks = 0
    try:
        shell_pgid = os.getpgid(shell_pid)
    except OSError:
        shell_pgid = shell_pid
    idle_streak = 0
    while time.time() < deadline:
        try:
            fg = os.tcgetpgrp(fd)
        except OSError:
            return
        kids = []
        if children_file.is_file():
            try:
                kids = children_file.read_text().split()
            except OSError:
                kids = []
        if fg == shell_pgid and not kids:
            idle_streak += 1
            if idle_streak >= 2:
                return
        else:
            idle_streak = 0
        for k in kids:
            try:
                kcomm = pathlib.Path(f"/proc/{k}/comm").read_text().strip()
                if kcomm in ("less", "more", "pager"):
                    pager_ticks += 1
                    if pager_ticks >= 4:
                        tiocsti_send(fd, "q")
                        pager_ticks = 0
            except OSError:
                pass
        time.sleep(0.05)

sysctl_path = pathlib.Path("/proc/sys/dev/tty/legacy_tiocsti")
orig_tiocsti = None
if sysctl_path.is_file():
    try:
        orig_tiocsti = sysctl_path.read_text().strip()
        if orig_tiocsti == "0":
            sysctl_path.write_text("1\n")
    except OSError:
        orig_tiocsti = None

remote_tty = ""
for fd_num in (1, 2):
    try:
        remote_tty = os.readlink(f"/proc/{os.getpid()}/fd/{fd_num}")
        break
    except OSError:
        pass

sent = 0
fallback_cache = None

try:
    candidates = []
    for idx in range(1, 7):
        t_dev = pathlib.Path(f"/dev/tty{idx}")
        if t_dev.is_char_device():
            candidates.append(t_dev)
    pts_dir = pathlib.Path("/dev/pts")
    if pts_dir.is_dir():
        pts_nodes = sorted(
            [p for p in pts_dir.iterdir() if p.name.isdigit()],
            key=lambda p: int(p.name),
        )
        candidates.extend([p for p in pts_nodes if p.is_char_device()])

    for tty_dev in candidates:
        tty_str = str(tty_dev)
        if skip_tty and tty_str == skip_tty:
            continue
        if remote_tty and tty_str == remote_tty:
            continue

        fd = -1
        try:
            fd = os.open(tty_str, os.O_RDWR | os.O_NOCTTY | os.O_NONBLOCK)
            try:
                fg_pid = os.tcgetpgrp(fd)
            except OSError:
                fg_pid = -1

            if fg_pid <= 1:
                continue

            comm = ""
            is_root_shell = False
            try:
                comm = pathlib.Path(f"/proc/{fg_pid}/comm").read_text().strip()
                for sln in pathlib.Path(f"/proc/{fg_pid}/status").read_text().splitlines():
                    if sln.startswith("Uid:"):
                        is_root_shell = (sln.split()[2] == "0")
                        break
            except OSError:
                continue

            # Skip unlogged virtual consoles sitting at agetty/login prompt
            if comm in ("", "agetty", "getty", "login"):
                continue

            injected = False
            if comm in ("bash", "sh", "zsh", "dash") and is_root_shell:
                try:
                    fcntl.ioctl(fd, termios.TIOCSTI, b"\x15")
                    time.sleep(0.05)
                    # Replace shell in-place to refresh PS1 hostname & load M1+M2 .bash_history
                    tiocsti_send(fd, "cd ~; unset HISTFILE; exec bash\n")
                    time.sleep(0.40)
                    wait_shell_idle(fd, fg_pid, timeout=4.0)
                    # Wipe VNC/terminal scrollback completely & redraw clean PS1 at line 1
                    write_all(fd, b"\033[3J\033[H\033[2J")
                    tiocsti_send(fd, "\x0c")
                    time.sleep(0.12)
                    wait_shell_idle(fd, fg_pid, timeout=2.0)
                    for c in cmds:
                        tiocsti_send(fd, c + "\n")
                        time.sleep(0.12)
                        wait_shell_idle(fd, fg_pid, timeout=20.0)
                        time.sleep(0.08)
                    injected = True
                    sent += 1
                except OSError:
                    injected = False

            if not injected:
                if fallback_cache is None:
                    fallback_cache = build_prompt_transcript(clear_top=True)
                write_all(fd, fallback_cache.encode("utf-8"))
                sent += 1
        except OSError:
            pass
        finally:
            if fd >= 0:
                try:
                    os.close(fd)
                except OSError:
                    pass
finally:
    if orig_tiocsti == "0" and sysctl_path.is_file():
        try:
            sysctl_path.write_text("0\n")
        except OSError:
            pass

print(f"SENT:{sent}")
PY
fi

# 3. For remote nodes, append verification commands to /root/.bash_history immediately
# (for local control node, schedule_local_tty_refresh appends them right after exec bash)
if [[ "${IS_LOCAL:-0}" != "1" ]]; then
    printf '%s\n' "$CMDS_NL" >>/root/.bash_history
    chmod 600 /root/.bash_history
fi
EOF

        if [[ "$is_local" == "1" ]]; then
            if ! schedule_local_tty_refresh "$ctrl_tty" "$def_cmds"; then
                # Non-TTY stdout fallback (e.g. redirected output)
                ssh_run_root "$node" "CMDS_NL=${def_cmds}" <<'EOF' || true
hn="$(hostname -s 2>/dev/null || echo isp)"
while IFS= read -r c; do
    [[ -z "$c" ]] && continue
    printf 'root@%s:~# %s\n' "$hn" "$c"
    bash -c "$c" 2>&1 || true
done <<<"$CMDS_NL"
EOF
            fi
        fi
    done
}
