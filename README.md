# POKS Orchestrator — МДК 02.02 (Демоэкзамен 2027, Модули 1–2 = 51 балл)

Автономный однофайловый Bash-оркестратор [`dist/poks.sh`](dist/poks.sh) для автоматической настройки всех **7 виртуальных машин Debian 13 (Trixie)** в PNETLab строго под **Модуль 1 (27 баллов) + Модуль 2 (24 балла) = 51 балл** (без Модулей 3–4 и без генерации `.docx`).

Полная пошаговая инструкция для **ручной настройки без скрипта** со всеми конфигами и командами проверки: [`MANUAL.md`](MANUAL.md).

---

## 1. Схема подключения в PNETLab (Debian 13)

| ВМ | Адаптеры | Линки в PNETLab | Финальные IP (после прогона `poks.sh`) |
|---|---|---|---|
| **ISP** | 3 Ethernet (`e0..e2`) | `e0(ens3)↔Net(cloud_nat)`, `e1(ens4)↔HQ-RTR:e0`, `e2(ens5)↔BR-RTR:e0` | `ens3`: DHCP, `ens4`: `172.16.1.1/28`, `ens5`: `172.16.2.1/28` |
| **HQ-RTR** | 4 Ethernet (`e0..e3`) | `e0(ens3)↔ISP:e1`, `e1(ens4)↔HQ-SRV:e0`, `e2(ens5)↔HQ-CLI:e0`, `e3(ens6)` резерв VLAN 999 | `ens3`: `172.16.1.2/28`, OVS `hq-sw`: `vlan100` `192.168.100.1/27`, `vlan200` `192.168.200.1/28`, `vlan999` `192.168.99.1/29`, `tun1`: `10.10.10.1/30` |
| **BR-RTR** | 2 Ethernet (`e0..e1`) | `e0(ens3)↔ISP:e2`, `e1(ens4)↔BR-FW:e0` | `ens3`: `172.16.2.2/28`, `ens4`: `172.16.10.1/30`, `tun1`: `10.10.10.2/30` |
| **BR-FW** | 2 Ethernet (`e0..e1`) | `e0(ens3)↔BR-RTR:e1`, `e1(ens4)↔BR-SRV:e0` | `ens3`: `172.16.10.2/30`, `ens4`: `172.16.20.1/28` *(без лишнего NAT, `/etc/resolv.conf` → `192.168.100.2`)* |
| **HQ-SRV** | 1 Ethernet (`e0`) | `e0(ens3)↔HQ-RTR:e1` | `ens3`: `192.168.100.2/27`, gw `192.168.100.1`, SSH `:2027` (`sshuser`) |
| **BR-SRV** | 1 Ethernet (`e0`) | `e0(ens3)↔BR-FW:e1` | `ens3`: `172.16.20.2/28`, gw `172.16.20.1`, SSH `:2027` (`sshuser`) |
| **HQ-CLI** | 1 Ethernet (`e0`) | `e0(ens3)↔HQ-RTR:e2` | `ens3`: DHCP-резервация `192.168.200.2/28`, gw `192.168.200.1`, DNS `192.168.100.2` |

---

## 2. Первичный Bootstrap на чистых ВМ Debian 13 (один раз перед запуском)

На свежих образах Debian 13 в PNETLab (логин `root`, пароль `Test123`) пакет `openssh-server` не установлен, в `/etc/apt/sources.list` раскомментирован `cdrom:`, а вход `root` по паролю в SSH по умолчанию закрыт (`prohibit-password`).

> [!IMPORTANT]
> **Критичная особенность колледжного образа Debian 13 (`linux-debian13-kkrit`):** фоновая служба `NetworkManager` через **~45 секунд таймаута DHCP сносит IP-адреса, назначенные вручную через `ip a add`**.
> - На **`HQ-RTR`, `BR-RTR`, `BR-FW`, `HQ-SRV`, `BR-SRV`, `HQ-CLI`** (блоки `2.2–2.7`) **обязательно самой первой строкой** выполняй `systemctl stop NetworkManager`.
> - На **`ISP`** (блок `2.1`) `NetworkManager` **НЕ останавливать** — там он поднимает и держит DHCP на `ens3` через `nmcli dev connect ens3`.

Выполни короткие команды строго сверху вниз (так каждая следующая ВМ сразу получает Интернет через `ISP` для `apt install -y openssh-server`):

### 2.1. `ISP` (управляющая ВМ — `NetworkManager` НЕ останавливать, с неё запускается `poks.sh`)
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

### 2.2. `HQ-RTR`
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

### 2.3. `BR-RTR` *(внимание: обязательно пропиши ОБА маршрута `ip r replace`!)*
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

### 2.4. `BR-FW`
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

### 2.5. `HQ-SRV`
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

### 2.6. `BR-SRV`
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

### 2.7. `HQ-CLI` *(временный статический IP `192.168.200.2/28`, шлюз `192.168.200.1`)*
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
*(Альтернатива `PermitRootLogin yes` на любой ВМ: создать `useradd -m -s /bin/bash sshuser && echo 'sshuser:P@ssw0rd' | chpasswd && echo 'sshuser ALL=(ALL) NOPASSWD:ALL' > /etc/sudoers.d/sshuser` — резолвер `poks.sh` автоматически поддерживает оба варианта).*

---

## 3. Запуск оркестратора с ОДНОЙ машины (`ISP`)

> [!TIP]
> Выполняй первичный bootstrap на каждой ВМ в стандартном графическом окне **Терминал** (`xfce4-terminal` на рабочем столе Debian 13) и оставляй окно открытым: `poks.sh` автоматически печатает и выполняет **все реальные команды настройки Модуля 1 и Модуля 2 прямо в открытых терминалах всех 7 ВМ** (а если на рабочем столе ВМ окно терминала было закрыто — открывает его сам). После завершения достаточно прокрутить ползунок терминала вверх на любой машине, чтобы увидеть весь живой ход настройки обоих модулей и финальных проверок.

Зайди на **`ISP`** под `root`, скачай собранный `dist/poks.sh` по короткой ссылке (или с локального HTTP-сервера) и запусти:

```bash
wget --no-hsts --no-cache -O poks.sh https://clck.ru/3Xs2w9 && bash poks.sh
```

Если образ `Additional.iso` раздаётся с другого URL (по умолчанию используется `http://192.168.227.92:8081/Additional.iso`, либо авто-поиск примонтированного `/dev/sr0` и `/root/Additional.iso`):

```bash
bash poks.sh --iso-url http://<IP_СЕРВЕРА>:8081/Additional.iso
```

---

## 4. Режимы и флаги CLI

| Команда | Назначение |
|---|---|
| `bash poks.sh` *(или `--apply`)* | Полная живая настройка **Модуль 1 + Модуль 2** с автонабором команд в терминалах всех 7 ВМ, финальным `--check` (`26 PASS / 0 FAIL`) и **автоматической полной самоочисткой всех следов** (удаляет `poks.sh`, `00-bootstrap.conf`, `.wget-hsts`, закрывает окно запуска со строкой `wget` и логом этапов, оставляя чистые окна `root@<host>:~#` с полной прокруткой М1–М2) |
| `bash poks.sh --keep-traces` | То же самое, но **не** удалять `poks.sh` и лог этапов на `ISP` после завершения (удобно для домашней отладки) |
| `bash poks.sh --mod1` | Выполнить только **Модуль 1** (27 баллов, живой ввод в терминалы ВМ) |
| `bash poks.sh --mod2` | Выполнить только **Модуль 2** (24 балла, живой ввод в терминалы ВМ) |
| `bash poks.sh --only <vm>` | Применить выбранный режим только к одной ВМ (`isp`, `hq-rtr`, `br-rtr`, `br-fw`, `hq-srv`, `br-srv`, `hq-cli`) |
| `bash poks.sh --check` | Read-only аудит всех 7 ВМ с чеклистом `[PASS]/[FAIL]` по всем критериям 51 балла |
| `bash poks.sh --show` | Допечатать полный набор команд проверки Модулей 1–2 внизу открытых терминалов всех 7 ВМ **без очистки прокрутки настройки** (и обновить терминал `ISP`) |
| `bash poks.sh --fast-silent` | Опциональный тихий фоновый режим настройки по SSH без живого автонабора в TTY |
| `bash poks.sh --reset` | **Домашний откат стенда в исходный bootstrap** (сначала возвращает SSH `:22` + `PermitRootLogin yes` на `HQ-SRV`/`BR-SRV`, выводит `HQ-CLI` из домена на статику `192.168.200.2/28`, чистит Docker/Web/AD/Ansible/OSPF/GRE/OVS) |
| `bash poks.sh --wipe-traces` | Ручной вызов полной уборки следов и пересоздания чистых окон терминалов (при обычном запуске `bash poks.sh` выполняется **автоматически** в самом конце) |

---

## 5. Ключевые инженерные механизмы

- **Живой посимвольный автонабор обоих модулей в терминалах всех 7 ВМ (`pty.openpty()` + `/proc`, совместимо с ядром Debian 13 6.12 без `TIOCSTI`)**: движок `tty_run_node` находит открытый локальный терминал администратора (`/dev/pts/*` без предка `sshd`, при закрытом окне на рабочем столе сам открывает `xfce4-terminal`, либо пишет в `/dev/tty1..6`), посимвольно печатает приглашение `root@<hostname>:~#`, каждую команду и `heredoc`-конфиг М1 + М2 и стримит живой цветной вывод из реального Linux PTY без затирания истории прокрутки.
- **Многохоповый SSH без поломок `ssh -J`**: локальные `ProxyCommand`-обёртки (`sshpass -e ssh ... -W "$1:$2"`) в `/tmp/.poks_run.XXXXXX` прозрачно строят цепочки `ISP → HQ-RTR → HQ-SRV/HQ-CLI` и `ISP → BR-RTR → BR-FW → BR-SRV` (2 вложенных прыжка, работающих даже до поднятия OSPF и без записи ключей в `authorized_keys`).
- **Защита от `MaxAuthTries 2`**: все вызовы SSH и `/etc/ansible/ansible.cfg` принудительно передают `PubkeyAuthentication=no` и `PreferredAuthentications=password`.
- **Бесшовный переход OVS, DHCP и SSH `:2027` без `reboot`**: перенос `ens4/5/6` в OVS `hq-sw` на `HQ-RTR`, перевод `ens3` на DHCP на `HQ-CLI` и перезапуск `sshd` на порт `2027` на `HQ-SRV`/`BR-SRV` выполняются автономными фоновыми TTY-транзакциями с предварительным авто-снятием MAC `HQ-CLI` для резервации `192.168.200.2`.
- **Согласованный DNS (`dnsmasq` ↔ `Samba AD DC`)**: `HQ-CLI` получает по DHCP DNS `192.168.100.2` (`HQ-SRV`), `dnsmasq` отдаёт все A/PTR из Таблицы 1 и проксирует доменные SRV-подзоны (`_msdcs`, `_sites`, `_tcp`, `_udp`, `DomainDnsZones`, `ForestDnsZones`) на `BR-SRV` (`172.16.20.2`), а записи Таблицы 1 также регистрируются во внутреннем DNS Samba.

---

## 6. Пересборка `dist/poks.sh` из модулей `src/`

```bash
python3 build.py
```
Сборщик нормализует переводы строк в `LF` (UTF-8 без BOM), склеивает `src/*.sh` → `dist/poks.sh` и автоматически прогоняет `bash -n`, `shellcheck` (внешний бандл + все 69 вложенных SSH/TTY-пейлоадов) и линтеры встроенного Python (`py_compile` + `ruff check`) до `0 errors, 0 warnings`.
