#!/usr/bin/env bash
# =============================================================================
#  asl-diag.sh - AllStarLink (ASL3) connection diagnostics
#
#  One-time snapshot. Logs every check to full.log and writes a plain-text
#  report.txt you can read or paste into the ASL community forum.
#
#  What it does:
#    1. System, package and time-sync info
#    2. Local node config (bindport, lookup method, registration config)
#    3. Network: LAN/public IP, DHCP vs static, CGNAT / double-NAT hints
#    4. Asterisk/IAX listener, registration state, perceived IP:port
#    5. Host firewall rules (ufw, firewalld, nftables, iptables)
#    6. Your node's directory records (system DNS vs 8.8.8.8 vs rpt lookup)
#    7. asl-node-auth-check (if installed)
#    8. For each node you enter:
#         - lookups from every source, compared
#         - IAX2 POKE probe (does their node answer on its IAX port?)
#         - ping (informational)
#         - REAL monitor-only link attempt (rpt cmd ... ilink 2), with packet
#           capture and Asterisk log capture, then disconnect (ilink 1)
#
#  NOTE: Link attempts really link your node to the target node in monitor
#  mode. The other node may announce the connection on the air.
#
#  Secrets: registration passwords are masked; manager.conf and iax.conf user
#  secrets are never copied into the logs.
#
#  Usage:  sudo ./asl-diag.sh
#  Output: /var/log/asl-diag/<timestamp>/
# =============================================================================

set -u
VERSION="1.0"
TS=$(date +%Y%m%d-%H%M%S)
OUTDIR="/var/log/asl-diag/$TS"
FULL="$OUTDIR/full.log"
REPORT="$OUTDIR/report.txt"
AST_ETC="/etc/asterisk"
DIAG_LOG_NAME="asldiag-$TS.log"
DIAG_LOG="/var/log/asterisk/$DIAG_LOG_NAME"

declare -a SUMMARY=() HINTS=() TARGETS=()
PASS=0; WARN=0; FAIL=0
TARGET_BLOCKS=""
ASTOK=0
LOCAL=""
BINDPORT="4569"
PUBIP=""
LANIP=""
CURRENT_LINK=""
LOGGER_ADDED=0
TCPDUMP_PID=""

# --------------------------------------------------------------------------- #
# Helpers
# --------------------------------------------------------------------------- #
have()    { command -v "$1" >/dev/null 2>&1; }
log()     { printf '%s\n' "$*" >>"$FULL"; }
say()     { printf '%s\n' "$*"; log "$*"; }
section() { printf '\n=== %s ===\n' "$1"; printf '\n\n################ %s ################\n' "$1" >>"$FULL"; }

# run "label" cmd args...   -> output goes to full.log only
run() {
    local label="$1"; shift
    local rc
    {
        printf '\n--- %s\n$ %s\n' "$label" "$*"
        timeout 60 "$@" 2>&1
        rc=$?
        printf '[exit %s]\n' "$rc"
    } >>"$FULL"
}

# ast "cli command" -> prints output
ast() { timeout 20 asterisk -rx "$1" 2>&1; }

# runast "cli command" -> logs output to full.log and prints it
runast() {
    local out
    out=$(ast "$1")
    printf '\n--- asterisk -rx "%s"\n%s\n' "$1" "$out" >>"$FULL"
    printf '%s\n' "$out"
}

result() {
    local lvl="$1"; shift
    SUMMARY+=("[$lvl] $*")
    case "$lvl" in
        PASS) PASS=$((PASS+1)) ;;
        WARN) WARN=$((WARN+1)) ;;
        FAIL) FAIL=$((FAIL+1)) ;;
    esac
    printf '  [%s] %s\n' "$lvl" "$*"
    log "[$lvl] $*"
}

hint() { HINTS+=("$*"); }

is_ipv4() { [[ "$1" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; }

is_rfc1918() {
    local a b
    IFS=. read -r a b _ _ <<<"$1"
    [[ $a == 10 ]] && return 0
    [[ $a == 172 && $b -ge 16 && $b -le 31 ]] && return 0
    [[ $a == 192 && $b == 168 ]] && return 0
    return 1
}

is_cgnat() {
    local a b
    IFS=. read -r a b _ _ <<<"$1"
    [[ $a == 100 && $b -ge 64 && $b -le 127 ]]
}

redact() { sed -E 's/(=>[[:space:]]*[^:[:space:]]+:)[^@]+@/\1********@/'; }

# Match a node number as a whole word inside text
has_node() { grep -qE "(^|[^0-9])$1([^0-9]|$)"; }

cleanup() {
    if [[ -n "$CURRENT_LINK" && -n "$LOCAL" ]]; then
        ast "rpt cmd $LOCAL ilink 1 $CURRENT_LINK" >/dev/null
        log "cleanup: disconnected $CURRENT_LINK"
        CURRENT_LINK=""
    fi
    if [[ -n "$TCPDUMP_PID" ]]; then
        kill -INT "$TCPDUMP_PID" 2>/dev/null; wait "$TCPDUMP_PID" 2>/dev/null
        TCPDUMP_PID=""
    fi
    if (( LOGGER_ADDED )); then
        ast "logger remove channel $DIAG_LOG_NAME" >/dev/null
        LOGGER_ADDED=0
    fi
}
trap 'echo; echo "Interrupted - cleaning up."; cleanup; exit 130' INT TERM
trap cleanup EXIT

# --------------------------------------------------------------------------- #
# Lookups
# --------------------------------------------------------------------------- #
# dns_lookup NODE [NAMESERVER]  -> prints "IP PORT" (either may be "-")
dns_lookup() {
    local n="$1" ns="${2:-}" ip="" port="" out
    if have dig; then
        local at=(); [[ -n "$ns" ]] && at=("@$ns")
        port=$(dig +short +time=3 +tries=2 "${at[@]}" SRV "_iax._udp.$n.nodes.allstarlink.org" 2>/dev/null \
               | awk 'NF>=4 {print $3; exit}')
        ip=$(dig +short +time=3 +tries=2 "${at[@]}" A "$n.nodes.allstarlink.org" 2>/dev/null \
             | grep -E '^([0-9]{1,3}\.){3}[0-9]{1,3}$' | head -1)
    elif have asl-node-lookup; then
        local nsarg=(); [[ -n "$ns" ]] && nsarg=(--ns "$ns")
        out=$(timeout 20 asl-node-lookup "${nsarg[@]}" "$n" 2>&1)
        port=$(awk '/^SRV/ {getline; print $3; exit}' <<<"$out")
        ip=$(awk '/^A \(/ {getline; print $1; exit}' <<<"$out")
    fi
    is_ipv4 "${ip:-x}" || ip="-"
    [[ "${port:-}" =~ ^[0-9]+$ ]] || port="-"
    echo "$ip $port"
}

# rpt_lookup NODE -> prints "IP PORT" from app_rpt (what a link will really use)
rpt_lookup() {
    local out m
    out=$(ast "rpt lookup $1")
    printf '\n--- asterisk -rx "rpt lookup %s"\n%s\n' "$1" "$out" >>"$FULL"
    m=$(grep -oE '@([0-9]{1,3}\.){3}[0-9]{1,3}:[0-9]+' <<<"$out" | head -1)
    if [[ -n "$m" ]]; then
        m=${m#@}; echo "${m%%:*} ${m##*:}"
    else
        echo "- -"
    fi
}

# ext_lookup NODE -> prints "IP PORT" from the rpt_extnodes file, if present
ext_lookup() {
    local f line m
    for f in /var/lib/asterisk/rpt_extnodes /tmp/rpt_extnodes; do
        [[ -r "$f" ]] || continue
        line=$(grep -E "^$1=" "$f" | head -1)
        if [[ -n "$line" ]]; then
            log "rpt_extnodes ($f): $line"
            m=$(grep -oE '@([0-9]{1,3}\.){3}[0-9]{1,3}:[0-9]+' <<<"$line" | head -1)
            m=${m#@}
            [[ -n "$m" ]] && { echo "${m%%:*} ${m##*:}"; return; }
        fi
    done
    echo "- -"
}

# --------------------------------------------------------------------------- #
# IAX2 POKE probe: sends a POKE (with CALLTOKEN support) to IP:PORT and waits
# for any IAX reply. Any reply = that node's IAX port is reachable from here.
# --------------------------------------------------------------------------- #
iax_probe() {
    if ! have python3; then echo "SKIPPED (python3 missing)"; return; fi
    python3 -I - "$1" "$2" <<'PY'
import socket, struct, sys, time, random
ip, port = sys.argv[1], int(sys.argv[2])
POKE, PONG, ACK, CALLTOKEN = 0x1E, 0x03, 0x04, 0x28
IE_CALLTOKEN = 0x36

def frame(token=b""):
    scall = random.randint(1, 0x7FFF)
    hdr = struct.pack("!HHIBBBB", 0x8000 | scall, 0, 0, 0, 0, 6, POKE)
    return hdr + bytes([IE_CALLTOKEN, len(token)]) + token

def ies(data):
    out, i = {}, 12
    while i + 2 <= len(data):
        ie, ln = data[i], data[i + 1]
        out[ie] = data[i + 2:i + 2 + ln]
        i += 2 + ln
    return out

s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.settimeout(2.5)
token, got_reply, last_sub = b"", False, None
for attempt in range(4):
    t0 = time.monotonic()
    try:
        s.sendto(frame(token), (ip, port))
        while True:
            data, _ = s.recvfrom(4096)
            if len(data) < 12 or not (data[0] & 0x80) or data[10] != 6:
                continue
            got_reply, last_sub = True, data[11]
            ms = (time.monotonic() - t0) * 1000
            if last_sub == PONG:
                print(f"PONG {ms:.0f}ms")
                sys.exit(0)
            if last_sub == ACK:
                continue
            if last_sub == CALLTOKEN and not token:
                token = ies(data).get(IE_CALLTOKEN, b"")
                break          # resend POKE with the token
            print(f"REPLY subclass=0x{last_sub:02x} {ms:.0f}ms")
            sys.exit(0)
    except socket.timeout:
        continue
    except OSError as e:
        print(f"ERROR {e}")
        sys.exit(2)
if got_reply:
    print(f"REPLY (no PONG, last subclass=0x{last_sub:02x})")
    sys.exit(0)
print("NOREPLY")
sys.exit(1)
PY
}

# --------------------------------------------------------------------------- #
# Start
# --------------------------------------------------------------------------- #
if [[ $EUID -ne 0 ]]; then
    echo "Please run as root:  sudo $0"
    exit 1
fi
mkdir -p "$OUTDIR" || { echo "Cannot create $OUTDIR"; exit 1; }
: >"$FULL"

echo "AllStarLink connection diagnostics v$VERSION"
echo "Output folder: $OUTDIR"
log "asl-diag v$VERSION started $(date '+%Y-%m-%d %H:%M:%S %Z') on $(hostname)"

if pgrep -x asterisk >/dev/null 2>&1 && ast "core show version" | grep -qi asterisk; then
    ASTOK=1
fi

# ---- Local node -------------------------------------------------------------
mapfile -t LOCALS < <(grep -oE '^\[[0-9]+\]' "$AST_ETC/rpt.conf" 2>/dev/null | tr -d '[]' | sort -un)
DEFAULT_LOCAL="${LOCALS[0]:-}"
if (( ${#LOCALS[@]} > 1 )); then
    echo "Nodes found in rpt.conf: ${LOCALS[*]}"
fi
while :; do
    read -rp "Your local node number${DEFAULT_LOCAL:+ [$DEFAULT_LOCAL]}: " LOCAL
    LOCAL="${LOCAL:-$DEFAULT_LOCAL}"
    [[ "$LOCAL" =~ ^[0-9]+$ ]] && break
    echo "  Please enter a node number."
done

# ---- Target nodes -----------------------------------------------------------
while :; do
    read -rp "Node number(s) to test, separated by spaces or commas: " RAW
    RAW="${RAW//,/ }"
    read -ra CAND <<<"$RAW"
    TARGETS=()
    for n in "${CAND[@]}"; do
        if [[ ! "$n" =~ ^[0-9]+$ ]]; then echo "  Skipping '$n' (not a number)"; continue; fi
        [[ "$n" == "$LOCAL" ]] && { echo "  Skipping $n (that's your node)"; continue; }
        [[ " ${TARGETS[*]} " == *" $n "* ]] || TARGETS+=("$n")
    done
    (( ${#TARGETS[@]} )) && break
    echo "  Enter at least one node number."
done

echo
echo "Local node: $LOCAL    Testing: ${TARGETS[*]}"
echo "Note: each target gets a real monitor-only link attempt, then a disconnect."
log "Local node: $LOCAL"
log "Targets: ${TARGETS[*]}"

# --------------------------------------------------------------------------- #
# 1. System
# --------------------------------------------------------------------------- #
section "1. System"
run "OS release"       cat /etc/os-release
run "Kernel"           uname -a
run "Uptime"           uptime
run "ASL / Asterisk packages" bash -c "dpkg -l | grep -Ei 'asl3|allmon|asterisk|app-rpt' || true"
run "Upgradable ASL packages (from last apt update)" bash -c "apt list --upgradable 2>/dev/null | grep -Ei 'asl3|allmon|asterisk' || echo none"

if (( ASTOK )); then
    result PASS "Asterisk is running ($(ast 'core show version' | head -1 | cut -c1-60))"
    runast "rpt show version" >/dev/null
else
    result FAIL "Asterisk is not running or the CLI is not responding - node checks and link tests skipped"
    hint "Start Asterisk (systemctl restart asterisk) and check: journalctl -u asterisk -n 100"
fi

if have timedatectl; then
    run "Time sync" timedatectl
    if [[ "$(timedatectl show -p NTPSynchronized --value 2>/dev/null)" == "yes" ]]; then
        result PASS "System clock is NTP-synchronized"
    else
        result WARN "System clock is not NTP-synchronized (HTTPS registration can fail with a wrong clock)"
        hint "Enable time sync: timedatectl set-ntp true"
    fi
fi

# --------------------------------------------------------------------------- #
# 2. Node configuration
# --------------------------------------------------------------------------- #
section "2. Node configuration"
if [[ -r "$AST_ETC/iax.conf" ]]; then
    bp=$(grep -E '^[[:space:]]*bindport[[:space:]]*=' "$AST_ETC/iax.conf" | head -1 | sed -E 's/.*=[[:space:]]*([0-9]+).*/\1/')
    [[ "$bp" =~ ^[0-9]+$ ]] && BINDPORT="$bp"
    run "iax.conf (non-secret general settings)" \
        grep -nE '^[[:space:]]*(bindport|bindaddr|requirecalltoken|calltokenoptional|externip|iaxcompat|jitterbuffer)[[:space:]]*=' "$AST_ETC/iax.conf"
    result PASS "IAX bindport is $BINDPORT"
else
    result WARN "Cannot read $AST_ETC/iax.conf - assuming bindport 4569"
fi

if [[ -r "$AST_ETC/rpt.conf" ]]; then
    {
        printf '\n--- rpt.conf [%s] stanza\n' "$LOCAL"
        awk -v n="$LOCAL" '
            $0 ~ "^\\[" n "\\]" {p=1; print; next}
            /^\[/ && p {exit}
            p && !/^[[:space:]]*;/ && NF {print}' "$AST_ETC/rpt.conf"
        printf '\n--- rpt.conf lookup / nodes settings\n'
        grep -nE '^[[:space:]]*(node_lookup_method|max_dns_node_length|extnodefile|extnodes)[[:space:]]*=' "$AST_ETC/rpt.conf"
    } >>"$FULL" 2>&1
    if ! grep -qE "^\[$LOCAL\]" "$AST_ETC/rpt.conf"; then
        result FAIL "Node $LOCAL has no [$LOCAL] stanza in rpt.conf"
    fi
    lm=$(grep -E '^[[:space:]]*node_lookup_method[[:space:]]*=' "$AST_ETC/rpt.conf" | head -1 | sed -E 's/.*=[[:space:]]*([a-z]+).*/\1/')
    say "  node_lookup_method = ${lm:-not set (default: both)}"
fi

REGCONF="$AST_ETC/rpt_http_registrations.conf"
if [[ -r "$REGCONF" ]]; then
    { printf '\n--- %s (passwords masked)\n' "$REGCONF"; grep -vE '^[[:space:]]*;' "$REGCONF" | grep -v '^[[:space:]]*$' | redact; } >>"$FULL"
    if grep -vE '^[[:space:]]*;' "$REGCONF" | grep -qE "register[[:space:]]*=>[[:space:]]*$LOCAL:"; then
        result PASS "HTTP registration line found for node $LOCAL"
    elif grep -vE '^[[:space:]]*;' "$AST_ETC/iax.conf" 2>/dev/null | grep -qE "register[[:space:]]*=>[[:space:]]*$LOCAL:"; then
        result WARN "Node $LOCAL uses old IAX registration (iax.conf), not HTTP registration"
        hint "ASL3 recommends HTTP registration (rpt_http_registrations.conf) instead of iax.conf register lines"
    else
        result FAIL "No registration line found for node $LOCAL"
        hint "Add your node to $REGCONF (asl-menu can do this) and restart Asterisk"
    fi
else
    result WARN "Cannot read $REGCONF"
fi

# --------------------------------------------------------------------------- #
# 3. Network
# --------------------------------------------------------------------------- #
section "3. Network"
run "Interfaces"       ip -br addr
run "IPv4 addresses"   ip -4 addr
run "Routes"           ip route
run "resolv.conf"      cat /etc/resolv.conf
have resolvectl && run "resolvectl" resolvectl status

LANIP=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}')
GW=$(ip -4 route show default 2>/dev/null | awk '{print $3; exit}')
say "  LAN IP: ${LANIP:-unknown}   Gateway: ${GW:-unknown}"

if [[ -n "$LANIP" ]]; then
    if ip -4 addr | grep -F " $LANIP/" | grep -q dynamic; then
        result WARN "LAN IP $LANIP comes from DHCP"
        hint "Reserve $LANIP for this node in your router's DHCP settings, or the UDP $BINDPORT forward can end up pointing at the wrong device"
    else
        result PASS "LAN IP $LANIP is static"
    fi
fi

for url in https://conntest-west2.allstarlink.org/ip https://api.ipify.org https://ifconfig.me/ip; do
    if have curl; then
        cand=$(curl -4 -s --max-time 6 "$url" 2>/dev/null | tr -d '[:space:]')
    elif have wget; then
        cand=$(wget -4 -qO- --timeout=6 "$url" 2>/dev/null | tr -d '[:space:]')
    else
        cand=""
    fi
    log "Public IP from $url: ${cand:-<no answer>}"
    if is_ipv4 "${cand:-x}"; then PUBIP="$cand"; break; fi
done
if [[ -n "$PUBIP" ]]; then
    result PASS "Public IPv4 is $PUBIP"
else
    result WARN "Could not determine public IP (no internet, or curl/wget missing)"
fi

# CGNAT / double NAT
TRACE=""
if have traceroute; then
    TRACE=$(timeout 40 traceroute -n -q 1 -w 2 -m 6 1.1.1.1 2>&1)
elif have tracepath; then
    TRACE=$(timeout 40 tracepath -n -m 6 1.1.1.1 2>&1)
fi
if [[ -n "$TRACE" ]]; then
    printf '\n--- first hops toward 1.1.1.1\n%s\n' "$TRACE" >>"$FULL"
    mapfile -t HOPS < <(grep -oE '([0-9]{1,3}\.){3}[0-9]{1,3}' <<<"$TRACE" | grep -vE '^(1\.1\.1\.1|0\.0\.0\.0)$' | grep -vF "$LANIP" | awk '!s[$0]++')
    cg=0; priv=0
    for h in "${HOPS[@]}"; do
        is_cgnat "$h" && cg=1
        is_rfc1918 "$h" && priv=$((priv+1))
    done
    if (( cg )); then
        result WARN "A hop in 100.64.0.0/10 was seen - your ISP is probably using CGNAT"
        hint "CGNAT means port forwarding can't work: ask your ISP for a public IPv4 address, or host the node somewhere with one"
    elif (( priv > 1 )); then
        result WARN "More than one private hop before the internet ($priv) - possible double NAT"
        hint "Check for two routers in a row (for example, an ISP modem/router plus your own router). Bridge one, or forward UDP $BINDPORT on both"
    else
        result PASS "No CGNAT or double-NAT pattern in the first hops"
    fi
else
    say "  (traceroute/tracepath not installed - CGNAT check skipped)"
fi

# --------------------------------------------------------------------------- #
# 4. Asterisk / IAX listener and registration
# --------------------------------------------------------------------------- #
section "4. Asterisk IAX and registration"
run "UDP listeners" ss -ulnp
if ss -ulnp 2>/dev/null | grep -qE "[:.]${BINDPORT}[[:space:]]"; then
    result PASS "Something is listening on UDP $BINDPORT"
else
    result FAIL "Nothing is listening on UDP $BINDPORT"
    hint "Check bindport/bindaddr in iax.conf and that Asterisk loaded chan_iax2 (module show like iax2)"
fi

if (( ASTOK )); then
    REG=$(runast "rpt show registrations")
    runast "iax2 show registry"  >/dev/null
    runast "iax2 show peers"     >/dev/null
    runast "iax2 show channels"  >/dev/null
    runast "rpt lstats $LOCAL"   >/dev/null
    runast "rpt nodes $LOCAL"    >/dev/null

    if grep -qiE 'not registered|unregistered|rejected|failed|timeout' <<<"$REG"; then
        result FAIL "rpt show registrations reports a problem (see full.log)"
        hint "Check the node password in $REGCONF against your AllStarLink Portal"
    elif grep -qi 'registered' <<<"$REG"; then
        result PASS "HTTP registration state: Registered"
    else
        result WARN "No HTTP registration shown by 'rpt show registrations'"
    fi

    if [[ -n "$PUBIP" ]]; then
        perceived=$(grep -oE '([0-9]{1,3}\.){3}[0-9]{1,3}:[0-9]+' <<<"$REG" | grep -E "^${PUBIP//./\\.}:" | head -1)
        if [[ -n "$perceived" ]]; then
            pport=${perceived##*:}
            if [[ "$pport" == "$BINDPORT" ]]; then
                result PASS "Registration server sees you at $perceived (matches public IP and bindport)"
            else
                result WARN "Registration server sees you at $perceived, but bindport is $BINDPORT - your router is rewriting the UDP source port"
                hint "Your router is remapping UDP $BINDPORT to port $pport. Add a static port forward for UDP $BINDPORT to $LANIP so the port stays the same"
            fi
        elif [[ -n "$REG" ]]; then
            result WARN "Public IP $PUBIP does not appear in the registration output - registration may be using a different IP"
            hint "A different IP for HTTP and IAX traffic usually means CGNAT, a VPN, or multi-WAN load balancing"
        fi
    fi
fi

# --------------------------------------------------------------------------- #
# 5. Host firewall
# --------------------------------------------------------------------------- #
section "5. Host firewall"
fw_seen=0; fw_block=0
if have ufw; then
    run "ufw status" ufw status verbose
    if ufw status 2>/dev/null | grep -q "Status: active"; then
        fw_seen=1
        ufw status 2>/dev/null | grep -qE "(^|[^0-9])$BINDPORT(/udp)?([^0-9]|$)" || fw_block=1
    fi
fi
if systemctl is-active --quiet firewalld 2>/dev/null; then
    fw_seen=1
    run "firewalld" firewall-cmd --list-all
    firewall-cmd --list-all 2>/dev/null | grep -qE "$BINDPORT/udp|iax" || fw_block=1
fi
if have nft; then
    NFT=$(nft list ruleset 2>&1)
    printf '\n--- nft list ruleset\n%s\n' "$NFT" >>"$FULL"
    if grep -qE 'hook input.*policy drop' <<<"$NFT"; then
        fw_seen=1
        grep -q "$BINDPORT" <<<"$NFT" || fw_block=1
    fi
fi
if have iptables; then
    run "iptables -S" iptables -S
    if iptables -S 2>/dev/null | grep -q '^-P INPUT DROP'; then
        fw_seen=1
        iptables -S 2>/dev/null | grep -q "$BINDPORT" || fw_block=1
    fi
fi
if (( fw_block )); then
    result WARN "A host firewall is active and no rule for UDP $BINDPORT was found"
    hint "Allow UDP $BINDPORT inbound on this machine (ufw allow $BINDPORT/udp, or firewall-cmd --permanent --add-port=$BINDPORT/udp && firewall-cmd --reload)"
elif (( fw_seen )); then
    result PASS "Host firewall is active and mentions UDP $BINDPORT"
else
    result PASS "No blocking host firewall detected"
fi

# --------------------------------------------------------------------------- #
# 6. Your node in the AllStarLink directory
# --------------------------------------------------------------------------- #
section "6. Directory records for your node ($LOCAL)"
have asl-node-lookup && run "asl-node-lookup $LOCAL" asl-node-lookup "$LOCAL"
read -r L_IP L_PORT <<<"$(dns_lookup "$LOCAL")"
read -r LG_IP LG_PORT <<<"$(dns_lookup "$LOCAL" 8.8.8.8)"
say "  System DNS: $L_IP:$L_PORT    8.8.8.8: $LG_IP:$LG_PORT"

if [[ "$L_IP" == "-" && "$LG_IP" != "-" ]]; then
    result WARN "Your system DNS can't resolve AllStarLink node records, but 8.8.8.8 can"
    hint "Your resolver (often the router) mishandles node lookups. Point this machine at 1.1.1.1/8.8.8.8, or set node_lookup_method = file in rpt.conf as a test"
elif [[ "$LG_IP" == "-" ]]; then
    result FAIL "Node $LOCAL is not in AllStarLink DNS - other nodes can't find you"
    hint "Your node isn't published: check registration (section 4) and the server settings in the AllStarLink Portal"
else
    if [[ -n "$PUBIP" && "$LG_IP" != "$PUBIP" ]]; then
        result FAIL "DNS says node $LOCAL is at $LG_IP but your public IP is $PUBIP"
        hint "Other nodes are dialing an old or wrong IP for you. If your IP just changed, wait about 10 minutes after re-registering; otherwise check for CGNAT or a VPN"
    elif [[ -n "$PUBIP" ]]; then
        result PASS "DNS IP for node $LOCAL matches your public IP"
    fi
    if [[ "$LG_PORT" != "-" && "$LG_PORT" != "$BINDPORT" ]]; then
        result FAIL "DNS says your IAX port is $LG_PORT but bindport is $BINDPORT"
        hint "Make the IAX port in the AllStarLink Portal server settings match bindport ($BINDPORT) and your router forward"
    elif [[ "$LG_PORT" == "$BINDPORT" ]]; then
        result PASS "DNS IAX port for node $LOCAL matches bindport ($BINDPORT)"
    fi
    if [[ "$L_IP" != "-" && "$L_IP" != "$LG_IP" ]]; then
        result WARN "System DNS ($L_IP) and 8.8.8.8 ($LG_IP) disagree about your node"
    fi
fi

# --------------------------------------------------------------------------- #
# 7. asl-node-auth-check
# --------------------------------------------------------------------------- #
section "7. asl-node-auth-check"
if have asl-node-auth-check; then
    say "  Running asl-node-auth-check (can take a minute)..."
    AUTH=$(timeout 180 asl-node-auth-check 2>&1)
    printf '%s\n' "$AUTH" >"$OUTDIR/asl-node-auth-check.txt"
    printf '\n--- asl-node-auth-check\n%s\n' "$AUTH" >>"$FULL"
    probs=$(grep -E '^[[:space:]]*(FAIL|ERROR|WARN|WARNING|BAD)[^:]*:' <<<"$AUTH")
    if [[ -n "$probs" ]]; then
        while IFS= read -r line; do
            line=$(sed -E 's/^[[:space:]]+//' <<<"$line")
            if [[ "$line" =~ ^(WARN|WARNING) ]]; then result WARN "auth-check: ${line#*: }"
            else result FAIL "auth-check: ${line#*: }"; fi
        done <<<"$probs"
    elif grep -qE '^[[:space:]]*OK:' <<<"$AUTH"; then
        result PASS "asl-node-auth-check reported no problems"
    else
        result WARN "asl-node-auth-check output not recognized (see asl-node-auth-check.txt)"
    fi
    if grep -qi 'incoming connections.*successful' <<<"$AUTH"; then
        INBOUND_OK="yes"
    elif grep -qi 'incoming' <<<"$AUTH"; then
        INBOUND_OK="no"
    fi
else
    say "  asl-node-auth-check is not installed - skipped"
    log "asl-node-auth-check not found"
    hint "asl-node-auth-check is a newer ASL3 tool that also tests whether other nodes can reach you; it may arrive with asl3 package updates"
fi
INBOUND_OK="${INBOUND_OK:-unknown}"

# --------------------------------------------------------------------------- #
# 8. Target nodes
# --------------------------------------------------------------------------- #
section "8. Target nodes"

MAINLOG=""
for f in /var/log/asterisk/messages.log /var/log/asterisk/messages; do
    [[ -f "$f" ]] && { MAINLOG="$f"; break; }
done
if (( ASTOK )); then
    if ast "logger add channel $DIAG_LOG_NAME notice,warning,error,verbose" | grep -qiE 'fail|error|no such|unknown'; then
        log "Could not add temporary Asterisk log channel"
    else
        LOGGER_ADDED=1
        log "Temporary Asterisk log channel: $DIAG_LOG"
    fi
fi

filesize() { [[ -f "$1" ]] && stat -c %s "$1" || echo 0; }

for T in "${TARGETS[@]}"; do
    echo
    say "--- Node $T"
    printf '\n\n======== Target node %s ========\n' "$T" >>"$FULL"
    have asl-node-lookup && run "asl-node-lookup $T" asl-node-lookup "$T"

    read -r D_IP D_PORT <<<"$(dns_lookup "$T")"
    read -r G_IP G_PORT <<<"$(dns_lookup "$T" 8.8.8.8)"
    if (( ASTOK )); then read -r R_IP R_PORT <<<"$(rpt_lookup "$T")"; else R_IP="-"; R_PORT="-"; fi
    read -r E_IP E_PORT <<<"$(ext_lookup "$T")"

    say "  Lookup  system DNS: $D_IP:$D_PORT | 8.8.8.8: $G_IP:$G_PORT | rpt lookup: $R_IP:$R_PORT | extnodes: $E_IP:$E_PORT"

    # Pick the address app_rpt will actually dial
    T_IP="$R_IP"; T_PORT="$R_PORT"
    [[ "$T_IP" == "-" ]] && { T_IP="$G_IP"; T_PORT="$G_PORT"; }
    [[ "$T_IP" == "-" ]] && { T_IP="$D_IP"; T_PORT="$D_PORT"; }
    [[ "$T_IP" == "-" ]] && { T_IP="$E_IP"; T_PORT="$E_PORT"; }
    [[ "$T_PORT" == "-" ]] && T_PORT=4569

    LOOKUP_NOTE=""
    if [[ "$T_IP" == "-" ]]; then
        result FAIL "Node $T: could not be resolved from any source"
        hint "Node $T can't be found. It may be unregistered or offline, or the number may be wrong"
        TARGET_BLOCKS+="Node $T
  Lookups:   none of the sources returned an address
  Verdict:   Node $T is not registered or not published. Ask its owner to check registration.

"
        continue
    fi
    if [[ "$G_IP" != "-" && "$R_IP" != "-" && "$G_IP" != "$R_IP" ]]; then
        LOOKUP_NOTE="rpt lookup ($R_IP) differs from DNS ($G_IP): your node may be using a stale extnodes entry"
        result WARN "Node $T: $LOOKUP_NOTE"
    elif [[ "$D_IP" != "-" && "$G_IP" != "-" && "$D_IP" != "$G_IP" ]]; then
        LOOKUP_NOTE="system DNS ($D_IP) and 8.8.8.8 ($G_IP) disagree"
        result WARN "Node $T: $LOOKUP_NOTE"
    elif [[ "$D_IP" == "-" && "$G_IP" != "-" ]]; then
        LOOKUP_NOTE="system DNS failed but 8.8.8.8 worked"
        result WARN "Node $T: $LOOKUP_NOTE"
    elif [[ "$D_IP" == "-" && "$G_IP" == "-" ]]; then
        LOOKUP_NOTE="not found in AllStarLink DNS; only rpt lookup/extnodes had an address ($T_IP), which may be old"
        result WARN "Node $T: $LOOKUP_NOTE"
    else
        result PASS "Node $T: lookups agree on $T_IP:$T_PORT"
    fi

    # IAX probe
    PROBE=$(iax_probe "$T_IP" "$T_PORT")
    log "IAX POKE $T_IP:$T_PORT -> $PROBE"
    case "$PROBE" in
        PONG*|REPLY*) result PASS "Node $T: IAX port $T_IP:$T_PORT answered ($PROBE)"; PROBE_OK=1 ;;
        NOREPLY*)     result FAIL "Node $T: no IAX reply from $T_IP:$T_PORT"; PROBE_OK=0 ;;
        *)            result WARN "Node $T: IAX probe $PROBE"; PROBE_OK=2 ;;
    esac

    # Ping (informational only - many routers drop ICMP)
    PING=$(ping -c 3 -W 2 "$T_IP" 2>&1)
    printf '\n--- ping %s\n%s\n' "$T_IP" "$PING" >>"$FULL"
    PINGSUM=$(grep -oE '[0-9]+% packet loss' <<<"$PING")
    PINGRTT=$(grep -oE '= [0-9.]+/[0-9.]+' <<<"$PING" | cut -d/ -f2)
    say "  Ping: ${PINGSUM:-no result}${PINGRTT:+, avg ${PINGRTT}ms} (informational)"

    # Real link attempt
    LINK="not run"; SENT="-"; RECV="-"; LOGHITS=""
    if (( ASTOK )); then
        PRE=$(ast "rpt lstats $LOCAL")
        if has_node "$T" <<<"$PRE"; then
            LINK="SKIPPED (already linked to $T - left alone)"
        else
            PCAP="$OUTDIR/link-$T.pcap"
            if have tcpdump; then
                tcpdump -n -i any -U -w "$PCAP" "udp and host $T_IP" >/dev/null 2>&1 &
                TCPDUMP_PID=$!
                sleep 1
            fi
            D_OFF=$(filesize "$DIAG_LOG"); M_OFF=$(filesize "$MAINLOG")

            say "  Linking $LOCAL -> $T (monitor only)..."
            CURRENT_LINK="$T"
            ast "rpt cmd $LOCAL ilink 2 $T" >>"$FULL"
            LINK="FAILED (not established within 30s)"
            waited=0
            while (( waited < 30 )); do
                sleep 2; waited=$((waited+2))
                LS=$(ast "rpt lstats $LOCAL")
                if grep -E "(^|[^0-9])$T([^0-9]|$)" <<<"$LS" | grep -qi established; then
                    LINK="ESTABLISHED after ${waited}s"
                    break
                fi
            done
            printf '\n--- rpt lstats %s during link test\n%s\n' "$LOCAL" "$LS" >>"$FULL"
            [[ "$LINK" == ESTABLISHED* ]] && sleep 5      # hold the link briefly
            ast "rpt cmd $LOCAL ilink 1 $T" >>"$FULL"
            CURRENT_LINK=""
            sleep 3

            if [[ -n "$TCPDUMP_PID" ]]; then
                kill -INT "$TCPDUMP_PID" 2>/dev/null; wait "$TCPDUMP_PID" 2>/dev/null
                TCPDUMP_PID=""
                SENT=$(tcpdump -n -r "$PCAP" "dst host $T_IP" 2>/dev/null | wc -l)
                RECV=$(tcpdump -n -r "$PCAP" "src host $T_IP" 2>/dev/null | wc -l)
                tcpdump -n -r "$PCAP" 2>/dev/null | head -60 >"$OUTDIR/link-$T-packets.txt"
            fi

            SLICE="$OUTDIR/link-$T-asterisk.log"
            : >"$SLICE"
            [[ -f "$DIAG_LOG" ]] && tail -c +"$((D_OFF+1))" "$DIAG_LOG" >>"$SLICE"
            [[ -n "$MAINLOG" ]] && { echo "--- $MAINLOG"; tail -c +"$((M_OFF+1))" "$MAINLOG"; } >>"$SLICE"
            printf '\n--- Asterisk log during link test to %s\n' "$T" >>"$FULL"
            cat "$SLICE" >>"$FULL"
            LOGHITS=$(grep -iE 'auto-congest|hungup|reject|call accepted|connection failed|timed out|no response|unreachable|calltoken|denied' "$SLICE" \
                      | sed -E 's/^\[[^]]*\][[:space:]]*//' | awk '!s[$0]++' | head -6)
        fi
    fi

    case "$LINK" in
        ESTABLISHED*) result PASS "Node $T: link $LINK" ;;
        FAILED*)      result FAIL "Node $T: link $LINK" ;;
        *)            result WARN "Node $T: link test $LINK" ;;
    esac
    say "  Packets during link test: sent $SENT, received $RECV"

    # Verdict
    if [[ "$LINK" == ESTABLISHED* ]]; then
        VERDICT="Linking to $T works right now. If it fails later, run this again at that moment and compare the reports."
        [[ "$INBOUND_OK" == "no" ]] && VERDICT+=" Your own inbound IAX test failed, so $T connecting to you may still fail."
    elif [[ "$LINK" == FAILED* && "$PROBE_OK" == 0 && ( "$RECV" == "0" || "$RECV" == "-" ) ]]; then
        VERDICT="Nothing came back from $T_IP:$T_PORT. The problem is most likely on $T's end: UDP $T_PORT isn't forwarded or allowed, they're behind CGNAT, the node is down, or the directory IP for $T is stale."
        hint "Ask $T's owner to run this script (or asl-node-auth-check) and to check their UDP $T_PORT forward"
    elif [[ "$LINK" == FAILED* ]] && grep -qiE 'hungup|reject|denied' <<<"$LOGHITS"; then
        VERDICT="$T's node answered but hung up or rejected the call. Check that both nodes are registered and that the directory shows each node's current IP (stale records cause auth failures). Also check $T's connection permissions."
        hint "For $T: compare 'rpt lookup $LOCAL' on their node with your public IP ($PUBIP)"
    elif [[ "$LINK" == FAILED* && "$PROBE_OK" == 1 ]]; then
        VERDICT="$T's IAX port answers but the link didn't come up. See link-$T-asterisk.log and link-$T-packets.txt for details."
    elif [[ "$LINK" == FAILED* ]]; then
        VERDICT="The link failed. See link-$T-asterisk.log and link-$T-packets.txt for details."
    else
        VERDICT="Link test not run; see the lookup and probe results above."
    fi

    TARGET_BLOCKS+="Node $T
  Lookups:   system DNS $D_IP:$D_PORT | 8.8.8.8 $G_IP:$G_PORT | rpt lookup $R_IP:$R_PORT | extnodes $E_IP:$E_PORT
  Dialed:    $T_IP:$T_PORT${LOOKUP_NOTE:+
  Note:      $LOOKUP_NOTE}
  IAX probe: $PROBE
  Ping:      ${PINGSUM:-no result}${PINGRTT:+, avg ${PINGRTT}ms} (many routers drop ping; informational)
  Link test: $LINK
  Packets:   sent $SENT, received $RECV
"
    if [[ -n "$LOGHITS" ]]; then
        TARGET_BLOCKS+="  Log lines:
$(sed 's/^/    /' <<<"$LOGHITS")
"
    fi
    TARGET_BLOCKS+="  Verdict:   $VERDICT

"
    sleep 2
done

cleanup

# --------------------------------------------------------------------------- #
# Report
# --------------------------------------------------------------------------- #
{
    echo "==============================================================================="
    echo " AllStarLink Connection Diagnostics Report"
    echo "==============================================================================="
    echo " Generated:   $(date '+%Y-%m-%d %H:%M:%S %Z')   (asl-diag v$VERSION)"
    echo " Host:        $(hostname)"
    echo " Local node:  $LOCAL"
    echo " Targets:     ${TARGETS[*]}"
    echo " Public IP:   ${PUBIP:-unknown}    LAN IP: ${LANIP:-unknown}    IAX bindport: $BINDPORT"
    echo " Inbound IAX (from asl-node-auth-check): $INBOUND_OK"
    echo
    echo "-------------------------------------------------------------------------------"
    echo " SUMMARY: $PASS pass, $WARN warning, $FAIL fail"
    echo "-------------------------------------------------------------------------------"
    printf '  %s\n' "${SUMMARY[@]}"
    echo
    echo "-------------------------------------------------------------------------------"
    echo " TARGET NODES"
    echo "-------------------------------------------------------------------------------"
    printf '%s' "$TARGET_BLOCKS"
    echo "-------------------------------------------------------------------------------"
    echo " THINGS TO CHECK"
    echo "-------------------------------------------------------------------------------"
    if (( ${#HINTS[@]} )); then
        printf '%s\n' "${HINTS[@]}" | awk '!s[$0]++ {print "  - " $0}'
    else
        echo "  Nothing flagged."
    fi
    echo
    echo " Files in $OUTDIR:"
    echo "   report.txt                 this report"
    echo "   full.log                   every command and its output"
    echo "   link-<node>-asterisk.log   Asterisk log during each link test"
    echo "   link-<node>-packets.txt    first packets captured during each link test"
    echo "   link-<node>.pcap           full capture (open in Wireshark)"
    echo "   asl-node-auth-check.txt    output of asl-node-auth-check, if it ran"
} >"$REPORT"

echo
cat "$REPORT"
echo
echo "Report: $REPORT"
echo "Full log: $FULL"
