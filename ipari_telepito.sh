#!/usr/bin/env bash
# =============================================================================
# ipari_telepito.sh - vallalat.helyi ipari adatgyujto (Edge/IoT) csomopont
#                     automatikus telepito- es ellenorzo szkript
#
# Tamogatott platformok: x86_64 PC/VM (Debian/Ubuntu) es Raspberry Pi (arm64)
# Futtatas:  sudo ./ipari_telepito.sh [kapcsolok]      (emberi beavatkozas nelkul)
#
# Kapcsolok:
#   --wifi ki|kliens|ap    Wifi mod (alapertelmezett: ki)
#   --wifi-ssid NEV        a kliens/AP halozat neve
#   --halozat CIDR         a belso (gyar) halozat, ahonnan a szolgaltatasok
#                          elerhetok (alapertelmezett: az elsodleges interfesz halozata)
#   --szimulacio-pi        Raspberry Pi hardver SZIMULALASA (GPIO/hom. adat); a
#                          kimenet es a naplo egyertelmuen jeloli a szimulaciot
#   --nincs-hang           hangjelzes kihagyasa
#   --led-zold N / --led-piros N   GPIO lab szamok (alapertelmezett: 17 / 27)
#   -h | --help
# TERVEZESI ELVEK (meglevo rendszeren is biztonsagos futas):
#  1. Meglevo szoftvert csak akkor hasznal ujra, ha fut, a verzioja eleri a
#     minimumot, es a funkcionalis proba sikeres. Ha nem, ✘-szel jelzi, es nem
#     hagyja csendben "rendben" allapotban.
#  2. Felhasznaloi adatot soha nem torol/ir felul: Node-RED flow-k, MQTT
#     felhasznalok, adatbazisok, Samba megosztasok, tuzfalszabalyok megmaradnak.
#  3. Minden meglevo, modositott fajlrol biztonsagi masolat keszul:
#     /var/backups/ipari_telepites_<datum>/
# A Wifi jelszo NEM parameter (a "ps" kilistazna): WIFI_JELSZO kornyezeti
# valtozoban vagy a WIFI_JELSZO_FAJL altal megadott fajlban kell atadni.
# =============================================================================
set -uo pipefail

LOG=/var/log/ipari_telepites.log                  # tiszta, olvashato naplo
RLOG=/var/log/ipari_telepites_reszletes.log     # parancsok teljes kimenete (hibakereseshez)
JELSZO_FAJL=/root/.ipari_jelszavak
export DEBIAN_FRONTEND=noninteractive

WIFI_MOD=ki; WIFI_SSID=""; HALOZAT=""; SZIMULACIO=0; HANG=1
LED_ZOLD=17; LED_PIROS=27
HIBAK=0
declare -a EREDMENYEK=()

# ---------- kapcsolok feldolgozasa ----------
while [ $# -gt 0 ]; do
  case "$1" in
    --wifi) WIFI_MOD="${2:-ki}"; shift 2 ;;
    --wifi-ssid) WIFI_SSID="${2:-}"; shift 2 ;;
    --halozat) HALOZAT="${2:-}"; shift 2 ;;
    --szimulacio-pi) SZIMULACIO=1; shift ;;
    --nincs-hang) HANG=0; shift ;;
    --led-zold) LED_ZOLD="${2:-17}"; shift 2 ;;
    --led-piros) LED_PIROS="${2:-27}"; shift 2 ;;
    -h|--help) sed -n '2,22p' "$0"; exit 0 ;;
    *) echo "Ismeretlen kapcsolo: $1" >&2; exit 2 ;;
  esac
done
case "$WIFI_MOD" in ki|kliens|ap) ;; *) echo "Hibas --wifi ertek: $WIFI_MOD" >&2; exit 2 ;; esac

[ "$(id -u)" -eq 0 ] || { echo "Root jogosultsag szukseges (sudo)." >&2; exit 1; }

# ---------- segedfuggvenyek ----------
ZOLD=$'\e[32m'; PIROS=$'\e[31m'; SARGA=$'\e[33m'; ALAP=$'\e[0m'
: > "$LOG"; : > "$RLOG"; chmod 640 "$LOG" "$RLOG"
naplo() { printf '%s %s\n' "$(date '+%F %T')" "$*" >> "$LOG"; }
info()  { printf '%s\n' "$*"; naplo "$*"; }
ok()    { printf '%s✔%s %s\n' "$ZOLD" "$ALAP" "$1"; naplo "[OK]   $1"; EREDMENYEK+=("OK|$1"); }
rossz() { printf '%s✘%s %s\n' "$PIROS" "$ALAP" "$1"; naplo "[HIBA] $1"; EREDMENYEK+=("HIBA|$1"); HIBAK=$((HIBAK+1)); }
figy()  { printf '%s!%s %s\n' "$SARGA" "$ALAP" "$1"; naplo "[FIGY] $1"; }

# apt hivas: sikeres/sikertelen eredmeny naplozassal
# letoltesi hiba okanak felismerese: vedelmi szoftver / halozati szuro blokkolhat
halozat_diagnozis() {
  local sor host
  sor=$(tail -n 40 "$RLOG" | grep -iE 'Failed to fetch|Sikertelen let|Could not connect|Unable to connect|Sikertelen kapcs|Temporary failure|Cannot initiate' | tail -1)
  [ -z "$sor" ] && return 0
  host=$(printf '%s' "$sor" | grep -oE 'https?://[^/ ]+' | head -1)
  figy "letoltesi hiba${host:+ ($host)}: a cim nem erheto el. Ok lehet halozati hiba, vagy a gazdagepen/halozaton"
  figy "futo vedelmi szoftver (virusirto, proxy, tuzfal) blokkolhatja - a rendszergazda adjon kivetelt a hivatalos Debian/Ubuntu tarolora"
}
apt_telepit() {
  printf '%s apt-get install %s\n' "$(date '+%F %T')" "$*" >> "$RLOG"
  local opt=(-y -qq -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold)
  apt-get install "${opt[@]}" "$@" >> "$RLOG" 2>&1 && return 0
  naplo "elso proba sikertelen, ujraprobalkozas (--fix-missing)"; sleep 3
  apt-get install --fix-missing "${opt[@]}" "$@" >> "$RLOG" 2>&1 && return 0
  halozat_diagnozis; return 1
}

BACKUP_DIR=/var/backups/ipari_telepites_$(date +%F_%H%M%S)
mentes() {   # meglevo fajlok biztonsagi masolata a modositas elott
  local f
  for f in "$@"; do
    [ -e "$f" ] || continue
    mkdir -p "$BACKUP_DIR" && cp -a --parents "$f" "$BACKUP_DIR/" 2>>"$RLOG" && naplo "biztonsagi mentes: $f"
  done
}
ver_ge() { [ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | head -1)" = "$2" ]; }   # $1 >= $2 ?

# veletlen jelszo, tarolas csak root altal olvashato fajlban (nincs kodban jelszo)
uj_jelszo() { openssl rand -hex 12; }
jelszo_ment() { printf '%s=%s\n' "$1" "$2" >> "$JELSZO_FAJL"; chmod 600 "$JELSZO_FAJL"; }

# ---------- 1. platform es architektura felismeres ----------
ARCH=$(uname -m)
DEB_ARCH=$(dpkg --print-architecture 2>/dev/null || echo ismeretlen)
PI_MODELL=""
[ -r /proc/device-tree/model ] && PI_MODELL=$(tr -d '\0' < /proc/device-tree/model)
if echo "$PI_MODELL" | grep -qi 'raspberry pi'; then
  PLATFORM="Raspberry Pi (valos hardver): $PI_MODELL"; VALOS_PI=1
elif [ "$SZIMULACIO" -eq 1 ]; then
  PLATFORM="Raspberry Pi (SZIMULALT, nem valos hardver) - futtato gep: $ARCH"; VALOS_PI=0
elif [[ "$ARCH" == aarch64 || "$ARCH" == arm* ]]; then
  PLATFORM="ARM gep, nem Raspberry Pi ($ARCH)"; VALOS_PI=0
else
  PLATFORM="PC / virtualis gep ($ARCH)"; VALOS_PI=0
fi
OS_NEV=$(. /etc/os-release 2>/dev/null && echo "$PRETTY_NAME")
{
  echo "============================================================"
  echo " Ipari telepites naplo - $(date '+%F %T')"
  echo " Platform : $PLATFORM"
  echo " Architektura: $ARCH (dpkg: $DEB_ARCH)"
  echo " Op. rendszer: ${OS_NEV:-ismeretlen}"
  echo " Kernel   : $(uname -r)"
  echo " Processzor: $(lscpu 2>/dev/null | awk -F: '/Model name/ {gsub(/^ +/,"",$2); print $2; exit}') ($(nproc) mag)"
  echo " Memoria  : $(awk '/MemTotal/ {printf "%.0f MB", $2/1024}' /proc/meminfo)"
  echo " Lemez (/): $(df -h / | awk 'NR==2 {print $2" osszesen, "$4" szabad"}')"
  echo "============================================================"
} | tee -a "$LOG"

# ---------- 2. csomagok telepitese ----------
info "--- Csomagrendszer ellenorzese"
if dpkg --audit 2>/dev/null | grep -q . || ! apt-get check >> "$RLOG" 2>&1; then
  figy "felbehagyott/serult csomagallapot - javitas: dpkg --configure -a, apt-get -f install"
  dpkg --configure -a >> "$RLOG" 2>&1; apt-get -f install -y -qq >> "$RLOG" 2>&1 \
    && ok "csomagrendszer javitva" || rossz "csomagrendszer serult, javitas sikertelen"
else
  ok "csomagrendszer rendben (dpkg --audit, apt-get check)"
fi
info "--- Csomagforrasok frissitese"
apt-get update -qq >> "$RLOG" 2>&1 || { rossz "apt update sikertelen (halozat?)"; halozat_diagnozis; }

# phpmyadmin elokonfiguracio, hogy ne kerdezzen (jelszo veletlen, fajlban tarolva)
PMA_JELSZO=$(uj_jelszo); jelszo_ment PMA_APP_JELSZO "$PMA_JELSZO"
{
  echo "phpmyadmin phpmyadmin/dbconfig-install boolean true"
  echo "phpmyadmin phpmyadmin/app-password-confirm password $PMA_JELSZO"
  echo "phpmyadmin phpmyadmin/mysql/app-pass password $PMA_JELSZO"
  echo "phpmyadmin phpmyadmin/reconfigure-webserver multiselect apache2"
} | debconf-set-selections

# Node-RED NINCS a Debian csomagforrasban: nodejs + npm a disztribucioból, a
# node-red pedig npm-mel (ez mindket architekturan -x86_64 es arm64- azonos modon
# mukodik, es nem kell ismeretlen internetes szkriptet root-kent futtatni).
CSOMAGOK_ALAP=(openssh-server mosquitto mosquitto-clients apache2 mariadb-server
  phpmyadmin samba ufw openssl curl ca-certificates alsa-utils gpiod chrony)
CSOMAGOK_TOOL=(htop net-tools tcpdump jq tmux lsof nmap mc iproute2 dnsutils
  vim-tiny)
for c in "${CSOMAGOK_ALAP[@]}" "${CSOMAGOK_TOOL[@]}"; do
  if apt_telepit "$c"; then ok "csomag telepitve: $c"; else rossz "csomag telepitese sikertelen: $c"; fi
done

# nodejs / npm: csak akkor telepitjuk, ha nincs a gepen. Ha mar van Node.js (pl.
# mas forrasbol), az apt-s csomag utkozne vele, ezert a meglevot hasznaljuk.
for c in node:nodejs npm:npm; do
  if command -v "${c%%:*}" >/dev/null 2>&1; then
    ok "${c%%:*} mar telepitve ($(${c%%:*} --version 2>/dev/null)) - nem csereljuk"
  elif apt_telepit "${c##*:}"; then ok "csomag telepitve: ${c##*:}"
  else rossz "csomag telepitese sikertelen: ${c##*:}"; fi
done

# A meglevo Node.js hasznalhatosaganak ellenorzese (verzio + funkcionalis proba)
if command -v node >/dev/null 2>&1; then
  NODE_FO=$(node -p 'process.versions.node.split(".")[0]' 2>/dev/null || echo 0)
  if [ "${NODE_FO:-0}" -ge 18 ] && node -e 'process.exit(0)' 2>>"$RLOG"; then
    ok "Node.js hasznalhato (v$(node --version | tr -d v), minimum: 18)"
  else
    rossz "a meglevo Node.js hasznalhatatlan vagy tul regi (Node-RED-hez legalabb 18 kell)"
  fi
fi

# Node-RED: meglevot ujrahasznal, ha hasznalhato; kulonben npm-mel telepit
NR_ROOT="$(npm root -g 2>/dev/null)/node-red"
if command -v node-red >/dev/null 2>&1; then
  NR_VER=$(node -p "require('$NR_ROOT/package.json').version" 2>/dev/null)
  if [ -n "$NR_VER" ] && ver_ge "$NR_VER" 3.0.0; then
    ok "node-red mar telepitve (v$NR_VER) - ujrahasznositva, a meglevo flow-k erintetlenek"
  else
    rossz "meglevo node-red nem ellenorizheto vagy tul regi (verzio: ${NR_VER:-ismeretlen}) - nem csereljuk csendben"
  fi
elif npm install -g --unsafe-perm --omit=dev node-red >> "$RLOG" 2>&1; then
  NR_ROOT="$(npm root -g 2>/dev/null)/node-red"
  ok "node-red telepitve (npm, v$(node -p "require('$NR_ROOT/package.json').version" 2>/dev/null))"
else
  rossz "node-red telepitese sikertelen"
fi

# A node-red altal kovetelt minimalis Node.js verzio (a csomag "engines" mezojebol)
NR_ENGINE=$(node -p "(require('$NR_ROOT/package.json').engines||{}).node||''" 2>/dev/null)
NR_MIN=$(printf '%s' "$NR_ENGINE" | grep -oE '[0-9]+(\.[0-9]+)*' | head -1)
if [ -n "$NR_MIN" ]; then
  NODE_VER=$(node --version 2>/dev/null | tr -d v)
  if ver_ge "${NODE_VER:-0}" "$NR_MIN"; then ok "Node.js (v$NODE_VER) megfelel a node-red kovetelmenyenek ($NR_ENGINE)"
  else rossz "Node.js v${NODE_VER:-?} tul regi: a node-red $NR_ENGINE verziot kovetel"; fi
fi

# ---------- 3. szolgaltatas-konfiguracio ----------
# 3.1 Mosquitto: nincs anonim hozzaferes, jelszavas felhasznalo
MQTT_JELSZO=$(uj_jelszo); jelszo_ment MQTT_JELSZO "$MQTT_JELSZO"
mentes /etc/mosquitto/passwd /etc/mosquitto/mosquitto.conf /etc/mosquitto/conf.d/ipari.conf
if [ -f /etc/mosquitto/passwd ]; then   # meglevo felhasznalok megmaradnak (nincs -c)
  mosquitto_passwd -b /etc/mosquitto/passwd szenzor "$MQTT_JELSZO" >> "$RLOG" 2>&1
else
  mosquitto_passwd -b -c /etc/mosquitto/passwd szenzor "$MQTT_JELSZO" >> "$RLOG" 2>&1
fi
chown mosquitto:mosquitto /etc/mosquitto/passwd 2>/dev/null; chmod 640 /etc/mosquitto/passwd
cat > /etc/mosquitto/conf.d/ipari.conf <<'EOF'
# ipari MQTT beallitas: csak azonositott kliensek
listener 1883
allow_anonymous false
password_file /etc/mosquitto/passwd
EOF

# 3.2 MariaDB: anonim felhasznalok es teszt adatbazis torlese, sajat DB+felhasznalo
DB_JELSZO=$(uj_jelszo); jelszo_ment DB_JELSZO "$DB_JELSZO"
systemctl enable --now mariadb >> "$RLOG" 2>&1
mariadb >> "$RLOG" 2>&1 <<EOF
DELETE FROM mysql.global_priv WHERE User='';
CREATE DATABASE IF NOT EXISTS ipari_adatok CHARACTER SET utf8mb4;
CREATE USER IF NOT EXISTS 'adatnaplo'@'localhost' IDENTIFIED BY '$DB_JELSZO';
ALTER USER 'adatnaplo'@'localhost' IDENTIFIED BY '$DB_JELSZO';
GRANT SELECT, INSERT, UPDATE ON ipari_adatok.* TO 'adatnaplo'@'localhost';
FLUSH PRIVILEGES;
EOF

# 3.3 Node-RED. Ha mar van MAS altal letrehozott nodered szolgaltatas, azt nem
# irjuk felul (a flow-k es a beallitasok erintetlenek maradnak); csak jelezzuk,
# ha a szerkeszto vedelem nem ellenorizheto. Kulonben sajat felhasznaloval,
# jelszoval vedett szerkesztovel allitjuk fel. A flows.json-t soha nem irjuk.
NR_SAJAT=1
if systemctl list-unit-files nodered.service 2>/dev/null | grep -q nodered \
   && ! systemctl cat nodered 2>/dev/null | grep -q 'ipari-telepito'; then
  NR_SAJAT=0
  mentes /etc/systemd/system/nodered.service /lib/systemd/system/nodered.service
  figy "meglevo (nem altalunk keszitett) nodered szolgaltatas - megtartva, nem modositjuk"
  systemctl enable --now nodered >> "$RLOG" 2>&1
  sleep 5
  if curl -s http://127.0.0.1:1880/auth/login 2>/dev/null | grep -q '"credentials"'; then
    ok "meglevo Node-RED: a szerkeszto jelszoval vedett"
  else
    figy "meglevo Node-RED: a szerkeszto vedelme nem igazolhato (adminAuth hianyozhat) - kezzel ellenorizendo"
  fi
else
  id nodered >/dev/null 2>&1 || useradd -r -m -d /var/lib/node-red -s /usr/sbin/nologin nodered
  if [ -f /var/lib/node-red/settings.js ]; then
    mentes /var/lib/node-red/settings.js
    figy "/var/lib/node-red/settings.js mar letezik - megtartva (nem irjuk felul)"
  else
    NR_JELSZO=$(uj_jelszo); jelszo_ment NODERED_ADMIN_JELSZO "$NR_JELSZO"
    NR_HASH=$(NRJ="$NR_JELSZO" node -e "
      const b=require('$NR_ROOT/node_modules/bcryptjs');
      process.stdout.write(b.hashSync(process.env.NRJ,8));" 2>>"$RLOG")
    if [ -n "$NR_HASH" ]; then
      cat > /var/lib/node-red/settings.js <<EOF
// Node-RED beallitas - a szerkeszto csak jelszoval erheto el
module.exports = {
  flowFile: 'flows.json',
  uiPort: 1880,
  adminAuth: { type: 'credentials',
    users: [{ username: 'admin', password: '$NR_HASH', permissions: '*' }] },
  functionGlobalContext: {}
};
EOF
      chown -R nodered:nodered /var/lib/node-red; chmod 640 /var/lib/node-red/settings.js
    else
      rossz "Node-RED jelszo-hash generalas sikertelen (a szerkeszto vedetlen maradna)"
    fi
  fi
  cat > /etc/systemd/system/nodered.service <<EOF
# ipari-telepito: ezt az egyseget az ipari telepito szkript hozta letre
[Unit]
Description=Node-RED folyamatiranyito
After=network.target mosquitto.service

[Service]
User=nodered
WorkingDirectory=/var/lib/node-red
ExecStart=$(command -v node-red || echo /usr/local/bin/node-red) --userDir /var/lib/node-red
Restart=on-failure
NoNewPrivileges=true

[Install]
WantedBy=multi-user.target
EOF
fi
systemctl daemon-reload

# 3.4 Samba: csak olvashato megosztasok, nincs vendeg hozzaferes
SMB_JELSZO=$(uj_jelszo); jelszo_ment SAMBA_TECHNIKUS_JELSZO "$SMB_JELSZO"
id technikus >/dev/null 2>&1 || useradd -M -s /usr/sbin/nologin technikus
printf '%s\n%s\n' "$SMB_JELSZO" "$SMB_JELSZO" | smbpasswd -s -a technikus >> "$RLOG" 2>&1
read -r -d '' SMB_GLOBAL <<'EOF' || true
[global]
   workgroup = WORKGROUP
   server string = Ipari csomopont
   map to guest = never
   server min protocol = SMB2
   log file = /var/log/samba/log.%m
EOF
read -r -d '' SMB_MEGOSZTAS <<'EOF' || true
[naplok]
   path = /var/log
   read only = yes
   guest ok = no
   valid users = technikus
[konfig]
   path = /var/lib/node-red
   read only = yes
   guest ok = no
   valid users = technikus
EOF
mentes /etc/samba/smb.conf
if [ ! -f /etc/samba/smb.conf ] || cmp -s /etc/samba/smb.conf /usr/share/samba/smb.conf; then
  printf '%s\n%s\n' "$SMB_GLOBAL" "$SMB_MEGOSZTAS" > /etc/samba/smb.conf       # alapertelmezett fajl: cserelheto
elif grep -q '^\[naplok\]' /etc/samba/smb.conf; then
  naplo "smb.conf mar tartalmazza a megosztasokat - valtozatlan"
else
  printf '\n# --- ipari telepito ---\n%s\n' "$SMB_MEGOSZTAS" >> /etc/samba/smb.conf
  figy "meglevo smb.conf: csak a megosztasokat fuztuk hozza, a [global] szakasz valtozatlan"
fi

# ---------- 4. halozat: hosztnev, wifi, tuzfal ----------
info "--- Halozati beallitasok"
IFACE=$(ip route show default 2>/dev/null | awk '/default/ {print $5; exit}')
[ -z "$IFACE" ] && IFACE=$(ls /sys/class/net | grep -E '^(eth|end|enp|eno|ens)' | head -1)
MAC=$(cat "/sys/class/net/$IFACE/address" 2>/dev/null)
if [ -n "$MAC" ]; then
  MAC_TISZTA=$(echo "$MAC" | tr -d ':' | tr 'A-F' 'a-f'); XX=${MAC_TISZTA: -2}
  UJ_NEV="pi-node-$XX"
  mentes /etc/hosts /etc/hostname
  hostnamectl set-hostname "$UJ_NEV" >> "$RLOG" 2>&1 || hostname "$UJ_NEV"
  echo "$UJ_NEV" > /etc/hostname
  if grep -q '^127\.0\.1\.1' /etc/hosts; then
    sed -i "s/^127\.0\.1\.1.*/127.0.1.1\t$UJ_NEV/" /etc/hosts
  else
    printf '127.0.1.1\t%s\n' "$UJ_NEV" >> /etc/hosts
  fi
  ok "hosztnev beallitva: $UJ_NEV (interfesz: $IFACE, MAC: $MAC)"
else
  UJ_NEV=$(hostname)
  rossz "MAC cim nem olvashato, hosztnev nem valtozott"
fi

# Wifi: kliens vagy AP mod NetworkManagerrel; ha nincs wifi adapter, kihagyjuk.
# A NetworkManager csak akkor kerul fel, ha Wifi mod kell (egy szerveren a
# halozatkezelo cserelese feleslegesen kockaztatna az SSH kapcsolatot).
[ "$WIFI_MOD" != "ki" ] && apt_telepit network-manager
WIFI_IF=$(nmcli -t -f DEVICE,TYPE device 2>/dev/null | awk -F: '$2=="wifi"{print $1; exit}')
if [ "$WIFI_MOD" != "ki" ]; then
  if [ -z "$WIFI_IF" ]; then
    figy "nincs wifi adapter - a Wifi beallitas kihagyva (mod: $WIFI_MOD)"
  else
    WJ="${WIFI_JELSZO:-}"; [ -z "$WJ" ] && [ -n "${WIFI_JELSZO_FAJL:-}" ] && WJ=$(cat "$WIFI_JELSZO_FAJL")
    if [ -z "$WIFI_SSID" ] || [ "${#WJ}" -lt 8 ]; then
      rossz "Wifi: kell --wifi-ssid es legalabb 8 karakteres jelszo (WIFI_JELSZO)"
    elif [ "$WIFI_MOD" = kliens ]; then
      nmcli device wifi connect "$WIFI_SSID" password "$WJ" ifname "$WIFI_IF" >> "$RLOG" 2>&1 \
        && ok "wifi kliens csatlakozva: $WIFI_SSID" || rossz "wifi kliens csatlakozas sikertelen"
    else
      nmcli connection add type wifi ifname "$WIFI_IF" con-name ipari-ap autoconnect yes ssid "$WIFI_SSID" \
        802-11-wireless.mode ap 802-11-wireless.band bg ipv4.method shared \
        wifi-sec.key-mgmt wpa-psk wifi-sec.psk "$WJ" >> "$RLOG" 2>&1 \
        && nmcli connection up ipari-ap >> "$RLOG" 2>&1 \
        && ok "wifi AP uzemmod: $WIFI_SSID" || rossz "wifi AP beallitas sikertelen"
    fi
  fi
fi

# Tuzfal: minden bejovo tiltva, csak a szukseges portok a belso halozatrol
if [ -z "$HALOZAT" ]; then
  HALOZAT=$(ip -4 route show dev "$IFACE" scope link 2>/dev/null | awk '{print $1; exit}')
fi
if [ -n "$HALOZAT" ]; then
  mentes /etc/ufw/user.rules /etc/ufw/user6.rules /etc/default/ufw
  ufw status 2>/dev/null | grep -q 'Status: active' && naplo "meglevo ufw szabalyok megtartva (nincs reset)"
  ufw default deny incoming >> "$RLOG" 2>&1
  ufw default allow outgoing >> "$RLOG" 2>&1
  for port in 22/tcp 80/tcp 1880/tcp 1883/tcp 445/tcp; do
    ufw allow from "$HALOZAT" to any port "${port%/*}" proto tcp >> "$RLOG" 2>&1
  done
  ufw allow from "$HALOZAT" to any port 123 proto udp >> "$RLOG" 2>&1   # NTP szerver a gyari halozatnak
  # chrony: alapbol csak kliens; az "allow" sor teszi a belso halozat idoszerverve
  mentes /etc/chrony/chrony.conf
  if grep -q '^confdir' /etc/chrony/chrony.conf 2>/dev/null; then
    mkdir -p /etc/chrony/conf.d
    printf '# ipari-telepito\nallow %s\n' "$HALOZAT" > /etc/chrony/conf.d/ipari.conf
  elif ! grep -q "^allow $HALOZAT" /etc/chrony/chrony.conf 2>/dev/null; then
    printf '\n# ipari-telepito\nallow %s\n' "$HALOZAT" >> /etc/chrony/chrony.conf
  fi
  ufw --force enable >> "$RLOG" 2>&1 && ok "ufw bekapcsolva (belso halozat: $HALOZAT)" || rossz "ufw bekapcsolasa sikertelen"
  # meglevo, mindenhonnan engedelyezo szabalyok: nem toroljuk, de jelezzuk
  ufw status 2>/dev/null | grep -E 'ALLOW[[:space:]]+Anywhere' | while read -r sor; do
    figy "meglevo ufw szabaly mindenhonnan engedelyez: $sor (kezzel vizsgalando)"; done
else
  rossz "belso halozat nem allapithato meg - tuzfal NEM lett beallitva (hasznald a --halozat kapcsolot)"
fi

# ---------- 5. szolgaltatasok inditasa ----------
# restart (nem csak enable --now): a csomagtelepitesnel mar elindult szolgaltatas
# csak ujrainditaskor olvassa be az utolag megirt konfiguraciot
systemctl enable ufw >> "$RLOG" 2>&1
for s in ssh mosquitto nodered apache2 mariadb smbd chrony; do
  systemctl enable "$s" >> "$RLOG" 2>&1
  if [ "$s" = nodered ] && [ "$NR_SAJAT" -eq 0 ]; then continue; fi   # meglevo, mar fut
  systemctl restart "$s" >> "$RLOG" 2>&1
done

# ---------- 6. mukodes-ellenorzes ----------
info "--- Mukodes-ellenorzes"
for s in ssh mosquitto nodered apache2 mariadb smbd chrony; do
  if systemctl is-active --quiet "$s"; then ok "szolgaltatas fut: $s"; else rossz "szolgaltatas NEM fut: $s"; fi
done
# NTP szerver: a chrony csak az "allow" sor utan figyel a 123/udp porton
if ss -uln 2>/dev/null | grep -qE ':123[[:space:]]'; then ok "NTP szerver figyel (123/udp, chrony)"; else rossz "NTP szerver nem figyel a 123/udp porton"; fi
# az ufw egyszeri (oneshot) egyseg, ezert a tuzfal tenyleges allapotat nezzuk
if ufw status 2>/dev/null | grep -q 'Status: active'; then ok "tuzfal aktiv (ufw)"; else rossz "tuzfal NEM aktiv (ufw)"; fi
# MQTT kiserlet: azonositassal kuldes/fogadas, es anonim kliens elutasitasa
RES=$(timeout 8 mosquitto_sub -h 127.0.0.1 -u szenzor -P "$MQTT_JELSZO" -t teszt/ipari -C 1 -W 6 2>>"$RLOG" &
      sleep 1; mosquitto_pub -h 127.0.0.1 -u szenzor -P "$MQTT_JELSZO" -t teszt/ipari -m ok >> "$RLOG" 2>&1; wait)
[ "$RES" = "ok" ] && ok "MQTT kuldes/fogadas azonositassal mukodik" || rossz "MQTT teszt sikertelen"
mosquitto_pub -h 127.0.0.1 -t teszt/ipari -m x >> "$RLOG" 2>&1 \
  && rossz "MQTT: anonim kliens engedve (nem biztonsagos)" || ok "MQTT: anonim kliens elutasitva"
curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:1880/ 2>/dev/null | grep -qE '^(200|401|302)$' \
  && ok "Node-RED elerheto (1880)" || rossz "Node-RED nem valaszol a 1880-as porton"
curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1/phpmyadmin/ 2>/dev/null | grep -qE '^(200|302)$' \
  && ok "phpMyAdmin elerheto" || rossz "phpMyAdmin nem elerheto"

# Hardver adatok
HOMERSEKLET=""
if [ "$VALOS_PI" -eq 1 ]; then
  if command -v vcgencmd >/dev/null 2>&1; then HOMERSEKLET=$(vcgencmd measure_temp | cut -d= -f2)
  elif [ -r /sys/class/thermal/thermal_zone0/temp ]; then HOMERSEKLET="$(( $(cat /sys/class/thermal/thermal_zone0/temp) / 1000 )) C"; fi
elif [ "$SZIMULACIO" -eq 1 ]; then
  HOMERSEKLET="48.3 C (SZIMULALT ertek)"
fi
if [ -n "$HOMERSEKLET" ]; then ok "CPU homerseklet: $HOMERSEKLET"; else info "CPU homerseklet: nem erheto el ezen a platformon"; fi
ok "architektura: $ARCH / $DEB_ARCH"

# ---------- 7. osszegzes a naplofajlban ----------
{
  echo "------------------------------------------------------------"
  echo " OSSZEGZES"
  echo " Platform   : $PLATFORM"
  echo " Hosztnev   : ${UJ_NEV:-?}"
  echo " Belso halozat (ufw): ${HALOZAT:-nincs}"
  echo " IP-cim(ek) : $(hostname -I 2>/dev/null)"
  echo " Wifi mod   : $WIFI_MOD"
  echo " Sikeres elemek: $(printf '%s\n' "${EREDMENYEK[@]}" | grep -c '^OK|')"
  echo " Hibas elemek  : $HIBAK"
  echo " A generalt jelszavak helye: $JELSZO_FAJL (csak root)"
  echo " Reszletes naplo: $RLOG"
  [ -d "$BACKUP_DIR" ] && echo " Meglevo fajlok mentese: $BACKUP_DIR"
  echo "------------------------------------------------------------"
} | tee -a "$LOG"
ufw status verbose >> "$LOG" 2>&1

# ---------- 8. visszajelzes: hang es GPIO ----------
hang_lejatszas() {   # $1 = sikeres|hiba ; WAV generalas python3 stdlib-bol
  [ "$HANG" -eq 1 ] || { naplo "hangjelzes kikapcsolva"; return; }
  local f=/tmp/ipari_jelzes.wav
  python3 - "$1" "$f" <<'PY'
import sys, wave, struct, math
mod, fajl = sys.argv[1], sys.argv[2]
# sikeres: emelkedo dur hangzat (C-E-G-C) ; hiba: ket mely, lefele lepo hang
hangok = [(523,0.18),(659,0.18),(784,0.18),(1047,0.4)] if mod == "sikeres" else [(220,0.45),(165,0.7)]
w = wave.open(fajl, "w"); w.setnchannels(1); w.setsampwidth(2); w.setframerate(22050)
for fr, t in hangok:
    for i in range(int(22050*t)):
        env = min(1, i/500, (int(22050*t)-i)/500)
        w.writeframes(struct.pack("<h", int(12000*env*math.sin(2*math.pi*fr*i/22050))))
w.close()
PY
  if aplay -l 2>/dev/null | grep -q 'card'; then
    aplay -q "$f" >> "$RLOG" 2>&1 && ok "hangjelzes lejatszva ($1)" || figy "hang lejatszasa sikertelen"
  else
    printf '\a'; figy "nincs hangkartya/hangkimenet - csak terminal csengo ($1)"
  fi
}
gpio_jelzes() {      # $1 = sikeres|hiba
  local be=$LED_ZOLD ki=$LED_PIROS szin=zold chip ok_gpio=0
  [ "$1" = hiba ] && { be=$LED_PIROS; ki=$LED_ZOLD; szin=piros; }
  if [ "$VALOS_PI" -eq 1 ]; then
    # 1) Raspberry Pi OS "pinctrl": az allapot a program kilepese utan is megmarad
    if command -v pinctrl >/dev/null 2>&1; then
      pinctrl set "$be" op dh >> "$RLOG" 2>&1 && pinctrl set "$ki" op dl >> "$RLOG" 2>&1 && ok_gpio=1
    # 2) libgpiod: a GPIO chip felismerese (Pi 5: pinctrl-rp1, tobbi: pinctrl-bcm*), verzio szerint
    elif command -v gpioset >/dev/null 2>&1; then
      chip=$(gpiodetect 2>/dev/null | awk '/pinctrl-rp1/ {print $1; exit}')
      [ -z "$chip" ] && chip=$(gpiodetect 2>/dev/null | awk '/pinctrl-bcm/ {print $1; exit}')
      chip=${chip:-gpiochip0}
      if gpioset --version 2>&1 | grep -qE 'v2\.'; then                     # libgpiod 2.x
        gpioset -z -c "$chip" "$be=1" "$ki=0" >> "$RLOG" 2>&1 && ok_gpio=1
      else                                                                   # libgpiod 1.x
        gpioset --mode=signal "$chip" "$be=1" "$ki=0" >> "$RLOG" 2>&1 &
        sleep 1; kill -0 $! 2>/dev/null && ok_gpio=1
      fi
    fi
    if [ "$ok_gpio" -eq 1 ]; then ok "GPIO: $szin LED BE (GPIO$be)"; else figy "GPIO muvelet sikertelen vagy nincs GPIO eszkoz"; fi
  elif [ "$SZIMULACIO" -eq 1 ]; then
    info "[SZIMULACIO] $szin LED BE (GPIO$be), masik LED KI (GPIO$ki) - nincs valos hardver"
  else
    naplo "GPIO nem elerheto ezen a platformon (PC) - kihagyva"
  fi
}

if [ "$HIBAK" -eq 0 ]; then
  info "EREDMENY: a telepites hibatlanul lefutott."
  hang_lejatszas sikeres; gpio_jelzes sikeres
else
  info "EREDMENY: a telepites kozben $HIBAK hiba tortent - lasd: $LOG"
  hang_lejatszas hiba; gpio_jelzes hiba
fi
exit $(( HIBAK > 0 ? 1 : 0 ))
