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
uW6um+vmurlurpvr5vrg6/8BbBasAQAYAQA=
