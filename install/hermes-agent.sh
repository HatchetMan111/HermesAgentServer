#!/usr/bin/env bash
# =============================================================================
# HermesAgentServer – One-Click-Installer (Proxmox VE)
# https://github.com/HatchetMan111/HermesAgentServer
#
# Erstellt einen unprivilegierten LXC-Container und installiert darin
# Hermes Agent (Nous Research, MIT) als headless Agenten-Kern + Webapp:
#   - offizieller Installer (https://hermesagent.com/install.sh, Channel
#     "stable") – Python/uv/Node bringt der Installer selbst mit
#   - Gateway als systemd-SYSTEM-Service (User root – der von upstream
#     explizit für LXC vorgesehene Weg), Autostart beim CT-Boot
#   - Webapp (identische Oberfläche wie die Desktop-App) auf 0.0.0.0:9120
#     mit Basic-Auth-Passwort-Login (Benutzer/Passwort generiert, Summary)
#
# Die native Desktop-App läuft NICHT im Container – dafür auf Wunsch lokal
# auf dem eigenen PC und verbindet sich mit dem Gateway in diesem LXC
# ("Remote backend", siehe README). Im Browser ist der Workspace komplett.
#
# Installation (auf dem Proxmox-Host als root):
#   bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/HermesAgentServer/main/install/hermes-agent.sh)"
#
# Mit Optionen (direkt hinter dem schließenden Anführungszeichen):
#   ... " --id 215 --ram 6144
#
# Update / Deinstall / Status / Debug:
#   ... " --update  |  ... " --uninstall  |  ... " --status  |  ... " --debug
#
# Nach der Installation: Webapp-URL öffnen, mit Benutzer/Passwort aus der
# Summary einloggen, Setup-Guide durchlaufen (Modell/Provider wählen).
# =============================================================================

# shellcheck disable=SC1111  # deutsche Anführungszeichen sind Absicht
set -Eeuo pipefail

# ── Defaults ────────────────────────────────────────────────────────────────
APP_NAME="hermesagent"
APP_TITLE="Hermes Agent (Webapp-LXC)"
REPO_OWNER="HatchetMan111"
REPO_NAME="HermesAgentServer"
HERMES_CHANNEL="stable"     # upstream-Update-Kanal ("stable" = neuester Release-Tag)
HERMES_HOME_DIR="/root/.hermes"
HERMES_BIN="/root/.hermes/hermes-agent/.hermes/bin/hermes"
CTID=""                     # leer = automatisch (nächste freie ID)
ID_SCAN_START=200
CT_HOSTNAME="hermes-agent"
CT_RAM=4096                 # MB – Hermes-Agent + Webapp-Build (upstream-Cloud: 4 GB/25 GB)
CT_DISK=24                  # GB – Checkout + Python/Node-Toolchain + Browser-Tools
CT_CORES=2
CT_SWAP=512
CT_BRIDGE="vmbr0"
CT_IP=""                    # leer = DHCP; sonst CIDR, z. B. 192.168.1.50/24 (+ --gateway)
CT_GATEWAY=""
CT_STORAGE=""               # leer = automatisch (Thin-Pool bevorzugt)
CT_TEMPLATE=""              # leer = automatisch (Host-Architektur!)
CT_PASSWORD=""              # leer = automatisch generieren
PORT=9120                   # Webapp-Port (webapp.port) im Container
WEB_USER="admin"            # Webapp-Login-Benutzer (Passwort-Provider)
WEB_PASSWORD=""             # leer = automatisch generieren (wird in Summary gezeigt)
EXPLICIT_WEB_USER=0         # 1 = --web-user wurde gesetzt (Update: sonst CT-Wert behalten)
EXPLICIT_WEB_PASSWORD=0     # 1 = --web-password wurde gesetzt
MODE="install"              # install | update | uninstall | status
FORCE_RECREATE=false
ASSUME_YES=false
TEMPLATE_STORAGE="${HERMES_TEMPLATE_STORAGE:-local}"
SETUP_LOG="/tmp/${APP_NAME}-setup.log"
ONE_LINER='bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/HermesAgentServer/main/install/hermes-agent.sh)"'

# ── Farben & Logging (Signage-Stil) ─────────────────────────────────────────
RED=$'\033[0;31m'; GREEN=$'\033[0;32m'; YELLOW=$'\033[1;33m'
BLUE=$'\033[0;34m'; BOLD=$'\033[1m'; NC=$'\033[0m'
info()  { echo -e "${BLUE}ℹ${NC} $*"; }
ok()    { echo -e "${GREEN}✔${NC} $*"; }
warn()  { echo -e "${YELLOW}⚠${NC} $*"; }
err()   { echo -e "${RED}✗${NC} $*" >&2; }
header(){ echo -e "\n${BOLD}=== $* ===${NC}"; }
die()   { err "$*"; exit 1; }
: > "$SETUP_LOG" 2>/dev/null || true

# ── Fehlerkette ─────────────────────────────────────────────────────────────
on_error() {
  local ec=$1 line=$2
  echo -e "\n${RED}${BOLD}████████  INSTALLATION FEHLGESCHLAGEN  ████████${NC}" >&2
  err "Exit-Code : $ec"
  err "Zeile     : $line"
  err "Modus     : $MODE"
  err "CT-ID     : ${CTID:-<noch nicht vergeben>}"
  err "Hostname  : $CT_HOSTNAME"
  echo -e "\n${YELLOW}--- Letzte 40 Zeilen Setup-Log (Host) ---${NC}" >&2
  if [ -s "$SETUP_LOG" ]; then tail -n 40 "$SETUP_LOG" >&2 || true; else echo "(leer)" >&2; fi
  if [ -n "${CTID:-}" ] && command -v pct >/dev/null 2>&1 && pct status "$CTID" >/dev/null 2>&1; then
    echo -e "\n${YELLOW}--- hermes-gateway (letzte 30) ---${NC}" >&2
    pct exec "$CTID" -- journalctl -u hermes-gateway -n 30 --no-pager >&2 2>/dev/null || true
    echo -e "\n${YELLOW}--- In-Container-Setup-Log (letzte 40) ---${NC}" >&2
    pct exec "$CTID" -- tail -n 40 /var/log/hermesagent-inner.log >&2 2>/dev/null || true
    echo -e "\n${YELLOW}--- Upstream-Installer-Log (letzte 20) ---${NC}" >&2
    pct exec "$CTID" -- tail -n 20 /root/.hermes/logs/install.log >&2 2>/dev/null || true
    info "Container $CTID wurde NICHT gelöscht – Inspektion: pct enter $CTID"
    info "Aufräumen: pct stop $CTID && pct destroy $CTID --purge"
  fi
  echo -e "\n${YELLOW}--- Nächste Schritte ---${NC}" >&2
  echo "• Vollständiges Trace-Log erzeugen (exakter Befehl):" >&2
  echo "    ${ONE_LINER} --debug" >&2
  echo "• Im Container nachsehen:" >&2
  echo "    pct exec ${CTID:-<id>} -- journalctl -u hermes-gateway -n 80 --no-pager" >&2
  echo "    pct exec ${CTID:-<id>} -- tail -n 80 /var/log/hermesagent-inner.log" >&2
  echo "• Sauber neu installieren:" >&2
  echo "    ${ONE_LINER} --force --yes" >&2
  echo "${RED}████████████████████████████████████████████${NC}" >&2
  exit "$ec"
}
trap 'on_error $? $LINENO' ERR

# ── Hilfe ───────────────────────────────────────────────────────────────────
print_help() {
  cat <<EOF
${APP_TITLE} – Proxmox-Installer (Hermes Agent + Webapp als LXC)

Installation:   bash -c "\$(wget -qLO - https://raw.githubusercontent.com/${REPO_OWNER}/${REPO_NAME}/main/install/hermes-agent.sh)"

Optionen (hinter dem schließenden Anführungszeichen anhängen, z. B. ... " --id 215):
  --id ID               Container-ID (Default: nächste freie ab ${ID_SCAN_START})
  --hostname NAME       Container-Hostname (Default: ${CT_HOSTNAME})
  --storage NAME        Storage für rootfs (Default: automatisch, Thin-Pool bevorzugt)
  --template NAME       Debian-Template (Default: automatisch, Host-Architektur)
  --disk GB             Disk-Größe (Default: ${CT_DISK})
  --ram MB              RAM (Default: ${CT_RAM})
  --cores N             vCPUs (Default: ${CT_CORES})
  --swap MB             Swap (Default: ${CT_SWAP})
  --bridge BR           Netzwerk-Bridge (Default: ${CT_BRIDGE})
  --ip CIDR             Statt DHCP, z. B. 192.168.1.50/24 (+ --gateway 192.168.1.1)
  --gateway GW          Gateway für statische IP
  --password PW         Root-Passwort des CT (Default: automatisch generiert)
  --port PORT           Webapp-Port im Container (Default: ${PORT})
  --web-user NAME       Webapp-Login-Benutzer (Default: ${WEB_USER})
  --web-password PW     Webapp-Login-Passwort (Default: automatisch generiert)
  --channel NAME        Hermes-Update-Kanal (Default: ${HERMES_CHANNEL})
  --force               Vorhandenen Container mit gleichem Hostname löschen und neu anlegen
  --yes / -y            Rückfragen überspringen
  --update              Hermes im bestehenden Container aktualisieren (Config/Login bleiben)
  --uninstall           Container stoppen und löschen (inkl. aller Hermes-Daten!)
  --status              Status anzeigen (startet einen gestoppten CT NICHT)
  --debug               Vollständiges bash -x-Trace

  Modus:  Install (Default) / --update / --uninstall / --status / --debug
EOF
}

# ── Argumente parsen ────────────────────────────────────────────────────────
# Debug vor dem Parsen, damit auch --debug selbst mitgetracet wird.
if [[ "${1:-}" == "--debug" || "$0" == "--debug" ]]; then
  set -x
fi
# Grube (bash -c): `bash -c "$(wget -qLO - URL)" --update` belegt $0 mit der
# ersten Option statt $1 – Fallback schiebt sie ins Arg-Array.
if [[ "$0" == -* ]]; then set -- "$0" "$@"; fi

while [[ $# -gt 0 ]]; do
  case "$1" in
    --id)           CTID="${2:?--id braucht eine Zahl}"; shift 2 ;;
    --hostname)     CT_HOSTNAME="${2:?--hostname braucht einen Namen}"; shift 2 ;;
    --storage)      CT_STORAGE="${2:?--storage braucht einen Namen}"; shift 2 ;;
    --template)     CT_TEMPLATE="${2:?--template braucht einen Namen}"; shift 2 ;;
    --disk)         CT_DISK="${2:?--disk braucht GB}"; shift 2 ;;
    --ram)          CT_RAM="${2:?--ram braucht MB}"; shift 2 ;;
    --cores)        CT_CORES="${2:?--cores braucht eine Zahl}"; shift 2 ;;
    --swap)         CT_SWAP="${2:?--swap braucht MB}"; shift 2 ;;
    --bridge)       CT_BRIDGE="${2:?--bridge braucht einen Namen}"; shift 2 ;;
    --ip)           CT_IP="${2:?--ip braucht eine CIDR-Adresse}"; shift 2 ;;
    --gateway)      CT_GATEWAY="${2:?--gateway braucht eine Adresse}"; shift 2 ;;
    --password)     CT_PASSWORD="${2:?--password braucht einen Wert}"; shift 2 ;;
    --port)         PORT="${2:?--port braucht eine Zahl}"; shift 2 ;;
    --web-user)     WEB_USER="${2:?--web-user braucht einen Namen}"; EXPLICIT_WEB_USER=1; shift 2 ;;
    --web-password) WEB_PASSWORD="${2:?--web-password braucht einen Wert}"; EXPLICIT_WEB_PASSWORD=1; shift 2 ;;
    --channel)      HERMES_CHANNEL="${2:?--channel braucht einen Namen}"; shift 2 ;;
    --force)        FORCE_RECREATE=true; shift ;;
    --yes|-y)       ASSUME_YES=true; shift ;;
    --update)       MODE="update"; shift ;;
    --uninstall)    MODE="uninstall"; shift ;;
    --status)       MODE="status"; shift ;;
    --debug)        set -x; shift ;;
    --)             shift ;;   # Grube 41: "bash -c ... -- --update" belegt $0 mit "--"
    -h|--help)      print_help; exit 0 ;;
    *)              die "Unbekannte Option: $1  (--help zeigt alle Optionen)" ;;
  esac
done

# ── Umgebungsprüfung (nach dem Parsen, damit --help auch ohne root geht) ────
if [[ $EUID -ne 0 ]]; then
  die "Bitte als root ausführen (auf dem Proxmox-Host, z. B. sudo -i)."
fi
command -v pct >/dev/null 2>&1 || die "pct nicht gefunden – das Script muss auf einem Proxmox-VE-Host laufen."
command -v pvesm >/dev/null 2>&1 || die "pvesm nicht gefunden – kein Proxmox-Host?"
if ! command -v wget >/dev/null 2>&1; then
  apt-get update -qq >/dev/null 2>&1 || true
  apt-get install -y -qq wget ca-certificates >/dev/null 2>&1 || die "wget fehlt und konnte nicht installiert werden."
fi

# ── Host-Architektur / Template / Storage ───────────────────────────────────
# Reiner bash-Vergleich gegen eine Liste. Kein `grep -q` in einer Pipeline –
# unter pipefail stirbt der Upstream (awk) an SIGPIPE (Exit 141).
line_in_list() {
  local needle="$1" list="$2"
  [[ $'\n'"$list"$'\n' == *$'\n'"$needle"$'\n'* ]]
}

# Storage-Zeile aus `pvesm status` auswerten → "type avail_gb".
# pvesm-Formate variieren (KB-Zahlen vs. "156.00 GiB", PVE9 mit %-Spalte) –
# deshalb von hinten parsen.
storage_info() {
  local name="$1" st="$2"
  printf '%s\n' "$st" | awk -v n="$name" '
    NR>1 && $1==n {
      type=$2
      i=NF; unit=""; pct=$i; i--
      if ($i ~ /^(KiB|MiB|GiB|TiB|KB|MB|GB|TB|K|M|G|T)$/) { unit=$i; i-- }
      val=$i + 0
      if (unit ~ /^(TiB|TB|T)$/)       gb = val * 1024
      else if (unit ~ /^(GiB|GB|G)$/)  gb = val
      else if (unit ~ /^(MiB|MB|M)$/)  gb = val / 1024
      else if (unit ~ /^(KiB|KB|K)$/)  gb = val / 1024 / 1024
      else                              gb = val / 1024 / 1024
      printf "%s %.0f\n", type, gb
      exit
    }'
}

host_arch() {
  local a; a="$(dpkg --print-architecture 2>/dev/null || uname -m)"
  case "$a" in
    x86_64|amd64)  echo amd64 ;;
    aarch64|arm64) echo arm64 ;;
    *)             echo "$a" ;;
  esac
}

template_exists() {
  local t="$1" list
  list="$(pveam list "$TEMPLATE_STORAGE" 2>/dev/null | awk '{print $1}' | sed 's|.*/||' || true)"
  line_in_list "$t" "$list"
}

prepare_template() {
  local arch; arch="$(host_arch)"
  info "Host-Architektur: $arch"
  if [ -n "$CT_TEMPLATE" ]; then
    template_exists "$CT_TEMPLATE" || die "Template $CT_TEMPLATE nicht im Storage $TEMPLATE_STORAGE (pveam list $TEMPLATE_STORAGE)."
    ok "Template (explizit): $CT_TEMPLATE"
    return 0
  fi
  local avail
  avail="$(pveam list "$TEMPLATE_STORAGE" 2>/dev/null | awk '{print $1}' | sed 's|.*/||' || true)"
  # Arch-Filter ist Pflicht: im Cache können amd64- UND arm64-Templates liegen,
  # sort -rV würde arm64 bevorzugen (unbootbarer CT auf amd64-Host).
  CT_TEMPLATE="$(echo "$avail" | LC_ALL=C grep -oE "debian-1[23]-standard[^ ]*_${arch}\.tar\.(zst|gz)" | LC_ALL=C sort -rV | head -1 || true)"
  if [ -z "$CT_TEMPLATE" ]; then
    info "Kein passendes Debian-Template lokal – aktualisiere pveam ..."
    pveam update >/dev/null 2>&1 || warn "pveam update fehlgeschlagen (weiter mit lokalem Index)."
    avail="$(pveam available --section system 2>/dev/null | awk '{print $2}' | sed 's|.*/||' || true)"
    [ -n "$avail" ] || avail="$(pveam available 2>/dev/null | awk '{print $2}' | sed 's|.*/||' || true)"
    CT_TEMPLATE="$(echo "$avail" | LC_ALL=C grep -oE "debian-1[23]-standard[^ ]*_${arch}\.tar\.(zst|gz)" | LC_ALL=C sort -rV | head -1 || true)"
    [ -n "$CT_TEMPLATE" ] || die "Kein Debian-12/13-Template für ${arch} in pveam available gefunden."
    info "Lade Template $CT_TEMPLATE ..."
    pveam download "$TEMPLATE_STORAGE" "$CT_TEMPLATE" >/dev/null 2>&1 \
      || die "pveam download $CT_TEMPLATE fehlgeschlagen (Storage $TEMPLATE_STORAGE: Platz/Content vztmpl?)."
  fi
  template_exists "$CT_TEMPLATE" || {
    err "Template $CT_TEMPLATE nach dem Download nicht in $TEMPLATE_STORAGE sichtbar."
    err "Verfügbar: $(pveam list "$TEMPLATE_STORAGE" 2>/dev/null | awk '{print $1}' | sed 's|.*/||' | tr '\n' ' ')"
    err "Prüfen: pveam list $TEMPLATE_STORAGE · Storage-Content 'vztmpl' aktiv?"
    exit 1
  }
  ok "Template: $CT_TEMPLATE"
}

select_storage() {
  local st; st="$(pvesm status 2>/dev/null || true)"
  if [ -n "$CT_STORAGE" ]; then
    # Explizit gewünscht darf nicht still auf einen Default zurückfallen.
    if [ -n "$st" ] && ! printf '%s\n' "$st" | awk -v n="$CT_STORAGE" 'NR>1 && $1==n && $3=="active" {f=1} END{exit !f}'; then
      die "Storage '$CT_STORAGE' ist nicht aktiv/gelistet. Aktive Storages:\n$(printf '%s\n' "$st" | awk 'NR>1 && $3=="active" {print "  "$1" ("$2")"}')"
    fi
    ok "Storage (explizit): $CT_STORAGE"
    return 0
  fi
  if [ -z "$st" ]; then
    CT_STORAGE="local-lvm"
    warn "Kein aktiver Container-Storage erkannt (pvesm status leer) – verwende $CT_STORAGE (bitte prüfen)."
    return 0
  fi
  local kind="LVM-Thin-Pool"
  CT_STORAGE="$(echo "$st" | awk 'NR>1 && $2=="lvmthin" && $3=="active" {print $1; exit}')"
  if [ -z "$CT_STORAGE" ]; then
    CT_STORAGE="$(echo "$st" | awk 'NR>1 && ($2=="zfspool" || $2=="zfs") && $3=="active" {print $1; exit}')"
    kind="ZFS-Pool"
  fi
  if [ -z "$CT_STORAGE" ]; then
    CT_STORAGE="$(echo "$st" | awk 'NR>1 && $2=="lvm" && $3=="active" {print $1; exit}')"
    kind="LVM"
  fi
  if [ -z "$CT_STORAGE" ]; then
    CT_STORAGE="$(echo "$st" | awk 'NR>1 && $2=="dir" && $3=="active" {print $1; exit}')"
    kind="Verzeichnis-Storage"
  fi
  if [ -z "$CT_STORAGE" ]; then
    CT_STORAGE="local-lvm"
    warn "Kein aktiver Container-Storage erkannt – verwende $CT_STORAGE."
    return 0
  fi
  local sinfo avail_gb
  sinfo="$(storage_info "$CT_STORAGE" "$st")"
  avail_gb="${sinfo#* }"
  [ -n "$avail_gb" ] || avail_gb=0
  if [ "${avail_gb:-0}" -gt 0 ] && [ "$avail_gb" -lt "$CT_DISK" ]; then
    die "Storage $CT_STORAGE hat nur ${avail_gb} GB frei, benötigt ${CT_DISK} GB. Wähle mit --storage."
  fi
  ok "Storage: ${CT_STORAGE} (${kind}, ${avail_gb:-?} GB frei) – automatisch gewählt"
}

# ── CT-Helfer ───────────────────────────────────────────────────────────────
find_free_id() {
  local id
  id="$(pvesh get /cluster/nextid 2>/dev/null | tr -d '[:space:]' || true)"
  if [[ "$id" =~ ^[0-9]+$ ]]; then echo "$id"; return 0; fi
  local max=$((ID_SCAN_START - 1)) v _
  while read -r v _; do
    [[ "$v" =~ ^[0-9]+$ ]] && (( v > max )) && max=$v
  done < <(pct list 2>/dev/null || true)
  echo $((max + 1))
}

# Name ist das letzte Feld von `pct list` (Lock-Spalte oft leer); Fallback
# über `pct config` je VMID. Explizites --id gewinnt immer.
find_ct_id_by_hostname() {
  local name="$1" id _
  if [[ -n "${CTID:-}" ]]; then echo "$CTID"; return 0; fi
  id="$(pct list 2>/dev/null | awk -v h="$name" '$NF==h {print $1; exit}' || true)"
  if [[ "$id" =~ ^[0-9]+$ ]]; then echo "$id"; return 0; fi
  while read -r id _; do
    [[ "$id" =~ ^[0-9]+$ ]] || continue
    local cfg
    cfg="$(pct config "$id" 2>/dev/null || true)"
    if line_in_list "hostname: ${name}" "$cfg"; then echo "$id"; return 0; fi
  done < <(pct list 2>/dev/null || true)
  return 1
}

ct_running() {
  [ "$(pct status "$1" 2>/dev/null | awk '{print $2}')" = "running" ]
}

verify_ct_started() {
  local id="$1" i
  for i in $(seq 1 15); do
    ct_running "$id" && return 0
    sleep 2
  done
  err "CT $id ist nach 30 s nicht 'running' (Status: $(pct status "$id" 2>/dev/null || echo unbekannt))."
  err "Häufige Ursache: Template-Architektur ≠ Host-Architektur (Host: $(host_arch), Template: ${CT_TEMPLATE:-automatisch})."
  err "Neuversuch:  pct destroy $id --purge && ${ONE_LINER}"
  return 1
}

# Gibt nur die IP auf stdout aus – Fortschritt geht nach stderr (Grube:
# VAR="$(func)" fängt sonst alle Ausgaben der Funktion ein).
wait_ct_network() {
  local id="$1" ip i
  for ((i=1; i<=60; i++)); do
    # Grube: pct exec <id> -- <cmd>, sonst frisst pct das -I als eigene Option.
    # || true INNERHALB von $() – pct exec auf gestopptem CT → Exit 255.
    ip="$(pct exec "$id" -- hostname -I 2>/dev/null | awk '{print $1}' || true)"
    if [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] && [[ "$ip" != 127.* ]]; then
      echo "$ip"; return 0
    fi
    if (( i % 10 == 0 )); then info "Warte auf Netzwerk im Container (DHCP, ${i}s) ..." >&2; fi
    sleep 1
  done
  return 1
}

ensure_ct_running() {
  local id="$1"
  if ct_running "$id"; then return 0; fi
  info "Container ist gestoppt – starte ihn ..."
  pct start "$id" || die "pct start $id fehlgeschlagen."
  verify_ct_started "$id" || die "CT $id startet nicht."
  wait_ct_network "$id" >/dev/null || die "CT $id bekam nach Start keine IP."
}

# IP allein reicht nicht – DNS separat prüfen, 3 Erfolge in Folge verlangen.
# Fallback: Host-Nameserver + öffentliche Resolver + DHCP-Überschreibschutz.
verify_ct_dns() {
  local id="$1" ok_count=0 i
  info "Prüfe DNS im Container (github.com / hermesagent.com, 3x bestätigt) ..."
  for i in $(seq 1 8); do
    if pct exec "$id" -- getent hosts github.com hermesagent.com >/dev/null 2>&1; then
      ok_count=$((ok_count + 1))
      [ "$ok_count" -ge 3 ] && { ok "DNS im Container funktioniert (3x bestätigt)"; return 0; }
    else
      ok_count=0
    fi
    sleep 2
  done
  warn "DNS im Container defekt/flaky – schreibe Fallback-Nameserver."
  local host_ns ns_list
  host_ns="$(grep -h '^nameserver' /etc/resolv.conf 2>/dev/null | awk '{print $2}' | grep -v '^127\.' | head -1 || true)"
  ns_list="1.1.1.1 8.8.8.8"
  [ -n "$host_ns" ] && ns_list="$host_ns $ns_list"
  pct exec "$id" -- sh -c "printf 'nameserver %s\n' $ns_list > /etc/resolv.conf"
  pct exec "$id" -- bash -c 'mkdir -p /etc/dhcp/dhclient-enter-hooks.d && printf "make_resolv_conf() { :; }\n" > /etc/dhcp/dhclient-enter-hooks.d/no-dns'
  ok_count=0
  for i in $(seq 1 8); do
    if pct exec "$id" -- getent hosts github.com hermesagent.com >/dev/null 2>&1; then
      ok_count=$((ok_count + 1))
      [ "$ok_count" -ge 3 ] && { ok "DNS-Fallback aktiv – Auflösung funktioniert (3x bestätigt)"; return 0; }
    else
      ok_count=0
    fi
    sleep 2
  done
  die "DNS im Container weiterhin ohne Funktion (auch mit Fallback).\n  Prüfe: pct exec $id -- cat /etc/resolv.conf && pct exec $id -- getent hosts github.com\n  Firewall/Router: DNS (Port 53) am Bridge-Netz erlauben."
}

# ── In-Container-Setup (idempotent – Install UND Update laufen durch) ──────
write_inner_script() {
  local dest="$1"
  cat > "$dest" <<'INNEREOF'
#!/usr/bin/env bash
# HermesAgentServer In-Container-Setup (idempotent).
# Läuft per pct exec im CT: Basis-Pakete -> upstream install.sh (Channel
# stable, aktualisiert auch einen bestehenden Checkout) -> Gateway als
# systemd-System-Service (User root) -> Webapp-Passwort -> Webapp-Bind
# 0.0.0.0 mit Build -> Selbsttest (/api/status) -> Zugangsdaten-Datei.
# Pfade per Env überschreibbar (Harness), Defaults = Produktion.
set -Eeuo pipefail
export DEBIAN_FRONTEND=noninteractive
export LC_ALL=C
export HOME="${HOME:-/root}"
# PATH nur ergänzen, nie ersetzen (/usr/local/bin fehlt sonst im pct-exec-PATH).
export PATH="/usr/local/sbin:/usr/local/bin:/root/.local/bin:$PATH"

HERMES_HOME_DIR="${HERMES_HOME_DIR:-/root/.hermes}"
HERMES_BIN="$HERMES_HOME_DIR/hermes-agent/.hermes/bin/hermes"
SYSTEMD_DIR="${SYSTEMD_DIR:-/etc/systemd/system}"
RESOLV_CONF="${RESOLV_CONF:-/etc/resolv.conf}"
DHCLIENT_HOOK_DIR="${DHCLIENT_HOOK_DIR:-/etc/dhcp/dhclient-enter-hooks.d}"
AUTH_FILE="${AUTH_FILE:-/root/hermesagent-auth.txt}"
INSTALL_SCRIPT="${INSTALL_SCRIPT:-/tmp/hermes-install.sh}"
PORT="${PORT:-9120}"
WEB_USER="${WEB_USER:-admin}"
WEB_PASSWORD="${WEB_PASSWORD:-}"
HERMES_CHANNEL="${HERMES_CHANNEL:-stable}"
export HERMES_HOME="$HERMES_HOME_DIR"

log() { echo ">>> $*"; }

if [ -z "$WEB_PASSWORD" ]; then
  echo "FEHLER: WEB_PASSWORD fehlt in der Umgebung (Host-Installer-Logik prüfen)."
  exit 11
fi

# 1. Basis-Pakete ZUERST (curl-Sicherstellung vor jedem Download – das nackte
#    Debian-Template hat kein curl und kein git). libatomic1: PEM-Node des
#    upstream-PM braucht libstdc++/libatomic auf minimalen Debian-Hosts.
log "Basis-Pakete (git, curl, libatomic1) ..."
if ! apt-get update -qq; then apt-get update -qq; fi
apt-get install -y -qq git curl ca-certificates libatomic1 procps >/dev/null \
  || { echo "FEHLER: apt-Installation der Basis-Pakete fehlgeschlagen (siehe /var/log/apt)."; exit 12; }

# 2. Nameserver festschreiben + gegen DHCP-Überschreiben schützen.
log "Nameserver festschreiben ($RESOLV_CONF) ..."
mkdir -p "$DHCLIENT_HOOK_DIR"
printf '# HermesAgentServer: resolv.conf nicht von DHCP überschreiben lassen\nmake_resolv_conf() { :; }\n' > "$DHCLIENT_HOOK_DIR/no-dns"
printf 'nameserver %s\nnameserver 1.1.1.1\nnameserver 8.8.8.8\n' "${HOST_DNS:-1.1.1.1}" > "$RESOLV_CONF"

# 3. Upstream-Installer (Download als Datei prüfen, dann ausführen – kein
#    curl|sh, damit Fehler sichtbar bleiben). --skip-computer-use: der
#    GUI-Computer-Use-Treiber ist headless überflüssig; Browser-Tools bleiben.
log "Hermes Agent installieren/aktualisieren (upstream, Channel $HERMES_CHANNEL) ..."
curl -fsSL --retry 3 "https://hermesagent.com/install.sh" -o "$INSTALL_SCRIPT" \
  || { echo "FEHLER: Download von https://hermesagent.com/install.sh fehlgeschlagen (DNS/Netz?)."; exit 13; }
grep -q "Hermes Agent bootstrap" "$INSTALL_SCRIPT" \
  || { echo "FEHLER: Download ist kein Hermes-Installer. Erste Zeilen:"; head -n 5 "$INSTALL_SCRIPT" || true; exit 13; }
rc=0
timeout "${UPSTREAM_TIMEOUT:-3600}" bash "$INSTALL_SCRIPT" --non-interactive --channel "$HERMES_CHANNEL" --skip-computer-use || rc=$?
if [ "$rc" -ne 0 ]; then
  echo "FEHLER: upstream install.sh beendet mit Exit $rc."
  echo "  Log: $HERMES_HOME_DIR/logs/install.log"
  tail -n 30 "$HERMES_HOME_DIR/logs/install.log" 2>/dev/null || true
  exit 14
fi
if [ ! -x "$HERMES_BIN" ]; then
  echo "FEHLER: hermes-Binary nach dem Installer nicht gefunden: $HERMES_BIN"
  echo "  Manuell prüfen: ls $HERMES_HOME_DIR/hermes-agent/.hermes/bin/"
  exit 15
fi
log "Hermes: $("$HERMES_BIN" --version 2>/dev/null || echo 'Version unbekannt')"

# 4. Gateway als SYSTEM-Service (User=root ist upstream explizit der
#    LXC/container-Weg: --run-as-user root). Startet sofort; die Webapp ist
#    zu diesem Zeitpunkt noch aus – kein offenes Fenster nach außen.
log "Gateway-System-Service installieren (hermes-gateway, Autostart) ..."
rc=0
"$HERMES_BIN" gateway install --system --run-as-user root --force --start-on-login --start-now </dev/null || rc=$?
if [ "$rc" -ne 0 ]; then
  echo "FEHLER: 'hermes gateway install --system' Exit $rc."
  echo "  Manuell: $HERMES_BIN gateway install --system --run-as-user root --force"
  exit 16
fi
if [ ! -f "$SYSTEMD_DIR/hermes-gateway.service" ]; then
  echo "FEHLER: systemd-Unit $SYSTEMD_DIR/hermes-gateway.service fehlt nach gateway install."
  exit 16
fi
systemctl daemon-reload >/dev/null 2>&1 || true
systemctl enable hermes-gateway.service >/dev/null 2>&1 || true

# 5. Webapp-Login (Passwort-Provider) MUSS vor dem 0.0.0.0-Bind stehen:
#    ohne Sign-in-Provider hält der Gateway die Webapp komplett aus.
log "Webapp-Login setzen (Benutzer: $WEB_USER) ..."
printf '%s\n' "$WEB_PASSWORD" | "$HERMES_BIN" webapp password --username "$WEB_USER" --password-stdin \
  || { echo "FEHLER: 'hermes webapp password' fehlgeschlagen (Exit $?)."; exit 17; }

# 6. Webapp auf 0.0.0.0:PORT aktivieren + Bundle bauen (erster Build dauert
#    Minuten). Der Launcher erkennt den laufenden System-Service, startet
#    ihn auf die neue Adresse neu und druckt den One-Use-Link (--no-open).
log "Webapp aktivieren (0.0.0.0:$PORT, Bundle-Build beim ersten Mal) ..."
rc=0
timeout "${WEBAPP_TIMEOUT:-1200}" "$HERMES_BIN" webapp --host 0.0.0.0 --port "$PORT" --no-open </dev/null || rc=$?
if [ "$rc" -ne 0 ]; then
  echo "WARNUNG: 'hermes webapp' Exit $rc – Config ist gespeichert, starte Gateway per systemd neu ..."
  systemctl restart hermes-gateway.service || true
fi

# 7. Selbsttest: Gateway aktiv + /api/status antwortet.
log "Selbsttest: Gateway + Webapp (/api/status) ..."
tries=0; code=""
while [ $tries -lt "${HERMES_WEBAPP_TRIES:-15}" ]; do
  code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "http://127.0.0.1:$PORT/api/status" || true)"
  [ "$code" = "200" ] && break
  tries=$((tries + 1))
  sleep 2
done
if ! systemctl is-active --quiet hermes-gateway.service; then
  echo "FEHLER: hermes-gateway.service läuft nicht."
  journalctl -u hermes-gateway -n 30 --no-pager 2>/dev/null || true
  exit 18
fi
if [ "$code" != "200" ]; then
  echo "FEHLER: Webapp antwortet nicht auf http://127.0.0.1:$PORT/api/status (HTTP ${code:-000})."
  echo "  Stand: $("$HERMES_BIN" webapp --status 2>&1 || echo unbekannt)"
  journalctl -u hermes-gateway -n 30 --no-pager 2>/dev/null || true
  exit 18
fi
log "Webapp antwortet (HTTP 200 auf /api/status)"

# 8. Zugangsdaten im CT persistieren (0600) – Summary/--status lesen sie zurück.
mkdir -p "$(dirname "$AUTH_FILE")"
printf 'WEB_USER=%s\nWEB_PASSWORD=%s\nPORT=%s\n' "$WEB_USER" "$WEB_PASSWORD" "$PORT" > "$AUTH_FILE"
chmod 600 "$AUTH_FILE"

log "Setup abgeschlossen."
INNEREOF
}

run_inner_setup() {
  local ct_id="$1"
  header "Installation im Container $ct_id (Hermes + Gateway + Webapp)"
  local host_dns
  host_dns="$(grep -h '^nameserver' /etc/resolv.conf 2>/dev/null | awk '{print $2}' | grep -v '^127\.' | head -1 || true)"
  local tmp_dir; tmp_dir="$(mktemp -d)"
  write_inner_script "$tmp_dir/setup-inner.sh"
  pct push "$ct_id" "$tmp_dir/setup-inner.sh" /root/setup-inner.sh
  # Live-Ausgabe aufs Terminal UND ins Host-Log: der Upstream-Installer und
  # der Webapp-Build dauern Minuten – ohne Fortschritt wirkt das wie ein
  # Hänger. pipefail im Inner UND am Host, sonst maskiert tee den Exit-Code.
  info "Ausgabe des Container-Setups folgt live (apt → Hermes-Installer → Gateway → Webapp-Build) ..."
  local rc=0
  if ! pct exec "$ct_id" -- env \
        PORT="$PORT" WEB_USER="$WEB_USER" WEB_PASSWORD="$WEB_PASSWORD" \
        HERMES_CHANNEL="$HERMES_CHANNEL" HOST_DNS="$host_dns" \
        HERMES_HOME_DIR="${HERMES_HOME_DIR:-}" SYSTEMD_DIR="${SYSTEMD_DIR:-}" \
        RESOLV_CONF="${RESOLV_CONF:-}" DHCLIENT_HOOK_DIR="${DHCLIENT_HOOK_DIR:-}" \
        AUTH_FILE="${AUTH_FILE:-}" INSTALL_SCRIPT="${INSTALL_SCRIPT:-}" \
        HERMES_WEBAPP_TRIES="${HERMES_WEBAPP_TRIES:-}" \
        bash -c 'set -o pipefail; bash /root/setup-inner.sh 2>&1 | tee /var/log/hermesagent-inner.log; exit ${PIPESTATUS[0]}' \
        2>&1 | tee -a "$SETUP_LOG"; then
    rc=1
  fi
  rm -rf "$tmp_dir"
  pct exec "$ct_id" -- rm -f /root/setup-inner.sh >/dev/null 2>&1 || true
  if [ "$rc" -ne 0 ]; then
    err "In-Container-Setup fehlgeschlagen. Letzte 40 Zeilen (Host-Log $SETUP_LOG):"
    tail -n 40 "$SETUP_LOG" >&2 || true
    die "Setup im Container $ct_id abgebrochen."
  fi
}

# ── Zugangsdaten: persistieren (Host→CT, stdin-Pipe) + zurücklesen ─────────
persist_auth() {
  # Inhalt per stdin pipen statt als verschachtelte Quotes im bash -c-String:
  # Passwörter mit Sonderzeichen würden sonst zerlegt oder injizieren.
  printf 'WEB_USER=%s\nWEB_PASSWORD=%s\nPORT=%s\n' "$WEB_USER" "$WEB_PASSWORD" "$PORT" \
    | pct exec "$CTID" -- bash -c 'umask 077; cat > /root/hermesagent-auth.txt; chmod 600 /root/hermesagent-auth.txt' \
      >/dev/null 2>&1 || true
}

read_back_auth() {
  local f
  f="$(pct exec "$CTID" -- cat /root/hermesagent-auth.txt 2>/dev/null || true)"
  if [ -n "${f:-}" ]; then
    local u p pt
    u="$(echo "$f" | sed -n 's/^WEB_USER=//p' | head -1)"
    p="$(echo "$f" | sed -n 's/^WEB_PASSWORD=//p' | head -1)"
    pt="$(echo "$f" | sed -n 's/^PORT=//p' | head -1)"
    [ -n "$u" ] && WEB_USER="$u"
    [ -n "$p" ] && WEB_PASSWORD="$p"
    [[ "$pt" =~ ^[0-9]+$ ]] && PORT="$pt"
  fi
  return 0
}

# Rückfrage auf dem ECHTEN Terminal (/dev/tty), NICHT auf stdin: beim
# Einzeiler `bash -c "$(wget ...)"` im PVE-Webterminal liefert stdin sofort
# EOF (Live-Fund 2026-12-10, CT-Erstellung lief gar nicht erst los).
# Kein Timeout – Ctrl+C bricht ab. Rückgabe: 0 = ja, 1 = nein, 2 = keine Eingabe.
ask_yes_no() {
  local prompt="$1" ans="" src=""
  if ( : </dev/tty ) 2>/dev/null; then
    src=/dev/tty
  elif [ -t 0 ]; then
    src=/dev/stdin
  else
    return 2
  fi
  IFS= read -r -p "$prompt" ans < "$src" || return 2
  case "$ans" in
    j|J|ja|JA|Ja|y|Y|yes|YES|Yes) return 0 ;;
    *) return 1 ;;
  esac
}

generate_passwords() {
  if [ -z "$CT_PASSWORD" ]; then
    CT_PASSWORD="$(openssl rand -hex 12 2>/dev/null || true)"
    [ -n "$CT_PASSWORD" ] || CT_PASSWORD="hx-$(date +%s)"
  fi
  if [ -z "$WEB_PASSWORD" ]; then
    WEB_PASSWORD="$(openssl rand -hex 16 2>/dev/null || true)"
    [ -n "$WEB_PASSWORD" ] || die "Konnte kein Webapp-Passwort generieren (openssl fehlt?). --web-password PW setzen."
  fi
}

# ── Verifikation ────────────────────────────────────────────────────────────
verify_installation() {
  local ct_id="$1" tries=0 code="" body="" ver=""
  header "Verifikation"

  while true; do
    if pct exec "$ct_id" -- systemctl is-active --quiet hermes-gateway.service 2>/dev/null; then
      ok "Service hermes-gateway.service läuft"
      break
    fi
    tries=$((tries + 1))
    if [ $tries -ge 30 ]; then
      die "hermes-gateway.service läuft nicht.\n  Debug: pct exec $ct_id -- journalctl -u hermes-gateway -e"
    fi
    sleep 1
  done

  ver="$(pct exec "$ct_id" -- "$HERMES_BIN" --version 2>/dev/null || true)"
  [ -n "$ver" ] && ok "Hermes: $ver" || warn "hermes --version ohne Ausgabe (Binary: $HERMES_BIN)"

  # Webapp antwortet mit Status-JSON und aktivem Auth-Gate?
  tries=0
  while true; do
    code="$(pct exec "$ct_id" -- curl -sL -o /dev/null -w '%{http_code}' --max-time 5 "http://127.0.0.1:${PORT}/api/status" || true)"
    [ "$code" = "200" ] && break
    tries=$((tries + 1))
    if [ $tries -ge 30 ]; then
      die "Webapp antwortet nicht (letzter HTTP-Code: ${code:-unbekannt}).\n  Debug: pct exec $ct_id -- journalctl -u hermes-gateway -e\n  Stand: pct exec $ct_id -- $HERMES_BIN webapp --status"
    fi
    sleep 2
  done
  ok "Webapp antwortet (HTTP 200 auf /api/status, Port $PORT)"

  body="$(pct exec "$ct_id" -- curl -sL --max-time 5 "http://127.0.0.1:${PORT}/api/status" 2>/dev/null || true)"
  if printf '%s' "$body" | grep -q "auth_required"; then
    ok "Login-Gate aktiv (/api/status meldet auth_required)"
  else
    warn "/api/status ohne auth_required – Login-Gate prüfen: $HERMES_BIN webapp --status"
  fi

  # Sicht vom Host (LAN): 400/403 heißt „erreichbar, App lehnt ab" – nicht Firewall.
  local ip="" host_code=""
  ip="$(wait_ct_network "$ct_id" || true)"
  if [ -n "$ip" ] && command -v curl >/dev/null 2>&1; then
    host_code="$(curl -sL -o /dev/null -w '%{http_code}' --max-time 5 "http://${ip}:${PORT}/api/status" || true)"
    if [ "$host_code" = "200" ]; then
      ok "Erreichbar im LAN: http://${ip}:${PORT} (HTTP 200 vom Host aus)"
    elif [ "$host_code" = "000" ]; then
      warn "Vom Host aus nicht erreichbar (HTTP 000) – CT-Netz/Firewall der Bridge prüfen."
    else
      warn "Vom Host aus HTTP $host_code – Container erreichbar, aber App lehnt ab (Host-/Bind-Konfig prüfen, nicht Firewall raten)."
    fi
  fi

  # Provider/Modell schon eingerichtet? Sonst ist das der erste User-Schritt.
  if pct exec "$ct_id" -- test -s /root/.hermes/auth.json >/dev/null 2>&1; then
    ok "Provider-Login vorhanden (auth.json)"
  else
    warn "Provider/Modell noch nicht eingerichtet – erster Start: Webapp öffnen → Setup-Guide (oder: pct enter $ct_id → hermes setup)."
  fi
}

# ── Zusammenfassung ─────────────────────────────────────────────────────────
print_summary() {
  header "Fertig – Hermes ist bereit"
  local ct_ip
  ct_ip="$(wait_ct_network "$CTID" || true)"
  [ -n "$ct_ip" ] || ct_ip="<CT-IP>"
  echo
  echo -e "${BOLD}════════════════════════════════════════════════════════════${NC}"
  echo -e "  🌐 Webapp:      http://${ct_ip}:${PORT}"
  echo -e "  👤 Benutzer:    ${WEB_USER}"
  echo -e "  🔑 Passwort:    ${WEB_PASSWORD}"
  if [ -n "${CT_PASSWORD:-}" ]; then
    echo -e "  🔒 Root-PW CT:  ${CT_PASSWORD}"
  fi
  echo -e "  📦 Container:   CT ${CTID} (${CT_HOSTNAME}) · ${CT_CORES} vCPU · ${CT_RAM} MB RAM · ${CT_DISK} GB · ${CT_STORAGE}"
  echo -e "  🧠 Hermes:      Channel ${HERMES_CHANNEL} (upstream install.sh)"
  echo -e "  ⚙️  Gateway:     hermes-gateway.service (Autostart bei Boot)"
  echo -e "${BOLD}════════════════════════════════════════════════════════════${NC}"
  echo
  echo -e "${BOLD}So geht's weiter:${NC}"
  echo "  1. http://${ct_ip}:${PORT} im Browser öffnen und mit ${WEB_USER} / ${WEB_PASSWORD} einloggen."
  echo "  2. Setup-Guide durchlaufen: Modell/Provider wählen (Nous Portal – Free-Modell"
  echo "     inklusive – oder eigenen API-Key z. B. OpenAI/Anthropic/OpenRouter)."
  echo "     Alternativ im Terminal:  pct exec ${CTID} -- ${HERMES_BIN} setup"
  echo "  3. Chatten – Sessions, Memory und Skills bleiben im Container erhalten."
  echo
  echo -e "${BOLD}Desktop-App (optional, lokal auf deinem PC):${NC}"
  echo "  Hermes Desktop auf dem eigenen Rechner installieren und als Maschine/"
  echo "  Remote-Backend http://${ct_ip}:${PORT} eintragen – die App spricht dann"
  echo "  mit dem Gateway in diesem Container (gleiche Sessions/API-Keys)."
  echo
  echo -e "${BOLD}Nützliche Befehle (exakt kopierbar):${NC}"
  echo "  Status:    ${ONE_LINER} --status --id ${CTID}"
  echo "  Update:    ${ONE_LINER} --update --id ${CTID}"
  echo "  Deinstall: ${ONE_LINER} --uninstall --id ${CTID} --yes"
  echo "  Logs:      pct exec ${CTID} -- journalctl -u hermes-gateway -f"
  echo "  Shell:     pct enter ${CTID}   (hermes-Binary: ${HERMES_BIN})"
  echo
  warn "Der Webapp-Port ist Plain-HTTP im LAN: Mikrofon, Clipboard und"
  warn "Notifications brauchen HTTPS (secure context) – für volle Funktion"
  warn "später per Tailscale Serve/Reverse-Proxy auf 127.0.0.1:${PORT} legen."
  warn "Port ${PORT} NICHT ins Internet forwarden – der Agent hat Shell-Rechte im CT."
}

# ── Install ─────────────────────────────────────────────────────────────────
do_install() {
  header "${APP_TITLE} – Neu-Installation"

  if ! $FORCE_RECREATE; then
    # Bereits vorhanden? Alle Treffer listen (doppelte Hostnamen = Warnfall).
    local all_ids
    all_ids="$(pct list 2>/dev/null | awk -v h="$CT_HOSTNAME" '$NF==h {print $1}' | tr '\n' ' ' | sed 's/ $//' || true)"
    if [ -n "$all_ids" ]; then
      local existing="${all_ids%% *}"
      if [[ "$all_ids" == *" "* ]]; then
        warn "MEHRERE Container mit Hostname '$CT_HOSTNAME': $all_ids"
        warn "--force löscht nur $existing – überzählige vorher manuell räumen:"
        warn "  pct stop <ID> && pct destroy <ID> --purge   (für jede doppelte ID)"
      fi
      die "Container $all_ids mit Hostname '$CT_HOSTNAME' existiert bereits.\n  Update (dasselbe CT, Daten bleiben):  ${ONE_LINER} --update\n  Neu aufsetzen (löscht CT, nächste freie ID):  ${ONE_LINER} --force --yes\n  Doppelte manuell räumen:  pct stop <ID> && pct destroy <ID> --purge"
    fi
  fi

  select_storage
  prepare_template

  if [ -z "$CTID" ]; then
    CTID="$(find_free_id)"
    info "Nächste freie CT-ID: $CTID"
  fi
  [[ "$CTID" =~ ^[0-9]+$ ]] || die "Ungültige CT-ID: $CTID"
  generate_passwords

  info "CT $CTID · ${CT_HOSTNAME} · ${CT_CORES} vCPU · ${CT_RAM} MB · ${CT_DISK} GB"
  info "Storage: $CT_STORAGE · Template: $CT_TEMPLATE · Webapp-Port: $PORT (Benutzer: $WEB_USER)"
  if ! $ASSUME_YES; then
    local arc=0
    ask_yes_no "So installieren? [j/N] " || arc=$?
    if [ "$arc" -eq 2 ]; then
      die "Keine Bestätigung erhalten (kein Terminal?) – nichts installiert.\n  Erzwingen:  ${ONE_LINER} --yes"
    elif [ "$arc" -ne 0 ]; then
      die "Abgebrochen."
    fi
  fi

  # Explizite ID bereits belegt?
  if pct status "$CTID" >/dev/null 2>&1; then
    local st; st="$(pct status "$CTID" 2>/dev/null | awk '{print $2}')"
    if [ "$st" = "running" ]; then
      die "CT $CTID läuft bereits. Andere ID wählen (--id N) oder --uninstall."
    fi
    warn "CT $CTID existiert bereits (Status: $st) – wird für saubere Installation entfernt."
    pct stop "$CTID" >/dev/null 2>&1 || true
    pct destroy "$CTID" --purge >/dev/null 2>&1 || true
  fi

  # --force: vorhandenen CT mit gleichem Hostname löschen und neu anlegen.
  if $FORCE_RECREATE; then
    local fid
    fid="$(pct list 2>/dev/null | awk -v h="$CT_HOSTNAME" '$NF==h {print $1; exit}' || true)"
    if [ -n "$fid" ]; then
      warn "Container $fid ($CT_HOSTNAME) existiert – --force: lösche und lege neu an."
      warn "Alle Hermes-Daten in diesem Container gehen verloren!"
      pct stop "$fid" >/dev/null 2>&1 || true
      pct destroy "$fid" --purge
    fi
  fi

  header "Erstelle Container $CTID"
  local net0="name=eth0,bridge=${CT_BRIDGE},ip=${CT_IP:-dhcp},firewall=0"
  [ -n "$CT_GATEWAY" ] && net0+=",gateway=${CT_GATEWAY}"
  local rc=0
  pct create "$CTID" "${TEMPLATE_STORAGE}:vztmpl/${CT_TEMPLATE}" \
      --hostname "$CT_HOSTNAME" \
      --cores "$CT_CORES" \
      --memory "$CT_RAM" \
      --swap "$CT_SWAP" \
      --rootfs "${CT_STORAGE}:${CT_DISK}" \
      --net0 "$net0" \
      --nameserver "1.1.1.1 8.8.8.8" \
      --unprivileged 1 \
      --features nesting=1 \
      --onboot 1 \
      --ostype debian \
      --description "${APP_TITLE} (Hermes Agent, Gateway + Webapp :${PORT})" \
      --start 0 \
      --password "$CT_PASSWORD" >>"$SETUP_LOG" 2>&1 || rc=$?
  if [ "$rc" -ne 0 ]; then
    # Halbfertige Config kann die ID für Re-Runs blockieren – wegräumen.
    if pct status "$CTID" >/dev/null 2>&1; then
      warn "pct create Exit $rc, CT-Config liegt halbfertig vor – räume auf:"
      pct destroy "$CTID" --purge >>"$SETUP_LOG" 2>&1 || err "Aufräumen fehlgeschlagen – manuell: pct destroy $CTID --purge"
    fi
    die "pct create fehlgeschlagen (Exit $rc, Details: $SETUP_LOG)."
  fi
  ok "Container $CTID erstellt"

  if ! pct start "$CTID" >>"$SETUP_LOG" 2>&1; then
    err "pct start $CTID fehlgeschlagen (Details: $SETUP_LOG)."
    err "Häufigste Ursache: Template-Architektur ≠ Host-Architektur (Host: $(host_arch), Template: $CT_TEMPLATE)."
    err "Neuversuch:  pct destroy $CTID --purge && ${ONE_LINER} --yes"
    exit 1
  fi
  verify_ct_started "$CTID" || exit 1
  ok "Container läuft"

  local ip
  ip="$(wait_ct_network "$CTID")" || die "CT bekam keine IP (DHCP? Bridge $CT_BRIDGE?)."
  ok "CT-IP: $ip"
  verify_ct_dns "$CTID"

  run_inner_setup "$CTID"
  persist_auth
  verify_installation "$CTID"
  print_summary
}

# ── Update ──────────────────────────────────────────────────────────────────
do_update() {
  header "${APP_TITLE} – Update"
  local ct_id
  ct_id="$(find_ct_id_by_hostname "$CT_HOSTNAME")" || die "Kein Container mit Hostname '$CT_HOSTNAME' gefunden.\n  Erst installieren:  ${ONE_LINER} --yes\n  Oder explizit:  ${ONE_LINER} --update --id <N>"
  CTID="$ct_id"

  # Erst starten, dann Netzwerk/DNS – pct exec auf gestopptem CT → Exit 255.
  ensure_ct_running "$ct_id"
  local ip
  ip="$(wait_ct_network "$ct_id")" || die "CT $ct_id bekam keine IP."
  ok "CT-IP: $ip"
  verify_ct_dns "$ct_id"

  # Bestehende Zugangsdaten übernehmen (gleicher Login nach dem Update);
  # nur explizit gesetzte Werte (--web-user/--web-password) erzwingen einen Wechsel.
  local saved_user="$WEB_USER" saved_pass="$WEB_PASSWORD"
  read_back_auth
  [ "$EXPLICIT_WEB_USER" = "1" ] && WEB_USER="$saved_user"
  [ "$EXPLICIT_WEB_PASSWORD" = "1" ] && WEB_PASSWORD="$saved_pass"
  generate_passwords
  CT_PASSWORD=""   # Root-Passwort des CT bleibt unverändert (nur Summary-Anzeige leer)

  info "Update auf CT $ct_id ($ip) – Hermes-Channel '${HERMES_CHANNEL}' ..."
  run_inner_setup "$ct_id"
  persist_auth
  read_back_auth
  verify_installation "$ct_id"
  print_summary
}

# ── Uninstall ───────────────────────────────────────────────────────────────
do_uninstall() {
  header "${APP_TITLE} – Entfernen"
  local ct_id
  ct_id="$(find_ct_id_by_hostname "$CT_HOSTNAME")" || die "Kein Container mit Hostname '$CT_HOSTNAME' gefunden.\n  Installieren:  ${ONE_LINER} --yes\n  Oder explizit:  ${ONE_LINER} --uninstall --id <N> --yes"
  CTID="$ct_id"

  warn "Container $ct_id ($CT_HOSTNAME) wird GESTOPPT und GELÖSCHT."
  warn "Darin: komplette Hermes-Daten (Sessions, Memory, Skills, Keys, .env)!"
  if ! $ASSUME_YES; then
    local arc=0
    ask_yes_no "Wirklich löschen? (ja/NEIN): " || arc=$?
    if [ "$arc" -eq 2 ]; then
      die "Keine Bestätigung erhalten (kein Terminal?) – nichts gelöscht.\n  Erzwingen:  ${ONE_LINER} --uninstall --id $ct_id --yes"
    elif [ "$arc" -ne 0 ]; then
      info "Abgebrochen – nichts gelöscht."
      return 0
    fi
  fi
  pct stop "$ct_id" >/dev/null 2>&1 || true
  pct destroy "$ct_id" --purge
  ok "Container $ct_id entfernt."
}

# ── Status ──────────────────────────────────────────────────────────────────
do_status() {
  header "${APP_TITLE} – Status"
  local ct_id
  ct_id="$(find_ct_id_by_hostname "$CT_HOSTNAME")" || die "Kein Container mit Hostname '$CT_HOSTNAME' gefunden.\n  Installieren:  ${ONE_LINER} --yes"
  CTID="$ct_id"

  local st; st="$(pct status "$ct_id" 2>/dev/null | awk '{print $2}')"
  info "CT $ct_id ($CT_HOSTNAME): ${st:-unbekannt}"
  if ! ct_running "$ct_id"; then
    warn "Container ist gestoppt – Webapp nicht erreichbar."
    info "Starten:  pct start $ct_id   |   Update inkl. Start:  ${ONE_LINER} --update --id $ct_id"
    return 0
  fi

  local ip; ip="$(wait_ct_network "$ct_id" || true)"
  read_back_auth   # erst den persistierten Port/Zugang laden, dann prüfen
  local svc en code ver
  svc="$(pct exec "$ct_id" -- systemctl is-active hermes-gateway.service 2>/dev/null | head -1 || true)"
  en="$(pct exec "$ct_id" -- systemctl is-enabled hermes-gateway.service 2>/dev/null | head -1 || true)"
  if [ "$svc" = "active" ]; then ok "Gateway:  hermes-gateway.service läuft (enabled: ${en:-?})"; else err "Gateway:  hermes-gateway.service läuft NICHT (${svc:-unbekannt})"; fi
  code="$(pct exec "$ct_id" -- curl -sL -o /dev/null -w '%{http_code}' --max-time 5 "http://127.0.0.1:${PORT}/api/status" 2>/dev/null || true)"
  if [ "$code" = "200" ]; then ok "Webapp:   http://${ip:-<IP>}:${PORT} antwortet (HTTP 200)"; else warn "Webapp:   HTTP-Code ${code:-unbekannt} auf http://127.0.0.1:${PORT}/api/status"; fi
  ver="$(pct exec "$ct_id" -- "$HERMES_BIN" --version 2>/dev/null || true)"
  info "Hermes:   ${ver:-unbekannt}"

  if [ -n "$WEB_PASSWORD" ]; then
    echo -e "  Zugang:   ${GREEN}http://${ip:-<IP>}:${PORT}${NC}  ·  Benutzer: ${GREEN}${WEB_USER}${NC}  ·  Passwort: ${GREEN}${WEB_PASSWORD}${NC}"
  else
    warn "Webapp-Login: keine Zugangsdaten im CT hinterlegt (Update ausführen: ${ONE_LINER} --update --id $ct_id)."
  fi
  if pct exec "$ct_id" -- test -s /root/.hermes/auth.json >/dev/null 2>&1; then
    ok "Provider: Login vorhanden (auth.json)"
  else
    warn "Provider: noch kein Login – Setup-Guide in der Webapp oder 'hermes setup' im CT."
  fi
  info "Logs:     pct exec $ct_id -- journalctl -u hermes-gateway -e"
  return 0
}

# ── Main ────────────────────────────────────────────────────────────────────
case "$MODE" in
  install)   do_install ;;
  update)    do_update ;;
  uninstall) do_uninstall ;;
  status)    do_status ;;
  *)         die "Unbekannter Modus: $MODE" ;;
esac
