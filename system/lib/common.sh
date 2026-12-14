# ============================================================================
#  common.sh - shared configuration loader.
#
#  Installed to /usr/local/lib/vpnkit/common.sh and sourced by every script in
#  this kit, privileged and unprivileged alike. Sourcing it gives you every
#  setting from /etc/vpnkit/vpnkit.conf with provider defaults already applied.
#
#  Load order, lowest priority first:
#    1. the built-in defaults below
#    2. the provider preset  /etc/vpnkit/providers/$VPNKIT_PROVIDER.conf
#    3. the site config      /etc/vpnkit/vpnkit.conf
#
#  This file must stay POSIX-ish and side-effect free: it is sourced by scripts
#  running as root and by scripts running as you.
# ============================================================================

# The settings folder. Only an unprivileged caller (the static tests) may point
# it elsewhere; as root it is always /etc/vpnkit, whatever the environment says.
if [ "${EUID:-$(/usr/bin/id -u)}" = 0 ]; then
  VPNKIT_ETC=/etc/vpnkit
else
  VPNKIT_ETC="${VPNKIT_ETC:-/etc/vpnkit}"
fi

# ------------------------------------------------------------- defaults -----
# Chosen so the kit still works if vpnkit.conf is missing entirely.
NS="qbtvpn"
WG_IF="pqbt0"
QBT_CONF=""
FF_NS="ffvpn"
FF_WG_IF="pff0"
FF_CONF=""
PROFILE_PREFIX="vpn"
FALLBACK_DNS="1.1.1.1"
SERVER_TAG_REGEX=''
TARGET_USER=""
CONFIG_DIR=""
IP_CACHE_TTL=30
IP_LOOKUP_URL="https://ifconfig.me/ip"
HANDSHAKE_MAX_AGE=240
DISABLE_IPV6=1
BYPASS_CIDRS=""
VPN_FWMARK=51820
DIRECT_DNS=""
DIRECT_SSH_PORTS="22"
KILLSWITCH_ALLOW_LAN=1
REPORT_DIR=""
LAN_CIDRS="10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 169.254.0.0/16 224.0.0.0/4 255.255.255.255/32"
VPNKIT_PROVIDER="proton"

# --- pass 1: read the site config just to learn which provider is selected ---
if [ -r "$VPNKIT_ETC/vpnkit.conf" ]; then
  # shellcheck disable=SC1090
  . "$VPNKIT_ETC/vpnkit.conf"
fi

# --- pass 2: provider preset ------------------------------------------------
if [ -n "${VPNKIT_PROVIDER:-}" ] && [ -r "$VPNKIT_ETC/providers/$VPNKIT_PROVIDER.conf" ]; then
  # shellcheck disable=SC1090
  . "$VPNKIT_ETC/providers/$VPNKIT_PROVIDER.conf"
fi

# --- pass 3: site config wins ----------------------------------------------
if [ -r "$VPNKIT_ETC/vpnkit.conf" ]; then
  # shellcheck disable=SC1090
  . "$VPNKIT_ETC/vpnkit.conf"
fi

# ----------------------------------------------------------- derived --------
[ -z "$QBT_CONF" ] && QBT_CONF="/etc/wireguard/vpnkit-torrent.conf"
# The Firefox tunnel (opt-in): it exists only once a Firefox server has been
# chosen (vpnkit-sync firefox <name>, or a config put in firefox/), which
# writes FF_CONF and FF_SERVER_FILE. These two are fixed, not settings.
[ -z "$FF_CONF" ] && FF_CONF="/etc/wireguard/vpnkit-firefox.conf"
FF_SERVER_FILE=/etc/vpnkit/firefox-server
FF_BIN=/usr/lib/firefox/firefox

# Resolve the unprivileged user for qBittorrent when it was not pinned.
# Preference order: explicit setting, then the invoking sudo user, then the
# owner of the first active graphical session, then uid 1000.
if [ -z "$TARGET_USER" ]; then
  if [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != "root" ]; then
    TARGET_USER="$SUDO_USER"
  else
    # "|| true": with no session at all (early boot) the pipeline fails, and
    # a caller running under `set -e -o pipefail` must not die on that.
    TARGET_USER=$(loginctl list-sessions --no-legend 2>/dev/null \
                  | awk '{print $3}' | grep -v '^root$' | head -1) || true
  fi
  [ -z "$TARGET_USER" ] && TARGET_USER=$(id -nu 1000 2>/dev/null || true)
fi
TARGET_UID=$(id -u "$TARGET_USER" 2>/dev/null || echo 1000)
TARGET_HOME=$(getent passwd "$TARGET_USER" 2>/dev/null | cut -d: -f6) || true

# The drop folder: WireGuard configs put here are imported on refresh.
# Configs directly inside become desktop servers; the one inside torrent/
# becomes the torrent tunnel.
[ -z "$CONFIG_DIR" ] && CONFIG_DIR="${TARGET_HOME:-/nonexistent}/Documents/WireGuard"

VPNKIT_VERSION=$(cat /usr/local/lib/vpnkit/VERSION 2>/dev/null || echo unknown)

# ------------------------------------------------------------- helpers ------
# The root helpers that change something run one at a time, under a deadline
# of their own. The caller's timeout cannot promise either: it is not root's,
# and killing sudo leaves the helper running. Two locks: "servers"
# (vpnkit-sync) and "firewall" (vpnkit-killswitch on and off, vpnkit-direct),
# so a long import never delays arming the kill switch. The folder and the
# lock files are root's alone, so nobody else can hold a lock.
# One expression, not a conditional assignment (see CONTRIBUTING.md).
VPNKIT_LOCK_DIR=$(if [[ $EUID -eq 0 ]]; then echo /run/vpnkit; else echo "${VPNKIT_LOCK_DIR:-/run/vpnkit}"; fi)

# vpnkit_serialize <lock> <seconds to wait> <deadline> <command line of the caller>
# Returns when the caller holds the lock under its deadline, and no unit job
# of that lock's units is pending (vpnkit_units_settling). The first call
# takes the lock on fd 9 and starts the command line again under timeout(1),
# which ends its whole process group when time is up. Every process of the
# operation inherits fd 9, so the lock is held until the last of them has
# ended, whatever happened to the caller. A helper called by one that already
# holds the same lock just runs. Exits 75 when the lock stays taken.
#
# Told to stop, the helper first waits for what it is running (bash runs a
# trap only then). Ending at once would end timeout(1) too, and nothing would
# be left to KILL a child that ignores TERM.
vpnkit_serialize() {
  local lock="$VPNKIT_LOCK_DIR/$1.lock" wait="$2" secs="$3" give_up=$((SECONDS + $2)) units
  units=$(vpnkit_lock_units "$1")
  shift 3
  if [[ "$(readlink "/proc/$BASHPID/fd/9" 2>/dev/null)" == "$lock" ]] && flock -n 9; then
    trap 'exit 143' TERM HUP INT
    return 0
  fi
  [[ -d "$VPNKIT_LOCK_DIR" ]] || install -d -m 755 "$VPNKIT_LOCK_DIR"
  ( umask 077; : >> "$lock" )
  exec 9>> "$lock"
  flock -w "$wait" 9 || { echo "vpnkit: the previous operation is still running; try again in a moment" >&2; exit 75; }
  # A unit job started by an earlier operation runs in systemd, outside that
  # operation's process group, and can outlast it and its lock: until it has
  # ended it counts as part of that operation. The same wait, then 75.
  # shellcheck disable=SC2086 # fixed unit names, one word each
  while vpnkit_units_settling $units; do
    (( SECONDS < give_up )) || { echo "vpnkit: the previous operation is still running in systemd (systemctl list-jobs); try again in a moment" >&2; exit 75; }
    sleep 1
  done
  exec timeout --kill-after=5 "$secs" "$@"
}

# The units each lock's operations start and stop through systemctl.
vpnkit_lock_units() {  # vpnkit_lock_units <lock>
  case "$1" in
    servers)  echo "qbt-netns.service ff-netns.service" ;;
    firewall) echo "vpnkit-direct.service vpnkitdirect.slice" ;;
  esac
}

# True while one of these units has a job queued or running, or is starting
# or stopping, and also when systemd cannot be asked (fail closed). A service
# waiting to be restarted after a failure (auto-restart) is not: nothing of
# it runs then, and turning it off or choosing another server must stay
# possible. Its next try is a job again.
vpnkit_units_settling() {  # vpnkit_units_settling <unit...>
  (( $# )) || return 1
  local out
  out=$(systemctl list-jobs --no-legend --plain -- "$@" 2>/dev/null) || return 0
  awk '$1 ~ /^[0-9]+$/ { f = 1 } END { exit !f }' <<<"$out" && return 0
  out=$(systemctl show -p ActiveState -p SubState -- "$@" 2>/dev/null) || return 0
  [[ -n "$out" ]] || return 0
  awk 'BEGIN { RS = "" }
       !/ActiveState=/ { f = 1 }
       /ActiveState=(activating|deactivating|reloading|refreshing)/ && !/SubState=auto-restart(\n|$)/ { f = 1 }
       END { exit !f }' <<<"$out"
}

# Is one of those operations still running, or a unit job one of them
# started? For the status helper.
vpnkit_op_running() {
  local lock
  for lock in "$VPNKIT_LOCK_DIR"/*.lock; do
    [[ -e "$lock" ]] || continue
    flock -n -s "$lock" true 2>/dev/null || return 0
  done
  # shellcheck disable=SC2046 # fixed unit names, one word each
  vpnkit_units_settling $(vpnkit_lock_units servers) $(vpnkit_lock_units firewall)
}

# First desktop VPN interface currently present (named <prefix>-...), or empty.
vpnkit_find_vpn_iface() {
  for _i in $(ip -o link show 2>/dev/null | awk -F': ' '{print $2}' | cut -d@ -f1); do
    case "$_i" in "$PROFILE_PREFIX"-*) printf '%s' "$_i"; return 0 ;; esac
  done
  return 1
}

# A server the kit imported. Its name has the provider prefix, but so may a
# WireGuard profile of the user's own; what tells them apart is the uuid:
# vpnkit-import gives every profile one derived from its name.
vpnkit_profile_uuid() {  # vpnkit_profile_uuid <name>: the uuid vpnkit-import gives that profile
  uuidgen --sha1 --namespace @dns --name "vpnkit-$1"
}
vpnkit_kit_profile() {  # vpnkit_kit_profile <name>: a profile of that name with the kit's uuid exists
  local u
  [[ "$1" =~ ^[A-Za-z0-9._-]{1,15}$ ]] || return 1
  u=$(vpnkit_profile_uuid "$1" 2>/dev/null) || return 1
  [[ -n "$u" && "$(nmcli -g connection.id connection show uuid "$u" 2>/dev/null)" == "$1" ]]
}

# The body of a URL with whitespace removed; empty when it cannot be reached.
# The answer is only ever held in a variable: nothing downloaded is piped
# anywhere or written to a file that something later runs.
# Every HTTP body this kit reads is an IP address, so what is read is capped:
# a hostile or broken lookup server must not be able to make a helper (some
# run as root) buffer an unbounded response. --max-filesize makes curl refuse
# a larger declared size and, since curl 8.4 (Omarchy ships newer), abort a
# stream that declares none once it passes the limit; the transfer then fails
# and the caller gets nothing. Time is capped as well. No pipe: curl's output
# goes into a variable only.
VPNKIT_MAX_BODY=256
vpnkit_curl() {  # vpnkit_curl <timeout-seconds> <curl args...>: body on stdout, fails if over VPNKIT_MAX_BODY bytes
  curl -4 -s --max-time "$1" --max-filesize "$VPNKIT_MAX_BODY" "${@:2}" 2>/dev/null
}
vpnkit_fetch() {  # vpnkit_fetch <url> [timeout-seconds]: body without whitespace, empty on failure
  _body=$(vpnkit_curl "${2:-5}" "$1") || _body=""
  printf '%s' "$_body" | tr -d '[:space:]'
}

# Does the internet answer? Three tries.
vpnkit_online() {
  for _try in 1 2 3; do
    [ -n "$(vpnkit_fetch "$IP_LOOKUP_URL" 5)" ] && return 0
    sleep 1
  done
  return 1
}

# Read one key from a WireGuard config. Section-aware, and splits only on the
# FIRST '=' so that base64 keys keep their trailing '=' padding intact.
vpnkit_wg_get() {  # vpnkit_wg_get <file> <section> <key>
  awk -v want_sec="$2" -v want_key="$3" '
    /^[[:space:]]*\[/ { sec = tolower($0); gsub(/[^a-z]/, "", sec); next }
    /^[[:space:]]*[#;]/ { next }
    {
      line = $0
      eq = index(line, "=")
      if (eq == 0) next
      key = substr(line, 1, eq - 1)
      val = substr(line, eq + 1)
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", key)
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", val)
      gsub(/\r/, "", val)
      if (sec == tolower(want_sec) && tolower(key) == tolower(want_key)) { print val; exit }
    }
  ' "$1"
}

# How old is a WireGuard handshake? WireGuard stamps it with the wall clock,
# so a clock moved forward after it makes a handshake of a minute ago look
# hours old: at boot, a dual-boot machine whose hardware clock holds local
# time starts hours off until time sync corrects it, and every tunnel built
# before that looked down until its next handshake, two minutes later. A
# handshake cannot be older than the running system, though. One that seems
# to be proves the clock moved since, and its real age is then at most the
# uptime (/proc/uptime never jumps, and counts suspend). Prints "<state> <s>":
#   none    no handshake recorded
#   fresh   younger than HANDSHAKE_MAX_AGE (when the clock moved: the system
#           has been up for less than that, which is then the age printed)
#   stale   older than HANDSHAKE_MAX_AGE
#   skewed  the clock moved since, and the system has been up longer than
#           HANDSHAKE_MAX_AGE (printed): the age is unknown. Judge the tunnel
#           by traffic through it instead; WireGuard carries none on keys
#           older than three minutes, so traffic proves a recent handshake.
# Without a readable uptime, the age is taken as the clock says (fail closed).
vpnkit_handshake_age() {  # vpnkit_handshake_age <latest-handshake> [<now> [<uptime>]]
  case "${1:-}" in ''|*[!0-9]*) echo "none 0"; return 0 ;; esac
  [ "$1" -gt 0 ] || { echo "none 0"; return 0; }
  _hs_now=${2:-$(date +%s)}
  _hs_up=${3-}
  if [ -z "$_hs_up" ]; then
    { read -r _hs_up _ < /proc/uptime; } 2>/dev/null || _hs_up=""
    _hs_up=${_hs_up%%.*}
  fi
  _hs_age=$(( _hs_now - $1 ))
  case "$_hs_up" in
    ''|*[!0-9]*) ;;
    *) # 10 s of slack for rounding: a real step is minutes or hours.
       if [ "$_hs_age" -gt $(( _hs_up + 10 )) ]; then
         if [ "$_hs_up" -lt "$HANDSHAKE_MAX_AGE" ]; then echo "fresh $_hs_up"; else echo "skewed $_hs_up"; fi
         return 0
       fi ;;
  esac
  if [ "$_hs_age" -lt "$HANDSHAKE_MAX_AGE" ]; then echo "fresh $_hs_age"; else echo "stale $_hs_age"; fi
}

# Server tag from a config's peer comment ("# SE#21" -> se-21,
# "# US-NY#45" -> us-ny-45), or empty.
vpnkit_server_tag() {  # vpnkit_server_tag <file>
  [ -n "${SERVER_TAG_REGEX:-}" ] || return 0
  grep -oE "$SERVER_TAG_REGEX" "$1" 2>/dev/null | head -1 | tr -d ' ' | tr '#' '-' \
    | sed 's/^-*//' | tr 'A-Z' 'a-z'
}

# Torrent apps other than the qBittorrent GUI. Only `qbittorrent` goes through
# the wrapper into the namespace; any of these started from the desktop uses the
# regular connection, so they are looked for and reported.
TORRENT_CLIENTS="qbittorrent-nox transmission-gtk transmission-qt transmission-daemon
transmission-cli deluge deluge-gtk deluged rtorrent ktorrent fragments tixati biglybt
frostwire webtorrent"

# One pass over a user's processes: each one's program (what readlink
# /proc/<pid>/exe says, " (deleted)" and all), read by a single `find` rather
# than one readlink per process. The status helper polls every few seconds
# and asks about Firefox and Chrome both; it builds this once and the checks
# below use it. Without it (or for another user) they read /proc themselves;
# either way a process is classified the same.
VPNKIT_EXE_USER=""
VPNKIT_EXE_PIDS=()
declare -gA VPNKIT_EXE=() 2>/dev/null || true
vpnkit_proc_index() {  # vpnkit_proc_index <user>: fills VPNKIT_EXE (pid -> program) and VPNKIT_EXE_PIDS
  local pid i k pids
  local -a paths=() kv=()
  VPNKIT_EXE=(); VPNKIT_EXE_PIDS=(); VPNKIT_EXE_USER=""
  pids=$(pgrep -u "$1" 2>/dev/null) || pids=""
  for pid in $pids; do paths+=("/proc/$pid/exe"); done
  if (( ${#paths[@]} > 0 )); then
    # NUL-separated: a program's path may hold any character but NUL.
    mapfile -d '' -t kv < <(find "${paths[@]}" -maxdepth 0 -printf '%p\0%l\0' 2>/dev/null)
    for (( i = 0; i + 1 < ${#kv[@]}; i += 2 )); do
      k="${kv[i]#/proc/}"; k="${k%/exe}"
      [[ "$k" =~ ^[0-9]+$ ]] || continue
      VPNKIT_EXE[$k]="${kv[i+1]}"
    done
  fi
  # In pgrep's order, the order the checks print in without the index.
  for pid in $pids; do [[ -n "${VPNKIT_EXE[$pid]+x}" ]] && VPNKIT_EXE_PIDS+=("$pid"); done
  VPNKIT_EXE_USER="$1"
}
_vpnkit_exe() {  # _vpnkit_exe <pid>: its program, from the index when it has the pid
  if [[ -n "$VPNKIT_EXE_USER" && -n "${VPNKIT_EXE[$1]+x}" ]]; then printf '%s' "${VPNKIT_EXE[$1]}"
  else readlink "/proc/$1/exe" 2>/dev/null; fi
}

vpnkit_app_pids() {  # vpnkit_app_pids <user> <exe ERE> <inside|outside|both> <netns:INODE | slice:NAME> [<names ERE>]
  # Prints each process of <user> whose program (/proc/<pid>/exe) matches
  # <exe ERE> and that is inside (or outside) <place>: the network namespace
  # with that inode (with an empty inode nothing is inside), or the systemd
  # slice of that name (the process's cgroup). With "both", every such
  # process, as "inside <pid>" or "outside <pid>" (one pass for the status).
  # With <names ERE>, only processes of exactly those names (pgrep -x) are
  # looked at. A process that vanished, or whose place cannot be read, is
  # skipped. The one check behind "is this app running outside its tunnel or
  # slice" for qBittorrent, Firefox and Chrome.
  # Without <names ERE>, and with vpnkit_proc_index built for <user>, the
  # processes and their programs come from the index.
  local user="$1" re="$2" want="$3" place="$4" pid v ins
  local pids
  if [[ -n "${5:-}" ]]; then pids=$(pgrep -x "$5" -u "$user" 2>/dev/null) || pids=""
  elif [[ -n "$VPNKIT_EXE_USER" && "$VPNKIT_EXE_USER" == "$user" ]]; then pids="${VPNKIT_EXE_PIDS[*]}"
  else pids=$(pgrep -u "$user" 2>/dev/null) || pids=""; fi
  for pid in $pids; do
    [[ "$(_vpnkit_exe "$pid")" =~ $re ]] || continue
    case "$place" in
      netns:*)
        v=$(stat -Lc '%i' "/proc/$pid/ns/net" 2>/dev/null) || continue
        ins=0; [[ -n "${place#netns:}" && "$v" == "${place#netns:}" ]] && ins=1 ;;
      slice:*)
        # Its first line: with cgroup v2 the only one, "0::/<path>".
        v=""; { IFS= read -r v < "/proc/$pid/cgroup"; } 2>/dev/null || true
        [[ -n "$v" ]] || continue
        ins=0; [[ "$v" == "0::/${place#slice:}/"* ]] && ins=1 ;;
      *) return 1 ;;
    esac
    case "$want" in
      inside)  (( ins == 1 )) && printf '%s\n' "$pid" ;;
      outside) (( ins == 0 )) && printf '%s\n' "$pid" ;;
      both)    if (( ins == 1 )); then printf 'inside %s\n' "$pid"; else printf 'outside %s\n' "$pid"; fi ;;
      *) return 1 ;;
    esac
  done
  return 0
}

vpnkit_qbt_outside_pids() {  # vpnkit_qbt_outside_pids <namespace inode or ""> <user>
  # Prints each qBittorrent (GUI or qbittorrent-nox) of <user> that is NOT
  # inside the torrent namespace. A second qBittorrent of the same user hands
  # its torrents and magnets to the running one over a socket file, and socket
  # files cross network namespaces; the GUI and nox share that socket by
  # default. So while one of these runs, starting another inside the namespace
  # would still download outside it. Only the real binaries count: the wrapper
  # is a script with the same process name. A process that vanished is skipped.
  vpnkit_app_pids "$2" '^/usr/bin/qbittorrent(-nox)?( \(deleted\))?$' outside "netns:$1" 'qbittorrent|qbittorrent-nox'
}

# The real Firefox binary (FF_BIN), also after an update replaced it: the
# only one ff-launch starts.
VPNKIT_FF_EXE_RE="^${FF_BIN}( \\(deleted\\))?\$"
# Any Firefox build: a program named firefox or firefox-bin, wherever it is
# (Mozilla's tarball in ~/firefox or /opt, a flatpak's /app/lib/firefox, a
# snap, Developer Edition). They share the profile or the session-bus name
# with the packaged one, so a Firefox started inside the namespace could hand
# its pages to any of them: all of them count when looking for a Firefox
# outside. Only the packaged one is ever started inside.
VPNKIT_FF_ANY_RE='/firefox(-bin)?( \(deleted\))?$'
vpnkit_ff_pids() {  # vpnkit_ff_pids <namespace inode or ""> <user> <inside|outside|both>
  # Like vpnkit_app_pids for Firefox (any build, VPNKIT_FF_ANY_RE), but only
  # its main processes: those whose parent is not a Firefox process. Firefox starts its content, RDD,
  # utility and extension processes (same program) in a sandbox with a
  # network namespace of their own, and the fork server under the main one;
  # a child either shares its parent's namespace or has one without any
  # network, and only a main process takes over what a new Firefox is asked
  # to open. So the children say nothing about where Firefox runs. A process
  # whose parent cannot be read (another user's, as root's runuser is for
  # ff-launch's Firefox) counts as a main process.
  local where pid k v ppid
  case "$3" in inside|outside|both) ;; *) return 1 ;; esac
  while read -r where pid; do
    [[ -n "$pid" ]] || continue
    ppid=""
    { while IFS=$':\t ' read -r k v; do
        [[ "$k" == PPid ]] && { ppid="$v"; break; }
      done < "/proc/$pid/status"; } 2>/dev/null
    [[ "$ppid" =~ ^[0-9]+$ ]] || continue          # it vanished
    [[ "$(_vpnkit_exe "$ppid")" =~ $VPNKIT_FF_ANY_RE ]] && continue
    case "$3" in
      both) printf '%s %s\n' "$where" "$pid" ;;
      "$where") printf '%s\n' "$pid" ;;
    esac
  done < <(vpnkit_app_pids "$2" "$VPNKIT_FF_ANY_RE" both "netns:$1")
  return 0
}
vpnkit_ff_outside_pids() {  # vpnkit_ff_outside_pids <namespace inode or ""> <user>
  # Prints each Firefox (main process, see vpnkit_ff_pids) of <user> that is
  # NOT inside the Firefox namespace. A new Firefox hands the URLs it is asked
  # to open to a running one of the same profile (over the session bus or a
  # socket file, both of which cross network namespaces), so while one of
  # these runs, a Firefox started inside the namespace would open its pages
  # outside the tunnel.
  vpnkit_ff_pids "$1" "$2" outside
}
vpnkit_ff_inside_pids() {  # vpnkit_ff_inside_pids <namespace inode or ""> <user>
  vpnkit_app_pids "$2" "$VPNKIT_FF_EXE_RE" inside "netns:$1"
}

vpnkit_ff_opted_in() {  # vpnkit_ff_opted_in: the Firefox tunnel is on (or half on)
  # The record of its server (644, written when a Firefox server is chosen,
  # removed when the tunnel is turned off), its namespace, or its boot unit:
  # any one of them counts, so a tunnel that is half set up or half removed
  # is treated as on (Firefox refused, the status showing what is missing)
  # rather than as off. Readable by anyone; FF_CONF itself is root-only.
  # The boot unit is enabled when `systemctl enable` left its link in a
  # .wants folder: tested as files, not with systemctl, because the status
  # asks this every few seconds, also for everyone who never opted in.
  [[ -s "$FF_SERVER_FILE" || -e "/run/netns/$FF_NS" ]] && return 0
  compgen -G '/etc/systemd/system/*.wants/ff-netns.service' >/dev/null \
    || compgen -G '/run/systemd/system/*.wants/ff-netns.service' >/dev/null
}

vpnkit_refused_notice() {  # vpnkit_refused_notice <app> <why>: tell the desktop user an app was not started
  # Started from the launcher or a link, nobody sees stderr, so a refusal is
  # also shown as a desktop notification ("<app> was not started"). Only when
  # stderr is not a terminal. Run by a root launcher (qbt-launch, ff-launch),
  # it is sent as the desktop user on their own session bus, never as root.
  # Best effort: it never fails the caller, and gives up after 3 seconds.
  [[ -t 2 ]] && return 0
  if [[ ${EUID:-$(id -u)} -eq 0 ]]; then
    vpnkit_gui_env "$TARGET_USER" "$TARGET_UID"
    timeout 3 runuser -u "$TARGET_USER" -- env -i "${VPNKIT_GUI_ENV[@]}" PATH=/usr/local/bin:/usr/bin \
      notify-send -a "$1" "$1 was not started" "$2" >/dev/null 2>&1 || true
  else
    timeout 3 notify-send -a "$1" "$1 was not started" "$2" >/dev/null 2>&1 || true
  fi
  return 0
}

vpnkit_ns_nsswitch() {  # vpnkit_ns_nsswitch: prints the nsswitch.conf for a private namespace
  # The host's nsswitch uses the `resolve` NSS module, which talks to
  # systemd-resolved over a UNIX SOCKET in /run. Unix sockets are NOT isolated
  # by a network namespace (or a mount namespace), so resolved - running in the
  # root namespace, with the VPN's resolver - would answer the lookups. Without
  # `resolve` and `mdns`, glibc speaks plain DNS to the nameservers in the
  # namespace's own resolv.conf. Used for the torrent namespace (qbt-netns-up)
  # and for Chrome direct (direct-launch).
  cat <<'NSS'
# Namespace-local NSS config. Deliberately excludes the `resolve` (systemd-
# resolved) and `mdns` modules - see vpnkit_ns_nsswitch in common.sh for why.
passwd:     files systemd
group:      files [SUCCESS=merge] systemd
shadow:     files systemd
gshadow:    files systemd
publickey:  files
hosts:      files myhostname dns
networks:   files
protocols:  files
services:   files
ethers:     files
rpc:        files
netgroup:   files
NSS
}

vpnkit_gui_env() {  # vpnkit_gui_env <user> <uid>: sets the array VPNKIT_GUI_ENV
  # The environment a GUI program started by a root launcher (qbt-launch,
  # direct-launch) gets, as NAME=value words for env(1): the user's runtime
  # dir, session bus, HOME, USER, LOGNAME, and the display, language and
  # input-method variables sudo kept for the launcher (the sudoers file keeps
  # the display and input-method ones; sudo itself keeps LANG, LANGUAGE and
  # LC_* when their values are safe). When WAYLAND_DISPLAY is missing
  # or stale, the first compositor socket in the runtime dir is used; on
  # Hyprland that is wayland-1, not wayland-0.
  local user="$1" rundir="/run/user/$2" wl s v
  wl="${WAYLAND_DISPLAY:-}"
  if [[ -z "$wl" || ! -S "$rundir/$wl" ]]; then
    wl=""
    for s in "$rundir"/wayland-[0-9]*; do
      [[ -S "$s" ]] && { wl=$(basename "$s"); break; }
    done
  fi
  VPNKIT_GUI_ENV=(
    XDG_RUNTIME_DIR="$rundir"
    DBUS_SESSION_BUS_ADDRESS="unix:path=$rundir/bus"
    QT_QPA_PLATFORM="wayland;xcb"
    HOME="$(getent passwd "$user" | cut -d: -f6)"
    USER="$user"
    LOGNAME="$user"
  )
  [[ -n "$wl" ]] && VPNKIT_GUI_ENV+=(WAYLAND_DISPLAY="$wl")
  for v in DISPLAY XDG_CURRENT_DESKTOP XDG_SESSION_TYPE QT_QPA_PLATFORMTHEME QT_STYLE_OVERRIDE \
           XCURSOR_THEME XCURSOR_SIZE GTK_THEME HYPRLAND_INSTANCE_SIGNATURE XDG_DATA_DIRS \
           GTK_IM_MODULE QT_IM_MODULE XMODIFIERS SDL_IM_MODULE LANG LANGUAGE $(compgen -e LC_); do
    [[ -n "${!v:-}" ]] && VPNKIT_GUI_ENV+=("$v=${!v}")
  done
  return 0
}

vpnkit_resolver_safe() {  # vpnkit_resolver_safe <dir holding resolv.conf + nsswitch.conf>
  # True when a process reading these files can only resolve names through the
  # tunnel: nsswitch.conf exists and its hosts line does not use `resolve` or
  # `mdns` (systemd-resolved answers over a Unix socket, which a network
  # namespace does not isolate), and resolv.conf names at least one nameserver.
  # Called on /etc/netns/<ns> before entering the namespace, and on /etc from
  # inside it, where `ip netns exec` bind-mounts those files - but only the ones
  # that existed when the process entered: a process that entered too early keeps
  # the host's files for its whole life.
  local dir="$1"
  [[ -s "$dir/nsswitch.conf" && -s "$dir/resolv.conf" ]] || return 1
  grep -qE '^[[:space:]]*hosts:' "$dir/nsswitch.conf" || return 1
  ! grep -qE '^[[:space:]]*hosts:.*\b(resolve|mdns[46_a-z]*)\b' "$dir/nsswitch.conf" || return 1
  grep -qE '^[[:space:]]*nameserver[[:space:]]+[^[:space:]]' "$dir/resolv.conf"
}

vpnkit_outside_clients() {  # vpnkit_outside_clients <namespace inode or "">
  # Prints each running torrent app (from TORRENT_CLIENTS) that is NOT inside
  # the torrent namespace, once per name. Needs root to read other users' /proc.
  local ns_inode="$1" c pid pns found
  for c in $TORRENT_CLIENTS; do
    found=0
    # pgrep matches the kernel's process name, which is cut at 15 characters.
    for pid in $(pgrep -x "${c:0:15}" 2>/dev/null); do
      pns=$(stat -Lc '%i' "/proc/$pid/ns/net" 2>/dev/null) || continue
      [[ -n "$ns_inode" && "$pns" == "$ns_inode" ]] || found=1
    done
    (( found )) && printf '%s\n' "$c"
  done
  return 0
}

# Where vpn-check saves the leak-check reports of the user running it: a
# folder in Documents ("VPN leak checks"), easy to find in the file manager.
# REPORT_DIR in vpnkit.conf overrides it.
vpnkit_report_dir() {
  if [ -n "${REPORT_DIR:-}" ]; then printf '%s\n' "$REPORT_DIR"; return 0; fi
  _vpnkit_docs=$(xdg-user-dir DOCUMENTS 2>/dev/null) || _vpnkit_docs=""
  # xdg-user-dir answers $HOME when no Documents folder is configured.
  if [ -z "$_vpnkit_docs" ] || [ "$_vpnkit_docs" = "$HOME" ]; then _vpnkit_docs="$HOME/Documents"; fi
  printf '%s/VPN leak checks\n' "$_vpnkit_docs"
}
