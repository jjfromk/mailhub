#!/usr/bin/env bash
# Lokales Postfach anlegen oder Passwort ändern.
# Aufruf:  ./scripts/add-user.sh <name>      z. B. privat, salon
set -euo pipefail
cd "$(dirname "$0")/.."

name="${1:-}"
[ -n "$name" ] || { echo "Aufruf: $0 <name>"; exit 1; }
[[ "$name" =~ ^[a-z0-9._-]+$ ]] || { echo "Nur Kleinbuchstaben, Zahlen, . _ - erlaubt"; exit 1; }

read -rsp "Passwort für '$name': " pw1; echo
read -rsp "Wiederholen: " pw2; echo
[ "$pw1" = "$pw2" ] || { echo "Passwörter stimmen nicht überein"; exit 1; }
[ ${#pw1} -ge 10 ] || { echo "Bitte mindestens 10 Zeichen"; exit 1; }

hash=$(docker run --rm --entrypoint /dovecot/bin/doveadm dovecot/dovecot:2.4.2 pw -s SHA512-CRYPT -p "$pw1")
file=data/dovecot/users
tmp=$(mktemp)
sudo cat "$file" | grep -v "^${name}:" > "$tmp" || true
echo "${name}:${hash}::::::" >> "$tmp"
sudo cp "$tmp" "$file"
rm -f "$tmp"
sudo chown 1000:1000 "$file"
sudo chmod 640 "$file"

echo "Postfach '$name' gespeichert. Anmeldung im Webmail mit Benutzer '$name'."
