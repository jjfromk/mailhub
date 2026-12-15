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

CTID="${CTID:-120}"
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
if pct status "$CTID" >/dev/null 2>&1; then
  die "Container-ID $CTID ist schon vergeben. Andere ID wählen: CTID=121 bash $0"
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
__PAYLOAD_BELOW__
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
uW6um+uDr/8PRW4UdwAYAQA=
