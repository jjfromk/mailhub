#!/usr/bin/env bash
# Einmalige Einrichtung: Ordner, Zertifikat, interne Zugangsdaten, Vorlagen.
# Aufruf im mailhub-Ordner:  ./scripts/setup.sh [salon]
set -euo pipefail
cd "$(dirname "$0")/.."

DOVECOT_IMAGE=dovecot/dovecot:2.4.2
VMAIL_UID=1000   # Benutzer "vmail" im Dovecot-Container

echo "==> Ordner anlegen"
# Falls "docker compose up" schon vor dem Setup lief, hat Docker leere Ordner
# statt Dateien angelegt – die werden hier entfernt.
for f in data/dovecot/users data/dovecot/master-users; do
  [ -d "$f" ] && sudo rmdir "$f" 2>/dev/null || true
done
mkdir -p data/dovecot/ssl data/vmail data/roundcube data/sorter data/ollama
[ -e data/dovecot/users ] || touch data/dovecot/users

if [ ! -f .env ]; then
  echo "==> .env aus Vorlage erstellen"
  cp .env.example .env
fi
chmod 600 .env

if ! grep -q '^MASTER_PASSWORD=.\+' .env; then
  echo "==> internes Passwort für den Sortierer erzeugen"
  pw=$(openssl rand -hex 24)
  sed -i "s/^MASTER_PASSWORD=.*/MASTER_PASSWORD=${pw}/" .env
fi
MASTER_USER=$(grep '^MASTER_USER=' .env | cut -d= -f2)
MASTER_PASSWORD=$(grep '^MASTER_PASSWORD=' .env | cut -d= -f2)

echo "==> Master-Zugang für Dovecot schreiben"
hash=$(docker run --rm --entrypoint /dovecot/bin/doveadm "$DOVECOT_IMAGE" pw -s SHA512-CRYPT -p "$MASTER_PASSWORD")
echo "${MASTER_USER}:${hash}" > data/dovecot/master-users

if [ ! -f data/dovecot/ssl/tls.crt ]; then
  echo "==> selbstsigniertes TLS-Zertifikat erstellen (10 Jahre)"
  openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
    -subj "/CN=mailhub" -addext "subjectAltName=DNS:mailhub,DNS:localhost" \
    -keyout data/dovecot/ssl/tls.key -out data/dovecot/ssl/tls.crt 2>/dev/null
fi

echo "==> Vorlagen kopieren (falls noch nicht vorhanden)"
if [ ! -f config/accounts.yml ]; then
  cat > config/accounts.yml <<'YML'
# Deine Mailkonten. Beispiele und Server-Adressen: accounts.example.yml
# Einfach die Liste unter "konten:" füllen (die eckigen Klammern dann entfernen).
konten: []
YML
fi
if [ ! -f config/rules.yml ]; then
  if [ "${1:-}" = "salon" ]; then
    cp config/rules.salon.example.yml config/rules.yml
  else
    cp config/rules.example.yml config/rules.yml
  fi
fi

echo "==> Rechte setzen"
chmod 600 config/accounts.yml
sudo chown -R ${VMAIL_UID}:${VMAIL_UID} data/vmail data/dovecot data/sorter config/accounts.yml
sudo chmod 750 data/vmail data/sorter data/dovecot data/dovecot/ssl
sudo chmod 640 data/dovecot/users data/dovecot/master-users data/dovecot/ssl/tls.key

cat <<EOF

Fertig. Nächste Schritte:
  1. Postfach anlegen:        ./scripts/add-user.sh privat
  2. Konten eintragen:        nano config/accounts.yml   (Passwörter in .env)
  3. Kategorien anpassen:     nano config/rules.yml
  4. Testen ohne zu ändern:   docker compose run --rm sorter python sorter.py vorschau
  5. Starten:                 docker compose up -d
  Webmail:                    http://<IP-dieses-Geräts>:$(grep '^WEBMAIL_PORT=' .env | cut -d= -f2)
EOF
