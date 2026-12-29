#!/usr/bin/env bash
# =============================================================================
#  🌍 GeoMetrikks-Proxmox – Mock-Harness
#  Testet install/geometrikks.sh gegen eine gemockte Proxmox- und
#  Container-Umgebung (unshare -r, Fake-Binaries für Host + CT).
#  Usage: bash harness/run.sh [-v]   (Exit 0 = alle Cases grün)
# =============================================================================
set -u
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(dirname "$HERE")
SCRIPT="$ROOT/install/geometrikks.sh"
[[ -f "$SCRIPT" ]] || { echo "✘ Installer nicht gefunden: $SCRIPT"; exit 1; }
command -v unshare >/dev/null 2>&1 || { echo "✘ unshare fehlt (util-linux)"; exit 1; }

MK=$(mktemp -d /tmp/geometrikks-harness.XXXXXX)
KEEP="${HARNESS_KEEP:-0}"
cleanup() {
  if [[ "$KEEP" == "1" ]]; then echo "(Behalten: $MK)"; else rm -rf "$MK"; fi
}
trap cleanup EXIT

HS="$MK/state"
HOSTBIN="$MK/bin-host"
MOCKS="$MK/mocks-inner"
CASES="$MK/cases"
CT_IP="10.120.5.42"
VERBOSE="${HARNESS_VERBOSE:-0}"
mkdir -p "$HS/templates" "$HOSTBIN" "$MOCKS" "$CASES" "$MK/etc" "$MK/opt" \
         "$MK/var/log" "$MK/root" "$MK/tmp" "$MK/usr/bin" "$MK/usr/local/bin" \
         "$MK/etc/systemd/system" "$MK/hostlogs/nginx"

PASSED=0; FAILED=0; CUR_NAME=""; CUR_DIR=""; CASE_N=0
pass() { PASSED=$((PASSED + 1)); echo "  ✔ $CUR_NAME – $1"; }
fail() { FAILED=$((FAILED + 1)); echo "  ✘ $CUR_NAME – $1"; [[ -n "${2:-}" ]] && echo "      ↳ $2"; }
t()    { CASE_N=$((CASE_N + 1)); CUR_NAME="$1"; CUR_DIR="$CASES/case.$(printf %02d "$CASE_N")"; mkdir -p "$CUR_DIR"; }

assert_exit() {
  local want="$1" got="$2"
  if [[ "$got" == "$want" ]]; then pass "exit=$got (erwartet $want)"
  else fail "exit=$got, erwartet $want"; [[ "$VERBOSE" == "1" ]] && dump_case; fi
}
assert_nonzero() {
  local got="$1"
  if [[ "$got" != "0" ]]; then pass "exit=$got (≠0, erwartet)"
  else fail "exit=0, Fehler erwartet"; [[ "$VERBOSE" == "1" ]] && dump_case; fi
}
assert_out() {
  if /bin/grep -qF -- "$1" "$CUR_DIR/out.log" 2>/dev/null; then pass "Ausgabe enthält: $1"
  else fail "Ausgabe enthält NICHT: $1"; [[ "$VERBOSE" == "1" ]] && dump_case; fi
}
assert_no_out() {
  if /bin/grep -qF -- "$1" "$CUR_DIR/out.log" 2>/dev/null; then fail "Ausgabe enthält (sollte nicht): $1"
  else pass "Ausgabe enthält nicht: $1"; fi
}
assert_out_re() {
  if /bin/grep -qE -- "$1" "$CUR_DIR/out.log" 2>/dev/null; then pass "Ausgabe matcht: $1"
  else fail "Ausgabe matcht NICHT: $1"; [[ "$VERBOSE" == "1" ]] && dump_case; fi
}
assert_file() {
  if [[ -f "$1" ]]; then pass "Datei: ${1#"$MK"}"
  else fail "Datei fehlt: ${1#"$MK"}"; fi
}
assert_no_file() {
  if [[ ! -e "$1" ]]; then pass "Datei fehlt (korrekt): ${1#"$MK"}"
  else fail "Datei existiert (sollte nicht): ${1#"$MK"}"; fi
}
assert_fcontains() {
  if [[ -f "$1" ]] && /bin/grep -qF -- "$2" "$1"; then pass "$(basename "$1") enthält: $2"
  else fail "$(basename "$1") enthält NICHT: $2"; fi
}
assert_no_fcontains() {
  if [[ -f "$1" ]] && /bin/grep -qF -- "$2" "$1"; then fail "$(basename "$1") enthält (sollte nicht): $2"
  else pass "$(basename "$1") enthält nicht (korrekt): $2"; fi
}
assert_calls() {
  local want="$1" needle="$2" got
  got=$(/bin/grep -cF -- "$needle" "$HS/calls.log" 2>/dev/null || true)
  if [[ "$got" -ge "$want" ]]; then pass "Calls ≥$want: $needle (ist $got)"
  else fail "Calls <$want: $needle (ist $got)"; fi
}
assert_no_calls() {
  local needle="$1" got
  got=$(/bin/grep -cF -- "$needle" "$HS/calls.log" 2>/dev/null || true)
  if [[ "$got" -eq 0 ]]; then pass "Calls 0: $needle"
  else fail "Calls >0 (unerwartet): $needle (ist $got)"; fi
}
dump_case() {
  echo "---- out.log ($CUR_NAME) ----"; tail -n 100 "$CUR_DIR/out.log" 2>/dev/null
  echo "---- calls.log ----"; tail -n 60 "$HS/calls.log" 2>/dev/null
}

# ── Fixtures ────────────────────────────────────────────────────────────────
cat > "$MK/fixture-compose.yml" <<'COMPOSE'
# GeoMetrikks — user-facing compose (Fixture des Upstream-Files)
services:
  timescale_db:
    image: timescale/timescaledb-ha:pg18
    restart: unless-stopped
    shm_size: 256mb
    command:
      - -c
      - timescaledb.max_background_workers=40
      - -c
      - max_parallel_workers=8
      - -c
      - max_worker_processes=51
    environment:
      POSTGRES_USER: geouser
      POSTGRES_PASSWORD: ${DB_PASSWORD:-geopass}
      POSTGRES_DB: geometrikks
    volumes:
      - timescale_data:/home/postgres/pgdata/data
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U geouser -d geometrikks"]
      interval: 5s
      timeout: 5s
      retries: 5

  app:
    image: ghcr.io/gilbn/geometrikks:latest
    restart: unless-stopped
    hostname: geometrikks
    environment:
      DB_HOST: timescale_db
      DB_PASSWORD: ${DB_PASSWORD:-geopass}
      PUID: ${PUID:-1000}
      PGID: ${PGID:-1000}
    ports:
      - "8000:8000"
    env_file:
      - .env
    volumes:
      - geoip_data:/app/data/geoip
      - ${ACCESS_LOG_DIR:-${NGINX_LOG_DIR:-/var/log/nginx}}:/var/log/access:ro
      - ./logs:/app/logs
    depends_on:
      timescale_db:
        condition: service_healthy
    stop_grace_period: 20s

volumes:
  timescale_data:
  geoip_data:
COMPOSE

# ── Host-Mocks ──────────────────────────────────────────────────────────────
cat > "$HOSTBIN/mock-sleep" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF

cat > "$HOSTBIN/mock-pvesh" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "pvesh $*" >> "$HS/calls.log"
if [[ "${1:-}" == "get" && "${2:-}" == "/cluster/nextid" ]]; then
  printf '"%s"\n' "$(cat "$HS/nextid" 2>/dev/null || echo 150)"
  exit 0
fi
exit 0
EOF

cat > "$HOSTBIN/mock-qm" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "qm $*" >> "$HS/calls.log"
case "${1:-}" in
  list) printf '      VMID NAME                 STATUS     MEM(MB)    BOOTDISK(GB) PID\n'; cat "$HS/qm_list" 2>/dev/null; exit 0 ;;
  status) if /bin/grep -qE "^[[:space:]]*${2:-}[[:space:]]" "$HS/qm_list" 2>/dev/null; then exit 0; else exit 2; fi ;;
  *) exit 0 ;;
esac
EOF

cat > "$HOSTBIN/mock-pvesm" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "pvesm $*" >> "$HS/calls.log"
cat "$HS/pvesm_rows"
EOF

cat > "$HOSTBIN/mock-pveam" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "pveam $*" >> "$HS/calls.log"
case "${1:-}" in
  update) exit 0 ;;
  available) cat "$HS/pveam_available"; exit 0 ;;
  list)
    for f in "$HS/templates"/*; do
      [[ -e "$f" ]] || continue
      printf 'local:vztmpl/%s  123.93MB\n' "$(basename "$f")"
    done
    exit 0 ;;
  download)
    [[ -f "$HS/download_fail" ]] && exit 1
    touch "$HS/templates/$(basename "${*: -1}")"
    exit 0 ;;
  *) exit 0 ;;
esac
EOF

cat > "$HOSTBIN/mock-dpkg" <<'EOF'
#!/usr/bin/env bash
set -u
if [[ "${1:-}" == "--print-architecture" ]]; then
  cat "$HARNESS_STATE/arch" 2>/dev/null || echo amd64
fi
exit 0
EOF

cat > "$HOSTBIN/mock-pct" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
MK="$(dirname "$HS")"
echo "pct $*" >> "$HS/calls.log"
cmd="${1:-}"; id="${2:-}"
shift || true; shift || true

case "$cmd" in
  list)
    printf 'VMID       Status     Lock Name\n'
    cat "$HS/ct_list" 2>/dev/null
    exit 0 ;;
  status)
    f="$HS/ct_${id}.status"
    [[ -f "$f" ]] || exit 2
    echo "status: $(cat "$f")"; exit 0 ;;
  config)
    [[ -f "$HS/ct_${id}.status" ]] || exit 2
    echo "hostname: $(cat "$HS/ct_${id}.hostname" 2>/dev/null || echo ct-$id)"
    echo "cores: $(cat "$HS/ct_${id}.cores" 2>/dev/null || echo 2)"
    echo "memory: $(cat "$HS/ct_${id}.memory" 2>/dev/null || echo 4096)"
    echo "swap: $(cat "$HS/ct_${id}.swap" 2>/dev/null || echo 2048)"
    echo "onboot: $(cat "$HS/ct_${id}.onboot" 2>/dev/null || echo 0)"
    echo "unprivileged: $(cat "$HS/ct_${id}.unpriv" 2>/dev/null || echo 1)"
    echo "features: $(cat "$HS/ct_${id}.features" 2>/dev/null || echo nesting=1,keyctl=1)"
    echo "rootfs: $(cat "$HS/ct_${id}.rootfs" 2>/dev/null || echo local-lvm:vm-$id-disk-0,size=16G)"
    echo "description: $(cat "$HS/ct_${id}.description" 2>/dev/null || echo geometrikks)"
    if [[ -f "$HS/ct_${id}.mp0" ]]; then echo "mp0: $(cat "$HS/ct_${id}.mp0")"; fi
    exit 0 ;;
  set)
    prev=""
    for a in "$@"; do
      case "$a" in
        --onboot) prev="onboot" ;;
        -mp0|--mp0) prev="mp0" ;;
        --delete) prev="delete" ;;
        --memory) prev="memory" ;;
        --cores) prev="cores" ;;
        *)
          case "$prev" in
            onboot) echo "$a" > "$HS/ct_${id}.onboot" ;;
            mp0) echo "$a" > "$HS/ct_${id}.mp0" ;;
            delete) [[ "$a" == "mp0" ]] && rm -f "$HS/ct_${id}.mp0" ;;
            memory) echo "$a" > "$HS/ct_${id}.memory" ;;
            cores) echo "$a" > "$HS/ct_${id}.cores" ;;
          esac
          prev=""
          ;;
      esac
    done
    exit 0 ;;
  create)
    if [[ -f "$HS/create_fail" ]]; then echo "mock: pct create fehlgeschlagen" >&2; exit 255; fi
    tmpl="$1"; shift
    tmpl_base="${tmpl##*/}"
    if [[ ! -f "$HS/templates/$tmpl_base" ]]; then
      echo "mock: Template $tmpl nicht vorhanden" >&2; exit 2
    fi
    hostname="ct-$id"; rootfs="local-lvm:vm-$id-disk-0,size=16G"; cores=2; memory=4096
    swap=2048; net0=""; unpriv=1; features=""; desc=""; startflag=0
    prev=""
    for a in "$@"; do
      case "$prev" in
        --hostname) hostname="$a" ;;
        --cores) cores="$a" ;;
        --memory) memory="$a" ;;
        --swap) swap="$a" ;;
        --rootfs) st="${a%%:*}"; sz="${a##*:}"; rootfs="${st}:vm-${id}-disk-0,size=${sz}G" ;;
        --net0) net0="$a" ;;
        --unprivileged) unpriv="$a" ;;
        --features) features="$a" ;;
        --description) desc="$a" ;;
        --start) startflag="$a" ;;
      esac
      prev="$a"
    done
    { echo "TEMPLATE=$tmpl"; printf 'ARGS=%s\n' "$*"; } > "$HS/ct_${id}.create"
    echo "$hostname" > "$HS/ct_${id}.hostname"
    echo "$cores" > "$HS/ct_${id}.cores"
    echo "$memory" > "$HS/ct_${id}.memory"
    echo "$swap" > "$HS/ct_${id}.swap"
    echo "$rootfs" > "$HS/ct_${id}.rootfs"
    echo "$net0" > "$HS/ct_${id}.net0"
    echo "$unpriv" > "$HS/ct_${id}.unpriv"
    echo "$features" > "$HS/ct_${id}.features"
    echo "$desc" > "$HS/ct_${id}.description"
    echo "0" > "$HS/ct_${id}.onboot"
    if [[ "$startflag" == "1" ]]; then
      echo "running" > "$HS/ct_${id}.status"
      echo "$id running $hostname" >> "$HS/ct_list"
    else
      echo "stopped" > "$HS/ct_${id}.status"
      echo "$id stopped $hostname" >> "$HS/ct_list"
    fi
    if [[ "$net0" =~ ip=([0-9.]+)/([0-9]+) ]]; then
      echo "${BASH_REMATCH[1]}" > "$HS/ct_ip"
    fi
    c=$(cat "$HS/create_count" 2>/dev/null || echo 0); echo $((c + 1)) > "$HS/create_count"
    exit 0 ;;
  start)
    [[ -f "$HS/ct_${id}.status" ]] || { echo "mock: CT $id unbekannt" >&2; exit 2; }
    echo "running" > "$HS/ct_${id}.status"
    /bin/sed -i "s|^$id .*|$id running $(cat "$HS/ct_${id}.hostname" 2>/dev/null || echo ct-$id)|" "$HS/ct_list"
    exit 0 ;;
  stop)
    [[ -f "$HS/ct_${id}.status" ]] || { echo "mock: CT $id unbekannt" >&2; exit 2; }
    echo "stopped" > "$HS/ct_${id}.status"
    /bin/sed -i "s|^$id .*|$id stopped $(cat "$HS/ct_${id}.hostname" 2>/dev/null || echo ct-$id)|" "$HS/ct_list"
    exit 0 ;;
  destroy)
    /bin/sed -i "/^$id /d" "$HS/ct_list"
    rm -f "$HS/ct_${id}".status "$HS/ct_${id}".create "$HS/ct_${id}".hostname \
          "$HS/ct_${id}".onboot "$HS/ct_${id}".cores "$HS/ct_${id}".memory \
          "$HS/ct_${id}".swap "$HS/ct_${id}".rootfs "$HS/ct_${id}".net0 \
          "$HS/ct_${id}".unpriv "$HS/ct_${id}".features "$HS/ct_${id}".description \
          "$HS/ct_${id}".mp0
    exit 0 ;;
  exec)
    [[ "${1:-}" == "--" ]] && shift
    if [[ ! -f "$HS/ct_${id}.status" || "$(cat "$HS/ct_${id}.status" 2>/dev/null)" != "running" ]]; then
      echo "mock: CT $id läuft nicht" >&2
      echo "pct exec $id (ABGELEHNT – CT gestoppt)" >> "$HS/calls.log"
      exit 255
    fi
    if [[ -f "$HS/exec_fail" ]]; then echo "mock: exec erzwingt Fehler" >&2; exit 255; fi
    rewrite_path() {
      local a="$1"
      case "$a" in "$MK"/*|"$MK") printf '%s' "$a"; return ;; esac
      a="${a//\/tmp\//$MK/tmp/}"
      a="${a//\/opt\/geometrikks/$MK/opt/geometrikks}"
      a="${a//\/etc\//$MK/etc/}"
      a="${a//\/var\/log\//$MK/var/log/}"
      a="${a//\/root\//$MK/root/}"
      a="${a//\/usr\/local\//$MK/usr/local/}"
      a="${a//\/usr\/bin\//$MK/usr/bin/}"
      printf '%s' "$a"
    }
    newargs=()
    for a in "$@"; do newargs+=("$(rewrite_path "$a")"); done
    exec env -i PATH="$MK/mocks-inner:$MK/usr/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" \
        HARNESS_STATE="$HS" MKROOT="$MK" HOME=/root TERM=dumb LANG=C.UTF-8 "${newargs[@]}"
    ;;
  *) exit 0 ;;
esac
EOF

cat > "$HOSTBIN/mock-curl" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
MK="$(dirname "$HS")"
orig="$*"
url=""; outfile=""; writefmt=""; data=""
while (( $# > 0 )); do
  case "$1" in
    -o|--output) outfile="${2:-}"; shift 2 ;;
    -w|--write-out) writefmt="${2:-}"; shift 2 ;;
    --max-time|-m|--connect-timeout|--retry|--retry-delay|-H|--header|-X|--request)
      shift 2 ;;
    --data-binary|--data|--data-raw|-d) data="${2:-}"; shift 2 ;;
    -*) shift ;;
    *) url="$1"; shift ;;
  esac
done
echo "curl $orig" >> "$HS/calls.log" 2>/dev/null || true
emit_body() {
  if [[ -n "$outfile" ]]; then
    [[ "$outfile" != "/dev/null" ]] && printf '%s' "$1" > "$outfile"
  else
    printf '%s' "$1"
  fi
}
emit_code() { if [[ "$writefmt" == *http_code* ]]; then printf '%s' "$1"; fi; }

case "$url" in
  https://api.github.com/repos/GilbN/geometrikks/releases/latest)
    if [[ -f "$HS/release_fail" ]]; then emit_code 000; exit 22; fi
    tag=$(cat "$HS/latest_tag" 2>/dev/null || echo 0.29.1)
    emit_body "{\"tag_name\":\"v${tag}\"}"
    emit_code 200
    exit 0 ;;
  https://raw.githubusercontent.com/GilbN/geometrikks/main/docker-compose.yml)
    if [[ -f "$HS/compose_fail" ]]; then emit_code 000; exit 22; fi
    if [[ -n "$outfile" && "$outfile" != "/dev/null" ]]; then
      cp "$MK/fixture-compose.yml" "$outfile"
    else
      cat "$MK/fixture-compose.yml"
    fi
    emit_code 200
    exit 0 ;;
esac
if [[ "$url" =~ ^http://10\.120\.[0-9]+\.[0-9]+:8000/health$ ]]; then
  if [[ -f "$HS/health_fail" || ! -f "$HS/stack_running" ]]; then emit_code 000; exit 7; fi
  emit_body '{"status":"ok"}'; emit_code 200; exit 0
fi
if [[ "$url" =~ ^http://10\.120\.[0-9]+\.[0-9]+:8000/api/v1/auth/login$ ]]; then
  if [[ -f "$HS/login_fail" ]]; then emit_code 401; exit 0; fi
  if [[ ! -f "$HS/stack_running" ]]; then emit_code 000; exit 7; fi
  case "$data" in *'"password":"'*) ;; *) emit_code 401; exit 0 ;; esac
  emit_body '{"mode":"session"}'; emit_code 200; exit 0
fi
echo "curl mock: unerwartete URL: ${url:-<leer>}" >&2
exit 22
EOF

# ── Inner-Container-Mocks ───────────────────────────────────────────────────
cat > "$MOCKS/sleep" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
cat > "$MOCKS/apt-get" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
MK="$(dirname "$HS")"
echo "apt-get $*" >> "$HS/calls.log"
while [[ "${1:-}" == "-o" || "${1:-}" == "-q" ]]; do
  if [[ "$1" == "-o" ]]; then shift 2; else shift; fi
done
if [[ "${1:-}" == "update" ]]; then
  [[ -f "$HS/apt_fail" ]] && exit 100
  exit 0
fi
if [[ "${1:-}" == "install" ]]; then
  for a in "$@"; do
    case "$a" in
      docker-ce|docker-ce-cli|containerd.io|docker-buildx-plugin|docker-compose-plugin)
        echo "$a" >> "$HS/installed_pkgs"
        ln -sf "$MK/mock-docker" "$MK/mocks-inner/docker"
        ln -sf "$MK/mock-docker" "$MK/usr/bin/docker"
        ;;
    esac
  done
  exit 0
fi
exit 0
EOF
cat > "$MOCKS/dpkg" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
if [[ "${1:-}" == "--print-architecture" ]]; then
  echo amd64
  exit 0
fi
if [[ "${1:-}" == "-s" ]]; then
  /bin/grep -qx -- "${2:-}" "$HS/installed_pkgs" 2>/dev/null && exit 0
  exit 1
fi
exit 0
EOF
cat > "$MOCKS/curl" <<'EOF'
#!/usr/bin/env bash
set -u
outfile=""; url=""
while (( $# > 0 )); do
  case "$1" in
    -o|--output) outfile="${2:-}"; shift 2 ;;
    --retry|--retry-delay|--max-time|-m|-H|--header) shift 2 ;;
    -*) shift ;;
    *) url="$1"; shift ;;
  esac
done
case "$url" in
  https://download.docker.com/linux/debian/gpg)
    body="-----BEGIN PGP PUBLIC KEY BLOCK-----
MOCK
-----END PGP PUBLIC KEY BLOCK-----"
    if [[ -n "$outfile" ]]; then printf '%s\n' "$body" > "$outfile"; else printf '%s\n' "$body"; fi
    exit 0 ;;
esac
echo "inner-curl mock: unerwartete URL: ${url:-<leer>}" >&2
exit 22
EOF
cat > "$MOCKS/timedatectl" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
cat > "$MOCKS/journalctl" <<'EOF'
#!/usr/bin/env bash
echo "-- mock journalctl --"
exit 0
EOF
cat > "$MOCKS/ip" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
ipaddr=$(cat "$HS/ct_ip" 2>/dev/null || echo 10.120.5.42)
if [[ "${1:-}" == "-4" ]]; then
  echo "2: eth0    inet ${ipaddr}/24 brd 10.120.5.255 scope global eth0"
  exit 0
fi
echo "1: lo: <LOOPBACK,UP> inet 127.0.0.1/8"
echo "2: eth0: <BROADCAST,MULTICAST,UP> inet ${ipaddr}/24"
exit 0
EOF
cat > "$MOCKS/hostname" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
if [[ "${1:-}" == "-I" ]]; then cat "$HS/ct_ip" 2>/dev/null || echo 10.120.5.42; else echo geometrikks; fi
exit 0
EOF
cat > "$MOCKS/systemctl" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "systemctl $*" >> "$HS/calls.log"
sub="${1:-}"; shift || true
quiet=0; svc=""
for a in "$@"; do
  case "$a" in
    --quiet|-q|--now|--no-pager|-l) [[ "$a" == "--quiet" || "$a" == "-q" ]] && quiet=1 ;;
    -*) ;;
    *) [[ -z "$svc" ]] && svc="$a" ;;
  esac
done
svc="${svc%.service}"
start_unit() {
  [[ -n "$svc" ]] || return 0
  if [[ "$svc" == "geometrikks" ]]; then
    if [[ -f "$HS/systemctl_fail" ]]; then echo "mock: systemctl start geometrikks fehlgeschlagen" >&2; return 1; fi
    touch "$HS/stack_running"
  fi
  touch "$HS/svc_${svc}.active"
}
stop_unit() {
  [[ -n "$svc" ]] || return 0
  rm -f "$HS/svc_${svc}.active"
  if [[ "$svc" == "geometrikks" ]]; then rm -f "$HS/stack_running"; fi
}
case "$sub" in
  daemon-reload) exit 0 ;;
  enable) echo "$svc" >> "$HS/enabled_units"; exit 0 ;;
  start) start_unit; exit $? ;;
  stop) stop_unit; exit 0 ;;
  restart) stop_unit; start_unit; echo "restart $svc" >> "$HS/restarts.log"; exit $? ;;
  is-active)
    if [[ -f "$HS/svc_${svc}.active" ]]; then (( quiet )) || echo "active"; exit 0; fi
    (( quiet )) || echo "inactive"; exit 3 ;;
  is-enabled) exit 0 ;;
  status) echo "mock: ${svc:-unknown} active (mock)"; exit 0 ;;
  *) exit 0 ;;
esac
EOF
cat > "$MK/mock-docker" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "docker $*" >> "$HS/calls.log"
sub="${1:-}"
case "$sub" in
  --version|-v) echo "Docker version 28.5.1, build mock"; exit 0 ;;
  info) exit 0 ;;
  volume|network) exit 0 ;;
  compose)
    shift
    cwd="$PWD"
    while (( $# > 0 )); do
      case "$1" in
        -f|--file|--env-file|--project-name|-p) shift 2 ;;
        --project-directory) cwd="${2:-$PWD}"; shift 2 ;;
        -*) shift ;;
        *) break ;;
      esac
    done
    csub="${1:-}"; shift || true
    case "$csub" in
      version) echo "Docker Compose version v2.40.3"; exit 0 ;;
      config)
        [[ -f "$HS/compose_config_fail" ]] && { echo "mock: compose config fehlgeschlagen" >&2; exit 15; }
        [[ -f "$cwd/docker-compose.yml" ]] || { echo "docker-compose.yml fehlt" >&2; exit 15; }
        [[ -f "$cwd/.env" ]] || { echo ".env fehlt" >&2; exit 15; }
        /bin/grep -q 'ghcr.io/gilbn/geometrikks:' "$cwd/docker-compose.yml" || exit 15
        /bin/grep -q 'timescale/timescaledb-ha:' "$cwd/docker-compose.yml" || exit 15
        exit 0 ;;
      pull)
        if [[ -f "$HS/pull_fail" ]]; then
          if [[ "$(cat "$HS/pull_fail")" == "once" ]]; then rm -f "$HS/pull_fail"; fi
          echo "mock: docker compose pull fehlgeschlagen" >&2
          exit 1
        fi
        /bin/grep -E '^[[:space:]]*image:' "$cwd/docker-compose.yml" > "$HS/images_pulled"
        echo "pulled $(cat "$HS/images_pulled" | tr '\n' ' ')"
        exit 0 ;;
      up)
        [[ -f "$HS/up_fail" ]] && { echo "mock: compose up fehlgeschlagen" >&2; exit 1; }
        touch "$HS/stack_running"
        echo "up $cwd" >> "$HS/stack_up.log"
        exit 0 ;;
      down) rm -f "$HS/stack_running"; exit 0 ;;
      ps)
        if [[ "$*" == *"--services"* ]]; then
          if [[ -f "$HS/stack_running" ]]; then printf 'app\ntimescale_db\n'; fi
        else
          echo "NAME                    STATUS"
          if [[ -f "$HS/stack_running" ]]; then
            echo "geometrikks-app-1       running"
            echo "geometrikks-timescale_db-1 running"
          fi
        fi
        exit 0 ;;
      logs) echo "mock compose logs (app/timescale_db)"; exit 0 ;;
      exec) exit 0 ;;
      *) exit 0 ;;
    esac ;;
  *) exit 0 ;;
esac
EOF
chmod +x "$HOSTBIN"/mock-* "$MOCKS"/* "$MK/mock-docker"
ln -sf "$HOSTBIN/mock-curl"  "$HOSTBIN/curl"
ln -sf "$HOSTBIN/mock-pct"   "$HOSTBIN/pct"
ln -sf "$HOSTBIN/mock-qm"    "$HOSTBIN/qm"
ln -sf "$HOSTBIN/mock-pvesh" "$HOSTBIN/pvesh"
ln -sf "$HOSTBIN/mock-pveam" "$HOSTBIN/pveam"
ln -sf "$HOSTBIN/mock-pvesm" "$HOSTBIN/pvesm"
ln -sf "$HOSTBIN/mock-dpkg"  "$HOSTBIN/dpkg"
ln -sf "$HOSTBIN/mock-sleep" "$HOSTBIN/sleep"

# ── State-Reset ─────────────────────────────────────────────────────────────
reset_state() {
  rm -rf "$HS" "${MK:?}/opt" "${MK:?}/etc/systemd/system" "${MK:?}/var/log" "${MK:?}/root" \
         "${MK:?}/tmp" "${MK:?}/usr/bin" "${MK:?}/usr/local"
  mkdir -p "$HS/templates" "$MK/opt" "$MK/etc/systemd/system" "$MK/var/log" \
           "$MK/root" "$MK/tmp" "$MK/usr/bin" "$MK/usr/local/bin" "$MK/hostlogs/nginx"
  rm -f "$MOCKS/docker"
  echo "$CT_IP" > "$HS/ct_ip"
  echo "150" > "$HS/nextid"
  echo "0.29.1" > "$HS/latest_tag"
  echo "amd64" > "$HS/arch"
  : > "$HS/ct_list"
  : > "$HS/qm_list"
  : > "$HS/calls.log"
  : > "$HS/installed_pkgs"
  touch "$HS/templates/debian-13-standard_13.6-1_amd64.tar.zst"
  touch "$HS/templates/debian-12-standard_12.12-1_amd64.tar.zst"
  cat > "$MK/etc/os-release" <<'OSR'
ID=debian
VERSION_CODENAME=trixie
OSR
  cat > "$HS/pvesm_rows" <<'ROWS'
Name             Type     Status     Total (KiB)      Used (KiB) Available (KiB)        %
local             dir     active        71126168        47526168        23600000   66.80%
local-lvm     lvmthin     active       165195776        20000000       145195776   12.11%
ROWS
  cat > "$HS/pveam_available" <<'AVAIL'
system          debian-13-standard_13.6-1_amd64.tar.zst
system          debian-13-standard_13.6-1_arm64.tar.zst
system          debian-12-standard_12.12-1_amd64.tar.zst
AVAIL
}

run_installer() {
  ( unshare -r env -i PATH="$HOSTBIN:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" \
      HARNESS_STATE="$HS" HOME=/root TERM=dumb LANG=C.UTF-8 \
      GEOMETRIKKS_LOG_FILE="$CUR_DIR/installer.log" \
      bash "$SCRIPT" "$@" < /dev/null > "$CUR_DIR/out.log" 2>&1 )
  local ec=$?
  /bin/sleep 0.15   # tee-Prozess des Installers auslaufen lassen (Log-Race)
  echo "$ec"
}
run_installer_env() {
  local envs="$1"; shift
  local -a ev=()
  read -r -a ev <<< "$envs"
  ( unshare -r env -i PATH="$HOSTBIN:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" \
      HARNESS_STATE="$HS" HOME=/root TERM=dumb LANG=C.UTF-8 \
      GEOMETRIKKS_LOG_FILE="$CUR_DIR/installer.log" "${ev[@]}" \
      bash "$SCRIPT" "$@" < /dev/null > "$CUR_DIR/out.log" 2>&1 )
  local ec=$?
  /bin/sleep 0.15
  echo "$ec"
}
run_installer_bash_c() {
  ( unshare -r env -i PATH="$HOSTBIN:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" \
      HARNESS_STATE="$HS" HOME=/root TERM=dumb LANG=C.UTF-8 \
      GEOMETRIKKS_LOG_FILE="$CUR_DIR/installer.log" \
      bash -c "$(cat "$SCRIPT")" "$@" < /dev/null > "$CUR_DIR/out.log" 2>&1 )
  local ec=$?
  /bin/sleep 0.15
  echo "$ec"
}

ENV_MOCK="$MK/opt/geometrikks/.env"
COMPOSE_MOCK="$MK/opt/geometrikks/docker-compose.yml"
UNIT_MOCK="$MK/etc/systemd/system/geometrikks.service"

exec > >(tee "$MK/harness.log") 2>&1
echo "════════════════════════════════════════════════════════════"
echo " 🌍 GeoMetrikks-Proxmox Harness – $(date +%H:%M:%S)"
echo "════════════════════════════════════════════════════════════"

# ════════════════ A. Argumente & Validierung ════════════════
t "--help"
reset_state
ec=$(run_installer --help); assert_exit 0 "$ec"
assert_out "--update"; assert_out "--log-dir"; assert_out "--maxmind-user"; assert_out "--non-interactive"; assert_out "--loki-url"

t "unbekannte Option"
reset_state
ec=$(run_installer --bogus); assert_exit 1 "$ec"; assert_out "Unbekannte Option"

t "--id ungültig / belegt (CT)"
reset_state
ec=$(run_installer --id abc --non-interactive); assert_exit 1 "$ec"; assert_out "Ungültige Container-ID"
reset_state
ec=$(run_installer --id 50 --non-interactive); assert_exit 1 "$ec"; assert_out "Ungültige Container-ID"
reset_state
echo "150 stopped admidio" >> "$HS/ct_list"; echo "stopped" > "$HS/ct_150.status"; echo "admidio" > "$HS/ct_150.hostname"
ec=$(run_installer --id 150 --non-interactive); assert_exit 1 "$ec"; assert_out "bereits belegt"

t "--id belegt (VM)"
reset_state
echo "150 VerkaufBareInstanz stopped 4096 32.00 0" >> "$HS/qm_list"
ec=$(run_installer --id 150 --non-interactive); assert_exit 1 "$ec"; assert_out "bereits belegt"

t "--cores / --memory / --disk ungültig"
reset_state
ec=$(run_installer --cores abc --non-interactive); assert_exit 1 "$ec"; assert_out "Ungültige CPU-Anzahl"
reset_state
ec=$(run_installer --memory 256 --non-interactive); assert_exit 1 "$ec"; assert_out "Ungültige RAM-Größe"
reset_state
ec=$(run_installer --disk 2 --non-interactive); assert_exit 1 "$ec"; assert_out "Ungültige Disk-Größe"

t "--ip / --gateway ungültig"
reset_state
ec=$(run_installer --ip 10.0.0.5 --non-interactive); assert_exit 1 "$ec"; assert_out "Ungültige statische IP"
reset_state
ec=$(run_installer --gateway 10.0.0.1 --non-interactive); assert_exit 1 "$ec"; assert_out "braucht --ip"
reset_state
ec=$(run_installer --ip 10.0.0.5/24 --gateway nope --non-interactive); assert_exit 1 "$ec"; assert_out "Ungültiges Gateway"

t "--version / --log-path / --log-dir / --loki / --maxmind ungültig"
reset_state
ec=$(run_installer --version 'bad/tag' --non-interactive); assert_exit 1 "$ec"; assert_out "Ungültige App-Version"
reset_state
ec=$(run_installer --log-path /tmp/x.log --non-interactive); assert_exit 1 "$ec"; assert_out "muss unter /var/log/access"
reset_state
ec=$(run_installer --log-dir /does/not/exist --non-interactive); assert_exit 1 "$ec"; assert_out "existiert auf dem Host nicht"
reset_state
ec=$(run_installer --loki-url http://loki:3100 --non-interactive); assert_exit 1 "$ec"; assert_out "zusammen angeben"
reset_state
ec=$(run_installer --maxmind-user abc --non-interactive); assert_exit 1 "$ec"; assert_out "numerisch"

t "--debug zeigt bash-Trace"
reset_state
ec=$(run_installer --debug --disk 2 --non-interactive); assert_exit 1 "$ec"
assert_out_re '^\+ msg_err'

# ════════════════ B. Frische Installation (Defaults) ════════════════
t "Standard-Installation (non-interactive, Defaults)"
reset_state
ec=$(run_installer --non-interactive --id 150); assert_exit 0 "$ec"
assert_out "erfolgreich installiert"
assert_out "http://10.120.5.42:8000/"
assert_out "CTID      : 150"
assert_out "Anmeldung : Benutzer admin / Passwort"
assert_out "2 vCPU, 4096 MB RAM, 16 GB Disk"
assert_out "local-lvm (Thin-Pool"
assert_out "-- --update --id 150"
assert_out "-- --status --id 150"
assert_out "-- --uninstall --id 150 --yes"
assert_out "Update    : bash -c"
assert_out "Hinweis:"; assert_out "Degraded-Modus"
assert_fcontains "$HS/ct_150.create" "--hostname geometrikks"
assert_fcontains "$HS/ct_150.create" "--unprivileged 1"
assert_fcontains "$HS/ct_150.create" "--features nesting=1,keyctl=1"
assert_fcontains "$HS/ct_150.create" "--rootfs local-lvm:16"
assert_fcontains "$HS/ct_150.create" "--memory 4096"
assert_fcontains "$HS/ct_150.create" "--cores 2"
assert_fcontains "$HS/ct_150.create" "--swap 2048"
assert_fcontains "$HS/ct_150.create" "--start 0"
assert_fcontains "$HS/ct_150.create" "debian-13-standard_13.6-1_amd64.tar.zst"
assert_fcontains "$HS/ct_150.create" "ip=dhcp"
if [[ "$(cat "$HS/ct_150.onboot" 2>/dev/null)" == "1" ]]; then pass "onboot=1 nach pct set"; else fail "onboot nicht 1"; fi
assert_no_file "$HS/ct_150.mp0"
assert_file "$ENV_MOCK"
assert_fcontains "$ENV_MOCK" "GEOMETRIKKS_IMAGE_TAG=0.29.1"
assert_fcontains "$ENV_MOCK" "APP_ADMIN_USER=admin"
assert_fcontains "$ENV_MOCK" "ACCESS_LOG_DIR=/var/log/access"
assert_fcontains "$ENV_MOCK" "LOGPARSER_LOG_PATHS=/var/log/access/access.log"
assert_fcontains "$ENV_MOCK" "LOGPARSER_SERVER_NAME=geometrikks"
assert_fcontains "$ENV_MOCK" "TZ=Europe/Berlin"
assert_fcontains "$ENV_MOCK" "PUID=1000"
assert_no_fcontains "$ENV_MOCK" "DB_PASSWORD=geopass"
if /bin/grep -qE '^APP_ADMIN_PASSWORD=.{16,}$' "$ENV_MOCK"; then pass "Admin-Passwort generiert"; else fail "Admin-Passwort fehlt/zu kurz"; fi
if /bin/grep -qE '^DB_PASSWORD=.{20,}$' "$ENV_MOCK"; then pass "DB-Passwort generiert"; else fail "DB-Passwort fehlt/zu kurz"; fi
if [[ "$(stat -c '%a' "$ENV_MOCK" 2>/dev/null)" == "600" ]]; then pass ".env Rechte 600"; else fail ".env Rechte nicht 600"; fi
assert_fcontains "$COMPOSE_MOCK" "image: ghcr.io/gilbn/geometrikks:0.29.1"
assert_fcontains "$COMPOSE_MOCK" "image: timescale/timescaledb-ha:pg18"
assert_fcontains "$COMPOSE_MOCK" "8000:8000"
assert_file "$UNIT_MOCK"
assert_fcontains "$UNIT_MOCK" "Type=oneshot"
assert_fcontains "$UNIT_MOCK" "RemainAfterExit=yes"
assert_fcontains "$UNIT_MOCK" "WorkingDirectory="
assert_fcontains "$UNIT_MOCK" "ExecStart="
assert_fcontains "$UNIT_MOCK" "docker compose up -d --remove-orphans"
assert_file "$MK/var/log/access/access.log"
assert_calls 1 "install -y -qq docker-ce"
assert_calls 1 "docker-ce"
assert_calls 1 "systemctl restart geometrikks"
assert_calls 1 "docker compose pull"
assert_file "$HS/stack_running"
if [[ "$(cat "$HS/ct_150.status" 2>/dev/null)" == "running" ]]; then pass "CT 150 running"; else fail "CT 150 nicht running"; fi

# ════════════════ C. Optionen (Keys, Mount, statisch, Version) ════════════════
t "Installation mit allen Optionen"
reset_state
ec=$(run_installer --non-interactive --id 151 --cores 4 --memory 3072 --disk 20 \
  --ip 10.120.5.43/24 --gateway 10.120.5.1 --ct-password rootpw123 \
  --admin-user boss --admin-password BossPw123 --server-name webserver1 \
  --log-dir "$MK/hostlogs/nginx" --log-path /var/log/access/nginx-access.log \
  --maxmind-user 123456 --maxmind-key LICKEY123 --carto-key CARTOSECRET --esri-key ESRIKEY \
  --version 0.29.0); assert_exit 0 "$ec"
assert_out "http://10.120.5.43:8000/"
assert_out "Benutzer boss / Passwort BossPw123"
assert_fcontains "$HS/ct_151.create" "--cores 4"
assert_fcontains "$HS/ct_151.create" "--memory 3072"
assert_fcontains "$HS/ct_151.create" "--rootfs local-lvm:20"
assert_fcontains "$HS/ct_151.create" "ip=10.120.5.43/24"
assert_fcontains "$HS/ct_151.create" "gw=10.120.5.1"
assert_fcontains "$HS/ct_151.mp0" "$MK/hostlogs/nginx,mp=/var/log/access,ro=1,backup=0"
assert_fcontains "$ENV_MOCK" "APP_ADMIN_USER=boss"
assert_fcontains "$ENV_MOCK" "APP_ADMIN_PASSWORD=BossPw123"
assert_fcontains "$ENV_MOCK" "LOGPARSER_SERVER_NAME=webserver1"
assert_fcontains "$ENV_MOCK" "LOGPARSER_LOG_PATHS=/var/log/access/nginx-access.log"
assert_fcontains "$ENV_MOCK" "MAXMINDDB_USER_ID=123456"
assert_fcontains "$ENV_MOCK" "MAXMINDDB_LICENSE_KEY=LICKEY123"
assert_fcontains "$ENV_MOCK" "MAP_CARTO_API_KEY=CARTOSECRET"
assert_fcontains "$ENV_MOCK" "MAP_ESRI_API_KEY=ESRIKEY"
assert_fcontains "$ENV_MOCK" "GEOMETRIKKS_IMAGE_TAG=0.29.0"
assert_fcontains "$COMPOSE_MOCK" "image: ghcr.io/gilbn/geometrikks:0.29.0"
assert_no_file "$MK/var/log/access/nginx-access.log"
assert_out "lädt GeoLite2 beim Start"
assert_out "Bind-Mount"

t "Loki-Modus"
reset_state
ec=$(run_installer --non-interactive --id 150 --loki-url http://loki:3100 --loki-queries '{job="nginx"}'); assert_exit 0 "$ec"
assert_fcontains "$ENV_MOCK" "LOKI_URL=http://loki:3100"
assert_fcontains "$ENV_MOCK" "LOKI_QUERIES={job=\"nginx\"}"
if /bin/grep -q '^#LOGPARSER_LOG_PATHS=' "$ENV_MOCK"; then pass "LOGPARSER_LOG_PATHS auskommentiert"; else fail "LOGPARSER_LOG_PATHS nicht auskommentiert"; fi
assert_out "Loki http://loki:3100"

# ════════════════ D. Storage & Template ════════════════
t "Storage: Thin-Pool fast voll → Fallback auf dir"
reset_state
cat > "$HS/pvesm_rows" <<'ROWS'
Name             Type     Status     Total (KiB)      Used (KiB) Available (KiB)        %
local             dir     active        71126168        46306168        24820000   65.10%
local-lvm     lvmthin     active       165195776       141400000        23795776   85.60%
ROWS
ec=$(run_installer --non-interactive --id 150); assert_exit 0 "$ec"
assert_out "Storage automatisch gewählt: local ("
assert_fcontains "$HS/ct_150.create" "--rootfs local:16"

t "Storage: alles zu voll → Abbruch vor pct create"
reset_state
cat > "$HS/pvesm_rows" <<'ROWS'
Name             Type     Status     Total (KiB)      Used (KiB) Available (KiB)        %
local             dir     active        71126168        68000000         3126168   95.60%
local-lvm     lvmthin     active       165195776       162000000         3195776   98.10%
ROWS
ec=$(run_installer --non-interactive --id 150); assert_exit 1 "$ec"
assert_out "Kein Storage hat genug freien Platz"
assert_no_file "$HS/ct_150.create"

t "Storage: explizit vorgegeben trotz Reserve-Verletzung"
reset_state
cat > "$HS/pvesm_rows" <<'ROWS'
Name             Type     Status     Total (KiB)      Used (KiB) Available (KiB)        %
local-lvm     lvmthin     active       165195776       141400000        23795776   85.60%
ROWS
ec=$(run_installer --non-interactive --id 150 --storage local-lvm --disk 12); assert_exit 0 "$ec"
assert_out "Reserve-Regel"
assert_fcontains "$HS/ct_150.create" "--rootfs local-lvm:12"

t "Storage: explizit zu groß / unbekannt"
reset_state
cat > "$HS/pvesm_rows" <<'ROWS'
Name             Type     Status     Total (KiB)      Used (KiB) Available (KiB)        %
local-lvm     lvmthin     active       165195776       141400000        23795776   85.60%
ROWS
ec=$(run_installer --non-interactive --id 150 --storage local-lvm --disk 30); assert_exit 1 "$ec"
assert_out "hat nur"
reset_state
ec=$(run_installer --non-interactive --id 150 --storage foo); assert_exit 1 "$ec"
assert_out "existiert nicht"

t "Storage: inaktive Storage wird übersprungen"
reset_state
cat > "$HS/pvesm_rows" <<'ROWS'
Name             Type     Status     Total (KiB)      Used (KiB) Available (KiB)        %
FujiBackUp         pbs   inactive               0                0                0    0.00%
local             dir     active        71126168        47526168        23600000   66.80%
ROWS
ec=$(run_installer --non-interactive --id 150); assert_exit 0 "$ec"
assert_out "Storage automatisch gewählt: local (22.5 GB frei)"

t "Storage: Bytes-Format (alte PVE-Version)"
reset_state
cat > "$HS/pvesm_rows" <<'ROWS'
Name             Type     Status            Total (B)         Used (B)    Available (B)        %
local             dir     active      76304646144      50000000000      26304646144   65.50%
ROWS
ec=$(run_installer --non-interactive --id 150); assert_exit 0 "$ec"
assert_out "Storage automatisch gewählt: local (24.5 GB frei)"

t "Template: nur arm64 → Fehler"
reset_state
cat > "$HS/pveam_available" <<'AVAIL'
system          debian-13-standard_13.6-1_arm64.tar.zst
AVAIL
ec=$(run_installer --non-interactive --id 150); assert_exit 1 "$ec"
assert_out "Kein Template"; assert_no_file "$HS/ct_150.create"

t "Template: Fallback Debian 12"
reset_state
cat > "$HS/pveam_available" <<'AVAIL'
system          debian-12-standard_12.12-1_amd64.tar.zst
AVAIL
ec=$(run_installer --non-interactive --id 150); assert_exit 0 "$ec"
assert_fcontains "$HS/ct_150.create" "debian-12-standard_12.12-1_amd64.tar.zst"

# ════════════════ E. One-Liner-Formen ════════════════
t "One-Liner mit --"
reset_state
ec=$(run_installer_bash_c -- --non-interactive --id 150); assert_exit 0 "$ec"

t "One-Liner ohne Trenner (\$0=--non-interactive)"
reset_state
ec=$(run_installer_bash_c --non-interactive --id 150); assert_exit 0 "$ec"

t "One-Liner mit überzähligen Anführungszeichen"
reset_state
ec=$(run_installer_bash_c -- --non-interactive --id 150 '"' "'"); assert_exit 0 "$ec"

t "Update über One-Liner"
ec=$(run_installer_bash_c -- --update --id 150); assert_exit 0 "$ec"
assert_out "Update abgeschlossen"

# ════════════════ F. Update ════════════════
t "Update: neue Version, Konfiguration bleibt erhalten"
reset_state
ec=$(run_installer --non-interactive --id 150); assert_exit 0 "$ec"
printf 'CUSTOM_SETTING=keepme\n' >> "$ENV_MOCK"
/bin/sed -i 's/^APP_ADMIN_PASSWORD=.*/APP_ADMIN_PASSWORD=KeepPW123/' "$ENV_MOCK"
dbpw_before=$(sed -n 's/^DB_PASSWORD=//p' "$ENV_MOCK")
echo "0.30.0" > "$HS/latest_tag"
ec=$(run_installer --non-interactive --update --id 150); assert_exit 0 "$ec"
assert_out "Version: 0.29.1 → 0.30.0"
assert_out "Update abgeschlossen"
assert_fcontains "$COMPOSE_MOCK" "image: ghcr.io/gilbn/geometrikks:0.30.0"
assert_fcontains "$ENV_MOCK" "GEOMETRIKKS_IMAGE_TAG=0.30.0"
assert_fcontains "$ENV_MOCK" "CUSTOM_SETTING=keepme"
assert_fcontains "$ENV_MOCK" "APP_ADMIN_PASSWORD=KeepPW123"
assert_fcontains "$ENV_MOCK" "DB_PASSWORD=$dbpw_before"
assert_file "$MK/opt/geometrikks/.env.bak"
assert_file "$MK/opt/geometrikks/docker-compose.yml.bak"
assert_file "$HS/stack_running"
assert_calls 1 "systemctl restart geometrikks"

t "Update mit Key-Optionen und neuem Admin-Passwort"
ec=$(run_installer --non-interactive --update --id 150 --maxmind-user 999 --maxmind-key NEWKEY \
  --carto-key NEWCARTO --admin-password NewPw123); assert_exit 0 "$ec"
assert_fcontains "$ENV_MOCK" "MAXMINDDB_USER_ID=999"
assert_fcontains "$ENV_MOCK" "MAXMINDDB_LICENSE_KEY=NEWKEY"
assert_fcontains "$ENV_MOCK" "MAP_CARTO_API_KEY=NEWCARTO"
assert_fcontains "$ENV_MOCK" "APP_ADMIN_PASSWORD=NewPw123"
assert_fcontains "$ENV_MOCK" "CUSTOM_SETTING=keepme"

t "Update mit gepinnter Version"
ec=$(run_installer --non-interactive --update --id 150 --version 0.29.1); assert_exit 0 "$ec"
assert_fcontains "$COMPOSE_MOCK" "image: ghcr.io/gilbn/geometrikks:0.29.1"

t "Update: Release-API nicht erreichbar → Fallback"
reset_state
echo "0.30.0" > "$HS/latest_tag"
ec=$(run_installer --non-interactive --id 150); assert_exit 0 "$ec"
echo "0.30.0" > "$HS/latest_tag"
touch "$HS/release_fail"
ec=$(run_installer --non-interactive --update --id 150); assert_exit 0 "$ec"
assert_out "Version: 0.30.0 → 0.29.1"
assert_fcontains "$COMPOSE_MOCK" "image: ghcr.io/gilbn/geometrikks:0.29.1"

t "Update: Compose nicht ladbar → Dateien unverändert"
reset_state
ec=$(run_installer --non-interactive --id 150); assert_exit 0 "$ec"
echo "0.30.0" > "$HS/latest_tag"
touch "$HS/compose_fail"
before_c=$(sha256sum "$COMPOSE_MOCK" | cut -d' ' -f1)
before_e=$(sha256sum "$ENV_MOCK" | cut -d' ' -f1)
ec=$(run_installer --non-interactive --update --id 150); assert_exit 1 "$ec"
assert_out "konnte nicht geladen/gepatcht"
if [[ "$(sha256sum "$COMPOSE_MOCK" | cut -d' ' -f1)" == "$before_c" ]]; then pass "Compose unverändert"; else fail "Compose verändert"; fi
if [[ "$(sha256sum "$ENV_MOCK" | cut -d' ' -f1)" == "$before_e" ]]; then pass ".env unverändert"; else fail ".env verändert"; fi

t "Update startet gestoppten CT"
reset_state
ec=$(run_installer --non-interactive --id 150); assert_exit 0 "$ec"
echo "stopped" > "$HS/ct_150.status"
rm -f "$HS/stack_running" "$HS/svc_geometrikks.active"
ec=$(run_installer --non-interactive --update --id 150); assert_exit 0 "$ec"
assert_out "Starte gestoppten Container"
if [[ "$(cat "$HS/ct_150.status")" == "running" ]]; then pass "CT wieder running"; else fail "CT nicht gestartet"; fi

t "Update: Log-Bind-Mount nachrüsten"
reset_state
ec=$(run_installer --non-interactive --id 150); assert_exit 0 "$ec"
ec=$(run_installer --non-interactive --update --id 150 --log-dir "$MK/hostlogs/nginx"); assert_exit 0 "$ec"
assert_out "Ändere Log-Bind-Mount"
assert_fcontains "$HS/ct_150.mp0" "$MK/hostlogs/nginx,mp=/var/log/access,ro=1,backup=0"
assert_file "$HS/stack_running"

t "Update: pull schlägt fehl → Fehlerkette"
reset_state
ec=$(run_installer --non-interactive --id 150); assert_exit 0 "$ec"
echo "always" > "$HS/pull_fail"
ec=$(run_installer --non-interactive --update --id 150); assert_exit 1 "$ec"
assert_out "docker compose pull fehlgeschlagen"
assert_out "Diagnose aus Container 150"
assert_calls 4 "docker compose pull"

t "Update: fehlender CT / fehlende Installation"
reset_state
ec=$(run_installer --non-interactive --update --id 999); assert_exit 1 "$ec"; assert_out "existiert nicht"
reset_state
echo "150 stopped fremdapp" >> "$HS/ct_list"; echo "stopped" > "$HS/ct_150.status"; echo "fremdapp" > "$HS/ct_150.hostname"
ec=$(run_installer --non-interactive --update --id 150); assert_exit 1 "$ec"; assert_out "Keine GeoMetrikks-Installation"

# ════════════════ G. Status ════════════════
t "Status: laufend, gesund"
reset_state
ec=$(run_installer --non-interactive --id 150); assert_exit 0 "$ec"
ec=$(run_installer --status --id 150); assert_exit 0 "$ec"
assert_out "Zustand   : running"
assert_out "Service   : active"
assert_out "HTTP      : 200"
assert_out "Version   : 0.29.1"
assert_out "MaxMind   : nein | CARTO: nein"
assert_out "Logquelle : lokal"

t "Status: Keys gesetzt"
reset_state
ec=$(run_installer --non-interactive --id 150 --maxmind-user 123 --maxmind-key KEY --carto-key C); assert_exit 0 "$ec"
ec=$(run_installer --status --id 150); assert_exit 0 "$ec"
assert_out "MaxMind   : ja | CARTO: ja"

t "Status: CT gestoppt → exit 1"
echo "stopped" > "$HS/ct_150.status"
ec=$(run_installer --status --id 150); assert_exit 1 "$ec"
assert_out "Zustand   : stopped"

t "Status: Health kaputt → exit 1"
reset_state
ec=$(run_installer --non-interactive --id 150); assert_exit 0 "$ec"
rm -f "$HS/stack_running"
ec=$(run_installer --status --id 150); assert_exit 1 "$ec"
assert_out "HTTP      : 000"

t "Status: automatisch per Hostname gefunden"
touch "$HS/stack_running"
ec=$(run_installer --status); assert_exit 0 "$ec"
assert_out "Container : 150"

t "Status: unbekannter CT"
ec=$(run_installer --status --id 999); assert_exit 1 "$ec"
assert_out "existiert nicht"

# ════════════════ H. Uninstall ════════════════
t "Uninstall: Schutz ohne --yes"
reset_state
ec=$(run_installer --non-interactive --id 150); assert_exit 0 "$ec"
ec=$(run_installer --uninstall --id 150 --non-interactive); assert_exit 1 "$ec"
assert_out "benötigt --yes"
assert_file "$HS/ct_150.status"

t "Uninstall mit --yes"
ec=$(run_installer --uninstall --id 150 --yes); assert_exit 0 "$ec"
assert_out "entfernt"
assert_no_file "$HS/ct_150.status"
assert_calls 1 "pct destroy 150 --purge"

t "Uninstall: unbekannter CT"
ec=$(run_installer --uninstall --id 150 --yes); assert_exit 1 "$ec"
assert_out "existiert nicht"

# ════════════════ I. Idempotenz & --force ════════════════
t "Erneuter Lauf auf bestehendem CT → Update"
reset_state
ec=$(run_installer --non-interactive --id 150); assert_exit 0 "$ec"
ec=$(run_installer --non-interactive --id 150); assert_exit 0 "$ec"
assert_out "existiert bereits"
assert_out "Update abgeschlossen"
if [[ "$(cat "$HS/create_count" 2>/dev/null)" == "1" ]]; then pass "kein zweites pct create"; else fail "pct create mehrfach"; fi

t "Installation ohne --id findet eigenen CT per Hostname"
ec=$(run_installer --non-interactive); assert_exit 0 "$ec"
assert_out "Bestehende Installations-Container 150"
if [[ "$(cat "$HS/create_count" 2>/dev/null)" == "1" ]]; then pass "kein zweites pct create"; else fail "pct create mehrfach"; fi

t "--force non-interactive ohne --yes → Fehler"
ec=$(run_installer --non-interactive --force --id 150); assert_exit 1 "$ec"
assert_out "benötigt --yes"

t "--force mit --yes → neu installieren"
ec=$(run_installer --non-interactive --force --yes --id 150); assert_exit 0 "$ec"
assert_out "entfernt – Neuinstallation folgt"
if [[ "$(cat "$HS/create_count" 2>/dev/null)" == "2" ]]; then pass "pct create erneut (count=2)"; else fail "create_count=$(cat "$HS/create_count" 2>/dev/null)"; fi
assert_file "$HS/ct_150.create"

t "nächste freie ID überspringt belegten CT"
reset_state
echo "130 running belegt" >> "$HS/ct_list"; echo "running" > "$HS/ct_130.status"; echo "belegt" > "$HS/ct_130.hostname"
echo "130" > "$HS/nextid"
ec=$(run_installer --non-interactive); assert_exit 0 "$ec"
assert_file "$HS/ct_131.create"
assert_out "CTID      : 131"

# ════════════════ J. Fehlerkette ════════════════
t "pct create schlägt fehl → vollständige Fehlerkette"
reset_state
touch "$HS/create_fail"
ec=$(run_installer --non-interactive --id 150); assert_nonzero "$ec"
assert_out "FEHLER"
assert_out "Phase     : Container-Erstellung"
assert_out "Befehl    :"
assert_out "CTID      : 150"
assert_out "Logzeilen"

t "docker compose config schlägt fehl → Diagnose"
reset_state
touch "$HS/compose_config_fail"
ec=$(run_installer --non-interactive --id 150); assert_exit 1 "$ec"
assert_out "docker compose config meldet Fehler"
assert_out "Diagnose aus Container 150"
assert_out "docker compose ps -a"

t "systemd-Start schlägt fehl → Diagnose"
reset_state
touch "$HS/systemctl_fail"
ec=$(run_installer --non-interactive --id 150); assert_exit 1 "$ec"
assert_out "Installation unvollständig"
assert_out "Health-Check antwortet nach 180 s nicht"

t "pull schlägt bei frischer Installation 3× fehl"
reset_state
echo "always" > "$HS/pull_fail"
ec=$(run_installer --non-interactive --id 150); assert_exit 1 "$ec"
assert_out "Versuch 3/3"
assert_calls 3 "docker compose pull"

t "pull: einmaliger Fehler → Retry klappt"
reset_state
echo "once" > "$HS/pull_fail"
ec=$(run_installer --non-interactive --id 150); assert_exit 0 "$ec"
assert_out "Versuch 1/3"
assert_calls 2 "docker compose pull"

t "Login-Check 401 → Fehler"
reset_state
touch "$HS/login_fail"
ec=$(run_installer --non-interactive --id 150); assert_exit 1 "$ec"
assert_out "Login-Check fehlgeschlagen"

t "Health-Check kaputt → Fehler"
reset_state
touch "$HS/health_fail"
ec=$(run_installer --non-interactive --id 150); assert_exit 1 "$ec"
assert_out "Health-Check antwortet nach 180 s nicht"

echo
echo "════════════════════════════════════════════════════════════"
if [[ "${FAILED:-0}" -gt 0 ]]; then
  echo "ERGEBNIS: FEHLGESCHLAGEN ($FAILED Fehler, $PASSED grün)"
  exit 1
fi
echo "ERGEBNIS: ALLE CASES GRÜN ($PASSED Assertions)"
exit 0
