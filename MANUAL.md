# MANUAL.md — Полная пошаговая ручная настройка Модулей 1 и 2 (51/51 балл, без скрипта)

Подробное руководство по ручному развёртыванию стенда демонстрационного экзамена **МДК 02.02 (2027)** на **7 виртуальных машинах Debian GNU/Linux 13 (Trixie)** строго под **Модуль 1 (27 баллов) + Модуль 2 (24 балла) = 51 балл**.

Все команды, конфигурационные файлы и проверки полностью соответствуют проверенным модулям оркестратора (`src/20_mod1.sh`, `src/30_mod2.sh`, `src/40_check.sh`).

---

## 0. Сводная таблица стенда и реальные «грабли» образа Debian 13

### 0.1. Сводная таблица всех 7 ВМ

| ВМ (FQDN) | Интерфейсы и IP / Маска | Шлюз | Роли и сервисы | Порты и учётные записи |
|---|---|---|---|---|
| **ISP**<br>`isp.au-team.irpo` | `ens3`: DHCP (WAN)<br>`ens4`: `172.16.1.1/28`<br>`ens5`: `172.16.2.1/28` | DHCP (`ens3`) | Провайдер, PAT (`nftables` на `ens3`), NTP-сервер `Chrony` (`stratum 5`) | `root` (`Test123`), NTP `udp/123` |
| **HQ-RTR**<br>`hq-rtr.au-team.irpo` | `ens3`: `172.16.1.2/28`<br>OVS `hq-sw`:<br>• `vlan100` (`ens4`): `192.168.100.1/27`<br>• `vlan200` (`ens5`): `192.168.200.1/28`<br>• `vlan999` (`ens6`): `192.168.99.1/29`<br>GRE `tun1`: `10.10.10.1/30` | `172.16.1.1` | Граничный роутер HQ, OVS VLAN 100/200/999, GRE `tun1`, FRR OSPF (`1.1.1.1`, MD5), DHCP (`vlan200`), PAT + DNAT (`8080→80`, `2027→2027`) | SSH `tcp/22`, `net_admin` (`P@ssw0rd`, `NOPASSWD` sudo), DNAT `:8080`, `:2027` |
| **BR-RTR**<br>`br-rtr.au-team.irpo` | `ens3`: `172.16.2.2/28`<br>`ens4`: `172.16.10.1/30`<br>GRE `tun1`: `10.10.10.2/30` | `172.16.2.1` | Граничный роутер BR, GRE `tun1`, FRR OSPF (`2.2.2.2`, MD5), PAT + DNAT (`8080→8080`, `2027→2027`), клиент `Chrony` (`→172.16.2.1`) | SSH `tcp/22`, `net_admin` (`P@ssw0rd`, `NOPASSWD` sudo), DNAT `:8080`, `:2027` |
| **BR-FW**<br>`br-fw.au-team.irpo` | `ens3`: `172.16.10.2/30`<br>`ens4`: `172.16.20.1/28` | `172.16.10.1` | Межсетевой экран / внутренний роутер BR **без NAT**, FRR OSPF (`3.3.3.3`, MD5), узел управления Ansible | SSH `tcp/22`, `sshuser` (`UID 2027`, `P@ssw0rd`, `NOPASSWD` sudo) |
| **HQ-SRV**<br>`hq-srv.au-team.irpo` | `ens3`: `192.168.100.2/27` | `192.168.100.1` | DNS-сервер `dnsmasq` (Таблица 1 + AD-подзоны), веб-сервер `Apache2 + PHP + MariaDB` (`webdb` / `DemoTest`), клиент `Chrony` (`→172.16.1.1`) | SSH **`tcp/2027`** (баннер, только `sshuser`, `UID 2027`, `MaxAuthTries 2`), DNS `:53`, HTTP `:80` |
| **BR-SRV**<br>`br-srv.au-team.irpo` | `ens3`: `172.16.20.2/28` | `172.16.20.1` | Контроллер домена `Samba AD DC` (`AU-TEAM.IRPO`), Docker `testapp` (`:8080`), управляющий узел `Ansible` (`/etc/ansible`), клиент `Chrony` (`→172.16.2.1`) | SSH **`tcp/2027`** (баннер, только `sshuser`, `UID 2027`, `MaxAuthTries 2`), AD/DNS, HTTP `:8080` |
| **HQ-CLI**<br>`hq-cli.au-team.irpo` | `ens3`: DHCP-резервация `192.168.200.2/28` | `192.168.200.1` | Рабочая станция HQ в домене `au-team.irpo` (`realmd`/`SSSD`), `sudo` для `%hq` (`cat`, `grep`, `id`), `yandex-browser-stable`, клиент `Chrony` (`→172.16.1.1`) | SSH `tcp/22`, `sshuser` (`P@ssw0rd`), доменные `hquser1..5` (`P@ssw0rd`) |

---

### 0.2. Главные «грабли» колледжного образа Debian 13 (`linux-debian13-kkrit`)

1. **`NetworkManager` сносит ручные IP через ~45 секунд**: на свежем образе `NetworkManager` пытается получить DHCP на всех Ethernet-адаптерах и по истечении ~45 сек таймаута очищает адреса, назначенные через `ip a add`. На всех ВМ **кроме `ISP`** сразу останавливай службу (`systemctl stop NetworkManager`) и выводи интерфейсы из-под её управления (`nmcli dev set <dev> managed no` + удаление профилей). На **`ISP`** `NetworkManager` **НЕ останавливать** — там команда `nmcli dev connect ens3` поднимает внешний DHCP.
2. **Строка `deb cdrom:...` в `/etc/apt/sources.list`**: без `sed -i '/cdrom:/s/^/#/' /etc/apt/sources.list` команда `apt update` завершается ошибкой.
3. **Два маршрута на `BR-RTR` на этапе первичной сети**: до запуска OSPF на `BR-RTR` нужны **оба** маршрута — `ip r replace default via 172.16.2.1` (в интернет) и `ip r replace 172.16.20.0/28 via 172.16.10.2` (обратный маршрут к подсети `BR-SRV` через `BR-FW`). Без второго маршрута `BR-SRV` не сможет скачать пакеты из интернета. После запуска OSPF на `BR-FW` временный маршрут удаляется, чтобы подсетью `172.16.20.0/28` управлял OSPF.
4. **Исключение GRE и OSPF из NAT (`masquerade`)**: в `/etc/nftables.conf` на `ISP`, `HQ-RTR` и `BR-RTR` перед правилом `oifname "ens3" masquerade` обязательно добавлять `meta l4proto { gre, ipip, ospf } return`, иначе conntrack NAT может исказить пакеты GRE-туннеля.
5. **Задвоенные IP на `HQ-RTR` при создании моста Open vSwitch `hq-sw`**: при переносе `ens4` и `ens5` в `hq-sw` необходимо сбросить с них временные IP (`ip addr flush dev ens4/ens5/ens6`), оставив адреса только на внутренних SVI-интерфейсах `vlan100`, `vlan200`, `vlan999`.
6. **Падение `isc-dhcp-server` до поднятия `vlan200`**: при установке пакета `isc-dhcp-server` systemd сразу пытается запустить службу, и она падает в `failed`, пока `vlan200` ещё не создан. Запускай DHCP строго **после** поднятия `vlan200` (`192.168.200.1/28`) через `touch /var/lib/dhcp/dhcpd.leases && systemctl reset-failed isc-dhcp-server && systemctl restart isc-dhcp-server`.
7. **`FRR 10` в Debian 13**: демон `ospfd` по умолчанию выключен (`ospfd=no` в `/etc/frr/daemons`). После замены на `ospfd=yes` обязательно выполнить `systemctl restart frr`, а MD5-аутентификацию включать и в `router ospf` (`area 0 authentication message-digest`), и на интерфейсе (`ip ospf authentication message-digest` + `ip ospf message-digest-key 1 md5 P@ssw0rd`).
8. **`BR-FW` строго без NAT**: на `BR-FW` включается только `net.ipv4.ip_forward = 1` и OSPF (`3.3.3.3`), но **не** `masquerade`.
9. **`ssh.socket` в Debian 13 и `MaxAuthTries 2` для Ansible**: при переводе SSH на `HQ-SRV` и `BR-SRV` на порт `2027` нужно отключить `ssh.socket` (`systemctl disable --now ssh.socket && systemctl enable ssh.service`), иначе порт `:22` может остаться открытым. А в `/etc/ansible/ansible.cfg` на `BR-SRV` обязательно указать `-o PubkeyAuthentication=no -o PreferredAuthentications=password`, чтобы перебор SSH-ключей не исчерпал лимит `MaxAuthTries 2` до отправки пароля.
10. **Связка `dnsmasq` (`HQ-SRV`) ↔ `Samba AD DC` (`BR-SRV`)**:
    - На `BR-SRV` в `/etc/hosts` имя `br-srv.au-team.irpo` обязано указывать на `172.16.20.2` (не на `127.0.1.1`!), а службы `smbd nmbd winbind` перед `samba-tool domain provision` должны быть остановлены и замаскированы.
    - В `dnsmasq` на `HQ-SRV` (`192.168.100.2`) кроме 8 A-записей и 2 PTR-записей Таблицы 1 необходимо проксировать доменные SRV-подзоны (`_msdcs`, `_sites`, `_tcp`, `_udp`, `DomainDnsZones`, `ForestDnsZones`) и `au-team.irpo` на `172.16.20.2`, иначе `HQ-CLI` не найдёт контроллер домена при `realm join`.

---

## ЧАСТЬ 1. Первичная связность (Bootstrap) на чистых ВМ

Выполняй строго по волнам сверху вниз (логин на чистых ВМ: `root`, пароль `Test123`), чтобы каждая следующая ВМ сразу получала интернет через `ISP`.

### Волна 1: `ISP` *(NetworkManager НЕ останавливать!)*
```bash
nmcli dev connect ens3
ip l set ens4 up; ip l set ens5 up
ip a add 172.16.1.1/28 dev ens4; ip a add 172.16.2.1/28 dev ens5
sysctl -w net.ipv4.ip_forward=1
nft add table ip nat
nft 'add chain ip nat postrouting { type nat hook postrouting priority 100 ; }'
nft add rule ip nat postrouting oifname "ens3" masquerade
sed -i '/cdrom:/s/^/#/' /etc/apt/sources.list
apt update && apt install -y openssh-server wget
```

### Волна 2: `HQ-RTR` и `BR-RTR`

#### На `HQ-RTR`:
```bash
systemctl stop NetworkManager
ip l set ens3 up; ip l set ens4 up; ip l set ens5 up
ip a add 172.16.1.2/28 dev ens3
ip a add 192.168.100.1/27 dev ens4
ip a add 192.168.200.1/28 dev ens5
ip r replace default via 172.16.1.1
sysctl -w net.ipv4.ip_forward=1
nft add table ip nat
nft 'add chain ip nat postrouting { type nat hook postrouting priority 100 ; }'
nft add rule ip nat postrouting oifname "ens3" masquerade
echo "nameserver 8.8.8.8" > /etc/resolv.conf
sed -i '/cdrom:/s/^/#/' /etc/apt/sources.list
apt update && apt install -y openssh-server
echo "PermitRootLogin yes" > /etc/ssh/sshd_config.d/00-bootstrap.conf
systemctl enable --now ssh && systemctl restart ssh
```

#### На `BR-RTR`:
```bash
systemctl stop NetworkManager
ip l set ens3 up; ip l set ens4 up
ip a add 172.16.2.2/28 dev ens3
ip a add 172.16.10.1/30 dev ens4

ip r replace default via 172.16.2.1        # в интернет (на ISP)
ip r replace 172.16.20.0/28 via 172.16.10.2 # обратный маршрут к BR-SRV (через BR-FW)

sysctl -w net.ipv4.ip_forward=1
nft add table ip nat
nft 'add chain ip nat postrouting { type nat hook postrouting priority 100 ; }'
nft add rule ip nat postrouting oifname "ens3" masquerade
echo "nameserver 8.8.8.8" > /etc/resolv.conf
sed -i '/cdrom:/s/^/#/' /etc/apt/sources.list
apt update && apt install -y openssh-server
echo "PermitRootLogin yes" > /etc/ssh/sshd_config.d/00-bootstrap.conf
systemctl enable --now ssh && systemctl restart ssh
```

### Волна 3: `BR-FW`, `HQ-SRV`, `HQ-CLI`

#### На `BR-FW`:
```bash
systemctl stop NetworkManager
ip l set ens3 up; ip l set ens4 up
ip a add 172.16.10.2/30 dev ens3
ip a add 172.16.20.1/28 dev ens4
ip r replace default via 172.16.10.1
sysctl -w net.ipv4.ip_forward=1
echo "nameserver 8.8.8.8" > /etc/resolv.conf
sed -i '/cdrom:/s/^/#/' /etc/apt/sources.list
apt update && apt install -y openssh-server
echo "PermitRootLogin yes" > /etc/ssh/sshd_config.d/00-bootstrap.conf
systemctl enable --now ssh && systemctl restart ssh
```

#### На `HQ-SRV`:
```bash
systemctl stop NetworkManager
ip l set ens3 up
ip a add 192.168.100.2/27 dev ens3
ip r replace default via 192.168.100.1
echo "nameserver 8.8.8.8" > /etc/resolv.conf
sed -i '/cdrom:/s/^/#/' /etc/apt/sources.list
apt update && apt install -y openssh-server
echo "PermitRootLogin yes" > /etc/ssh/sshd_config.d/00-bootstrap.conf
systemctl enable --now ssh && systemctl restart ssh
```

#### На `HQ-CLI`:
```bash
systemctl stop NetworkManager
ip l set ens3 up
ip a add 192.168.200.2/28 dev ens3
ip r replace default via 192.168.200.1
echo "nameserver 8.8.8.8" > /etc/resolv.conf
sed -i '/cdrom:/s/^/#/' /etc/apt/sources.list
apt update && apt install -y openssh-server
echo "PermitRootLogin yes" > /etc/ssh/sshd_config.d/00-bootstrap.conf
systemctl enable --now ssh && systemctl restart ssh
```

### Волна 4: `BR-SRV`
```bash
systemctl stop NetworkManager
ip l set ens3 up
ip a add 172.16.20.2/28 dev ens3
ip r replace default via 172.16.20.1
echo "nameserver 8.8.8.8" > /etc/resolv.conf
sed -i '/cdrom:/s/^/#/' /etc/apt/sources.list
apt update && apt install -y openssh-server
echo "PermitRootLogin yes" > /etc/ssh/sshd_config.d/00-bootstrap.conf
systemctl enable --now ssh && systemctl restart ssh
```

---

## ЧАСТЬ 2. Модуль 1 — Развёртывание виртуальной сетевой инфраструктуры (27 баллов)

*(Везде ниже часовой пояс указан `Asia/Krasnoyarsk`; если на площадке в задании задан другой регион, подставь его в `timedatectl set-timezone`.)*

### 1.1. Узел `ISP` (`isp.au-team.irpo`)

```bash
sed -i '/cdrom:/s/^/#/' /etc/apt/sources.list
hostnamectl set-hostname isp.au-team.irpo
timedatectl set-timezone Asia/Krasnoyarsk

cat >/etc/hosts <<'HOSTS'
127.0.0.1       localhost
172.16.1.1      isp.au-team.irpo isp
::1             localhost ip6-localhost ip6-loopback
HOSTS

apt-get update
DEBIAN_FRONTEND=noninteractive apt-get install -y nftables openssh-server sshpass curl wget dnsutils

# На ISP оставляем ens3 под DHCP NetworkManager, а ens4 и ens5 переводим в unmanaged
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

ip link set ens4 up
ip link set ens5 up
ip addr flush dev ens4
ip addr flush dev ens5
ip addr add 172.16.1.1/28 dev ens4
ip addr add 172.16.2.1/28 dev ens5

cat >/etc/sysctl.d/99-poks-forward.conf <<'SYS'
net.ipv4.ip_forward = 1
SYS
sysctl --system

cat >/etc/nftables.conf <<'NFT'
#!/usr/sbin/nft -f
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
```

**Проверка `ISP`:**
```bash
hostname && timedatectl show -p Timezone --value
ip -br -4 a
sysctl net.ipv4.ip_forward
nft list ruleset
```

---

### 1.2. Снятие MAC-адреса `HQ-CLI` (перед настройкой DHCP на `HQ-RTR`)

На **`HQ-CLI`** посмотри и запиши MAC-адрес интерфейса `ens3`:
```bash
cat /sys/class/net/ens3/address
```
*(Например: `50:4e:17:00:08:00` — подставь это значение вместо `<MAC_HQ_CLI>` в `/etc/dhcp/dhcpd.conf` на следующем шаге).*

---

### 1.3. Узел `HQ-RTR` (`hq-rtr.au-team.irpo`)

#### Шаг А. Имя хоста, пакеты, пользователь `net_admin`, `nftables` и конфиг `isc-dhcp-server`
```bash
systemctl stop NetworkManager
sed -i '/cdrom:/s/^/#/' /etc/apt/sources.list
hostnamectl set-hostname hq-rtr.au-team.irpo
timedatectl set-timezone Asia/Krasnoyarsk

cat >/etc/hosts <<'HOSTS'
127.0.0.1       localhost
192.168.100.1   hq-rtr.au-team.irpo hq-rtr
::1             localhost ip6-localhost ip6-loopback
HOSTS

echo "nameserver 8.8.8.8" >/etc/resolv.conf
apt-get update
DEBIAN_FRONTEND=noninteractive apt-get install -y \
    openvswitch-switch frr isc-dhcp-server nftables sudo openssh-server dnsutils curl

# Пользователь net_admin с беспарольным sudo
useradd -m -s /bin/bash net_admin 2>/dev/null || true
echo 'net_admin:P@ssw0rd' | chpasswd
usermod -aG sudo net_admin
echo 'net_admin ALL=(ALL:ALL) NOPASSWD: ALL' >/etc/sudoers.d/net_admin
chmod 0440 /etc/sudoers.d/net_admin

cat >/etc/sysctl.d/99-poks-forward.conf <<'SYS'
net.ipv4.ip_forward = 1
SYS
sysctl --system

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
systemctl enable --now nftables

cat >/etc/default/isc-dhcp-server <<'DHCPDEF'
INTERFACESv4="vlan200"
INTERFACESv6=""
DHCPDEF

# ВНИМАНИЕ: замени <MAC_HQ_CLI> на реальный MAC-адрес ens3 с HQ-CLI!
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
    hardware ethernet <MAC_HQ_CLI>;
    fixed-address 192.168.200.2;
}
DHCPCONF

dhcpd -t -cf /etc/dhcp/dhcpd.conf
```

#### Шаг Б. Мост Open vSwitch `hq-sw` (VLAN 100/200/999), GRE `tun1`, FRR OSPF MD5 и запуск DHCP
*(Выполняй прямо в консоли ВМ `HQ-RTR` в PNETLab, так как при переносе `ens4/ens5` в мост кратковременно переподнимаются интерфейсы)*:
```bash
systemctl disable --now NetworkManager 2>/dev/null || true
systemctl enable --now openvswitch-switch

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

# КРИТИЧНО: убираем старые IP с физических портов ens4/ens5/ens6 (иначе будут задвоенные IP!)
for p in ens4 ens5 ens6; do
    if ip link show "$p" >/dev/null 2>&1; then
        ip addr flush dev "$p"
        ip link set "$p" up
    fi
done
ip link set hq-sw up

ip link set ens3 up
ip addr flush dev ens3
ip addr add 172.16.1.2/28 dev ens3
ip route replace default via 172.16.1.1 dev ens3

ip link set vlan100 up && ip addr flush dev vlan100 && ip addr add 192.168.100.1/27 dev vlan100
ip link set vlan200 up && ip addr flush dev vlan200 && ip addr add 192.168.200.1/28 dev vlan200
ip link set vlan999 up && ip addr flush dev vlan999 && ip addr add 192.168.99.1/29 dev vlan999

ip tunnel del tun1 2>/dev/null || true
ip tunnel add tun1 mode gre local 172.16.1.2 remote 172.16.2.2 ttl 64
ip addr add 10.10.10.1/30 dev tun1
ip link set tun1 up

# Настройка FRR OSPF (router-id 1.1.1.1 + MD5 P@ssw0rd на tun1)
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

# Старт DHCP строго ПОСЛЕ поднятия vlan200
touch /var/lib/dhcp/dhcpd.leases
systemctl reset-failed isc-dhcp-server 2>/dev/null || true
systemctl enable --now isc-dhcp-server
systemctl restart isc-dhcp-server
```

**Проверка `HQ-RTR`:**
```bash
ovs-vsctl show
ip -br -4 a   # на ens4/ens5/ens6 адресов быть НЕ должно, IP только на ens3, vlan100, vlan200, vlan999, tun1
systemctl is-active openvswitch-switch frr isc-dhcp-server
```

---

### 1.4. Узел `BR-RTR` (`br-rtr.au-team.irpo`)

```bash
systemctl disable --now NetworkManager 2>/dev/null || true
sed -i '/cdrom:/s/^/#/' /etc/apt/sources.list
hostnamectl set-hostname br-rtr.au-team.irpo
timedatectl set-timezone Asia/Krasnoyarsk

cat >/etc/hosts <<'HOSTS'
127.0.0.1       localhost
172.16.10.1     br-rtr.au-team.irpo br-rtr
::1             localhost ip6-localhost ip6-loopback
HOSTS

echo "nameserver 8.8.8.8" >/etc/resolv.conf
apt-get update
DEBIAN_FRONTEND=noninteractive apt-get install -y frr nftables sudo openssh-server dnsutils curl

useradd -m -s /bin/bash net_admin 2>/dev/null || true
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

ip link set ens3 up && ip addr flush dev ens3 && ip addr add 172.16.2.2/28 dev ens3
ip route replace default via 172.16.2.1 dev ens3

ip link set ens4 up && ip addr flush dev ens4 && ip addr add 172.16.10.1/30 dev ens4
# Сохраняем временный маршрут к BR-SRV до запуска OSPF на BR-FW
ip route replace 172.16.20.0/28 via 172.16.10.2 dev ens4 2>/dev/null || true

ip tunnel del tun1 2>/dev/null || true
ip tunnel add tun1 mode gre local 172.16.2.2 remote 172.16.1.2 ttl 64
ip addr add 10.10.10.2/30 dev tun1
ip link set tun1 up

cat >/etc/sysctl.d/99-poks-forward.conf <<'SYS'
net.ipv4.ip_forward = 1
SYS
sysctl --system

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
```

**Проверка `BR-RTR`:**
```bash
ping -c 2 10.10.10.1
vtysh -c "show ip ospf neighbor"   # сосед 1.1.1.1 (HQ-RTR) должен перейти в Full
```

---

### 1.5. Узел `BR-FW` (`br-fw.au-team.irpo`)

```bash
systemctl disable --now NetworkManager 2>/dev/null || true
sed -i '/cdrom:/s/^/#/' /etc/apt/sources.list
hostnamectl set-hostname br-fw.au-team.irpo
timedatectl set-timezone Asia/Krasnoyarsk

cat >/etc/hosts <<'HOSTS'
127.0.0.1       localhost
172.16.20.1     br-fw.au-team.irpo br-fw
::1             localhost ip6-localhost ip6-loopback
HOSTS

echo "nameserver 8.8.8.8" >/etc/resolv.conf
apt-get update
DEBIAN_FRONTEND=noninteractive apt-get install -y frr nftables sudo openssh-server dnsutils curl python3

# Пользователь sshuser (UID 2027) для управления по Ansible с BR-SRV
useradd -m -u 2027 -s /bin/bash sshuser 2>/dev/null || true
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

ip link set ens3 up && ip addr flush dev ens3 && ip addr add 172.16.10.2/30 dev ens3
ip route replace default via 172.16.10.1 dev ens3
ip link set ens4 up && ip addr flush dev ens4 && ip addr add 172.16.20.1/28 dev ens4

cat >/etc/sysctl.d/99-poks-forward.conf <<'SYS'
net.ipv4.ip_forward = 1
SYS
sysctl --system

# ВАЖНО: на BR-FW НЕ должно быть masquerade/NAT!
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
```

После этого вернись на **`BR-RTR`**, удали временный статический маршрут и проверь оба соседства OSPF:
```bash
# Выполнить на BR-RTR:
ip route del 172.16.20.0/28 via 172.16.10.2 dev ens4 2>/dev/null || true
vtysh -c "show ip ospf neighbor"   # ОБА соседа (1.1.1.1 и 3.3.3.3) должны быть в Full!
vtysh -c "show ip route ospf"      # видны маршруты O>* 192.168.100.0/27, 192.168.200.0/28, 172.16.20.0/28
```

---

### 1.6. Узел `HQ-SRV` (`hq-srv.au-team.irpo` — `sshuser` UID 2027, `dnsmasq`, SSH `:2027`)

```bash
systemctl disable --now NetworkManager 2>/dev/null || true
sed -i '/cdrom:/s/^/#/' /etc/apt/sources.list
hostnamectl set-hostname hq-srv.au-team.irpo
timedatectl set-timezone Asia/Krasnoyarsk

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

ip link set ens3 up && ip addr flush dev ens3 && ip addr add 192.168.100.2/27 dev ens3
ip route replace default via 192.168.100.1 dev ens3

apt-get update
DEBIAN_FRONTEND=noninteractive apt-get install -y dnsmasq dnsutils sudo openssh-server curl python3

# Пользователь sshuser строго с UID 2027
useradd -m -u 2027 -s /bin/bash sshuser 2>/dev/null || usermod -u 2027 sshuser
echo 'sshuser:P@ssw0rd' | chpasswd
usermod -aG sudo sshuser
echo 'sshuser ALL=(ALL:ALL) NOPASSWD: ALL' >/etc/sudoers.d/sshuser
chmod 0440 /etc/sudoers.d/sshuser

# Настройка DNS dnsmasq (Таблица 1 A + PTR + проксирование SRV-подзон AD на BR-SRV 172.16.20.2)
systemctl disable --now systemd-resolved 2>/dev/null || true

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

# Защита SSH: порт 2027, только sshuser, MaxAuthTries 2, баннер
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
```

**Проверка `HQ-SRV`:**
```bash
id sshuser                           # uid=2027(sshuser)
ss -tln | grep -E ':22 |:2027 '      # слушается ТОЛЬКО :2027 (:22 закрыт)
dig +short @192.168.100.2 web.au-team.irpo A
dig +short @192.168.100.2 -x 192.168.100.2
dig +short @192.168.100.2 -x 172.16.20.2
```

---

### 1.7. Узел `BR-SRV` (`br-srv.au-team.irpo` — `sshuser` UID 2027, DNS, SSH `:2027`)

```bash
systemctl disable --now NetworkManager 2>/dev/null || true
sed -i '/cdrom:/s/^/#/' /etc/apt/sources.list
hostnamectl set-hostname br-srv.au-team.irpo
timedatectl set-timezone Asia/Krasnoyarsk

# КРИТИЧНО для Samba AD DC в Модуле 2: FQDN должен указывать на 172.16.20.2 (НЕ на 127.0.1.1!)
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

ip link set ens3 up && ip addr flush dev ens3 && ip addr add 172.16.20.2/28 dev ens3
ip route replace default via 172.16.20.1 dev ens3

echo "nameserver 8.8.8.8" >/etc/resolv.conf
apt-get update
DEBIAN_FRONTEND=noninteractive apt-get install -y sudo openssh-server dnsutils curl wget python3

useradd -m -u 2027 -s /bin/bash sshuser 2>/dev/null || usermod -u 2027 sshuser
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
```

**Проверка `BR-SRV`:**
```bash
id sshuser
ss -tln | grep -E ':22 |:2027 '
dig +short hq-srv.au-team.irpo   # 192.168.100.2 (через OSPF и GRE tun1!)
```

---

### 1.8. Узел `HQ-CLI` (`hq-cli.au-team.irpo` — перевод на DHCP) и DNS на роутерах

#### На `HQ-CLI`:
```bash
systemctl disable --now NetworkManager 2>/dev/null || true
sed -i '/cdrom:/s/^/#/' /etc/apt/sources.list
hostnamectl set-hostname hq-cli.au-team.irpo
timedatectl set-timezone Asia/Krasnoyarsk

cat >/etc/hosts <<'HOSTS'
127.0.0.1       localhost
192.168.200.2   hq-cli.au-team.irpo hq-cli
::1             localhost ip6-localhost ip6-loopback
HOSTS

apt-get update
DEBIAN_FRONTEND=noninteractive apt-get install -y sudo openssh-server dnsutils curl wget python3

useradd -m -u 2027 -s /bin/bash sshuser 2>/dev/null || useradd -m -s /bin/bash sshuser 2>/dev/null || true
echo 'sshuser:P@ssw0rd' | chpasswd
usermod -aG sudo sshuser
echo 'sshuser ALL=(ALL:ALL) NOPASSWD: ALL' >/etc/sudoers.d/sshuser
chmod 0440 /etc/sudoers.d/sshuser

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
ifup ens3 || systemctl restart networking

cat >/etc/resolv.conf <<'RES'
search au-team.irpo
nameserver 192.168.100.2
RES
```

#### На `HQ-RTR`, `BR-RTR` и `BR-FW` — переведи `/etc/resolv.conf` на корпоративный DNS `HQ-SRV`:
```bash
cat >/etc/resolv.conf <<'RES'
search au-team.irpo
nameserver 192.168.100.2
RES
```

**Проверка завершения Модуля 1 (с `HQ-CLI`):**
```bash
ip -4 a show ens3          # получен резервированный IP 192.168.200.2/28 по DHCP
ping -c 2 172.16.20.2      # связность HQ-CLI -> HQ-RTR -> GRE tun1 -> BR-RTR -> BR-FW -> BR-SRV
dig +short docker.au-team.irpo
```

---

## ЧАСТЬ 3. Модуль 2 — Настройка сетевых сервисов (24 балла)

### 2.1. Узел `ISP` — NTP-сервер `Chrony` (`stratum 5`)

```bash
DEBIAN_FRONTEND=noninteractive apt-get install -y chrony

sed -i 's/^[[:space:]]*pool /#pool /' /etc/chrony/chrony.conf
sed -i 's/^[[:space:]]*server /#server /' /etc/chrony/chrony.conf
sed -i 's|^[[:space:]]*sourcedir /run/chrony-dhcp|#sourcedir /run/chrony-dhcp|' /etc/chrony/chrony.conf

cat >>/etc/chrony/chrony.conf <<'NTP'
server ntp1.vniiftri.ru iburst prefer
local stratum 5
allow 0.0.0.0/0
NTP

systemctl enable --now chrony
systemctl restart chrony
chronyc makestep 2>/dev/null || true
```

**Проверка `ISP`:**
```bash
chronyc tracking
```

---

### 2.2. Узел `HQ-RTR` — Проброс портов DNAT (`8080 → 80` и `2027 → 2027`)

```bash
cat >/etc/resolv.conf <<'RES'
search au-team.irpo
nameserver 192.168.100.2
RES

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
        iifname "ens3" tcp dport 8080 dnat to 192.168.100.2:80
        iifname "ens3" tcp dport 2027 dnat to 192.168.100.2:2027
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
```

**Проверка `HQ-RTR`:**
```bash
nft list table ip nat
```

---

### 2.3. Узел `BR-RTR` — Клиент `Chrony` (`→ 172.16.2.1`) и DNAT (`8080` и `2027 → 172.16.20.2`)

```bash
DEBIAN_FRONTEND=noninteractive apt-get install -y chrony

sed -i 's/^[[:space:]]*pool /#pool /' /etc/chrony/chrony.conf
sed -i 's/^[[:space:]]*server /#server /' /etc/chrony/chrony.conf
sed -i 's|^[[:space:]]*sourcedir /run/chrony-dhcp|#sourcedir /run/chrony-dhcp|' /etc/chrony/chrony.conf
echo "server 172.16.2.1 iburst prefer" >>/etc/chrony/chrony.conf

systemctl enable --now chrony
systemctl restart chrony
chronyc makestep 2>/dev/null || true

cat >/etc/resolv.conf <<'RES'
search au-team.irpo
nameserver 192.168.100.2
RES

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
        iifname "ens3" tcp dport 8080 dnat to 172.16.20.2:8080
        iifname "ens3" tcp dport 2027 dnat to 172.16.20.2:2027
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
```

**Проверка `BR-RTR`:**
```bash
chronyc sources
nft list table ip nat
```

---

### 2.4. Узел `HQ-SRV` — Клиент `Chrony` (`→ 172.16.1.1`) и веб-приложение `Apache2 + PHP + MariaDB` (`Additional.iso`)

*(Если диск `Additional.iso` не подключён в виртуальный CD-ROM `/dev/sr0`, скачай его в `/root/Additional.iso` командой `wget --no-hsts -O /root/Additional.iso http://<IP_СЕРВЕРА>:8081/Additional.iso`).*

```bash
# 1. Клиент Chrony -> 172.16.1.1
DEBIAN_FRONTEND=noninteractive apt-get install -y chrony
sed -i 's/^[[:space:]]*pool /#pool /' /etc/chrony/chrony.conf
sed -i 's/^[[:space:]]*server /#server /' /etc/chrony/chrony.conf
sed -i 's|^[[:space:]]*sourcedir /run/chrony-dhcp|#sourcedir /run/chrony-dhcp|' /etc/chrony/chrony.conf
echo "server 172.16.1.1 iburst prefer" >>/etc/chrony/chrony.conf
systemctl enable --now chrony && systemctl restart chrony

# 2. Монтирование Additional.iso
mkdir -p /mnt/iso
mount -o ro /dev/sr0 /mnt/iso 2>/dev/null || mount -o loop,ro /root/Additional.iso /mnt/iso
ls -la /mnt/iso/web/

# 3. Установка Apache2 + PHP + MariaDB и развёртывание БД webdb
apt-get update
DEBIAN_FRONTEND=noninteractive apt-get install -y \
    apache2 mariadb-server mariadb-client php libapache2-mod-php php-mysql curl

systemctl enable --now mariadb
systemctl enable --now apache2

mariadb <<'SQL'
CREATE DATABASE IF NOT EXISTS webdb CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
CREATE USER IF NOT EXISTS 'web'@'localhost' IDENTIFIED BY 'P@ssw0rd';
ALTER USER 'web'@'localhost' IDENTIFIED BY 'P@ssw0rd';
GRANT ALL PRIVILEGES ON webdb.* TO 'web'@'localhost';
FLUSH PRIVILEGES;
SQL

mariadb webdb </mnt/iso/web/dump.sql

rm -f /var/www/html/index.html
cp -f /mnt/iso/web/index.php /var/www/html/index.php
cp -f /mnt/iso/web/logo.png /var/www/html/logo.png 2>/dev/null || true

sed -i \
    -e 's/^[$]servername[[:space:]]*=.*/\x24servername = "localhost";/' \
    -e 's/^[$]username[[:space:]]*=.*/\x24username = "web";/' \
    -e 's/^[$]password[[:space:]]*=.*/\x24password = "P@ssw0rd";/' \
    -e 's/^[$]dbname[[:space:]]*=.*/\x24dbname = "webdb";/' \
    /var/www/html/index.php

php -l /var/www/html/index.php
chown -R www-data:www-data /var/www/html
systemctl restart apache2
```

**Проверка `HQ-SRV`:**
```bash
chronyc sources
curl -fsS http://127.0.0.1/ | grep "DemoTest"
```

---

### 2.5. Узел `BR-SRV` — `Chrony`, контроллер домена `Samba AD DC`, `Docker testapp (:8080)` и `Ansible`

#### Шаг А. Клиент `Chrony` (`→ 172.16.2.1`)
```bash
DEBIAN_FRONTEND=noninteractive apt-get install -y chrony
sed -i 's/^[[:space:]]*pool /#pool /' /etc/chrony/chrony.conf
sed -i 's/^[[:space:]]*server /#server /' /etc/chrony/chrony.conf
sed -i 's|^[[:space:]]*sourcedir /run/chrony-dhcp|#sourcedir /run/chrony-dhcp|' /etc/chrony/chrony.conf
echo "server 172.16.2.1 iburst prefer" >>/etc/chrony/chrony.conf
systemctl enable --now chrony && systemctl restart chrony
```

#### Шаг Б. Контроллер домена `Samba AD DC` (`AU-TEAM.IRPO`, политика паролей, группа `hq`, `hquser1..5`)
```bash
cat >/etc/hosts <<'HOSTS'
127.0.0.1       localhost
172.16.20.2     br-srv.au-team.irpo br-srv
::1             localhost ip6-localhost ip6-loopback
HOSTS

apt-get update
DEBIAN_FRONTEND=noninteractive apt-get install -y \
    samba samba-ad-dc smbclient winbind krb5-user krb5-config attr acl dnsutils

systemctl disable --now systemd-resolved 2>/dev/null || true
systemctl stop smbd nmbd winbind samba-ad-dc 2>/dev/null || true
systemctl disable smbd nmbd winbind 2>/dev/null || true
systemctl mask smbd nmbd winbind 2>/dev/null || true

rm -f /etc/samba/smb.conf
rm -rf /var/lib/samba/private/* /var/lib/samba/sysvol/* /var/cache/samba/*

samba-tool domain provision \
    --use-rfc2307 \
    --realm="AU-TEAM.IRPO" \
    --domain="AU-TEAM" \
    --server-role=dc \
    --dns-backend=SAMBA_INTERNAL \
    --adminpass='P@ssw0rd' \
    --host-name=br-srv \
    --host-ip=172.16.20.2 \
    --option="dns forwarder = 192.168.100.2"

cp -f /var/lib/samba/private/krb5.conf /etc/krb5.conf
systemctl unmask samba-ad-dc 2>/dev/null || true
systemctl enable --now samba-ad-dc
systemctl restart samba-ad-dc

cat >/etc/resolv.conf <<'RES'
search au-team.irpo
nameserver 127.0.0.1
RES

sleep 3

# Политика паролей: минимальная длина 8, блокировка после 5 неудачных попыток
samba-tool domain passwordsettings set \
    --complexity=on \
    --min-pwd-length=8 \
    --account-lockout-threshold=5

# Группа hq и доменные пользователи hquser1..hquser5
samba-tool group add hq
for idx in 1 2 3 4 5; do
    samba-tool user create "hquser${idx}" 'P@ssw0rd'
    samba-tool group addmembers hq "hquser${idx}"
done

# Регистрация записей Таблицы 1 во внутреннем DNS Samba
samba-tool dns add 127.0.0.1 au-team.irpo hq-rtr A 192.168.100.1 -U 'administrator%P@ssw0rd'
samba-tool dns add 127.0.0.1 au-team.irpo br-rtr A 172.16.10.1  -U 'administrator%P@ssw0rd'
samba-tool dns add 127.0.0.1 au-team.irpo br-fw  A 172.16.20.1  -U 'administrator%P@ssw0rd'
samba-tool dns add 127.0.0.1 au-team.irpo hq-srv A 192.168.100.2 -U 'administrator%P@ssw0rd'
samba-tool dns add 127.0.0.1 au-team.irpo hq-cli A 192.168.200.2 -U 'administrator%P@ssw0rd'
samba-tool dns add 127.0.0.1 au-team.irpo web    A 172.16.1.1   -U 'administrator%P@ssw0rd'
samba-tool dns add 127.0.0.1 au-team.irpo docker A 172.16.2.1   -U 'administrator%P@ssw0rd'
```

#### Шаг В. Docker-приложение `testapp` (`:8080` из `Additional.iso`)
```bash
mkdir -p /mnt/iso
mount -o ro /dev/sr0 /mnt/iso 2>/dev/null || mount -o loop,ro /root/Additional.iso /mnt/iso

DEBIAN_FRONTEND=noninteractive apt-get install -y docker.io docker-compose-v2
systemctl enable --now docker

docker load -i /mnt/iso/docker/mariadb_latest.tar
docker load -i /mnt/iso/docker/site_latest.tar

mkdir -p /root/testapp
cp -f /mnt/iso/compose.yaml /root/testapp/compose.yaml
cd /root/testapp
docker compose up -d
```

#### Шаг Г. Настройка `Ansible` в `/etc/ansible` (5 управляемых узлов)
```bash
DEBIAN_FRONTEND=noninteractive apt-get install -y ansible sshpass

mkdir -p /etc/ansible
cat >/etc/ansible/ansible.cfg <<'CFG'
[defaults]
inventory = /etc/ansible/hosts
host_key_checking = False
interpreter_python = /usr/bin/python3
deprecation_warnings = False
action_warnings = False
timeout = 15

[ssh_connection]
ssh_args = -o ControlMaster=auto -o ControlPersist=60s -o PubkeyAuthentication=no -o PreferredAuthentications=password -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null
CFG

cat >/etc/ansible/hosts <<'INV'
[hq]
hq-rtr ansible_host=192.168.100.1 ansible_port=22 ansible_user=net_admin
hq-srv ansible_host=192.168.100.2 ansible_port=2027 ansible_user=sshuser
hq-cli ansible_host=192.168.200.2 ansible_port=22 ansible_user=sshuser

[br]
br-rtr ansible_host=172.16.10.1 ansible_port=22 ansible_user=net_admin
br-fw  ansible_host=172.16.10.2 ansible_port=22 ansible_user=sshuser

[all:vars]
ansible_password=P@ssw0rd
ansible_become_password=P@ssw0rd
ansible_python_interpreter=/usr/bin/python3
INV
chmod 0600 /etc/ansible/hosts
```

**Проверка `BR-SRV`:**
```bash
samba-tool domain passwordsettings show
samba-tool group listmembers hq
curl -sI http://127.0.0.1:8080/ | head -n 5
ansible all -m ping   # 5 ответов "ping": "pong" без единого WARNING
```

---

### 2.6. Узел `HQ-CLI` — `Chrony`, ввод в домен `au-team.irpo`, `sudoers` и Яндекс Браузер

```bash
# 1. Клиент Chrony -> 172.16.1.1
DEBIAN_FRONTEND=noninteractive apt-get install -y chrony
sed -i 's/^[[:space:]]*pool /#pool /' /etc/chrony/chrony.conf
sed -i 's/^[[:space:]]*server /#server /' /etc/chrony/chrony.conf
sed -i 's|^[[:space:]]*sourcedir /run/chrony-dhcp|#sourcedir /run/chrony-dhcp|' /etc/chrony/chrony.conf
echo "server 172.16.1.1 iburst prefer" >>/etc/chrony/chrony.conf
systemctl enable --now chrony && systemctl restart chrony

# 2. Ввод в домен Active Directory au-team.irpo
cat >/etc/resolv.conf <<'RES'
search au-team.irpo
nameserver 192.168.100.2
RES

apt-get update
DEBIAN_FRONTEND=noninteractive apt-get install -y \
    realmd sssd sssd-tools libnss-sss libpam-sss adcli samba-common-bin \
    oddjob oddjob-mkhomedir packagekit krb5-user curl gpg ca-certificates

cat >/etc/krb5.conf <<'KRB'
[libdefaults]
    default_realm = AU-TEAM.IRPO
    dns_lookup_realm = false
    dns_lookup_kdc = true
    rdns = false

[realms]
    AU-TEAM.IRPO = {
        kdc = br-srv.au-team.irpo
        admin_server = br-srv.au-team.irpo
    }

[domain_realm]
    .au-team.irpo = AU-TEAM.IRPO
    au-team.irpo = AU-TEAM.IRPO
KRB

echo 'P@ssw0rd' | realm join --user=administrator au-team.irpo

pam-auth-update --enable mkhomedir
realm permit --all
systemctl enable --now sssd
systemctl restart sssd

# 3. Ограниченный sudo для доменной группы hq (только cat, grep, id)
cat >/etc/sudoers.d/hq-users <<'SUDO'
%hq@au-team.irpo ALL=(ALL) /usr/bin/cat, /usr/bin/grep, /usr/bin/id
%hq ALL=(ALL) /usr/bin/cat, /usr/bin/grep, /usr/bin/id
SUDO
chmod 0440 /etc/sudoers.d/hq-users
visudo -cf /etc/sudoers.d/hq-users

# 4. Установка Яндекс Браузера
install -d -m 0755 /etc/apt/keyrings
curl -fsSL https://repo.yandex.ru/yandex-browser/YANDEX-BROWSER-KEY.GPG \
    | gpg --dearmor --yes -o /etc/apt/keyrings/yandex-browser.gpg
chmod a+r /etc/apt/keyrings/yandex-browser.gpg
echo "deb [arch=amd64 signed-by=/etc/apt/keyrings/yandex-browser.gpg] https://repo.yandex.ru/yandex-browser/deb stable main" \
    >/etc/apt/sources.list.d/yandex-browser.list
apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y yandex-browser-stable
```

**Проверка `HQ-CLI` и сквозного DNAT с `ISP`:**
```bash
# На HQ-CLI:
realm list
id hquser1@au-team.irpo
sudo -l -U hquser1@au-team.irpo
dpkg -s yandex-browser-stable | grep Status

# На ISP (проверка проброса портов DNAT на HQ-RTR и BR-RTR):
curl -fsS http://172.16.1.2:8080/ | grep "DemoTest"
curl -sI http://172.16.2.2:8080/ | head -n 5
ssh -p 2027 sshuser@172.16.1.2
ssh -p 2027 sshuser@172.16.2.2
```

*(Также не забудь удалить временный файл `/etc/ssh/sshd_config.d/00-bootstrap.conf` на `HQ-RTR`, `BR-RTR`, `BR-FW` и `HQ-CLI`: `rm -f /etc/ssh/sshd_config.d/00-bootstrap.conf && systemctl reload ssh`).*

---

## ЧАСТЬ 4. Чеклист финальной приёмки на 51 балл (26 проверок)

| № | Узел | Критерий приёмки | Команда ручной проверки |
|---:|---|---|---|
| 1 | `ISP` | FQDN `isp.au-team.irpo` и часовой пояс | `hostname && timedatectl show -p Timezone --value` |
| 2 | `HQ-RTR` | FQDN `hq-rtr.au-team.irpo` и часовой пояс | `hostname && timedatectl show -p Timezone --value` |
| 3 | `BR-RTR` | FQDN `br-rtr.au-team.irpo` и часовой пояс | `hostname && timedatectl show -p Timezone --value` |
| 4 | `BR-FW` | FQDN `br-fw.au-team.irpo` и часовой пояс | `hostname && timedatectl show -p Timezone --value` |
| 5 | `HQ-SRV` | FQDN `hq-srv.au-team.irpo` и часовой пояс | `hostname && timedatectl show -p Timezone --value` |
| 6 | `BR-SRV` | FQDN `br-srv.au-team.irpo` и часовой пояс | `hostname && timedatectl show -p Timezone --value` |
| 7 | `HQ-CLI` | FQDN `hq-cli.au-team.irpo` и часовой пояс | `hostname && timedatectl show -p Timezone --value` |
| 8 | `ISP` | `net.ipv4.ip_forward = 1` и PAT `masquerade` на `ens3` | `sysctl net.ipv4.ip_forward && nft list ruleset` |
| 9 | `HQ-RTR` | Мост OVS `hq-sw` + SVI `vlan100(/27)`, `vlan200(/28)`, `vlan999(/29)` | `ovs-vsctl show && ip -4 -br a` |
| 10 | `HQ-RTR` | Отсутствие задвоенных IP на физических портах `ens4/ens5/ens6` | `ip -4 -o a show ens4; ip -4 -o a show ens5; ip -4 -o a show ens6` *(пусто)* |
| 11 | `HQ-RTR` ↔ `BR-RTR` | GRE-туннель `tun1` (`10.10.10.1/30` ↔ `10.10.10.2/30`) работает | `ip -4 a show tun1 && ping -c 2 10.10.10.2` |
| 12 | `HQ-RTR`, `BR-RTR`, `BR-FW` | Соседства FRR OSPF `1.1.1.1 ↔ 2.2.2.2 ↔ 3.3.3.3` в `Full` + MD5 | `vtysh -c "show ip ospf neighbor" && grep message-digest /etc/frr/frr.conf` |
| 13 | `BR-FW` | Сети `/30` + `/28`, **без лишнего NAT**, `/etc/resolv.conf → 192.168.100.2` | `ip -4 -br a && nft list ruleset && cat /etc/resolv.conf` |
| 14 | `HQ-CLI` | DHCP-резервация `192.168.200.2/28` на `ens3` и L3-связность с `BR-SRV` | `grep dhcp /etc/network/interfaces && ip -4 a show ens3 && ping -c 2 172.16.20.2` |
| 15 | `HQ-RTR`, `BR-RTR` | Пользователь `net_admin` создан и имеет `sudo` | `id net_admin && sudo -l -U net_admin` |
| 16 | `HQ-SRV` | `sshuser` (`UID 2027`), SSH только на `:2027` (`:22` закрыт) и баннер `Authorized access only` | `id -u sshuser && ss -tln && cat /etc/ssh_banner` |
| 17 | `BR-SRV` | `sshuser` (`UID 2027`), SSH только на `:2027` (`:22` закрыт) и баннер `Authorized access only` | `id -u sshuser && ss -tln && cat /etc/ssh_banner` |
| 18 | `HQ-SRV` (`dnsmasq`) | Все 8 прямых A-записей и 2 обратные PTR-записи Таблицы 1 разрешаются с `HQ-CLI` | `for h in hq-rtr br-rtr br-fw hq-srv hq-cli br-srv web docker; do dig +short @192.168.100.2 $h.au-team.irpo; done && dig +short @192.168.100.2 -x 192.168.100.2 && dig +short @192.168.100.2 -x 172.16.20.2` |
| 19 | `ISP` + клиенты | `Chrony`: `ISP` раздаёт `local stratum 5`, клиенты `HQ-SRV`/`HQ-CLI` → `172.16.1.1`, `BR-RTR`/`BR-SRV` → `172.16.2.1` | `chronyc tracking` *(на ISP)*; `chronyc sources` *(на клиентах)* |
| 20 | `BR-SRV` | `Samba AD DC` активен, политика паролей (`min length = 8`, `lockout = 5`), `hquser1..5` в группе `hq` | `systemctl is-active samba-ad-dc && samba-tool domain passwordsettings show && samba-tool group listmembers hq` |
| 21 | `HQ-CLI` | Введён в домен `au-team.irpo`, вход `hquser1@au-team.irpo`, `sudo` только `/usr/bin/cat`, `/usr/bin/grep`, `/usr/bin/id` | `realm list && id hquser1@au-team.irpo && sudo -l -U hquser1@au-team.irpo` |
| 22 | `BR-SRV` | `Ansible` (`/etc/ansible`): `ansible all -m ping` выдаёт `5/5 pong` без `WARNING` | `ansible all -m ping` |
| 23 | `HQ-SRV` | Веб-приложение `Apache2 + PHP + MariaDB (webdb)` отдаёт HTTP 200 со строкой `DemoTest` | `curl -fsS http://127.0.0.1/ \| grep DemoTest` |
| 24 | `BR-SRV` | Docker-стек `testapp` (`compose.yaml` на `:8080`) запущен и отвечает HTTP 200/302 | `docker ps && curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:8080/` |
| 25 | `ISP` → `HQ-RTR` / `BR-RTR` | Проброс портов DNAT работает снаружи: `172.16.1.2:8080/:2027` и `172.16.2.2:8080/:2027` | `curl -fsS http://172.16.1.2:8080/ \| grep DemoTest && curl -sI http://172.16.2.2:8080/ && nc -zv 172.16.1.2 2027 && nc -zv 172.16.2.2 2027` |
| 26 | `HQ-CLI` | Установлен пакет Яндекс Браузера (`yandex-browser-stable`) | `dpkg -s yandex-browser-stable \| grep Status` |
