# shellcheck shell=bash
# ==============================================================================
# 30_mod2.sh — Модуль 2: Настройка сетевых сервисов (24 балла)
# Все команды настройки вводятся вживую в открытые терминалы всех ВМ.
# ==============================================================================

mod2_configure_isp_chrony() {
    log_stage "[М2 | 1/7] Настройка Chrony NTP-сервера на ISP (stratum 5, allow 0.0.0.0/0)"
    ssh_run_root isp <<'EOF'
if [[ -f /etc/chrony/chrony.conf && ! -f /etc/chrony/chrony.conf.orig ]]; then
    cp -a /etc/chrony/chrony.conf /etc/chrony/chrony.conf.orig
fi
sed -i '/# POKS_NTP_BEGIN/,/# POKS_NTP_END/d' /etc/chrony/chrony.conf 2>/dev/null || true
EOF

    tty_run_node --timeout 300 isp <<'EOF'
DEBIAN_FRONTEND=noninteractive apt-get install -y -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" chrony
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

    ssh_run_root isp <<'EOF'
systemctl is-active --quiet chrony
grep -q '^local stratum 5' /etc/chrony/chrony.conf
EOF
    log_ok "ISP Chrony (stratum 5) настроен и активен"
}

configure_chrony_client() {
    local node="$1"
    local ntp_srv="$2"

    ssh_run_root "$node" <<'EOF'
if [[ -f /etc/chrony/chrony.conf && ! -f /etc/chrony/chrony.conf.orig ]]; then
    cp -a /etc/chrony/chrony.conf /etc/chrony/chrony.conf.orig
fi
sed -i '/# POKS_NTP_BEGIN/,/# POKS_NTP_END/d' /etc/chrony/chrony.conf 2>/dev/null || true
EOF

    tty_run_node --timeout 300 "$node" "__NTP_SRV__=${ntp_srv}" <<'EOF'
DEBIAN_FRONTEND=noninteractive apt-get install -y -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" chrony
sed -i '/^server 172\.16\./d' /etc/chrony/chrony.conf
sed -i 's/^[[:space:]]*pool /#pool /; s/^[[:space:]]*server /#server /; s|^[[:space:]]*sourcedir /run/chrony-dhcp|#sourcedir /run/chrony-dhcp|' /etc/chrony/chrony.conf
echo "server __NTP_SRV__ iburst prefer" >>/etc/chrony/chrony.conf
systemctl enable --now chrony
systemctl restart chrony
chronyc makestep 2>/dev/null || true
EOF
}

mod2_configure_hq_rtr_dnat() {
    log_stage "[М2 | 2/7] Настройка HQ-RTR (resolv.conf -> 192.168.100.2, DNAT 8080->80 и 2027->2027)"
    tty_run_node --timeout 120 hq-rtr <<'EOF'
cat >/etc/resolv.conf <<'RES'
search au-team.irpo
nameserver 192.168.100.2
RES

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
EOF

    ssh_run_root hq-rtr <<'EOF'
nat_out="$(nft list table ip nat)"
grep -q '192.168.100.2:80' <<<"$nat_out"
grep -q '192.168.100.2:2027' <<<"$nat_out"
EOF
    log_ok "HQ-RTR: DNS -> ${IP_HQSRV}, DNAT tcp/8080->192.168.100.2:80 и tcp/2027->192.168.100.2:2027 включён"
}

mod2_configure_br_rtr_dnat_ntp() {
    log_stage "[М2 | 3/7] Настройка BR-RTR (resolv.conf -> 192.168.100.2, Chrony -> 172.16.2.1, DNAT 8080 и 2027)"
    configure_chrony_client br-rtr "$IP_ISP_BR"

    tty_run_node --timeout 120 br-rtr <<'EOF'
cat >/etc/resolv.conf <<'RES'
search au-team.irpo
nameserver 192.168.100.2
RES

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
EOF

    ssh_run_root br-rtr <<'EOF'
systemctl is-active --quiet chrony
nat_out="$(nft list table ip nat)"
grep -q '172.16.20.2:8080' <<<"$nat_out"
grep -q '172.16.20.2:2027' <<<"$nat_out"
EOF
    log_ok "BR-RTR: Chrony -> ${IP_ISP_BR}, DNS -> ${IP_HQSRV}, DNAT tcp/8080 и tcp/2027 -> 172.16.20.2 включён"
}

mod2_configure_br_fw_dns() {
    log_stage "[М2 | 4/7] Настройка BR-FW (перевод /etc/resolv.conf на 192.168.100.2)"
    tty_run_node --timeout 60 br-fw <<'EOF'
cat >/etc/resolv.conf <<'RES'
search au-team.irpo
nameserver 192.168.100.2
RES
EOF
    log_ok "BR-FW: /etc/resolv.conf переведён на ${IP_HQSRV} (${DOMAIN_LOWER})"
}

mod2_configure_hq_srv_web() {
    log_stage "[М2 | 5/7] Настройка HQ-SRV (Chrony -> 172.16.1.1, Apache2 + PHP + MariaDB webdb из Additional.iso)"
    configure_chrony_client hq-srv "$IP_ISP_HQ"
    stage_web_assets_to_hqsrv

    tty_run_node --timeout 600 hq-srv <<'EOF'
DEBIAN_FRONTEND=noninteractive apt-get update
DEBIAN_FRONTEND=noninteractive apt-get install -y -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" apache2 mariadb-server mariadb-client php libapache2-mod-php php-mysql curl

systemctl enable --now mariadb
systemctl enable --now apache2

mariadb <<'SQL'
DROP DATABASE IF EXISTS webdb;
CREATE DATABASE webdb CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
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
EOF

    ssh_run_root hq-srv <<'EOF'
systemctl is-active --quiet chrony
page_html="$(curl -fsS http://127.0.0.1/)"
grep -q "DemoTest" <<<"$page_html"
EOF
    log_ok "HQ-SRV: Chrony активен, веб-приложение Apache + MariaDB (webdb / DemoTest) отвечает HTTP 200"
}

mod2_configure_br_srv_services() {
    log_stage "[М2 | 6/7] Настройка BR-SRV (Chrony, Samba AD DC ${DOMAIN_REALM}, Docker testapp :8080, Ansible)"
    configure_chrony_client br-srv "$IP_ISP_BR"

    log_info "Живое развёртывание контроллера домена Samba AD DC (${DOMAIN_REALM}) в терминале BR-SRV..."
    local already_dc
    already_dc="$(ssh_run_root br-srv "REALM=${DOMAIN_REALM}" "DOM_SHORT=${DOMAIN_SHORT}" <<'EOF'
if systemctl is-active --quiet samba-ad-dc 2>/dev/null \
    && samba-tool domain level show >/dev/null 2>&1 \
    && grep -qi "$REALM" /etc/samba/smb.conf 2>/dev/null \
    && grep -qi "$DOM_SHORT" /etc/samba/smb.conf 2>/dev/null; then
    echo "1"
else
    echo "0"
fi
EOF
)"

    if [[ "$already_dc" == "0" ]]; then
        tty_run_node --timeout 600 br-srv <<'EOF'
cat >/etc/hosts <<'HOSTS'
127.0.0.1       localhost
172.16.20.2     br-srv.au-team.irpo br-srv
::1             localhost ip6-localhost ip6-loopback
HOSTS

DEBIAN_FRONTEND=noninteractive apt-get update
DEBIAN_FRONTEND=noninteractive apt-get install -y -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" samba samba-ad-dc smbclient winbind krb5-user krb5-config attr acl dnsutils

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
EOF
    fi

    ssh_run_root br-srv <<'EOF'
for _ in $(seq 1 25); do
    if samba-tool domain level show >/dev/null 2>&1; then
        break
    fi
    sleep 1
done
EOF

    tty_run_node --timeout 300 br-srv <<'EOF'
cat >/etc/resolv.conf <<'RES'
search au-team.irpo
nameserver 127.0.0.1
RES

samba-tool domain passwordsettings set --complexity=on --min-pwd-length=8 --account-lockout-threshold=5

samba-tool group show hq >/dev/null 2>&1 || samba-tool group add hq
for idx in 1 2 3 4 5; do samba-tool user show "hquser${idx}" >/dev/null 2>&1 || samba-tool user create "hquser${idx}" 'P@ssw0rd'; samba-tool group addmembers hq "hquser${idx}" 2>/dev/null || true; done

samba-tool dns add 127.0.0.1 au-team.irpo hq-rtr A 192.168.100.1 -U 'administrator%P@ssw0rd' 2>/dev/null || true
samba-tool dns add 127.0.0.1 au-team.irpo br-rtr A 172.16.10.1  -U 'administrator%P@ssw0rd' 2>/dev/null || true
samba-tool dns add 127.0.0.1 au-team.irpo br-fw  A 172.16.20.1  -U 'administrator%P@ssw0rd' 2>/dev/null || true
samba-tool dns add 127.0.0.1 au-team.irpo hq-srv A 192.168.100.2 -U 'administrator%P@ssw0rd' 2>/dev/null || true
samba-tool dns add 127.0.0.1 au-team.irpo hq-cli A 192.168.200.2 -U 'administrator%P@ssw0rd' 2>/dev/null || true
samba-tool dns add 127.0.0.1 au-team.irpo web    A 172.16.1.1   -U 'administrator%P@ssw0rd' 2>/dev/null || true
samba-tool dns add 127.0.0.1 au-team.irpo docker A 172.16.2.1   -U 'administrator%P@ssw0rd' 2>/dev/null || true
EOF

    ssh_run_root br-srv <<'EOF'
systemctl is-active --quiet samba-ad-dc
[[ "$(samba-tool group listmembers hq | wc -l)" -ge 5 ]]
EOF
    log_ok "BR-SRV: Samba AD DC (${DOMAIN_REALM}), группа hq и hquser1..hquser5 настроены"

    log_info "Живое развёртывание Docker-приложения testapp (:8080) в терминале BR-SRV..."
    stage_docker_assets_to_brsrv
    tty_run_node --timeout 600 br-srv <<'EOF'
DEBIAN_FRONTEND=noninteractive apt-get install -y -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" docker.io docker-compose-v2 || DEBIAN_FRONTEND=noninteractive apt-get install -y -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" docker.io docker-compose
systemctl enable --now docker

docker load -i /mnt/iso/docker/mariadb_latest.tar
docker load -i /mnt/iso/docker/site_latest.tar

mkdir -p /root/testapp
cp -f /mnt/iso/compose.yaml /root/testapp/compose.yaml
cd /root/testapp && (docker compose up -d || docker-compose up -d) && cd ~
EOF

    ssh_run_root br-srv <<'EOF'
ok_http=0
for _ in $(seq 1 30); do
    code="$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:8080/ || true)"
    if [[ "$code" =~ ^(200|301|302)$ ]]; then
        ok_http=1
        break
    fi
    sleep 2
done
((ok_http == 1)) || { echo "Docker testapp (:8080) не ответил HTTP 200/302 за 60 сек" >&2; exit 1; }
EOF
    log_ok "BR-SRV: Docker-стек testapp (:8080) запущен и отвечает"

    log_info "Живая настройка Ansible (/etc/ansible) в терминале BR-SRV..."
    tty_run_node --timeout 300 br-srv <<'EOF'
DEBIAN_FRONTEND=noninteractive apt-get install -y -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" ansible sshpass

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
EOF
    ssh_run_root br-srv "BRRTR_IP=${IP_BRRTR_LAN}" <<'EOF'
grep -Fq "$BRRTR_IP" /etc/ansible/hosts
EOF
    log_ok "BR-SRV: Ansible сконфигурирован в /etc/ansible"
}

mod2_configure_hq_cli_domain_browser() {
    log_stage "[М2 | 7/7] Настройка HQ-CLI (Chrony, ввод в домен ${DOMAIN_LOWER}, sudoers для hq, Яндекс Браузер)"
    ssh_run_root hq-cli <<'EOF'
rm -f /etc/apt/sources.list.d/*yandex* /etc/apt/keyrings/yandex-browser.gpg
EOF
    configure_chrony_client hq-cli "$IP_ISP_HQ"

    tty_run_node --timeout 600 hq-cli <<'EOF'
cat >/etc/resolv.conf <<'RES'
search au-team.irpo
nameserver 192.168.100.2
RES

DEBIAN_FRONTEND=noninteractive apt-get update
DEBIAN_FRONTEND=noninteractive apt-get install -y -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" realmd sssd sssd-tools libnss-sss libpam-sss adcli samba-common-bin oddjob oddjob-mkhomedir packagekit krb5-user curl gpg ca-certificates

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

realm list 2>/dev/null | grep -i 'au-team.irpo' >/dev/null || echo 'P@ssw0rd' | realm join --user=administrator au-team.irpo || echo 'P@ssw0rd' | realm join --membership-software=adcli --user=administrator au-team.irpo

DEBIAN_FRONTEND=noninteractive pam-auth-update --package --enable mkhomedir
realm permit --all
systemctl enable --now sssd
systemctl restart sssd

cat >/etc/sudoers.d/hq-users <<'SUDO'
%hq@au-team.irpo ALL=(ALL) /usr/bin/cat, /usr/bin/grep, /usr/bin/id
%hq ALL=(ALL) /usr/bin/cat, /usr/bin/grep, /usr/bin/id
SUDO

chmod 0440 /etc/sudoers.d/hq-users
visudo -cf /etc/sudoers.d/hq-users
EOF

    ssh_run_root hq-cli <<'EOF'
ok_id=0
for _ in $(seq 1 15); do
    if id "hquser1@au-team.irpo" >/dev/null 2>&1; then
        ok_id=1
        break
    fi
    sss_cache -E >/dev/null 2>&1 || true
    sleep 2
done
((ok_id == 1)) || { echo "SSSD на HQ-CLI не разрешил пользователя hquser1@au-team.irpo" >&2; exit 1; }
EOF

    if [[ "$SKIP_BROWSER" == "0" ]]; then
        log_info "Живая установка Яндекс Браузера в терминале HQ-CLI..."
        tty_run_node --timeout 900 hq-cli <<'EOF'
rm -f /etc/apt/sources.list.d/*yandex* /etc/apt/keyrings/yandex-browser.gpg
install -d -m 0755 /usr/share/keyrings
curl -fsSL https://repo.yandex.ru/yandex-browser/YANDEX-BROWSER-KEY.GPG | gpg --dearmor --yes -o /usr/share/keyrings/yandex-browser.gpg
chmod a+r /usr/share/keyrings/yandex-browser.gpg
echo "deb [arch=amd64 signed-by=/usr/share/keyrings/yandex-browser.gpg] https://repo.yandex.ru/yandex-browser/deb stable main" >/etc/apt/sources.list.d/yandex-browser.list
DEBIAN_FRONTEND=noninteractive apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y yandex-browser-stable || true
EOF

        ssh_run_root hq-cli <<'EOF'
if ! dpkg -s yandex-browser-stable >/dev/null 2>&1; then
    wget --no-hsts -q -O /tmp/yandex.deb "https://browser.yandex.ru/download?os=linux&package=deb&x64=1"
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq /tmp/yandex.deb
    rm -f /tmp/yandex.deb
fi
dpkg -s yandex-browser-stable >/dev/null 2>&1
EOF
    fi
    log_ok "HQ-CLI введён в домен ${DOMAIN_LOWER}, права sudo настроены (cat, grep, id)"
}

mod2_verify_ansible_ping() {
    log_info "Живой прогон Ansible (ansible all -m ping) в терминале BR-SRV..."
    tty_run_node --timeout 120 br-srv <<'EOF'
ansible all -m ping
EOF

    ssh_run_root br-srv <<'EOF'
out="$(ansible all -m ping 2>&1)"
pong_cnt="$(grep -c '"ping": "pong"' <<<"$out" || true)"
((pong_cnt == 5)) || { echo "Ожидалось 5 ответов pong, получено: ${pong_cnt}" >&2; exit 1; }
if grep -qi 'WARNING' <<<"$out"; then
    echo "Обнаружены предупреждения WARNING в выводе Ansible!" >&2; exit 1
fi
EOF
    log_ok "Ansible на BR-SRV: 5/5 узлов ответили pong без предупреждений"
}

run_module_2() {
    log_stage "СТАРТ МОДУЛЯ 2 (24 балла)"

    should_run_node isp    && mod2_configure_isp_chrony
    should_run_node hq-rtr && mod2_configure_hq_rtr_dnat
    should_run_node br-rtr && mod2_configure_br_rtr_dnat_ntp
    should_run_node br-fw  && mod2_configure_br_fw_dns
    should_run_node hq-srv && mod2_configure_hq_srv_web
    should_run_node br-srv && mod2_configure_br_srv_services
    should_run_node hq-cli && mod2_configure_hq_cli_domain_browser

    if [[ -z "$ONLY_NODE" || "$ONLY_NODE" == "br-srv" ]]; then
        mod2_verify_ansible_ping
    fi

    log_ok "МОДУЛЬ 2 УСПЕШНО ЗАВЕРШЁН"
}
