#!/bin/sh
# shellcheck disable=SC2016 # the mutated lines are literal script text
# Proves the suite notices each of three regressions: every mutant must make
# the named test fail. A pattern that no longer matches fails this script, so
# the mutations cannot silently go stale.
set -u

here=$(cd "$(dirname "$0")" && pwd)
script="$(dirname "$here")/rk1820/rootfs/usr/bin/rk1820-run"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
status=0

# $1 name, $2 test that must fail, $3 line to replace (exact), $4 replacement
mutate() {
	mutant="$work/$1"
	awk -v old="$3" -v new="$4" '$0 == old { print new; n++; next } { print } END { exit n != 1 }' \
		"$script" >"$mutant" || {
		echo "STALE $1: line not found exactly once: $3"
		status=1
		return
	}
	if RK1820_SCRIPT="$mutant" ONLY="$2" sh "$here/run.sh" >"$work/$1.log" 2>&1; then
		echo "SURVIVED $1: $2 still passes"
		status=1
	else
		echo "killed $1 (by $2)"
	fi
}

mutate no-sha-check config_sha_mismatch \
	'	[ -f "$1" ] && [ "$(sha256sum "$1" | cut -d'"' '"' -f1)" = "$2" ]' \
	'	true'
mutate uf-unconditionally card_online \
	"	run \"\$pkg/usr/bin/pcie_upgrade_tool\" -s \"\$bdf\" td | grep -q 'Mode=MaskROM'" \
	'	true'
mutate exit-without-node no_node \
	'	idle_forever' \
	'	exit 0'

exit "$status"
