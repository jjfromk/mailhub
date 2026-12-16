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
5+a5eW6em+eS5/8CmqdbBgBAAQA=
