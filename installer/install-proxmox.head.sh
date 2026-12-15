#!/usr/bin/env bash
# =====================================================================
#  Mailhub – Installation auf Proxmox VE
#
#  Auf dem Proxmox-HOST als root ausführen (Shell in der Weboberfläche
#  oder per SSH):
#
#      bash install-proxmox.sh
#
#  Legt einen Debian-LXC-Container an, installiert Docker und den
#  Mailhub (alle Dateien stecken in diesem Skript) und startet alles.
#
#  Standardwerte lassen sich vor dem Aufruf ändern, z. B.:
#      CTID=130 STORAGE=local-zfs bash install-proxmox.sh
#      IP=192.168.1.50/24 GATEWAY=192.168.1.1 bash install-proxmox.sh
# =====================================================================
set -euo pipefail

CTID="${CTID:-}"                         # leer = nächste freie ID
CT_HOSTNAME="${CT_HOSTNAME:-mailhub}"
STORAGE="${STORAGE:-local-lvm}"          # wo die Container-Festplatte liegt
TEMPLATE_STORAGE="${TEMPLATE_STORAGE:-local}"  # wo Vorlagen liegen
BRIDGE="${BRIDGE:-vmbr0}"
IP="${IP:-dhcp}"                         # dhcp oder z. B. 192.168.1.50/24
GATEWAY="${GATEWAY:-}"                   # nur bei fester IP
CORES="${CORES:-4}"
MEMORY="${MEMORY:-8192}"                 # MB – 8 GB für die lokale KI
DISK="${DISK:-32}"                       # GB
MAILBOX="${MAILBOX:-privat}"             # Name des lokalen Postfachs
APP_DIR=/opt/mailhub

c_ok=$'\e[32m'; c_warn=$'\e[33m'; c_err=$'\e[31m'; c_b=$'\e[1m'; c_0=$'\e[0m'
step() { echo; echo "${c_b}==> $*${c_0}"; }
ok()   { echo "${c_ok}✓ $*${c_0}"; }
warn() { echo "${c_warn}! $*${c_0}"; }
die()  { echo "${c_err}✗ $*${c_0}" >&2; exit 1; }
in_ct() { pct exec "$CTID" -- bash -c "$1"; }

# --------------------------------------------------------------------
step "Prüfungen"
[ "$(id -u)" -eq 0 ] || die "Bitte als root auf dem Proxmox-Host ausführen."
command -v pct >/dev/null && command -v pveam >/dev/null || die "Kein Proxmox VE gefunden (pct/pveam fehlen)."
if [ -z "$CTID" ]; then
  CTID=$(pvesh get /cluster/nextid 2>/dev/null) || die "Konnte keine freie Container-ID ermitteln. Bitte selbst wählen: CTID=130 bash $0"
fi
if pct status "$CTID" >/dev/null 2>&1; then
  die "Container-ID $CTID ist schon vergeben. Andere ID wählen, z. B.: CTID=$(pvesh get /cluster/nextid 2>/dev/null || echo 130) bash $0"
fi
pvesm status --storage "$STORAGE" >/dev/null 2>&1 || die "Storage '$STORAGE' nicht gefunden. Vorhanden: $(pvesm status | awk 'NR>1{print $1}' | xargs)"
pvesm status --storage "$TEMPLATE_STORAGE" >/dev/null 2>&1 || die "Vorlagen-Storage '$TEMPLATE_STORAGE' nicht gefunden."
ip link show "$BRIDGE" >/dev/null 2>&1 || die "Netzwerk-Bridge '$BRIDGE' nicht gefunden."
grep -q '^__PAYLOAD_BELOW__$' "$0" || die "Skript unvollständig (Mailhub-Dateien fehlen)."
ok "Proxmox gefunden, Container-ID $CTID ist frei"

echo
echo "Es wird angelegt:"
echo "  Container $CTID ($CT_HOSTNAME), Debian, $CORES Kerne, $((MEMORY/1024)) GB RAM, $DISK GB auf '$STORAGE'"
echo "  Netzwerk: $BRIDGE, IP: $IP"
echo "  Lokales Postfach: $MAILBOX"
echo
read -rp "Fortfahren? [j/N] " answer
[[ "$answer" =~ ^[jJyY]$ ]] || die "Abgebrochen."

echo
echo "Passwort für das Postfach '$MAILBOX' festlegen (für Webmail und Handy, mind. 10 Zeichen):"
while true; do
  read -rsp "  Passwort: " MB_PW1; echo
  read -rsp "  Wiederholen: " MB_PW2; echo
  if [ "$MB_PW1" != "$MB_PW2" ]; then warn "Stimmt nicht überein, nochmal."; continue; fi
  if [ ${#MB_PW1} -lt 10 ]; then warn "Mindestens 10 Zeichen, nochmal."; continue; fi
  break
done

# --------------------------------------------------------------------
step "Debian-Vorlage besorgen"
pveam update >/dev/null || warn "Vorlagenliste konnte nicht aktualisiert werden – nutze vorhandene."
TEMPLATE=""
for ver in 13 12; do
  TEMPLATE=$(pveam available --section system 2>/dev/null | awk '{print $2}' | grep "^debian-${ver}-standard_.*_amd64" | sort -V | tail -1 || true)
  [ -n "$TEMPLATE" ] && break
done
[ -n "$TEMPLATE" ] || die "Keine Debian-Vorlage gefunden."
if pveam list "$TEMPLATE_STORAGE" | grep -q "$TEMPLATE"; then
  ok "Vorlage schon vorhanden: $TEMPLATE"
else
  pveam download "$TEMPLATE_STORAGE" "$TEMPLATE"
  ok "Vorlage geladen: $TEMPLATE"
fi

# --------------------------------------------------------------------
step "Container $CTID anlegen"
NET="name=eth0,bridge=${BRIDGE},ip=${IP}"
[ "$IP" != "dhcp" ] && [ -n "$GATEWAY" ] && NET="${NET},gw=${GATEWAY}"
pct create "$CTID" "${TEMPLATE_STORAGE}:vztmpl/${TEMPLATE}" \
  --hostname "$CT_HOSTNAME" \
  --cores "$CORES" --memory "$MEMORY" --swap 1024 \
  --rootfs "${STORAGE}:${DISK}" \
  --net0 "$NET" \
  --unprivileged 1 --features nesting=1,keyctl=1 \
  --onboot 1 --start 0 \
  --description "Mailhub: alle Mails an einem Ort, lokal sortiert. Webmail Port 8080, IMAPS Port 993. Dateien in ${APP_DIR}" \
  >/dev/null
ok "Container angelegt"
pct start "$CTID"

echo -n "Warte auf Netzwerk "
for i in $(seq 1 60); do
  if in_ct "getent hosts deb.debian.org >/dev/null 2>&1"; then echo; ok "Netzwerk bereit"; break; fi
  echo -n "."; sleep 2
  [ "$i" -eq 60 ] && { echo; die "Container hat kein Internet. DHCP/Gateway prüfen."; }
done

# --------------------------------------------------------------------
step "System aktualisieren und Docker installieren (dauert ein paar Minuten)"
in_ct "export DEBIAN_FRONTEND=noninteractive; apt-get update -qq && apt-get -y -qq upgrade && apt-get install -y -qq curl ca-certificates openssl sudo nano locales >/dev/null"
in_ct "sed -i 's/^# *de_DE.UTF-8/de_DE.UTF-8/' /etc/locale.gen && locale-gen >/dev/null 2>&1 || true"
in_ct "timedatectl set-timezone Europe/Luxembourg 2>/dev/null || ln -sf /usr/share/zoneinfo/Europe/Luxembourg /etc/localtime"
in_ct "curl -fsSL https://get.docker.com | sh >/dev/null"
in_ct "docker --version && docker compose version" || die "Docker-Installation fehlgeschlagen."
ok "Docker installiert"

# --------------------------------------------------------------------
step "Mailhub-Dateien übertragen"
TMP=$(mktemp)
sed -n '/^__PAYLOAD_BELOW__$/,$p' "$0" | tail -n +2 | base64 -d > "$TMP"
pct push "$CTID" "$TMP" /tmp/mailhub.tar.gz
rm -f "$TMP"
in_ct "mkdir -p ${APP_DIR} && tar -xzf /tmp/mailhub.tar.gz -C ${APP_DIR} --strip-components=1 && rm /tmp/mailhub.tar.gz && chmod +x ${APP_DIR}/scripts/*.sh"
ok "Dateien in ${APP_DIR}"

# --------------------------------------------------------------------
step "Mailhub einrichten"
in_ct "cd ${APP_DIR} && ./scripts/setup.sh >/dev/null"
printf '%s\n%s\n' "$MB_PW1" "$MB_PW1" | pct exec "$CTID" -- bash -c "cd ${APP_DIR} && ./scripts/add-user.sh ${MAILBOX} >/dev/null"
unset MB_PW1 MB_PW2
ok "Postfach '${MAILBOX}' angelegt"

# --------------------------------------------------------------------
step "Container bauen und starten (lädt Images, kann 5–10 Minuten dauern)"
in_ct "cd ${APP_DIR} && docker compose pull -q --ignore-buildable && docker compose up -d --build"
sleep 5
in_ct "cd ${APP_DIR} && docker compose ps --format 'table {{.Name}}\t{{.Status}}'"

CT_IP=$(in_ct "hostname -I | awk '{print \$1}'")

cat <<EOF

${c_ok}${c_b}Fertig!${c_0}

  Webmail:        http://${CT_IP}:8080     (Benutzer: ${MAILBOX})
  Handy/Thunderbird/Flectar Mail:
                  IMAP-Server ${CT_IP}, Port 993, SSL/TLS, Benutzer ${MAILBOX}

Die KI lädt im Hintergrund ihr Modell (ca. 2 GB). Fortschritt:
  pct exec ${CTID} -- docker logs -f mailhub-sorter

${c_b}Jetzt noch deine Mailkonten eintragen:${c_0}
  1. In den Container wechseln:   pct enter ${CTID}
  2. cd ${APP_DIR}
  3. Passwörter eintragen:        nano .env
  4. Konten eintragen:            nano config/accounts.yml
                                  (Beispiele: config/accounts.example.yml)
  5. Testen ohne zu ändern:       docker compose run --rm sorter python sorter.py vorschau
  6. Übernehmen:                  docker compose restart sorter

Tipp: Gib dem Container im Router eine feste IP (DHCP-Reservierung),
damit sich die Adresse nicht ändert.
EOF
exit 0
