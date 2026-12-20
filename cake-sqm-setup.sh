#!/usr/bin/env bash
# CAKE SQM interactive installer
# Author: github.com/galpt
# Sources used for syntax/options/examples:
#  - tc-cake manual: https://man7.org/linux/man-pages/man8/tc-cake.8.html
#  - CAKE / IFB examples: https://www.bufferbloat.net/projects/codel/wiki/Cake
#  - OpenWrt SQM (IFB usage): https://openwrt.org/docs/guide-user/network/traffic-shaping/sqm
#  - OpenWrt init scripts / hotplug: https://openwrt.org/docs/techref/initscripts
#    https://openwrt.org/docs/guide-user/base-system/hotplug

# Ensure we run under bash (some desktop/file-manager runners and OpenWrt invoke /bin/sh).
# This block must stay POSIX sh: it runs before bash is guaranteed.
if [ -z "${BASH_VERSION-}" ]; then
  if command -v bash >/dev/null 2>&1; then
    exec bash "$0" "$@"
  fi
  echo "ERROR: this script requires bash. Install bash and re-run." >&2
  exit 1
fi

set -euo pipefail
IFS=$'\n\t'

PROG_NAME=$(basename "$0")
SCRIPT_PATH=$(readlink -f "$0")
readonly PROG_NAME SCRIPT_PATH

readonly CONF_DIR="/etc/cake-sqm"
readonly LOCK_ROOT="/var/lock"
readonly IFNAME_MAX=15                   # IFNAMSIZ (16) minus the trailing NUL
readonly IFB_PREFIX="ifb-"               # IFB name owned by this script: ifb-<iface>
readonly IFB_HASHED_PREFIX="ifbh-"       # used when ifb-<iface> would exceed IFNAME_MAX
readonly SQM_SCRIPTS_IFB_PREFIX="ifb4"   # IFB naming used by OpenWrt sqm-scripts
readonly RESTORE_WAIT_SECONDS=30
readonly LOCK_WAIT_SECONDS=60
readonly DEFAULT_RTT_PRESET="oceanic"   # configs saved before the RTT choice existed used oceanic
readonly DEFAULT_MEMLIMIT="32mb"        # per-direction CAKE memory cap; configs saved before the choice existed used 32mb

readonly PERSIST_BACKENDS=(SystemdPersistence ProcdPersistence)
readonly SYSTEMD_UNIT="/etc/systemd/system/cake-sqm-restore@.service"
readonly SYSTEMD_SCRIPT="/usr/local/sbin/cake-sqm-setup"
readonly PROCD_START=99
readonly PROCD_INIT="/etc/init.d/cake-sqm"
readonly PROCD_HOTPLUG="/etc/hotplug.d/iface/99-cake-sqm"
readonly PROCD_SCRIPT="/usr/sbin/cake-sqm-setup"
readonly SYSUPGRADE_CONF="/etc/sysupgrade.conf"
readonly SYSUPGRADE_BEGIN="# cake-sqm-setup: begin"
readonly SYSUPGRADE_END="# cake-sqm-setup: end"

# ─── Output helpers ──────────────────────────────────────────────────────────

_colored() {  # _colored ANSI_CODE MESSAGE... — colour only on a terminal (keeps syslog clean)
  local code=$1 IFS=' '
  shift
  if [ -t 1 ]; then
    printf "\033[%sm%s\033[0m\n" "$code" "$*"
  else
    printf '%s\n' "$*"
  fi
}
_green() { _colored "1;32" "$@"; }
_yellow() { _colored "1;33" "$@"; }
_red() { _colored "1;31" "$@"; }
die() { _red "ERROR: $*" >&2; exit 1; }

Str::join() {  # Str::join SEPARATOR ITEMS...
  local sep=$1 out="" item
  shift
  for item in "$@"; do
    out+="${out:+$sep}$item"
  done
  printf '%s' "$out"
}

Str::contains() {  # Str::contains NEEDLE ITEMS...
  local needle=$1 item
  shift
  for item in "$@"; do
    [ "$item" = "$needle" ] && return 0
  done
  return 1
}

# ─── Environment ─────────────────────────────────────────────────────────────

Env::require_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "required command '$1' not found."
}

Env::ensure_prereqs() {
  Env::require_cmd ip
  Env::require_cmd tc
}

Env::ensure_root() {
  if [ "$EUID" -eq 0 ]; then
    return 0
  fi
  command -v sudo >/dev/null 2>&1 || die "root privileges are required (run as root; 'sudo' is not installed)."
  echo
  echo "This script needs root — trying to re-run with sudo..."
  exec sudo bash "$SCRIPT_PATH" "$@"
}

Iface::is_valid_name() {
  local name=$1
  [ "${#name}" -le "$IFNAME_MAX" ] &&
    [[ "$name" =~ ^[A-Za-z0-9_.:@+][A-Za-z0-9_.:@+-]*$ ]] &&
    [ "$name" != "." ] && [ "$name" != ".." ]
}

Iface::require_valid_name() {
  Iface::is_valid_name "$1" || die "invalid interface name '$1'."
}

Platform::_os_release_value() {  # Platform::_os_release_value FILE KEY -> value with surrounding quotes removed
  local line
  [ -f "$1" ] || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    if [[ "$line" =~ ^$2=[\"\']?([^\"\']*)[\"\']?$ ]]; then
      printf '%s' "${BASH_REMATCH[1]}"
      return 0
    fi
  done < "$1"
  return 1
}

Platform::is_openwrt() {
  [ -f /etc/openwrt_release ]
}

Platform::name() {
  local name
  if Platform::is_openwrt; then
    name=$(Platform::_os_release_value /etc/openwrt_release DISTRIB_DESCRIPTION) || name="OpenWrt"
  else
    name=$(Platform::_os_release_value /etc/os-release PRETTY_NAME) || name="Linux"
  fi
  printf '%s' "$name"
}

Platform::print() {
  local backend
  if Platform::is_openwrt; then
    echo "Platform   : $(Platform::name)  [OpenWrt detected]"
  else
    echo "Platform   : $(Platform::name)  [standard Linux detected]"
  fi
  if backend=$(Persistence::backend); then
    echo "Persistence: $(send "$backend" describe)"
  else
    _yellow "Persistence: unavailable (neither systemd nor OpenWrt procd detected)"
  fi
}

# ─── Interfaces ──────────────────────────────────────────────────────────────

Iface::exists() {
  ip link show dev "$1" >/dev/null 2>&1
}

Ifb::list_all() {
  # Every IFB device, by kernel link type (independent of how it is named).
  ip -o link show type ifb 2>/dev/null | awk -F': ' '{ split($2, name, "@"); print name[1] }'
}

Ifb::is_ifb() {
  local ifbs
  mapfile -t ifbs < <(Ifb::list_all)
  Str::contains "$1" "${ifbs[@]}"
}

Iface::detect() {
  local path name type addr ifbs addrs
  mapfile -t ifbs < <(Ifb::list_all)
  INTERFACES=()
  for path in /sys/class/net/*; do
    name=${path##*/}
    # Hide loopback and IFB helpers (by kernel type, or by name for very old iproute2)
    if [ "$name" = "lo" ] || Str::contains "$name" "${ifbs[@]}" || [[ "$name" == ifb* ]]; then
      continue
    fi
    type="virtual"
    if [ -d "$path/wireless" ]; then
      type="wireless"
    elif [ -L "$path/device" ]; then
      type="ethernet"
    fi
    mapfile -t addrs < <(ip -4 -o addr show dev "$name" 2>/dev/null | awk '{print $4}')
    addr=$(Str::join ',' "${addrs[@]}")
    INTERFACES+=("$name|$type|${addr:-(no addr)}")
  done
}

# ─── Bandwidth ───────────────────────────────────────────────────────────────

Bandwidth::parse() {
  # Normalise user input. Prints UNLIMITED, AUTO or <n>kbit|Mbit|Gbit; fails on anything else.
  # Accepts: 10, 10M, 10Mbit, 500k, 1G, unlimited/u/empty, auto (case-insensitive).
  local raw=${1,,}
  raw=${raw//[[:space:]]/}
  case "$raw" in
    ""|u|unlimited) echo UNLIMITED; return 0 ;;
    auto) echo AUTO; return 0 ;;
  esac
  [[ "$raw" =~ ^([1-9][0-9]*)([kmg]?)(bit)?$ ]] || return 1
  case "${BASH_REMATCH[2]}" in
    k) echo "${BASH_REMATCH[1]}kbit" ;;
    g) echo "${BASH_REMATCH[1]}Gbit" ;;
    *) echo "${BASH_REMATCH[1]}Mbit" ;;   # plain numbers default to Mbit
  esac
}

Bandwidth::is_rate() {
  [[ "$1" =~ ^[1-9][0-9]*(kbit|Mbit|Gbit)$ ]]
}

Bandwidth::is_saved_value() {
  [ "$1" = SKIP ] || [ "$1" = UNLIMITED ] || Bandwidth::is_rate "$1"
}

Bandwidth::describe() {
  if [ "$1" = SKIP ]; then echo "(skipped)"; else echo "$1"; fi
}

Bandwidth::autodetect() {
  # Physical link rate via ethtool (wired) or iw (wireless). Prints e.g. 1000Mbit.
  local ifc=$1 out
  if command -v ethtool >/dev/null 2>&1; then
    out=$(ethtool "$ifc" 2>/dev/null || true)
    if [[ "$out" =~ Speed:[[:space:]]*([1-9][0-9]*)Mb/s ]]; then
      echo "${BASH_REMATCH[1]}Mbit"
      return 0
    fi
  fi
  if command -v iw >/dev/null 2>&1; then
    out=$(iw dev "$ifc" link 2>/dev/null || true)
    if [[ "$out" =~ tx\ bitrate:[[:space:]]*([1-9][0-9]*)(\.[0-9]+)?[[:space:]]*MBit/s ]]; then
      echo "${BASH_REMATCH[1]}Mbit"
      return 0
    fi
  fi
  return 1
}

Bandwidth::resolve() {  # Bandwidth::resolve RAW IFACE -> UNLIMITED or a rate (AUTO is resolved)
  local value detected
  value=$(Bandwidth::parse "$1") || return 1
  if [ "$value" = AUTO ]; then
    if ! detected=$(Bandwidth::autodetect "$2"); then
      _yellow "Autodetect failed for $2." >&2
      return 1
    fi
    echo "Autodetected link speed: $detected" >&2
    value=$detected
  fi
  echo "$value"
}

# ─── Prompts ─────────────────────────────────────────────────────────────────

Ui::ask_yes_no() {
  local answer
  read -rp "$1 [Y/n]: " answer
  [[ "${answer:-Y}" =~ ^([yY][eE][sS]|[yY])$ ]]
}

Ui::prompt_rate() {  # Ui::prompt_rate OUTVAR LABEL IFACE
  local outvar=$1 label=$2 ifc=$3 raw value
  while true; do
    read -rp "Enter $label rate (e.g. 10M, 800k, 'auto', or 'unlimited'): " raw
    if value=$(Bandwidth::resolve "$raw" "$ifc"); then
      printf -v "$outvar" '%s' "$value"
      return 0
    fi
    echo "Invalid input — try again."
  done
}

Ui::prompt_direction() {  # Ui::prompt_direction OUTVAR QUESTION LABEL IFACE -> SKIP or a rate
  local outvar=$1 question=$2 label=$3 ifc=$4 resp value
  read -rp "$question [Y/n or enter bandwidth directly]: " resp
  case "${resp,,}" in
    ""|y|yes)
      Ui::prompt_rate "$outvar" "$label" "$ifc" ;;
    n|no)
      printf -v "$outvar" '%s' SKIP ;;
    *)
      if value=$(Bandwidth::resolve "$resp" "$ifc"); then
        printf -v "$outvar" '%s' "$value"
      else
        echo "Unrecognized input '$resp' — treating as 'no'."
        printf -v "$outvar" '%s' SKIP
      fi
      ;;
  esac
}

Ui::prompt_deploy_mode() {
  local mode
  echo
  echo "Select deployment mode:"
  echo "  1) Desktop — uses 'flows' (recommended for VPN users; no per-host tracking)"
  echo "  2) Router  — uses 'dual-srchost'/'dual-dsthost' (per-host flow fairness)"
  echo
  while true; do
    read -rp "Choice [1/2] (default: 1): " mode
    case "${mode:-1}" in
      1|desktop|Desktop) MODE="desktop"; return 0 ;;
      2|router|Router) MODE="router"; return 0 ;;
      *) echo "Invalid choice — enter 1 (desktop) or 2 (router)." ;;
    esac
  done
}

Ui::prompt_rtt_preset() {
  local choice
  echo
  echo "Select CAKE RTT preset:"
  echo "  1) oceanic  — 300 ms: tolerant of long intercontinental paths. Recommended when"
  echo "                sites without a CDN (e.g. academic sites in Japan seen from Indonesia)"
  echo "                load very slowly or time out with 'internet'."
  echo "  2) internet — 100 ms: tighter latency control; best when most traffic is nearby/CDN."
  echo
  while true; do
    read -rp "Choice [1/2] (default: 1): " choice
    case "${choice:-1}" in
      1|oceanic) RTT_PRESET="oceanic"; return 0 ;;
      2|internet) RTT_PRESET="internet"; return 0 ;;
      *) echo "Invalid choice — enter 1 (oceanic) or 2 (internet)." ;;
    esac
  done
}

Ui::prompt_memlimit() {
  local raw
  while true; do
    read -rp "Enter CAKE memlimit per direction (e.g. 8mb, 32mb) [default: $DEFAULT_MEMLIMIT]: " raw
    raw=${raw//[[:space:]]/}
    if Cake::is_memlimit "${raw:-$DEFAULT_MEMLIMIT}"; then
      MEMLIMIT=${raw:-$DEFAULT_MEMLIMIT}
      return 0
    fi
    echo "Invalid input — enter a size such as 8mb, 32mb or 65536."
  done
}

# ─── CAKE ────────────────────────────────────────────────────────────────────

Cake::is_mode() {
  [ "$1" = desktop ] || [ "$1" = router ]
}

Cake::is_rtt_preset() {
  [ "$1" = oceanic ] || [ "$1" = internet ]
}

Cake::is_memlimit() {
  [[ "$1" =~ ^[0-9]+([KkMmGg]?[Bb])?$ ]]
}

Cake::build_opts() {  # Cake::build_opts MODE RTT_PRESET MEMLIMIT -> sets EGRESS_OPTS / INGRESS_OPTS
  local mode=$1 rtt=$2 memlimit=$3
  Cake::is_rtt_preset "$rtt" || die "unknown RTT preset '$rtt'."
  Cake::is_memlimit "$memlimit" || die "invalid memlimit '$memlimit'."
  case "$mode" in
    desktop)
      EGRESS_OPTS=("$rtt" diffserv4 conservative flows split-gso nonat nowash memlimit "$memlimit")
      INGRESS_OPTS=(ingress "$rtt" diffserv4 conservative flows split-gso nonat nowash memlimit "$memlimit")
      ;;
    router)
      EGRESS_OPTS=("$rtt" diffserv4 conservative dual-srchost split-gso nat nowash memlimit "$memlimit")
      INGRESS_OPTS=(ingress "$rtt" diffserv4 conservative dual-dsthost split-gso nat nowash memlimit "$memlimit")
      ;;
    *) die "unknown deployment mode '$mode'." ;;
  esac
}

Cake::present_on() {
  local out
  out=$(tc qdisc show dev "$1" 2>/dev/null) || return 1
  [[ "$out" =~ (^|[[:space:]])cake[[:space:]] ]]
}

Cake::apply() {  # Cake::apply DEV BANDWIDTH OPTS...
  local dev=$1 bw=$2 shaper
  shift 2
  if [ "$bw" = UNLIMITED ]; then
    shaper=(unlimited)
  else
    shaper=(bandwidth "$bw")
  fi
  _yellow "Applying: tc qdisc replace dev $dev root cake $(Str::join ' ' "${shaper[@]}" "$@")"
  tc qdisc replace dev "$dev" root cake "${shaper[@]}" "$@" || die "failed to apply CAKE on $dev."
}

# ─── IFB management ──────────────────────────────────────────────────────────

Ifb::_fnv1a32_hex() {
  # 32-bit FNV-1a of the argument's bytes, as 8 hex digits (pure bash, no cksum needed).
  local LC_ALL=C
  local str=$1 hash=2166136261 i byte
  for ((i = 0; i < ${#str}; i++)); do
    printf -v byte '%d' "'${str:i:1}"
    hash=$(( ((hash ^ (byte & 0xFF)) * 16777619) & 0xFFFFFFFF ))
  done
  printf '%08x' "$hash"
}

Ifb::name_for() {
  # The IFB this script owns for IFACE; always a valid interface name.
  local candidate="${IFB_PREFIX}$1"
  if [ "${#candidate}" -le "$IFNAME_MAX" ]; then
    echo "$candidate"
  else
    echo "${IFB_HASHED_PREFIX}$(Ifb::_fnv1a32_hex "$1")"
  fi
}

Ifb::_candidates_for() {
  # Names this script, its older versions, or OpenWrt sqm-scripts may have used for IFACE.
  local legacy="${IFB_PREFIX}$1" sqm="${SQM_SCRIPTS_IFB_PREFIX}$1"
  printf '%s\n' "$(Ifb::name_for "$1")" "${legacy:0:IFNAME_MAX}" "${sqm:0:IFNAME_MAX}" | sort -u
}

Ifb::redirect_targets() {
  # Devices that DEV's ingress filters currently redirect to (whatever tool created them).
  { tc filter show dev "$1" parent ffff: 2>/dev/null || true; } |
    sed -n 's/.*[Rr]edirect to device \([^)]*\)).*/\1/p' | sort -u
}

Ifb::_referenced_globally() {
  local path
  for path in /sys/class/net/*; do
    Ifb::redirect_targets "${path##*/}"
  done | sort -u
}

Ifb::_teardown() {
  if ip link del dev "$1" 2>/dev/null; then
    echo "Removed IFB $1"
  else
    _yellow "WARNING: could not delete IFB $1"
  fi
}

Ifb::detach() {  # Ifb::detach IFACE [KEEP_IFB]
  # Removes IFACE's ingress redirect, then deletes every IFB left unused by that:
  # the IFBs it redirected to plus known-name orphans (sqm-scripts, older versions).
  # Only IFB-type devices that no other interface redirects to are ever deleted.
  local ifc=$1 keep=${2-} name previous candidates stale referenced ifbs
  mapfile -t previous < <(Ifb::redirect_targets "$ifc")
  tc qdisc del dev "$ifc" ingress 2>/dev/null || true
  mapfile -t candidates < <(Ifb::_candidates_for "$ifc")
  mapfile -t stale < <(printf '%s\n' "${previous[@]}" "${candidates[@]}" | sort -u)
  mapfile -t referenced < <(Ifb::_referenced_globally)
  mapfile -t ifbs < <(Ifb::list_all)
  for name in "${stale[@]}"; do
    if [ -z "$name" ] || [ "$name" = "$keep" ] || ! Str::contains "$name" "${ifbs[@]}" ||
      Str::contains "$name" "${referenced[@]}"; then
      continue
    fi
    Ifb::_teardown "$name"
  done
}

Ifb::attach() {  # Ifb::attach IFACE IFB
  local ifc=$1 ifb=$2 referenced
  mapfile -t referenced < <(Ifb::_referenced_globally)
  if Str::contains "$ifb" "${referenced[@]}"; then
    die "$ifb is already the ingress IFB of another interface."
  fi
  if Iface::exists "$ifb"; then
    Ifb::is_ifb "$ifb" || die "$ifb exists but is not an IFB device."
  else
    if command -v modprobe >/dev/null 2>&1; then
      # numifbs=0 stops the module from creating unused ifb0/ifb1 devices on first load
      modprobe ifb numifbs=0 2>/dev/null || modprobe ifb 2>/dev/null || true
    fi
    ip link add dev "$ifb" type ifb || die "could not create IFB $ifb (is the ifb kernel module available?)."
  fi
  ip link set dev "$ifb" up || die "could not bring up $ifb."
  tc qdisc add dev "$ifc" handle ffff: ingress || die "could not add an ingress qdisc on $ifc."
  # protocol all: shape IPv4, IPv6 and everything else, not just IPv4.
  # action ctinfo restores the DSCP a classifier stored in the connection's
  # conntrack mark (low 6 bits) onto each arriving packet before it reaches the
  # shaper, so CAKE sees per-flow DSCP on the ingress (download) direction too.
  # It needs the act_ctinfo kernel action; where that is unavailable the plain
  # redirect is used instead, and where nothing marks the connmark it is a
  # harmless no-op (restores DSCP 0).
  if ! tc filter add dev "$ifc" parent ffff: protocol all prio 10 u32 match u32 0 0 \
        action ctinfo dscp 0x0000003f \
        action mirred egress redirect dev "$ifb" 2>/dev/null; then
    tc filter add dev "$ifc" parent ffff: protocol all prio 10 u32 match u32 0 0 \
      action mirred egress redirect dev "$ifb" || die "could not redirect $ifc ingress to $ifb."
  fi
}

# ─── Shaping (apply / remove) ────────────────────────────────────────────────

Shaper::apply() {  # Shaper::apply IFACE UPLOAD DOWNLOAD MODE RTT_PRESET MEMLIMIT (SKIP leaves a direction untouched)
  local ifc=$1 up=$2 down=$3 mode=$4 rtt=$5 memlimit=$6 ifb
  Cake::build_opts "$mode" "$rtt" "$memlimit"
  if [ "$up" != SKIP ]; then
    echo "- Setting egress CAKE on $ifc"
    Cake::apply "$ifc" "$up" "${EGRESS_OPTS[@]}"
  fi
  if [ "$down" != SKIP ]; then
    ifb=$(Ifb::name_for "$ifc")
    echo "- Preparing IFB $ifb and ingress redirect"
    Ifb::detach "$ifc" "$ifb"
    Ifb::attach "$ifc" "$ifb"
    echo "- Setting ingress CAKE on $ifb"
    Cake::apply "$ifb" "$down" "${INGRESS_OPTS[@]}"
  fi
}

Shaper::remove() {
  tc qdisc del dev "$1" root 2>/dev/null || true
  Ifb::detach "$1"
  echo "Removed CAKE (if present) from $1 and cleaned up its IFB devices."
}

Shaper::show() {
  local ifc=$1 ifb
  echo
  echo "Current qdisc state for $ifc and its IFB (if present):"
  tc -s qdisc show dev "$ifc" || true
  while read -r ifb; do
    echo
    tc -s qdisc show dev "$ifb" || true
  done < <(Ifb::redirect_targets "$ifc")
}

# ─── Saved configuration ─────────────────────────────────────────────────────

Config::path() {
  printf '%s/%s.conf' "$CONF_DIR" "$1"
}

Config::save() {  # Config::save IFACE UPLOAD DOWNLOAD MODE RTT_PRESET MEMLIMIT
  local path
  path=$(Config::path "$1")
  mkdir -p "$CONF_DIR" || return 1
  cat > "$path.tmp" <<PERSIST || return 1
# CAKE SQM config for $1 — auto-generated by cake-sqm-setup.sh
IFACE="$1"
UPLOAD_BW="$2"
DOWNLOAD_BW="$3"
MODE="$4"
RTT_PRESET="$5"
MEMLIMIT="$6"
PERSIST
  chmod 644 "$path.tmp" && mv -f "$path.tmp" "$path" || return 1
  _green "Saved configuration to $path"
}

Config::load() {  # Config::load IFACE -> sets CONF_UP / CONF_DOWN / CONF_MODE / CONF_RTT / CONF_MEMLIMIT (parsed, never sourced)
  local ifc=$1 path line iface=""
  path=$(Config::path "$ifc")
  [ -f "$path" ] || die "no saved config found for $ifc ($path)"
  CONF_UP="" CONF_DOWN="" CONF_MODE="" CONF_RTT=$DEFAULT_RTT_PRESET CONF_MEMLIMIT=$DEFAULT_MEMLIMIT
  while IFS= read -r line || [ -n "$line" ]; do
    [[ "$line" =~ ^([A-Z_]+)=\"([^\"]*)\"$ ]] || continue
    case "${BASH_REMATCH[1]}" in
      IFACE) iface=${BASH_REMATCH[2]} ;;
      UPLOAD_BW) CONF_UP=${BASH_REMATCH[2]} ;;
      DOWNLOAD_BW) CONF_DOWN=${BASH_REMATCH[2]} ;;
      MODE) CONF_MODE=${BASH_REMATCH[2]} ;;
      RTT_PRESET) CONF_RTT=${BASH_REMATCH[2]} ;;
      MEMLIMIT) CONF_MEMLIMIT=${BASH_REMATCH[2]} ;;
    esac
  done < "$path"
  [ "$iface" = "$ifc" ] || die "$path: IFACE '$iface' does not match '$ifc'."
  Bandwidth::is_saved_value "$CONF_UP" || die "$path: invalid UPLOAD_BW '$CONF_UP'."
  Bandwidth::is_saved_value "$CONF_DOWN" || die "$path: invalid DOWNLOAD_BW '$CONF_DOWN'."
  Cake::is_mode "$CONF_MODE" || die "$path: invalid MODE '$CONF_MODE'."
  Cake::is_rtt_preset "$CONF_RTT" || die "$path: invalid RTT_PRESET '$CONF_RTT'."
  Cake::is_memlimit "$CONF_MEMLIMIT" || die "$path: invalid MEMLIMIT '$CONF_MEMLIMIT'."
}

Config::remove() {
  local path
  path=$(Config::path "$1")
  if [ -f "$path" ]; then
    rm -f "$path"
    echo "Removed saved config: $path"
  fi
  rmdir "$CONF_DIR" 2>/dev/null || true
}

Config::others_exist() {  # Config::others_exist IFACE -> true if another interface is persisted
  local conf
  for conf in "$CONF_DIR"/*.conf; do
    if [ -f "$conf" ] && [ "$conf" != "$(Config::path "$1")" ]; then
      return 0
    fi
  done
  return 1
}

# ─── Locking (boot restore and hotplug restore may race) ─────────────────────

Lock::release() {
  rmdir "$LOCK_HELD" 2>/dev/null || true
}

Lock::acquire() {  # Lock::acquire NAME — atomic mkdir lock, released on exit
  local dir="$LOCK_ROOT/cake-sqm-$1.lock" waited=0
  mkdir -p "$LOCK_ROOT"
  while ! mkdir "$dir" 2>/dev/null; do
    if [ "$waited" -ge "$LOCK_WAIT_SECONDS" ]; then
      _yellow "WARNING: taking over stale lock $dir"
      break
    fi
    sleep 1
    waited=$((waited + 1))
  done
  LOCK_HELD=$dir
  trap Lock::release EXIT
}

# ─── Minimal class support ───────────────────────────────────────────────────
# Classes are namespaces of functions named Class::method. `send` dispatches a
# method on a class, walking up the inheritance chain (CLASS_PARENT) until it
# finds an implementation, and passes the receiving class as the first argument
# ("self"), so base-class methods can call overridden hooks polymorphically.

declare -A CLASS_PARENT=()

class_extends() {  # class_extends CHILD PARENT
  CLASS_PARENT[$1]=$2
}

send() {  # send CLASS METHOD ARGS...
  local self=$1 method=$2 class=$1
  shift 2
  while [ -n "$class" ]; do
    if declare -F "$class::$method" >/dev/null; then
      "$class::$method" "$self" "$@"
      return
    fi
    class=${CLASS_PARENT[$class]-}
  done
  die "BUG: class '$self' does not implement '$method'."
}

abstract() {
  die "BUG: abstract method ${FUNCNAME[1]} called on '$1'."
}

# ─── Persistence backends ────────────────────────────────────────────────────

# PersistenceBackend (abstract). Subclasses implement the hooks; install/uninstall
# are shared template methods that drive them in a fixed order.

PersistenceBackend::available() { abstract "$@"; }
PersistenceBackend::describe() { abstract "$@"; }
PersistenceBackend::script_path() { abstract "$@"; }   # stable copy used at boot
PersistenceBackend::write_files() { abstract "$@"; }   # shared files (unit/init/hotplug)
PersistenceBackend::enable() { abstract "$@"; }        # enable restore for one IFACE
PersistenceBackend::disable() { abstract "$@"; }       # disable restore for one IFACE
PersistenceBackend::remove_files() { abstract "$@"; }  # undo write_files

PersistenceBackend::install() {  # install SELF IFACE
  local self=$1 ifc=$2 dest
  dest=$(send "$self" script_path)
  PersistenceBackend::_install_script "$dest" || return 1
  send "$self" write_files || return 1
  send "$self" enable "$ifc"
}

PersistenceBackend::uninstall() {  # uninstall SELF IFACE
  local self=$1 ifc=$2
  send "$self" disable "$ifc" || return 1
  Config::others_exist "$ifc" && return 0   # shared files still serve other interfaces
  send "$self" remove_files || return 1
  rm -f "$(send "$self" script_path)"
}

PersistenceBackend::_install_script() {
  # Copy this script to a stable path so boot restore never depends on where it was cloned.
  local dest=$1
  [ "$SCRIPT_PATH" = "$dest" ] && return 0
  mkdir -p "${dest%/*}" && cp "$SCRIPT_PATH" "$dest.tmp" && chmod 755 "$dest.tmp" && mv -f "$dest.tmp" "$dest"
}

# SystemdPersistence — regular Linux distributions.

class_extends SystemdPersistence PersistenceBackend

SystemdPersistence::available() {
  [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1 &&
    command -v systemd-escape >/dev/null 2>&1
}

SystemdPersistence::describe() {
  echo "systemd (cake-sqm-restore@<iface>.service)"
}

SystemdPersistence::script_path() {
  echo "$SYSTEMD_SCRIPT"
}

SystemdPersistence::_instance() {  # unit instance name; systemd-escape keeps any IFACE valid
  local escaped
  escaped=$(systemd-escape -- "$2") || return 1
  echo "cake-sqm-restore@$escaped.service"
}

SystemdPersistence::write_files() {
  # %I is the unescaped instance, i.e. the real interface name
  cat > "$SYSTEMD_UNIT" <<UNIT || return 1
[Unit]
Description=CAKE SQM restore for %I
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=$SYSTEMD_SCRIPT --restore %I
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
UNIT
  chmod 644 "$SYSTEMD_UNIT" || return 1
  systemctl daemon-reload
}

SystemdPersistence::enable() {
  local unit
  unit=$(SystemdPersistence::_instance "$@") || return 1
  systemctl enable "$unit" || return 1
  _green "Enabled systemd service: $unit"
}

SystemdPersistence::disable() {
  local unit
  unit=$(SystemdPersistence::_instance "$@") || return 1
  if systemctl is-enabled --quiet "$unit" 2>/dev/null; then
    systemctl disable "$unit" || return 1
    echo "Disabled systemd service: $unit"
  fi
}

SystemdPersistence::remove_files() {
  rm -f "$SYSTEMD_UNIT" || return 1
  systemctl daemon-reload
}

# ProcdPersistence — OpenWrt. One init script restores every saved interface at
# boot; a hotplug handler re-applies on ifup (PPPoE and other recreated devices).

class_extends ProcdPersistence PersistenceBackend

ProcdPersistence::available() {
  [ -f /etc/rc.common ] && [ -d /etc/hotplug.d/iface ] && command -v logger >/dev/null 2>&1
}

ProcdPersistence::describe() {
  echo "OpenWrt procd ($PROCD_INIT + $PROCD_HOTPLUG)"
}

ProcdPersistence::script_path() {
  echo "$PROCD_SCRIPT"
}

ProcdPersistence::write_files() {
  cat > "$PROCD_INIT" <<INIT || return 1
#!/bin/sh /etc/rc.common
# Generated by cake-sqm-setup: restores CAKE at boot for every interface in $CONF_DIR.

START=$PROCD_START

start() {
	local conf
	for conf in $CONF_DIR/*.conf; do
		[ -f "\$conf" ] || continue
		( $PROCD_SCRIPT --restore "\$(basename "\$conf" .conf)" 2>&1 | logger -t cake-sqm ) &
	done
}
INIT
  cat > "$PROCD_HOTPLUG" <<HOTPLUG || return 1
#!/bin/sh
# Generated by cake-sqm-setup: re-applies CAKE when a configured device comes up
# (covers PPPoE and other devices that are recreated on reconnect).

[ "\$ACTION" = ifup ] || exit 0
[ -n "\$DEVICE" ] && [ -f "$CONF_DIR/\$DEVICE.conf" ] || exit 0
( $PROCD_SCRIPT --restore "\$DEVICE" 2>&1 | logger -t cake-sqm ) &
HOTPLUG
  chmod 755 "$PROCD_INIT" && chmod 644 "$PROCD_HOTPLUG" || return 1
  "$PROCD_INIT" enable || return 1
  ProcdPersistence::_sysupgrade_register || return 1
  echo "Registered persistence files in $SYSUPGRADE_CONF so they survive firmware upgrades."
}

ProcdPersistence::enable() {
  # The init script and hotplug handler pick up every saved config: nothing per interface.
  _green "Enabled $PROCD_INIT (boot) and $PROCD_HOTPLUG (interface up) for $2"
}

ProcdPersistence::disable() {
  return 0   # removing the interface's saved config is what disables it
}

ProcdPersistence::remove_files() {
  if [ -x "$PROCD_INIT" ]; then
    "$PROCD_INIT" disable || return 1
  fi
  rm -f "$PROCD_INIT" "$PROCD_HOTPLUG" || return 1
  ProcdPersistence::_sysupgrade_unregister || return 1
  echo "Removed $PROCD_INIT and $PROCD_HOTPLUG"
}

ProcdPersistence::_sysupgrade_unregister() {
  [ -f "$SYSUPGRADE_CONF" ] || return 0
  sed -i "/^$SYSUPGRADE_BEGIN\$/,/^$SYSUPGRADE_END\$/d" "$SYSUPGRADE_CONF"
}

ProcdPersistence::_sysupgrade_register() {
  # Keep config, init script, its enable link, hotplug handler and script across sysupgrade.
  ProcdPersistence::_sysupgrade_unregister || return 1
  if [ -s "$SYSUPGRADE_CONF" ] && [ -n "$(tail -c 1 "$SYSUPGRADE_CONF")" ]; then
    echo >> "$SYSUPGRADE_CONF" || return 1
  fi
  printf '%s\n' "$SYSUPGRADE_BEGIN" "$CONF_DIR/" "$PROCD_INIT" "/etc/rc.d/S${PROCD_START}cake-sqm" \
    "$PROCD_HOTPLUG" "$PROCD_SCRIPT" "$SYSUPGRADE_END" >> "$SYSUPGRADE_CONF"
}

# Persistence — facade used by the rest of the script; picks the backend for this host.

Persistence::backend() {
  local backend
  for backend in "${PERSIST_BACKENDS[@]}"; do
    if send "$backend" available; then
      echo "$backend"
      return 0
    fi
  done
  return 1
}

Persistence::enable() {  # Persistence::enable IFACE UPLOAD DOWNLOAD MODE RTT_PRESET MEMLIMIT
  local backend
  if ! backend=$(Persistence::backend); then
    _red "Persistence is not supported here (neither systemd nor OpenWrt procd detected). No files were written."
    return 1
  fi
  Config::save "$@" || { _red "Could not save configuration."; return 1; }
  if ! send "$backend" install "$1"; then
    send "$backend" uninstall "$1" || true
    Config::remove "$1"
    _red "Persistence setup failed; changes were rolled back."
    return 1
  fi
}

Persistence::disable() {  # Persistence::disable IFACE
  local backend
  if backend=$(Persistence::backend); then
    send "$backend" uninstall "$1" || die "failed to remove persistence for $1."
  fi
  Config::remove "$1"
  _green "Persistence fully removed for $1"
}

# ─── OpenWrt SQM coexistence ─────────────────────────────────────────────────

SqmScripts::_enabled_sections_for() {
  # Enabled sqm-scripts / vendor SQM sections that shape IFACE (or name no interface).
  local ifc=$1 section dev
  command -v uci >/dev/null 2>&1 || return 0
  while read -r section; do
    [ "$(uci -q get "sqm.$section.enabled")" = 1 ] || continue
    dev=$(uci -q get "sqm.$section.interface" || true)
    if [ -z "$dev" ] || [ "$dev" = "$ifc" ]; then
      echo "$section"
    fi
  done < <(uci -q show sqm 2>/dev/null |
    sed -n -e 's/^sqm\.\([^.=]*\)=queue$/\1/p' -e 's/^sqm\.\([^.=]*\)=service$/\1/p')
}

SqmScripts::resolve_conflicts() {
  local ifc=$1 sections section
  mapfile -t sections < <(SqmScripts::_enabled_sections_for "$ifc")
  [ "${#sections[@]}" -gt 0 ] || return 0
  echo
  _yellow "WARNING: OpenWrt SQM is enabled for $ifc (uci sqm: $(Str::join ', ' "${sections[@]}"))."
  _yellow "It re-applies its own shaping whenever the interface comes up and would override this CAKE setup."
  if Ui::ask_yes_no "Disable those OpenWrt SQM sections and stop OpenWrt SQM on $ifc?"; then
    for section in "${sections[@]}"; do
      uci set "sqm.$section.enabled=0"
    done
    uci commit sqm
    if [ -x /usr/lib/sqm/run.sh ]; then
      /usr/lib/sqm/run.sh stop "$ifc" >/dev/null 2>&1 || true
    fi
    echo "Disabled OpenWrt SQM sections: $(Str::join ', ' "${sections[@]}")"
  else
    _yellow "Keeping OpenWrt SQM enabled; it may replace these CAKE settings later."
  fi
}

# ─── Interactive flow ────────────────────────────────────────────────────────

Ui::print_header() {
  cat <<'HEADER'

┌─────────────────────────────────────────────────────────┐
│               CAKE Config Script — interactive          │
│                    Author: github.com/galpt            │
└─────────────────────────────────────────────────────────┘

This script applies CAKE (Smart Queue Management) to an interface.
It can create an IFB device and redirect ingress so downloads are shaped.

Hints:
 - Prefer the physical WAN/egress interface (not a bridge/veth).
 - For Wi‑Fi: set bandwidth to ~85–90% of your stable Wi‑Fi rate.

HEADER
  Platform::print
}

Ui::show_interface_menu() {
  local i=1 entry name type addr
  echo
  echo "Detected network interfaces:"
  printf "%3s %-12s %-10s %s\n" "#" "interface" "type" "addr(s)"
  echo "---------------------------------------------------------"
  for entry in "${INTERFACES[@]}"; do
    IFS='|' read -r name type addr <<< "$entry"
    printf "%3s %-12s %-10s %s\n" "$i" "$name" "$type" "$addr"
    i=$((i + 1))
  done
  echo
  echo "Tip: SQM belongs on the physical WAN/egress interface (not a bridge or docker veth)."
}

Ui::prompt_select_interface() {
  local sel type addr
  while true; do
    read -rp "Select interface number to configure (or 'q' to quit): " sel
    if [[ "$sel" =~ ^[Qq]$ ]]; then
      echo "Aborted."
      exit 0
    fi
    if [[ "$sel" =~ ^[0-9]+$ ]] && [ "$sel" -ge 1 ] && [ "$sel" -le "${#INTERFACES[@]}" ]; then
      IFS='|' read -r SELECTED_IF type addr <<< "${INTERFACES[$((sel - 1))]}"
      echo
      echo "Selected: $SELECTED_IF ($type) — $addr"
      if [ "$type" = "wireless" ]; then
        echo
        _yellow "WARNING: Wi‑Fi throughput is variable — when shaping WLAN set bandwidth to ~85-90% of your stable Wi‑Fi rate (see docs)."
      fi
      Iface::is_valid_name "$SELECTED_IF" || die "interface name '$SELECTED_IF' is not supported."
      return 0
    fi
    echo "Invalid selection — try again."
  done
}

Ui::plan_existing_ingress() {
  # If an IFB already shapes SELECTED_IF's ingress with CAKE, ask what to do with it.
  local ifb resp value targets
  mapfile -t targets < <(Ifb::redirect_targets "$SELECTED_IF")
  for ifb in "${targets[@]}"; do
    Cake::present_on "$ifb" || continue
    echo
    _yellow "Detected existing IFB device: $ifb (ingress of $SELECTED_IF)"
    _yellow "CAKE already present on $ifb."
    read -rp "Replace existing CAKE on $ifb with new settings? [Y/n or enter bandwidth directly]: " resp
    case "${resp,,}" in
      ""|y|yes)
        echo "Will replace existing CAKE on $ifb." ;;
      n|no)
        echo "Leaving existing ingress CAKE in place; ingress will be skipped."
        DOWNLOAD_BW=SKIP
        KEPT_INGRESS_IFB=$ifb
        ;;
      *)
        if value=$(Bandwidth::resolve "$resp" "$SELECTED_IF"); then
          DOWNLOAD_BW=$value
          echo "Will replace existing CAKE on $ifb with bandwidth: $DOWNLOAD_BW"
        else
          echo "Unrecognized input; leaving existing CAKE in place."
          DOWNLOAD_BW=SKIP
          KEPT_INGRESS_IFB=$ifb
        fi
        ;;
    esac
    return 0
  done
}

Ui::plan_existing_egress() {
  Cake::present_on "$SELECTED_IF" || return 0
  echo
  _yellow "Note: CAKE already present on $SELECTED_IF."
  if ! Ui::ask_yes_no "Replace existing CAKE on $SELECTED_IF with new settings?"; then
    echo "No changes made. Exiting."
    exit 0
  fi
  echo "Will replace existing CAKE on $SELECTED_IF."
}

Ui::print_summary() {
  echo
  echo
  local download
  download=$(Bandwidth::describe "$DOWNLOAD_BW")
  [ -z "$KEPT_INGRESS_IFB" ] || download="(existing CAKE on $KEPT_INGRESS_IFB)"
  echo "Summary of choices for $SELECTED_IF:"
  echo "  Deployment mode         : $MODE"
  echo "  RTT preset              : $RTT_PRESET"
  echo "  CAKE memlimit           : $MEMLIMIT per direction"
  echo "  Upload limit (egress)   : $(Bandwidth::describe "$UPLOAD_BW")"
  echo "  Download limit (ingress): $download"
  echo "  Egress options          : $(Str::join ", " "${EGRESS_OPTS[@]}")"
  echo "  Ingress options         : $(Str::join ", " "${INGRESS_OPTS[@]}")"
}

Ui::run() {
  Env::ensure_prereqs
  Ui::print_header

  Iface::detect
  if [ "${#INTERFACES[@]}" -eq 0 ]; then
    die "no network interfaces found."
  fi
  Ui::show_interface_menu
  Ui::prompt_select_interface

  UPLOAD_BW="" DOWNLOAD_BW="" KEPT_INGRESS_IFB=""
  Ui::plan_existing_ingress
  Ui::plan_existing_egress
  Ui::prompt_direction UPLOAD_BW "Configure upload (egress) on $SELECTED_IF?" upload "$SELECTED_IF"
  if [ -z "$DOWNLOAD_BW" ]; then
    Ui::prompt_direction DOWNLOAD_BW "Configure download (ingress) shaping for $SELECTED_IF (requires IFB)?" \
      download "$SELECTED_IF"
  fi
  if [ "$UPLOAD_BW" = SKIP ] && [ "$DOWNLOAD_BW" = SKIP ]; then
    echo "Both directions skipped — nothing to apply."
    exit 0
  fi

  Ui::prompt_deploy_mode
  Ui::prompt_rtt_preset
  Ui::prompt_memlimit
  Cake::build_opts "$MODE" "$RTT_PRESET" "$MEMLIMIT"
  Ui::print_summary
  if ! Ui::ask_yes_no "Proceed to apply these settings now?"; then
    echo "Aborted by user."
    exit 0
  fi

  SqmScripts::resolve_conflicts "$SELECTED_IF"
  echo
  echo "Applying CAKE... (this will replace/overwrite existing qdiscs if present)"
  Shaper::apply "$SELECTED_IF" "$UPLOAD_BW" "$DOWNLOAD_BW" "$MODE" "$RTT_PRESET" "$MEMLIMIT"
  echo
  _green "Done."
  Shaper::show "$SELECTED_IF"

  echo
  if Ui::ask_yes_no "Make this CAKE configuration persistent across reboots?"; then
    if Persistence::enable "$SELECTED_IF" "$UPLOAD_BW" "$DOWNLOAD_BW" "$MODE" "$RTT_PRESET" "$MEMLIMIT"; then
      _green "CAKE will be restored automatically at boot."
      echo "Run '$PROG_NAME --unpersist $SELECTED_IF' to disable boot-time restore."
    fi
  fi

  echo
  echo "To remove CAKE and cleanup the IFB for $SELECTED_IF, re-run this script with option '--remove $SELECTED_IF' or use the interactive menu next time."
}

# ─── Non-interactive commands ────────────────────────────────────────────────

Cli::remove() {
  Shaper::remove "$1"
  if [ -f "$(Config::path "$1")" ]; then
    echo
    _yellow "WARNING: Persistent boot-time CAKE config exists for $1."
    _yellow "CAKE will be restored on next reboot."
    echo "Run '$PROG_NAME --unpersist $1' to fully remove persistence."
  fi
}

Cli::restore() {
  local waited=0
  Config::load "$1"
  Lock::acquire "$1"
  echo "Waiting for interface $1..."
  until Iface::exists "$1"; do
    [ "$waited" -lt "$RESTORE_WAIT_SECONDS" ] || die "interface $1 not found after $RESTORE_WAIT_SECONDS seconds"
    sleep 1
    waited=$((waited + 1))
  done
  echo "Restoring CAKE for $1 (mode: $CONF_MODE, RTT preset: $CONF_RTT, memlimit: $CONF_MEMLIMIT)..."
  Shaper::apply "$1" "$CONF_UP" "$CONF_DOWN" "$CONF_MODE" "$CONF_RTT" "$CONF_MEMLIMIT"
  _green "CAKE restored for $1"
}

Cli::usage() {
  local row
  local rows=(
    "|interactive setup"
    "--remove <iface>|remove CAKE and every IFB attached to <iface>"
    "--restore <iface>|re-apply the saved config (used at boot)"
    "--unpersist <iface>|disable boot-time restore and delete the saved config"
    "--help|show this help"
  )
  for row in "${rows[@]}"; do
    printf '%-7s%s %-20s %s\n' "$([ "$row" = "${rows[0]}" ] && echo "Usage:")" "$PROG_NAME" "${row%%|*}" "${row#*|}"
  done
}

Cli::dispatch() {
  case "${1-}" in
    "")
      Env::ensure_root "$@"
      Ui::run
      ;;
    --remove|--restore|--unpersist)
      if [ -z "${2-}" ]; then
        echo "Usage: $PROG_NAME $1 <iface>" >&2
        exit 1
      fi
      Iface::require_valid_name "$2"
      Env::ensure_root "$@"
      case "$1" in
        --remove) Env::ensure_prereqs; Cli::remove "$2" ;;
        --restore) Env::ensure_prereqs; Cli::restore "$2" ;;
        --unpersist) Persistence::disable "$2" ;;
      esac
      ;;
    -h|--help)
      Cli::usage
      ;;
    *)
      Cli::usage >&2
      exit 1
      ;;
  esac
}

Cli::dispatch "$@"
