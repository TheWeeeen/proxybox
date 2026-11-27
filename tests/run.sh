#!/usr/bin/env bash
set -euo pipefail
umask 077
if [[ $- == *x* ]]; then set +x; fi
cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.."

test_name='bash syntax'
sandbox_started=0
test_state=
finish() {
  local result=$?
  trap - EXIT
  if (( sandbox_started )); then
    if ! ./proxybox down >/dev/null; then
      printf 'FAIL sandbox cleanup\n' >&2
      result=1
    else
      sandbox_started=0
    fi
  fi
  if [[ -n $test_state ]] && (( ! sandbox_started )); then rm -rf -- "$test_state"; fi
  if (( result )); then printf 'FAIL %s\n' "$test_name" >&2; fi
  exit "$result"
}
trap finish EXIT

bash -n ./proxybox
printf 'PASS bash syntax\n'
test_name='ShellCheck'
shellcheck -S warning ./proxybox
printf 'PASS ShellCheck\n'

if [[ ${PROXYBOX_E2E:-} != 1 || -z ${PROXYBOX_UPSTREAM:-} ]]; then
  printf 'SKIP end-to-end (requires PROXYBOX_E2E=1 and PROXYBOX_UPSTREAM)\n'
  exit 0
fi

test_name='end-to-end setup'
# shellcheck source=../proxybox
source ./proxybox
test_state=$(mktemp -d /run/proxybox-e2e.XXXXXXXX)
export PB_STATE=$test_state PB_NS=proxybox-e2e-${test_state##*.}
init
need curl
[[ ! -e $OWNER ]]
sandbox_started=1
./proxybox up
printf 'PASS sandbox startup\n'

test_name='exit IP equals upstream exit IP'
upstream=$PROXYBOX_UPSTREAM
unset PROXYBOX_UPSTREAM
parse_upstream "$upstream"
if [[ $PROTO == socks5 ]]; then upstream=socks5h://${upstream#*://}; fi
# Supply the proxy URL via stdin so credentials stay out of curl's arguments.
expected=$(printf 'proxy = "%s"\n' "$upstream" |
  env -i PATH="$PATH" curl -q -4 --config - --noproxy '' --fail --silent \
    --connect-timeout 4 --max-time 10 "$IP_URL")
actual=$(./proxybox ip)
ipv4_number "$expected" >/dev/null
[[ $actual == "$expected" ]]
printf 'PASS exit IP equals upstream exit IP (%s)\n' "$actual"

test_name='direct traffic blocked with sing-box stopped'
find_pid "$CFG" >/dev/null
stop_box "$CFG"
stop_box "$GWCFG"
if find_pid "$CFG" >/dev/null || find_pid "$GWCFG" >/dev/null; then exit 1; fi
probe_direct
printf 'PASS direct traffic blocked with sing-box stopped\n'

test_name='down removes the network namespace and nftables table'
./proxybox down
tables=$(nft list tables)
[[ $tables != *"table inet $TABLE"* ]]
[[ ! -e /run/netns/$NS ]]
if ip link show dev "$HPX" >/dev/null 2>&1; then exit 1; fi
sandbox_started=0
printf 'PASS down removed the network namespace, veth and nftables table\n'
