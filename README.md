# 🌍 GeoMetrikks – Proxmox VE Installer

Ein-Klick-Installer (LXC, Community-Scripts-Stil) für **[GeoMetrikks](https://github.com/GilbN/geometrikks)** (MIT) – einen selbstgehosteten Web-Dienst, der die Access-Logs deines Reverse-Proxys (nginx, Nginx Proxy Manager, Traefik, Caddy) live mitliest (oder aus Grafana Loki liest), jede Anfrage per MaxMind GeoLite2 verortet und auf einer Live-Karte plus Analytics-Dashboard zeigt. Optional: CrowdSec-Bans/Alerts, Spamhaus-DROP, AbuseIPDB, OIDC-SSO, API-Keys, Chrome-Extension.

Die App läuft als offizieller **Docker-Compose-Stack** aus zwei Containern: `ghcr.io/gilbn/geometrikks:<version>` (Python/Litestar + React/MapLibre, Port **8000**) und `timescale/timescaledb-ha:pg18` (PostgreSQL 18 + TimescaleDB + PostGIS). Der Installer legt einen unprivilegierten Debian-13-LXC an, installiert Docker CE, lädt das **offizielle Upstream-Compose** (App-Image gepinnt auf das letzte stabile Release, Fallback `0.29.1`), schreibt eine `.env` und startet den Stack über eine systemd-Unit.

![Vorschaubild der Web-UI von GeoMetrikks](docs/preview.png)

<details>
<summary>Mobile Ansicht (390 × 844)</summary>

![Mobile Ansicht von GeoMetrikks](docs/preview-mobile.png)

</details>

> **Wichtig:** GeoMetrikks ist ein *Log-Analyse*-Dienst – ohne Logquelle (Reverse Proxy oder Loki) bleibt das Dashboard leer. Und ohne **MaxMind-GeoLite2-Keys** (kostenloses Konto) bleibt die App im „Degraded"-Modus und nimmt keine Requests auf. Der Installer kann beides direkt mitkonfigurieren (siehe Optionen) oder später per `--update` nachtragen.

## Installation (One-Liner)

Auf dem **Proxmox-VE-Host als root** (Proxmox-Shell oder `sudo -i`):

```bash
bash -c "$(wget --no-cache --no-cookies -qLO - https://raw.githubusercontent.com/HatchetMan111/GeoMetrikks-Proxmox/main/install/geometrikks.sh)"
```

Mit Optionen (direkt hinter dem schließenden Anführungszeichen oder mit `--`):

```bash
bash -c "$(wget --no-cache --no-cookies -qLO - https://raw.githubusercontent.com/HatchetMan111/GeoMetrikks-Proxmox/main/install/geometrikks.sh)" -- --non-interactive --id 135 --log-dir /var/log/nginx
```

**Was das Script tut:** Community-Check (kein offizielles Script) → prüft Storage/Template → legt einen unprivilegierten Debian-13-LXC (Fallback Debian 12, Hostname `geometrikks`, `nesting=1,keyctl=1`, `onboot=1`) an → optionaler Read-only-Bind-Mount des Host-Logverzeichnisses nach `/var/log/access` → installiert Docker CE aus dem offiziellen Debian-Repo (Pakete per `dpkg -s`/`apt-get check` verifiziert) → lädt das offizielle Upstream-`docker-compose.yml`, pinnt das App-Image auf das letzte stabile GitHub-Release → schreibt `/opt/geometrikks/.env` (Rechte `600`) → `docker compose pull` (mit Retry) → schreibt die systemd-Unit `geometrikks.service` (oneshot, `RemainAfterExit`, `docker compose up -d`) → Verifikation: `systemctl is-active`, `GET /health` = 200, Login-API `POST /api/v1/auth/login` = 200.

### Ressourcen

| Lastprofil | vCPU | RAM | Disk | Hinweis |
|---|---|---|---|---|
| Standard (empfohlen) | 2 | 4096 MB | 16 GB | App-Image ~154 MB + TimescaleDB-HA ~842 MB (komprimiert), DB wächst mit Log-Volumen |
| Knapp | 2 | 2048–3072 MB | 12 GB | TimescaleDB läuft mit 40 Background-Workern (Upstream-Compose); nur für kleine Log-Volumina |
| Viel Traffic | 4 | 8192 MB | 32 GB+ | Große Access-Log-Mengen, viele Hosts, lange Aufbewahrung |

Default: **2 vCPU, 4096 MB RAM, 2048 MB Swap, 16 GB Disk**, unprivileged, `onboot: 1`, DHCP auf `vmbr0`, Web-Port **8000**. Storage: automatisch (Thin-Pool zuerst, aber nur mit 25 %/min. 5 GB Reserve; sonst `dir`/`lvm` mit genug Platz; sonst Abbruch vor `pct create`).

### Optionen

| Option | Bedeutung | Default |
|---|---|---|
| `--id ID` | Container-ID | `pvesh get /cluster/nextid` (CT- und VM-IDs beachtet) |
| `--storage NAME` | Storage für rootfs | automatisch (Thin-Pool mit Reserve zuerst) |
| `--template-storage S` | Template-Storage | `local` |
| `--disk GB` | Root-Disk | `16` |
| `--cores N` | vCPUs | `2` |
| `--memory MB` | RAM | `4096` |
| `--swap MB` | Swap | `2048` |
| `--bridge BR` | Netzwerk-Bridge | `vmbr0` |
| `--ip CIDR` / `--gateway IP` | statische IP statt DHCP | `dhcp` |
| `--ct-password PW` / `--password PW` | Root-Passwort des CT | automatisch generiert |
| `--privileged` | privilegierten CT statt unprivileged | unprivileged |
| `--admin-user NAME` | Login-Benutzer der Web-UI | `admin` |
| `--admin-password PW` | Admin-Passwort | automatisch generiert (Summary) |
| `--server-name NAME` | `LOGPARSER_SERVER_NAME` | `geometrikks` |
| `--log-dir PFAD` | Host-Verzeichnis mit Proxy-Access-Logs → read-only nach `/var/log/access` gemountet (`pct set -mp0 … ro=1`) | – |
| `--log-path PFAD` | Logdatei im Container (muss unter `/var/log/access/` liegen) | `/var/log/access/access.log` |
| `--loki-url URL` + `--loki-queries SEL` | aus Grafana Loki lesen (statt/zusätzlich zu Dateien); kommentiert `LOGPARSER_LOG_PATHS` aus | – |
| `--maxmind-user ID` / `--maxmind-key KEY` | MaxMind Account-ID + License-Key (GeoLite2-Download beim Start) | – |
| `--carto-key KEY` | CARTO-Basemap-Key (Kartenkacheln) | – |
| `--esri-key KEY` | Esri-Key (Satellitenansicht, optional) | – |
| `--version TAG` | App-Image-Tag (z. B. `0.29.1`) | letztes stabiles GitHub-Release |
| `--update` | Image/Compose aktualisieren, Konfiguration/Daten erhalten | – |
| `--status` | CT, Dienst, HTTP-Health, Version, Logquelle, Keys anzeigen | – |
| `--uninstall [--yes]` | Container inkl. Datenbank-Volumes löschen (`--purge`) | – |
| `--force` | bestehenden eigenen CT löschen + neu installieren (braucht `--yes` bzw. Rückfrage) | – |
| `--non-interactive` | keine Rückfragen (Defaults / Env-Vars) | – |
| `--debug` | Bash-Trace (`set -x`) | – |

Umgebungsvariablen: `CTID CPU RAM MEMORY DISK SWAP STORAGE TEMPLATE_STORAGE BRIDGE UNPRIV STATIC_IP GATEWAY CT_PASSWORD ADMIN_USER ADMIN_PASSWORD LOG_DIR LOG_PATH MAXMIND_USER_ID MAXMIND_LICENSE_KEY MAP_CARTO_API_KEY MAP_ESRI_API_KEY LOKI_URL LOKI_QUERIES SERVER_NAME APP_VERSION`.

## Update / Status / Deinstall

```bash
# Update über denselben veröffentlichten One-Liner (lädt neuesstes stabiles Release, erhält .env + DB-Volumes)
bash -c "$(wget --no-cache --no-cookies -qLO - https://raw.githubusercontent.com/HatchetMan111/GeoMetrikks-Proxmox/main/install/geometrikks.sh)" -- --update --id <CTID>

# Keys nachtragen (Beispiel)
bash -c "$(wget --no-cache --no-cookies -qLO - https://raw.githubusercontent.com/HatchetMan111/GeoMetrikks-Proxmox/main/install/geometrikks.sh)" -- --update --id <CTID> \
  --maxmind-user <ACCOUNT-ID> --maxmind-key <LICENSE-KEY> --carto-key <CARTO-KEY>

# Log-Verzeichnis nachträglich read-only einbinden
bash -c "$(wget --no-cache --no-cookies -qLO - https://raw.githubusercontent.com/HatchetMan111/GeoMetrikks-Proxmox/main/install/geometrikks.sh)" -- --update --id <CTID> --log-dir /var/log/nginx --log-path /var/log/access/access.log

# Status
bash -c "$(wget --no-cache --no-cookies -qLO - https://raw.githubusercontent.com/HatchetMan111/GeoMetrikks-Proxmox/main/install/geometrikks.sh)" -- --status --id <CTID>

# Entfernen (inkl. TimescaleDB-Daten = weg; vorher Backup/Snapshot!)
bash -c "$(wget --no-cache --no-cookies -qLO - https://raw.githubusercontent.com/HatchetMan111/GeoMetrikks-Proxmox/main/install/geometrikks.sh)" -- --uninstall --id <CTID> --yes
```

Das Update sichert die alten Dateien als `.env.bak` / `docker-compose.yml.bak`, behält `.env`-Werte und Docker-Volumes (`timescale_data`, `geoip_data`) und startet den Stack über `systemctl restart geometrikks` neu. Bei Fehlschlag von Compose-Download bleiben die Dateien unverändert.

## Logquelle anbinden (wichtig für sinnvollen Betrieb)

GeoMetrikks liest die Access-Logs **deines** Reverse-Proxys. In einem eigenen LXC gibt es zunächst keinen – deshalb drei Wege:

1. **Bind-Mount vom Proxmox-Host (empfohlen, wenn der Proxy auf dem Host oder in einem CT mit Host-Verzeichnis schreibt):**
   `--log-dir /var/log/nginx` beim Install (oder `--update --log-dir …`). Der Installer setzt `pct set <CT> -mp0 /pfad,mp=/var/log/access,ro=1,backup=0`. Die App liest als UID 1000 → die Logdateien müssen für „others" lesbar sein (`chmod o+r`), sonst Permission denied. Für nginx Standard (`access.log` 0644) passt es.
2. **Nginx Proxy Manager / NPMplus:** extra JSON-Access-Log aktivieren (NPM-Live-Tail braucht ein zweites Log – siehe [Upstream-Doku](https://geometrikks.dev/docs/sources/nginx-proxy-manager/)). Das Daten-Verzeichnis des Proxy-CTs ggf. per Host-Bind-Mount teilen und mit `--log-dir` bzw. `ACCESS_LOG_DIR`/`LOGPARSER_LOG_PATHS` einhängen.
3. **Grafana Loki:** `--loki-url http://loki:3100 --loki-queries '{job="nginx"}'` – die App pollt dann Loki statt Dateien zu tailen.

Formate: `auto` erkennt nginx/Traefik/Caddy/geometrikks-json pro Datei; Details und Proxy-Konfig-Beispiele: [Upstream-Doku – Log sources](https://geometrikks.dev/docs/sources/nginx/).

## GeoLite2 / Karten-Keys

| Key | Wofür | Pflicht? |
|---|---|---|
| `MAXMINDDB_USER_ID` + `MAXMINDDB_LICENSE_KEY` | GeoLite2 City + ASN (Download beim Start, Refresh alle 7 Tage) – **ohne bleibt die App „geo-degraded" und nimmt keine Requests auf** | ja, für echten Betrieb (kostenlos: https://www.maxmind.com/en/geolite2/signup) |
| `MAP_CARTO_API_KEY` | CARTO-Basemap-Kacheln (Key wird an den Browser gesendet, gilt als öffentlich) | empfohlen (kostenlos: https://carto.com/basemaps/apikey) |
| `MAP_ESRI_API_KEY` | Esri-Satellitenansicht (optional) | nein |

Alternativ eigene `.mmdb`-Dateien (z. B. `geoipupdate`) in das Docker-Volume `geoip_data` legen; siehe [Upstream-Doku – GeoLite2](https://geometrikks.dev/docs/get-started/geolite2/).

## PWA / Mobile / HTTPS

Die Upstream-Web-UI bringt PWA-Bausteine mit: Manifest `/static/manifest.webmanifest` (per JS als `<link rel="manifest">` injiziert), Icons 192/512/maskable, `apple-touch-icon` 180×180, `theme-color`, `viewport-fit=cover`, Service Worker `/sw.js` (Workbox via `vite-plugin-pwa`, `autoUpdate`), responsive Layout inkl. Phone-Ansichten.
- **LAN-HTTP** (`http://<CT-IP>:8000`): UI und Login funktionieren; Manifest/Icons werden ausgeliefert. Service Worker und Install-Prompt brauchen einen Secure Context (HTTPS oder `localhost`).
- **HTTPS-Betrieb:** hinter nginx/Traefik/Caddy mit `APP_SESSION_SECURE=true`, `APP_TRUSTED_PROXIES=<Proxy-IP/CIDR>` und WebSocket-Forwarding für `/ws/live`, `/ws/crowdsec`, `/ws/logs` (Beispiele in der [Upstream-Doku – Reverse proxy](https://geometrikks.dev/docs/operate/reverse-proxy/)). Erst HTTPS aktivieren, dann `APP_SESSION_SECURE=true` setzen.
- **Offline:** GeoMetrikks ist online-only (Live-Traffic-Dashboard, Login, Karte von CARTO). Ist der Service Worker aktiv (zweiter Besuch bzw. nach Reload, nur HTTPS/localhost), zeigt ein Offline-Reload die App-Shell mit Banner „Offline – live data is unavailable. Content will refresh when the connection returns.“; Logs/Analytics brauchen den Server. Live-Daten sind nie im Cache.

## Bekannte Stolpersteine

- **Docker-in-LXC:** braucht `nesting=1,keyctl=1` (setzt der Installer) und OverlayFS-Unterstützung im unprivilegierten CT (Proxmox VE 9 Standard). Der TimescaleDB-HA-Container braucht ~1–2 GB RAM; 2 GB CT-RAM ist die Untergrenze.
- **Kein Reverse Proxy = leere Karte:** Ohne `--log-dir`/Loki bleibt `/var/log/access` leer; siehe Abschnitt Logquelle.
- **Ohne MaxMind-Key:** Sidebar-Status „Degraded" („Geo lookups disabled: no GeoLite2 database"); nach Key-Nachtrag per `--update` (oder `.env` + `--update`) lädt die App GeoLite2 beim nächsten Start.
- **TimescaleDB-Background-Worker:** Das Upstream-Compose setzt `max_worker_processes=51` / `timescaledb.max_background_workers=40`; bei zu kleinem RAM/zu vielen Jobs im DB-Log nach `out of background workers` suchen (`pct exec <CTID> -- bash -c 'cd /opt/geometrikks && docker compose logs timescale_db | tail -50'`).
- **Log-Rechte:** App läuft als UID/GID 1000; Logdateien müssen world-readable sein (`chmod o+r`) bzw. ACL für UID 1000 im CT-Namespace. Read-only-Mount verhindert Schreibzugriffe der App.
- **Speicher:** 16 GB Disk einplanen; TimescaleDB-HA-Image ist ~842 MB komprimiert. Auf kleinen Hosts wählt der Installer automatisch `local`/`dir`, wenn der Thin-Pool die Reserve-Regel (25 %/min. 5 GB) nicht erfüllt.
- **Update:** `--update` lädt das neueste stabile GitHub-Release; ein `--version <tag>` pinnt gezielt. Backups liegen als `*.bak` in `/opt/geometrikks`.
- **Datenverlust bei Uninstall:** `--uninstall` löscht den kompletten CT inkl. Docker-Volumes (DB). Vorher Snapshot/Backup des CTs ziehen.

## Sicherheitshinweis

Vor der Installation Backup/Snapshot der bestehenden CTs/VMs bzw. der PVE-Konfiguration ziehen. Der Container läuft unprivileged, die App-Container laufen als UID 1000 (nicht root), `.env` hat Rechte `600`. Port 8000 nur im LAN erreichbar machen; für Internetzugriff HTTPS-Reverse-Proxy mit Auth davor. Admin- und Root-Passwörter werden nur einmal in der Install-Summary angezeigt.

## Live-Nachweis

**Real auf Proxmox VE 9.1.1 getestet (2026-12-29, ProxSmartHome 10.120.1.11, Kernel 6.17.2-2-pve, Installer-Commit `f8b90ea`):**

- **Frischer Install über den veröffentlichten One-Liner** (`raw.githubusercontent.com/HatchetMan111/GeoMetrikks-Proxmox/main/install/geometrikks.sh`, Raw 200, SHA-256 lokal == remote) → **Exit 0**
- CT **135** `geometrikks` @ **10.120.1.148:8000**, unprivileged, `onboot: 1`, `features: nesting=1,keyctl=1`, `rootfs: local:135/vm-135-disk-0.raw,size=16G` (Storage automatisch `local`, weil die Thin-Pool-Reserve-Regel auf `local-lvm` griff), 2 vCPU / 4096 MB RAM
- `systemctl is-active geometrikks` = `active`; `GET /health` = `200`; Login-API `POST /api/v1/auth/login` = `200`; `docker compose ps`: `app` + `timescale_db` beide `healthy`
- **Reboot-Test** (`pct reboot 135`): nach 18 s wieder `active` + `GET /health` = `200`, IP unverändert `10.120.1.148`
- **Update-Test** (derselbe veröffentlichte One-Liner mit `-- --update --id 135`): **Exit 0**, `.env`-SHA-256 vorher == nachher (`fa0a04e0…`), Docker-Volumes `geometrikks_timescale_data` + `geometrikks_geoip_data` erhalten, `*.bak`-Dateien angelegt, `app`/`timescale_db` wieder `healthy`, Health 200
- **Status-Test** (`-- --status --id 135`): Exit 0 – running, Service active, HTTP 200, Version 0.29.1
- **Funktionsnachweis Log→Geo→DB→UI:** ohne GeoLite2 meldet die App erwartungsgemäß „Cannot start ingestion: no usable GeoIP2 City database" (Degraded). Mit den **offiziellen MaxMind-Testdatenbanken** (`GeoLite2-City-Test.mmdb` / `GeoLite2-ASN-Test.mmdb` aus `maxmind/MaxMind-DB`, in das Volume `geometrikks_geoip_data` kopiert) und 25 synthetischen nginx-Access-Log-Zeilen in `/var/log/access/access.log` ingestiert: `access_logs=25`, `geo_events=25`, `geo_locations=4`; UI zeigt 25 Requests, UK 40 %, CN 20 %, SE 20 %, US 20 %. (Zum echten Betrieb MaxMind-Keys per `--update --maxmind-user … --maxmind-key … --carto-key …` setzen; die App lädt dann echte GeoLite2-DBs und überschreibt die Testdateien.)
- **UI-/PWA-Check** (`harness/ui_check.py`, Playwright/Chromium): **70 grün, 0 Probleme, 22 Upstream-Hinweise** – Mobile 320/360/375/390/414/430 px, Tablet 768, Desktop 1024/1280/1440/1920 px inkl. `/map` und Login-Seite: kein horizontaler Overflow, scrollX 0, keine Überläufer; PWA: Manifest-Link, Manifest-Felder (`name`, `short_name`, `start_url`, `display: standalone`, `theme_color`, `background_color`), Icons 192/512/maskable + `apple-touch-icon` 180×180 (HTTP 200), `viewport-fit=cover`, `theme-color`, `/sw.js` 200; Browser-Konsole/Netzwerk: 0 Fehler/404. Upstream-Hinweise: kompakte Touch-Ziele der Upstream-UI (Sidebar-Links 17–19 px, Login-Felder 36 px hoch).
- **Offline-Test** (SSH-Tunnel `localhost:18000` → CT 135:8000, Secure Context): Service Worker aktiv, nach Online-Reload kontrolliert er die Seite (`app-shell`-Cache); offline Reload zeigt App-Shell + Banner „Offline – live data is unavailable. Content will refresh when the connection returns." (online-only; keine Live-Daten im Cache).
- **Vorschaubilder:** `docs/preview.png` (1440×900) und `docs/preview-mobile.png` (390×844) – echte Live-UI mit den Test-Daten.
- **Mock-Harness:** `bash harness/run.sh` → **265/265 Assertions grün** (Install, Optionen, Storage-/Template-Fälle, One-Liner-Formen, Update, Status, Uninstall, `--force`, Fehlerkette, Login-/Health-Fehler).
- **Nicht live getestet:** `--log-dir`-Bind-Mount und Loki-Modus (auf ProxSmartHome läuft kein Reverse Proxy; beides im Harness abgedeckt), `--uninstall` live (CT 135 bleibt als Instanz stehen; im Harness getestet).
