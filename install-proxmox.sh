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
__PAYLOAD_BELOW__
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
