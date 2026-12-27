# shellcheck shell=bash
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
rm -f /etc/sudoers.d/hq-users /etc/sudoers.d/sshuser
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

run_wipe_traces() {
    # Clean temporary traces on all 6 remote VMs WITHOUT clearing their terminal scrollback
    local node setup_hist def_cmds full_ctrl_cmds
    for node in hq-rtr br-rtr br-fw hq-srv br-srv hq-cli isp; do
        [[ "$node" == "$CONTROL_NODE" ]] && continue
        if resolve_node_auth "$node"; then
            tty_run_node --allow-fail --timeout 30 "$node" <<<"" || true
            setup_hist="$(node_setup_history "$node")"
            def_cmds="$(node_defense_cmds "$node")"
            ssh_run_root "$node" "SETUP_HIST=${setup_hist}" "CMDS_NL=${def_cmds}" <<'EOF'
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

if [[ -s /root/.bash_history ]]; then
    sed -i '/poks/Id; /clck\.ru/Id' /root/.bash_history 2>/dev/null || true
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
EOF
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
    schedule_local_tty_refresh "$ctrl_tty" "$full_ctrl_cmds" || true
}
