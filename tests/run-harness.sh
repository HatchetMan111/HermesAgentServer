#!/bin/bash
# =============================================================================
# Mock-Harness für install/hermes-agent.sh
#
# Führt den Installer in einem User-Namespace (unshare -rm => EUID 0) mit
# gefälschten Proxmox-Befehlen (pct, pvesm, pveam, pvesh) aus. Auch gefälscht:
# alles, was im Container läuft (apt-get, systemctl, curl) und der
# upstream-Installer selbst (Fixture mit Mock-hermes-Binary, das gateway
# install / webapp password / webapp --host wie upstream nachstellt).
# Der echte Inner läuft dabei unverändert – nur seine Pfade zeigen per Env
# in den Mock-CT-Root; externer Netzverkehr findet nicht statt.
#
# Nutzung:
#   ./tests/run-harness.sh            # alle Cases
#   ./tests/run-harness.sh --keep     # Arbeitsverzeichnis behalten
# =============================================================================

set -Eeuo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
INSTALLER="$REPO/install/hermes-agent.sh"

KEEP=0
for a in "$@"; do [ "$a" = "--keep" ] && KEEP=1; done

WORK="$(mktemp -d /tmp/hermesagent-harness.XXXXXX)"
MOCKBIN="$WORK/bin"
MOCKROOT="$WORK/mockroot"
mkdir -p "$MOCKBIN" "$MOCKROOT"
: > "$MOCKROOT/cts"
: > "$WORK/calls.log"
: > "$WORK/extra.log"
: > "$WORK/installer.log"

CT_DB="$MOCKROOT/cts"
CALLS="$WORK/calls.log"
OUT="$WORK/installer.log"

pass=0; fail=0
green() { printf '  \033[32m✔ PASS\033[0m %s\n' "$*"; }
red()   { printf '  \033[31m✘ FAIL\033[0m %s\n' "$*"; }
title() { printf '\n\033[1m%s\033[0m\n' "$*"; }

check() { local d="$1"; shift; if "$@" >/dev/null 2>&1; then pass=$((pass+1)); green "$d"; else fail=$((fail+1)); red "$d"; fi; }

# ANSI entfernen, BEVOR gematcht wird (ok() druckt ✔ + Escape um den Text).
strip_ansi() { sed -r 's/\x1B\[[0-9;]*[mK]//g' "$1"; }

check_grep() {
  local d="$1" p="$2" f="${3:-$OUT}" plain
  plain="$(strip_ansi "$f" 2>/dev/null)"
  if printf '%s\n' "$plain" | grep -qF -- "$p"; then
    pass=$((pass+1)); green "$d"
  else fail=$((fail+1)); red "$d (Muster fehlt: $p)"; fi
}
check_grep_re() {
  local d="$1" p="$2" f="${3:-$OUT}" plain
  plain="$(strip_ansi "$f" 2>/dev/null)"
  if printf '%s\n' "$plain" | grep -qE -- "$p"; then
    pass=$((pass+1)); green "$d"
  else fail=$((fail+1)); red "$d (Regex fehlt: $p)"; fi
}
check_nogrep() {
  local d="$1" p="$2" f="${3:-$OUT}" plain
  plain="$(strip_ansi "$f" 2>/dev/null)"
  if printf '%s\n' "$plain" | grep -qF -- "$p"; then
    fail=$((fail+1)); red "$d (unerwünscht: $p)"
  else pass=$((pass+1)); green "$d"; fi
}

cleanup() {
  if [ "$KEEP" = "1" ]; then printf '\nArbeitsverzeichnis: %s\n' "$WORK"; else rm -rf "$WORK"; fi
}
trap cleanup EXIT

# -----------------------------------------------------------------------------
# Mocks
# -----------------------------------------------------------------------------
cat > "$MOCKBIN/mocklib.sh" <<'MOCKLIB'
CT_DB="${MOCKROOT}/cts"
: >> "$CT_DB"
ct_exists() { awk -v id="$1" '$1==id{f=1} END{exit !f}' "$CT_DB"; }
ct_status() { awk -v id="$1" '$1==id{print $2}' "$CT_DB"; }
ct_name()   { awk -v id="$1" '$1==id{print $3}' "$CT_DB"; }
ct_set_status() {
  local id="$1" st="$2" tmp="$CT_DB.tmp"
  awk -v id="$id" -v st="$st" '{ if ($1==id) $2=st; print }' "$CT_DB" > "$tmp" && mv "$tmp" "$CT_DB"
}
MOCKLIB

cat > "$MOCKROOT/upstream-install.sh" <<'FIXTURE'
#!/usr/bin/env bash
# Hermes Agent bootstrap (Fixture für den Harness – kreativ!)
# Legt das Mock-hermes-Binary + Minimal-Config an, wie der echte Installer.
set -eu
echo "upstream-install.sh $*" >> "${HOME:?}/.hermes/install-args.txt" 2>/dev/null || true
mkdir -p "${HOME}/.hermes/install-args.d" 2>/dev/null || true
if [ "${FAIL_UPSTREAM:-0}" = "1" ]; then
  echo "FIXTURE-FEHLER: simulierter upstream-Abbruch" >&2
  exit 3
fi
HH="${HOME}/.hermes"
mkdir -p "$HH/hermes-agent/.hermes/bin" "$HH/logs" "$HH/sessions" "$HH/memories"
[ -f "$HH/config.yaml" ] || printf 'model: {}\nchannels: {}\n' > "$HH/config.yaml"
[ -f "$HH/.env" ] || printf '# fixture env\n' > "$HH/.env"
cat > "$HH/hermes-agent/.hermes/bin/hermes" <<'HERMESMOCK'
#!/bin/bash
HH="${HERMES_HOME:-$HOME/.hermes}"
echo "hermes $*" >> "$HH/hermes-calls.log"
SD="${SYSTEMD_DIR:-/etc/systemd/system}"
case "${1:-}" in
  --version) echo "Hermes Agent v1.0.0 (mock)" ;;
  gateway)
    case "${2:-}" in
      install)
        mkdir -p "$SD"
        printf '[Unit]\nDescription=Hermes Agent Gateway (mock)\n[Service]\nExecStart=/bin/true\n[Install]\nWantedBy=multi-user.target\n' > "$SD/hermes-gateway.service"
        touch "$SD/hermes-gateway.service.enabled" "$SD/hermes-gateway.service.active"
        echo "gateway system service installed (mock)" ;;
      restart) touch "$SD/hermes-gateway.service.active"; echo "restarted (mock)" ;;
    esac ;;
  webapp)
    case "${2:-}" in
      password)
        user="admin"; prev=""
        for a in "$@"; do [ "$prev" = "--username" ] && user="$a"; prev="$a"; done
        read -r _pw || true
        printf 'basic_auth_set: true\nbasic_auth_user: %s\n' "$user" >> "$HH/config.yaml"
        echo "webapp password set for $user (mock)" ;;
      --host)
        port=9120; prev=""
        for a in "$@"; do [ "$prev" = "--port" ] && port="$a"; prev="$a"; done
        grep -v '^webapp:' "$HH/config.yaml" > "$HH/config.yaml.tmp" 2>/dev/null || true
        mv "$HH/config.yaml.tmp" "$HH/config.yaml"
        printf 'webapp:\n  enabled: true\n  host: 0.0.0.0\n  port: %s\n' "$port" >> "$HH/config.yaml"
        echo "Webapp serving (mock) on 0.0.0.0:$port" ;;
      --status) echo "Webapp serving (mock)" ;;
    esac ;;
  setup) echo "setup (mock)" ;;
esac
exit 0
HERMESMOCK
chmod +x "$HH/hermes-agent/.hermes/bin/hermes"
# install-args auch im (echten) Hermes-Home ablegen, falls HOME umgelenkt wurde
printf '%s\n' "$*" >> "$HH/install-args.txt"
exit 0
FIXTURE
chmod +x "$MOCKROOT/upstream-install.sh"

cat > "$MOCKBIN/pct" <<'MOCK'
#!/bin/bash
. "$(dirname "$0")/mocklib.sh"
echo "pct $*" >> "${MOCK_CALLS:-/dev/null}"
cmd="$1"; shift
case "$cmd" in
  list)
    printf 'VMID       Status     Name\n'
    awk '{printf "%-10s %-10s %s\n", $1, $2, $3}' "$CT_DB" ;;
  status)
    ct_exists "$1" || { echo "configuration error: CT $1 does not exist" >&2; exit 1; }
    echo "status: $(ct_status "$1")" ;;
  config)
    ct_exists "$1" || { echo "CT $1 does not exist" >&2; exit 1; }
    printf 'hostname: %s\nonboot: 1\ncores: 2\nmemory: 4096\n' "$(ct_name "$1")" ;;
  create)
    id="$1"; shift
    name="hermes-agent"; rootfs=""; tmpl="${1:-?}"
    prev=""
    for a in "$@"; do
      [ "$prev" = "--hostname" ] && name="$a"
      [ "$prev" = "--rootfs" ] && rootfs="$a"
      prev="$a"
    done
    echo "create-rootfs: $rootfs" >> "${MOCK_EXTRA:-/dev/null}"
    echo "create-template: $tmpl" >> "${MOCK_EXTRA:-/dev/null}"
    echo "create-hostname: $name" >> "${MOCK_EXTRA:-/dev/null}"
    if [ "${FAIL_CREATE_PARTIAL:-0}" = "1" ]; then
      echo "create failed midway (mock)" >&2
      echo "$id stopped $name" >> "$CT_DB"
      exit 1
    fi
    if [ "${FAIL_SPAWN:-0}" = "1" ]; then
      echo "sync_wait: Failed to spawn" >&2
      echo "$id stopped $name" >> "$CT_DB"
      exit 0
    fi
    echo "$id stopped $name" >> "$CT_DB" ;;
  start)
    ct_exists "$1" || exit 1
    if [ "${FAIL_SPAWN:-0}" = "1" ]; then
      echo "Job for CT $1 failed: sync_wait: Failed to spawn" >&2
      exit 1
    fi
    ct_set_status "$1" running ;;
  stop)
    ct_exists "$1" || exit 1
    ct_set_status "$1" stopped ;;
  set) exit 0 ;;
  destroy)
    awk -v id="$1" '$1!=id' "$CT_DB" > "$CT_DB.tmp" && mv "$CT_DB.tmp" "$CT_DB" ;;
  push)
    id="$1"; src="$2"; dst="$3"
    ct_exists "$id" || { echo "CT $id does not exist" >&2; exit 1; }
    mkdir -p "$MOCKROOT/ctroot$id$(dirname "$dst")"
    cp "$src" "$MOCKROOT/ctroot$id$dst"
    echo "push: $dst" >> "${MOCK_EXTRA:-/dev/null}" ;;
  exec)
    id="$1"; shift
    [ "${1:-}" = "--" ] && shift
    ct_exists "$id" || { echo "CT $id does not exist" >&2; exit 255; }
    [ "$(ct_status "$id")" = "running" ] || { echo "CT $id is not running" >&2; exit 255; }
    CTROOT="$MOCKROOT/ctroot$id"
    joined="$*"

    # Echter Inner-Lauf (gepushte Datei), Pfade in den Mock-Root umgelenkt.
    if printf '%s' "$joined" | grep -q "setup-inner\.sh"; then
      for a in "$@"; do
        case "$a" in
          bash) break ;;
          [A-Za-z_]*=*) [ "${a#*=}" != "" ] && export "$a" ;;
        esac
      done
      mkdir -p "$CTROOT/root" "$CTROOT/etc/systemd/system" "$CTROOT/etc/dhcp/dhclient-enter-hooks.d" \
               "$CTROOT/var/log" "$CTROOT/tmp"
      export HOME="$CTROOT/root"
      export HERMES_HOME_DIR="$CTROOT/root/.hermes"
      export SYSTEMD_DIR="$CTROOT/etc/systemd/system"
      export RESOLV_CONF="$CTROOT/etc/resolv.conf"
      export DHCLIENT_HOOK_DIR="$CTROOT/etc/dhcp/dhclient-enter-hooks.d"
      export AUTH_FILE="$CTROOT/root/hermesagent-auth.txt"
      export INSTALL_SCRIPT="$CTROOT/tmp/hermes-install.sh"
      [ "${FAIL_INNER:-0}" = "1" ] && { echo "[FEHLER] simulierter Inner-Fehler"; exit 1; }
      set -o pipefail
      bash "$CTROOT/root/setup-inner.sh" 2>&1 | tee "$CTROOT/var/log/hermesagent-inner.log"
      exit "${PIPESTATUS[0]}"
    fi

    case "$joined" in
      *"cat > /root/hermesagent-auth.txt"*)
        mkdir -p "$CTROOT/root"; cat > "$CTROOT/root/hermesagent-auth.txt"; chmod 600 "$CTROOT/root/hermesagent-auth.txt"; exit 0 ;;
      *"cat /root/hermesagent-auth.txt"*)
        cat "$CTROOT/root/hermesagent-auth.txt" 2>/dev/null || exit 1 ;;
      *"hostname -I"*)
        [ "${MOCK_NO_IP:-0}" = "1" ] && exit 0
        echo "${MOCK_CT_IP:-10.10.10.50} " ;;
      *"getent hosts"*)
        if [ "${DNS_FAIL:-0}" = "1" ] && [ ! -f "$MOCKROOT/dns-ok" ]; then exit 2; fi
        echo "140.82.121.4 github.com"; exit 0 ;;
      *"dhclient-enter-hooks"*) mkdir -p "$CTROOT/etc/dhcp/dhclient-enter-hooks.d"; exit 0 ;;
      *"> /etc/resolv.conf"*)
        touch "$MOCKROOT/dns-ok"; printf 'nameserver 1.1.1.1\n' > "$CTROOT/etc/resolv.conf"; exit 0 ;;
      *"systemctl is-active"*)
        if [ -f "$CTROOT/etc/systemd/system/hermes-gateway.service.active" ]; then echo active; exit 0; else echo inactive; exit 3; fi ;;
      *"systemctl is-enabled"*)
        if [ -f "$CTROOT/etc/systemd/system/hermes-gateway.service.enabled" ]; then echo enabled; exit 0; else echo disabled; exit 1; fi ;;
      *"bin/hermes --version"*) echo "Hermes Agent v1.0.0 (mock)" ;;
      *"test -s /root/.hermes/auth.json"*)
        [ "${MOCK_AUTH_DONE:-0}" = "1" ] && exit 0 || exit 1 ;;
      *"/api/status"*)
        if [ "${MOCK_WEBAPP_DOWN:-0}" = "1" ]; then
          printf '%s' "$joined" | grep -q '%{http_code}' && printf '000'
          exit 7
        fi
        if printf '%s' "$joined" | grep -q '%{http_code}'; then printf '%s' "200"; else printf '{"auth_required":true}'; fi ;;
      *"journalctl"*) echo "(mock journal hermes-gateway)" ;;
      *"tail -n"*) echo "(mock log tail)" ;;
      *"/webapp --status"*) echo "Webapp serving (mock)" ;;
      *) exit 0 ;;
    esac ;;
  *) exit 0 ;;
esac
MOCK
chmod +x "$MOCKBIN/pct"

cat > "$MOCKBIN/pvesm" <<'MOCK'
#!/bin/bash
echo "pvesm $*" >> "${MOCK_CALLS:-/dev/null}"
[ "$1" = "status" ] || exit 0
[ "${PVESM_EMPTY:-0}" = "1" ] && exit 0
cat <<'TABLE'
Name             Type     Status           Total            Used       Available        %
local             dir      active        96.00 GiB        44.00 GiB        48.00 GiB   45.83%
local-lvm     lvmthin      active       157.00 GiB         1.00 GiB       156.00 GiB    0.64%
backup-nfs         nfs   inactive             0 B              0 B              0 B    0.00%
TABLE
MOCK
chmod +x "$MOCKBIN/pvesm"

cat > "$MOCKBIN/pveam" <<'MOCK'
#!/bin/bash
echo "pveam $*" >> "${MOCK_CALLS:-/dev/null}"
case "$1" in
  list)
    echo "local:vztmpl/debian-12-standard_12.7-1_amd64.tar.zst"
    echo "local:vztmpl/debian-12-standard_12.7-1_arm64.tar.zst"
    [ "${TEMPLATE_13:-0}" = "1" ] && echo "local:vztmpl/debian-13-standard_13.2-1_amd64.tar.zst"
    ;;
  available)
    echo "debian-12-standard_12.7-1_amd64.tar.zst"
    echo "debian-13-standard_13.2-1_amd64.tar.zst"
    echo "debian-13-standard_13.2-1_arm64.tar.zst" ;;
  update) exit 0 ;;
  download) echo "download: $3" >> "${MOCK_EXTRA:-/dev/null}"; exit 0 ;;
esac
MOCK
chmod +x "$MOCKBIN/pveam"

cat > "$MOCKBIN/pvesh" <<'MOCK'
#!/bin/bash
echo "pvesh $*" >> "${MOCK_CALLS:-/dev/null}"
[ "$*" = "get /cluster/nextid" ] && { echo "${MOCK_NEXTID:-301}"; exit 0; }
exit 1
MOCK
chmod +x "$MOCKBIN/pvesh"

cat > "$MOCKBIN/apt-get" <<'MOCK'
#!/bin/bash
echo "apt-get $*" >> "${MOCK_CALLS:-/dev/null}"
[ "${FAIL_APT:-0}" = "1" ] && { echo "E: Unable to locate package (mock)" >&2; exit 100; }
exit 0
MOCK
chmod +x "$MOCKBIN/apt-get"

cat > "$MOCKBIN/systemctl" <<'MOCK'
#!/bin/bash
echo "systemctl $*" >> "${MOCK_CALLS:-/dev/null}"
SD="${SYSTEMD_DIR:-/etc/systemd/system}"
case "$*" in
  *"is-active"*"hermes-gateway"*)
    if [ -f "$SD/hermes-gateway.service.active" ]; then echo active; exit 0; else echo inactive; exit 3; fi ;;
  *"is-enabled"*"hermes-gateway"*)
    if [ -f "$SD/hermes-gateway.service.enabled" ]; then echo enabled; exit 0; else echo disabled; exit 1; fi ;;
  *"enable"*"hermes-gateway"*) touch "$SD/hermes-gateway.service.enabled" ;;
  *"restart"*"hermes-gateway"*) touch "$SD/hermes-gateway.service.active" ;;
esac
exit 0
MOCK
chmod +x "$MOCKBIN/systemctl"

cat > "$MOCKBIN/curl" <<'MOCK'
#!/bin/bash
echo "curl $*" >> "${MOCK_CALLS:-/dev/null}"
url=""; out=""; wfmt=0; prev=""
for a in "$@"; do
  case "$a" in http://*|https://*) url="$a" ;; esac
  [ "$a" = '%{http_code}' ] && wfmt=1
  [ "$prev" = "-o" ] && out="$a"
  prev="$a"
done
case "$url" in
  *"hermesagent.com/install.sh"*)
    [ "${FAIL_DOWNLOAD:-0}" = "1" ] && exit 22
    if [ -n "$out" ] && [ "$out" != "/dev/null" ]; then cp "$MOCKROOT/upstream-install.sh" "$out"; fi
    exit 0 ;;
  *"/api/status"*)
    if [ "${MOCK_WEBAPP_DOWN:-0}" = "1" ]; then [ "$wfmt" = "1" ] && printf '000'; exit 7; fi
    if [ "$wfmt" = "1" ]; then printf '%s' "200"; else printf '{"auth_required":true}'; fi
    exit 0 ;;
esac
if [ "$wfmt" = "1" ]; then printf '%s' "200"; exit 0; fi
if [ -n "$out" ] && [ "$out" != "/dev/null" ]; then printf 'mock-content\n' > "$out"; fi
exit 0
MOCK
chmod +x "$MOCKBIN/curl"

# -----------------------------------------------------------------------------
# Runner
# -----------------------------------------------------------------------------
LEVERS="FAIL_SPAWN FAIL_CREATE_PARTIAL FAIL_UPSTREAM FAIL_APT FAIL_DOWNLOAD FAIL_INNER DNS_FAIL MOCK_WEBAPP_DOWN MOCK_NEXTID MOCK_CT_IP MOCK_NO_IP TEMPLATE_13 PVESM_EMPTY MOCK_AUTH_DONE"

reset_state() {
  rm -rf "$MOCKROOT"/ctroot* "$MOCKROOT/dns-ok" 2>/dev/null || true
  : > "$CT_DB"; : > "$CALLS"; : > "$OUT"; : > "$WORK/extra.log"
  local v
  for v in $LEVERS; do unset "$v" || true; done
  # Inner-Selbsttest-Retries im Harness kurz halten (Produktiv-Default: 15).
  export HERMES_WEBAPP_TRIES=3
}

CASE_NO=0
run_installer() {
  CASE_NO=$((CASE_NO+1))
  local wrapper="$WORK/run-one.sh" lever_lines="" _v _val
  for _v in $LEVERS; do
    _val="${!_v:-}"
    [ -n "$_val" ] && lever_lines+="export ${_v}='${_val}'"$'\n'
  done
  cat > "$wrapper" <<WRAPPER
#!/bin/bash
set -Eeuo pipefail
export PATH="$MOCKBIN:\$PATH"
export MOCKROOT="$MOCKROOT" MOCK_CALLS="$CALLS" MOCK_EXTRA="$WORK/extra.log"
export HERMES_WEBAPP_TRIES="${HERMES_WEBAPP_TRIES:-3}"
$lever_lines
cd "$MOCKROOT"
bash "$INSTALLER" "\$@"
WRAPPER
  chmod +x "$wrapper"
  set +e
  # setsid: kein Controlling-TTY -> Rückfragen (ask_yes_no via /dev/tty) fallen
  # deterministisch auf "keine Eingabe" statt am echten Terminal zu hängen.
  setsid -w unshare -rm "$wrapper" "$@" > "$OUT" 2>&1 < /dev/null
  local rc=$?
  set -e
  echo "$rc" > "$WORK/rc"
  if [ "$KEEP" = "1" ]; then cp "$OUT" "$WORK/case-$CASE_NO.log" 2>/dev/null || true; fi
  return 0
}
rc_of() { cat "$WORK/rc" 2>/dev/null || echo 99; }

seed_ct() {
  # seed_ct <id> <status> <hostname> <web-password>
  local id="$1" st="$2" hn="$3" pw="$4"
  echo "$id $st $hn" >> "$CT_DB"
  local r="$MOCKROOT/ctroot$id"
  mkdir -p "$r/root/.hermes" "$r/etc/systemd/system"
  printf 'WEB_USER=admin\nWEB_PASSWORD=%s\nPORT=9120\n' "$pw" > "$r/root/hermesagent-auth.txt"
  chmod 600 "$r/root/hermesagent-auth.txt"
  touch "$r/etc/systemd/system/hermes-gateway.service.active" "$r/etc/systemd/system/hermes-gateway.service.enabled"
  printf 'model: {}\nwebapp:\n  enabled: true\n  host: 0.0.0.0\n  port: 9120\n' > "$r/root/.hermes/config.yaml"
}

printf '\033[1mHermesAgentServer Harness\033[0m  (%s)\n' "$(date '+%H:%M:%S')"

# -----------------------------------------------------------------------------
title "Case 0: Syntax + ShellCheck"
check "bash -n Installer" bash -n "$INSTALLER"
awk '/INNEREOF/{f=!f; next} f' "$INSTALLER" > "$WORK/inner-extracted.sh"
check "bash -n Inner (extrahiert)" bash -n "$WORK/inner-extracted.sh"
if command -v shellcheck >/dev/null 2>&1; then
  check "shellcheck Installer" shellcheck -S warning "$INSTALLER"
  check "shellcheck Inner" shellcheck -S warning "$WORK/inner-extracted.sh"
else
  green "shellcheck übersprungen (nicht installiert)"
fi

title "Case 0b: --help + unbekannte Option (ohne root)"
set +e
bash "$INSTALLER" --help > "$WORK/help.out" 2>&1; hrc=$?
bash "$INSTALLER" --bogus > "$WORK/bogus.out" 2>&1; brc=$?
set -e
check "--help Exit 0" test "$hrc" = "0"
check_grep "--help zeigt --web-password" "--web-password" "$WORK/help.out"
check "unbekannte Option Exit != 0" test "$brc" != "0"
check_grep "unbekannte Option gemeldet" "Unbekannte Option: --bogus" "$WORK/bogus.out"

# -----------------------------------------------------------------------------
title "Case 1: Neu-Installation (Happy Path, --yes)"
reset_state
export MOCK_NEXTID=301 TEMPLATE_13=1
run_installer --yes
check "Exit-Code 0" test "$(rc_of)" = "0"
check_grep "Thin-Pool automatisch gewählt" "Storage: local-lvm (LVM-Thin-Pool"
check_grep "debian-13-amd64-Template gewählt" "Template: debian-13-standard_13.2-1_amd64.tar.zst"
check_nogrep "kein arm64-Rootfs" "arm64.tar.zst"
check_grep "Container erstellt" "Container 301 erstellt"
check_grep "IP ermittelt" "CT-IP: 10.10.10.50"
check_grep "Gateway läuft" "Service hermes-gateway.service läuft"
check_grep "Auth-Gate aktiv" "Login-Gate aktiv"
check_grep "LAN-Erreichbarkeit" "Erreichbar im LAN: http://10.10.10.50:9120"
check_grep "URL in Summary" "http://10.10.10.50:9120"
check_grep_re "Passwort in Summary (hex16)" "Passwort:.*[0-9a-f]{32}"
check_grep "Root-PW in Summary" "Root-PW CT:"
check "rootfs local-lvm:24" grep -qF "create-rootfs: local-lvm:24" "$WORK/extra.log"
check "Template aus local:vztmpl amd64" grep -qF "create-template: local:vztmpl/debian-13-standard_13.2-1_amd64.tar.zst" "$WORK/extra.log"
check "CT läuft in DB" grep -q "^301 running hermes-agent" "$CT_DB"
check "systemd-Unit im Mock-CT" test -f "$MOCKROOT/ctroot301/etc/systemd/system/hermes-gateway.service"
check "Unit enabled" test -f "$MOCKROOT/ctroot301/etc/systemd/system/hermes-gateway.service.enabled"
check "Webapp-Block in config.yaml" grep -q "enabled: true" "$MOCKROOT/ctroot301/root/.hermes/config.yaml"
check "Webapp-Port 9120 in config.yaml" grep -q "port: 9120" "$MOCKROOT/ctroot301/root/.hermes/config.yaml"
check "Basic-Auth gesetzt" grep -q "basic_auth_set: true" "$MOCKROOT/ctroot301/root/.hermes/config.yaml"
check "gateway install --system aufgerufen" grep -qF "hermes gateway install --system --run-as-user root" "$MOCKROOT/ctroot301/root/.hermes/hermes-calls.log"
check "webapp password aufgerufen" grep -qF "webapp password --username admin --password-stdin" "$MOCKROOT/ctroot301/root/.hermes/hermes-calls.log"
check "webapp --host 0.0.0.0 aufgerufen" grep -qF "webapp --host 0.0.0.0 --port 9120 --no-open" "$MOCKROOT/ctroot301/root/.hermes/hermes-calls.log"
check "upstream mit --channel stable" grep -qF -- "--channel stable" "$MOCKROOT/ctroot301/root/.hermes/install-args.txt"
check "Auth-Datei 0600" test "$(stat -c %a "$MOCKROOT/ctroot301/root/hermesagent-auth.txt")" = "600"

# -----------------------------------------------------------------------------
title "Case 2: Hostname existiert bereits -> Abbruch mit Update-Hinweis"
reset_state
seed_ct 301 running hermes-agent seededpass123
run_installer --yes
check "Exit != 0" test "$(rc_of)" != "0"
check_grep "existiert bereits" "existiert bereits"
check_grep "Update-Hinweis" "--update"

title "Case 3: --force legt neu an"
reset_state
seed_ct 301 running hermes-agent seededpass123
export MOCK_NEXTID=302
run_installer --force --yes
check "Exit-Code 0" test "$(rc_of)" = "0"
check "alter CT weg, neuer da" bash -c "grep -q '^302 running' '$CT_DB' && ! grep -q '^301 ' '$CT_DB'"

# -----------------------------------------------------------------------------
title "Case 4: FAIL_SPAWN (Template startet nicht)"
reset_state
export MOCK_NEXTID=301 FAIL_SPAWN=1
run_installer --yes
check "Exit != 0" test "$(rc_of)" != "0"
check_grep "Architektur-Diagnose" "Template-Architektur"
check "CT bleibt stopped in DB" grep -q "^301 stopped" "$CT_DB"

title "Case 5: FAIL_CREATE_PARTIAL (halbe Config wird aufgeräumt)"
reset_state
export MOCK_NEXTID=301 FAIL_CREATE_PARTIAL=1
run_installer --yes
check "Exit != 0" test "$(rc_of)" != "0"
check_grep "pct create fehlgeschlagen" "pct create fehlgeschlagen"
check "DB leer nach Cleanup" test ! -s "$CT_DB"

# -----------------------------------------------------------------------------
title "Case 6: upstream-Installer schlägt fehl"
reset_state
export MOCK_NEXTID=301 FAIL_UPSTREAM=1
run_installer --yes
check "Exit != 0" test "$(rc_of)" != "0"
check_grep "upstream Exit 3 gemeldet" "upstream install.sh beendet mit Exit 3"
check_grep "install.log-Hinweis" "logs/install.log"
check "CT wurde NICHT gelöscht" grep -q "^301 " "$CT_DB"

title "Case 7: Webapp antwortet nicht (Inner-Selbsttest)"
reset_state
export MOCK_NEXTID=301 MOCK_WEBAPP_DOWN=1
run_installer --yes
check "Exit != 0" test "$(rc_of)" != "0"
check_grep "Webapp-Selbsttest fehlgeschlagen" "Webapp antwortet nicht auf http://127.0.0.1:9120/api/status"

# -----------------------------------------------------------------------------
title "Case 8: DNS defekt -> Fallback"
reset_state
export MOCK_NEXTID=301 DNS_FAIL=1
run_installer --yes
check "Exit-Code 0 trotz DNS-Fehler" test "$(rc_of)" = "0"
check_grep "DNS-Fallback aktiv" "DNS-Fallback aktiv"

# -----------------------------------------------------------------------------
title "Case 9: Update behält Zugangsdaten"
reset_state
seed_ct 301 running hermes-agent seededpass123
run_installer --update
check "Exit-Code 0" test "$(rc_of)" = "0"
check_grep "Passwort übernommen" "seededpass123"
check_grep "Gateway verifiziert" "Service hermes-gateway.service läuft"

title "Case 10: Update startet gestoppten CT"
reset_state
seed_ct 301 stopped hermes-agent seededpass123
run_installer --update
check "Exit-Code 0" test "$(rc_of)" = "0"
check_grep "CT gestartet" "Container ist gestoppt – starte ihn"
check "CT läuft jetzt" grep -q "^301 running" "$CT_DB"

# -----------------------------------------------------------------------------
title "Case 11: --status zeigt Zugangsdaten"
reset_state
seed_ct 301 running hermes-agent seededpass123
run_installer --status
check "Exit-Code 0" test "$(rc_of)" = "0"
check_grep "Gateway läuft" "hermes-gateway.service läuft"
check_grep "URL + Zugang" "http://10.10.10.50:9120"
check_grep "Passwort aus CT" "seededpass123"

title "Case 12: --status ohne CT"
reset_state
run_installer --status
check "Exit != 0" test "$(rc_of)" != "0"
check_grep "Kein Container" "Kein Container mit Hostname"

title "Case 13: --update ohne CT"
reset_state
run_installer --update
check "Exit != 0" test "$(rc_of)" != "0"
check_grep "Erst installieren" "Erst installieren"

# -----------------------------------------------------------------------------
title "Case 14: --uninstall ohne Bestätigung löscht nichts"
reset_state
seed_ct 301 running hermes-agent seededpass123
run_installer --uninstall
check "Exit != 0" test "$(rc_of)" != "0"
check "CT noch da" grep -q "^301 " "$CT_DB"

title "Case 15: --uninstall --yes entfernt den CT"
reset_state
seed_ct 301 running hermes-agent seededpass123
run_installer --uninstall --yes
check "Exit-Code 0" test "$(rc_of)" = "0"
check "DB leer" test ! -s "$CT_DB"
check_grep "entfernt gemeldet" "Container 301 entfernt"

# -----------------------------------------------------------------------------
title "Case 16: Einzeiler-Form (bash -c ... -- --status)"
reset_state
seed_ct 301 running hermes-agent seededpass123
cat > "$WORK/run-oneliner.sh" <<WRAPPER
#!/bin/bash
set -Eeuo pipefail
export PATH="$MOCKBIN:\$PATH"
export MOCKROOT="$MOCKROOT" MOCK_CALLS="$CALLS" MOCK_EXTRA="$WORK/extra.log"
cd "$MOCKROOT"
bash -c "\$(cat "$INSTALLER")" -- --status
WRAPPER
chmod +x "$WORK/run-oneliner.sh"
set +e
setsid -w unshare -rm "$WORK/run-oneliner.sh" > "$OUT" 2>&1 < /dev/null
orc=$?
set -e
check "Einzeiler --status Exit 0" test "$orc" = "0"
check_grep "Status aus Einzeiler" "hermes-gateway.service läuft"
check_grep "Passwort aus Einzeiler-Status" "seededpass123"

# -----------------------------------------------------------------------------
title "Case 17: explizit ungültiger Storage"
reset_state
export MOCK_NEXTID=301
run_installer --yes --storage doesnotexist
check "Exit != 0" test "$(rc_of)" != "0"
check_grep "Storage-Diagnose" "nicht aktiv/gelistet"

# -----------------------------------------------------------------------------
title "Case 18: Install ohne --yes und ohne Terminal (Live-Fund 2026-12-10)"
reset_state
export MOCK_NEXTID=301
run_installer
check "Exit != 0" test "$(rc_of)" != "0"
check_grep "Keine-Bestätigung-Hinweis" "Keine Bestätigung erhalten (kein Terminal?)"
check_grep "--yes-Hinweis" "--yes"
check "kein CT erstellt" test ! -s "$CT_DB"

# -----------------------------------------------------------------------------
printf '\n\033[1mErgebnis: %d PASS, %d FAIL\033[0m\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
