# shellcheck shell=bash
# ==============================================================================
# 20_mod1.sh — Модуль 1: Развёртывание виртуальной сетевой инфраструктуры (27 б.)
# Все команды настройки вводятся вживую в открытые терминалы всех ВМ.
# ==============================================================================

mod1_configure_isp() {
    log_stage "[М1 | 1/7] Настройка ISP (hostname, TZ, IP, ip_forward, nftables NAT)"
    tty_run_node --timeout 600 isp "__POKS_TZ__=${POKS_TZ}" <<'EOF'
sed -i '/cdrom:/s/^/#/' /etc/apt/sources.list 2>/dev/null || true
hostnamectl set-hostname isp.au-team.irpo
timedatectl set-timezone __POKS_TZ__
history -a && exec bash

cat >/etc/hosts <<'HOSTS'
127.0.0.1       localhost
172.16.1.1      isp.au-team.irpo isp
::1             localhost ip6-localhost ip6-loopback
HOSTS

DEBIAN_FRONTEND=noninteractive apt-get update
DEBIAN_FRONTEND=noninteractive apt-get install -y -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" nftables openssh-server sshpass curl wget dnsutils python3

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

ip link set ens4 up && ip addr flush dev ens4 && ip addr add 172.16.1.1/28 dev ens4
ip link set ens5 up && ip addr flush dev ens5 && ip addr add 172.16.2.1/28 dev ens5

echo "net.ipv4.ip_forward = 1" >/etc/sysctl.d/99-forward.conf
sysctl --system

cat >/etc/nftables.conf <<'NFT'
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
systemctl enable --now nftables
EOF

    ssh_run_root isp <<'EOF'
[[ "$(sysctl -n net.ipv4.ip_forward)" == "1" ]]
grep -q 'masquerade' <<<"$(nft list ruleset)"
EOF
    log_ok "ISP настроен в терминале (172.16.1.1/28, 172.16.2.1/28, PAT на ens3)"
}

discover_hq_cli_mac() {
    log_info "Автоматическое определение MAC-адреса HQ-CLI (ens3) для DHCP-резервации..."
    if resolve_node_auth hq-cli; then
        HQCLI_MAC="$(ssh_run_root hq-cli <<'EOF'
tr -d '[:space:]' </sys/class/net/ens3/address
EOF
)"
    fi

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

    tty_run_node --timeout 600 hq-rtr "__POKS_TZ__=${POKS_TZ}" "__HQCLI_MAC__=${HQCLI_MAC}" <<'EOF'
systemctl stop NetworkManager 2>/dev/null || true
sed -i '/cdrom:/s/^/#/' /etc/apt/sources.list 2>/dev/null || true
hostnamectl set-hostname hq-rtr.au-team.irpo
timedatectl set-timezone __POKS_TZ__
history -a && exec bash

cat >/etc/hosts <<'HOSTS'
127.0.0.1       localhost
192.168.100.1   hq-rtr.au-team.irpo hq-rtr
::1             localhost ip6-localhost ip6-loopback
HOSTS

echo "nameserver 8.8.8.8" >/etc/resolv.conf
DEBIAN_FRONTEND=noninteractive apt-get update
DEBIAN_FRONTEND=noninteractive apt-get install -y -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" openvswitch-switch frr isc-dhcp-server nftables sudo openssh-server dnsutils curl python3

id -u net_admin >/dev/null 2>&1 || useradd -m -s /bin/bash net_admin
echo 'net_admin:P@ssw0rd' | chpasswd
usermod -aG sudo net_admin
echo 'net_admin ALL=(ALL:ALL) NOPASSWD: ALL' >/etc/sudoers.d/net_admin
chmod 0440 /etc/sudoers.d/net_admin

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
systemctl enable --now nftables

cat >/etc/default/isc-dhcp-server <<'DHCPDEF'
INTERFACESv4="vlan200"
INTERFACESv6=""
DHCPDEF

cat >/etc/dhcp/dhcpd.conf <<'DHCPCONF'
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
    hardware ethernet __HQCLI_MAC__;
    fixed-address 192.168.200.2;
}
DHCPCONF

dhcpd -t -cf /etc/dhcp/dhcpd.conf
EOF

    log_info "Живой ввод OVS (hq-sw: vlan100/200/999), GRE tun1, FRR OSPF и DHCP в терминал HQ-RTR..."
    tty_run_node --detached ovs_cutover 120 --timeout 120 hq-rtr <<'EOF'
systemctl disable --now NetworkManager 2>/dev/null || true
systemctl enable --now openvswitch-switch

ovs-vsctl --may-exist add-br hq-sw
ovs-vsctl --may-exist add-port hq-sw ens4 tag=100 -- set port ens4 tag=100
ovs-vsctl --may-exist add-port hq-sw ens5 tag=200 -- set port ens5 tag=200
ip link show ens6 >/dev/null 2>&1 && ovs-vsctl --may-exist add-port hq-sw ens6 tag=999 -- set port ens6 tag=999 || true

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

for p in ens4 ens5 ens6; do ip link show "$p" >/dev/null 2>&1 && ip addr flush dev "$p" && ip link set "$p" up || true; done
ip link set hq-sw up

ip link set ens3 up && ip addr flush dev ens3 && ip addr add 172.16.1.2/28 dev ens3
ip route replace default via 172.16.1.1 dev ens3

ip link set vlan100 up && ip addr flush dev vlan100 && ip addr add 192.168.100.1/27 dev vlan100
ip link set vlan200 up && ip addr flush dev vlan200 && ip addr add 192.168.200.1/28 dev vlan200
ip link set vlan999 up && ip addr flush dev vlan999 && ip addr add 192.168.99.1/29 dev vlan999

ip tunnel del tun1 2>/dev/null || true
ip tunnel add tun1 mode gre local 172.16.1.2 remote 172.16.2.2 ttl 64
ip addr add 10.10.10.1/30 dev tun1
ip link set tun1 up

nft -f /etc/nftables.conf

sed -i 's/^ospfd=no/ospfd=yes/' /etc/frr/daemons
systemctl enable --now frr
systemctl restart frr
sleep 2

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
    -c "write memory"

rm -f /var/lib/dhcp/dhcpd.leases~
touch /var/lib/dhcp/dhcpd.leases
systemctl reset-failed isc-dhcp-server 2>/dev/null || true
systemctl enable --now isc-dhcp-server
systemctl restart isc-dhcp-server
EOF

    ssh_run_root hq-rtr <<'EOF'
ovs-vsctl br-exists hq-sw
grep -q '192.168.100.1/27' <<<"$(ip -4 addr show vlan100)"
grep -q '192.168.200.1/28' <<<"$(ip -4 addr show vlan200)"
grep -q '192.168.99.1/29' <<<"$(ip -4 addr show vlan999)"
systemctl is-active --quiet frr
systemctl is-active --quiet isc-dhcp-server
EOF
    log_ok "HQ-RTR настроен в терминале (OVS hq-sw, VLAN 100/200/999, GRE tun1, FRR OSPF MD5, DHCP)"
}

mod1_configure_br_rtr() {
    log_stage "[М1 | 3/7] Настройка BR-RTR (net_admin, IP, PAT на ens3, GRE tun1, FRR OSPF MD5)"
    tty_run_node --timeout 600 br-rtr "__POKS_TZ__=${POKS_TZ}" <<'EOF'
systemctl disable --now NetworkManager 2>/dev/null || true
sed -i '/cdrom:/s/^/#/' /etc/apt/sources.list 2>/dev/null || true
hostnamectl set-hostname br-rtr.au-team.irpo
timedatectl set-timezone __POKS_TZ__
history -a && exec bash

cat >/etc/hosts <<'HOSTS'
127.0.0.1       localhost
172.16.10.1     br-rtr.au-team.irpo br-rtr
::1             localhost ip6-localhost ip6-loopback
HOSTS

echo "nameserver 8.8.8.8" >/etc/resolv.conf
DEBIAN_FRONTEND=noninteractive apt-get update
DEBIAN_FRONTEND=noninteractive apt-get install -y -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" frr nftables sudo openssh-server dnsutils curl python3

id -u net_admin >/dev/null 2>&1 || useradd -m -s /bin/bash net_admin
echo 'net_admin:P@ssw0rd' | chpasswd
usermod -aG sudo net_admin
echo 'net_admin ALL=(ALL:ALL) NOPASSWD: ALL' >/etc/sudoers.d/net_admin
chmod 0440 /etc/sudoers.d/net_admin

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

ip link set ens3 up && ip addr replace 172.16.2.2/28 dev ens3
ip route replace default via 172.16.2.1 dev ens3

ip link set ens4 up && ip addr replace 172.16.10.1/30 dev ens4
ip route replace 172.16.20.0/28 via 172.16.10.2 dev ens4 2>/dev/null || true

ip tunnel del tun1 2>/dev/null || true
ip tunnel add tun1 mode gre local 172.16.2.2 remote 172.16.1.2 ttl 64
ip addr add 10.10.10.2/30 dev tun1
ip link set tun1 up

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
systemctl enable --now nftables

sed -i 's/^ospfd=no/ospfd=yes/' /etc/frr/daemons
systemctl enable --now frr
systemctl restart frr
sleep 2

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
    -c "write memory"
EOF

    ssh_run_root br-rtr <<'EOF'
grep -q '10.10.10.2/30' <<<"$(ip -4 addr show tun1)"
systemctl is-active --quiet frr
EOF
    log_ok "BR-RTR настроен в терминале (GRE tun1 10.10.10.2/30, FRR OSPF MD5)"
}

mod1_configure_br_fw() {
    log_stage "[М1 | 4/7] Настройка BR-FW (чистая маршрутизация без NAT, sshuser UID 2027, FRR OSPF MD5)"
    tty_run_node --timeout 600 br-fw "__POKS_TZ__=${POKS_TZ}" <<'EOF'
systemctl disable --now NetworkManager 2>/dev/null || true
sed -i '/cdrom:/s/^/#/' /etc/apt/sources.list 2>/dev/null || true
hostnamectl set-hostname br-fw.au-team.irpo
timedatectl set-timezone __POKS_TZ__
history -a && exec bash

cat >/etc/hosts <<'HOSTS'
127.0.0.1       localhost
172.16.20.1     br-fw.au-team.irpo br-fw
::1             localhost ip6-localhost ip6-loopback
HOSTS

echo "nameserver 8.8.8.8" >/etc/resolv.conf
DEBIAN_FRONTEND=noninteractive apt-get update
DEBIAN_FRONTEND=noninteractive apt-get install -y -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" frr nftables sudo openssh-server dnsutils curl python3

useradd -m -u 2027 -s /bin/bash sshuser 2>/dev/null || usermod -u 2027 sshuser 2>/dev/null || true
echo 'sshuser:P@ssw0rd' | chpasswd
usermod -aG sudo sshuser
echo 'sshuser ALL=(ALL:ALL) NOPASSWD: ALL' >/etc/sudoers.d/sshuser
chmod 0440 /etc/sudoers.d/sshuser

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

ip link set ens3 up && ip addr replace 172.16.10.2/30 dev ens3
ip route replace default via 172.16.10.1 dev ens3
ip link set ens4 up && ip addr replace 172.16.20.1/28 dev ens4

echo "net.ipv4.ip_forward = 1" >/etc/sysctl.d/99-forward.conf
sysctl --system

cat >/etc/nftables.conf <<'NFT'
flush ruleset

table inet filter {
    chain input   { type filter hook input priority filter; policy accept; }
    chain forward { type filter hook forward priority filter; policy accept; }
    chain output  { type filter hook output priority filter; policy accept; }
}
NFT

nft -f /etc/nftables.conf
systemctl enable --now nftables

sed -i 's/^ospfd=no/ospfd=yes/' /etc/frr/daemons
systemctl enable --now frr
systemctl restart frr
sleep 2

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
    -c "write memory"
EOF

    if resolve_node_auth br-rtr; then
        tty_run_node --timeout 60 br-rtr <<'EOF' || true
ip route del 172.16.20.0/28 via 172.16.10.2 dev ens4 2>/dev/null || true
EOF
    fi

    ssh_run_root br-fw <<'EOF'
systemctl is-active --quiet frr
! grep -q 'masquerade' <<<"$(nft list ruleset)"
EOF
    log_ok "BR-FW настроен в терминале (OSPF Full с BR-RTR, чистая маршрутизация без лишнего NAT)"
}

mod1_configure_hq_srv() {
    log_stage "[М1 | 5/7] Настройка HQ-SRV (sshuser UID 2027, DNS dnsmasq Таблица 1 + AD-подзоны, SSH :2027)"

    tty_run_node --detached hqsrv_m1 120 --timeout 600 hq-srv "__POKS_TZ__=${POKS_TZ}" <<'EOF'
systemctl disable --now NetworkManager 2>/dev/null || true
sed -i '/cdrom:/s/^/#/' /etc/apt/sources.list 2>/dev/null || true
hostnamectl set-hostname hq-srv.au-team.irpo
timedatectl set-timezone __POKS_TZ__
history -a && exec bash

cat >/etc/hosts <<'HOSTS'
127.0.0.1       localhost
192.168.100.2   hq-srv.au-team.irpo hq-srv
::1             localhost ip6-localhost ip6-loopback
HOSTS

echo "nameserver 8.8.8.8" >/etc/resolv.conf

cat >/etc/network/interfaces <<'NET'
source /etc/network/interfaces.d/*

auto lo
iface lo inet loopback

auto ens3
iface ens3 inet static
    address 192.168.100.2/27
    gateway 192.168.100.1
NET

ip link set ens3 up && ip addr replace 192.168.100.2/27 dev ens3
ip route replace default via 192.168.100.1 dev ens3

DEBIAN_FRONTEND=noninteractive apt-get update
DEBIAN_FRONTEND=noninteractive apt-get install -y -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" dnsmasq dnsutils sudo openssh-server curl python3

useradd -m -u 2027 -s /bin/bash sshuser 2>/dev/null || usermod -u 2027 sshuser 2>/dev/null || true
echo 'sshuser:P@ssw0rd' | chpasswd
usermod -aG sudo sshuser
echo 'sshuser ALL=(ALL:ALL) NOPASSWD: ALL' >/etc/sudoers.d/sshuser
chmod 0440 /etc/sudoers.d/sshuser

systemctl disable --now systemd-resolved 2>/dev/null || true

cat >/etc/dnsmasq.conf <<'DNS'
domain-needed
bogus-priv
no-resolv
no-hosts
listen-address=127.0.0.1,192.168.100.2
bind-interfaces
domain=au-team.irpo

server=77.88.8.8
server=8.8.8.8

host-record=au-team.irpo,172.16.20.2
server=/_msdcs.au-team.irpo/172.16.20.2
server=/_sites.au-team.irpo/172.16.20.2
server=/_tcp.au-team.irpo/172.16.20.2
server=/_udp.au-team.irpo/172.16.20.2
server=/DomainDnsZones.au-team.irpo/172.16.20.2
server=/ForestDnsZones.au-team.irpo/172.16.20.2

address=/hq-rtr.au-team.irpo/192.168.100.1
address=/br-rtr.au-team.irpo/172.16.10.1
address=/br-fw.au-team.irpo/172.16.20.1
address=/hq-srv.au-team.irpo/192.168.100.2
address=/hq-cli.au-team.irpo/192.168.200.2
address=/br-srv.au-team.irpo/172.16.20.2
address=/web.au-team.irpo/172.16.1.1
address=/docker.au-team.irpo/172.16.2.1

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

rm -f /etc/ssh/sshd_config.d/00-bootstrap.conf
sed -i 's/^[[:space:]]*Port[[:space:]]\+/#Port /' /etc/ssh/sshd_config
sed -i 's/^[[:space:]]*PermitRootLogin[[:space:]]\+/#PermitRootLogin /' /etc/ssh/sshd_config

echo "Authorized access only" >/etc/ssh_banner
cat >/etc/ssh/sshd_config.d/99-exam.conf <<'SSHD'
Port 2027
PermitRootLogin no
AllowUsers sshuser
MaxAuthTries 2
Banner /etc/ssh_banner
SSHD

systemctl disable --now ssh.socket 2>/dev/null || true
systemctl enable ssh.service 2>/dev/null || true
sshd -t
systemctl restart ssh
EOF

    invalidate_node_auth hq-srv
    wait_node_ssh hq-srv 30
    ssh_run_root hq-srv "BANNER_TXT=${SSH_BANNER_TEXT}" <<'EOF'
[[ "$(id -u sshuser)" == "2027" ]]
systemctl is-active --quiet dnsmasq
grep -q ':2027 ' <<<"$(ss -tln)"
grep -Fxq "$BANNER_TXT" /etc/ssh_banner
EOF
    log_ok "HQ-SRV настроен в терминале (dnsmasq активен, SSH переведён на sshuser@192.168.100.2:${SSH_HARDENED_PORT})"
}

mod1_configure_br_srv() {
    log_stage "[М1 | 6/7] Настройка BR-SRV (sshuser UID 2027, DNS 192.168.100.2, SSH :2027)"

    tty_run_node --detached brsrv_m1 120 --timeout 600 br-srv "__POKS_TZ__=${POKS_TZ}" <<'EOF'
systemctl disable --now NetworkManager 2>/dev/null || true
sed -i '/cdrom:/s/^/#/' /etc/apt/sources.list 2>/dev/null || true
hostnamectl set-hostname br-srv.au-team.irpo
timedatectl set-timezone __POKS_TZ__
history -a && exec bash

cat >/etc/hosts <<'HOSTS'
127.0.0.1       localhost
172.16.20.2     br-srv.au-team.irpo br-srv
::1             localhost ip6-localhost ip6-loopback
HOSTS

cat >/etc/network/interfaces <<'NET'
source /etc/network/interfaces.d/*

auto lo
iface lo inet loopback

auto ens3
iface ens3 inet static
    address 172.16.20.2/28
    gateway 172.16.20.1
NET

ip link set ens3 up && ip addr replace 172.16.20.2/28 dev ens3
ip route replace default via 172.16.20.1 dev ens3

echo "nameserver 8.8.8.8" >/etc/resolv.conf
DEBIAN_FRONTEND=noninteractive apt-get update
DEBIAN_FRONTEND=noninteractive apt-get install -y -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" sudo openssh-server dnsutils curl wget python3

useradd -m -u 2027 -s /bin/bash sshuser 2>/dev/null || usermod -u 2027 sshuser 2>/dev/null || true
echo 'sshuser:P@ssw0rd' | chpasswd
usermod -aG sudo sshuser
echo 'sshuser ALL=(ALL:ALL) NOPASSWD: ALL' >/etc/sudoers.d/sshuser
chmod 0440 /etc/sudoers.d/sshuser

cat >/etc/resolv.conf <<'RES'
search au-team.irpo
nameserver 192.168.100.2
RES

rm -f /etc/ssh/sshd_config.d/00-bootstrap.conf
sed -i 's/^[[:space:]]*Port[[:space:]]\+/#Port /' /etc/ssh/sshd_config
sed -i 's/^[[:space:]]*PermitRootLogin[[:space:]]\+/#PermitRootLogin /' /etc/ssh/sshd_config

echo "Authorized access only" >/etc/ssh_banner
cat >/etc/ssh/sshd_config.d/99-exam.conf <<'SSHD'
Port 2027
PermitRootLogin no
AllowUsers sshuser
MaxAuthTries 2
Banner /etc/ssh_banner
SSHD

systemctl disable --now ssh.socket 2>/dev/null || true
systemctl enable ssh.service 2>/dev/null || true
sshd -t
systemctl restart ssh
EOF

    invalidate_node_auth br-srv
    wait_node_ssh br-srv 30
    ssh_run_root br-srv <<'EOF'
[[ "$(id -u sshuser)" == "2027" ]]
grep -q ':2027 ' <<<"$(ss -tln)"
EOF
    log_ok "BR-SRV настроен в терминале (SSH переведён на sshuser@172.16.20.2:${SSH_HARDENED_PORT})"
}

mod1_configure_hq_cli() {
    log_stage "[М1 | 7/7] Настройка HQ-CLI (hostname, TZ, sshuser, перевод ens3 на DHCP -> 192.168.200.2)"

    ssh_run_root hq-cli <<'EOF'
rm -f /etc/apt/sources.list.d/*yandex* /etc/apt/keyrings/yandex-browser.gpg
EOF

    tty_run_node --timeout 600 hq-cli "__POKS_TZ__=${POKS_TZ}" <<'EOF'
systemctl disable --now NetworkManager 2>/dev/null || true
sed -i '/cdrom:/s/^/#/' /etc/apt/sources.list 2>/dev/null || true
hostnamectl set-hostname hq-cli.au-team.irpo
timedatectl set-timezone __POKS_TZ__
history -a && exec bash

cat >/etc/hosts <<'HOSTS'
127.0.0.1       localhost
192.168.200.2   hq-cli.au-team.irpo hq-cli
::1             localhost ip6-localhost ip6-loopback
HOSTS

DEBIAN_FRONTEND=noninteractive apt-get update
DEBIAN_FRONTEND=noninteractive apt-get install -y -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" sudo openssh-server dnsutils curl wget python3

useradd -m -u 2027 -s /bin/bash sshuser 2>/dev/null || useradd -m -s /bin/bash sshuser 2>/dev/null || true
echo 'sshuser:P@ssw0rd' | chpasswd
usermod -aG sudo sshuser
echo 'sshuser ALL=(ALL:ALL) NOPASSWD: ALL' >/etc/sudoers.d/sshuser
chmod 0440 /etc/sudoers.d/sshuser
EOF

    log_info "Живой перевод HQ-CLI (ens3) со статики на DHCP (резервация 192.168.200.2) в терминале..."
    tty_run_node --detached dhcp_cutover 90 --timeout 90 hq-cli <<'EOF'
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
ifup ens3 2>/dev/null || systemctl restart networking

cat >/etc/resolv.conf <<'RES'
search au-team.irpo
nameserver 192.168.100.2
RES
EOF

    HQCLI_LIVE_IP="$IP_HQCLI"
    wait_node_ssh hq-cli 45
    ssh_run_root hq-cli <<'EOF'
grep -q '192.168.200.2/28' <<<"$(ip -4 addr show ens3)"
EOF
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

    if [[ -z "$ONLY_NODE" ]]; then
        local rnode
        for rnode in hq-rtr br-rtr br-fw; do
            tty_run_node --timeout 60 "$rnode" <<'EOF'
cat >/etc/resolv.conf <<'RES'
search au-team.irpo
nameserver 192.168.100.2
RES
EOF
        done
        log_ok "DNS 192.168.100.2 (au-team.irpo) прописан в терминалах HQ-RTR, BR-RTR и BR-FW"
    fi

    log_ok "МОДУЛЬ 1 УСПЕШНО ЗАВЕРШЁН"
}
