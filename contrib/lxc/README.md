# UxPlay im Proxmox-LXC mit niedriger Latenz

Betriebs- und Patch-Dokumentation für einen AirPlay-Empfänger in einem unprivilegierten
LXC (Debian 13 „trixie“) auf einem Intel-NUC mit Haswell-GPU (i915, VA-API i965). Ausgabe
direkt per DRM/KMS auf HDMI, ohne Desktop. Ziel: 1080p60, minimale sichtbare Latenz,
Hardwaredekodierung, niedrige CPU-Last, unveränderte Energieverwaltung.

## Ergebnis

| Messgröße | vorher | jetzt |
|---|---:|---:|
| Relative Anzeigeverzögerung Sender → TV (Stoppuhrfoto) | 85 ms | 50 ms |
| GStreamer-Pipeline Median / P95 | 23,70 / 30,73 ms | 2,79 / 3,26 ms |
| H.264-Decoder Median | 17,67 ms | 0,58 ms |
| DRM-Aufruf Median | 13,857 ms (SetPlane) | 0,102 ms (Atomic NONBLOCK) |
| Bildkopien im KMS-Sink | 30/s (YUYV) | 0/s (XB24 DMA-BUF) |
| CPU Dienst bei Stream / Leerlauf (ein Thread) | 15,6 % | 14,23 % / 0,138 % |

Messgrenzen: CPU-Prozent beziehen sich auf einen logischen Thread. Die 85/50 ms sind
relative Displayverzögerung aus Fotos, keine Capture-to-Photon-Latenz. Der GStreamer-Tracer
endet am Sink-Eingang. Kein streng kontrollierter A/B-Test mit identischem Debugging.

## Änderungen in diesem Fork

Basis: FDH2/UxPlay `dcbeb07` (1.74). Jede Änderung ist ein eigener Commit mit Begründung.

| Commit | Inhalt |
|---|---|
| `conn_destroy: Videopipeline beim letzten Disconnect zurücksetzen` | Overlay blieb nach abruptem Abbruch stehen (CLOSE-WAIT auf 7100); jetzt Pipeline-Reset bei `-nofreeze`. Log `FIX: …` |
| `raop_rtp_mirror: Sockets des Mirror-Threads zuverlässig schließen` | `stream_fd` bei EOF schließen, `mirror_data_sock` beim Thread-Ende, kein doppeltes Schließen |
| `Neue Option -video-timeout` | Watchdog bei ausbleibenden Videodaten |
| `Watchdog: Zustand des Videostroms prüfen …` | Fehlalarm bei statischem Bild beseitigt: Reset nur noch, wenn der TCP-Videostrom beendet ist, die Verbindung aber offen bleibt; Keepalive auf 7100 von ~120 s auf ~11 s |
| `-video-timeout: Hilfetext …` | wörtliches `\n` korrigiert |
| `contrib/lxc: GStreamer-Patch … H.264-DPB` | `gstreamer/patches/0001-*`: Bilder ohne Umsortierung sofort ausgeben |
| `contrib/lxc: GStreamer-Patch für kmssink …` | `gstreamer/patches/0002-*`: Overlay-Plane per Atomic Commit NONBLOCK mit Out-Fence |
| `contrib/lxc: systemd-Unit und Overrides …` | `systemd/` |
| `contrib/lxc: Installer …` | `install.sh` |
| `contrib/lxc: Build-Skript und GitHub-Actions-Workflow` | `build.sh`, `.github/workflows/lxc-build.yml` |
| `Neue Option -hook …` | Verbindungsereignisse an ein Skript; HDMI-CEC per ESP32-S2: [esp32-s2-mini-cec-bridge](https://github.com/SaulGoodman1337/esp32-s2-mini-cec-bridge) |

### Watchdog (`-video-timeout n`)

AirPlay-Sender schicken nur bei Bildänderungen neue Frames. Der ursprüngliche Watchdog
(„n Sekunden keine Videodaten“) setzte deshalb bei statischem Bild zurück, etwa bei einem
gespiegelten Dashboard vom Mac. Die aktuelle Logik:

1. Keepalive auf dem Videostrom: 5 s Leerlauf, 3 Proben im Abstand von 2 s. Ein lebender
   Sender beantwortet die Proben auch bei statischem Bild. Bei totem Netzpfad schlägt
   `recv()` nach ~11 s mit `ETIMEDOUT` fehl und der Mirror-Thread endet.
2. `mirror_video_running()` meldet Start und Ende des Mirror-Threads (bisher nur mit D-Bus
   registriert).
3. Reset, wenn der Videostrom seit `n` Sekunden beendet ist und noch eine Verbindung offen
   ist. Log: `WATCHDOG: video stream ended …`.

Prüfen: Sender verbinden, Bild minutenlang unverändert lassen, kein `WATCHDOG` im Journal.
Toter Pfad (z. B. 7100 per nftables blockieren): nach ~11 s `raop_rtp_mirror error in
recv: 110`, nach weiteren `n` Sekunden der Watchdog-Reset.

### GStreamer

Beide Patches gelten für gst-plugins-bad 1.26.x. Gebaut werden nur `libgstcodecs` und
`libgstkms.so`, installiert unter `/opt/uxplay-lowlatency` und ausschließlich für den
uxplay-Dienst eingebunden (`LD_LIBRARY_PATH`, `GST_PLUGIN_PATH`, eigene `GST_REGISTRY`).
Systembibliotheken bleiben unverändert.

- **H.264-DPB (0001):** Der Decoder hielt im Low-Latency-Modus jedes Bild bis zur
  Dekodierung des nächsten zurück („reorder count: 1“ trotz `max_reorder_frames 0`).
  Bilder ohne Umsortierung werden jetzt sofort ausgegeben; Interlaced-Material nimmt den
  normalen Pfad. Experimentell, keine allgemeine Konformitätsprüfung.
- **Atomic KMS (0002):** `drmModeSetPlane()` blockierte bis zum VBlank. Jetzt
  `drmModeAtomicCommit(NONBLOCK)` mit Out-Fence; vor dem nächsten Commit wird auf den Fence
  gewartet und bis dahin das angezeigte Bild referenziert. Bei Fehler dauerhafter Rückfall
  auf SetPlane (`ATOMIC: falling back to SetPlane`). Kein `PAGE_FLIP_ASYNC`, da die
  Overlay-Plane kein `IN_FORMATS_ASYNC` meldet. Experimentell: Fence-Timeout, fehlender
  Fence (`g_error`), gleichzeitiges Drain/Expose/Stop nicht gehärtet.

Der CI-Build nimmt das **Debian-Quellpaket** der aktuellen trixie-Version (mit Debian- und
Sicherheitspatches), damit `libgstcodecs` exakt zur `libgstva.so` des Systems passt.

## Build und Release

- Jeder Push auf `master` baut in `debian:trixie` (Workflow „LXC-Build“) und
  veröffentlicht bei Erfolg automatisch ein Release `lxc-<uxplay-version>-<laufnummer>`.
  Den Tag setzt die Action auf den gebauten Commit; `install.sh` findet es als neuestes
  Release.
- Ein selbst gepushter Tag `lxc-*` erzeugt ein Release unter diesem Namen.
- Pull Requests und manuelle Läufe erzeugen nur ein Artefakt am Lauf.

Paketinhalt: `bin/uxplay`, `lib/libgstcodecs-1.0.so.0*`, `plugins/libgstkms.so`,
`systemd/`, `install.sh`, `BUILDINFO` (Commit, Debian-Version von gst-plugins-bad,
Patches, Build-Lauf), `SHA256SUMS`.

Lokal im Container bauen: `contrib/lxc/build.sh` (als root, installiert Build-Abhängigkeiten
per apt).

## Installation im LXC

```bash
curl -fsSLO https://raw.githubusercontent.com/SaulGoodman1337/UxPlay/master/contrib/lxc/install.sh
bash install.sh                     # neuestes Release lxc-*
bash install.sh --tag lxc-1.74-1    # bestimmtes Release
bash install.sh --rollback          # letzte Sicherung zurück
```

Der Installer prüft Prüfsummen und vorab, ob alle Bibliotheken auflösen, sichert den
aktuellen Stand nach `/root/uxplay-backups/`, installiert atomar, startet den Dienst neu und
nimmt die Installation automatisch zurück, wenn der Dienst nicht gesund läuft. Vorhandene
systemd-Overrides bleiben unverändert (`--with-systemd` erzwingt die Paketversion).

Laufzeitvoraussetzungen im LXC: `gstreamer1.0-plugins-bad` (enthält das VA-Plugin mit
`vah264dec`/`vapostproc`), `gstreamer1.0-plugins-base`, `-good`, `i965-va-driver`,
`libplist-2.0-4`, `libavahi-compat-libdnssd1`, `avahi-daemon`; `/dev/dri/card0` und
`/dev/dri/renderD128` im Container.

### Kontrolle

```bash
systemctl show uxplay -p MainPID -p NRestarts -p ActiveState
cat /opt/uxplay-lowlatency/BUILDINFO
journalctl -u uxplay -b --no-pager -n 100
# bei aktivem Stream:
grep -E 'libgstcodecs|libgstkms' /proc/$(systemctl show uxplay -p MainPID --value)/maps | awk '{print $NF}' | sort -u
```

## systemd (`systemd/`)

| Datei | Zweck |
|---|---|
| `uxplay.service` | Basis-Unit, `Restart=always` |
| `uxplay.service.d/source-build.conf` | ExecStart des eigenen Builds mit Pipeline-Tuning (siehe unten) |
| `uxplay.service.d/lowlatency.conf` | `LD_LIBRARY_PATH=/opt/uxplay-lowlatency/lib` |
| `uxplay.service.d/atomic-kms.conf` | `GST_PLUGIN_PATH`, eigene `GST_REGISTRY` |
| `uxplay.service.d/avahi.conf` | an avahi-daemon gebunden, 2 s Startverzögerung |

Pipeline (`source-build.conf`):

| Teil | Grund |
|---|---|
| `queue leaky=downstream max-size-buffers=1 …` vor `kmssink` | höchstens ein Bild in der Ausgabequeue; ohne sie stieg die Pipeline-P95 von 31 auf 58 ms |
| `kmssink skip-vsync=true processing-deadline=0 enable-last-sample=false`, `-vsync no` | kein Warten im Sink |
| `-vd "vah264dec compliance=flexible"` | VA-API-Dekodierung (i965) |
| `-vc "vapostproc ! …DMA_DRM,drm-format=XB24"` | XB24 linear als DMA-BUF: direkt von der Overlay-Plane importierbar; NV12/Y-Tiling unterstützt die Haswell-Overlay-Plane nicht, YUYV kostete Kopien (30 fps, 82 % CPU) |
| `-fps 60 -srgb no -as 0` | 60 fps angekündigt (nur Hinweis an den Sender), kein Audio-Sink |
| `-reset 5 -nofreeze -video-timeout 10` | Heartbeat-Timeout, Pipeline-Reset bei Disconnect, Watchdog |

Ein Wartebild liegt auf dem Host im Framebuffer (Primary-Plane hinter der Overlay-Plane)
und erscheint, sobald uxplay das Overlay freigibt. Kein zusätzlicher Prozess.

## Rückbau

```bash
bash install.sh --rollback                                   # letzter Stand vor einer Installation
rm -f /etc/systemd/system/uxplay.service.d/atomic-kms.conf   # nur Atomic-KMS aus
rm -f /etc/systemd/system/uxplay.service.d/{atomic-kms,lowlatency}.conf  # beide GStreamer-Patches aus
systemctl daemon-reload && systemctl restart uxplay
```

## Offene Punkte

- Langzeittest 30–60 min 1080p60 mit Bewegung; Disconnect/Reconnect; Host-Neustart und
  Wartebild.
- H.264-Metadaten melden 30 fps (`dur 33,333 ms`) bei real ~60 fps; Ursache offen.
- Atomic-Patch: Fehlerpfade und Buffer-Lebensdauer härten, `g_error` bei fehlendem Fence
  ersetzen.
- Mirror-Thread: möglicher ausbleibender Thread-Join, wenn die Stop-Funktion bei
  `!running` früh zurückkehrt.
- Gemischte GStreamer-Versionen im LXC (Core 1.28.x aus sid, Plugins 1.26.x aus trixie):
  vor apt-Änderungen `apt-get -s` prüfen, kein pauschales `apt autoremove`.
