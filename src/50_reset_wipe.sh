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
if [[ -f /etc/chrony/chrony.conf.poks.bak ]]; then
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
umount /mnt/poks_iso 2>/dev/null || true
rmdir /mnt/poks_iso 2>/dev/null || true
hostnamectl set-hostname isp
EOF
    fi

    log_ok "Откат --reset завершён: все 7 ВМ возвращены в чистый bootstrap (готовы к новому прогону poks.sh)"
}

run_wipe_traces() {
    log_stage "ЭКЗАМЕНАЦИОННАЯ УБОРКА СЛЕДОВ (--wipe-traces) БЕЗ ЗАТРАГИВАНИЯ СЕРВИСОВ"

    local node setup_hist def_cmds
    for node in hq-srv br-srv hq-cli br-fw hq-rtr br-rtr isp; do
        [[ "$node" == "$CONTROL_NODE" ]] && continue
        if resolve_node_auth "$node"; then
            log_info "Очистка следов и формирование ручной истории на ${node}..."
            setup_hist="$(node_setup_history "$node")"
            def_cmds="$(node_defense_cmds "$node")"
            ssh_run_root "$node" "SETUP_HIST=${setup_hist}" "CMDS_NL=${def_cmds}" <<'EOF'
rm -rf /tmp/.poks_* /tmp/poks* /var/tmp/poks* /var/log/poks* \
       /root/poks.sh /root/Additional_web /root/Additional_docker \
       /etc/chrony/chrony.conf.poks.bak
rm -f /home/*/poks.sh /root/.wget-hsts /home/*/.wget-hsts /root/.lesshst /home/*/.lesshst

if mountpoint -q /mnt/poks_iso 2>/dev/null; then
    umount /mnt/poks_iso 2>/dev/null || true
fi
rmdir /mnt/poks_iso 2>/dev/null || true

# Remove temporary bootstrap root-SSH override while keeping sshd running cleanly
if [[ -f /etc/ssh/sshd_config.d/00-bootstrap.conf ]]; then
    rm -f /etc/ssh/sshd_config.d/00-bootstrap.conf
    if sshd -t 2>/dev/null; then
        systemctl reload ssh >/dev/null 2>&1 || true
    fi
fi

rm -f /root/.ssh/known_hosts /home/*/.ssh/known_hosts

{
    printf '%s\n' "$SETUP_HIST"
    printf '%s\n' "$CMDS_NL"
} >/root/.bash_history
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
        else
            log_warn "Узел ${node} недоступен по SSH — пропущен при уборке следов"
        fi
    done

    log_info "Финальная очистка управляющего узла (${CONTROL_NODE}) и самоудаление скрипта..."
    umount /mnt/poks_iso 2>/dev/null || true
    rmdir /mnt/poks_iso 2>/dev/null || true
    rm -rf /tmp/.poks_* /tmp/poks* /var/tmp/poks* /var/log/poks* \
           /root/Additional_web /root/Additional_docker \
           /etc/chrony/chrony.conf.poks.bak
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

    setup_hist="$(node_setup_history "$CONTROL_NODE")"
    def_cmds="$(node_defense_cmds "$CONTROL_NODE")"
    printf '%s\n' "$setup_hist" >/root/.bash_history
    chmod 600 /root/.bash_history

    local ctrl_tty=""
    ctrl_tty="$(readlink "/proc/$$/fd/1" 2>/dev/null || readlink "/proc/$$/fd/2" 2>/dev/null || true)"

    if [[ "$ctrl_tty" == /dev/pts/* || "$ctrl_tty" == /dev/tty[0-9]* ]] && command -v python3 >/dev/null 2>&1; then
        cleanup_runtime_tmp
        CMDS_NL="$def_cmds" TARGET_TTY="$ctrl_tty" PARENT_PID="$PPID" nohup python3 -c '
import fcntl, os, pathlib, subprocess, sys, termios, time

time.sleep(0.35)
tty_path = os.environ.get("TARGET_TTY", "")
ppid = int(os.environ.get("PARENT_PID", "0") or "0")
cmds = [ln.strip() for ln in os.environ.get("CMDS_NL", "").splitlines() if ln.strip()]

if ppid <= 1 or not pathlib.Path(f"/proc/{ppid}").exists():
    with open("/root/.bash_history", "a", encoding="utf-8") as hf:
        hf.write("\n".join(cmds) + "\n")
    sys.exit(0)

sysctl_path = pathlib.Path("/proc/sys/dev/tty/legacy_tiocsti")
orig = None
if sysctl_path.is_file():
    try:
        orig = sysctl_path.read_text().strip()
        if orig == "0":
            sysctl_path.write_text("1\n")
    except OSError:
        orig = None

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
        time.sleep(0.002)

def wait_idle(fd, spid, tmo=10.0):
    end = time.time() + tmo
    cf = pathlib.Path(f"/proc/{spid}/task/{spid}/children")
    while time.time() < end:
        try:
            fg = os.tcgetpgrp(fd)
        except OSError:
            return
        kids = cf.read_text().split() if cf.is_file() else []
        if fg == spid and not kids:
            return
        time.sleep(0.05)

fd = -1
try:
    fd = os.open(tty_path, os.O_RDWR | os.O_NOCTTY | os.O_NONBLOCK)
    try:
        fcntl.ioctl(fd, termios.TIOCSTI, b"\x15")
        time.sleep(0.05)
        send(fd, "cd ~; unset HISTFILE; exec bash\n")
        time.sleep(0.35)
        wait_idle(fd, ppid, 4.0)
        write_all(fd, b"\033[3J")
        send(fd, "\x0c")
        time.sleep(0.10)
        wait_idle(fd, ppid, 2.0)
        for c in cmds:
            send(fd, c + "\n")
            time.sleep(0.12)
            wait_idle(fd, ppid, 15.0)
            time.sleep(0.08)
    except OSError:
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
    with open("/root/.bash_history", "a", encoding="utf-8") as hf:
        hf.write("\n".join(cmds) + "\n")
' >/dev/null 2>&1 </dev/null &
        exit 0
    fi

    printf '%s\n' "$def_cmds" >>/root/.bash_history
    chmod 600 /root/.bash_history

    log_ok "Все следы скрипта удалены на 7 ВМ, история ручной настройки сформирована."
}
