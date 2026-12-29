#!/usr/bin/env bash
# =============================================================================
#  🌍 GeoMetrikks – Proxmox VE One-Click-Installer (LXC, Docker Compose)
#  Repo:    https://github.com/HatchetMan111/GeoMetrikks-Proxmox
#  Upstream: https://github.com/GilbN/geometrikks (MIT)
#
#  Erstellt einen unprivilegierten Debian-13-LXC und installiert darin
#  GeoMetrikks: tailt Reverse-Proxy-Access-Logs (nginx, Nginx Proxy Manager,
#  Traefik, Caddy) oder liest sie aus Grafana Loki, verortet Requests per
#  MaxMind GeoLite2 und zeigt sie auf Live-Karte + Analytics-Dashboard.
#  Stack: Docker CE + offizielles Compose des Upstream (2 Container:
#  ghcr.io/gilbn/geometrikks:<version> + timescale/timescaledb-ha:pg18),
#  Web-UI auf Port 8000. Die App-Version wird auf das letzte stabile Release
#  gepinnt (Fallback 0.29.1).
#
#  Aufruf (auf dem Proxmox-Host als root):
#    bash -c "$(wget --no-cache --no-cookies -qLO - https://raw.githubusercontent.com/HatchetMan111/GeoMetrikks-Proxmox/main/install/geometrikks.sh)"
#
#  Optionen (hinter dem schließenden Anführungszeichen bzw. mit --):
#    --id 150 --memory 4096 --disk 16 --log-dir /var/log/nginx
#    --maxmind-user 123456 --maxmind-key KEY --carto-key KEY
#    --update | --status | --uninstall [--yes] | --debug | --non-interactive
# =============================================================================

# shellcheck disable=SC1111  # deutsche Anführungszeichen in Kommentaren/Ausgaben sind Absicht
set -Eeuo pipefail

# ── Konstanten ──────────────────────────────────────────────────────────────
INSTALLER_VERSION="1.0.0"
APP_NAME="GeoMetrikks"
APP_SLUG="geometrikks"
UPSTREAM_URL="https://github.com/GilbN/geometrikks"
REPO_URL="https://github.com/HatchetMan111/GeoMetrikks-Proxmox"
RAW_URL="https://raw.githubusercontent.com/HatchetMan111/GeoMetrikks-Proxmox/main/install/geometrikks.sh"
COMPOSE_URL="https://raw.githubusercontent.com/GilbN/geometrikks/main/docker-compose.yml"
RELEASES_URL="https://api.github.com/repos/GilbN/geometrikks/releases/latest"
FALLBACK_VERSION="0.29.1"
APP_DIR="/opt/geometrikks"
SERVICE_NAME="geometrikks"
APP_PORT=8000
HEALTH_PATH="/health"
LOGIN_PATH="/api/v1/auth/login"
LOG_MOUNT_DIR="/var/log/access"
DEFAULT_LOG_PATH="/var/log/access/access.log"
DEFAULT_OS="debian"
DEFAULT_OS_MAJOR="13"          # Fallback 12, falls 13 nicht verfügbar
DEFAULT_TEMPLATE_STORAGE="local"
ONE_LINER='bash -c "$(wget --no-cache --no-cookies -qLO - https://raw.githubusercontent.com/HatchetMan111/GeoMetrikks-Proxmox/main/install/geometrikks.sh)"'

# ── Optionen (per Umgebungsvariable vorbelegbar, per Flag überschreibbar) ───
OPT_ID="${CTID:-}"
OPT_CORES="${CPU:-}"
OPT_MEMORY="${RAM:-${MEMORY:-}}"
OPT_DISK="${DISK:-}"
OPT_SWAP="${SWAP:-}"
OPT_BRIDGE="${BRIDGE:-}"
OPT_UNPRIV="${UNPRIV:-}"
OPT_STORAGE="${STORAGE:-}"
OPT_TEMPLATE_STORAGE="${TEMPLATE_STORAGE:-}"
OPT_IP="${STATIC_IP:-}"
OPT_GATEWAY="${GATEWAY:-}"
OPT_CT_PASSWORD="${CT_PASSWORD:-}"
OPT_ADMIN_USER="${ADMIN_USER:-}"
OPT_ADMIN_PASSWORD="${ADMIN_PASSWORD:-}"
OPT_LOG_DIR="${LOG_DIR:-}"
OPT_LOG_PATH="${LOG_PATH:-}"
OPT_MAXMIND_USER="${MAXMIND_USER_ID:-}"
OPT_MAXMIND_KEY="${MAXMIND_LICENSE_KEY:-}"
OPT_CARTO_KEY="${MAP_CARTO_API_KEY:-}"
OPT_ESRI_KEY="${MAP_ESRI_API_KEY:-}"
OPT_LOKI_URL="${LOKI_URL:-}"
OPT_LOKI_QUERIES="${LOKI_QUERIES:-}"
OPT_SERVER_NAME="${SERVER_NAME:-}"
OPT_VERSION="${APP_VERSION:-}"

# ── Zustand ─────────────────────────────────────────────────────────────────
ACTION="install"
FORCE=0
ASSUME_YES=0
NON_INTERACTIVE=0
DEBUG=0
CURRENT_STAGE="Initialisierung"
LOG_FILE="${GEOMETRIKKS_LOG_FILE:-/tmp/geometrikks-install-$(date +%Y%m%d-%H%M%S).log}"
TMP_DIR=""
TEMPLATE_VOLID=""
CT_IP=""
CTID=""
CPU=2
RAM=4096
DISK=16
SWAP=2048
BRIDGE="vmbr0"
UNPRIV=1
STATIC_IP=""
GATEWAY=""
CT_PASSWORD=""
STORAGE=""
TEMPLATE_STORAGE="local"
LOG_DIR=""
LOG_PATH="$DEFAULT_LOG_PATH"
ADMIN_USER="admin"
ADMIN_PASSWORD=""
SERVER_NAME="$APP_SLUG"
MAXMIND_USER_ID=""
MAXMIND_LICENSE_KEY=""
CARTO_API_KEY=""
ESRI_API_KEY=""
LOKI_URL=""
LOKI_QUERIES=""
TARGET_VERSION=""
DB_PASSWORD=""
ENV_CONTENT=""

# ── Ausgabe ─────────────────────────────────────────────────────────────────
if [[ -t 1 ]]; then
  GN=$'\033[1;32m'; YW=$'\033[1;33m'; RD=$'\033[1;31m'
  BL=$'\033[1;34m'; CL=$'\033[0m'
else
  GN=""; YW=""; RD=""; BL=""; CL=""
fi
msg_info() { printf '%s[INFO]%s %s\n' "$BL" "$CL" "$*"; }
msg_ok()   { printf '%s[ OK ]%s %s\n' "$GN" "$CL" "$*"; }
msg_warn() { printf '%s[WARN]%s %s\n' "$YW" "$CL" "$*"; }
msg_err()  { printf '%s[FAIL]%s %s\n' "$RD" "$CL" "$*" >&2; }
die()      { msg_err "$*"; exit 1; }

cleanup() {
  if [[ -n "${TMP_DIR:-}" && -d "$TMP_DIR" ]]; then
    rm -rf "$TMP_DIR"
  fi
}
on_error() {
  local ec=$1 line=$2 cmd=$3
  {
    printf '\n==================== FEHLER ====================\n'
    printf 'Exit-Code : %s\n' "$ec"
    printf 'Zeile     : %s\n' "$line"
    printf 'Befehl    : %s\n' "$cmd"
    printf 'Phase     : %s\n' "$CURRENT_STAGE"
    printf 'CTID      : %s\n' "${CTID:-<noch nicht gesetzt>}"
    printf '================================================\n'
  } >&2
  if [[ -f "$LOG_FILE" ]]; then
    printf 'Letzte Logzeilen (%s):\n' "$LOG_FILE" >&2
    tail -n 25 "$LOG_FILE" 2>/dev/null | sed 's/^/    /' >&2 || true
  fi
  if [[ -n "${CTID:-}" ]] && pct status "$CTID" &>/dev/null; then
    printf 'Diagnose aus Container %s:\n' "$CTID" >&2
    pct exec "$CTID" -- bash -c '
      systemctl status geometrikks --no-pager -l 2>/dev/null | tail -n 15
      echo "--- journalctl -u geometrikks (letzte 20) ---"
      journalctl -u geometrikks -n 20 --no-pager 2>/dev/null | tail -n 20
      echo "--- docker compose ps -a ---"
      cd /opt/geometrikks 2>/dev/null && docker compose ps -a 2>/dev/null || true
      echo "--- docker compose logs (letzte 40) ---"
      cd /opt/geometrikks 2>/dev/null && docker compose logs --tail 40 2>/dev/null || true
    ' 2>/dev/null | sed 's/^/    /' >&2 || true
    printf 'Container %s wurde NICHT gelöscht. Inspektion: pct enter %s\n' "$CTID" "$CTID" >&2
  fi
  printf 'Vollständiges Log: %s\n' "$LOG_FILE" >&2
  printf 'Für vollen bash-Trace erneut mit --debug starten.\n' >&2
}

usage() {
  cat <<EOF
${APP_NAME}-Installer für Proxmox VE (LXC + Docker Compose)

Aufruf:
  bash -c "\$(wget --no-cache --no-cookies -qLO - ${RAW_URL})"
  ... gefolgt von Optionen (mit -- davor), z. B.:
  ... " -- --non-interactive --id 150 --log-dir /var/log/nginx

Aktionen:
  --update             App-Image auf letztes stabiles Release aktualisieren, Konfiguration/Daten erhalten
  --status             CT, Dienst, HTTP-Health, Version, Logquelle anzeigen
  --uninstall          Container inkl. Daten entfernen (mit --yes ohne Rückfrage)
  --force              bestehenden eigenen CT löschen und neu installieren (braucht --yes bzw. Rückfrage)
  --yes, -y            Rückfragen automatisch mit ja beantworten
  --debug, -x          Bash-Trace (set -x)
  --non-interactive    keine Rückfragen, Defaults + Umgebungsvariablen verwenden
  -h, --help           diese Hilfe

Ressourcen / Container:
  --id ID              Container-ID (Default: nächste freie ID)
  --cores N            vCPUs (Default: 2)
  --memory MB          RAM in MB (Default: 4096)
  --disk GB            Root-Disk in GB (Default: 16)
  --swap MB            Swap in MB (Default: 2048)
  --storage NAME       Storage für rootfs (Default: automatisch, Thin-Pool mit Reserve zuerst)
  --template-storage S Template-Storage (Default: local)
  --bridge BR          Netzwerk-Bridge (Default: vmbr0)
  --ip CIDR            statische IP statt DHCP (z. B. 192.168.1.50/24)
  --gateway IP         Gateway (bei statischer IP)
  --ct-password PW     Root-Passwort des Containers (leer = generieren)
  --privileged         privilegierten Container statt unprivileged (nicht empfohlen)

GeoMetrikks-Konfiguration:
  --admin-user NAME    Login-Benutzer der Web-UI (Default: admin)
  --admin-password PW  Admin-Passwort (leer = generieren, wird in der Summary angezeigt)
  --server-name NAME   LOGPARSER_SERVER_NAME (Default: geometrikks)
  --log-dir PFAD       Host-Verzeichnis mit Proxy-Access-Logs → read-only nach ${LOG_MOUNT_DIR} gemountet
  --log-path PFAD      Logdatei im Container (Default: ${DEFAULT_LOG_PATH}, muss unter ${LOG_MOUNT_DIR}/ liegen)
  --loki-url URL       Grafana-Loki-URL statt/zusätzlich zu Logdateien (mit --loki-queries)
  --loki-queries SEL   Loki-LogQL-Selektor (z. B. '{job="nginx"}')
  --maxmind-user ID    MaxMind Account-ID (GeoLite2-Download)
  --maxmind-key KEY    MaxMind License-Key
  --carto-key KEY      CARTO-Basemap-API-Key (Kartenkacheln)
  --esri-key KEY       Esri-API-Key (Satellitenansicht, optional)
  --version TAG        App-Image-Tag (Default: letztes stabiles GitHub-Release, Fallback ${FALLBACK_VERSION})

Umgebungsvariablen: CTID CPU RAM MEMORY DISK SWAP STORAGE TEMPLATE_STORAGE BRIDGE UNPRIV
  STATIC_IP GATEWAY CT_PASSWORD ADMIN_USER ADMIN_PASSWORD LOG_DIR LOG_PATH
  MAXMIND_USER_ID MAXMIND_LICENSE_KEY MAP_CARTO_API_KEY MAP_ESRI_API_KEY
  LOKI_URL LOKI_QUERIES SERVER_NAME APP_VERSION

Ablauf nach dem Paste: Storage-/Template-Wahl → unprivilegierter Debian-13-LXC
(nesting=1,keyctl=1,onboot=1) → Docker CE aus dem offiziellen Debian-Repo →
offizielles Upstream-Compose (App-Image gepinnt) + .env in /opt/geometrikks →
docker compose pull → systemd-Unit geometrikks → Verifikation (/health + Login).

Beispiele:
  ${ONE_LINER} -- --non-interactive --id 150 --log-dir /var/log/nginx
  ${ONE_LINER} -- --update --id 150
  ${ONE_LINER} -- --status --id 150
  ${ONE_LINER} -- --uninstall --id 150 --yes
EOF
}

# ── Argumente ───────────────────────────────────────────────────────────────
parse_args() {
  if [[ "$0" == -* && "$0" != "--" ]]; then
    set -- "$0" "$@"
  fi
  local arg val
  while (( $# > 0 )); do
    arg="$1"; shift
    case "$arg" in
      ""|"--"|"\""|"'") continue ;;
      --update) ACTION="update" ;;
      --status) ACTION="status" ;;
      --uninstall) ACTION="uninstall" ;;
      --force) FORCE=1 ;;
      --yes|-y) ASSUME_YES=1 ;;
      --debug|-x) DEBUG=1 ;;
      --non-interactive) NON_INTERACTIVE=1 ;;
      --privileged) OPT_UNPRIV="0" ;;
      -h|--help) usage; exit 0 ;;
      --id|--cores|--cpu|--memory|--disk|--swap|--storage|--template-storage|--bridge|--ip|--gateway|--ct-password|--password|--admin-user|--admin-password|--server-name|--log-dir|--log-path|--loki-url|--loki-queries|--maxmind-user|--maxmind-key|--carto-key|--esri-key|--version)
        if (( $# < 1 )); then
          msg_err "Option $arg braucht einen Wert."; usage; exit 1
        fi
        val="$1"; shift
        case "$arg" in
          --id) OPT_ID="$val" ;;
          --cores|--cpu) OPT_CORES="$val" ;;
          --memory) OPT_MEMORY="$val" ;;
          --disk) OPT_DISK="$val" ;;
          --swap) OPT_SWAP="$val" ;;
          --storage) OPT_STORAGE="$val" ;;
          --template-storage) OPT_TEMPLATE_STORAGE="$val" ;;
          --bridge) OPT_BRIDGE="$val" ;;
          --ip) OPT_IP="$val" ;;
          --gateway) OPT_GATEWAY="$val" ;;
          --ct-password|--password) OPT_CT_PASSWORD="$val" ;;
          --admin-user) OPT_ADMIN_USER="$val" ;;
          --admin-password) OPT_ADMIN_PASSWORD="$val" ;;
          --server-name) OPT_SERVER_NAME="$val" ;;
          --log-dir) OPT_LOG_DIR="$val" ;;
          --log-path) OPT_LOG_PATH="$val" ;;
          --loki-url) OPT_LOKI_URL="$val" ;;
          --loki-queries) OPT_LOKI_QUERIES="$val" ;;
          --maxmind-user) OPT_MAXMIND_USER="$val" ;;
          --maxmind-key) OPT_MAXMIND_KEY="$val" ;;
          --carto-key) OPT_CARTO_KEY="$val" ;;
          --esri-key) OPT_ESRI_KEY="$val" ;;
          --version) OPT_VERSION="$val" ;;
        esac
        ;;
      *)
        msg_err "Unbekannte Option: $arg"
        usage
        exit 1
        ;;
    esac
  done
}

# ── Prüfungen ───────────────────────────────────────────────────────────────
require_root() {
  [[ ${EUID:-$(id -u)} -eq 0 ]] || die "Bitte als root ausführen (Proxmox-Shell oder sudo -i)."
}
require_pve() {
  local c
  for c in pct qm pvesh pvesm pveam; do
    command -v "$c" >/dev/null 2>&1 || die "$c nicht gefunden – läuft das auf einem Proxmox-VE-Host?"
  done
}

validate_id_format() {
  local id=$1
  [[ "$id" =~ ^[1-9][0-9]*$ ]] || { msg_err "Ungültige Container-ID: '$id' (numerisch erwartet)."; return 1; }
  (( id >= 100 && id <= 999999999 )) || { msg_err "Ungültige Container-ID: $id (100–999999999)."; return 1; }
  return 0
}

validate_ipv4_cidr() {
  [[ "$1" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/([0-9]|[12][0-9]|3[0-2])$ ]] || return 1
  local ip=${1%/*} o
  local IFS=.
  # shellcheck disable=SC2086
  for o in $ip; do
    (( 10#$o <= 255 )) || return 1
  done
  return 0
}
validate_ipv4() {
  [[ "$1" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  local o
  local IFS=.
  # shellcheck disable=SC2086
  for o in $1; do
    (( 10#$o <= 255 )) || return 1
  done
  return 0
}
no_whitespace() { [[ ! "$1" =~ [[:space:]] ]]; }

validate_options() {
  local mode=$1   # install|update
  if [[ -n "$OPT_ID" ]]; then
    validate_id_format "$OPT_ID" || return 1
  elif [[ "$mode" == "update" || "$ACTION" == "status" || "$ACTION" == "uninstall" ]]; then
    : # wird später per Hostname aufgelöst
  fi

  if [[ "$mode" == "install" ]]; then
    [[ -z "$OPT_CORES" || "$OPT_CORES" =~ ^[0-9]+$ ]] || { msg_err "Ungültige CPU-Anzahl: $OPT_CORES"; return 1; }
    [[ -z "$OPT_CORES" ]] || { (( OPT_CORES >= 1 && OPT_CORES <= 64 )); } || { msg_err "Ungültige CPU-Anzahl: $OPT_CORES (1–64)"; return 1; }
    [[ -z "$OPT_MEMORY" || "$OPT_MEMORY" =~ ^[0-9]+$ ]] || { msg_err "Ungültige RAM-Größe: $OPT_MEMORY"; return 1; }
    [[ -z "$OPT_MEMORY" ]] || { (( OPT_MEMORY >= 512 && OPT_MEMORY <= 131072 )); } || { msg_err "Ungültige RAM-Größe: $OPT_MEMORY (512–131072 MB)"; return 1; }
    [[ -z "$OPT_DISK" || "$OPT_DISK" =~ ^[0-9]+$ ]] || { msg_err "Ungültige Disk-Größe: $OPT_DISK"; return 1; }
    [[ -z "$OPT_DISK" ]] || { (( OPT_DISK >= 4 && OPT_DISK <= 1024 )); } || { msg_err "Ungültige Disk-Größe: $OPT_DISK (4–1024 GB)"; return 1; }
    [[ -z "$OPT_SWAP" || "$OPT_SWAP" =~ ^[0-9]+$ ]] || { msg_err "Ungültige Swap-Größe: $OPT_SWAP"; return 1; }
    [[ -z "$OPT_SWAP" ]] || { (( OPT_SWAP >= 0 && OPT_SWAP <= 65536 )); } || { msg_err "Ungültige Swap-Größe: $OPT_SWAP (0–65536 MB)"; return 1; }
    if [[ -n "$OPT_BRIDGE" ]]; then
      [[ "$OPT_BRIDGE" =~ ^[A-Za-z0-9_.-]{1,32}$ ]] || { msg_err "Ungültige Bridge: $OPT_BRIDGE"; return 1; }
    fi
    if [[ -n "$OPT_UNPRIV" ]]; then
      [[ "$OPT_UNPRIV" == "0" || "$OPT_UNPRIV" == "1" ]] || { msg_err "UNPRIV muss 0 oder 1 sein."; return 1; }
    fi
    if [[ -n "$OPT_IP" ]]; then
      validate_ipv4_cidr "$OPT_IP" || { msg_err "Ungültige statische IP (CIDR erwartet, z. B. 192.168.1.50/24): $OPT_IP"; return 1; }
      if [[ -n "$OPT_GATEWAY" ]]; then
        validate_ipv4 "$OPT_GATEWAY" || { msg_err "Ungültiges Gateway: $OPT_GATEWAY"; return 1; }
      fi
    elif [[ -n "$OPT_GATEWAY" ]]; then
      msg_err "--gateway braucht --ip."; return 1
    fi
    if [[ -n "$OPT_STORAGE" ]]; then
      [[ "$OPT_STORAGE" =~ ^[A-Za-z0-9_.-]{1,64}$ ]] || { msg_err "Ungültiger Storage-Name: $OPT_STORAGE"; return 1; }
    fi
    if [[ -n "$OPT_TEMPLATE_STORAGE" ]]; then
      [[ "$OPT_TEMPLATE_STORAGE" =~ ^[A-Za-z0-9_.-]{1,64}$ ]] || { msg_err "Ungültiger Template-Storage: $OPT_TEMPLATE_STORAGE"; return 1; }
    fi
  fi

  if [[ -n "$OPT_ADMIN_USER" ]]; then
    [[ "$OPT_ADMIN_USER" =~ ^[A-Za-z0-9._@-]{1,64}$ ]] || { msg_err "Ungültiger Admin-Benutzer: $OPT_ADMIN_USER"; return 1; }
  fi
  if [[ -n "$OPT_ADMIN_PASSWORD" ]]; then
    case "$OPT_ADMIN_PASSWORD" in
      *[[:space:]]*|*\"*|*\'*|*\\*) msg_err "Admin-Passwort darf keine Leerzeichen, Anführungszeichen oder Backslashes enthalten."; return 1 ;;
    esac
  fi
  if [[ -n "$OPT_SERVER_NAME" ]]; then
    [[ "$OPT_SERVER_NAME" =~ ^[A-Za-z0-9._-]{1,64}$ ]] || { msg_err "Ungültiger Server-Name: $OPT_SERVER_NAME"; return 1; }
  fi
  if [[ -n "$OPT_LOG_PATH" ]]; then
    [[ "$OPT_LOG_PATH" == "${LOG_MOUNT_DIR}/"* ]] || { msg_err "Log-Pfad muss unter ${LOG_MOUNT_DIR}/ liegen (dorthin mountet Compose das Log-Verzeichnis): $OPT_LOG_PATH"; return 1; }
  fi
  if [[ -n "$OPT_LOG_DIR" ]]; then
    [[ "$OPT_LOG_DIR" == /* ]] || { msg_err "Log-Verzeichnis muss ein absoluter Host-Pfad sein: $OPT_LOG_DIR"; return 1; }
    [[ -d "$OPT_LOG_DIR" ]] || { msg_err "Log-Verzeichnis existiert auf dem Host nicht: $OPT_LOG_DIR"; return 1; }
  fi
  if [[ -n "$OPT_MAXMIND_USER" ]]; then
    [[ "$OPT_MAXMIND_USER" =~ ^[0-9]+$ ]] || { msg_err "MaxMind Account-ID muss numerisch sein: $OPT_MAXMIND_USER"; return 1; }
  fi
  local v
  for v in "$OPT_MAXMIND_KEY" "$OPT_CARTO_KEY" "$OPT_ESRI_KEY"; do
    if [[ -n "$v" ]] && ! no_whitespace "$v"; then
      msg_err "Schlüssel/Keys dürfen keine Leerzeichen enthalten."; return 1
    fi
  done
  if [[ -n "$OPT_LOKI_URL" || -n "$OPT_LOKI_QUERIES" ]]; then
    [[ -n "$OPT_LOKI_URL" && -n "$OPT_LOKI_QUERIES" ]] || { msg_err "--loki-url und --loki-queries bitte zusammen angeben."; return 1; }
    [[ "$OPT_LOKI_URL" =~ ^https?://[^[:space:]]+$ ]] || { msg_err "Ungültige Loki-URL: $OPT_LOKI_URL"; return 1; }
  fi
  if [[ -n "$OPT_VERSION" ]]; then
    [[ "$OPT_VERSION" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$ ]] || { msg_err "Ungültige App-Version: $OPT_VERSION"; return 1; }
  fi
  return 0
}

apply_runtime_defaults() {
  CTID="${OPT_ID:-}"
  CPU="${OPT_CORES:-2}"
  RAM="${OPT_MEMORY:-4096}"
  DISK="${OPT_DISK:-16}"
  SWAP="${OPT_SWAP:-2048}"
  BRIDGE="${OPT_BRIDGE:-vmbr0}"
  UNPRIV="${OPT_UNPRIV:-1}"
  STORAGE="${OPT_STORAGE:-}"
  TEMPLATE_STORAGE="${OPT_TEMPLATE_STORAGE:-$DEFAULT_TEMPLATE_STORAGE}"
  STATIC_IP="${OPT_IP:-}"
  GATEWAY="${OPT_GATEWAY:-}"
  CT_PASSWORD="${OPT_CT_PASSWORD:-}"
  LOG_DIR="${OPT_LOG_DIR:-}"
  LOG_PATH="${OPT_LOG_PATH:-$DEFAULT_LOG_PATH}"
  ADMIN_USER="${OPT_ADMIN_USER:-admin}"
  ADMIN_PASSWORD="${OPT_ADMIN_PASSWORD:-}"
  SERVER_NAME="${OPT_SERVER_NAME:-$APP_SLUG}"
  MAXMIND_USER_ID="${OPT_MAXMIND_USER:-}"
  MAXMIND_LICENSE_KEY="${OPT_MAXMIND_KEY:-}"
  CARTO_API_KEY="${OPT_CARTO_KEY:-}"
  ESRI_API_KEY="${OPT_ESRI_KEY:-}"
  LOKI_URL="${OPT_LOKI_URL:-}"
  LOKI_QUERIES="${OPT_LOKI_QUERIES:-}"
  TARGET_VERSION="${OPT_VERSION:-}"
  if [[ -n "$LOG_DIR" ]]; then
    LOG_DIR=$(readlink -f "$LOG_DIR" 2>/dev/null || printf '%s' "$LOG_DIR")
  fi
}

gen_secret() { # $1 = Länge (alnum)
  openssl rand -base64 48 | tr -dc 'A-Za-z0-9' | cut -c1-"$1"
}

# ── Proxmox-Helfer ──────────────────────────────────────────────────────────
ct_exists() { pct status "$1" &>/dev/null; }
qm_exists() { qm status "$1" &>/dev/null; }
container_running() {
  local st
  st=$(pct status "$CTID" 2>/dev/null) || return 1
  [[ "$st" == *running* ]]
}
pct_hostname() {
  pct config "$1" 2>/dev/null | LC_ALL=C awk -F': ' '/^hostname:/ {print $2; exit}' || true
}
find_ct_by_hostname() {
  pct list 2>/dev/null | LC_ALL=C awk -v n="$APP_SLUG" '
    NR > 1 && $NF == n { print $1 }' | sed -n '1p' || true
}
next_free_id() {
  local id
  id=$(pvesh get /cluster/nextid --output-format json 2>/dev/null | tr -d '"' || true)
  [[ "$id" =~ ^[1-9][0-9]*$ ]] || id=100
  while ct_exists "$id" || qm_exists "$id"; do
    id=$((id + 1))
  done
  printf '%s\n' "$id"
}
get_ct_ip() {
  pct exec "$1" -- ip -4 -o addr show dev eth0 2>/dev/null \
    | LC_ALL=C awk '$2 == "eth0" && $3 == "inet" && !found { split($4, a, "/"); print a[1]; found = 1 }' || true
}
wait_for_container() {
  CURRENT_STAGE="Container-Start"
  local i
  for (( i = 1; i <= 60; i++ )); do
    container_running && break
    sleep 1
  done
  if ! container_running; then
    msg_err "Container ${CTID} läuft nach 60 s nicht."
    pct status "$CTID" || true
    exit 1
  fi
  CT_IP=""
  for (( i = 1; i <= 90; i++ )); do
    CT_IP=$(get_ct_ip "$CTID")
    [[ -n "$CT_IP" ]] && break
    sleep 1
  done
  if [[ -z "$CT_IP" ]]; then
    msg_err "Container ${CTID} hat keine IPv4-Adresse erhalten."
    pct exec "$CTID" -- ip addr || true
    exit 1
  fi
  msg_ok "Container-IP: ${CT_IP}"
}

# Führt ein Skript (von stdin) im Container aus; Argumente als $1…$n.
ct_run() {
  local script
  script=$(cat)
  pct exec "$CTID" -- bash -c "$script" -- "$@"
}

# ── Storage: Thin-Pools zuerst, aber nur mit Reserve ────────────────────────
pvesm_rows() {
  pvesm status --content rootdir 2>/dev/null | LC_ALL=C awk '
    NR == 1 { kib = ($0 ~ /KiB/) ? 1 : 0; next }
    $3 != "active" { next }
    {
      total = $4; avail = $(NF - 1)
      div = kib ? 1048576 : 1073741824
      printf "%s %s %.1f %.1f\n", $1, $2, total / div, avail / div
    }'
}
select_storage() {
  CURRENT_STAGE="Storage-Wahl"
  local rows name type total avail reserve fits row
  if [[ -n "$STORAGE" ]]; then
    rows=$(pvesm_rows)
    row=$(printf '%s\n' "$rows" | LC_ALL=C awk -v n="$STORAGE" '$1 == n { print; exit }')
    [[ -n "$row" ]] || {
      msg_err "Storage '${STORAGE}' existiert nicht, ist inaktiv oder unterstützt kein rootdir."
      exit 1
    }
    read -r name type total avail <<< "$row"
    fits=$(LC_ALL=C awk -v a="$avail" -v d="$DISK" 'BEGIN { a += 0; d += 0; print (a >= d) ? "1" : "0" }')
    (( fits )) || {
      msg_err "Storage '${name}' hat nur ${avail} GB frei, ${DISK} GB sind nötig."
      exit 1
    }
    reserve=$(LC_ALL=C awk -v t="$total" 'BEGIN { r = t + 0; r = r * 0.25; if (r < 5) r = 5; printf "%.1f", r }')
    fits=$(LC_ALL=C awk -v a="$avail" -v d="$DISK" -v r="$reserve" 'BEGIN { a += 0; d += 0; r += 0; print (a - d >= r) ? "1" : "0" }')
    if (( ! fits )); then
      msg_warn "Storage '${name}' explizit vorgegeben – Reserve-Regel (${reserve} GB) nicht erfüllt: nach ${DISK} GB bleiben nur $(LC_ALL=C awk -v a="$avail" -v d="$DISK" 'BEGIN { printf "%.1f", a - d }') GB frei."
    fi
    msg_info "Storage explizit gewählt: ${STORAGE} (${avail} GB frei)"
    return 0
  fi

  rows=$(pvesm_rows)
  local thin_pick="" thin_pick_avail="" other_pick="" other_pick_avail=""
  while IFS= read -r row; do
    [[ -n "$row" ]] || continue
    read -r name type total avail <<< "$row"
    case "$type" in
      lvmthin|zfspool|btrfs)
        reserve=$(LC_ALL=C awk -v t="$total" 'BEGIN { r = t + 0; r = r * 0.25; if (r < 5) r = 5; printf "%.1f", r }')
        fits=$(LC_ALL=C awk -v a="$avail" -v d="$DISK" -v r="$reserve" 'BEGIN { a += 0; d += 0; r += 0; print (a - d >= r) ? "1" : "0" }')
        if (( fits )) && [[ -z "$thin_pick" ]]; then
          thin_pick="$name"; thin_pick_avail="$avail"
        fi
        ;;
      dir|lvm)
        fits=$(LC_ALL=C awk -v a="$avail" -v d="$DISK" 'BEGIN { a += 0; d += 0; print (a >= d) ? "1" : "0" }')
        if (( fits )) && [[ -z "$other_pick" ]]; then
          other_pick="$name"; other_pick_avail="$avail"
        fi
        ;;
    esac
  done <<< "$rows"

  if [[ -n "$thin_pick" ]]; then
    STORAGE="$thin_pick"
    msg_info "Storage automatisch gewählt: ${STORAGE} (Thin-Pool, ${thin_pick_avail} GB frei)"
  elif [[ -n "$other_pick" ]]; then
    STORAGE="$other_pick"
    msg_info "Storage automatisch gewählt: ${STORAGE} (${other_pick_avail} GB frei)"
    msg_info "Hinweis: Thin-Pool hatte nicht genug Platz/Reserve – daher ${STORAGE}."
  else
    msg_err "Kein Storage hat genug freien Platz für ${DISK} GB (Thin-Pool zusätzlich mit 25 %/min. 5 GB Reserve)."
    msg_info "pvesm status prüfen, aufräumen, kleineres --disk wählen oder --storage explizit setzen."
    exit 1
  fi
}

select_template() {
  CURRENT_STAGE="Template"
  msg_info "Aktualisiere Template-Liste (pveam update)"
  pveam update >/dev/null 2>&1 || msg_warn "pveam update fehlgeschlagen – nutze vorhandene Liste"

  local arch tpl="" ver
  arch=$(dpkg --print-architecture 2>/dev/null || echo amd64)
  for ver in "$DEFAULT_OS_MAJOR" 12; do
    tpl=$(pveam available --section system 2>/dev/null \
      | LC_ALL=C awk -v p="^${DEFAULT_OS}-${ver}-standard_" -v a="_${arch}.tar" \
          '$2 ~ p && index($2, a) { print $2 }' | sort -V | tail -n1)
    [[ -n "$tpl" ]] && break
  done
  [[ -n "$tpl" ]] || { msg_err "Kein Template ${DEFAULT_OS}-${DEFAULT_OS_MAJOR}/12-standard (${arch}) verfügbar."; exit 1; }

  local tpl_storage="$TEMPLATE_STORAGE"
  msg_info "Lade Template ${tpl} nach ${tpl_storage}"
  pveam download "$tpl_storage" "$tpl" >/dev/null 2>&1 || true

  TEMPLATE_VOLID=$(pveam list "$tpl_storage" 2>/dev/null | LC_ALL=C awk -v b="$tpl" '
    {
      line = $0
      sub(/^.*\//, "", line)
      sub(/[[:space:]].*$/, "", line)
      if (line == b) { print $1; exit }
    }') || true
  [[ -n "$TEMPLATE_VOLID" ]] || {
    msg_err "Template ${tpl} wurde nicht in '${tpl_storage}' gefunden (pveam list ${tpl_storage})."
    exit 1
  }
  msg_ok "Template: ${TEMPLATE_VOLID}"
}

create_container() {
  CURRENT_STAGE="Container-Erstellung"
  local net="name=eth0,bridge=${BRIDGE}"
  if [[ -n "$STATIC_IP" ]]; then
    net+=",ip=${STATIC_IP}"
    [[ -n "$GATEWAY" ]] && net+=",gw=${GATEWAY}"
  else
    net+=",ip=dhcp"
  fi

  local -a args=(
    "$CTID" "$TEMPLATE_VOLID"
    --hostname "$APP_SLUG"
    --cores "$CPU"
    --memory "$RAM"
    --swap "$SWAP"
    --rootfs "${STORAGE}:${DISK}"
    --net0 "$net"
    --unprivileged "$UNPRIV"
    --features "nesting=1,keyctl=1"
    --onboot 1
    --start 0
    --description "${APP_SLUG} - ${REPO_URL}"
  )
  [[ -n "$CT_PASSWORD" ]] && args+=(--password "$CT_PASSWORD")

  msg_info "Erstelle Container ${CTID}: ${CPU} vCPU, ${RAM} MB RAM, ${DISK} GB Disk, ${STORAGE}"
  pct create "${args[@]}"
  pct set "$CTID" --onboot 1 >/dev/null
  if [[ -n "$LOG_DIR" ]]; then
    msg_info "Bind-Mount (read-only): ${LOG_DIR} → ${LOG_MOUNT_DIR}"
    pct set "$CTID" -mp0 "${LOG_DIR},mp=${LOG_MOUNT_DIR},ro=1,backup=0" >/dev/null
  fi
  pct start "$CTID"
  local onboot_val
  onboot_val=$(pct config "$CTID" 2>/dev/null | LC_ALL=C awk -F': ' '/^onboot:/ { print $2; exit }' || true)
  if [[ "$onboot_val" != "1" ]]; then
    msg_warn "onboot steht nicht auf 1 – setze erneut."
    pct set "$CTID" --onboot 1 >/dev/null
  fi
  msg_ok "Container ${CTID} erstellt und gestartet"
}

# ── .env-Helfer ─────────────────────────────────────────────────────────────
env_set() { # $1 key, $2 value (global ENV_CONTENT)
  local k=$1 v=$2
  ENV_CONTENT=$(printf '%s\n' "$ENV_CONTENT" | awk -v k="$k" -v v="$v" '
    BEGIN { found = 0 }
    index($0, k "=") == 1 { print k "=" v; found = 1; next }
    { print }
    END { if (!found) print k "=" v }')
}
env_get() { # $1 key → value
  printf '%s\n' "$ENV_CONTENT" | awk -v k="$1" 'index($0, k "=") == 1 { v = substr($0, length(k) + 2) } END { print v }'
}
env_comment() { # aktive Zeile key=… auskommentieren
  local k=$1
  ENV_CONTENT=$(printf '%s\n' "$ENV_CONTENT" | awk -v k="$k" '
    index($0, k "=") == 1 { print "#" $0; next }
    { print }')
}

build_fresh_env() {
  local logpath_line loki_lines
  if [[ -n "$LOKI_URL" ]]; then
    logpath_line="#LOGPARSER_LOG_PATHS=${LOG_PATH} (Loki-Modus: Datei-Tail deaktiviert)"
    loki_lines="LOKI_URL=${LOKI_URL}
LOKI_QUERIES=${LOKI_QUERIES}"
  else
    logpath_line="LOGPARSER_LOG_PATHS=${LOG_PATH}"
    loki_lines="#LOKI_URL=
#LOKI_QUERIES="
  fi
  ENV_CONTENT="# GeoMetrikks – Konfiguration (Proxmox-Installer ${INSTALLER_VERSION})
# --update erhält diese Datei; eigene Änderungen bleiben stehen.
GEOMETRIKKS_INSTALLER_VERSION=${INSTALLER_VERSION}
GEOMETRIKKS_IMAGE_TAG=${TARGET_VERSION}

# Anmeldung Web-UI
APP_ADMIN_USER=${ADMIN_USER}
APP_ADMIN_PASSWORD=${ADMIN_PASSWORD}
APP_AUTH_DISABLED=false
APP_SESSION_SECURE=false
APP_TRUSTED_PROXIES=

# MaxMind GeoLite2 + Karten-Keys (ohne GeoLite2 bleibt die App im Degraded-Modus)
MAXMINDDB_USER_ID=${MAXMIND_USER_ID}
MAXMINDDB_LICENSE_KEY=${MAXMIND_LICENSE_KEY}
MAP_CARTO_API_KEY=${CARTO_API_KEY}
MAP_ESRI_API_KEY=${ESRI_API_KEY}
GEOIP_ASN_ENABLED=true

# Logquelle
ACCESS_LOG_DIR=${LOG_MOUNT_DIR}
${logpath_line}
LOGPARSER_SERVER_NAME=${SERVER_NAME}
TZ=Europe/Berlin
${loki_lines}

# Datenbank & Container-User
DB_PASSWORD=${DB_PASSWORD}
PUID=1000
PGID=1000"
}

apply_env_options() {
  [[ -n "$OPT_ADMIN_USER" ]] && env_set APP_ADMIN_USER "$OPT_ADMIN_USER"
  [[ -n "$OPT_ADMIN_PASSWORD" ]] && env_set APP_ADMIN_PASSWORD "$OPT_ADMIN_PASSWORD"
  [[ -n "$OPT_SERVER_NAME" ]] && env_set LOGPARSER_SERVER_NAME "$OPT_SERVER_NAME"
  if [[ -n "$OPT_LOG_PATH" && -z "$OPT_LOKI_URL" ]]; then
    env_set LOGPARSER_LOG_PATHS "$OPT_LOG_PATH"
  fi
  [[ -n "$OPT_MAXMIND_USER" ]] && env_set MAXMINDDB_USER_ID "$OPT_MAXMIND_USER"
  [[ -n "$OPT_MAXMIND_KEY" ]] && env_set MAXMINDDB_LICENSE_KEY "$OPT_MAXMIND_KEY"
  [[ -n "$OPT_CARTO_KEY" ]] && env_set MAP_CARTO_API_KEY "$OPT_CARTO_KEY"
  [[ -n "$OPT_ESRI_KEY" ]] && env_set MAP_ESRI_API_KEY "$OPT_ESRI_KEY"
  if [[ -n "$OPT_LOKI_URL" ]]; then
    env_set LOKI_URL "$OPT_LOKI_URL"
    env_set LOKI_QUERIES "$OPT_LOKI_QUERIES"
    env_comment LOGPARSER_LOG_PATHS
  fi
}

# ── Upstream-Compose / Version ──────────────────────────────────────────────
resolve_target_version() {
  if [[ -n "$OPT_VERSION" ]]; then
    printf '%s' "$OPT_VERSION"
    return 0
  fi
  local json tag
  json=$(curl -fsSL --max-time 20 "$RELEASES_URL" 2>/dev/null || true)
  tag=$(printf '%s' "$json" | sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
  tag="${tag#v}"
  if [[ "$tag" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?(-[A-Za-z0-9.]+)?$ ]]; then
    printf '%s' "$tag"
  else
    printf '%s' "$FALLBACK_VERSION"
  fi
}

fetch_compose() { # $1 = App-Tag, $2 = Ziel-Datei auf dem Host
  local tag=$1 out=$2 tmp
  tmp=$(mktemp "$TMP_DIR/geometrikks-compose.XXXXXX")
  if ! curl -fsSL --retry 3 --retry-delay 2 --max-time 30 "$COMPOSE_URL" -o "$tmp"; then
    rm -f "$tmp"; return 1
  fi
  grep -qE '^[[:space:]]*image:[[:space:]]*ghcr\.io/gilbn/geometrikks:' "$tmp" || { rm -f "$tmp"; return 1; }
  grep -qE '^[[:space:]]*image:[[:space:]]*timescale/timescaledb-ha:' "$tmp" || { rm -f "$tmp"; return 1; }
  LC_ALL=C sed -E -i "s|^([[:space:]]*image:[[:space:]]*ghcr\.io/gilbn/geometrikks):[^[:space:]]*|\1:${tag}|" "$tmp"
  if ! grep -qF "ghcr.io/gilbn/geometrikks:${tag}" "$tmp"; then
    rm -f "$tmp"; return 1
  fi
  mv "$tmp" "$out"
}

write_ct_file() { # $1 = Zielpfad im CT, Inhalt via stdin
  pct exec "$CTID" -- tee "$1" >/dev/null
}

# ── In-Container-Setup ──────────────────────────────────────────────────────
install_docker_inner() {
  CURRENT_STAGE="Docker-Installation"
  ct_run "$APP_DIR" <<'SCRIPT'
set -Eeuo pipefail
export PATH="${PATH}:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
export DEBIAN_FRONTEND=noninteractive
APP_DIR="$1"

apt_retry() {
  local n
  for n in 1 2 3 4 5; do
    if apt-get -o Acquire::Retries=3 "$@"; then return 0; fi
    echo "apt-get $* fehlgeschlagen (Versuch ${n}/5, evtl. apt-Lock) – warte 10 s" >&2
    sleep 10
  done
  return 1
}

echo ">>> Paketliste aktualisieren"
apt_retry update -qq
apt_retry install -y -qq ca-certificates curl gnupg

if ! command -v docker >/dev/null 2>&1; then
  echo ">>> Docker CE aus dem offiziellen Debian-Repo installieren"
  mkdir -p /etc/apt/keyrings /etc/apt/sources.list.d
  install -m 0755 -d /etc/apt/keyrings
  curl -fsSL --retry 3 --retry-delay 2 https://download.docker.com/linux/debian/gpg -o /etc/apt/keyrings/docker.asc
  chmod a+r /etc/apt/keyrings/docker.asc
  arch="$(dpkg --print-architecture)"
  # shellcheck disable=SC1091
  . /etc/os-release
  codename="${VERSION_CODENAME:-trixie}"
  echo "deb [arch=${arch} signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/debian ${codename} stable" > /etc/apt/sources.list.d/docker.list
  apt_retry update -qq
  apt_retry install -y -qq docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
else
  echo ">>> Docker bereits vorhanden: $(docker --version 2>/dev/null || echo unbekannt)"
fi

dpkg -s docker-ce >/dev/null 2>&1 || { echo "docker-ce ist nach der Installation nicht registriert." >&2; exit 1; }
apt-get check >/dev/null
command -v docker >/dev/null 2>&1 || { echo "docker-Binary fehlt nach der Installation." >&2; exit 1; }
docker compose version >/dev/null 2>&1 || { echo "docker compose Plugin fehlt." >&2; exit 1; }

echo ">>> Docker-Daemon aktivieren/starten"
systemctl enable docker >/dev/null 2>&1 || true
systemctl start docker >/dev/null 2>&1 || true
ok=0
for i in $(seq 1 30); do
  if docker info >/dev/null 2>&1; then ok=1; break; fi
  sleep 2
done
[ "$ok" -eq 1 ] || { echo "Docker-Daemon antwortet nicht (systemctl status docker / journalctl -u docker)." >&2; exit 1; }

mkdir -p "$APP_DIR" "$APP_DIR/logs"
timedatectl set-timezone Europe/Berlin >/dev/null 2>&1 || true
echo ">>> Docker bereit: $(docker --version 2>/dev/null), $(docker compose version 2>/dev/null)"
SCRIPT
}

compose_pull_inner() {
  CURRENT_STAGE="Images ziehen"
  ct_run "$APP_DIR" <<'SCRIPT'
set -Eeuo pipefail
export PATH="${PATH}:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
APP_DIR="$1"
cd "$APP_DIR"
echo ">>> Compose-Datei prüfen (docker compose config -q)"
docker compose config -q || { echo "docker compose config meldet Fehler (docker-compose.yml/.env prüfen)." >&2; exit 1; }
echo ">>> Images ziehen (docker compose pull – App + TimescaleDB, kann einige Minuten dauern)"
pulled=0
for n in 1 2 3; do
  if docker compose pull; then pulled=1; break; fi
  echo "docker compose pull fehlgeschlagen (Versuch ${n}/3) – warte 10 s" >&2
  sleep 10
done
[ "$pulled" -eq 1 ] || { echo "docker compose pull fehlgeschlagen – Images nicht erreichbar (GHCR/Docker Hub)." >&2; exit 1; }
echo ">>> Images bereit"
SCRIPT
}

prepare_local_logdir_inner() {
  CURRENT_STAGE="Log-Verzeichnis"
  ct_run "$LOG_PATH" <<'SCRIPT'
set -Eeuo pipefail
LOG_PATH="$1"
case "$LOG_PATH" in
  /var/log/access/*)
    mkdir -p /var/log/access
    mkdir -p "$(dirname "$LOG_PATH")"
    if [ ! -e "$LOG_PATH" ]; then
      : > "$LOG_PATH"
      chmod 644 "$LOG_PATH"
    fi
    ;;
esac
SCRIPT
}

setup_systemd_inner() {
  CURRENT_STAGE="systemd-Unit"
  ct_run "$APP_DIR" <<'SCRIPT'
set -Eeuo pipefail
export PATH="${PATH}:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
APP_DIR="$1"
mkdir -p /etc/systemd/system
cat > /etc/systemd/system/geometrikks.service <<UNIT
[Unit]
Description=GeoMetrikks (Docker Compose)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=${APP_DIR}
ExecStart=/usr/bin/docker compose up -d --remove-orphans
ExecStop=-/usr/bin/docker compose down
TimeoutStartSec=600

[Install]
WantedBy=multi-user.target
UNIT
chmod 644 /etc/systemd/system/geometrikks.service
systemctl daemon-reload
systemctl enable geometrikks >/dev/null 2>&1 || true
systemctl restart geometrikks
SCRIPT
}

# ── Verifikation ────────────────────────────────────────────────────────────
verify() {
  CURRENT_STAGE="Verifikation"
  local i active=0 health=0 code="000" login_code="000" payload ok=1
  for (( i = 1; i <= 45; i++ )); do
    if pct exec "$CTID" -- systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null; then
      active=1; break
    fi
    sleep 2
  done
  if (( active )); then
    msg_ok "Service ${SERVICE_NAME} ist aktiv"
  else
    msg_err "Service ${SERVICE_NAME} ist NICHT aktiv"
    ok=0
  fi

  for (( i = 1; i <= 90; i++ )); do
    code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "http://${CT_IP}:${APP_PORT}${HEALTH_PATH}" 2>/dev/null || true)
    [[ "$code" == "200" ]] && { health=1; break; }
    sleep 2
  done
  if (( health )); then
    msg_ok "Health-Check: http://${CT_IP}:${APP_PORT}${HEALTH_PATH} → HTTP 200"
  else
    msg_err "Health-Check antwortet nach 180 s nicht (letzter HTTP-Code: ${code:-000})."
    ok=0
  fi

  if (( health )); then
    payload=$(printf '{"username":"%s","password":"%s"}' "$ADMIN_USER" "$ADMIN_PASSWORD")
    for (( i = 1; i <= 30; i++ )); do
      login_code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 -X POST \
        -H 'Content-Type: application/json' --data-binary "$payload" \
        "http://${CT_IP}:${APP_PORT}${LOGIN_PATH}" 2>/dev/null || true)
      [[ "$login_code" == "200" ]] && break
      sleep 2
    done
    case "$login_code" in
      200) msg_ok "Login-Check (${ADMIN_USER}) → HTTP 200" ;;
      404|405) msg_warn "Login-Check: Endpoint ${LOGIN_PATH} antwortet ${login_code} – Upstream-API evtl. geändert, bitte UI prüfen." ;;
      *) msg_err "Login-Check fehlgeschlagen (HTTP ${login_code:-000}) – Admin-Passwort/App-Start prüfen."
         ok=0 ;;
    esac
  fi

  if (( ! ok )); then
    msg_info "---- Diagnose ----"
    pct exec "$CTID" -- systemctl status "$SERVICE_NAME" --no-pager -l || true
    pct exec "$CTID" -- bash -c 'cd /opt/geometrikks 2>/dev/null && docker compose ps -a && docker compose logs --tail 60' || true
    msg_err "Installation unvollständig – siehe Ausgabe oben."
    exit 1
  fi
}

# ── Summary ─────────────────────────────────────────────────────────────────
print_logsource() {
  if [[ -n "$LOKI_URL" ]]; then
    printf '  Logquelle : Loki %s (%s)\n' "$LOKI_URL" "$LOKI_QUERIES"
    return
  fi
  if [[ -n "$LOG_DIR" ]]; then
    printf '  Logquelle : Bind-Mount %s → %s (ro), Datei %s\n' "$LOG_DIR" "$LOG_MOUNT_DIR" "$LOG_PATH"
  else
    printf '  Logquelle : lokales Verzeichnis %s im CT (leer), Datei %s\n' "$LOG_MOUNT_DIR" "$LOG_PATH"
  fi
}

summary() {
  local cfg cores mem rootfs size st
  cfg=$(pct config "$CTID" 2>/dev/null || true)
  cores=$(printf '%s\n' "$cfg" | LC_ALL=C awk -F': ' '/^cores:/ { print $2; exit }')
  mem=$(printf '%s\n' "$cfg" | LC_ALL=C awk -F': ' '/^memory:/ { print $2; exit }')
  rootfs=$(printf '%s\n' "$cfg" | LC_ALL=C awk -F': ' '/^rootfs:/ { print $2; exit }')
  size=$(printf '%s' "$rootfs" | sed -n 's/.*size=\([^,]*\).*/\1/p')
  st=${rootfs%%:*}

  printf '\n'
  msg_ok "${APP_NAME} wurde erfolgreich installiert."
  printf '  URL       : %shttp://%s:%s/%s\n' "$GN" "$CT_IP" "$APP_PORT" "$CL"
  printf '  Anmeldung : Benutzer %s%s%s / Passwort %s%s%s\n' "$GN" "$ADMIN_USER" "$CL" "$GN" "$ADMIN_PASSWORD" "$CL"
  printf '  Version   : %s (Image ghcr.io/gilbn/geometrikks:%s, Upstream %s)\n' "$TARGET_VERSION" "$TARGET_VERSION" "$UPSTREAM_URL"
  printf '  Hostname  : %s\n' "$APP_SLUG"
  printf '  CTID      : %s\n' "$CTID"
  printf '  Ressourcen: %s vCPU, %s MB RAM, %s Disk' "${cores:-$CPU}" "${mem:-$RAM}" "${size:-${DISK}G}"
  [[ -n "$st" ]] && printf ' (%s)' "$st"
  printf '\n'
  print_logsource
  printf '  Spielwiese: MaxMind %s, CARTO %s\n' \
    "$([[ -n "$MAXMIND_LICENSE_KEY" ]] && echo 'gesetzt (lädt GeoLite2 beim Start)' || echo 'NICHT gesetzt')" \
    "$([[ -n "$CARTO_API_KEY" ]] && echo 'gesetzt' || echo 'NICHT gesetzt')"
  if [[ -n "$CT_PASSWORD" ]]; then
    printf '  Root-PW   : %s (wird im Klartext angezeigt – danach ändern!)\n' "$CT_PASSWORD"
  fi
  printf '  Update    : bash -c "$(wget --no-cache --no-cookies -qLO - %s)" -- --update --id %s\n' "$RAW_URL" "$CTID"
  printf '  Status    : bash -c "$(wget --no-cache --no-cookies -qLO - %s)" -- --status --id %s\n' "$RAW_URL" "$CTID"
  printf '  Entfernen : bash -c "$(wget --no-cache --no-cookies -qLO - %s)" -- --uninstall --id %s --yes\n' "$RAW_URL" "$CTID"
  printf '  Konsole   : pct enter %s\n' "$CTID"
  printf '\n'
  if [[ -z "$MAXMIND_LICENSE_KEY" ]]; then
    printf '%sHinweis:%s Ohne MaxMind GeoLite2 bleibt GeoMetrikks im Degraded-Modus und nimmt keine Requests auf.\n' "$YW" "$CL"
    printf '  Key kostenlos: https://www.maxmind.com/en/geolite2/signup\n'
    printf '  Nachtragen  : bash -c "$(wget --no-cache --no-cookies -qLO - %s)" -- --update --id %s \\\n' "$RAW_URL" "$CTID"
    printf '                  --maxmind-user <ACCOUNT-ID> --maxmind-key <LICENSE-KEY> --carto-key <CARTO-KEY>\n'
  fi
  if [[ -z "$LOG_DIR" && -z "$LOKI_URL" ]]; then
    printf '%sHinweis:%s Noch keine Logquelle angebunden – %s im CT ist leer.\n' "$YW" "$CL" "$LOG_MOUNT_DIR"
    printf '  Host-Logverzeichnis read-only einbinden (z. B. nginx):\n'
    printf '    pct set %s -mp0 /var/log/nginx,mp=%s,ro=1,backup=0 && pct reboot %s\n' "$CTID" "$LOG_MOUNT_DIR" "$CTID"
    printf '  oder Loki in /opt/geometrikks/.env setzen und --update fahren.\n'
  fi
}

# ── Update ──────────────────────────────────────────────────────────────────
resolve_existing_ctid() {
  [[ -n "$CTID" ]] && return 0
  local id
  id=$(find_ct_by_hostname)
  if [[ -n "$id" ]]; then
    CTID="$id"
    msg_info "Container ${CTID} (${APP_SLUG}) automatisch gefunden"
    return 0
  fi
  if (( NON_INTERACTIVE )); then
    die "Kein Container für '${APP_SLUG}' gefunden – --id <CTID> setzen."
  fi
  local input=""
  printf 'Container-ID der bestehenden Installation: '
  read -r input || true
  [[ -n "$input" ]] || die "Keine Container-ID angegeben."
  CTID="$input"
}

reconfigure_log_mount_if_needed() {
  [[ -n "$OPT_LOG_DIR" ]] || return 0
  local cur_mp cur_path
  cur_mp=$(pct config "$CTID" 2>/dev/null | LC_ALL=C awk -F': ' '/^mp0:/ { print $2; exit }')
  cur_path="${cur_mp%%,*}"
  if [[ "$OPT_LOG_DIR" == "$cur_path" ]]; then
    return 0
  fi
  local hay
  hay=$(readlink -f "$cur_path" 2>/dev/null || printf '%s' "$cur_path")
  if [[ "$hay" == "$OPT_LOG_DIR" ]]; then
    return 0
  fi
  msg_info "Ändere Log-Bind-Mount: ${cur_path:-<keins>} → ${OPT_LOG_DIR}"
  if container_running; then
    pct stop "$CTID" --timeout 60
  fi
  if [[ -n "$cur_mp" ]]; then
    pct set "$CTID" --delete mp0 >/dev/null
  fi
  pct set "$CTID" -mp0 "${OPT_LOG_DIR},mp=${LOG_MOUNT_DIR},ro=1,backup=0" >/dev/null
  pct start "$CTID"
  wait_for_container
}

update_script() {
  CURRENT_STAGE="Update"
  ct_exists "$CTID" || die "Container ${CTID} existiert nicht."
  if ! container_running; then
    msg_info "Starte gestoppten Container ${CTID}"
    pct start "$CTID"
  fi
  wait_for_container

  local env_raw
  env_raw=$(pct exec "$CTID" -- cat "$APP_DIR/.env" 2>/dev/null || true)
  [[ -n "$env_raw" ]] || die "Keine GeoMetrikks-Installation in CT ${CTID} (${APP_DIR}/.env fehlt)."
  ENV_CONTENT="$env_raw"
  local current_ver
  current_ver=$(env_get GEOMETRIKKS_IMAGE_TAG)
  [[ -n "$current_ver" ]] || current_ver="unbekannt"

  local new_ver
  new_ver=$(resolve_target_version)
  [[ -n "$new_ver" ]] || new_ver="$FALLBACK_VERSION"
  msg_info "Version: ${current_ver} → ${new_ver}"

  mkdir -p "$TMP_DIR"
  local compose_tmp="$TMP_DIR/docker-compose.yml"
  if ! fetch_compose "$new_ver" "$compose_tmp"; then
    die "Upstream-Compose (${COMPOSE_URL}) konnte nicht geladen/gepatcht werden – Dateien unverändert."
  fi

  env_set GEOMETRIKKS_INSTALLER_VERSION "$INSTALLER_VERSION"
  env_set GEOMETRIKKS_IMAGE_TAG "$new_ver"
  apply_env_options
  ADMIN_USER=$(env_get APP_ADMIN_USER); [[ -n "$ADMIN_USER" ]] || ADMIN_USER="admin"
  ADMIN_PASSWORD=$(env_get APP_ADMIN_PASSWORD)
  TARGET_VERSION="$new_ver"

  reconfigure_log_mount_if_needed

  local new_env_hash old_data_hash
  old_data_hash=$(printf '%s\n' "$ENV_CONTENT" | grep -vE '^(GEOMETRIKKS_IMAGE_TAG|GEOMETRIKKS_INSTALLER_VERSION)=' | sha256sum | cut -d' ' -f1)

  # Backup der alten Dateien
  pct exec "$CTID" -- cp -p "$APP_DIR/docker-compose.yml" "$APP_DIR/docker-compose.yml.bak" 2>/dev/null || true
  pct exec "$CTID" -- cp -p "$APP_DIR/.env" "$APP_DIR/.env.bak" 2>/dev/null || true

  pct exec "$CTID" -- mkdir -p "$APP_DIR"
  pct exec "$CTID" -- tee "$APP_DIR/docker-compose.yml" < "$compose_tmp" >/dev/null
  write_ct_file "$APP_DIR/.env" <<< "$ENV_CONTENT"
  pct exec "$CTID" -- chmod 600 "$APP_DIR/.env"

  new_env_hash=$(printf '%s\n' "$ENV_CONTENT" | grep -vE '^(GEOMETRIKKS_IMAGE_TAG|GEOMETRIKKS_INSTALLER_VERSION)=' | sha256sum | cut -d' ' -f1)
  if [[ "$new_env_hash" == "$old_data_hash" ]]; then
    msg_ok "Konfiguration/Daten unverändert erhalten"
  else
    msg_warn "Konfiguration wurde durch übergebene Optionen angepasst (Daten/Volumes unberührt)."
  fi

  compose_pull_inner
  setup_systemd_inner
  verify
  TARGET_VERSION="$new_ver"
  summary
  msg_ok "Update abgeschlossen."
}

# ── Status ──────────────────────────────────────────────────────────────────
status_script() {
  CURRENT_STAGE="Status"
  resolve_existing_ctid
  ct_exists "$CTID" || die "Container ${CTID} existiert nicht."
  local state="stopped" svc="inactive" code="000" ver="unbekannt" mm="nein" carto="nein" logs="?"
  local ip="" env_raw="" mp
  container_running && state="running"
  if [[ "$state" == "running" ]]; then
    pct exec "$CTID" -- systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null && svc="active" || true
    ip=$(get_ct_ip "$CTID")
    if [[ -n "$ip" ]]; then
      code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "http://${ip}:${APP_PORT}${HEALTH_PATH}" 2>/dev/null || true)
      [[ -n "$code" ]] || code="000"
    fi
    env_raw=$(pct exec "$CTID" -- cat "$APP_DIR/.env" 2>/dev/null || true)
    if [[ -n "$env_raw" ]]; then
      ENV_CONTENT="$env_raw"
      ver=$(env_get GEOMETRIKKS_IMAGE_TAG); [[ -n "$ver" ]] || ver="unbekannt"
      [[ -n "$(env_get MAXMINDDB_LICENSE_KEY)" ]] && mm="ja"
      [[ -n "$(env_get MAP_CARTO_API_KEY)" ]] && carto="ja"
    fi
  fi
  mp=$(pct config "$CTID" 2>/dev/null | LC_ALL=C awk -F': ' '/^mp0:/ { print $2; exit }')
  if [[ -n "$(env_get LOKI_URL)" ]]; then logs="Loki: $(env_get LOKI_URL)"
  elif [[ -n "$mp" ]]; then logs="Bind-Mount: ${mp%%,*}"
  else logs="lokal (${LOG_MOUNT_DIR} im CT)"; fi

  printf '  Container : %s (%s)\n' "$CTID" "$APP_SLUG"
  printf '  Zustand   : %s\n' "$state"
  printf '  Service   : %s (%s)\n' "$svc" "$SERVICE_NAME"
  printf '  IP        : %s\n' "${ip:-<keine>}"
  printf '  HTTP      : %s → http://%s:%s%s\n' "$code" "${ip:-<ip>}" "$APP_PORT" "$HEALTH_PATH"
  printf '  Version   : %s\n' "$ver"
  printf '  MaxMind   : %s | CARTO: %s\n' "$mm" "$carto"
  printf '  Logquelle : %s\n' "$logs"
  [[ "$state" == "running" && "$svc" == "active" && "$code" == "200" ]] || exit 1
}

# ── Uninstall ───────────────────────────────────────────────────────────────
uninstall_script() {
  CURRENT_STAGE="Uninstall"
  resolve_existing_ctid
  ct_exists "$CTID" || die "Container ${CTID} existiert nicht."
  if (( ! ASSUME_YES )); then
    if (( NON_INTERACTIVE )); then
      die "Uninstall im non-interactive Modus benötigt --yes."
    fi
    local answer=""
    printf 'Container %s (%s) inkl. Datenbank-Volumes wirklich löschen? [j/N]: ' "$CTID" "$APP_NAME"
    read -r answer || true
    [[ "$answer" =~ ^[jJyY]$ ]] || { msg_info "Abgebrochen."; exit 0; }
  fi
  if container_running; then
    pct stop "$CTID" --timeout 60 || true
  fi
  pct destroy "$CTID" --purge
  msg_ok "Container ${CTID} (${APP_NAME}) entfernt."
}

# ── Interaktion ─────────────────────────────────────────────────────────────
ask() { # <Prompt> <Default> <Zielvariable>
  local prompt=$1 default=$2 __var=$3 answer=""
  if (( NON_INTERACTIVE )); then
    printf -v "$__var" '%s' "$default"
    return
  fi
  if [[ -n "$default" ]]; then
    read -erp "${prompt} [${default}]: " answer || true
  else
    read -erp "${prompt}: " answer || true
  fi
  printf -v "$__var" '%s' "${answer:-$default}"
}
ask_yes_no() { # <Prompt> <Default y|n>
  local prompt=$1 default=${2:-n} answer=""
  if (( NON_INTERACTIVE )); then
    [[ "$default" == "y" ]]
    return
  fi
  read -r -p "${prompt} [j/N]: " answer || true
  answer=${answer:-$default}
  [[ "$answer" =~ ^[jJyY]$ ]]
}

interactive_prompts() {
  (( NON_INTERACTIVE )) && return 0
  local input
  while true; do
    ask "Container-ID" "$CTID" input
    if ! validate_id_format "$input"; then continue; fi
    if ct_exists "$input" || qm_exists "$input"; then
      msg_err "ID $input ist bereits belegt."
      continue
    fi
    CTID="$input"
    break
  done
  ask "CPU-Kerne" "$CPU" CPU
  ask "RAM in MB" "$RAM" RAM
  ask "Disk in GB" "$DISK" DISK
  if ask_yes_no "Unprivileged Container (empfohlen)?" y; then UNPRIV=1; else UNPRIV=0; msg_warn "Privileged Container – mehr Host-Angriffsfläche."; fi
  ask "Statische IP (CIDR, leer = DHCP)" "$STATIC_IP" STATIC_IP
  if [[ -n "$STATIC_IP" ]]; then ask "Gateway" "$GATEWAY" GATEWAY; fi
  ask "Root-Passwort für den Container (leer = generieren)" "$CT_PASSWORD" CT_PASSWORD
  [[ -n "$CT_PASSWORD" ]] || CT_PASSWORD=$(gen_secret 18)
  ask "Admin-Passwort GeoMetrikks (leer = generieren)" "$ADMIN_PASSWORD" ADMIN_PASSWORD
  ask "Host-Verzeichnis mit Proxy-Access-Logs, leer = keins mounten" "$LOG_DIR" LOG_DIR
  ask "MaxMind Account-ID (optional)" "$MAXMIND_USER_ID" MAXMIND_USER_ID
  ask "MaxMind License-Key (optional)" "$MAXMIND_LICENSE_KEY" MAXMIND_LICENSE_KEY
  ask "CARTO API-Key (optional)" "$CARTO_API_KEY" CARTO_API_KEY
  # Validierung der interaktiv geänderten Werte über OPT_*-Variablen
  OPT_ID="$CTID"; OPT_CORES="$CPU"; OPT_MEMORY="$RAM"; OPT_DISK="$DISK"
  OPT_UNPRIV="$UNPRIV"; OPT_IP="$STATIC_IP"; OPT_GATEWAY="$GATEWAY"
  OPT_CT_PASSWORD="$CT_PASSWORD"; OPT_ADMIN_PASSWORD="$ADMIN_PASSWORD"
  OPT_LOG_DIR="$LOG_DIR"; OPT_MAXMIND_USER="$MAXMIND_USER_ID"; OPT_MAXMIND_KEY="$MAXMIND_LICENSE_KEY"
  OPT_CARTO_KEY="$CARTO_API_KEY"
  CTID=""
  apply_runtime_defaults
  validate_options install || exit 1
}

# ── Hauptablauf ─────────────────────────────────────────────────────────────
main() {
  parse_args "$@"
  require_root
  require_pve
  mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null || true
  exec > >(tee "$LOG_FILE") 2>&1
  if (( DEBUG )); then set -x; fi
  TMP_DIR=$(mktemp -d)
  trap cleanup EXIT
  trap 'on_error "$?" "$LINENO" "$BASH_COMMAND"' ERR
  apply_runtime_defaults
  msg_info "${APP_NAME}-Installer ${INSTALLER_VERSION} (Log: ${LOG_FILE})"

  case "$ACTION" in
    status)
      validate_options update || exit 1
      status_script
      exit 0
      ;;
    uninstall)
      validate_options update || exit 1
      uninstall_script
      exit 0
      ;;
    update)
      validate_options update || exit 1
      resolve_existing_ctid
      validate_id_format "$CTID" || exit 1
      update_script
      exit 0
      ;;
  esac

  # Installations-Pfad: bestehenden eigenen CT finden oder neue ID wählen
  if [[ -n "$CTID" ]]; then
    validate_id_format "$CTID" || exit 1
    if ct_exists "$CTID" || qm_exists "$CTID"; then
      if ct_exists "$CTID" && [[ "$(pct_hostname "$CTID")" == "$APP_SLUG" ]]; then
        : # eigener CT → unten behandelt
      else
        die "ID ${CTID} ist bereits belegt (CT/VM) – bitte andere --id wählen."
      fi
    fi
  else
    existing=$(find_ct_by_hostname)
    if [[ -n "$existing" ]]; then
      CTID="$existing"
      msg_info "Bestehende Installations-Container ${CTID} (${APP_SLUG}) gefunden"
    else
      CTID=$(next_free_id)
    fi
  fi

  if ct_exists "$CTID"; then
    if (( FORCE )); then
      if (( ! ASSUME_YES )) && (( ! NON_INTERACTIVE )); then
        ask_yes_no "Container ${CTID} inkl. Daten löschen und neu installieren?" n || { msg_info "Abgebrochen."; exit 0; }
      elif (( NON_INTERACTIVE && ! ASSUME_YES )); then
        die "--force im non-interactive Modus benötigt --yes."
      fi
      local forced_id="$CTID"
      pct stop "$CTID" --timeout 60 2>/dev/null || true
      pct destroy "$CTID" --purge
      msg_ok "Alter Container ${forced_id} entfernt – Neuinstallation folgt."
      CTID="$forced_id"
    else
      msg_warn "Container ${CTID} existiert bereits."
      if (( NON_INTERACTIVE )) || ask_yes_no "Update von ${APP_NAME} in ${CTID} durchführen?" y; then
        validate_options update || exit 1
        update_script
        exit 0
      fi
      msg_info "Kein Update gewünscht – beende."
      exit 0
    fi
  fi

  interactive_prompts
  validate_options install || exit 1
  CT_PASSWORD="${CT_PASSWORD:-$(gen_secret 18)}"
  ADMIN_PASSWORD="${ADMIN_PASSWORD:-$(gen_secret 20)}"
  DB_PASSWORD=$(gen_secret 28)
  TARGET_VERSION=$(resolve_target_version)
  [[ -n "$TARGET_VERSION" ]] || TARGET_VERSION="$FALLBACK_VERSION"
  msg_info "App-Version: ${TARGET_VERSION}"

  select_storage
  select_template
  create_container
  wait_for_container

  install_docker_inner

  msg_info "Schreibe Compose-Datei und .env nach ${APP_DIR}"
  local compose_tmp="$TMP_DIR/docker-compose.yml"
  fetch_compose "$TARGET_VERSION" "$compose_tmp" || die "Upstream-Compose (${COMPOSE_URL}) konnte nicht geladen/gepatcht werden."
  pct exec "$CTID" -- mkdir -p "$APP_DIR"
  pct exec "$CTID" -- tee "$APP_DIR/docker-compose.yml" < "$compose_tmp" >/dev/null
  build_fresh_env
  write_ct_file "$APP_DIR/.env" <<< "$ENV_CONTENT"
  pct exec "$CTID" -- chmod 600 "$APP_DIR/.env"

  compose_pull_inner
  if [[ -z "$LOG_DIR" ]]; then
    prepare_local_logdir_inner
  fi
  setup_systemd_inner
  verify
  summary
}

main "$@"
