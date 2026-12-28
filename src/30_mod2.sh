# shellcheck shell=bash
# ==============================================================================
# 30_mod2.sh — Модуль 2: Настройка сетевых сервисов (24 балла)
# ==============================================================================

mod2_configure_isp_chrony() {
    log_stage "[М2 | 1/7] Настройка Chrony NTP-сервера на ISP (stratum 5, allow 0.0.0.0/0)"
    ssh_run_root isp <<'EOF'
DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
    -o Dpkg::Options::="--force-confdef" \
    -o Dpkg::Options::="--force-confold" \
    chrony

if [[ ! -f /etc/chrony/chrony.conf.poks.bak ]]; then
    cp -a /etc/chrony/chrony.conf /etc/chrony/chrony.conf.poks.bak
fi

sed -i '/# POKS_NTP_BEGIN/,/# POKS_NTP_END/d' /etc/chrony/chrony.conf
sed -i 's/^[[:space:]]*pool /#pool /' /etc/chrony/chrony.conf
sed -i 's/^[[:space:]]*server /#server /' /etc/chrony/chrony.conf
sed -i 's|^[[:space:]]*sourcedir /run/chrony-dhcp|#sourcedir /run/chrony-dhcp|' /etc/chrony/chrony.conf

cat >>/etc/chrony/chrony.conf <<'NTP'
# POKS_NTP_BEGIN
server ntp1.vniiftri.ru iburst prefer
local stratum 5
allow 0.0.0.0/0
# POKS_NTP_END
NTP

systemctl enable --now chrony
systemctl restart chrony
sleep 2
chronyc makestep >/dev/null 2>&1 || true
EOF
    log_ok "ISP Chrony (stratum 5) активен"
}

configure_chrony_client() {
    local node="$1"
    local ntp_srv="$2"
    ssh_run_root "$node" "NTP_SRV=${ntp_srv}" <<'EOF'
DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
    -o Dpkg::Options::="--force-confdef" \
    -o Dpkg::Options::="--force-confold" \
    chrony

if [[ ! -f /etc/chrony/chrony.conf.poks.bak ]]; then
    cp -a /etc/chrony/chrony.conf /etc/chrony/chrony.conf.poks.bak
fi

sed -i '/# POKS_NTP_BEGIN/,/# POKS_NTP_END/d' /etc/chrony/chrony.conf
sed -i 's/^[[:space:]]*pool /#pool /' /etc/chrony/chrony.conf
sed -i 's/^[[:space:]]*server /#server /' /etc/chrony/chrony.conf
sed -i 's|^[[:space:]]*sourcedir /run/chrony-dhcp|#sourcedir /run/chrony-dhcp|' /etc/chrony/chrony.conf

cat >>/etc/chrony/chrony.conf <<NTP
# POKS_NTP_BEGIN
server ${NTP_SRV} iburst prefer
# POKS_NTP_END
NTP

systemctl enable --now chrony
systemctl restart chrony
sleep 1
chronyc makestep >/dev/null 2>&1 || true
EOF
}

mod2_configure_hq_rtr_dnat() {
    log_stage "[М2 | 2/7] Настройка HQ-RTR (resolv.conf -> 192.168.100.2, DNAT 8080->80 и 2027->2027)"
    ssh_run_root hq-rtr "DNS_IP=${IP_HQSRV}" "DOM=${DOMAIN_LOWER}" <<'EOF'
cat >/etc/resolv.conf <<RES
search ${DOM}
nameserver ${DNS_IP}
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
systemctl enable --now nftables >/dev/null 2>&1 || true
EOF
    log_ok "HQ-RTR: DNS -> ${IP_HQSRV}, DNAT tcp/8080->192.168.100.2:80 и tcp/2027->192.168.100.2:2027 включён"
}

mod2_configure_br_rtr_dnat_ntp() {
    log_stage "[М2 | 3/7] Настройка BR-RTR (resolv.conf -> 192.168.100.2, Chrony -> 172.16.2.1, DNAT 8080 и 2027)"
    configure_chrony_client br-rtr "$IP_ISP_BR"

    ssh_run_root br-rtr "DNS_IP=${IP_HQSRV}" "DOM=${DOMAIN_LOWER}" <<'EOF'
cat >/etc/resolv.conf <<RES
search ${DOM}
nameserver ${DNS_IP}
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
systemctl enable --now nftables >/dev/null 2>&1 || true
EOF
    log_ok "BR-RTR: Chrony -> ${IP_ISP_BR}, DNS -> ${IP_HQSRV}, DNAT tcp/8080 и tcp/2027 -> 172.16.20.2 включён"
}

mod2_configure_br_fw_dns() {
    log_stage "[М2 | 4/7] Настройка BR-FW (перевод /etc/resolv.conf на 192.168.100.2)"
    ssh_run_root br-fw "DNS_IP=${IP_HQSRV}" "DOM=${DOMAIN_LOWER}" <<'EOF'
cat >/etc/resolv.conf <<RES
search ${DOM}
nameserver ${DNS_IP}
RES
EOF
    log_ok "BR-FW: /etc/resolv.conf переведён на ${IP_HQSRV} (${DOMAIN_LOWER})"
}

mod2_configure_hq_srv_web() {
    log_stage "[М2 | 5/7] Настройка HQ-SRV (Chrony -> 172.16.1.1, Apache2 + PHP + MariaDB webdb из Additional.iso)"
    configure_chrony_client hq-srv "$IP_ISP_HQ"
    stage_web_assets_to_hqsrv

    ssh_run_root hq-srv "EXAM_PASS=${EXAM_PASS}" <<'EOF'
apt-get update -qq
DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
    -o Dpkg::Options::="--force-confdef" \
    -o Dpkg::Options::="--force-confold" \
    apache2 mariadb-server mariadb-client php libapache2-mod-php php-mysql curl

systemctl enable --now mariadb
systemctl enable --now apache2

mariadb <<SQL
CREATE DATABASE IF NOT EXISTS webdb CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
CREATE USER IF NOT EXISTS 'web'@'localhost' IDENTIFIED BY '${EXAM_PASS}';
ALTER USER 'web'@'localhost' IDENTIFIED BY '${EXAM_PASS}';
GRANT ALL PRIVILEGES ON webdb.* TO 'web'@'localhost';
FLUSH PRIVILEGES;
SQL

mariadb webdb </root/Additional_web/dump.sql

rm -f /var/www/html/index.html
cp -f /root/Additional_web/index.php /var/www/html/index.php
if [[ -f /root/Additional_web/logo.png ]]; then
    cp -f /root/Additional_web/logo.png /var/www/html/logo.png
fi

sed -i \
    -e 's/^[$]servername[[:space:]]*=.*/\x24servername = "localhost";/' \
    -e 's/^[$]username[[:space:]]*=.*/\x24username = "web";/' \
    -e "s/^[$]password[[:space:]]*=.*/\x24password = \"${EXAM_PASS}\";/" \
    -e 's/^[$]dbname[[:space:]]*=.*/\x24dbname = "webdb";/' \
    /var/www/html/index.php

php -l /var/www/html/index.php >/dev/null
chown -R www-data:www-data /var/www/html
systemctl restart apache2

page_html="$(curl -fsS http://127.0.0.1/)"
grep -q "DemoTest" <<<"$page_html"
EOF
    log_ok "HQ-SRV: Chrony активен, веб-приложение Apache + MariaDB (webdb / DemoTest) отвечает HTTP 200"
}

mod2_configure_br_srv_services() {
    log_stage "[М2 | 6/7] Настройка BR-SRV (Chrony, Samba AD DC ${DOMAIN_REALM}, Docker testapp :8080, Ansible)"
    configure_chrony_client br-srv "$IP_ISP_BR"

    # 1. Samba AD DC (au-team.irpo, hquser1..5, group hq, password policy min=8/lockout=5)
    log_info "Развёртывание контроллера домена Samba AD DC (${DOMAIN_REALM}) на BR-SRV..."
    ssh_run_root br-srv \
        "EXAM_PASS=${EXAM_PASS}" \
        "REALM=${DOMAIN_REALM}" \
        "DOM_LOWER=${DOMAIN_LOWER}" \
        "DOM_SHORT=${DOMAIN_SHORT}" \
        "BRSRV_IP=${IP_BRSRV}" \
        "HQSRV_IP=${IP_HQSRV}" <<'EOF'
cat >/etc/hosts <<HOSTS
127.0.0.1       localhost
${BRSRV_IP}     br-srv.${DOM_LOWER} br-srv
::1             localhost ip6-localhost ip6-loopback
HOSTS

apt-get update -qq
DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
    -o Dpkg::Options::="--force-confdef" \
    -o Dpkg::Options::="--force-confold" \
    samba samba-ad-dc smbclient winbind krb5-user krb5-config attr acl dnsutils \
    || DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
        -o Dpkg::Options::="--force-confdef" \
        -o Dpkg::Options::="--force-confold" \
        samba smbclient winbind krb5-user krb5-config attr acl dnsutils

systemctl disable --now systemd-resolved >/dev/null 2>&1 || true

already_dc=0
if systemctl is-active --quiet samba-ad-dc 2>/dev/null; then
    if samba-tool domain level show >/dev/null 2>&1 && grep -qi "$REALM" /etc/samba/smb.conf 2>/dev/null; then
        already_dc=1
    fi
fi

if ((already_dc == 0)); then
    systemctl stop smbd nmbd winbind samba-ad-dc >/dev/null 2>&1 || true
    systemctl disable smbd nmbd winbind >/dev/null 2>&1 || true
    systemctl mask smbd nmbd winbind >/dev/null 2>&1 || true

    rm -f /etc/samba/smb.conf
    rm -rf /var/lib/samba/private/* /var/lib/samba/sysvol/* /var/cache/samba/*

    samba-tool domain provision \
        --use-rfc2307 \
        --realm="$REALM" \
        --domain="$DOM_SHORT" \
        --server-role=dc \
        --dns-backend=SAMBA_INTERNAL \
        --adminpass="$EXAM_PASS" \
        --host-name=br-srv \
        --host-ip="$BRSRV_IP" \
        --option="dns forwarder = ${HQSRV_IP}"

    cp -f /var/lib/samba/private/krb5.conf /etc/krb5.conf
    systemctl unmask samba-ad-dc >/dev/null 2>&1 || true
    systemctl enable --now samba-ad-dc
    systemctl restart samba-ad-dc
fi

cat >/etc/resolv.conf <<RES
search ${DOM_LOWER}
nameserver 127.0.0.1
RES

# Wait for Samba LDAP & DNS to accept connections
for _ in $(seq 1 20); do
    if samba-tool domain level show >/dev/null 2>&1; then
        break
    fi
    sleep 1
done

# Password policy: min length 8, lockout after 5 failed attempts
samba-tool domain passwordsettings set \
    --complexity=on \
    --min-pwd-length=8 \
    --account-lockout-threshold=5

# Group hq and users hquser1..hquser5
samba-tool group show hq >/dev/null 2>&1 || samba-tool group add hq
for idx in 1 2 3 4 5; do
    u="hquser${idx}"
    if ! samba-tool user show "$u" >/dev/null 2>&1; then
        samba-tool user create "$u" "$EXAM_PASS"
    else
        samba-tool user setpassword "$u" --newpassword="$EXAM_PASS"
        samba-tool user enable "$u" >/dev/null 2>&1 || true
    fi
    samba-tool group addmembers hq "$u" >/dev/null 2>&1 || true
done

# Register Table 1 A records inside Samba Internal DNS so BR-SRV resolves all hosts locally too
add_ad_a() {
    local rec="$1" target_ip="$2"
    if ! host -t A "${rec}.${DOM_LOWER}" 127.0.0.1 >/dev/null 2>&1; then
        samba-tool dns add 127.0.0.1 "$DOM_LOWER" "$rec" A "$target_ip" -U "administrator%${EXAM_PASS}" >/dev/null 2>&1 || true
    fi
}
add_ad_a hq-rtr 192.168.100.1
add_ad_a br-rtr 172.16.10.1
add_ad_a br-fw  172.16.20.1
add_ad_a hq-srv 192.168.100.2
add_ad_a hq-cli 192.168.200.2
add_ad_a web    172.16.1.1
add_ad_a docker 172.16.2.1
EOF
    log_ok "BR-SRV: Samba AD DC (${DOMAIN_REALM}), группа hq и hquser1..hquser5 настроены"

    # 2. Docker stack (mariadb:10.11 + site:latest via compose.yaml on :8080)
    log_info "Развёртывание Docker-приложения testapp (:8080) на BR-SRV..."
    stage_docker_assets_to_brsrv
    ssh_run_root br-srv <<'EOF'
DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
    -o Dpkg::Options::="--force-confdef" \
    -o Dpkg::Options::="--force-confold" \
    docker.io docker-compose-v2 \
    || DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
        -o Dpkg::Options::="--force-confdef" \
        -o Dpkg::Options::="--force-confold" \
        docker.io docker-compose

systemctl enable --now docker

src_dir=""
if [[ -f /mnt/iso/compose.yaml && -f /mnt/iso/docker/site_latest.tar ]]; then
    src_dir="/mnt/iso"
elif [[ -f /root/Additional_docker/compose.yaml ]]; then
    src_dir="/root/Additional_docker"
else
    echo "Не найдены файлы compose.yaml / docker/*.tar на BR-SRV" >&2
    exit 1
fi

if ! docker image inspect mariadb:10.11 >/dev/null 2>&1; then
    docker load -i "${src_dir}/docker/mariadb_latest.tar"
fi
if ! docker image inspect site:latest >/dev/null 2>&1; then
    docker load -i "${src_dir}/docker/site_latest.tar"
fi

mkdir -p /root/testapp
cp -f "${src_dir}/compose.yaml" /root/testapp/compose.yaml
cd /root/testapp

if docker compose version >/dev/null 2>&1; then
    docker compose up -d
else
    docker-compose up -d
fi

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

    # 3. Ansible inventory in /etc/ansible (5 managed hosts, 0 warnings)
    log_info "Настройка Ansible (/etc/ansible) на BR-SRV..."
    ssh_run_root br-srv \
        "EXAM_PASS=${EXAM_PASS}" \
        "HQRTR_IP=${IP_HQRTR_V100}" \
        "HQSRV_IP=${IP_HQSRV}" \
        "HQCLI_IP=${IP_HQCLI}" \
        "BRRTR_IP=${IP_BRRTR_LAN}" \
        "BRFW_IP=${IP_BRFW_WAN}" \
        "SSH_PORT=${SSH_HARDENED_PORT}" <<'EOF'
DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
    -o Dpkg::Options::="--force-confdef" \
    -o Dpkg::Options::="--force-confold" \
    ansible sshpass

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

cat >/etc/ansible/hosts <<INV
[hq]
hq-rtr ansible_host=${HQRTR_IP} ansible_port=22 ansible_user=net_admin
hq-srv ansible_host=${HQSRV_IP} ansible_port=${SSH_PORT} ansible_user=sshuser
hq-cli ansible_host=${HQCLI_IP} ansible_port=22 ansible_user=sshuser

[br]
br-rtr ansible_host=${BRRTR_IP} ansible_port=22 ansible_user=net_admin
br-fw  ansible_host=${BRFW_IP}  ansible_port=22 ansible_user=sshuser

[all:vars]
ansible_password=${EXAM_PASS}
ansible_become_password=${EXAM_PASS}
ansible_python_interpreter=/usr/bin/python3
INV
chmod 0600 /etc/ansible/hosts
EOF
    log_ok "BR-SRV: Ansible сконфигурирован в /etc/ansible"
}

mod2_configure_hq_cli_domain_browser() {
    log_stage "[М2 | 7/7] Настройка HQ-CLI (Chrony, ввод в домен ${DOMAIN_LOWER}, sudoers для hq, Яндекс Браузер)"
    configure_chrony_client hq-cli "$IP_ISP_HQ"

    ssh_run_root hq-cli \
        "EXAM_PASS=${EXAM_PASS}" \
        "DOM_LOWER=${DOMAIN_LOWER}" \
        "REALM=${DOMAIN_REALM}" \
        "HQSRV_IP=${IP_HQSRV}" \
        "SKIP_YANDEX=${SKIP_BROWSER}" <<'EOF'
cat >/etc/resolv.conf <<RES
search ${DOM_LOWER}
nameserver ${HQSRV_IP}
RES

apt-get update -qq
DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
    -o Dpkg::Options::="--force-confdef" \
    -o Dpkg::Options::="--force-confold" \
    realmd sssd sssd-tools libnss-sss libpam-sss adcli samba-common-bin \
    oddjob oddjob-mkhomedir packagekit krb5-user curl gpg ca-certificates

cat >/etc/krb5.conf <<KRB
[libdefaults]
    default_realm = ${REALM}
    dns_lookup_realm = false
    dns_lookup_kdc = true
    rdns = false

[realms]
    ${REALM} = {
        kdc = br-srv.${DOM_LOWER}
        admin_server = br-srv.${DOM_LOWER}
    }

[domain_realm]
    .${DOM_LOWER} = ${REALM}
    ${DOM_LOWER} = ${REALM}
KRB

if ! realm list 2>/dev/null | grep -qi "$DOM_LOWER"; then
    printf '%s\n' "$EXAM_PASS" | realm join --user=administrator "$DOM_LOWER" \
        || printf '%s\n' "$EXAM_PASS" | realm join --membership-software=adcli --user=administrator "$DOM_LOWER"
fi

pam-auth-update --enable mkhomedir
realm permit --all
systemctl enable --now sssd
systemctl restart sssd

cat >/etc/sudoers.d/hq-users <<SUDO
%hq@${DOM_LOWER} ALL=(ALL) /usr/bin/cat, /usr/bin/grep, /usr/bin/id
%hq ALL=(ALL) /usr/bin/cat, /usr/bin/grep, /usr/bin/id
SUDO
chmod 0440 /etc/sudoers.d/hq-users
visudo -cf /etc/sudoers.d/hq-users >/dev/null

# Wait until SSSD resolves domain user hquser1@au-team.irpo
ok_id=0
for _ in $(seq 1 15); do
    if id "hquser1@${DOM_LOWER}" >/dev/null 2>&1; then
        ok_id=1
        break
    fi
    sss_cache -E >/dev/null 2>&1 || true
    sleep 2
done
((ok_id == 1)) || { echo "SSSD на HQ-CLI не разрешил пользователя hquser1@${DOM_LOWER}" >&2; exit 1; }

if [[ "$SKIP_YANDEX" == "0" ]]; then
    if ! dpkg -s yandex-browser-stable >/dev/null 2>&1; then
        install -d -m 0755 /etc/apt/keyrings
        if curl -fsSL https://repo.yandex.ru/yandex-browser/YANDEX-BROWSER-KEY.GPG \
            | gpg --dearmor --yes -o /etc/apt/keyrings/yandex-browser.gpg; then
            chmod a+r /etc/apt/keyrings/yandex-browser.gpg
            echo "deb [arch=amd64 signed-by=/etc/apt/keyrings/yandex-browser.gpg] https://repo.yandex.ru/yandex-browser/deb stable main" \
                >/etc/apt/sources.list.d/yandex-browser.list
            apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq yandex-browser-stable || true
        fi
        if ! dpkg -s yandex-browser-stable >/dev/null 2>&1; then
            wget --no-hsts -q -O /tmp/yandex.deb "https://browser.yandex.ru/download?os=linux&package=deb&x64=1"
            DEBIAN_FRONTEND=noninteractive apt-get install -y -qq /tmp/yandex.deb
            rm -f /tmp/yandex.deb
        fi
    fi
fi
EOF
    log_ok "HQ-CLI введён в домен ${DOMAIN_LOWER}, права sudo настроены (cat, grep, id)"
}

mod2_verify_ansible_ping() {
    log_info "Контрольный прогон Ansible (ansible all -m ping) с BR-SRV..."
    ssh_run_root br-srv <<'EOF'
out="$(ansible all -m ping 2>&1)"
printf '%s\n' "$out"
pong_cnt="$(grep -c '"ping": "pong"' <<<"$out" || true)"
((pong_cnt == 5)) || { echo "Ожидалось 5 ответов pong, получено: ${pong_cnt}" >&2; exit 1; }
if grep -qi 'WARNING' <<<"$out"; then
    echo "Обнаружены предупреждения WARNING в выводе Ansible!" >&2
    exit 1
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
