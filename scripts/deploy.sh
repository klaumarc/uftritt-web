#!/usr/bin/env bash
#
# Direkter, INKREMENTELLER FTP-Deploy auf Kreativmedia (Plesk / ProFTPD).
#
# Warum so:
#  - FTPS bricht auf diesem Server am Datenkanal ab (ECONNRESET).
#  - Ein rekursives Server-Listing (fuer "nur Geaendertes") killt ebenfalls die
#    Verbindung. Reine STOR-Uploads funktionieren aber zuverlaessig.
#  => Wir vergleichen LOKAL per Pruefsumme (.deploy-manifest.txt) und laden nur
#     geaenderte/neue Dateien hoch. Kein Listing, kein 62-MB-Vollupload.
#
# Benutzung (Passwort nur zur Laufzeit, NICHT im Code):
#   FTP_PW='dasPasswort' bash scripts/deploy.sh            # inkrementell (Standard)
#   FTP_PW='dasPasswort' bash scripts/deploy.sh --full     # alles neu hochladen
#   FTP_PW='dasPasswort' bash scripts/deploy.sh --seed     # nur Manifest setzen, NICHT hochladen
#                                                           # (wenn Server bereits == aktueller Build)
#
# Ziel-Verzeichnis (FTP-Root = Subscription-Ebene, seit 2026-08-14):
#   FTP_DIR=uftritt.mklkreativ.ch   # Staging (Default)
#   FTP_DIR=uftritt.ch-neu          # Produktion (Docroot-Wechsel via Plesk)
# Pro Ziel gibt es ein eigenes Manifest (.deploy-manifest[-<ziel>].txt).
#
set -euo pipefail

HOST="${FTP_HOST:-janus.kreativmedia.ch}"
USER="${FTP_USER:-uftritt_1988}"
PW="${FTP_PW:?Bitte Passwort setzen:  FTP_PW='...' bash scripts/deploy.sh}"
DIST="dist"
FTP_DIR="${FTP_DIR:-uftritt.mklkreativ.ch}"

if [ "$FTP_DIR" = "uftritt.mklkreativ.ch" ]; then
  MANIFEST=".deploy-manifest.txt"   # lokal, in .gitignore
else
  MANIFEST=".deploy-manifest-$(echo "$FTP_DIR" | tr '/.' '__').txt"
fi

cd "$(dirname "$0")/.."

MODE="${1:-}"

# Seit 2026-11-26 deployt auch srv1 (Social-News) aus origin/main: Alles, was
# hier uncommitted live geht, kennt der Server nicht. Warnen, nicht sperren
# (iteratives Designen soll moeglich bleiben — aber danach committen+pushen).
if [ "$MODE" != "--seed" ] && command -v git >/dev/null && [ -n "$(git status --porcelain 2>/dev/null)" ]; then
  echo "WARNUNG: Arbeitskopie hat uncommitted Aenderungen — ohne commit+push"
  echo "         weiss srv1 nichts davon (News-Deploys laufen ab origin/main)."
fi

echo "==> Build (astro)"
npm run build >/dev/null

echo "==> Pruefsummen berechnen (Ziel: $FTP_DIR)"
NEW="$(mktemp)"; UPLOAD="$(mktemp)"; DELS="$(mktemp)"
trap 'rm -f "$NEW" "$UPLOAD" "$DELS"' EXIT
( cd "$DIST" && find . -type f -exec sha256sum {} \; | sort ) > "$NEW"

if [ "$MODE" = "--seed" ]; then
  cp "$NEW" "$MANIFEST"
  echo "==> Manifest gesetzt ($(wc -l < "$MANIFEST") Dateien) – nichts hochgeladen."
  exit 0
fi

# Zu uebertragende Dateien bestimmen
# Manifest immer CR-bereinigt lesen: ein Manifest mit CRLF (z. B. nach Lauf aus
# PowerShell heraus) laesst comm alle Zeilen als "abweichend" sehen und loescht
# sonst den ganzen Server-Bestand (passiert 2026-11-04).
# Hash-Strip: sha256sum trennt mit 2 Zeichen (Space + Space/*). Das alte
# Pattern (hash + 1 Space + optional *) liess ein fuehrendes Leerzeichen im
# Pfad, curl brach mit "URL bad format" ab (2026-12-02, erster echter
# inkrementeller Upload auf srv1). Darum fix 66 Zeichen strippen.
MAN_CLEAN="$(mktemp)"; trap 'rm -f "$NEW" "$UPLOAD" "$DELS" "$MAN_CLEAN"' EXIT
[ -f "$MANIFEST" ] && tr -d '\r' < "$MANIFEST" > "$MAN_CLEAN" || : > "$MAN_CLEAN"
if [ -s "$MAN_CLEAN" ] && [ "$MODE" != "--full" ]; then
  comm -23 "$NEW" <(sort "$MAN_CLEAN") | sed 's/^.\{66\}//' > "$UPLOAD"
  # Geloeschte Dateien: Pfad in Manifest, aber nicht mehr im Build
  comm -13 <(sed 's/^.\{66\}//' "$NEW" | sort) \
           <(sed 's/^.\{66\}//' "$MAN_CLEAN" | sort) > "$DELS"
else
  sed 's/^.\{66\}//' "$NEW" > "$UPLOAD"
  : > "$DELS"
fi

# Gehashte _astro-Assets NIE loeschen: sie sind immutable und content-
# addressiert, Waisen kosten nur Plattenplatz. Hintergrund (Icon-Ausfall
# 10.-16.12.2026): Es deployen ZWEI Maschinen auf dasselbe Ziel (Laptop aus
# der Arbeitskopie, srv1-News aus origin/main), jede mit eigenem Manifest.
# Der Laptop-Deploy vom 02.12. loeschte Lottie...B_gl2cD_.js als "nicht mehr
# im Build", srv1s Manifest hielt es fuer vorhanden und lud am 10.12. nur das
# darauf zeigende HTML hoch -> Player 404, keine Icons mehr.
if [ -s "$DELS" ]; then
  grep -v '^\./_astro/' "$DELS" > "$DELS.keep" || true
  SKIPPED=$(($(grep -c . "$DELS" || true) - $(grep -c . "$DELS.keep" || true)))
  [ "$SKIPPED" -gt 0 ] && echo "==> $SKIPPED _astro-Asset(s) bleiben bewusst liegen (immutable)"
  mv "$DELS.keep" "$DELS"
fi

UP_N=$(grep -c . "$UPLOAD" || true)
DEL_N=$(grep -c . "$DELS" || true)
echo "==> $UP_N Datei(en) hochladen, $DEL_N loeschen"

# Sicherheitsgurt: Massen-DELE (mehr als 20 Dateien oder mehr als 5 % des
# Builds) deutet fast immer auf ein kaputtes Manifest hin, nicht auf echte
# Loeschungen. Dann abbrechen statt die Site zu demolieren.
TOTAL=$(wc -l < "$NEW")
if [ "$DEL_N" -gt 20 ] || [ "$DEL_N" -gt $((TOTAL / 20)) ]; then
  echo "ABBRUCH: $DEL_N Loeschungen bei $TOTAL Build-Dateien wirkt verdaechtig." >&2
  echo "Manifest pruefen (Zeilenenden?) oder bewusst --full deployen." >&2
  exit 1
fi

n=0
while IFS= read -r f; do
  rel="${f#./}"; [ -z "$rel" ] && continue
  n=$((n+1))
  printf "  [%d/%d] %s\n" "$n" "$UP_N" "$rel"
  curl -s -S --ftp-create-dirs --connect-timeout 25 --max-time 300 \
       --user "$USER:$PW" -T "$DIST/$rel" "ftp://$HOST/$FTP_DIR/$rel" \
    || { echo "FEHLER beim Upload: $rel"; exit 1; }
done < "$UPLOAD"

# Geloeschte Dateien entfernen (best effort)
while IFS= read -r f; do
  rel="${f#./}"; [ -z "$rel" ] && continue
  echo "  loesche: $rel"
  curl -s -S --connect-timeout 25 --max-time 60 \
       --user "$USER:$PW" -Q "DELE /$FTP_DIR/$rel" "ftp://$HOST/" >/dev/null 2>&1 || true
done < "$DELS"

# Selbstheilung: alle /_astro/-Referenzen aus dem gebauten HTML per HTTP-HEAD
# gegen die Live-Site pruefen und Fehlendes nachladen (auch bei "0 Uploads",
# z. B. wenn ein zweiter Deployer das HTML ausgetauscht hat, siehe oben).
# FTP-Listing kommt nicht infrage (killt die Verbindung), HTTP reicht.
SITE_URL="${SITE_URL:-}"
if [ -z "$SITE_URL" ]; then
  case "$FTP_DIR" in
    uftritt.ch-neu)        SITE_URL="https://www.uftritt.ch" ;;
    uftritt.mklkreativ.ch) SITE_URL="https://uftritt.mklkreativ.ch" ;;
  esac
fi
if [ -n "$SITE_URL" ]; then
  echo "==> HTTP-Verifikation der _astro-Assets ($SITE_URL)"
  MISS=0
  while IFS= read -r a; do
    [ -f "$DIST$a" ] || continue
    code=$(curl -s -o /dev/null -w "%{http_code}" --head \
             --connect-timeout 10 --max-time 30 "$SITE_URL$a" || echo 000)
    if [ "$code" != "200" ]; then
      echo "  fehlt (HTTP $code): $a - lade nach"
      curl -s -S --ftp-create-dirs --connect-timeout 25 --max-time 300 \
           --user "$USER:$PW" -T "$DIST$a" "ftp://$HOST/$FTP_DIR$a" \
        || { echo "FEHLER beim Nachladen: $a"; exit 1; }
      MISS=$((MISS+1))
    fi
  done < <(grep -rhoE '/_astro/[A-Za-z0-9._-]+' "$DIST" --include='*.html' | sort -u)
  echo "==> Verifikation fertig, $MISS Asset(s) nachgeladen."
fi

cp "$NEW" "$MANIFEST"
echo "==> Fertig. Ziel: ftp://$HOST/$FTP_DIR/"
