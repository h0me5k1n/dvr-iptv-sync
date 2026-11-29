#!/bin/sh
# =============================================================================
# dvr-iptv-sync.sh - IPTV provider domain routing manager for domain_vpn_routing
# =============================================================================
# Reads M3U or Xtream Codes provider URLs from a cfg file, extracts stream
# domains, and updates a domain_vpn_routing policy on Asuswrt-Merlin routers.
#
# Usage:
#   sh dvr-iptv-sync.sh          - dry run (check only, no changes made)
#   sh dvr-iptv-sync.sh UPDATE   - apply updates to domain_vpn_routing policy
#
# Requirements:
#   - Asuswrt-Merlin firmware with domain_vpn_routing installed via amtm
#   - Entware curl with SSL support (opkg install curl)
#   - A domain_vpn_routing policy already created (see README)
#
# Configuration:
#   Edit dvr-iptv-sync.cfg (in the same directory as this script) to add your
#   IPTV provider URLs. See dvr-iptv-sync.cfg.example for format details.
# =============================================================================

# Entware binaries are not in PATH when scripts are run with sh on Merlin
export PATH=/opt/bin:/opt/sbin:$PATH

SCRIPTNAME="$(basename "$0")"
SCRIPTDIR="$(cd "$(dirname "$0")" && pwd)"
vLOG="$SCRIPTDIR/${SCRIPTNAME%.*}.log"
LISTFILE="$SCRIPTDIR/${SCRIPTNAME%.*}.cfg"

# Lock and temp files live in /tmp (RAM) so a reboot mid-run cannot leave a
# stale lock behind on persistent storage.
LOCKFILE="/tmp/${SCRIPTNAME%.*}.lock"
CURLERR="/tmp/dvr_iptv_sync_$$.err"
CURLRC="/tmp/dvr_iptv_sync_$$.rc"

# domain_vpn_routing policy name (must be created before running this script)
POLICY_NAME=IPTV

# Derived path to the policy domain list file
DOMAINLIST_FILE="/jffs/configs/domain_vpn_routing/policy_${POLICY_NAME}_domainlist"

# Timeouts in seconds for curl requests: connection setup, and the whole
# transfer (large M3U playlists can take a minute or more to stream)
CURLTIMEOUT=30
CURLMAXTIME=300

# Interface to bind playlist downloads to. Leave empty to auto-detect from the
# domain_vpn_routing policy config (recommended). Set explicitly to override,
# e.g. tun11 (OpenVPN client 1) or wg11 (WireGuard client 1).
CURL_INTERFACE=""

# Known dynamic DNS providers - use the full hostname rather than the
# registrable domain for these, so the whole provider is not routed
DYNAMIC_DNS_PROVIDERS="ddns.net dynns.com dyndns.org dynu.net dynu.com
duckdns.org freeddns.org mooo.com
no-ip.com no-ip.org no-ip.biz hopto.org zapto.org sytes.net myftp.org
myftp.biz serveftp.com servebeer.com redirectme.net servehttp.com
servegame.com ddnsking.com"

# Second-level labels used under country-code TLDs (e.g. co.uk, com.au).
# For these the registrable domain is three labels, not two.
CC_SECOND_LEVELS="ac co com edu gov ltd me mil ne net nhs nic or org plc sch"

# =============================================================================
# LOGGING
# =============================================================================

PrintLog() {
    echo "[$(date)] - ${*}" >> "${vLOG}"
}

TrimLog() {
    [ -f "$vLOG" ] || return
    local LINES
    LINES=$(wc -l < "$vLOG")
    if [ "$LINES" -gt 500 ]; then
        local TMP="/tmp/dvr_iptv_sync_trim_$$"
        tail -250 "$vLOG" > "$TMP" && mv "$TMP" "$vLOG"
    fi
}

log_and_print() {
    echo "$*"
    PrintLog "$*"
}

SysLog() {
    logger -t "dvr-iptv-sync" "$*"
}

# Strip the query string from a URL before logging it. M3U URLs commonly carry
# username=...&password=... and must not end up in the log file or syslog.
redact_url() {
    case "$1" in
        *\?*) echo "${1%%\?*}?<redacted>" ;;
        *)    echo "$1" ;;
    esac
}

# Print the lowercased hostname of each URL read from stdin
url_host() {
    awk -F'[/:]' '{ sub(/\r$/, ""); print tolower($4) }'
}

# Last curl error message, query strings removed
curl_error() {
    sed 's/?[^[:space:]]*/?<redacted>/g' "$CURLERR" 2>/dev/null | tail -1
}

# =============================================================================
# INTERFACE DETECTION
# =============================================================================

# Read the interface assigned to the policy from domain_vpn_routing's config
# and map it to the tunnel device name curl can bind to.
detect_policy_interface() {
    local DVR_CONF="/jffs/configs/domain_vpn_routing/domain_vpn_routing.conf"
    [ -f "$DVR_CONF" ] || return 0

    local IFACE
    IFACE=$(awk -F"|" -v p="$POLICY_NAME" '$1 == p {print $4; exit}' "$DVR_CONF")

    case "$IFACE" in
        ovpnc1) echo "tun11" ;;
        ovpnc2) echo "tun12" ;;
        ovpnc3) echo "tun13" ;;
        ovpnc4) echo "tun14" ;;
        ovpnc5) echo "tun15" ;;
        wgc1)   echo "wg11"  ;;
        wgc2)   echo "wg12"  ;;
        wgc3)   echo "wg13"  ;;
        wgc4)   echo "wg14"  ;;
        wgc5)   echo "wg15"  ;;
        *)      echo ""      ;;  # WAN or unknown — no binding needed
    esac
}

# =============================================================================
# PREFLIGHT CHECKS
# =============================================================================

preflight_checks() {
    local ERRORS=0

    echo "Running preflight checks..."

    # Check cfg file exists
    if [ ! -f "$LISTFILE" ]; then
        echo "ERROR: Config file not found: $LISTFILE"
        echo "       Copy dvr-iptv-sync.cfg.example to dvr-iptv-sync.cfg and edit it."
        ERRORS=$((ERRORS + 1))
    fi

    # Check domain_vpn_routing script exists
    if [ ! -f "/jffs/scripts/domain_vpn_routing.sh" ]; then
        echo "ERROR: /jffs/scripts/domain_vpn_routing.sh not found."
        echo "       Install domain_vpn_routing via amtm:"
        echo "         amtm"
        echo "       Then select the option to install domain_vpn_routing."
        ERRORS=$((ERRORS + 1))
    fi

    # Check policy domainlist file exists
    if [ ! -f "$DOMAINLIST_FILE" ]; then
        echo "ERROR: Policy domainlist not found: $DOMAINLIST_FILE"
        echo "       Create the '$POLICY_NAME' policy in domain_vpn_routing first:"
        echo "       /jffs/scripts/domain_vpn_routing.sh createpolicy"
        ERRORS=$((ERRORS + 1))
    else
        echo "  [OK] Policy $POLICY_NAME found"

        # Auto-detect download interface from policy config if not manually set
        if [ -z "$CURL_INTERFACE" ]; then
            CURL_INTERFACE=$(detect_policy_interface)
            if [ -n "$CURL_INTERFACE" ]; then
                echo "  [OK] Auto-detected download interface: $CURL_INTERFACE"
            else
                echo "  [OK] Policy routed via WAN — no interface binding needed"
            fi
        else
            echo "  [OK] Download interface (manual override): $CURL_INTERFACE"
        fi
    fi

    # Check curl is available
    if ! which curl >/dev/null 2>&1; then
        echo "ERROR: curl not found."
        echo "       Install via Entware: opkg install curl"
        ERRORS=$((ERRORS + 1))
    else
        if ! curl --version 2>&1 | grep -qi "ssl\|openssl\|mbedtls\|wolfssl\|nss"; then
            echo "WARNING: curl may not have SSL support."
            echo "         Install Entware curl for HTTPS support: opkg install curl"
        else
            echo "  [OK] curl SSL support detected"
        fi
    fi

    # Warn if cru job is not persisted in services-start (won't survive reboot)
    if ! grep -qs "dvr-iptv-sync" /jffs/scripts/services-start; then
        echo "  WARNING: Cron job not found in /jffs/scripts/services-start."
        echo "           The schedule will not survive a reboot. To fix, run:"
        echo "           echo 'cru a dvr-iptv-sync \"0 3,12,19 * * * sh ${SCRIPTDIR}/${SCRIPTNAME} UPDATE\"' >> /jffs/scripts/services-start"
        echo "           chmod +x /jffs/scripts/services-start"
    else
        echo "  [OK] Cron job persisted in services-start"
    fi

    if [ "$ERRORS" -gt 0 ]; then
        echo ""
        echo "Preflight checks failed with $ERRORS error(s). Exiting."
        PrintLog "Preflight checks failed with $ERRORS error(s). Exiting."
        SysLog "ERROR: preflight failed with $ERRORS error(s)"
        exit 1
    fi

    echo "  [OK] All preflight checks passed."
    echo ""
}

# =============================================================================
# FETCHING
# =============================================================================

# Run curl with the common options. The body goes to stdout and any error
# message to $CURLERR. Returns curl's exit status.
fetch_url() {
    if [ -n "$CURL_INTERFACE" ]; then
        set -- --interface "$CURL_INTERFACE" "$@"
    fi
    curl "$@" --connect-timeout "$CURLTIMEOUT" --max-time "$CURLMAXTIME" \
        -sS --fail -L 2>"$CURLERR" </dev/null
}

# Warn on stderr, in the log file and in syslog
warn() {
    echo "  WARNING: $*" >&2
    PrintLog "  WARNING: $*"
    SysLog "WARNING: $*"
}

# Stream an M3U playlist and print the unique hosts of its stream URLs.
# The playlist is piped straight into awk and never stored: provider playlists
# can be hundreds of MB, and /tmp on the router is RAM.
# All log output goes to stderr so it is not captured when called with $().
fetch_m3u_hosts() {
    local URL="$1"
    local LABEL
    LABEL=$(redact_url "$URL")

    echo "  Streaming M3U from: $LABEL" >&2
    PrintLog "  Streaming M3U from: $LABEL"

    rm -f "$CURLRC"
    local RESULT
    RESULT=$( { fetch_url "$URL"; echo $? > "$CURLRC"; } | awk -F'[/:]' '
        /^[[:space:]]*https?:\/\// {
            sub(/^[[:space:]]+/, ""); sub(/\r$/, "")
            h = tolower($4)
            if (h != "" && !(h in seen)) { seen[h] = 1; print h }
        }')

    local RC
    RC=$(cat "$CURLRC" 2>/dev/null)
    if [ "${RC:-1}" -ne 0 ]; then
        warn "download from $LABEL failed (curl exit ${RC:-?}): $(curl_error)"
        # A partial download still yields valid hosts, so carry on if we got any
    fi

    if [ -z "$RESULT" ]; then
        [ "${RC:-1}" -eq 0 ] && warn "playlist from $LABEL contained no http(s) stream URLs"
        return 1
    fi

    echo "$RESULT"
}

# Ask an Xtream Codes server which host it serves streams from.
# player_api.php returns a few hundred bytes of JSON, including
# server_info.url, instead of the full (often 100+ MB) playlist. Every stream
# URL in an XC playlist is built from that host, so the result is the same.
# All log output goes to stderr so it is not captured when called with $().
fetch_xc_hosts() {
    local SERVER="$1"
    local XC_USER="$2"
    local XC_PASS="$3"

    echo "  Querying XC API on: $SERVER" >&2
    PrintLog "  Querying XC API on: $SERVER"

    local API
    API=$(fetch_url "${SERVER}/player_api.php?username=${XC_USER}&password=${XC_PASS}")
    local RC=$?
    if [ "$RC" -ne 0 ] || [ -z "$API" ]; then
        warn "XC API request to $SERVER failed (curl exit $RC): $(curl_error)"
        return 1
    fi

    case "$API" in
        *'"auth":0'[,}]*|*'"auth":"0"'*)
            warn "XC API on $SERVER rejected the credentials for user $XC_USER"
            return 1
            ;;
    esac

    # server_info.url is normally a bare hostname; tolerate a full URL or a port
    local HOST
    HOST=$(printf '%s' "$API" | grep -o '"server_info":{[^}]*}' \
        | grep -o '"url":"[^"]*"' | cut -d'"' -f4 \
        | sed 's#\\/#/#g; s#^[a-zA-Z]*://##; s#[:/].*##' | tr 'A-Z' 'a-z')

    if [ -z "$HOST" ]; then
        warn "XC API on $SERVER returned no server_info.url"
        return 1
    fi

    echo "$HOST"
}

# =============================================================================
# DOMAIN LOGIC
# =============================================================================

# Get the routing domain for a hostname: the registrable domain (example.com,
# example.co.uk), or the full hostname for dynamic DNS providers.
get_routing_domain() {
    echo "$1" | awk -F. -v dyn="$DYNAMIC_DNS_PROVIDERS" -v sld="$CC_SECOND_LEVELS" '
        BEGIN {
            n = split(dyn, d, /[[:space:]]+/); for (i = 1; i <= n; i++) D[d[i]] = 1
            n = split(sld, s, /[[:space:]]+/); for (i = 1; i <= n; i++) S[s[i]] = 1
        }
        {
            if (NF <= 2) { print; next }
            r = $(NF-1) "." $NF
            if (r in D) { print; next }
            # ccTLD with a generic second level, e.g. co.uk: keep three labels
            if (length($NF) == 2 && ($(NF-1) in S)) r = $(NF-2) "." r
            print r
        }'
}

# =============================================================================
# DOMAIN_VPN_ROUTING UPDATE LOGIC
# =============================================================================

# Remove blank lines from the policy domainlist. Earlier versions of this
# script appended a blank line on every update; domain_vpn_routing does not
# need them. The file is rewritten in place to keep its owner and permissions.
tidy_domainlist() {
    local BLANKS
    BLANKS=$(grep -c '^[[:space:]]*$' "$DOMAINLIST_FILE" 2>/dev/null)
    [ "${BLANKS:-0}" -gt 0 ] || return 0

    if [ "$ACTION" = "UPDATE" ]; then
        local TMP="$DOMAINLIST_FILE.tmp.$$"
        grep -v '^[[:space:]]*$' "$DOMAINLIST_FILE" > "$TMP"
        cat "$TMP" > "$DOMAINLIST_FILE" && rm -f "$TMP"
        log_and_print "Removed $BLANKS blank line(s) from policy $POLICY_NAME domainlist."
    else
        log_and_print "$BLANKS blank line(s) would be removed from policy $POLICY_NAME domainlist."
    fi
}

process_hosts() {
    local HOSTS="$1"
    local NEW_DOMAINS=""

    # Read existing entries from the policy domainlist
    local EXISTING
    EXISTING=$(grep -v '^$' "$DOMAINLIST_FILE" 2>/dev/null)

    for HOST in $HOSTS; do
        # Skip bare IP addresses - domain_vpn_routing is domain-based only
        if expr "$HOST" : '[0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*$' >/dev/null 2>&1; then
            log_and_print "  [SKIP] $HOST is a bare IP address - skipping"
            continue
        fi

        local RDOMAIN
        RDOMAIN=$(get_routing_domain "$HOST")

        if echo "$EXISTING" | grep -qixF "$RDOMAIN"; then
            log_and_print "  [DOM ] $HOST (routing as $RDOMAIN) already in policy"
        else
            log_and_print "  [DOM+] $HOST (routing as $RDOMAIN) NOT in policy - will add"
            # Avoid duplicates within a single run
            if ! echo "$NEW_DOMAINS" | grep -qxF "$RDOMAIN" 2>/dev/null; then
                NEW_DOMAINS=$(printf "%s\n%s" "$NEW_DOMAINS" "$RDOMAIN")
            fi
        fi
    done

    NEW_DOMAINS=$(echo "$NEW_DOMAINS" | grep -v '^$')

    tidy_domainlist

    if [ -n "$NEW_DOMAINS" ]; then
        local COUNT
        COUNT=$(echo "$NEW_DOMAINS" | wc -l)
        if [ "$ACTION" = "UPDATE" ]; then
            log_and_print "Adding $COUNT new domain(s) to policy $POLICY_NAME..."
            # One domain per line, as domain_vpn_routing's own adddomain writes
            # them. Make sure the file ends in a newline before appending.
            if [ -s "$DOMAINLIST_FILE" ] && [ -n "$(tail -c 1 "$DOMAINLIST_FILE")" ]; then
                echo >> "$DOMAINLIST_FILE"
            fi
            printf "%s\n" "$NEW_DOMAINS" >> "$DOMAINLIST_FILE"
            log_and_print "Querying policy $POLICY_NAME..."
            sh /jffs/scripts/domain_vpn_routing.sh querypolicy "$POLICY_NAME"
            log_and_print "Policy query completed."
            SYNC_RESULT="$COUNT domain(s) added to policy $POLICY_NAME"
        else
            log_and_print "$COUNT domain(s) would be added (run with UPDATE to apply)."
            SYNC_RESULT="DRY RUN: $COUNT domain(s) would be added to policy $POLICY_NAME"
        fi
    else
        log_and_print "Policy $POLICY_NAME is already up to date."
        SYNC_RESULT="policy $POLICY_NAME up to date"
    fi
}

# =============================================================================
# MAIN
# =============================================================================

# Prevent concurrent runs. The lock holds our PID and is created atomically
# (noclobber); a lock whose PID is no longer running is treated as stale.
acquire_lock() {
    ( set -C; echo "$$" > "$LOCKFILE" ) 2>/dev/null && return 0

    local OTHER
    OTHER=$(cat "$LOCKFILE" 2>/dev/null)
    if [ -n "$OTHER" ] && kill -0 "$OTHER" 2>/dev/null; then
        log_and_print "Another instance is running (PID $OTHER) - exiting."
        SysLog "skipped: another instance is running (PID $OTHER)"
        exit 1
    fi

    log_and_print "Removing stale lock file (PID ${OTHER:-unknown} is not running)."
    rm -f "$LOCKFILE"
    if ! ( set -C; echo "$$" > "$LOCKFILE" ) 2>/dev/null; then
        log_and_print "Could not create lock file $LOCKFILE - exiting."
        SysLog "ERROR: could not create lock file $LOCKFILE"
        exit 1
    fi
}

acquire_lock
trap 'rm -f "$LOCKFILE" "$CURLERR" "$CURLRC"' EXIT
trap 'exit 1' INT TERM HUP

START_TIME=$(date +%s)

TrimLog
PrintLog "-----"
PrintLog "$SCRIPTNAME started"

ACTION="${1:-null}"
SYNC_RESULT="no hosts found"

if [ "$ACTION" = "UPDATE" ]; then
    log_and_print "Mode: UPDATE (changes will be applied)"
else
    log_and_print "Mode: DRY RUN (pass UPDATE as argument to apply changes)"
fi
SysLog "started [$ACTION]"
echo ""

preflight_checks

ALL_HOSTS=""

while IFS= read -r LINE; do
    # Strip carriage returns (CRLF files) and leading/trailing whitespace
    LINE=$(printf '%s' "$LINE" | tr -d '\r' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
    case "$LINE" in
        ""|\#*) continue ;;
    esac

    TYPE=$(echo "$LINE" | cut -d'|' -f1)

    case "$TYPE" in
        M3U)
            URL=$(echo "$LINE" | cut -d'|' -f2)
            log_and_print "Processing M3U provider: $(redact_url "$URL")"
            HOSTS=$(fetch_m3u_hosts "$URL")
            SOURCE_HOST=$(echo "$URL" | url_host)
            ;;
        XC)
            SERVER=$(echo "$LINE" | cut -d'|' -f2)
            SERVER="${SERVER%/}"
            XC_USER=$(echo "$LINE" | cut -d'|' -f3)
            XC_PASS=$(echo "$LINE" | cut -d'|' -f4)
            log_and_print "Processing XC provider: $SERVER (user: $XC_USER)"
            HOSTS=$(fetch_xc_hosts "$SERVER" "$XC_USER" "$XC_PASS")
            SOURCE_HOST=$(echo "$SERVER" | url_host)
            ;;
        *)
            log_and_print "WARNING: Unknown line type '$TYPE' - skipping: $LINE"
            continue
            ;;
    esac

    # Always include the provider's own host, even if the fetch failed
    [ -n "$SOURCE_HOST" ] && HOSTS=$(printf "%s\n%s" "$HOSTS" "$SOURCE_HOST" | sort -u | grep -v '^$')

    if [ -n "$HOSTS" ]; then
        HOSTCOUNT=$(echo "$HOSTS" | wc -l)
        log_and_print "  Found $HOSTCOUNT unique host(s):"
        echo "$HOSTS" | while IFS= read -r H; do
            log_and_print "    $(get_routing_domain "$H") (from $H)"
        done
        ALL_HOSTS=$(printf "%s\n%s" "$ALL_HOSTS" "$HOSTS" | sort -u | grep -v '^$')
    fi

    echo ""

done < "$LISTFILE"

if [ -n "$ALL_HOSTS" ]; then
    TOTAL=$(echo "$ALL_HOSTS" | wc -l)
    log_and_print "Processing $TOTAL unique host(s) across all providers..."
    echo ""
    process_hosts "$ALL_HOSTS"
else
    log_and_print "No hosts found across any providers. Check your cfg file and provider URLs."
fi

ELAPSED=$(($(date +%s) - START_TIME))

echo ""
PrintLog "$SCRIPTNAME completed in ${ELAPSED}s"
log_and_print "$SCRIPTNAME completed in ${ELAPSED}s."
SysLog "completed - $SYNC_RESULT (${ELAPSED}s)"
