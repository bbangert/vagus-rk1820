#!/bin/sh
# Runs rk1820-run against stub Rockchip tools packed into throwaway .debs.
#   RK1820_SH      shell to run the script under (default: sh), e.g. "busybox sh"
#   RK1820_SCRIPT  script to test (default: the one in this repo)
#   ONLY           run only the named tests (space-separated)
set -u

here=$(cd "$(dirname "$0")" && pwd)
root=$(dirname "$here")
script=${RK1820_SCRIPT:-$root/rk1820/rootfs/usr/bin/rk1820-run}
shell=${RK1820_SH:-sh}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
failed=
passed=0
pid=

sha() { sha256sum "$1" | cut -d' ' -f1; }

# A .deb with the stub tools and placeholder firmware/libraries; $2 makes the
# bytes, and so every hash, differ between variants.
build_deb() {
	d="$work/deb-$2"
	mkdir -p "$d/DEBIAN" "$d/usr/bin" "$d/usr/lib/firmware"
	printf 'Package: rknn3-stub\nVersion: 1.2.0\nArchitecture: all\nMaintainer: tests\nDescription: stub\n' >"$d/DEBIAN/control"
	cp "$here/stubs/pcie_upgrade_tool" "$here/stubs/rknn-smi" "$here/stubs/rknn3_transfer_proxy" "$d/usr/bin/"
	echo "firmware $2" >"$d/usr/lib/firmware/rknn3_rk1820.img"
	echo "api $2" >"$d/usr/lib/librknn3_api.so"
	echo "rkcp $2" >"$d/usr/lib/librknn3_api_rkcp.so"
	dpkg-deb -Zzstd --root-owner-group -b "$d" "$1" >/dev/null || exit 1
}

write_pins() {
	d="$work/deb-good"
	cat >"$1" <<EOF
RKNN3_VERSION=1.2.0
DEB_NAME=rknn3-stub.deb
DEB_URL='https://example.invalid/dl?a=1&b=2'
DEB_SHA256=$(sha "$work/good.deb")
SHA256_FIRMWARE=$(sha "$d/usr/lib/firmware/rknn3_rk1820.img")
SHA256_UPGRADE_TOOL=$(sha "$d/usr/bin/pcie_upgrade_tool")
SHA256_PROXY=$(sha "$d/usr/bin/rknn3_transfer_proxy")
SHA256_SMI=$(sha "$d/usr/bin/rknn-smi")
SHA256_API=$(sha "$d/usr/lib/librknn3_api.so")
SHA256_API_RKCP=$(sha "$d/usr/lib/librknn3_api_rkcp.so")
EOF
}

build_deb "$work/good.deb" good
build_deb "$work/other.deb" other
mkdir -p "$work/bin"
ln -s "$here/stubs/curl" "$work/bin/curl"
good_sha=$(sha "$work/good.deb")

# Per-test world: $t holds dev/, config/, data/, share/, tmp/ and the stub
# state in stub/.
setup() {
	t="$work/t-$1"
	mkdir -p "$t/dev" "$t/config" "$t/data" "$t/share" "$t/tmp" "$t/stub"
	: >"$t/dev/pcie-rkep-0000:01:00.0"
	write_pins "$t/pins.env"
	echo MaskROM >"$t/stub/mode"
	echo NA >"$t/stub/health"
	cp "$work/good.deb" "$t/config/"
}

start() {
	# shellcheck disable=SC2086
	env PATH="$work/bin:$PATH" STUB_DIR="$t/stub" \
		RK1820_PINS="$t/pins.env" RK1820_DEV="$t/dev" RK1820_CONFIG="$t/config" \
		RK1820_DATA="$t/data" RK1820_SHARE="$t/share" RK1820_TMP="$t/tmp" \
		RK1820_POLL=0.2 RK1820_RETRY_MIN="${RETRY_MIN:-1}" RK1820_RETRY_MAX=4 RK1820_GRACE=1 \
		$shell "$script" >>"$t/log" 2>&1 &
	pid=$!
}

# Stops the script; succeeds only if it exits 0.
stop() {
	kill -TERM "$pid" 2>/dev/null
	wait "$pid"
	rc=$?
	pid=
	[ "$rc" -eq 0 ] || fail "exit status $rc after SIGTERM"
}

fail() {
	echo "    $*"
	ok=no
}

wait_for() {
	desc=$1
	shift
	i=0
	until "$@"; do
		i=$((i + 1))
		if [ "$i" -ge 100 ]; then
			fail "timed out waiting for: $desc"
			return 1
		fi
		sleep 0.1
	done
}

logged() { grep -q -- "$1" "$t/log" 2>/dev/null; }
called() { grep -q -- "$1" "$t/stub/calls" 2>/dev/null; }
count() { if [ -f "$t/stub/calls" ]; then grep -c -- "$1" "$t/stub/calls"; else echo 0; fi; }
running() { kill -0 "$1" 2>/dev/null; }
proxy_starts() { [ "$(count 'proxy start')" -ge "$1" ]; }

expect_count() {
	n=$(count "$1")
	[ "$n" -eq "$2" ] || fail "expected $2 call(s) matching '$1', saw $n"
}

# Every call any test makes must be ld, td or uf.
only_allowed_calls() {
	[ -f "$t/stub/calls" ] || return 0
	if grep -q FORBIDDEN "$t/stub/calls"; then
		fail "forbidden call: $(grep FORBIDDEN "$t/stub/calls" | head -n 1)"
	fi
	grep '^tool ' "$t/stub/calls" | grep -Ev '^tool (ld|-s [0-9a-f:.]+ (td|uf .* -reset))$' |
		while read -r line; do fail "unexpected tool call: $line"; done
}

nothing_executed() {
	if [ -f "$t/stub/calls" ] && grep -Eq '^(tool|smi|proxy)' "$t/stub/calls"; then
		fail "a Rockchip tool ran: $(head -n 1 "$t/stub/calls")"
	fi
}

test_no_node() {
	rm "$t/dev/pcie-rkep-0000:01:00.0"
	start
	wait_for "idle message" logged "pcie-rkep-\* node"
	sleep 1
	running "$pid" || fail "script exited without a node"
	expect_count " uf " 0
	nothing_executed
	stop
}

test_config_sha_mismatch() {
	rm "$t/config/good.deb"
	cp "$work/other.deb" "$t/config/"
	start
	wait_for "refusal" logged "refusing .*other.deb"
	sleep 0.5
	nothing_executed
	[ -e "$t/data/pkg-$good_sha" ] && fail "a package tree was extracted"
	running "$pid" || fail "script exited"
	stop
}

test_download_sha_mismatch() {
	rm "$t/config/good.deb"
	cp "$work/other.deb" "$t/stub/download"
	start
	wait_for "refusal" logged "refusing the download"
	sleep 0.3
	nothing_executed
	[ -z "$(ls -A "$t/data")" ] || fail "data dir not empty: $(ls -A "$t/data")"
	stop
}

test_member_pin_mismatch() {
	sed -i 's/^SHA256_PROXY=.*/SHA256_PROXY=0000/' "$t/pins.env"
	start
	wait_for "member refusal" logged "rknn3_transfer_proxy .* does not match its pin"
	sleep 0.3
	nothing_executed
	[ -e "$t/data/pkg-$good_sha" ] && fail "a package tree was kept"
	stop
}

test_card_offline() {
	start
	wait_for "healthy card" logged "is Online, health OK"
	sleep 0.6
	expect_count " uf " 1
	expect_count "proxy start" 1
	order=$(grep -Eo '^(tool -s [^ ]+ (td|uf)|proxy start)' "$t/stub/calls" | sed 's/^tool -s [^ ]* //' | tr '\n' ,)
	case $order in td,uf,proxy\ start,*) ;; *) fail "order was $order" ;; esac
	stop
}

test_card_online() {
	echo Loader >"$t/stub/mode"
	echo OK >"$t/stub/health"
	start
	wait_for "healthy card" logged "is Online, health OK"
	sleep 1
	expect_count " uf " 0
	expect_count "proxy start" 1
	stop
}

test_proxy_killed() {
	echo Loader >"$t/stub/mode"
	echo OK >"$t/stub/health"
	start
	wait_for "proxy" proxy_starts 1
	first=$(cat "$t/stub/proxy.pid")
	child=$(cat "$t/stub/proxy.child")
	kill -KILL "$first"
	wait_for "proxy restart" proxy_starts 2
	sleep 0.6
	expect_count "proxy start" 2
	expect_count " uf " 0
	running "$child" && fail "the dead proxy's child was left running"
	stop
}

test_card_goes_offline() {
	echo Loader >"$t/stub/mode"
	echo OK >"$t/stub/health"
	start
	wait_for "healthy card" logged "is Online, health OK"
	echo NA >"$t/stub/health"
	echo MaskROM >"$t/stub/mode"
	wait_for "re-push" called " uf "
	wait_for "proxy restart" proxy_starts 2
	sleep 1
	expect_count " uf " 1
	expect_count "proxy start" 2
	stop
}

test_sigterm() {
	echo Loader >"$t/stub/mode"
	echo OK >"$t/stub/health"
	start
	wait_for "proxy" proxy_starts 1
	proxy=$(cat "$t/stub/proxy.pid")
	child=$(cat "$t/stub/proxy.child")
	stop
	called "proxy stop $proxy" || fail "proxy did not get SIGTERM"
	running "$proxy" && fail "proxy still running"
	running "$child" && fail "proxy child still running"
	logged "stopped" || fail "no stop message"
}

test_libs_published() {
	old="$t/share/rk1820/oldsha"
	mkdir -p "$old/lib"
	echo old >"$old/lib/librknn3_api.so"
	ln -s oldsha "$t/share/rk1820/current"
	echo Loader >"$t/stub/mode"
	echo OK >"$t/stub/health"
	start
	wait_for "publish" logged "client libraries published"
	cur="$t/share/rk1820/current"
	[ -L "$cur" ] || fail "current is not a symlink"
	[ "$(readlink "$cur")" = "$good_sha" ] || fail "current -> $(readlink "$cur")"
	cmp -s "$cur/lib/librknn3_api.so" "$work/deb-good/usr/lib/librknn3_api.so" || fail "api lib differs"
	cmp -s "$cur/lib/librknn3_api_rkcp.so" "$work/deb-good/usr/lib/librknn3_api_rkcp.so" || fail "rkcp lib differs"
	grep -qx "deb_sha256 $good_sha" "$cur/VERSION" || fail "VERSION lacks the package hash"
	grep -qx "rknn3 1.2.0" "$cur/VERSION" || fail "VERSION lacks the runtime version"
	[ -e "$old" ] && fail "old library set not pruned"
	for f in "$t/share/rk1820"/* "$t/share/rk1820"/.[!.]*; do
		case ${f##*/} in "$good_sha" | current | '*' | '.[!.]*') ;; *) fail "leftover: $f" ;; esac
	done
	stop
}

test_download() {
	rm "$t/config/good.deb"
	cp "$work/good.deb" "$t/stub/download"
	start
	wait_for "proxy" proxy_starts 1
	expect_count "^curl " 1
	called "--proto =https --proto-redir =https" || fail "curl not limited to https"
	called "https://example.invalid/dl?a=1&b=2" || fail "curl not given the pinned URL"
	[ -f "$t/data/$good_sha.deb" ] || fail "download not cached"
	stop
}

test_sigterm_during_download() {
	rm "$t/config/good.deb"
	: >"$t/stub/slow"
	start
	wait_for "download" called "^curl "
	began=$(date +%s)
	stop
	[ $(($(date +%s) - began)) -lt 5 ] || fail "SIGTERM waited for the download"
}

test_offline_restart() {
	rm "$t/config/good.deb"
	cp "$work/good.deb" "$t/stub/download"
	start
	wait_for "proxy" proxy_starts 1
	stop
	rm "$t/stub/download" "$t/data/$good_sha.deb"
	: >"$t/stub/calls"
	start
	wait_for "proxy" proxy_starts 1
	expect_count "^curl " 0
	expect_count " uf " 0
	logged "using RKNN3 1.2.0 from the cached copy" || fail "cached start did not name the package"
	stop
}

test_wedged_card() {
	echo Loader >"$t/stub/mode"
	echo NA >"$t/stub/health"
	start
	wait_for "wedged message" logged "not healthy and not in MaskROM"
	sleep 1
	expect_count " uf " 0
	expect_count "proxy start" 1
	[ "$(grep -c "not healthy" "$t/log")" -eq 1 ] || fail "wedged state logged more than once"
	stop
}

test_bdf_from_ld() {
	export STUB_BDF=0003:31:00.0
	start
	wait_for "push" called " uf "
	called "^tool -s 0003:31:00.0 uf " || fail "uf not aimed at the BDF ld reported"
	stop
	unset STUB_BDF
}

test_failed_push_backs_off() {
	echo 234 >"$t/stub/uf_rc"
	RETRY_MIN=5
	start
	wait_for "failed push" logged "firmware push failed"
	sleep 1.5
	expect_count " uf " 1
	running "$pid" || fail "script exited"
	stop
	RETRY_MIN=
}

test_no_card_listed() {
	: >"$t/stub/nocard"
	start
	wait_for "no-card message" logged "lists no card"
	sleep 0.5
	expect_count " td" 0
	expect_count " uf " 0
	running "$pid" || fail "script exited"
	stop
}

test_manifest_matches_pins() {
	version=$(sed -n 's/^version: *"\{0,1\}\([^"]*\)"\{0,1\}$/\1/p' "$root/rk1820/config.yaml")
	pinned=$(sed -n 's/^RKNN3_VERSION=//p' "$root/rk1820/pins.env")
	case $version in "$pinned"-[0-9]*) ;; *) fail "version $version does not start with $pinned-" ;; esac
	grep -qx 'image: ghcr.io/bbangert/vagus-rk1820' "$root/rk1820/config.yaml" || fail "image line"
}

tests="no_node config_sha_mismatch download_sha_mismatch member_pin_mismatch
card_offline card_online proxy_killed card_goes_offline sigterm libs_published
download sigterm_during_download offline_restart wedged_card bdf_from_ld failed_push_backs_off
no_card_listed manifest_matches_pins"

for name in ${ONLY:-$tests}; do
	ok=yes
	setup "$name"
	"test_$name"
	only_allowed_calls
	if [ -n "$pid" ]; then
		kill -KILL "$pid" 2>/dev/null
		wait "$pid" 2>/dev/null
		pid=
	fi
	[ -f "$t/stub/proxy.pid" ] && kill -KILL "-$(cat "$t/stub/proxy.pid")" 2>/dev/null
	if [ "$ok" = yes ]; then
		echo "ok   $name"
		passed=$((passed + 1))
	else
		echo "FAIL $name"
		sed 's/^/    | /' "$t/log" 2>/dev/null
		failed="$failed $name"
	fi
done

echo "$passed passed, shell: $shell"
[ -z "$failed" ] || {
	echo "failed:$failed"
	exit 1
}
