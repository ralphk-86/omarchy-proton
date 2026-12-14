#!/usr/bin/env bash
# The lock and deadline the root helpers run under (vpnkit_serialize and
# vpnkit_op_running, system/lib/common.sh), tried as you in a temporary
# folder: no root, nothing on the system is touched.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
[[ $EUID -ne 0 ]] || { echo "run tests/lock.sh as you, not as root" >&2; exit 2; }
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
export VPNKIT_LOCK_DIR="$tmp/run" VPNKIT_ETC="$tmp/etc" COMMON="$PWD/system/lib/common.sh"
fail=0
is() { if [[ "$2" == "$3" ]]; then printf '  [PASS] %s\n' "$1"; else printf '  [FAIL] %s (got %s, expected %s)\n' "$1" "$2" "$3"; fail=1; fi; }

# A stand-in helper: op <lock> <wait> <deadline> <command...>
cat > "$tmp/op" <<'OP'
#!/usr/bin/env bash
set -euo pipefail
. "$COMMON"
name=$1 wait=$2 secs=$3
vpnkit_serialize "$name" "$wait" "$secs" "$0" "$@"
shift 3
"$@"
OP
chmod 755 "$tmp/op"
running() { ( . "$COMMON"; vpnkit_op_running ) && echo yes || echo no; }

# A stand-in systemctl, so no real unit is asked: a job of the unit named in
# $tmp/job, the state in $tmp/state ("<ActiveState> <SubState>"), and an
# error while $tmp/broken exists.
mkdir "$tmp/bin"
cat > "$tmp/bin/systemctl" <<'SC'
#!/usr/bin/env bash
d=$(dirname "$0")/..
[[ -e "$d/broken" ]] && exit 1
verb=$1; shift
units=(); skip=0
for a in "$@"; do
  if (( skip )); then skip=0; elif [[ "$a" == -p ]]; then skip=1; elif [[ "$a" != -* ]]; then units+=("$a"); fi
done
case "$verb" in
  list-jobs)
    job=$(cat "$d/job" 2>/dev/null) || exit 0
    for u in "${units[@]}"; do [[ "$u" != "$job" ]] || echo "42 $job start running"; done ;;
  show)
    read -r as ss < "$d/state" 2>/dev/null || { as=inactive ss=dead; }
    first=1
    for u in "${units[@]}"; do (( first )) || echo; first=0; printf 'ActiveState=%s\nSubState=%s\n' "$as" "$ss"; done ;;
  *) exit 1 ;;
esac
SC
chmod 755 "$tmp/bin/systemctl"
export PATH="$tmp/bin:$PATH"

is "nothing is running at first" "$(running)" no
timeout 20 "$tmp/op" a 0 15 sleep 3 & first=$!
sleep 1
is "a running operation is reported" "$(running)" yes
timeout 20 "$tmp/op" a 0 15 true 2>/dev/null; is "a second one is refused (75)" "$?" 75
timeout 20 "$tmp/op" b 0 15 true;             is "another lock is not held up" "$?" 0
timeout 20 "$tmp/op" a 10 15 true;            is "a waiting one runs after the first" "$?" 0
wait "$first"
is "finished: nothing is running" "$(running)" no

# The review's case: the caller's timeout kills what it can see, and the
# operation survives. The lock stays until every process of it has ended.
cat > "$tmp/stubborn" <<'S'
#!/usr/bin/env bash
echo $$ > "$1"; trap '' TERM; sleep 4
S
chmod 755 "$tmp/stubborn"
"$tmp/op" a 0 15 "$tmp/stubborn" "$tmp/pid" & first=$!
sleep 1
kill -KILL "$first"; wait "$first" 2>/dev/null
is "its parent killed, the operation is still reported" "$(running)" yes
timeout 20 "$tmp/op" a 0 15 true 2>/dev/null; is "and nothing else starts" "$?" 75
sleep 5
is "once it has ended, nothing is running" "$(running)" no

# The deadline is the helper's own: no caller's timeout is needed.
# The stubborn process ignores TERM and would run for 30 s.
sed -i 's/sleep 4$/sleep 30/' "$tmp/stubborn"
timeout 40 "$tmp/op" a 0 2 "$tmp/stubborn" "$tmp/pid" 2>/dev/null; rc=$?
is "a hung operation fails" "$(( rc != 0 ))" 1
sleep 1
is "its processes are gone" "$(kill -0 "$(cat "$tmp/pid")" 2>/dev/null && echo alive || echo gone)" gone
is "and the lock is free" "$(running)" no

# A helper that calls another one under the same lock does not block itself.
timeout 20 "$tmp/op" a 0 15 "$tmp/op" a 0 15 true; is "a nested call under the same lock runs" "$?" 0

# The review's case of 0.5.2: a unit job the operation started (here, the
# Firefox tunnel's restart) runs in systemd, outside its process group, and
# outlasts it and its lock. It is part of the operation until it has ended.
echo ff-netns.service > "$tmp/job"
is "a pending job of a tunnel unit is reported, lock or not" "$(running)" yes
timeout 20 "$tmp/op" servers 0 15 true 2>/dev/null; is "and the next operation on the servers is refused (75)" "$?" 75
timeout 20 "$tmp/op" firewall 0 15 true;            is "the firewall's operations are not held up by it" "$?" 0
( sleep 2; rm -f "$tmp/job" ) &
timeout 20 "$tmp/op" servers 10 15 true;            is "one that may wait runs once the job has ended" "$?" 0
wait
is "with the job gone, nothing is running" "$(running)" no
echo vpnkit-direct.service > "$tmp/job"
timeout 20 "$tmp/op" firewall 0 15 true 2>/dev/null; is "a job of Chrome direct's unit holds up the firewall's" "$?" 75
rm -f "$tmp/job"
echo "activating start" > "$tmp/state"
is "a unit that is starting without a job is reported" "$(running)" yes
timeout 20 "$tmp/op" servers 0 15 true 2>/dev/null; is "and holds the next operation up" "$?" 75
echo "deactivating stop" > "$tmp/state"
is "so is one that is stopping" "$(running)" yes
echo "activating auto-restart" > "$tmp/state"
is "a tunnel waiting to retry after a failure is not (it can still be turned off)" "$(running)" no
rm -f "$tmp/state"
touch "$tmp/broken"
is "when systemd cannot be asked, an operation counts as running" "$(running)" yes
timeout 20 "$tmp/op" servers 0 15 true 2>/dev/null; is "and none starts" "$?" 75
rm -f "$tmp/broken"
is "everything clear: nothing is running" "$(running)" no

exit "$fail"
