# shellcheck shell=bash
# ==============================================================================
# 20_mod1.sh — Модуль 1: Развёртывание виртуальной сетевой инфраструктуры (27 б.)
# ==============================================================================

mod1_configure_isp() {
    log_stage "[М1 | 1/7] Настройка ISP (hostname, TZ, IP, ip_forward, nftables NAT)"
    ssh_run_root isp "TZ_NAME=${POKS_TZ}" <<'EOF'
sed -i '/cdrom:/s/^/#/' /etc/apt/sources.list 2>/dev/null || true
hostnamectl set-hostname isp.au-team.irpo
timedatectl set-timezone "$TZ_NAME"

cat >/etc/hosts <<'HOSTS'
127.0.0.1       localhost
172.16.1.1      isp.au-team.irpo isp
::1             localhost ip6-localhost ip6-loopback
HOSTS

apt-get update -qq
DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
    -o Dpkg::Options::="--force-confdef" \
    -o Dpkg::Options::="--force-confold" \
    nftables openssh-server sshpass curl wget dnsutils python3

if command -v nmcli >/dev/null 2>&1; then
    nmcli dev set ens4 managed no 2>/dev/null || true
    nmcli dev set ens5 managed no 2>/dev/null || true
fi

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

ip link set ens4 up
ip link set ens5 up
ip addr flush dev ens4
ip addr flush dev ens5
ip addr add 172.16.1.1/28 dev ens4
ip addr add 172.16.2.1/28 dev ens5

cat >/etc/sysctl.d/99-poks-forward.conf <<'SYS'
net.ipv4.ip_forward = 1
SYS
sysctl --system >/dev/null

cat >/etc/nftables.conf <<'NFT'
#!/usr/sbin/nft -f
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
systemctl enable --now nftables >/dev/null 2>&1 || true
EOF
    log_ok "ISP настроен (172.16.1.1/28, 172.16.2.1/28, PAT на ens3)"
}

discover_hq_cli_mac() {
    log_info "Автоматическое определение MAC-адреса HQ-CLI (ens3) для DHCP-резервации..."
    if resolve_node_auth hq-cli; then
        HQCLI_MAC="$(ssh_run_root hq-cli <<'EOF'
tr -d '[:space:]' </sys/class/net/ens3/address
EOF
)"
    fi

    # Fallback: read ARP neighbor table on HQ-RTR after pinging 192.168.200.2..14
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

    # Phase A: packages, sysctl, net_admin, nftables, DHCP & FRR configs (before OVS port move)
    ssh_run_root hq-rtr "TZ_NAME=${POKS_TZ}" "EXAM_PASS=${EXAM_PASS}" "CLI_MAC=${HQCLI_MAC}" <<'EOF'
sed -i '/cdrom:/s/^/#/' /etc/apt/sources.list 2>/dev/null || true
hostnamectl set-hostname hq-rtr.au-team.irpo
timedatectl set-timezone "$TZ_NAME"

cat >/etc/hosts <<'HOSTS'
127.0.0.1       localhost
192.168.100.1   hq-rtr.au-team.irpo hq-rtr
::1             localhost ip6-localhost ip6-loopback
HOSTS

if ! grep -q '^nameserver ' /etc/resolv.conf 2>/dev/null; then
    printf 'nameserver 8.8.8.8\n' >/etc/resolv.conf
fi

apt-get update -qq
DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
    -o Dpkg::Options::="--force-confdef" \
    -o Dpkg::Options::="--force-confold" \
    openvswitch-switch frr isc-dhcp-server nftables sudo openssh-server dnsutils curl python3

# User net_admin (NOPASSWD sudo)
if ! id -u net_admin >/dev/null 2>&1; then
    useradd -m -s /bin/bash net_admin
fi
printf 'net_admin:%s\n' "$EXAM_PASS" | chpasswd
usermod -aG sudo net_admin
printf 'net_admin ALL=(ALL:ALL) NOPASSWD: ALL\n' >/etc/sudoers.d/net_admin
chmod 0440 /etc/sudoers.d/net_admin

cat >/etc/sysctl.d/99-poks-forward.conf <<'SYS'
net.ipv4.ip_forward = 1
SYS
sysctl --system >/dev/null

# PAT on ens3 (DNAT rules are added cleanly in Module 2)
cat >/etc/nftables.conf <<'NFT'
#!/usr/sbin/nft -f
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
systemctl enable --now nftables >/dev/null 2>&1 || true

# Prepare ISC DHCP config for vlan200 (.1 excluded, range .3..14, HQ-CLI fixed .2)
cat >/etc/default/isc-dhcp-server <<'DHCPDEF'
INTERFACESv4="vlan200"
INTERFACESv6=""
DHCPDEF

cat >/etc/dhcp/dhcpd.conf <<DHCPCONF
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
    hardware ethernet ${CLI_MAC};
    fixed-address 192.168.200.2;
}
DHCPCONF
dhcpd -t -cf /etc/dhcp/dhcpd.conf
EOF

    # Phase B: Atomic detached OVS bridge + VLAN SVIs + GRE tun1 + FRR OSPF + DHCP start
    log_info "Атомарное переключение HQ-RTR на OVS (hq-sw: vlan100/200/999) + GRE tun1..."
    ssh_run_detached hq-rtr "ovs_cutover" 90 <<'EOF'
systemctl enable --now openvswitch-switch

if command -v nmcli >/dev/null 2>&1; then
    for dev in ens3 ens4 ens5 ens6 vlan100 vlan200 vlan999 hq-sw tun1; do
        nmcli dev set "$dev" managed no 2>/dev/null || true
    done
    while IFS=: read -r uuid dev; do
        if [[ "$dev" =~ ^ens[3-6]$ ]]; then
            nmcli con delete "$uuid" 2>/dev/null || true
        fi
    done < <(nmcli -t -f UUID,DEVICE con show 2>/dev/null || true)
fi

ovs-vsctl --may-exist add-br hq-sw
ovs-vsctl --may-exist add-port hq-sw ens4 tag=100 -- set port ens4 tag=100
ovs-vsctl --may-exist add-port hq-sw ens5 tag=200 -- set port ens5 tag=200
if ip link show ens6 >/dev/null 2>&1; then
    ovs-vsctl --may-exist add-port hq-sw ens6 tag=999 -- set port ens6 tag=999
fi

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

# Eliminate duplicate IP bug on physical OVS ports without rebooting
for p in ens4 ens5 ens6; do
    if ip link show "$p" >/dev/null 2>&1; then
        ip addr flush dev "$p" 2>/dev/null || true
        ip link set "$p" up 2>/dev/null || true
    fi
done
ip link set hq-sw up

ip link set ens3 up
ip addr flush dev ens3
ip addr add 172.16.1.2/28 dev ens3
ip route replace default via 172.16.1.1 dev ens3

for v in "vlan100:192.168.100.1/27" "vlan200:192.168.200.1/28" "vlan999:192.168.99.1/29"; do
    vif="${v%%:*}"
    vip="${v#*:}"
    ip link set "$vif" up
    ip addr flush dev "$vif"
    ip addr add "$vip" dev "$vif"
done

ip tunnel del tun1 2>/dev/null || true
ip tunnel add tun1 mode gre local 172.16.1.2 remote 172.16.2.2 ttl 64
ip addr add 10.10.10.1/30 dev tun1
ip link set tun1 up

nft -f /etc/nftables.conf

sed -i 's/^ospfd=no/ospfd=yes/' /etc/frr/daemons
systemctl enable --now frr
systemctl restart frr
sleep 2

vtysh -c "conf t" -c "no router ospf" -c "exit" >/dev/null 2>&1 || true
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
    -c "write memory" >/dev/null

rm -f /var/lib/dhcp/dhcpd.leases~
touch /var/lib/dhcp/dhcpd.leases
systemctl reset-failed isc-dhcp-server >/dev/null 2>&1 || true
systemctl enable --now isc-dhcp-server
systemctl restart isc-dhcp-server
EOF
    log_ok "HQ-RTR настроен (OVS hq-sw, VLAN 100/200/999, GRE tun1, FRR OSPF MD5, DHCP)"
}

mod1_configure_br_rtr() {
    log_stage "[М1 | 3/7] Настройка BR-RTR (net_admin, IP, PAT на ens3, GRE tun1, FRR OSPF MD5)"
    ssh_run_root br-rtr "TZ_NAME=${POKS_TZ}" "EXAM_PASS=${EXAM_PASS}" <<'EOF'
sed -i '/cdrom:/s/^/#/' /etc/apt/sources.list 2>/dev/null || true
hostnamectl set-hostname br-rtr.au-team.irpo
timedatectl set-timezone "$TZ_NAME"

cat >/etc/hosts <<'HOSTS'
127.0.0.1       localhost
172.16.10.1     br-rtr.au-team.irpo br-rtr
::1             localhost ip6-localhost ip6-loopback
HOSTS

if ! grep -q '^nameserver ' /etc/resolv.conf 2>/dev/null; then
    printf 'nameserver 8.8.8.8\n' >/etc/resolv.conf
fi

apt-get update -qq
DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
    -o Dpkg::Options::="--force-confdef" \
    -o Dpkg::Options::="--force-confold" \
    frr nftables sudo openssh-server dnsutils curl python3

if ! id -u net_admin >/dev/null 2>&1; then
    useradd -m -s /bin/bash net_admin
fi
printf 'net_admin:%s\n' "$EXAM_PASS" | chpasswd
usermod -aG sudo net_admin
printf 'net_admin ALL=(ALL:ALL) NOPASSWD: ALL\n' >/etc/sudoers.d/net_admin
chmod 0440 /etc/sudoers.d/net_admin

if command -v nmcli >/dev/null 2>&1; then
    for dev in ens3 ens4 tun1; do
        nmcli dev set "$dev" managed no 2>/dev/null || true
    done
    while IFS=: read -r uuid dev; do
        if [[ "$dev" =~ ^ens[34]$ ]]; then
            nmcli con delete "$uuid" 2>/dev/null || true
        fi
    done < <(nmcli -t -f UUID,DEVICE con show 2>/dev/null || true)
fi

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

ip link set ens3 up
ip addr flush dev ens3
ip addr add 172.16.2.2/28 dev ens3
ip route replace default via 172.16.2.1 dev ens3

ip link set ens4 up
ip addr flush dev ens4
ip addr add 172.16.10.1/30 dev ens4
# Keep temporary route to 172.16.20.0/28 until BR-FW OSPF adjacency comes up
ip route replace 172.16.20.0/28 via 172.16.10.2 dev ens4 2>/dev/null || true

ip tunnel del tun1 2>/dev/null || true
ip tunnel add tun1 mode gre local 172.16.2.2 remote 172.16.1.2 ttl 64
ip addr add 10.10.10.2/30 dev tun1
ip link set tun1 up

cat >/etc/sysctl.d/99-poks-forward.conf <<'SYS'
net.ipv4.ip_forward = 1
SYS
sysctl --system >/dev/null

cat >/etc/nftables.conf <<'NFT'
#!/usr/sbin/nft -f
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
systemctl enable --now nftables >/dev/null 2>&1 || true

sed -i 's/^ospfd=no/ospfd=yes/' /etc/frr/daemons
systemctl enable --now frr
systemctl restart frr
sleep 2

vtysh -c "conf t" -c "no router ospf" -c "exit" >/dev/null 2>&1 || true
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
    -c "write memory" >/dev/null
EOF
    log_ok "BR-RTR настроен (GRE tun1 10.10.10.2/30, FRR OSPF MD5)"
}

mod1_configure_br_fw() {
    log_stage "[М1 | 4/7] Настройка BR-FW (чистая маршрутизация без NAT, sshuser UID 2027, FRR OSPF MD5)"
    ssh_run_root br-fw "TZ_NAME=${POKS_TZ}" "EXAM_PASS=${EXAM_PASS}" <<'EOF'
sed -i '/cdrom:/s/^/#/' /etc/apt/sources.list 2>/dev/null || true
hostnamectl set-hostname br-fw.au-team.irpo
timedatectl set-timezone "$TZ_NAME"

cat >/etc/hosts <<'HOSTS'
127.0.0.1       localhost
172.16.20.1     br-fw.au-team.irpo br-fw
::1             localhost ip6-localhost ip6-loopback
HOSTS

if ! grep -q '^nameserver ' /etc/resolv.conf 2>/dev/null; then
    printf 'nameserver 8.8.8.8\n' >/etc/resolv.conf
fi

apt-get update -qq
DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
    -o Dpkg::Options::="--force-confdef" \
    -o Dpkg::Options::="--force-confold" \
    frr nftables sudo openssh-server dnsutils curl python3

# User sshuser (UID 2027) required for Ansible management from BR-SRV
if ! id -u sshuser >/dev/null 2>&1; then
    useradd -m -u 2027 -s /bin/bash sshuser || useradd -m -s /bin/bash sshuser
fi
printf 'sshuser:%s\n' "$EXAM_PASS" | chpasswd
usermod -aG sudo sshuser
printf 'sshuser ALL=(ALL:ALL) NOPASSWD: ALL\n' >/etc/sudoers.d/sshuser
chmod 0440 /etc/sudoers.d/sshuser

if command -v nmcli >/dev/null 2>&1; then
    for dev in ens3 ens4; do
        nmcli dev set "$dev" managed no 2>/dev/null || true
    done
    while IFS=: read -r uuid dev; do
        if [[ "$dev" =~ ^ens[34]$ ]]; then
            nmcli con delete "$uuid" 2>/dev/null || true
        fi
    done < <(nmcli -t -f UUID,DEVICE con show 2>/dev/null || true)
fi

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

ip link set ens3 up
ip addr flush dev ens3
ip addr add 172.16.10.2/30 dev ens3
ip route replace default via 172.16.10.1 dev ens3

ip link set ens4 up
ip addr flush dev ens4
ip addr add 172.16.20.1/28 dev ens4

cat >/etc/sysctl.d/99-poks-forward.conf <<'SYS'
net.ipv4.ip_forward = 1
SYS
sysctl --system >/dev/null

# IMPORTANT: NO masquerade on BR-FW so inter-office OSPF traffic keeps real client IPs
cat >/etc/nftables.conf <<'NFT'
#!/usr/sbin/nft -f
flush ruleset

table inet filter {
    chain input   { type filter hook input priority filter; policy accept; }
    chain forward { type filter hook forward priority filter; policy accept; }
    chain output  { type filter hook output priority filter; policy accept; }
}
NFT
nft -f /etc/nftables.conf
systemctl enable --now nftables >/dev/null 2>&1 || true

sed -i 's/^ospfd=no/ospfd=yes/' /etc/frr/daemons
systemctl enable --now frr
systemctl restart frr
sleep 2

vtysh -c "conf t" -c "no router ospf" -c "exit" >/dev/null 2>&1 || true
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
    -c "write memory" >/dev/null
EOF

    # Remove temporary bootstrap static route on BR-RTR so OSPF owns 172.16.20.0/28 cleanly
    if resolve_node_auth br-rtr; then
        ssh_run_root br-rtr <<'EOF' || true
ip route del 172.16.20.0/28 via 172.16.10.2 dev ens4 2>/dev/null || true
EOF
    fi
    log_ok "BR-FW настроен (OSPF Full с BR-RTR, чистая маршрутизация без лишнего NAT)"
}

mod1_configure_hq_srv() {
    log_stage "[М1 | 5/7] Настройка HQ-SRV (sshuser UID 2027, DNS dnsmasq Таблица 1 + AD-подзоны, SSH :2027)"
    ssh_run_root hq-srv \
        "TZ_NAME=${POKS_TZ}" \
        "EXAM_PASS=${EXAM_PASS}" \
        "SSH_PORT=${SSH_HARDENED_PORT}" \
        "BANNER_TXT=${SSH_BANNER_TEXT}" <<'EOF'
sed -i '/cdrom:/s/^/#/' /etc/apt/sources.list 2>/dev/null || true
hostnamectl set-hostname hq-srv.au-team.irpo
timedatectl set-timezone "$TZ_NAME"

cat >/etc/hosts <<'HOSTS'
127.0.0.1       localhost
192.168.100.2   hq-srv.au-team.irpo hq-srv
::1             localhost ip6-localhost ip6-loopback
HOSTS

printf 'nameserver 8.8.8.8\n' >/etc/resolv.conf

if command -v nmcli >/dev/null 2>&1; then
    nmcli dev set ens3 managed no 2>/dev/null || true
    while IFS=: read -r uuid dev; do
        [[ "$dev" == "ens3" ]] && nmcli con delete "$uuid" 2>/dev/null || true
    done < <(nmcli -t -f UUID,DEVICE con show 2>/dev/null || true)
fi

cat >/etc/network/interfaces <<'NET'
source /etc/network/interfaces.d/*

auto lo
iface lo inet loopback

auto ens3
iface ens3 inet static
    address 192.168.100.2/27
    gateway 192.168.100.1
NET

ip link set ens3 up
ip addr flush dev ens3
ip addr add 192.168.100.2/27 dev ens3
ip route replace default via 192.168.100.1 dev ens3

apt-get update -qq
DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
    -o Dpkg::Options::="--force-confdef" \
    -o Dpkg::Options::="--force-confold" \
    dnsmasq dnsutils sudo openssh-server curl python3

# User sshuser with UID 2027 and passwordless sudo
if id -u sshuser >/dev/null 2>&1; then
    curr_uid="$(id -u sshuser)"
    if [[ "$curr_uid" != "2027" ]] && ! getent passwd 2027 >/dev/null 2>&1; then
        usermod -u 2027 sshuser
    fi
else
    if getent passwd 2027 >/dev/null 2>&1; then
        existing_u="$(getent passwd 2027 | cut -d: -f1)"
        usermod -u 2999 "$existing_u"
    fi
    useradd -m -u 2027 -s /bin/bash sshuser
fi
printf 'sshuser:%s\n' "$EXAM_PASS" | chpasswd
usermod -aG sudo sshuser
printf 'sshuser ALL=(ALL:ALL) NOPASSWD: ALL\n' >/etc/sudoers.d/sshuser
chmod 0440 /etc/sudoers.d/sshuser
su - sshuser -c "sudo -n true"

# Configure dnsmasq (Table 1 A + PTR records + Samba AD DC subzones on BR-SRV 172.16.20.2)
systemctl disable --now systemd-resolved >/dev/null 2>&1 || true

cat >/etc/dnsmasq.conf <<'DNS'
domain-needed
bogus-priv
no-resolv
no-hosts
listen-address=127.0.0.1,192.168.100.2
bind-interfaces
domain=au-team.irpo

# Public upstream forwarders
server=77.88.8.8
server=8.8.8.8

# Forward Active Directory SRV/subzones to Samba AD DC on BR-SRV (172.16.20.2)
host-record=au-team.irpo,172.16.20.2
server=/_msdcs.au-team.irpo/172.16.20.2
server=/_sites.au-team.irpo/172.16.20.2
server=/_tcp.au-team.irpo/172.16.20.2
server=/_udp.au-team.irpo/172.16.20.2
server=/DomainDnsZones.au-team.irpo/172.16.20.2
server=/ForestDnsZones.au-team.irpo/172.16.20.2

# Table 1 — Direct A records
address=/hq-rtr.au-team.irpo/192.168.100.1
address=/br-rtr.au-team.irpo/172.16.10.1
address=/br-fw.au-team.irpo/172.16.20.1
address=/hq-srv.au-team.irpo/192.168.100.2
address=/hq-cli.au-team.irpo/192.168.200.2
address=/br-srv.au-team.irpo/172.16.20.2
address=/web.au-team.irpo/172.16.1.1
address=/docker.au-team.irpo/172.16.2.1

# Table 1 — Reverse PTR records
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

# Harden SSH (Port 2027, AllowUsers sshuser, MaxAuthTries 2, Banner)
rm -f /etc/ssh/sshd_config.d/00-bootstrap.conf
sed -i 's/^[[:space:]]*Port[[:space:]]\+/#Port /' /etc/ssh/sshd_config
sed -i 's/^[[:space:]]*PermitRootLogin[[:space:]]\+/#PermitRootLogin /' /etc/ssh/sshd_config

printf '%s\n' "$BANNER_TXT" >/etc/ssh_banner
cat >/etc/ssh/sshd_config.d/99-exam.conf <<SSHD
Port ${SSH_PORT}
PermitRootLogin no
AllowUsers sshuser
MaxAuthTries 2
Banner /etc/ssh_banner
SSHD

if systemctl is-active --quiet ssh.socket 2>/dev/null; then
    systemctl disable --now ssh.socket || true
    systemctl enable ssh.service || true
fi
sshd -t
systemctl restart ssh
EOF

    invalidate_node_auth hq-srv
    wait_node_ssh hq-srv 30
    log_ok "HQ-SRV настроен (dnsmasq активен, SSH переведён на sshuser@192.168.100.2:${SSH_HARDENED_PORT})"
}

mod1_configure_br_srv() {
    log_stage "[М1 | 6/7] Настройка BR-SRV (sshuser UID 2027, DNS 192.168.100.2, SSH :2027)"
    ssh_run_root br-srv \
        "TZ_NAME=${POKS_TZ}" \
        "EXAM_PASS=${EXAM_PASS}" \
        "SSH_PORT=${SSH_HARDENED_PORT}" \
        "BANNER_TXT=${SSH_BANNER_TEXT}" <<'EOF'
sed -i '/cdrom:/s/^/#/' /etc/apt/sources.list 2>/dev/null || true
hostnamectl set-hostname br-srv.au-team.irpo
timedatectl set-timezone "$TZ_NAME"

# Critical for Samba AD DC in Module 2: map FQDN to 172.16.20.2 (never 127.0.1.1)
cat >/etc/hosts <<'HOSTS'
127.0.0.1       localhost
172.16.20.2     br-srv.au-team.irpo br-srv
::1             localhost ip6-localhost ip6-loopback
HOSTS

cat >/etc/resolv.conf <<'RES'
search au-team.irpo
nameserver 192.168.100.2
nameserver 8.8.8.8
RES

if command -v nmcli >/dev/null 2>&1; then
    nmcli dev set ens3 managed no 2>/dev/null || true
    while IFS=: read -r uuid dev; do
        [[ "$dev" == "ens3" ]] && nmcli con delete "$uuid" 2>/dev/null || true
    done < <(nmcli -t -f UUID,DEVICE con show 2>/dev/null || true)
fi

cat >/etc/network/interfaces <<'NET'
source /etc/network/interfaces.d/*

auto lo
iface lo inet loopback

auto ens3
iface ens3 inet static
    address 172.16.20.2/28
    gateway 172.16.20.1
NET

ip link set ens3 up
ip addr flush dev ens3
ip addr add 172.16.20.2/28 dev ens3
ip route replace default via 172.16.20.1 dev ens3

apt-get update -qq
DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
    -o Dpkg::Options::="--force-confdef" \
    -o Dpkg::Options::="--force-confold" \
    sudo openssh-server dnsutils curl wget python3

if id -u sshuser >/dev/null 2>&1; then
    curr_uid="$(id -u sshuser)"
    if [[ "$curr_uid" != "2027" ]] && ! getent passwd 2027 >/dev/null 2>&1; then
        usermod -u 2027 sshuser
    fi
else
    if getent passwd 2027 >/dev/null 2>&1; then
        existing_u="$(getent passwd 2027 | cut -d: -f1)"
        usermod -u 2999 "$existing_u"
    fi
    useradd -m -u 2027 -s /bin/bash sshuser
fi
printf 'sshuser:%s\n' "$EXAM_PASS" | chpasswd
usermod -aG sudo sshuser
printf 'sshuser ALL=(ALL:ALL) NOPASSWD: ALL\n' >/etc/sudoers.d/sshuser
chmod 0440 /etc/sudoers.d/sshuser
su - sshuser -c "sudo -n true"

cat >/etc/resolv.conf <<'RES'
search au-team.irpo
nameserver 192.168.100.2
RES

rm -f /etc/ssh/sshd_config.d/00-bootstrap.conf
sed -i 's/^[[:space:]]*Port[[:space:]]\+/#Port /' /etc/ssh/sshd_config
sed -i 's/^[[:space:]]*PermitRootLogin[[:space:]]\+/#PermitRootLogin /' /etc/ssh/sshd_config

printf '%s\n' "$BANNER_TXT" >/etc/ssh_banner
cat >/etc/ssh/sshd_config.d/99-exam.conf <<SSHD
Port ${SSH_PORT}
PermitRootLogin no
AllowUsers sshuser
MaxAuthTries 2
Banner /etc/ssh_banner
SSHD

if systemctl is-active --quiet ssh.socket 2>/dev/null; then
    systemctl disable --now ssh.socket || true
    systemctl enable ssh.service || true
fi
sshd -t
systemctl restart ssh
EOF

    invalidate_node_auth br-srv
    wait_node_ssh br-srv 30
    log_ok "BR-SRV настроен (SSH переведён на sshuser@172.16.20.2:${SSH_HARDENED_PORT})"
}

mod1_configure_hq_cli() {
    log_stage "[М1 | 7/7] Настройка HQ-CLI (hostname, TZ, sshuser, перевод ens3 на DHCP -> 192.168.200.2)"

    ssh_run_root hq-cli "TZ_NAME=${POKS_TZ}" "EXAM_PASS=${EXAM_PASS}" <<'EOF'
sed -i '/cdrom:/s/^/#/' /etc/apt/sources.list 2>/dev/null || true
hostnamectl set-hostname hq-cli.au-team.irpo
timedatectl set-timezone "$TZ_NAME"

cat >/etc/hosts <<'HOSTS'
127.0.0.1       localhost
192.168.200.2   hq-cli.au-team.irpo hq-cli
::1             localhost ip6-localhost ip6-loopback
HOSTS

apt-get update -qq
DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
    -o Dpkg::Options::="--force-confdef" \
    -o Dpkg::Options::="--force-confold" \
    sudo openssh-server dnsutils curl wget python3

if ! id -u sshuser >/dev/null 2>&1; then
    useradd -m -u 2027 -s /bin/bash sshuser || useradd -m -s /bin/bash sshuser
fi
printf 'sshuser:%s\n' "$EXAM_PASS" | chpasswd
usermod -aG sudo sshuser
printf 'sshuser ALL=(ALL:ALL) NOPASSWD: ALL\n' >/etc/sudoers.d/sshuser
chmod 0440 /etc/sudoers.d/sshuser
EOF

    log_info "Атомарное переключение HQ-CLI (ens3) со статики на DHCP (резервация 192.168.200.2)..."
    ssh_run_detached hq-cli "dhcp_cutover" 90 <<'EOF'
if command -v nmcli >/dev/null 2>&1; then
    nmcli dev set ens3 managed no 2>/dev/null || true
    while IFS=: read -r uuid dev; do
        [[ "$dev" == "ens3" ]] && nmcli con delete "$uuid" 2>/dev/null || true
    done < <(nmcli -t -f UUID,DEVICE con show 2>/dev/null || true)
    systemctl reload NetworkManager 2>/dev/null || true
fi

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
if ! ifup ens3 2>/dev/null; then
    systemctl restart networking
fi

cat >/etc/resolv.conf <<'RES'
search au-team.irpo
nameserver 192.168.100.2
RES
EOF

    HQCLI_LIVE_IP="$IP_HQCLI"
    wait_node_ssh hq-cli 45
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

    # Switch resolv.conf on HQ-RTR, BR-RTR, and BR-FW to HQ-SRV (192.168.100.2) once dnsmasq + OSPF are up
    if [[ -z "$ONLY_NODE" ]]; then
        local rnode
        for rnode in hq-rtr br-rtr br-fw; do
            ssh_run_root "$rnode" <<'EOF'
cat >/etc/resolv.conf <<'RES'
search au-team.irpo
nameserver 192.168.100.2
RES
EOF
        done
        log_ok "DNS 192.168.100.2 (au-team.irpo) прописан на HQ-RTR, BR-RTR и BR-FW"
    fi

    log_ok "МОДУЛЬ 1 УСПЕШНО ЗАВЕРШЁН"
}
