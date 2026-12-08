#!/bin/bash
# Installer für den uxplay-LXC (Debian 13, amd64): UxPlay und die gepatchten
# GStreamer-Bibliotheken aus einem Release von SaulGoodman1337/UxPlay.
#
#   bash install.sh                    neuestes Release installieren
#   bash install.sh --tag lxc-1.74-1   bestimmtes Release
#   bash install.sh --file PAKET.tar.gz  lokales Paket (z. B. CI-Artefakt)
#   bash install.sh --rollback         letzten Sicherungsstand wiederherstellen
#   bash install.sh --list-backups
#
# Weitere Optionen:
#   --with-systemd   systemd-Overrides aus dem Paket auch dann schreiben, wenn
#                    sie schon existieren (vorher gesichert). Ohne die Option
#                    werden nur fehlende Overrides angelegt; eine abgestimmte
#                    source-build.conf bleibt unangetastet.
#   --no-restart     installieren, Dienst nicht neu starten
#
# Ablauf: herunterladen -> Prüfsummen -> Vorabprüfung (Bibliotheken lösen auf)
# -> Sicherung -> atomar installieren -> Neustart -> Gesundheitsprüfung ->
# bei Fehler automatisch zurück auf die Sicherung.
#
# Ein Neustart des Dienstes trennt einen verbundenen Sender.
set -euo pipefail

REPO=SaulGoodman1337/UxPlay
BIN=/usr/local/bin/uxplay
OPT=/opt/uxplay-lowlatency
DROPIN=/etc/systemd/system/uxplay.service.d
BACKUPS=/root/uxplay-backups
KEEP_BACKUPS=5
SERVICE=uxplay

tag="" file="" rollback=false list=false with_systemd=false restart=true
while (($#)); do
    case "$1" in
        --tag) tag=$2; shift ;;
        --file) file=$2; shift ;;
        --rollback) rollback=true ;;
        --list-backups) list=true ;;
        --with-systemd) with_systemd=true ;;
        --no-restart) restart=false ;;
        -h|--help) sed -n '2,25p' "$0"; exit 0 ;;
        *) echo "Unbekannte Option: $1" >&2; exit 2 ;;
    esac
    shift
done

say()  { printf '==> %s\n' "$*"; }
info() { printf '    %s\n' "$*"; }
die()  { printf 'FEHLER: %s\n' "$*" >&2; exit 1; }

[[ $EUID -eq 0 ]] || die "als root ausführen"
[[ "$(dpkg --print-architecture)" == amd64 ]] || die "nur für amd64 gebaut"

# ---- Sicherung und Rückbau --------------------------------------------------
backup() {
    local dir
    dir="$BACKUPS/$(date +%Y%m%d-%H%M%S)"
    mkdir -p "$dir"
    [[ -e "$BIN" ]] && cp -a "$BIN" "$dir/uxplay"
    [[ -d "$OPT" ]] && cp -a "$OPT" "$dir/opt"
    [[ -d "$DROPIN" ]] && cp -a "$DROPIN" "$dir/dropin"
    echo "$dir"
    # Nur die neuesten KEEP_BACKUPS behalten.
    ls -1d "$BACKUPS"/*/ 2>/dev/null | sort | head -n -"$KEEP_BACKUPS" | xargs -r rm -rf
}

restore() {
    local dir=$1
    [[ -d "$dir" ]] || die "Sicherung $dir nicht gefunden"
    say "Stelle $dir wieder her"
    if [[ -e "$dir/uxplay" ]]; then
        cp -a "$dir/uxplay" "$BIN.rollback" && mv -f "$BIN.rollback" "$BIN"
    fi
    if [[ -d "$dir/opt" ]]; then
        rm -rf "$OPT.rollback" && cp -a "$dir/opt" "$OPT.rollback"
        rm -rf "$OPT.old"; [[ -d "$OPT" ]] && mv "$OPT" "$OPT.old"
        mv "$OPT.rollback" "$OPT" && rm -rf "$OPT.old"
    fi
    if [[ -d "$dir/dropin" ]]; then
        rm -rf "$DROPIN" && cp -a "$dir/dropin" "$DROPIN"
    fi
    systemctl daemon-reload
    rm -f /run/uxplay/registry-*.bin
    systemctl restart "$SERVICE"
}

if $list; then ls -1d "$BACKUPS"/*/ 2>/dev/null || echo "keine Sicherungen"; exit 0; fi
if $rollback; then
    last=$(ls -1d "$BACKUPS"/*/ 2>/dev/null | sort | tail -1)
    [[ -n "$last" ]] || die "keine Sicherung vorhanden"
    restore "${last%/}"
    systemctl show "$SERVICE" -p ActiveState -p MainPID
    exit 0
fi

# ---- Paket beschaffen ---------------------------------------------------------
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

if [[ -z "$file" ]]; then
    command -v curl >/dev/null || die "curl fehlt (apt install curl)"
    if [[ -z "$tag" ]]; then
        # Neuestes Release mit Tag lxc-* (die Releases dieses Forks).
        tag=$(curl -fsSL "https://api.github.com/repos/$REPO/releases?per_page=30" |
            python3 -c 'import json,sys; r=[x["tag_name"] for x in json.load(sys.stdin) if x["tag_name"].startswith("lxc-") and not x["draft"]]; print(r[0] if r else "")')
        [[ -n "$tag" ]] || die "kein Release lxc-* gefunden"
    fi
    say "Release $tag"
    assets=$(curl -fsSL "https://api.github.com/repos/$REPO/releases/tags/$tag" |
        python3 -c 'import json,sys; [print(a["browser_download_url"]) for a in json.load(sys.stdin)["assets"]]')
    pkg_url=$(grep '\.tar\.gz$' <<<"$assets" | head -1)
    sum_url=$(grep '\.tar\.gz\.sha256$' <<<"$assets" | head -1)
    [[ -n "$pkg_url" && -n "$sum_url" ]] || die "Release $tag enthält kein Paket mit Prüfsumme"
    curl -fsSL -o "$tmp/$(basename "$pkg_url")" "$pkg_url"
    curl -fsSL -o "$tmp/$(basename "$sum_url")" "$sum_url"
    (cd "$tmp" && sha256sum -c "$(basename "$sum_url")" >/dev/null) || die "Prüfsumme des Pakets stimmt nicht"
    info "Prüfsumme des Pakets ok"
    file="$tmp/$(basename "$pkg_url")"
else
    [[ -f "$file" ]] || die "$file nicht gefunden"
    [[ -f "$file.sha256" ]] && { (cd "$(dirname "$file")" && sha256sum -c "$(basename "$file").sha256" >/dev/null) || die "Prüfsumme stimmt nicht"; info "Prüfsumme ok"; }
fi

tar -xzf "$file" -C "$tmp"
pkg=$(find "$tmp" -mindepth 1 -maxdepth 1 -type d -name 'uxplay-lxc-*' | head -1)
[[ -d "$pkg" ]] || die "Paketinhalt nicht gefunden"
(cd "$pkg" && sha256sum -c SHA256SUMS >/dev/null) || die "Inhalt beschädigt (SHA256SUMS)"
say "Paket $(sed -n 's/^name=//p' "$pkg/BUILDINFO")"
sed 's/^/    /' "$pkg/BUILDINFO"

# ---- Vorabprüfung -------------------------------------------------------------
say "Vorabprüfung"
missing=$(ldd "$pkg/bin/uxplay" | grep 'not found' || true)
[[ -z "$missing" ]] || die "uxplay: fehlende Bibliotheken: $missing"
gstva=$(find /usr/lib -name libgstva.so -path '*gstreamer-1.0*' | head -1)
[[ -n "$gstva" ]] || die "libgstva.so nicht gefunden (gstreamer1.0-plugins-bad installiert?)"
for f in "$pkg/plugins/libgstkms.so" "$gstva"; do
    out=$(LD_LIBRARY_PATH="$pkg/lib" ldd -r "$f" 2>&1)
    grep -Eq 'undefined symbol|not found' <<<"$out" && { echo "$out"; die "ldd -r: $(basename "$f") löst nicht auf"; }
done
info "Bibliotheken lösen auf"

# ---- Installation -------------------------------------------------------------
say "Sicherung"
bdir=$(backup)
info "$bdir"
nrestarts_before=$(systemctl show "$SERVICE" -p NRestarts --value 2>/dev/null || echo 0)

say "Installiere"
install -m 755 "$pkg/bin/uxplay" "$BIN.new" && mv -f "$BIN.new" "$BIN"
rm -rf "$OPT.new"; mkdir -p "$OPT.new"
cp -a "$pkg/lib" "$pkg/plugins" "$OPT.new/"
cp -a "$pkg/BUILDINFO" "$OPT.new/BUILDINFO"
# Verzeichnistausch: der Dienst sieht entweder den alten oder den neuen Stand.
rm -rf "$OPT.old"; [[ -d "$OPT" ]] && mv "$OPT" "$OPT.old"
mv "$OPT.new" "$OPT" && rm -rf "$OPT.old"
info "$BIN, $OPT/{lib,plugins}"

mkdir -p "$DROPIN"
for f in "$pkg"/systemd/uxplay.service.d/*.conf; do
    target="$DROPIN/$(basename "$f")"
    if [[ ! -e "$target" ]] || { $with_systemd && ! cmp -s "$f" "$target"; }; then
        cp "$f" "$target"; info "systemd: $(basename "$f") geschrieben"
    elif ! cmp -s "$f" "$target"; then
        info "systemd: $(basename "$f") weicht vom Paket ab, unverändert (--with-systemd überschreibt)"
    fi
done
[[ -e /etc/systemd/system/uxplay.service || -e /lib/systemd/system/uxplay.service ]] ||
    { cp "$pkg/systemd/uxplay.service" /etc/systemd/system/uxplay.service; systemctl enable "$SERVICE" >/dev/null; info "systemd: uxplay.service angelegt"; }
systemctl daemon-reload
# Die GStreamer-Registry merkt sich Plugins; nach einem neuen kmssink neu einlesen.
rm -f /run/uxplay/registry-*.bin

$restart || { say "Installiert, Dienst nicht neu gestartet (--no-restart)."; exit 0; }

# ---- Neustart und Prüfung ------------------------------------------------------
say "Neustart"
since=$(date '+%Y-%m-%d %H:%M:%S')
systemctl restart "$SERVICE"
healthy=false
for _ in $(seq 1 15); do
    sleep 1
    state=$(systemctl show "$SERVICE" -p ActiveState --value)
    [[ "$state" == active ]] && healthy=true || healthy=false
    [[ "$state" == failed ]] && break
done
log=$(journalctl -u "$SERVICE" --since "$since" --no-pager 2>/dev/null || true)
if grep -Eq 'error while loading shared libraries|Segmentation fault|core dumped|ATOMIC: falling back|Invalid video timeout' <<<"$log"; then
    healthy=false
fi
nrestarts_after=$(systemctl show "$SERVICE" -p NRestarts --value 2>/dev/null || echo 0)
(( nrestarts_after > nrestarts_before )) && healthy=false

if ! $healthy; then
    echo "$log" | tail -20
    say "Dienst nicht gesund, automatischer Rückbau"
    restore "$bdir"
    sleep 3
    die "Installation zurückgenommen; Dienst jetzt: $(systemctl show "$SERVICE" -p ActiveState --value)"
fi

systemctl show "$SERVICE" -p ActiveState -p MainPID -p NRestarts
say "Fertig. Rückbau bei Bedarf: bash $0 --rollback"
info "Videobibliotheken erscheinen erst bei aktivem Stream im Prozess:"
info "grep -E 'libgstcodecs|libgstkms' /proc/\$(systemctl show $SERVICE -p MainPID --value)/maps | awk '{print \$NF}' | sort -u"
