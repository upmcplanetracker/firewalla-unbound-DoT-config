#!/bin/bash
#
# Tests for unbound_custom.conf and check_unbound_conf.sh against a real
# Unbound, in a fake /home/pi/.firewalla tree (stock conf from Firewalla's
# Unbound 1.26.1). Needs: unbound, and the root trust anchor from
# dns-root-data (/usr/share/dns/root.key). No root needed.
#
#   tests/run_tests.sh

set -uo pipefail

REPO_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
CHECK="$REPO_DIR/check_unbound_conf.sh"
PASS=0
FAIL=0
T=""

pass() { PASS=$((PASS + 1)); echo "  ok   - $1"; }
fail() { FAIL=$((FAIL + 1)); echo "  FAIL - $1"; }
check() {
    local desc="$1"; shift
    if "$@"; then pass "$desc"; else fail "$desc"; fi
}

cleanup() {
    [[ -n "$T" ]] && pkill -f "$T/" 2>/dev/null
    [[ -n "$T" && -z "${KEEP:-}" ]] && rm -rf "$T"
}

if ! command -v unbound > /dev/null || [[ ! -f /usr/share/dns/root.key ]]; then
    echo "skipped: needs unbound and /usr/share/dns/root.key"
    exit 0
fi

T=$(mktemp -d)
trap cleanup EXIT
FW="$T/home/pi/.firewalla"
LOCAL="$FW/config/unbound_local"
RUN="$FW/run/unbound"
mkdir -p "$LOCAL" "$RUN"
cp /usr/share/dns/root.key "$RUN/root.key"
touch "$RUN/root.hints"

cat > "$RUN/unbound.conf" << EOF
server:
    username: ""
    chroot: ""
    directory: "$RUN"
    pidfile: "$RUN/unbound.pid"
    do-daemonize: no
    verbosity: 0
    interface: 127.0.0.1
    access-control: 127.0.0.1/32 allow
    port: 8953
    do-ip4: yes
    do-ip6: yes
    prefer-ip4: yes
    prefer-ip6: no
    serve-expired: yes
    msg-cache-size: 4m
    rrset-cache-size: 8m
    num-threads: 1
    harden-glue: yes
    auto-trust-anchor-file: "$RUN/root.key"
    harden-dnssec-stripped: yes
    use-caps-for-id: no
    edns-buffer-size: 1232
    prefetch: yes
    prefetch-key: yes

remote-control:
    control-enable: yes
    control-interface: 127.0.0.1
    control-port: 9053
    control-use-cert: no

include: $LOCAL/*
EOF

# no_test_unbound - true if no test Unbound of this tree is running.
# ("[u]nbound" so the pattern does not match pgrep's own command line.)
no_test_unbound() {
    ! pgrep -f "[u]nbound -d -c $T/check_unbound_conf" > /dev/null
}

# run_check ARGS... - run the script against the fake tree; sets RC/OUT.
run_check() {
    OUT=$(env FW_HOME="$FW" UNBOUND_BIN="$(command -v unbound)" CHECK_TIMEOUT=60 \
        TMPDIR="$T" bash "$CHECK" "$@" 2>&1)
    RC=$?
}

echo "# unbound_custom.conf + check_unbound_conf.sh"
cp "$REPO_DIR/unbound_custom.conf" "$LOCAL/unbound_custom.conf"
key_before=$(cksum < "$RUN/root.key")

run_check
check "repo config loads on stock Firewalla conf" [ "$RC" -eq 0 ]
check "trust anchor of the live resolver untouched" [ "$(cksum < "$RUN/root.key")" == "$key_before" ]
check "no test Unbound left running" no_test_unbound
check "work dir removed" [ -z "$(find "$T" -maxdepth 1 -name 'check_unbound_conf.*')" ]

# A list without its own server: line, sorting after unbound_custom.conf.
printf '    local-zone: "blocked.example." always_null\n' > "$LOCAL/zz_handmade.conf"
run_check
check "file without server: after unbound_custom.conf loads (trailing server:)" [ "$RC" -eq 0 ]
sed '$d' "$REPO_DIR/unbound_custom.conf" > "$T/no_trailing_server.conf"
run_check "$T/no_trailing_server.conf"
check "same file breaks the config without the trailing server: (why it is there)" [ "$RC" -eq 1 ]
rm -f "$LOCAL/zz_handmade.conf"

# A broken candidate is reported and never installed.
cp "$LOCAL/unbound_custom.conf" "$T/live_before"
sed 's/hide-version: yes/hide-versoin: yes/' "$REPO_DIR/unbound_custom.conf" > "$T/typo.conf"
run_check --install "$T/typo.conf"
check "typo: exit 1" [ "$RC" -eq 1 ]
check "typo: error names the line" grep -q "hide-versoin" <<< "$OUT"
check "typo: live file unchanged" cmp -s "$T/live_before" "$LOCAL/unbound_custom.conf"

# A good candidate is installed atomically, with a backup outside unbound_local/.
sed 's/verbosity: 1/verbosity: 2/' "$REPO_DIR/unbound_custom.conf" > "$T/new.conf"
run_check --install "$T/new.conf"
check "install: exit 0" [ "$RC" -eq 0 ]
check "install: new file in place" cmp -s "$T/new.conf" "$LOCAL/unbound_custom.conf"
check "install: previous version backed up outside unbound_local" cmp -s "$T/live_before" "$T/home/pi/unbound_custom.conf.bak"
check "install: no temp files left in unbound_local" [ -z "$(find "$LOCAL" -name '.*')" ]

# Restoring the backup swaps the two versions instead of losing one.
run_check --install "$T/home/pi/unbound_custom.conf.bak"
check "restore from .bak: previous version back in place" cmp -s "$T/live_before" "$LOCAL/unbound_custom.conf"
check "restore from .bak: replaced version now the backup" cmp -s "$T/new.conf" "$T/home/pi/unbound_custom.conf.bak"

# A candidate inside unbound_local/ is already being loaded.
cp "$T/new.conf" "$LOCAL/new_custom.conf"
run_check --install "$LOCAL/new_custom.conf"
check "candidate inside unbound_local: refused" [ "$RC" -eq 2 ]
rm -f "$LOCAL/new_custom.conf"

# Busy test port: reported as "could not test", not as a broken config.
unbound -d -c <(printf 'server:\n username: ""\n chroot: ""\n interface: 127.0.0.1\n port: 18954\n so-reuseport: no\n use-syslog: no\n pidfile: "%s/busy.pid"\n' "$T") > /dev/null 2>&1 &
busy=$!
sleep 1
OUT=$(env FW_HOME="$FW" UNBOUND_BIN="$(command -v unbound)" CHECK_TIMEOUT=60 TMPDIR="$T" \
    bash "$CHECK" 2>&1 < /dev/null); RC=$?
kill "$busy" 2>/dev/null; wait "$busy" 2>/dev/null
# Unbound uses SO_REUSEPORT by default, so the port may not count as busy.
check "busy port: never reported as a broken config" [ "$RC" -ne 1 ]

# Large lists: wait for the load to finish, and a dropped SSH session
# (SIGHUP) leaves no test Unbound behind.
{
    echo "server:"
    for i in $(seq 1 300000); do echo "    local-zone: \"big$i.example.\" always_null"; done
} > "$LOCAL/big.conf"
env FW_HOME="$FW" UNBOUND_BIN="$(command -v unbound)" TMPDIR="$T" bash "$CHECK" > "$T/hup.out" 2>&1 &
pid=$!
for _ in $(seq 1 50); do no_test_unbound || break; sleep 0.1; done
kill -HUP "$pid"; wait "$pid"
sleep 1
check "SIGHUP: no test Unbound left running" no_test_unbound
run_check
check "large list: waits for the load to finish" bash -c "[ $RC -eq 0 ] && grep -q 'loads' <<< '$OUT'"
rm -f "$LOCAL/big.conf"

echo
echo "passed: $PASS  failed: $FAIL"
(( FAIL == 0 ))
