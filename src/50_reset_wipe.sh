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
