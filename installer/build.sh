#!/usr/bin/env bash
# Baut install-proxmox.sh (im Repo-Hauptordner) = Kopf + eingebettetes Mailhub-Archiv.
# Nach jeder Änderung am Mailhub ausführen:  ./installer/build.sh
set -euo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd)
out=$repo/install-proxmox.sh
tmp=$(mktemp -d)
mkdir "$tmp/mailhub"
( cd "$repo" && tar -cf - --exclude=.git --exclude=data --exclude=.env --exclude=__pycache__ \
    --exclude=installer --exclude=install-proxmox.sh \
    --exclude=config/accounts.yml --exclude=config/rules.yml . ) | tar -xf - -C "$tmp/mailhub"
tar -czf "$tmp/mailhub.tar.gz" -C "$tmp" mailhub
{ cat "$repo/installer/install-proxmox.head.sh"; echo "__PAYLOAD_BELOW__"; base64 -w 76 "$tmp/mailhub.tar.gz"; } > "$out"
chmod +x "$out"; rm -rf "$tmp"
echo "$out ($(du -h "$out" | cut -f1))"
