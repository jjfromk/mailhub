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
7XP73D63z+1z+9w+t8/tU/D8PzcfVVkAaAEA
