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

exit "$fail"
