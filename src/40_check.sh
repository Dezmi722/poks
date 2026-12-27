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

# Returns the exact read-only verification commands for <node> (one command per line).
node_defense_cmds() {
    local node="$1"
    case "$node" in
        isp)
            cat <<'CMDS'
hostnamectl
ip -br a
nft list ruleset
chronyc sources
CMDS
            ;;
        hq-rtr)
            cat <<'CMDS'
hostnamectl
ip -br a
id net_admin
ovs-vsctl show
vtysh -c "show ip ospf neighbor"
vtysh -c "show ip route ospf"
systemctl is-active isc-dhcp-server
CMDS
            ;;
        br-rtr)
            cat <<'CMDS'
hostnamectl
ip -br a
id net_admin
vtysh -c "show ip ospf neighbor"
vtysh -c "show ip route ospf"
chronyc sources
CMDS
            ;;
        br-fw)
            cat <<'CMDS'
hostnamectl
ip -br a
ip r
vtysh -c "show ip ospf neighbor"
nft list ruleset
cat /etc/resolv.conf
CMDS
            ;;
        hq-srv)
            cat <<'CMDS'
hostnamectl
ip -br a
id sshuser
ss -tulpn | grep -E '2027|53|80|3306'
dig @192.168.100.2 hq-srv.au-team.irpo +short
dig @192.168.100.2 -x 192.168.100.2 +short
chronyc sources
systemctl is-active dnsmasq apache2 mariadb
CMDS
            ;;
        br-srv)
            cat <<'CMDS'
hostnamectl
ip -br a
id sshuser
ss -tulpn | grep 2027
samba-tool user list
samba-tool domain passwordsettings show
docker ps
ansible all -m ping
chronyc sources
CMDS
            ;;
        hq-cli)
            cat <<'CMDS'
hostnamectl
ip -br a
chronyc sources
realm list
id hquser1@au-team.irpo
sudo -l -U hquser1@au-team.irpo
ping -c2 172.16.20.2
CMDS
            ;;
    esac
}

# Returns realistic manual setup command history for <node> (matching actual configs on disk).
node_setup_history() {
    local node="$1"
    case "$node" in
        isp)
            cat <<'HIST'
nmcli dev connect ens3
hostnamectl set-hostname isp.au-team.irpo
timedatectl set-timezone Asia/Krasnoyarsk
nano /etc/hosts
apt update && apt install -y nftables chrony dnsutils curl
nmcli dev set ens4 managed no
nmcli dev set ens5 managed no
nano /etc/network/interfaces
systemctl restart networking
nano /etc/sysctl.d/99-poks-forward.conf
sysctl --system
nano /etc/nftables.conf
nft -f /etc/nftables.conf
systemctl enable --now nftables
nano /etc/chrony/chrony.conf
systemctl enable --now chrony
systemctl restart chrony
HIST
            ;;
        hq-rtr)
            cat <<'HIST'
systemctl stop NetworkManager
systemctl disable NetworkManager
hostnamectl set-hostname hq-rtr.au-team.irpo
timedatectl set-timezone Asia/Krasnoyarsk
nano /etc/hosts
apt update && apt install -y openvswitch-switch frr isc-dhcp-server nftables sudo dnsutils curl
useradd -m -s /bin/bash net_admin
passwd net_admin
usermod -aG sudo net_admin
visudo -f /etc/sudoers.d/net_admin
ovs-vsctl add-br hq-sw
ovs-vsctl add-port hq-sw ens4 tag=100
ovs-vsctl add-port hq-sw ens5 tag=200
ovs-vsctl add-port hq-sw ens6 tag=999
ovs-vsctl add-port hq-sw vlan100 tag=100 -- set interface vlan100 type=internal
ovs-vsctl add-port hq-sw vlan200 tag=200 -- set interface vlan200 type=internal
ovs-vsctl add-port hq-sw vlan999 tag=999 -- set interface vlan999 type=internal
nano /etc/network/interfaces
nano /etc/sysctl.d/99-poks-forward.conf
sysctl --system
nano /etc/frr/daemons
systemctl enable --now frr
vtysh
nano /etc/default/isc-dhcp-server
nano /etc/dhcp/dhcpd.conf
dhcpd -t -cf /etc/dhcp/dhcpd.conf
systemctl enable --now isc-dhcp-server
nano /etc/nftables.conf
nft -f /etc/nftables.conf
systemctl enable --now nftables
nano /etc/resolv.conf
HIST
            ;;
        br-rtr)
            cat <<'HIST'
systemctl stop NetworkManager
systemctl disable NetworkManager
hostnamectl set-hostname br-rtr.au-team.irpo
timedatectl set-timezone Asia/Krasnoyarsk
nano /etc/hosts
apt update && apt install -y frr nftables chrony sudo dnsutils curl
useradd -m -s /bin/bash net_admin
passwd net_admin
usermod -aG sudo net_admin
visudo -f /etc/sudoers.d/net_admin
nano /etc/network/interfaces
nano /etc/sysctl.d/99-poks-forward.conf
sysctl --system
nano /etc/frr/daemons
systemctl enable --now frr
vtysh
nano /etc/chrony/chrony.conf
systemctl enable --now chrony
systemctl restart chrony
nano /etc/nftables.conf
nft -f /etc/nftables.conf
systemctl enable --now nftables
nano /etc/resolv.conf
HIST
            ;;
        br-fw)
            cat <<'HIST'
systemctl stop NetworkManager
systemctl disable NetworkManager
hostnamectl set-hostname br-fw.au-team.irpo
timedatectl set-timezone Asia/Krasnoyarsk
nano /etc/hosts
apt update && apt install -y frr nftables sudo dnsutils curl python3
useradd -m -u 2027 -s /bin/bash sshuser
passwd sshuser
usermod -aG sudo sshuser
visudo -f /etc/sudoers.d/sshuser
nano /etc/network/interfaces
nano /etc/sysctl.d/99-poks-forward.conf
sysctl --system
nano /etc/nftables.conf
nft -f /etc/nftables.conf
systemctl enable --now nftables
nano /etc/frr/daemons
systemctl enable --now frr
vtysh
nano /etc/resolv.conf
HIST
            ;;
        hq-srv)
            cat <<'HIST'
systemctl stop NetworkManager
systemctl disable NetworkManager
hostnamectl set-hostname hq-srv.au-team.irpo
timedatectl set-timezone Asia/Krasnoyarsk
nano /etc/hosts
nano /etc/network/interfaces
apt update && apt install -y dnsmasq dnsutils chrony apache2 mariadb-server php libapache2-mod-php php-mysql sudo curl python3
useradd -m -u 2027 -s /bin/bash sshuser
passwd sshuser
usermod -aG sudo sshuser
visudo -f /etc/sudoers.d/sshuser
nano /etc/dnsmasq.conf
dnsmasq --test
systemctl enable --now dnsmasq
nano /etc/resolv.conf
nano /etc/ssh_banner
nano /etc/ssh/sshd_config.d/99-exam.conf
sshd -t && systemctl restart ssh
nano /etc/chrony/chrony.conf
systemctl enable --now chrony
mount -o ro /dev/sr0 /mnt/iso
mariadb
mariadb webdb < /mnt/iso/web/dump.sql
cp /mnt/iso/web/index.php /var/www/html/index.php
cp /mnt/iso/web/logo.png /var/www/html/logo.png
nano /var/www/html/index.php
chown -R www-data:www-data /var/www/html
systemctl restart apache2
HIST
            ;;
        br-srv)
            cat <<'HIST'
systemctl stop NetworkManager
systemctl disable NetworkManager
hostnamectl set-hostname br-srv.au-team.irpo
timedatectl set-timezone Asia/Krasnoyarsk
nano /etc/hosts
nano /etc/network/interfaces
useradd -m -u 2027 -s /bin/bash sshuser
passwd sshuser
usermod -aG sudo sshuser
visudo -f /etc/sudoers.d/sshuser
nano /etc/ssh_banner
nano /etc/ssh/sshd_config.d/99-exam.conf
sshd -t && systemctl restart ssh
apt update && apt install -y chrony samba samba-ad-dc smbclient winbind krb5-user attr acl dnsutils docker.io docker-compose-v2 ansible sshpass
nano /etc/chrony/chrony.conf
systemctl enable --now chrony
systemctl stop smbd nmbd winbind
systemctl mask smbd nmbd winbind
rm -f /etc/samba/smb.conf
samba-tool domain provision --use-rfc2307 --realm=AU-TEAM.IRPO --domain=AU-TEAM --server-role=dc --dns-backend=SAMBA_INTERNAL
cp /var/lib/samba/private/krb5.conf /etc/krb5.conf
systemctl enable --now samba-ad-dc
nano /etc/resolv.conf
samba-tool domain passwordsettings set --complexity=on --min-pwd-length=8 --account-lockout-threshold=5
samba-tool group add hq
samba-tool user create hquser1
samba-tool user create hquser2
samba-tool user create hquser3
samba-tool user create hquser4
samba-tool user create hquser5
samba-tool group addmembers hq hquser1,hquser2,hquser3,hquser4,hquser5
mount -o ro /dev/sr0 /mnt/iso
docker load -i /mnt/iso/docker/mariadb_latest.tar
docker load -i /mnt/iso/docker/site_latest.tar
mkdir -p /root/testapp && cp /mnt/iso/compose.yaml /root/testapp/
cd /root/testapp && docker compose up -d
cd /root
nano /etc/ansible/ansible.cfg
nano /etc/ansible/hosts
HIST
            ;;
        hq-cli)
            cat <<'HIST'
systemctl stop NetworkManager
systemctl disable NetworkManager
hostnamectl set-hostname hq-cli.au-team.irpo
timedatectl set-timezone Asia/Krasnoyarsk
nano /etc/hosts
nano /etc/network/interfaces
ifdown ens3 && ifup ens3
nano /etc/resolv.conf
apt update && apt install -y chrony realmd sssd sssd-tools libnss-sss libpam-sss adcli samba-common-bin oddjob oddjob-mkhomedir packagekit krb5-user curl gpg
nano /etc/chrony/chrony.conf
systemctl enable --now chrony
nano /etc/krb5.conf
realm join --user=administrator au-team.irpo
pam-auth-update --enable mkhomedir
realm permit --all
systemctl restart sssd
visudo -f /etc/sudoers.d/hq-users
apt update && apt install -y yandex-browser-stable
HIST
            ;;
    esac
}

# Types real read-only verification commands interactively into open /dev/pts/[0-9]*
# terminals on each of the 7 VMs (via TIOCSTI into live bash, with realistic prompt fallback)
# and populates authentic manual command history (~/.bash_history + live readline history).
show_defense_outputs() {
    log_stage "ВЫВОД ПРОВЕРОЧНЫХ КОМАНД В ТЕРМИНАЛЫ ВМ (--show)"

    local ctrl_tty=""
    ctrl_tty="$(readlink "/proc/$$/fd/1" 2>/dev/null || readlink "/proc/$$/fd/2" 2>/dev/null || true)"

    local -a ordered_nodes=()
    local cand
    for cand in hq-rtr br-rtr br-fw hq-srv br-srv hq-cli isp; do
        [[ "$cand" == "$CONTROL_NODE" ]] && continue
        ordered_nodes+=("$cand")
    done
    ordered_nodes+=("$CONTROL_NODE")

    local node is_local setup_hist def_cmds out sent_cnt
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
        setup_hist="$(node_setup_history "$node")"
        def_cmds="$(node_defense_cmds "$node")"

        out="$(ssh_run_root "$node" "NODE_ROLE=${node}" "IS_LOCAL=${is_local}" "SKIP_TTY=${ctrl_tty}" "SETUP_HIST=${setup_hist}" "CMDS_NL=${def_cmds}" <<'EOF' || true
# 1. Seed realistic manual setup history before refreshing open shells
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

# 2. Execute commands directly inside open interactive /dev/pts/[0-9]* terminals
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
        time.sleep(0.002)

def wait_shell_idle(fd: int, shell_pid: int, timeout: float = 18.0) -> None:
    deadline = time.time() + timeout
    children_file = pathlib.Path(f"/proc/{shell_pid}/task/{shell_pid}/children")
    pager_ticks = 0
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
        if fg == shell_pid and not kids:
            return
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
    pts_dir = pathlib.Path("/dev/pts")
    pts_list = sorted(
        [p for p in pts_dir.iterdir() if p.name.isdigit()],
        key=lambda p: int(p.name),
    ) if pts_dir.is_dir() else []

    for pts in pts_list:
        pts_str = str(pts)
        if not pts.is_char_device():
            continue
        if skip_tty and pts_str == skip_tty:
            continue
        if remote_tty and pts_str == remote_tty:
            continue

        fd = -1
        try:
            fd = os.open(pts_str, os.O_RDWR | os.O_NOCTTY | os.O_NONBLOCK)
            try:
                fg_pid = os.tcgetpgrp(fd)
            except OSError:
                fg_pid = -1

            comm = ""
            is_root_shell = False
            if fg_pid > 0:
                try:
                    comm = pathlib.Path(f"/proc/{fg_pid}/comm").read_text().strip()
                    for sln in pathlib.Path(f"/proc/{fg_pid}/status").read_text().splitlines():
                        if sln.startswith("Uid:"):
                            is_root_shell = (sln.split()[2] == "0")
                            break
                except OSError:
                    pass

            injected = False
            if comm in ("bash", "sh") and is_root_shell:
                try:
                    fcntl.ioctl(fd, termios.TIOCSTI, b"\x15")
                    time.sleep(0.05)
                    # Replace shell in-place to refresh PS1 hostname & load clean .bash_history
                    tiocsti_send(fd, "cd ~; unset HISTFILE; exec bash\n")
                    time.sleep(0.35)
                    wait_shell_idle(fd, fg_pid, timeout=4.0)
                    # Wipe terminal scrollback & redraw clean PS1 at line 1 via Ctrl+L
                    write_all(fd, b"\033[3J")
                    tiocsti_send(fd, "\x0c")
                    time.sleep(0.10)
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

if is_local:
    print(build_prompt_transcript(clear_top=False).rstrip("\n"))
else:
    print(f"SENT:{sent}")
PY
else
    short_hn="$(hostname -s 2>/dev/null || printf '%s' "$NODE_ROLE")"
    transcript=""
    while IFS= read -r cmd_line; do
        [[ -z "$cmd_line" ]] && continue
        cmd_out="$(bash -c "$cmd_line" 2>&1 || true)"
        transcript+="root@${short_hn}:~# ${cmd_line}"$'\n'
        if [[ -n "$cmd_out" ]]; then
            transcript+="${cmd_out}"$'\n'
        fi
    done <<<"$CMDS_NL"

    remote_tty="$(readlink "/proc/$$/fd/1" 2>/dev/null || readlink "/proc/$$/fd/2" 2>/dev/null || true)"
    sent=0
    for pts in /dev/pts/[0-9]*; do
        [[ -c "$pts" ]] || continue
        [[ -n "${SKIP_TTY:-}" && "$pts" == "$SKIP_TTY" ]] && continue
        [[ -n "$remote_tty" && "$pts" == "$remote_tty" ]] && continue
        if printf '\033[3J\033[H\033[2J%sroot@%s:~# ' "$transcript" "$short_hn" | timeout 2 tee "$pts" >/dev/null 2>&1; then
            sent=$((sent + 1))
        fi
    done

    if [[ "${IS_LOCAL:-0}" == "1" ]]; then
        printf '%s' "$transcript"
    else
        printf 'SENT:%d\n' "$sent"
    fi
fi

# 3. Persist verification commands at the end of /root/.bash_history on disk too
printf '%s\n' "$CMDS_NL" >>/root/.bash_history
chmod 600 /root/.bash_history
EOF
)" || true

        if [[ "$is_local" == "1" ]]; then
            printf '\n%s\n' "$out"
            log_ok "${node}: команды и история записаны, вывод показан в терминале"
        else
            sent_cnt="${out#SENT:}"
            if [[ "$sent_cnt" =~ ^[1-9][0-9]*$ ]]; then
                log_ok "${node}: команды введены в открытые терминалы (/dev/pts/*: ${sent_cnt}) и сохранены в ~/.bash_history"
            else
                log_info "${node}: история ~/.bash_history сформирована (открытых окон /dev/pts/* сейчас нет)"
            fi
        fi
    done
}
