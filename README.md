# Mailhub: alle Mails an einem Ort, lokal sortiert

Der Mailhub holt die Mails von allen deinen Konten (Gmail, GMX, POST, …) ab. Er sortiert sie wie Gmail in Kategorien und legt sie auf deinem eigenen Gerät ab. Lesen kannst du sie im Browser (Webmail), am Handy oder in Thunderbird.

```
Gmail ─┐
GMX ───┼─▶ Sortierer ─▶ Dovecot (dein Postfach) ─▶ Webmail / Handy / Thunderbird
POST ──┘    │  1. gelernte Absender
            │  2. feste Regeln (rules.yml)
            │  3. lokale KI (Ollama)
            └─ 4. sonst Posteingang
```

- **Alles bleibt lokal.** Die KI läuft auf deinem Gerät, es gibt keinen Cloud-Dienst.
- **Nichts geht verloren.** Die Mails bleiben bei deinen Anbietern, der Mailhub holt nur Kopien.
- **Er lernt dazu.** Verschiebst du eine Mail in einen anderen Ordner, merkt er sich den Absender. Die nächste Mail von diesem Absender landet dann direkt dort.
- **Doppelte Mails** (z. B. an zwei Adressen) werden nur einmal abgelegt.

| Bestandteil | Aufgabe | Adresse |
|---|---|---|
| Dovecot | speichert die Mails | IMAP mit TLS, Port 993 |
| Roundcube | Webmail | `http://<IP>:8080` |
| Sortierer | holt die Mails ab und sortiert sie | Logs: `docker compose logs -f sorter` |
| Ollama | lokale KI (optional) | nur intern |

---

## Schnellinstallation auf Proxmox (ein Befehl)

In der Proxmox-Weboberfläche den **Knoten** anklicken → **Shell**, dann:

```bash
curl -fsSL https://raw.githubusercontent.com/jjfromk/mailhub/main/install-proxmox.sh -o /root/install-proxmox.sh && bash /root/install-proxmox.sh
```

Das Skript legt den LXC-Container an (Standard: nächste freie ID, `local-lvm`, DHCP), installiert Docker und den Mailhub und fragt nur nach dem Postfach-Passwort. Andere Werte: `CTID=121 STORAGE=local-zfs bash /root/install-proxmox.sh`.

Die Anleitung unten beschreibt dieselben Schritte von Hand.

---

## A) Privat auf Proxmox

### 1. LXC-Container anlegen
In der Proxmox-Oberfläche: **Create CT**
- Template: **Debian 13** (Liste mit `pveam update && pveam available | grep debian`, herunterladen mit `pveam download local <name>`)
- **Unprivileged container:** ja
- Unter *Options → Features*: **nesting = 1** und **keyctl = 1** (nötig für Docker)
- CPU: 4 Kerne, RAM: **8 GB** (mit KI) oder 2 GB (ohne KI), Disk: 32 GB oder mehr

Oder per Shell auf dem Proxmox-Host (ID, Template-Name und Storage anpassen):
```bash
pct create 120 local:vztmpl/debian-13-standard_13.1-2_amd64.tar.zst --hostname mailhub --cores 4 --memory 8192 --rootfs local-lvm:32 --net0 name=eth0,bridge=vmbr0,ip=dhcp --unprivileged 1 --features nesting=1,keyctl=1 --onboot 1
```
```bash
pct start 120 && pct enter 120
```

### 2. Docker installieren (im Container)
```bash
apt update && apt install -y curl openssl sudo
```
```bash
curl -fsSL https://get.docker.com | sh
```

### 3. Mailhub einrichten
Kopiere den Ordner `mailhub` in den Container, z. B. von deinem PC aus mit `scp -r mailhub root@<IP>:/opt/`. Dann:
```bash
cd /opt/mailhub && ./scripts/setup.sh
```
```bash
./scripts/add-user.sh privat
```
Weiter mit **„Konten eintragen“** unten.

> Statt eines LXC geht auch eine Debian-VM. Die Schritte sind dieselben.

---

## B) Friseursalon auf dem Raspberry Pi 5 (8 GB)

### 1. System
- **Raspberry Pi OS Lite (64-bit)** mit dem Raspberry Pi Imager installieren. Dabei SSH aktivieren und einen Benutzer anlegen.
- **Empfehlung:** Eine SSD (NVMe-HAT oder USB) statt SD-Karte. SD-Karten gehen bei Dauerbetrieb oft kaputt, und hier liegen Geschäftsdaten.

### 2. Docker
```bash
sudo apt update && sudo apt install -y curl openssl
```
```bash
curl -fsSL https://get.docker.com | sudo sh && sudo usermod -aG docker $USER
```
Danach einmal ab- und wieder anmelden.

### 3. Mailhub mit Salon-Kategorien
```bash
cd ~/mailhub && ./scripts/setup.sh salon
```
```bash
./scripts/add-user.sh salon
```
In der `.env` für den Pi ein kleineres KI-Modell eintragen:
```
OLLAMA_MODEL=qwen2.5:1.5b
```
Die Salon-Kategorien sind: Posteingang, Termine, Kunden, Lieferanten, Rechnungen, Behörden & Steuer, Bewertungen, Werbung und Spam. Du kannst sie in `config/rules.yml` anpassen.

---

## Konten eintragen (beide Geräte)

1. **Passwörter in die `.env`** schreiben:
   ```bash
   nano .env
   ```
   ```
   GMAIL_APP_PASSWORT=abcdefghijklmnop
   ```
2. **Konten in `config/accounts.yml`** eintragen. Die Liste ist anfangs leer, Beispiele stehen in `config/accounts.example.yml`:
   ```bash
   sudo nano config/accounts.yml
   ```
   Bei `ziel:` steht das lokale Postfach, also `privat` oder `salon`.

**Gmail:** Unter myaccount.google.com → Sicherheit die 2-Faktor-Anmeldung einschalten und dann ein **App-Passwort** erstellen. Das normale Passwort funktioniert nicht.
**GMX / WEB.DE:** In den Einstellungen unter „POP3/IMAP Abruf“ den Zugriff erlauben.
**Outlook/Hotmail:** Microsoft lässt kein IMAP mit Passwort mehr zu. Richte im Outlook-Konto stattdessen eine automatische Weiterleitung an ein anderes Konto ein (z. B. GMX).

### Erst testen, dann starten
Mit diesem Befehl siehst du für die letzten 10 Mails jedes Kontos, wohin sie sortiert würden. Dabei wird nichts verändert:
```bash
docker compose run --rm sorter python sorter.py vorschau
```
Passt alles, startest du den Mailhub:
```bash
docker compose up -d
```
```bash
docker compose logs -f sorter
```
Beim ersten Start lädt der Mailhub das KI-Modell herunter (1–2 GB, einige Minuten). Danach holt er die Mails der letzten 30 Tage (`erstimport: days:30`) und ab dann alle 2 Minuten die neuen.

**Ältere Mails** holt er danach im Hintergrund nach, neueste zuerst, in jedem Durchlauf etwa 90 Sekunden lang (`ALTMAIL_SECONDS` in `.env`). Neue Mails haben immer Vorrang. Die KI prüft alte Mails nicht: Es zählen nur gelernte Absender und feste Regeln, alles andere kommt in die Standard-Kategorie. Mit `altmails_ordner: Archiv` in `config/rules.yml` landen sie stattdessen in einem eigenen Ordner. Verschiebst du eine alte Mail von dort in eine Kategorie, lernt der Mailhub den Absender. Pro Konto ausschalten: `altmails: keine` in `config/accounts.yml`. Gelesen-Status und Datum bleiben erhalten, doppelte Mails werden übersprungen.

**Alle Ordner holen** (`ordner: alle` in `config/accounts.yml`): Der Mailhub liest die Ordnerliste jedes Kontos selbst aus.

| Ordner beim Anbieter | Was passiert |
|---|---|
| Posteingang | wird einsortiert, neue Mails mit KI |
| eigene Ordner und Gmail-Labels | werden gleichnamig übernommen, auch Unterordner; gleichnamige Ordner mehrerer Konten werden zusammengelegt |
| Gesendet | → `Sent` |
| Spam | → `Junk` |
| Archiv, Gmail „Alle Nachrichten“ | werden ohne KI einsortiert (Regeln, gelernte Absender), sonst → `altmails_ordner` bzw. Standard |
| Papierkorb, Entwürfe, Gmail „Wichtig“/„Markiert“ | werden nicht geholt (bei Gmail Kopien aus „Alle Nachrichten“) |

Liegt eine Mail in mehreren Ordnern (typisch bei Gmail-Labels), wird sie nur einmal abgelegt, und zwar im ersten Treffer in der Reihenfolge der Tabelle. Einzelne Ordner schließt du mit `ordner_ausnahmen: ["Name"]` aus. `docker compose run --rm sorter python sorter.py vorschau` zeigt für jedes Konto, welcher Ordner wie behandelt wird.

Hinweis Gmail: Google begrenzt das Herunterladen per IMAP auf etwa 2,5 GB pro Tag. Ein großes Postfach braucht dann mehrere Tage, der Mailhub macht automatisch weiter. Prüfe vorher, ob der Speicherplatz des Containers reicht (`df -h /opt/mailhub`).

---

## Benutzen

- **Webmail:** `http://<IP-des-Geräts>:8080`, Anmeldung mit `privat` bzw. `salon` und dem Passwort aus `add-user.sh`.
- **Handy / Thunderbird:** IMAP-Server = IP des Geräts, Port **993**, SSL/TLS, Benutzer `privat`. Beim ersten Mal erscheint eine Zertifikatswarnung, weil das Zertifikat selbst erstellt ist. Die Warnung einmal bestätigen.
- **Antworten:** Der Mailhub ist zum **Lesen und Sortieren** gedacht. Antworte über das Originalkonto (Gmail-App usw.).
- **Falsch sortiert?** Verschieb die Mail einfach in den richtigen Ordner. Beim nächsten Durchlauf merkt sich der Mailhub den Absender.

### Von unterwegs zugreifen
Öffne **keine Ports im Router.** Installier stattdessen **Tailscale** auf dem Gerät und auf dem Handy:
```bash
curl -fsSL https://tailscale.com/install.sh | sh && sudo tailscale up
```
Danach erreichst du Webmail und IMAP über die Tailscale-IP, verschlüsselt und nur für deine Geräte.

---

## Regeln anpassen (`config/rules.yml`)

```yaml
regeln:
  - name: Mein Verein
    kategorie: allgemein
    von: [verein-xy.lu]

  - name: Großhändler
    kategorie: lieferanten
    von: [hairshop.example, friseurbedarf]
    konten: salon-gmail        # nur für dieses Konto
```
Mögliche Bedingungen sind `von`, `an`, `betreff`, `text`, `hat_header` und `header`. Mit `re:` davor kannst du reguläre Ausdrücke verwenden. Änderungen gelten ab dem nächsten Durchlauf, ein Neustart ist nicht nötig.

**Neue Kategorie:** Trag sie unter `kategorien:` ein und gib ihr eine gute `beschreibung`, denn danach entscheidet die KI. Den Ordner legt der Mailhub selbst an.

**Ohne KI betreiben:** In der `.env` die Zeilen `COMPOSE_PROFILES=` und `OLLAMA_URL=` leer lassen. Dann sortieren nur Regeln und gelernte Absender.

---

## Datensicherung

Alles Wichtige liegt im Ordner `data/` (Mails, gelernte Absender), dazu kommen `config/` und `.env`.
- **Proxmox:** Unter *Datacenter → Backup* eine tägliche Sicherung des Containers einrichten (vzdump).
- **Raspberry:** Den Ordner regelmäßig auf ein NAS oder einen USB-Stick kopieren, z. B. per Cronjob:
  ```bash
  sudo rsync -a --delete ~/mailhub/ /mnt/backup/mailhub/
  ```

Für den Salon (DSGVO): Die Kundendaten bleiben auf dem Pi im Laden. Schütz den Zugang mit einem starken Passwort und mach regelmäßig Backups.

---

## Befehle im Überblick

| Was | Befehl |
|---|---|
| Starten / Stoppen | `docker compose up -d` / `docker compose down` |
| Live-Protokoll | `docker compose logs -f sorter` |
| Vorschau der Sortierung | `docker compose run --rm sorter python sorter.py vorschau 20` |
| KI prüfen | `docker compose run --rm sorter python sorter.py test-ki` |
| Weiteres Postfach / Passwort ändern | `./scripts/add-user.sh <name>`, danach `docker compose restart dovecot` |
| Update | `docker compose pull --ignore-buildable && docker compose up -d --build` |

## Fehlersuche

- **„Anmeldung fehlgeschlagen“ in der Vorschau:** Für Gmail brauchst du ein App-Passwort, bei GMX muss IMAP in den Einstellungen erlaubt sein.
- **KI langsam auf dem Pi:** Mit `qwen2.5:1.5b` dauert eine Mail etwa 5–15 Sekunden. Für einen Salon reicht das. Der Erstimport vieler Mails dauert entsprechend länger.
- **Webmail zeigt nichts:** Prüf, ob alle Dienste laufen (`docker compose ps`) und was Dovecot meldet (`docker compose logs dovecot`).

---

## Für Entwickler

`install-proxmox.sh` enthält alle Dateien dieses Repos eingebettet. Nach Änderungen neu bauen:
```bash
./installer/build.sh
```

