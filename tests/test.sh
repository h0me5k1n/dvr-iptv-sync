#!/bin/sh
# Tests for dvr-iptv-sync.sh's policy update logic. Runs anywhere with a POSIX
# sh (dash, busybox ash): no router, network or domain_vpn_routing needed.
#
#   sh tests/test.sh

HERE="$(cd "$(dirname "$0")" && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

DVR_IPTV_SYNC_TEST=1
# shellcheck source=dvr-iptv-sync.sh disable=SC2034  # the variables set below are read by the sourced script
. "$HERE/../dvr-iptv-sync.sh"

# Point everything the script touches at the scratch directory
vLOG="$WORK/test.log"
DOMAINLIST_FILE="$WORK/domainlist"
DVR_SCRIPT="$WORK/domain_vpn_routing.sh"
echo 'echo "$@" >> "'"$WORK"'/querypolicy.calls"' > "$DVR_SCRIPT"
SysLog() { :; }

FAILED=0
PASSED=0

check() {   # check <description> <expected domainlist, one per line>
    ACTUAL=$(cat "$DOMAINLIST_FILE")
    if [ "$ACTUAL" = "$2" ]; then
        PASSED=$((PASSED + 1))
    else
        FAILED=$((FAILED + 1))
        printf 'FAIL: %s\n  expected:\n%s\n  actual:\n%s\n' "$1" "$2" "$ACTUAL"
    fi
}

run() {     # run <ACTION> <hosts...>, starting from the domainlist given on stdin
    cat > "$DOMAINLIST_FILE"
    ACTION="$1"; shift
    process_hosts "$*" > "$WORK/out" 2>&1
}

# The regression this guards (#4): a subdomain stream host must be added as
# itself. domain_vpn_routing looks names up exactly, so its parent domain
# doesn't cover it.
printf 'example.com\n' | run UPDATE tv.example.com
check "subdomain host is added by full hostname even when its parent is listed" \
"example.com
tv.example.com"

printf '' | run UPDATE tv.example.co.uk
check "ccTLD subdomain host is added by full hostname" "tv.example.co.uk"

printf '' | run UPDATE myname.duckdns.org
check "dynamic DNS host is added by full hostname" "myname.duckdns.org"

printf 'TV.Example.com\n' | run UPDATE tv.example.com
check "a host already listed (any case) is not added again" "TV.Example.com"

printf '' | run UPDATE a.example.com b.example.com a.example.com
check "hosts are deduplicated within a run" \
"a.example.com
b.example.com"

printf '' | run UPDATE 203.0.113.7 tv.example.com
check "bare IP addresses are skipped" "tv.example.com"

printf 'example.com\n' | run DRYRUN tv.example.com
check "a dry run changes nothing" "example.com"
if grep -q "tv.example.com NOT in policy - will add" "$WORK/out"; then
    PASSED=$((PASSED + 1))
else
    FAILED=$((FAILED + 1)); echo "FAIL: a dry run reports the full hostname it would add"; cat "$WORK/out"
fi

printf 'example.com\n\n\nother.example\n' | run UPDATE tv.example.com
check "blank lines are removed and the new host appended" \
"example.com
other.example
tv.example.com"

rm -f "$WORK/querypolicy.calls"
printf 'tv.example.com\n' | run UPDATE tv.example.com
if [ -e "$WORK/querypolicy.calls" ]; then
    FAILED=$((FAILED + 1)); echo "FAIL: the policy is not queried when nothing was added"
else
    PASSED=$((PASSED + 1))
fi
printf '' | run UPDATE tv.example.com
if [ "$(cat "$WORK/querypolicy.calls" 2>/dev/null)" = "querypolicy $POLICY_NAME" ]; then
    PASSED=$((PASSED + 1))
else
    FAILED=$((FAILED + 1)); echo "FAIL: the policy is queried once after adding"
fi

echo "$PASSED passed, $FAILED failed"
[ "$FAILED" -eq 0 ]
