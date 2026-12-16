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
3D63z+1z+9w+t0/m+X/6XCZOAGgBAA==
