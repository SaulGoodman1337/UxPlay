#!/bin/bash
# Baut das Low-Latency-Paket für den uxplay-LXC (Debian 13 "trixie", amd64).
#
#   contrib/lxc/build.sh            als root in debian:trixie (GitHub Actions oder lokal)
#
# Ergebnis in dist/:
#   uxplay-lxc-<version>.tar.gz          bin/uxplay, lib/libgstcodecs-*, plugins/libgstkms.so,
#                                        systemd/, install.sh, BUILDINFO, SHA256SUMS
#   uxplay-lxc-<version>.tar.gz.sha256
#
# GStreamer: gebaut wird aus dem Debian-Quellpaket gst-plugins-bad1.0 der aktuellen
# trixie-Version (inklusive Debian- und Sicherheitspatches) plus den Patches aus
# contrib/lxc/gstreamer/patches. libgstcodecs ist eng an das libgstva-Plugin des
# Systems gekoppelt; dieselbe Paketversion vermeidet Abweichungen.
set -euo pipefail

REPO=$(cd "$(dirname "$0")/../.." && pwd)
WORK=${WORK:-/tmp/uxplay-lxc-build}
DIST=${DIST:-$REPO/dist}
export DEBIAN_FRONTEND=noninteractive

step() { printf '\n==> %s\n' "$*"; }

step "Abhängigkeiten"
# deb-src für trixie, trixie-updates und trixie-security, damit "apt-get source"
# die aktuelle (ggf. sicherheitsaktualisierte) Version liefert. Die vorhandenen
# Einträge in debian.sources (deb822) bekommen zusätzlich den Typ deb-src; eine
# eigene Quelldatei würde mit deren Signed-By kollidieren.
if [[ -f /etc/apt/sources.list.d/debian.sources ]]; then
    sed -i 's/^Types: deb$/Types: deb deb-src/' /etc/apt/sources.list.d/debian.sources
else
    sed -n 's/^deb /deb-src /p' /etc/apt/sources.list > /etc/apt/sources.list.d/deb-src.list
fi
apt-get update -q
apt-get install -y -q --no-install-recommends \
    build-essential cmake pkg-config git ca-certificates dpkg-dev patch file \
    meson ninja-build flex bison python3 \
    libglib2.0-dev libgstreamer1.0-dev libgstreamer-plugins-base1.0-dev libdrm-dev \
    libssl-dev libplist-dev libavahi-compat-libdnssd-dev \
    gstreamer1.0-plugins-bad gstreamer1.0-plugins-base
# gstreamer1.0-plugins-bad: nur für die ldd-Prüfung gegen libgstva.so

rm -rf "$WORK"; mkdir -p "$WORK" "$DIST"

step "UxPlay"
# Zielprozessor: Intel Haswell (i3-4010U im NUC). lib/CMakeLists.txt setzt auf x86
# sonst -march=native, also die CPU des Build-Rechners (GitHub-Runner: AVX-512).
# Das führt auf Haswell zu SIGILL. Deshalb NO_MARCH_NATIVE und Haswell explizit.
TARGET_CFLAGS=${TARGET_CFLAGS:--O3 -march=haswell -mtune=haswell}
cmake -S "$REPO" -B "$WORK/uxplay" -DCMAKE_BUILD_TYPE=Release -DNO_X11_DEPS=ON \
    -DNO_MARCH_NATIVE=ON -DCMAKE_C_FLAGS="$TARGET_CFLAGS" -DCMAKE_CXX_FLAGS="$TARGET_CFLAGS"
cmake --build "$WORK/uxplay" -j"$(nproc)"
UXPLAY_VERSION=$(sed -n 's/^#define VERSION "\(.*\)"/\1/p' "$REPO/uxplay.cpp")
"$WORK/uxplay/uxplay" -h > "$WORK/uxplay-help.txt" 2>&1 || true
grep -q -- "-video-timeout" "$WORK/uxplay-help.txt" || { echo "Option -video-timeout fehlt im Build"; exit 1; }

step "gst-plugins-bad (Debian-Quellpaket)"
cd "$WORK"
apt-get source -q gst-plugins-bad1.0
GST_SRC=$(find "$WORK" -maxdepth 1 -type d -name 'gst-plugins-bad1.0-*' | head -1)
GST_DEB_VERSION=$(dpkg-parsechangelog -l "$GST_SRC/debian/changelog" -S Version)
GST_UPSTREAM=${GST_DEB_VERSION%%-*}
echo "Debian-Version $GST_DEB_VERSION (upstream $GST_UPSTREAM)"
case "$GST_UPSTREAM" in
    1.26.*) ;;
    *) echo "Patches sind für 1.26.x geschrieben, Quellpaket ist $GST_UPSTREAM"; exit 1 ;;
esac
for p in "$REPO"/contrib/lxc/gstreamer/patches/*.patch; do
    echo "Patch $(basename "$p")"
    patch -d "$GST_SRC" -p1 --forward --fuzz=0 < "$p"
done

# Nur die zwei benötigten Ziele; alle automatischen Features aus.
CFLAGS="$TARGET_CFLAGS" meson setup "$GST_SRC/build-lxc" "$GST_SRC" --buildtype=release --wrap-mode=nofallback \
    -Dauto_features=disabled -Dintrospection=disabled -Dtests=disabled -Dexamples=disabled \
    -Dnls=disabled -Dkms=enabled
SOVERSION_FILE=$(cd "$GST_SRC/build-lxc" && ninja -t targets all | sed -n 's|^\(gst-libs/gst/codecs/libgstcodecs-1.0.so.0.[0-9.]*\):.*|\1|p' | head -1)
[[ -n "$SOVERSION_FILE" ]] || { echo "Ziel libgstcodecs nicht gefunden"; exit 1; }
ninja -C "$GST_SRC/build-lxc" "$SOVERSION_FILE" sys/kms/libgstkms.so
CODECS=$(basename "$SOVERSION_FILE")

step "Paket"
VERSION="${UXPLAY_VERSION}-$(git -C "$REPO" rev-parse --short=8 HEAD)"
NAME="uxplay-lxc-$VERSION"
PKG="$WORK/$NAME"
mkdir -p "$PKG/bin" "$PKG/lib" "$PKG/plugins"
install -m 755 "$WORK/uxplay/uxplay" "$PKG/bin/uxplay"
install -m 755 "$GST_SRC/build-lxc/$SOVERSION_FILE" "$PKG/lib/$CODECS"
ln -s "$CODECS" "$PKG/lib/libgstcodecs-1.0.so.0"
install -m 755 "$GST_SRC/build-lxc/sys/kms/libgstkms.so" "$PKG/plugins/libgstkms.so"
cp -a "$REPO/contrib/lxc/systemd" "$PKG/systemd"
install -m 755 "$REPO/contrib/lxc/install.sh" "$PKG/install.sh"

step "Prüfung (ldd -r, Inhalt)"
# libgstva des Systems muss mit der neuen libgstcodecs auflösen (keine fehlenden Symbole).
GSTVA=$(find /usr/lib -name libgstva.so -path '*gstreamer-1.0*' | head -1)
for f in "$PKG/plugins/libgstkms.so" "$GSTVA"; do
    out=$(LD_LIBRARY_PATH="$PKG/lib" ldd -r "$f" 2>&1)
    if grep -Eq 'undefined symbol|not found' <<<"$out"; then echo "$out"; echo "ldd -r: Fehler in $f"; exit 1; fi
    echo "ldd -r ok: $(basename "$f")"
done
LD_LIBRARY_PATH="$PKG/lib" ldd "$GSTVA" | grep -q "$PKG/lib/libgstcodecs" || { echo "libgstva lädt nicht die gepatchte libgstcodecs"; exit 1; }
grep -aq "ATOMIC: submitted fb" "$PKG/plugins/libgstkms.so" || { echo "Atomic-Patch fehlt im kmssink"; exit 1; }
grep -aq "video stream ended" "$PKG/bin/uxplay" || { echo "Watchdog-Fix fehlt im Binary"; exit 1; }
# Haswell kennt AVX2, aber kein AVX-512 und keine Befehle späterer Generationen.
# Gesucht wird nach EVEX-Merkmalen (zmm, xmm/ymm 16-31, Maskenregister k1-k7) und
# nach ADX, RDSEED, SHA, VNNI, CLFLUSHOPT. Treffer brechen auf Haswell mit SIGILL ab.
apt-get install -y -q --no-install-recommends binutils >/dev/null
NON_HASWELL='%zmm|%[xy]mm(1[6-9]|2[0-9]|3[01])\b|%k[1-7]\b|\b(adcx|adox|rdseed|sha1[a-z0-9]*|sha256[a-z0-9]*|vpdpbusd|clflushopt)\b'
for f in "$PKG/bin/uxplay" "$PKG/lib/$CODECS" "$PKG/plugins/libgstkms.so"; do
    n=$(objdump -d --no-show-raw-insn "$f" | grep -cE "$NON_HASWELL" || true)
    [[ "$n" -eq 0 ]] || { echo "$(basename "$f"): $n Befehle, die Haswell nicht kennt"; exit 1; }
    echo "Haswell-kompatibel: $(basename "$f")"
done

{
    echo "name=$NAME"
    echo "uxplay_version=$UXPLAY_VERSION"
    echo "git_commit=$(git -C "$REPO" rev-parse HEAD)"
    echo "gst_plugins_bad_debian=$GST_DEB_VERSION"
    echo "gstreamer_build=$(pkg-config --modversion gstreamer-1.0)"
    echo "target_cflags=$TARGET_CFLAGS"
    echo "gst_patches=$(cd "$REPO/contrib/lxc/gstreamer/patches" && ls *.patch | tr '\n' ' ')"
    echo "built=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    echo "builder=${GITHUB_SERVER_URL:-local}${GITHUB_REPOSITORY:+/$GITHUB_REPOSITORY/actions/runs/$GITHUB_RUN_ID}"
} > "$PKG/BUILDINFO"
(cd "$PKG" && find . -type f ! -name SHA256SUMS -print0 | sort -z | xargs -0 sha256sum > SHA256SUMS)
cat "$PKG/BUILDINFO"

tar -C "$WORK" -czf "$DIST/$NAME.tar.gz" "$NAME"
(cd "$DIST" && sha256sum "$NAME.tar.gz" > "$NAME.tar.gz.sha256")
echo "$NAME" > "$DIST/NAME"
cp "$PKG/BUILDINFO" "$DIST/BUILDINFO"
{
    echo "UxPlay mit Low-Latency-Patches für den uxplay-LXC (Debian 13, amd64)."
    echo
    echo '```'; cat "$PKG/BUILDINFO"; echo '```'
    echo
    echo "Installation im LXC (als root):"
    echo
    echo '```bash'
    echo "curl -fsSLO https://raw.githubusercontent.com/${GITHUB_REPOSITORY:-SaulGoodman1337/UxPlay}/master/contrib/lxc/install.sh"
    echo "bash install.sh            # installiert das neueste Release"
    echo '```'
    echo
    echo "Inhalt (SHA256):"
    echo
    echo '```'; cat "$PKG/SHA256SUMS"; echo '```'
} > "$DIST/RELEASE_NOTES.md"
ls -la "$DIST"
