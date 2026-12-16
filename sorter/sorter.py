#!/usr/bin/env python3
"""
Mailhub-Sortierer

Holt neue Mails von allen eingetragenen Konten (IMAP), ordnet jede einer
Kategorie zu und legt sie im lokalen Dovecot-Postfach im passenden Ordner ab.

Reihenfolge der Zuordnung:
  1. Gelernte Absender (Mails, die du selbst in einen anderen Ordner verschoben hast)
  2. Feste Regeln aus rules.yml
  3. Lokale KI (Ollama), falls eingeschaltet
  4. Standard-Kategorie

Ältere Mails (vor dem Erstimport-Zeitraum) holt er danach nach und nach im
Hintergrund nach („Altmails“). Diese prüft die KI nicht: nur gelernte Absender
und feste Regeln, alles andere kommt in die Standard-Kategorie oder in den
Ordner aus 'altmails_ordner' (rules.yml).

Aufruf:
  python sorter.py            # Dauerbetrieb (Standard im Container)
  python sorter.py once       # ein Durchlauf, dann Ende
  python sorter.py vorschau   # zeigt für die letzten Mails jedes Kontos,
                              # wohin sie sortiert würden – ohne etwas zu ändern
  python sorter.py test-ki    # prüft, ob die KI erreichbar ist
"""

from __future__ import annotations

import email
import email.policy
import email.utils
import html
import imaplib
import json
import logging
import os
import re
import sqlite3
import ssl
import sys
import time
import urllib.error
import urllib.request
from dataclasses import dataclass, field
from datetime import datetime, timedelta, timezone
from pathlib import Path

import yaml

CONFIG_DIR = Path(os.environ.get("CONFIG_DIR", "/config"))
STATE_DIR = Path(os.environ.get("STATE_DIR", "/state"))
LOCAL_HOST = os.environ.get("LOCAL_IMAP_HOST", "dovecot")
LOCAL_PORT = int(os.environ.get("LOCAL_IMAP_PORT", "31143"))
MASTER_USER = os.environ.get("MASTER_USER", "sorter")
MASTER_PASSWORD = os.environ.get("MASTER_PASSWORD", "")
POLL_SECONDS = int(os.environ.get("POLL_SECONDS", "120"))
OLLAMA_URL = os.environ.get("OLLAMA_URL", "").rstrip("/")
OLLAMA_MODEL = os.environ.get("OLLAMA_MODEL", "qwen2.5:3b")
OLLAMA_TIMEOUT = int(os.environ.get("OLLAMA_TIMEOUT", "300"))
MAX_BODY_CHARS = int(os.environ.get("MAX_BODY_CHARS", "1500"))
LOG_LEVEL = os.environ.get("LOG_LEVEL", "INFO").upper()
# Wie viele Sekunden pro Durchlauf für das Nachholen alter Mails verwendet werden
ALTMAIL_SECONDS = int(os.environ.get("ALTMAIL_SECONDS", "90"))
ALTMAIL_CHUNK = 50

KEYWORD_PREFIX = "$mh_"

logging.basicConfig(
    level=LOG_LEVEL,
    format="%(asctime)s %(levelname)-7s %(message)s",
    datefmt="%Y-%m-%d %H:%M:%S",
)
log = logging.getLogger("mailhub")


# --------------------------------------------------------------------------
# Konfiguration
# --------------------------------------------------------------------------

def _env_expand(value):
    """Erlaubt ${VARIABLE} in YAML-Werten (z. B. für Passwörter aus .env)."""
    if isinstance(value, str):
        return re.sub(r"\$\{(\w+)\}", lambda m: os.environ.get(m.group(1), ""), value)
    if isinstance(value, list):
        return [_env_expand(v) for v in value]
    if isinstance(value, dict):
        return {k: _env_expand(v) for k, v in value.items()}
    return value


@dataclass
class Category:
    key: str
    folder: str
    description: str = ""

    @property
    def keyword(self) -> str:
        return KEYWORD_PREFIX + re.sub(r"[^a-z0-9_]", "_", self.key.lower())


@dataclass
class Rule:
    name: str
    category: str
    conditions: dict
    accounts: list[str] = field(default_factory=list)


@dataclass
class Account:
    name: str
    host: str
    user: str
    password: str
    target: str
    port: int = 993
    ssl: bool = True
    folders: list[str] | None = field(default_factory=lambda: ["INBOX"])  # None = alle
    exclude: list[str] = field(default_factory=list)
    initial_import: str = "days:30"
    old_mails: str = "alle"             # alle | keine  (ältere Mails ohne KI nachholen)
    keep_seen: bool = True
    after_import: str = "keep"          # keep | delete | move:<Ordner>
    enabled: bool = True
    verify_tls: bool = True


@dataclass
class Config:
    categories: dict[str, Category]
    default_category: str
    rules: list[Rule]
    accounts: list[Account]
    ai_enabled: bool
    ai_hint: str
    old_mail_folder: str | None = None  # Ordner für Altmails ohne Regel-Treffer


def _parse_folders(value) -> list[str] | None:
    if isinstance(value, str):
        return None if value.strip().lower() in ("alle", "all") else [value]
    return [str(v) for v in (value or ["INBOX"])]


def load_config() -> Config:
    acc_file = CONFIG_DIR / "accounts.yml"
    rules_file = CONFIG_DIR / "rules.yml"
    if not acc_file.exists():
        sys.exit(f"Fehlt: {acc_file} (Vorlage: accounts.example.yml kopieren)")
    if not rules_file.exists():
        sys.exit(f"Fehlt: {rules_file} (Vorlage: rules.example.yml kopieren)")

    acc_raw = _env_expand(yaml.safe_load(acc_file.read_text(encoding="utf-8")) or {})
    rules_raw = yaml.safe_load(rules_file.read_text(encoding="utf-8")) or {}

    categories: dict[str, Category] = {}
    for key, c in (rules_raw.get("kategorien") or {}).items():
        c = c or {}
        categories[key] = Category(
            key=key,
            folder=c.get("ordner", key),
            description=c.get("beschreibung", ""),
        )
    if not categories:
        sys.exit("rules.yml: keine 'kategorien' definiert")

    default = rules_raw.get("standard", next(iter(categories)))
    if default not in categories:
        sys.exit(f"rules.yml: Standard-Kategorie '{default}' existiert nicht")

    rules = []
    for r in rules_raw.get("regeln") or []:
        cat = r.get("kategorie")
        if cat not in categories:
            log.warning("Regel '%s': unbekannte Kategorie '%s' – übersprungen", r.get("name"), cat)
            continue
        conds = {k: v for k, v in r.items() if k not in ("name", "kategorie", "konten")}
        accs = r.get("konten") or []
        rules.append(Rule(name=r.get("name", cat), category=cat, conditions=conds,
                          accounts=[accs] if isinstance(accs, str) else accs))

    accounts = []
    for a in acc_raw.get("konten") or []:
        accounts.append(Account(
            name=a["name"],
            host=a["server"],
            port=int(a.get("port", 993)),
            ssl=bool(a.get("ssl", True)),
            user=a["benutzer"],
            password=str(a["passwort"]),
            target=a["ziel"],
            folders=_parse_folders(a.get("ordner", ["INBOX"])),
            exclude=[str(x) for x in (a.get("ordner_ausnahmen") or [])],
            initial_import=str(a.get("erstimport", "days:30")),
            old_mails=str(a.get("altmails", "alle")),
            keep_seen=bool(a.get("gelesen_uebernehmen", True)),
            after_import=str(a.get("nach_import", "keep")),
            enabled=bool(a.get("aktiv", True)),
            verify_tls=bool(a.get("zertifikat_pruefen", True)),
        ))

    ai = rules_raw.get("ki") or {}
    return Config(
        categories=categories,
        default_category=default,
        rules=rules,
        accounts=accounts,
        ai_enabled=bool(ai.get("aktiv", True)) and bool(OLLAMA_URL),
        ai_hint=ai.get("hinweis", ""),
        old_mail_folder=(str(rules_raw["altmails_ordner"]).strip() or None)
        if rules_raw.get("altmails_ordner") else None,
    )


# --------------------------------------------------------------------------
# Zustand (welche Mails schon geholt wurden, gelernte Absender)
# --------------------------------------------------------------------------

class State:
    def __init__(self, path: Path):
        path.parent.mkdir(parents=True, exist_ok=True)
        self.db = sqlite3.connect(path)
        self.db.executescript(
            """
            CREATE TABLE IF NOT EXISTS cursor (
                account TEXT, folder TEXT, uidvalidity INTEGER, last_uid INTEGER,
                PRIMARY KEY (account, folder));
            CREATE TABLE IF NOT EXISTS seen_msgid (
                target TEXT, msgid TEXT, PRIMARY KEY (target, msgid));
            CREATE TABLE IF NOT EXISTS learned (
                target TEXT, sender TEXT, category TEXT, updated TEXT,
                PRIMARY KEY (target, sender));
            CREATE TABLE IF NOT EXISTS backfill (
                account TEXT, folder TEXT, uidvalidity INTEGER,
                below INTEGER, before TEXT, done INTEGER,
                PRIMARY KEY (account, folder));
            CREATE TABLE IF NOT EXISTS log (
                ts TEXT, account TEXT, target TEXT, sender TEXT, subject TEXT,
                category TEXT, reason TEXT);
            """
        )
        self.db.commit()

    def get_cursor(self, account, folder):
        return self.db.execute(
            "SELECT uidvalidity, last_uid FROM cursor WHERE account=? AND folder=?",
            (account, folder)).fetchone()

    def set_cursor(self, account, folder, uidvalidity, last_uid):
        self.db.execute(
            "INSERT OR REPLACE INTO cursor VALUES (?,?,?,?)",
            (account, folder, uidvalidity, last_uid))
        self.db.commit()

    def get_backfill(self, account, folder):
        return self.db.execute(
            "SELECT uidvalidity, below, before, done FROM backfill WHERE account=? AND folder=?",
            (account, folder)).fetchone()

    def set_backfill(self, account, folder, uidvalidity, below, before, done):
        self.db.execute(
            "INSERT OR REPLACE INTO backfill VALUES (?,?,?,?,?,?)",
            (account, folder, uidvalidity, below, before, int(done)))
        self.db.commit()

    def msgid_known(self, target, msgid):
        if not msgid:
            return False
        return self.db.execute(
            "SELECT 1 FROM seen_msgid WHERE target=? AND msgid=?", (target, msgid)).fetchone() is not None

    def remember_msgid(self, target, msgid):
        if msgid:
            self.db.execute("INSERT OR IGNORE INTO seen_msgid VALUES (?,?)", (target, msgid))

    def learned_category(self, target, sender):
        row = self.db.execute(
            "SELECT category FROM learned WHERE target=? AND sender=?", (target, sender)).fetchone()
        return row[0] if row else None

    def learn(self, target, sender, category):
        self.db.execute(
            "INSERT OR REPLACE INTO learned VALUES (?,?,?,?)",
            (target, sender, category, datetime.now().isoformat(timespec="seconds")))
        self.db.commit()

    def add_log(self, account, target, sender, subject, category, reason):
        self.db.execute(
            "INSERT INTO log VALUES (?,?,?,?,?,?,?)",
            (datetime.now().isoformat(timespec="seconds"), account, target, sender,
             subject[:200], category, reason))

    def commit(self):
        self.db.commit()


# --------------------------------------------------------------------------
# Mail-Hilfsfunktionen
# --------------------------------------------------------------------------

@dataclass
class MailInfo:
    raw: bytes
    msg: email.message.EmailMessage
    sender: str
    sender_addr: str
    to: str
    subject: str
    msgid: str

    @classmethod
    def parse(cls, raw: bytes) -> "MailInfo":
        msg = email.message_from_bytes(raw, policy=email.policy.default)

        def h(name):
            try:
                return str(msg.get(name, "") or "")
            except Exception:  # kaputte Header
                return ""

        sender = h("From")
        addr = email.utils.parseaddr(sender)[1].lower()
        to = ", ".join(filter(None, [h("To"), h("Cc"), h("Delivered-To")]))
        return cls(raw=raw, msg=msg, sender=sender, sender_addr=addr, to=to,
                   subject=h("Subject"), msgid=h("Message-ID").strip())

    def header(self, name) -> str | None:
        try:
            v = self.msg.get(name)
        except Exception:
            return None
        return None if v is None else str(v)

    def text(self, limit=MAX_BODY_CHARS) -> str:
        plain, htm = None, None
        try:
            for part in self.msg.walk():
                if part.is_multipart() or part.get_content_disposition() == "attachment":
                    continue
                ctype = part.get_content_type()
                if ctype == "text/plain" and plain is None:
                    plain = part.get_content()
                elif ctype == "text/html" and htm is None:
                    htm = part.get_content()
        except Exception:
            pass
        text = plain
        if not text and htm:
            text = re.sub(r"(?is)<(script|style).*?</\1>", " ", htm)
            text = re.sub(r"(?s)<[^>]+>", " ", text)
            text = html.unescape(text)
        text = re.sub(r"\s+", " ", text or "").strip()
        return text[:limit]


def _match_one(pattern, value: str) -> bool:
    if value is None:
        return False
    pattern = str(pattern)
    if pattern.startswith("re:"):
        return re.search(pattern[3:], value, re.IGNORECASE) is not None
    return pattern.lower() in value.lower()


def _match_any(patterns, value) -> bool:
    if not isinstance(patterns, list):
        patterns = [patterns]
    return any(_match_one(p, value) for p in patterns)


def rule_matches(rule: Rule, mail: MailInfo, account: Account) -> bool:
    if rule.accounts and account.name not in rule.accounts:
        return False
    c = rule.conditions
    if not c:
        return False
    for key, pat in c.items():
        if key == "von":
            if not _match_any(pat, mail.sender):
                return False
        elif key == "an":
            if not _match_any(pat, mail.to):
                return False
        elif key == "betreff":
            if not _match_any(pat, mail.subject):
                return False
        elif key == "text":
            if not _match_any(pat, mail.text(5000)):
                return False
        elif key == "hat_header":
            names = pat if isinstance(pat, list) else [pat]
            if not any(mail.header(n) is not None for n in names):
                return False
        elif key == "header":
            for hname, hpat in (pat or {}).items():
                if not _match_any(hpat, mail.header(hname) or ""):
                    return False
        else:
            log.warning("Regel '%s': unbekannte Bedingung '%s'", rule.name, key)
            return False
    return True


# --------------------------------------------------------------------------
# KI (Ollama)
# --------------------------------------------------------------------------

def _http_json(url, payload=None, timeout=30):
    data = json.dumps(payload).encode() if payload is not None else None
    req = urllib.request.Request(url, data=data, headers={"Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return json.loads(r.read().decode())


def ensure_model():
    """Lädt das KI-Modell herunter, falls es noch nicht vorhanden ist."""
    try:
        tags = _http_json(f"{OLLAMA_URL}/api/tags", timeout=10)
    except Exception as e:
        log.warning("KI nicht erreichbar (%s) – sortiere nur mit Regeln", e)
        return False
    names = {m.get("name") for m in tags.get("models", [])}
    if OLLAMA_MODEL in names or f"{OLLAMA_MODEL}:latest" in names:
        return True
    log.info("Lade KI-Modell %s herunter (einmalig, kann einige Minuten dauern) …", OLLAMA_MODEL)
    try:
        _http_json(f"{OLLAMA_URL}/api/pull", {"model": OLLAMA_MODEL, "stream": False}, timeout=3600)
        log.info("KI-Modell %s bereit", OLLAMA_MODEL)
        return True
    except Exception as e:
        log.error("Modell-Download fehlgeschlagen: %s", e)
        return False


def ai_classify(cfg: Config, mail: MailInfo, account: Account) -> str | None:
    cats = cfg.categories
    lines = "\n".join(f"- {k}: {c.description or c.folder}" for k, c in cats.items())
    system = (
        "Du sortierst eingehende E-Mails in genau eine Kategorie.\n"
        f"Kategorien:\n{lines}\n"
        + (f"\nHinweise:\n{cfg.ai_hint}\n" if cfg.ai_hint else "")
        + "\nAntworte ausschließlich mit JSON im Format {\"kategorie\": \"<name>\"}."
    )
    user = (
        f"Konto: {account.name}\n"
        f"Von: {mail.sender}\n"
        f"An: {mail.to}\n"
        f"Betreff: {mail.subject}\n"
        f"Newsletter-Header vorhanden: {'ja' if mail.header('List-Unsubscribe') else 'nein'}\n"
        f"Text:\n{mail.text()}"
    )
    payload = {
        "model": OLLAMA_MODEL,
        "stream": False,
        "messages": [{"role": "system", "content": system},
                     {"role": "user", "content": user}],
        "format": {
            "type": "object",
            "properties": {"kategorie": {"type": "string", "enum": list(cats)}},
            "required": ["kategorie"],
        },
        "options": {"temperature": 0, "num_ctx": 4096},
        "keep_alive": "30m",
    }
    try:
        res = _http_json(f"{OLLAMA_URL}/api/chat", payload, timeout=OLLAMA_TIMEOUT)
        answer = json.loads(res["message"]["content"]).get("kategorie")
        if answer in cats:
            return answer
        log.warning("KI-Antwort ungültig: %r", answer)
    except Exception as e:
        log.warning("KI-Fehler: %s", e)
    return None


# --------------------------------------------------------------------------
# Sortieren
# --------------------------------------------------------------------------

def classify(cfg: Config, state: State | None, mail: MailInfo, account: Account,
             use_ai: bool) -> tuple[str, str]:
    if state is not None and mail.sender_addr:
        learned = state.learned_category(account.target, mail.sender_addr)
        if learned in cfg.categories:
            return learned, "gelernt"
    for rule in cfg.rules:
        if rule_matches(rule, mail, account):
            return rule.category, f"regel:{rule.name}"
    if use_ai:
        cat = ai_classify(cfg, mail, account)
        if cat:
            return cat, "ki"
    return cfg.default_category, "standard"


# --------------------------------------------------------------------------
# IMAP
# --------------------------------------------------------------------------

def _q(name: str) -> str:
    """Ordnernamen für IMAP in Anführungszeichen setzen (modified UTF-7)."""
    return '"' + _imap_utf7(name).replace("\\", "\\\\").replace('"', '\\"') + '"'


def _imap_utf7(s: str) -> str:
    out, buf = [], []

    def flush():
        if buf:
            import base64
            b = base64.b64encode("".join(buf).encode("utf-16-be")).decode().rstrip("=")
            out.append("&" + b.replace("/", ",") + "-")
            buf.clear()

    for ch in s:
        if 0x20 <= ord(ch) <= 0x7E:
            flush()
            out.append("&-" if ch == "&" else ch)
        else:
            buf.append(ch)
    flush()
    return "".join(out)


def connect_source(acc: Account) -> imaplib.IMAP4:
    ctx = ssl.create_default_context()
    if not acc.verify_tls:  # nur für eigene Server mit selbstsigniertem Zertifikat
        ctx.check_hostname = False
        ctx.verify_mode = ssl.CERT_NONE
    if acc.ssl:
        conn = imaplib.IMAP4_SSL(acc.host, acc.port, ssl_context=ctx, timeout=60)
    else:
        conn = imaplib.IMAP4(acc.host, acc.port, timeout=60)
        conn.starttls(ssl_context=ctx)
    conn.login(acc.user, acc.password)
    return conn


def connect_local(target: str) -> imaplib.IMAP4:
    conn = imaplib.IMAP4(LOCAL_HOST, LOCAL_PORT, timeout=60)
    conn.login(f"{target}*{MASTER_USER}", MASTER_PASSWORD)
    return conn


def ensure_folders(local: imaplib.IMAP4, cfg: Config):
    typ, data = local.list()
    existing = set()
    for line in data or []:
        if not line:
            continue
        m = re.search(rb'"(?:[^"\\]|\\.)*"\s+(.*)$', line)
        if m:
            existing.add(m.group(1).decode().strip('"'))
    folders = [c.folder for c in cfg.categories.values()]
    if cfg.old_mail_folder:
        folders.append(cfg.old_mail_folder)
    for folder in dict.fromkeys(folders):
        if folder.upper() == "INBOX":
            continue
        enc = _imap_utf7(folder)
        if enc not in existing:
            local.create(_q(folder))
            existing.add(enc)
            log.info("Ordner angelegt: %s", folder)
        local.subscribe(_q(folder))


def _status_uid(conn, folder):
    typ, data = conn.status(_q(folder), "(UIDVALIDITY UIDNEXT)")
    if typ != "OK":
        raise RuntimeError(f"Ordner '{folder}' nicht lesbar: {data[0].decode(errors='replace') if data else typ}")
    s = data[0].decode()
    uv = int(re.search(r"UIDVALIDITY (\d+)", s).group(1))
    nxt = int(re.search(r"UIDNEXT (\d+)", s).group(1))
    return uv, nxt


def _fetch_message(conn, uid):
    typ, data = conn.uid("fetch", str(uid), "(FLAGS INTERNALDATE BODY.PEEK[])")
    raw, meta = None, b""
    for item in data or []:
        if isinstance(item, tuple):
            meta += item[0]
            raw = item[1]
        elif isinstance(item, bytes):
            meta += item
    if raw is None:
        return None, b"", None
    flags = re.search(rb"FLAGS \(([^)]*)\)", meta)
    idate = re.search(rb'INTERNALDATE "([^"]+)"', meta)
    return raw, (flags.group(1) if flags else b""), (idate.group(1).decode() if idate else None)


def _initial_uids(conn, acc: Account, uidnext: int) -> list[int]:
    mode = acc.initial_import.strip().lower()
    if mode in ("none", "keine", "nichts"):
        return []
    if mode in ("all", "alle"):
        typ, data = conn.uid("search", None, "ALL")
    else:
        days = int(mode.split(":", 1)[1]) if ":" in mode else 30
        since = (datetime.now() - timedelta(days=days)).strftime("%d-%b-%Y")
        typ, data = conn.uid("search", None, "SINCE", since)
    return sorted(int(x) for x in (data[0] or b"").split())


def _imap_utf7_decode(s: str) -> str:
    """Ordnernamen vom Server (modified UTF-7) in normalen Text umwandeln."""
    import base64

    def dec(m):
        b = m.group(1)
        if b == "":
            return "&"
        b = b.replace(",", "/")
        b += "=" * (-len(b) % 4)
        return base64.b64decode(b).decode("utf-16-be")

    return re.sub(r"&([A-Za-z0-9+,]*)-", dec, s)


# Ordner-Arten beim Import aller Ordner:
#   sort    – Posteingang: einsortieren (neue Mails mit KI, alte ohne)
#   mirror  – eigener Ordner, Gesendet, Spam: in gleichnamigen Ordner übernehmen
#   archive – Archiv / „Alle Nachrichten“: ohne KI einsortieren (Regeln, gelernte Absender)
#   skip    – Papierkorb, Entwürfe, Gmail „Wichtig“/„Markiert“ (Doppel)
SPECIAL_NAMES = {
    "sent": {"sent", "gesendet", "sent messages", "sent items", "sent mail",
             "gesendete objekte", "gesendete elemente", "envoyés", "éléments envoyés"},
    "junk": {"junk", "spam", "junk e-mail", "junk-e-mail", "unerwünscht", "courrier indésirable"},
    "trash": {"trash", "papierkorb", "deleted messages", "deleted items", "gelöschte objekte",
              "gelöschte elemente", "bin", "corbeille"},
    "drafts": {"drafts", "entwürfe", "brouillons"},
    "archive": {"archive", "archiv", "all mail", "alle nachrichten", "archives"},
}
SPECIAL_FLAGS = {"\\sent": "sent", "\\junk": "junk", "\\trash": "trash", "\\drafts": "drafts",
                 "\\all": "archive", "\\archive": "archive", "\\important": "skip",
                 "\\flagged": "skip"}


@dataclass
class FolderPlan:
    source: str        # Name auf dem Server (lesbar)
    kind: str          # sort | mirror | archive
    local: str | None  # Zielordner bei mirror


def _list_folders(conn) -> list[tuple[str, str, str]]:
    """(Name, Trennzeichen, Flags) aller Ordner auf dem Server."""
    typ, data = conn.list()
    out, items, i = [], data or [], 0
    while i < len(items):
        it = items[i]
        if isinstance(it, tuple):  # Name als Literal {n}
            line, name = it[0].decode(errors="replace"), it[1].decode(errors="replace")
            m = re.match(r'\((.*?)\)\s+(NIL|"(?:[^"\\]|\\.)*")', line)
            if m:
                delim = "" if m.group(2) == "NIL" else m.group(2)[1:-1].replace("\\\\", "\\")
                out.append((name, delim, m.group(1)))
        elif it:
            line = it.decode(errors="replace")
            m = re.match(r'\((.*?)\)\s+(NIL|"(?:[^"\\]|\\.)*")\s+(.*)$', line)
            if m:
                delim = "" if m.group(2) == "NIL" else m.group(2)[1:-1].replace("\\\\", "\\")
                name = m.group(3).strip()
                if name.startswith('"') and name.endswith('"'):
                    name = name[1:-1].replace('\\"', '"').replace("\\\\", "\\")
                out.append((name, delim, m.group(1)))
        i += 1
    return [(_imap_utf7_decode(n), d, f) for n, d, f in out]


def folder_plan(acc: Account, conn) -> list[FolderPlan]:
    if acc.folders is not None:
        return [FolderPlan(f, "sort", None) for f in acc.folders]
    excluded = {e.lower() for e in acc.exclude}
    sort_, mine, sent, junk, archive = [], [], [], [], []
    for name, delim, flags in _list_folders(conn):
        fl = {f.lower() for f in flags.split()}
        if fl & {"\\noselect", "\\nonexistent"} or name.lower() in excluded:
            continue
        if name.upper() == "INBOX":
            sort_.append(FolderPlan("INBOX", "sort", None))
            continue
        parts = name.split(delim) if delim else [name]
        if parts and parts[0].upper() == "INBOX" and len(parts) > 1:
            parts = parts[1:]  # „INBOX/Ordner“ → „Ordner“
        special = next((SPECIAL_FLAGS[f] for f in fl if f in SPECIAL_FLAGS), None)
        gmail_sys = parts[0].lower() in ("[gmail]", "[google mail]")
        if special is None and (len(parts) == 1 or (gmail_sys and len(parts) == 2)):
            special = next((k for k, names in SPECIAL_NAMES.items()
                            if parts[-1].lower() in names), None)
        if special in ("skip", "trash", "drafts"):
            continue
        if special == "sent":
            sent.append(FolderPlan(name, "mirror", "Sent"))
        elif special == "junk":
            junk.append(FolderPlan(name, "mirror", "Junk"))
        elif special == "archive":
            archive.append(FolderPlan(name, "archive", None))
        elif gmail_sys:
            continue  # sonstige Gmail-Systemordner
        else:
            local = "/".join(p.replace("/", "-") for p in parts)
            mine.append(FolderPlan(name, "mirror", local))
    # Reihenfolge wichtig: gleiche Mail landet dort, wo sie zuerst gefunden wird
    return sort_ + mine + sent + junk + archive


_local_created: set[tuple[int, str]] = set()


def ensure_local_folder(local: imaplib.IMAP4, name: str):
    key = (id(local), name)
    if key in _local_created or name.upper() == "INBOX":
        return
    local.create(_q(name))  # „existiert schon“ ist kein Fehler
    local.subscribe(_q(name))
    _local_created.add(key)


def place_mail(cfg: Config, state: State, acc: Account, plan: FolderPlan, mail: MailInfo,
               use_ai: bool, old: bool) -> tuple[str | None, str, str]:
    """Entscheidet (Kategorie, Grund, Zielordner) für eine Mail.
    old=True: Altmail bzw. Archiv-Ordner – nie KI, ohne Treffer ggf. in den Altmail-Ordner."""
    if plan.kind == "mirror":
        return None, f"ordner:{plan.source}", plan.local
    old = old or plan.kind == "archive"
    cat_key, reason = classify(cfg, state, mail, acc, use_ai and not old)
    folder = cfg.categories[cat_key].folder
    if old:
        reason = f"altmail, {reason}"
        if reason.endswith("standard") and cfg.old_mail_folder:
            folder = cfg.old_mail_folder
    return cat_key, reason, folder


def store_mail(cfg: Config, state: State, acc: Account, local: imaplib.IMAP4,
               mail: MailInfo, flags: bytes, idate: str | None,
               cat_key: str | None, reason: str, folder: str):
    """Legt eine Mail im lokalen Postfach ab und merkt sie sich."""
    ensure_local_folder(local, folder)
    new_flags = [cfg.categories[cat_key].keyword] if cat_key else []
    if acc.keep_seen and b"\\Seen" in flags:
        new_flags.append("\\Seen")
    if b"\\Flagged" in flags:
        new_flags.append("\\Flagged")
    if b"\\Answered" in flags:
        new_flags.append("\\Answered")
    header = (f"X-Mailhub-Konto: {acc.name}\r\n"
              f"X-Mailhub-Kategorie: {cat_key or '-'} ({reason})\r\n").encode()
    date_arg = f'"{idate}"' if idate else None  # Originaldatum behalten
    typ, resp = local.append(_q(folder), "(" + " ".join(new_flags) + ")", date_arg, header + mail.raw)
    if typ != "OK":
        raise RuntimeError(f"Ablegen in '{folder}' fehlgeschlagen: {resp}")
    state.remember_msgid(acc.target, mail.msgid)
    state.add_log(acc.name, acc.target, mail.sender_addr, mail.subject, cat_key or "", reason)


def _get_local(cfg, acc, locals_):
    local = locals_.get(acc.target)
    if local is None:
        local = connect_local(acc.target)
        ensure_folders(local, cfg)
        locals_[acc.target] = local
    return local


def import_account(cfg: Config, state: State, acc: Account, use_ai: bool, locals_: dict):
    src = connect_source(acc)
    try:
        plans = folder_plan(acc, src)
        for plan in plans:
            folder = plan.source
            try:
                uv, uidnext = _status_uid(src, folder)
            except Exception as e:
                log.error("[%s] %s", acc.name, e)
                continue
            readonly = acc.after_import == "keep" or plan.kind != "sort"
            src.select(_q(folder), readonly=readonly)
            cur = state.get_cursor(acc.name, folder)
            initial = cur is None or cur[0] != uv
            if initial:
                if cur is not None:
                    log.warning("[%s/%s] UIDVALIDITY geändert – lese Ordner neu ein", acc.name, folder)
                # Nur der Posteingang bekommt einen Erstimport mit KI; alles andere
                # (und ältere Posteingangs-Mails) holt backfill_account ohne KI nach.
                uids = _initial_uids(src, acc, uidnext) if plan.kind == "sort" else []
                if cur is None and plan.kind == "sort":
                    log.info("[%s/%s] Erstimport (%s): %d Mails", acc.name, folder, acc.initial_import, len(uids))
                elif cur is None:
                    log.info("[%s/%s] neuer Ordner → %s", acc.name, folder,
                             plan.local if plan.kind == "mirror" else "einsortieren ohne KI")
                state.set_cursor(acc.name, folder, uv, 0 if uids else uidnext - 1)
            else:
                last = cur[1]
                typ, data = src.uid("search", None, f"UID {last + 1}:*")
                uids = sorted(int(x) for x in (data[0] or b"").split() if int(x) > last)

            if not uids:
                continue
            local = _get_local(cfg, acc, locals_)
            done_uids = []
            for uid in uids:
                raw, flags, idate = _fetch_message(src, uid)
                if raw is None:
                    continue
                mail = MailInfo.parse(raw)
                if state.msgid_known(acc.target, mail.msgid):
                    log.debug("[%s] doppelt, übersprungen: %s", acc.name, mail.subject)
                else:
                    cat_key, reason, target = place_mail(cfg, state, acc, plan, mail, use_ai, old=False)
                    store_mail(cfg, state, acc, local, mail, flags, idate, cat_key, reason, target)
                    log.info("[%s] %-14s ← %s | %s (%s)", acc.name, target,
                             mail.sender_addr or "?", mail.subject[:70], reason)
                state.set_cursor(acc.name, folder, uv, uid)
                done_uids.append(uid)
            if initial:
                # Alles bis zum Ende des Ordners gilt danach als erledigt: ältere Mails
                # mit höherer Nummer holt backfill_account (ohne KI) nach.
                state.set_cursor(acc.name, folder, uv, max(uidnext - 1, uids[-1]))

            if done_uids and plan.kind == "sort" and acc.after_import != "keep":
                uidset = ",".join(map(str, done_uids))
                if acc.after_import.startswith("move:"):
                    src.uid("move", uidset, _q(acc.after_import[5:]))
                elif acc.after_import == "delete":
                    src.uid("store", uidset, "+FLAGS", "(\\Deleted)")
                    src.expunge()
            state.commit()
    finally:
        try:
            src.logout()
        except Exception:
            pass


def _fetch_msgids(conn, uids: list[int]) -> dict[int, str]:
    """Holt nur die Message-ID-Kopfzeilen (schnell), um schon vorhandene Mails zu erkennen."""
    typ, data = conn.uid("fetch", ",".join(map(str, uids)),
                         "(UID BODY.PEEK[HEADER.FIELDS (MESSAGE-ID)])")
    out = {}
    for item in data or []:
        if not isinstance(item, tuple):
            continue
        m = re.search(rb"UID (\d+)", item[0])
        if not m:
            continue
        hdr = email.message_from_bytes(item[1] or b"", policy=email.policy.default)
        try:
            out[int(m.group(1))] = str(hdr.get("Message-ID", "") or "").strip()
        except Exception:
            out[int(m.group(1))] = ""
    return out


def backfill_account(cfg: Config, state: State, acc: Account, locals_: dict,
                     deadline: float) -> bool:
    """Holt ältere Mails nach (vor dem Erstimport-Zeitraum, und den kompletten Inhalt
    aller weiteren Ordner), neueste zuerst, ohne KI. Arbeitet bis zur Zeitgrenze und
    macht beim nächsten Durchlauf weiter. True, wenn noch etwas offen ist."""
    if acc.old_mails.strip().lower() in ("keine", "none", "nein", "false"):
        return False
    pending = False
    src = connect_source(acc)
    try:
        for plan in folder_plan(acc, src):
            folder = plan.source
            cur = state.get_cursor(acc.name, folder)
            if cur is None:
                continue  # Ordner wurde noch nicht angelegt (kommt im nächsten Durchlauf)
            uv, last_uid = cur
            bf = state.get_backfill(acc.name, folder)
            if bf is None or bf[0] != uv:
                mode = acc.initial_import.strip().lower()
                before = ""
                if plan.kind == "sort":
                    if mode in ("all", "alle"):
                        state.set_backfill(acc.name, folder, uv, 0, "", True)
                        continue
                    if mode.startswith("days"):
                        days = int(mode.split(":", 1)[1]) if ":" in mode else 30
                        before = (datetime.now() - timedelta(days=days)).strftime("%d-%b-%Y")
                bf = (uv, last_uid + 1, before, 0)
                state.set_backfill(acc.name, folder, uv, bf[1], before, False)
            _, below, before, done = bf
            if done:
                continue
            if time.time() >= deadline:
                pending = True
                break

            typ, _ = src.select(_q(folder), readonly=True)
            if typ != "OK":
                log.error("[%s/%s] Ordner nicht lesbar – Altmails übersprungen", acc.name, folder)
                continue
            if below <= 1:
                state.set_backfill(acc.name, folder, uv, 0, before, True)
                continue
            crit = [f"UID 1:{below - 1}"] + (["BEFORE", before] if before else [])
            typ, data = src.uid("search", None, *crit)
            uids = sorted((int(x) for x in (data[0] or b"").split() if int(x) < below),
                          reverse=True)
            if not uids:
                state.set_backfill(acc.name, folder, uv, 0, before, True)
                log.info("[%s/%s] Altmails: fertig", acc.name, folder)
                continue
            log.info("[%s/%s] Altmails: noch %d nachzuholen (ohne KI)", acc.name, folder, len(uids))

            local = _get_local(cfg, acc, locals_)
            stored = skipped = 0
            for i in range(0, len(uids), ALTMAIL_CHUNK):
                if time.time() >= deadline:
                    break
                chunk = uids[i:i + ALTMAIL_CHUNK]
                msgids = _fetch_msgids(src, chunk)
                for uid in chunk:
                    mid = msgids.get(uid, "")
                    if mid and state.msgid_known(acc.target, mid):
                        skipped += 1
                    else:
                        raw, flags, idate = _fetch_message(src, uid)
                        if raw is not None:
                            mail = MailInfo.parse(raw)
                            if state.msgid_known(acc.target, mail.msgid):
                                skipped += 1
                            else:
                                cat_key, reason, target = place_mail(cfg, state, acc, plan, mail,
                                                                     use_ai=False, old=True)
                                store_mail(cfg, state, acc, local, mail, flags, idate,
                                           cat_key, reason, target)
                                stored += 1
                                log.debug("[%s] Altmail %-14s ← %s | %s (%s)", acc.name, target,
                                          mail.sender_addr or "?", mail.subject[:70], reason)
                    below = uid
                state.commit()
                state.set_backfill(acc.name, folder, uv, below, before, False)

            rest = sum(1 for u in uids if u < below)
            if rest == 0:
                state.set_backfill(acc.name, folder, uv, 0, before, True)
                log.info("[%s/%s] Altmails: %d abgelegt, %d schon vorhanden – fertig",
                         acc.name, folder, stored, skipped)
            else:
                pending = True
                log.info("[%s/%s] Altmails: %d abgelegt, %d schon vorhanden, noch %d offen",
                         acc.name, folder, stored, skipped, rest)
    finally:
        try:
            src.logout()
        except Exception:
            pass
    return pending

def learn_from_moves(cfg: Config, state: State, local: imaplib.IMAP4, target: str):
    """Erkennt Mails, die du selbst in einen anderen Kategorie-Ordner verschoben hast,
    und merkt sich den Absender für die Zukunft."""
    by_keyword = {c.keyword.lower(): k for k, c in cfg.categories.items()}
    for key, cat in cfg.categories.items():
        typ, _ = local.select(_q(cat.folder))
        if typ != "OK":
            continue
        typ, data = local.uid("search", None, "UNKEYWORD", cat.keyword)
        uids = (data[0] or b"").split()
        for uid in uids:
            typ, fdata = local.uid("fetch", uid.decode(),
                                   "(FLAGS BODY.PEEK[HEADER.FIELDS (FROM)])")
            meta, hdr = b"", b""
            for it in fdata or []:
                if isinstance(it, tuple):
                    meta += it[0]
                    hdr = it[1]
            old = [f.decode() for f in re.findall(rb"\$mh_\w+", meta)]
            old_cats = [by_keyword.get(o.lower()) for o in old if by_keyword.get(o.lower())]
            if not old_cats:
                continue  # nicht vom Sortierer abgelegt (z. B. selbst erstellt)
            sender = email.utils.parseaddr(
                email.message_from_bytes(hdr, policy=email.policy.default).get("From", ""))[1].lower()
            local.uid("store", uid.decode(), "-FLAGS", "(" + " ".join(old) + ")")
            local.uid("store", uid.decode(), "+FLAGS", f"({cat.keyword})")
            if sender:
                state.learn(target, sender, key)
                log.info("[%s] gelernt: %s → %s (vorher %s)", target, sender, cat.folder,
                         ", ".join(cfg.categories[c].folder for c in old_cats))
        local.unselect()


# --------------------------------------------------------------------------
# Hauptprogramm
# --------------------------------------------------------------------------

def run_cycle(cfg: Config, state: State, use_ai: bool):
    locals_: dict[str, imaplib.IMAP4] = {}
    try:
        # 1. Zuerst aus deinen Verschiebungen lernen, damit neue Mails davon profitieren
        for target in sorted({a.target for a in cfg.accounts if a.enabled}):
            try:
                local = connect_local(target)
                ensure_folders(local, cfg)
                locals_[target] = local
                learn_from_moves(cfg, state, local, target)
            except Exception as e:
                log.error("[%s] lokales Postfach nicht erreichbar: %s", target, e)

        # 2. Neue Mails von allen Konten holen und einsortieren
        for acc in cfg.accounts:
            if not acc.enabled:
                continue
            try:
                import_account(cfg, state, acc, use_ai, locals_)
            except imaplib.IMAP4.error as e:
                log.error("[%s] IMAP-Fehler: %s", acc.name, e)
            except (OSError, ssl.SSLError) as e:
                log.error("[%s] Verbindungsfehler: %s", acc.name, e)
            except Exception as e:
                log.exception("[%s] Fehler: %s", acc.name, e)

        # 3. In der restlichen Zeit ältere Mails nachholen (ohne KI)
        deadline = time.time() + ALTMAIL_SECONDS
        for acc in cfg.accounts:
            if not acc.enabled or time.time() >= deadline:
                continue
            try:
                backfill_account(cfg, state, acc, locals_, deadline)
            except imaplib.IMAP4.error as e:
                log.error("[%s] Altmails, IMAP-Fehler: %s", acc.name, e)
            except (OSError, ssl.SSLError) as e:
                log.error("[%s] Altmails, Verbindungsfehler: %s", acc.name, e)
            except Exception as e:
                log.exception("[%s] Altmails, Fehler: %s", acc.name, e)
    finally:
        for c in locals_.values():
            try:
                c.logout()
            except Exception:
                pass


def preview(cfg: Config, use_ai: bool, count: int = 10):
    state = State(STATE_DIR / "mailhub.db") if (STATE_DIR / "mailhub.db").exists() else None
    for acc in cfg.accounts:
        if not acc.enabled:
            continue
        print(f"\n=== {acc.name} ({acc.user}) → Postfach '{acc.target}'")
        try:
            src = connect_source(acc)
        except Exception as e:
            print(f"  ✗ Anmeldung fehlgeschlagen: {e}")
            continue
        plans = folder_plan(acc, src)
        if acc.folders is None:
            print("  Ordner auf dem Server und was damit passiert:")
            for pl in plans:
                what = {"sort": "einsortieren (neue mit KI)",
                        "archive": "einsortieren ohne KI" + (f", sonst → {cfg.old_mail_folder}"
                                                             if cfg.old_mail_folder else ""),
                        "mirror": f"→ Ordner '{pl.local}'"}[pl.kind]
                print(f"    {pl.source:<32} {what}")
        for folder in [pl.source for pl in plans if pl.kind == "sort"]:
            typ, data = src.select(_q(folder), readonly=True)
            if typ != "OK":
                print(f"  ✗ Ordner {folder} nicht lesbar: {data}")
                continue
            typ, data = src.uid("search", None, "ALL")
            uids = (data[0] or b"").split()[-count:]
            print(f"  Ordner {folder}: {len((data[0] or b'').split())} Mails, zeige die letzten {len(uids)}")
            for uid in uids:
                raw, _, _ = _fetch_message(src, int(uid))
                if raw is None:
                    continue
                mail = MailInfo.parse(raw)
                cat, reason = classify(cfg, state, mail, acc, use_ai)
                print(f"  → {cfg.categories[cat].folder:<16} {reason:<22} {mail.sender_addr[:30]:<30} {mail.subject[:60]}")
        src.logout()


def main():
    cmd = sys.argv[1] if len(sys.argv) > 1 else "run"
    cfg = load_config()
    use_ai = cfg.ai_enabled and ensure_model()
    log.info("Mailhub-Sortierer: %d Konten, %d Kategorien, %d Regeln, KI: %s",
             len([a for a in cfg.accounts if a.enabled]), len(cfg.categories), len(cfg.rules),
             f"an ({OLLAMA_MODEL})" if use_ai else "aus")

    if cmd == "vorschau":
        preview(cfg, use_ai, int(sys.argv[2]) if len(sys.argv) > 2 else 10)
        return
    if cmd == "test-ki":
        print("KI bereit." if use_ai else "KI NICHT verfügbar.")
        return
    if not MASTER_PASSWORD:
        sys.exit("MASTER_PASSWORD fehlt (.env)")

    state = State(STATE_DIR / "mailhub.db")
    while True:
        started = time.time()
        cfg = load_config()  # Änderungen an Regeln/Konten ohne Neustart übernehmen
        if cfg.ai_enabled and not use_ai:
            use_ai = ensure_model()  # KI war beim Start noch nicht bereit
        run_cycle(cfg, state, use_ai)
        if cmd == "once":
            break
        time.sleep(max(10, POLL_SECONDS - (time.time() - started)))


if __name__ == "__main__":
    main()
