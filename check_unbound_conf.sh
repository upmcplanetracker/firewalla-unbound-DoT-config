#!/bin/bash
#
# check_unbound_conf.sh - test Firewalla's Unbound configuration on a
# throwaway Unbound before it goes live, and optionally install a new
# unbound_custom.conf in one atomic step.
#
#   ./check_unbound_conf.sh                  test unbound_local/ as it is now
#   ./check_unbound_conf.sh FILE             test with FILE as unbound_custom.conf
#   ./check_unbound_conf.sh --install FILE   test, then put FILE in place
#
# The test Unbound reads Firewalla's stock unbound.conf and every file in
# unbound_local/ exactly like the real one, but on its own port, with its own
# pidfile and its own copy of the DNSSEC trust anchor, so the running
# resolver is never touched. It waits until Unbound has finished loading
# (large blocklists can take minutes), not a fixed number of seconds.
#
# Exit status: 0 = config loads (and FILE was installed with --install),
#              1 = config does not load (nothing changed),
#              2 = could not run the test (nothing changed).
#
# Needs only what Firewalla already has (bash, coreutils, sed, grep). Run it
# as pi; no sudo needed. https://github.com/upmcplanetracker/firewalla-unbound-DoT-config

set -euo pipefail

FW_HOME="${FW_HOME:-/home/pi/.firewalla}"
UNBOUND_LOCAL_DIR="${UNBOUND_LOCAL_DIR:-$FW_HOME/config/unbound_local}"
UNBOUND_CUSTOM_CONF="${UNBOUND_CUSTOM_CONF:-$UNBOUND_LOCAL_DIR/unbound_custom.conf}"
UNBOUND_RUN_DIR="${UNBOUND_RUN_DIR:-$FW_HOME/run/unbound}"
UNBOUND_BIN="${UNBOUND_BIN:-$UNBOUND_RUN_DIR/unbound}"
UNBOUND_CONF="${UNBOUND_CONF:-$UNBOUND_RUN_DIR/unbound.conf}"
# The previous unbound_custom.conf is kept here (outside unbound_local/,
# which Unbound loads completely) when --install replaces it.
BACKUP_FILE="${BACKUP_FILE:-$(dirname "$FW_HOME")/unbound_custom.conf.bak}"
# 18953 is used by firewalla-huge-blocklists' own config test.
TEST_PORT="${TEST_PORT:-18954}"
CHECK_TIMEOUT="${CHECK_TIMEOUT:-300}"

WORK_DIR=""
TEST_PID=""

# cleanup - EXIT trap: stop the test Unbound and remove its files. INT,
# TERM and HUP (SSH session dropped) all end up here, so no test Unbound is
# ever left running on TEST_PORT.
# shellcheck disable=SC2317  # invoked by the EXIT trap
cleanup() {
    if [[ -n "$TEST_PID" ]] && kill -0 "$TEST_PID" 2>/dev/null; then
        kill "$TEST_PID" 2>/dev/null || true
        wait "$TEST_PID" 2>/dev/null || true
    fi
    if [[ -n "$WORK_DIR" && -d "$WORK_DIR" ]]; then
        rm -rf "$WORK_DIR"
    fi
}

die() {
    echo "ERROR: $1" >&2
    exit "${2:-2}"
}

usage() {
    sed -n '3,20p' "$0" | sed 's/^# \{0,1\}//'
}

# build_test_conf CANDIDATE - write $WORK_DIR/unbound.conf: the stock conf
# with its include pointed at a copy of unbound_local/ in which CANDIDATE
# (if any) stands in for unbound_custom.conf.
build_test_conf() {
    local candidate="$1" proposed="$WORK_DIR/unbound_local" conf="$WORK_DIR/unbound.conf" f
    mkdir -p "$proposed"
    shopt -s nullglob
    # Unbound's "include: dir/*" skips dot files, so the copy does too.
    for f in "$UNBOUND_LOCAL_DIR"/*; do
        [[ -f "$f" ]] || continue
        [[ -n "$candidate" && "$f" == "$UNBOUND_CUSTOM_CONF" ]] && continue
        ln -s "$f" "$proposed/$(basename "$f")"
    done
    shopt -u nullglob
    if [[ -n "$candidate" ]]; then
        ln -s "$candidate" "$proposed/$(basename "$UNBOUND_CUSTOM_CONF")"
    fi

    # Own copy of the trust anchor: Unbound rewrites this file, and the
    # live resolver's copy must not be touched.
    if [[ -f "$UNBOUND_RUN_DIR/root.key" ]]; then
        cp "$UNBOUND_RUN_DIR/root.key" "$WORK_DIR/root.key"
    fi
    sed -E \
        -e "s|^([[:space:]]*include:[[:space:]]*\"?)$UNBOUND_LOCAL_DIR/?\*|\1$proposed/*|" \
        -e "s|^([[:space:]]*auto-trust-anchor-file:).*|\1 \"$WORK_DIR/root.key\"|" \
        "$UNBOUND_CONF" > "$conf"
    grep -qF "$proposed/*" "$conf" \
        || die "no 'include: $UNBOUND_LOCAL_DIR/*' line in $UNBOUND_CONF - has Firewalla changed its layout?"
    # Appended last so nothing in unbound_local/ can make the test clash
    # with the running resolver.
    cat >> "$conf" << EOF

server:
    port: $TEST_PORT
    pidfile: "$WORK_DIR/unbound.pid"
    use-syslog: no
    logfile: ""
remote-control:
    control-enable: no
EOF
}

# run_test - start the test Unbound and wait until it has loaded everything
# ("start of service") or exited with an error.
run_test() {
    local log="$WORK_DIR/output.log" elapsed=0 rc=0
    LD_LIBRARY_PATH="$UNBOUND_RUN_DIR${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" \
        "$UNBOUND_BIN" -d -c "$WORK_DIR/unbound.conf" > "$log" 2>&1 &
    TEST_PID=$!
    echo "Testing with a temporary Unbound on port $TEST_PORT (the running resolver is not touched)..."
    while (( elapsed < CHECK_TIMEOUT )); do
        if ! kill -0 "$TEST_PID" 2>/dev/null; then
            wait "$TEST_PID" || rc=$?
            TEST_PID=""
            echo "FAIL: the configuration does not load (unbound exited with $rc):"
            grep -viE '\] (info|debug|notice):' "$log" | tail -n 15 | sed 's/^/    /'
            if grep -qiE 'address already in use|can.t bind' "$log"; then
                echo "    Port $TEST_PORT is busy. Run again with TEST_PORT=<free port>."
                return 2
            fi
            return 1
        fi
        if grep -q 'start of service' "$log"; then
            echo "OK: the configuration loads (took ${elapsed}s)."
            return 0
        fi
        sleep 1
        elapsed=$((elapsed + 1))
        (( elapsed % 15 == 0 )) && echo "  still loading after ${elapsed}s (large blocklists take a while)..."
    done
    echo "UNKNOWN: Unbound was still loading after ${CHECK_TIMEOUT}s. Run again with CHECK_TIMEOUT=900."
    return 2
}

# install_candidate CANDIDATE - back up the current unbound_custom.conf and
# replace it with CANDIDATE through a hidden temp file + rename, so Unbound
# (which Firewalla can restart at any time) only ever sees the old or the
# complete new file.
install_candidate() {
    local candidate="$1" tmp
    # Work from a private copy: the candidate may be the backup file itself
    # (restoring ~/unbound_custom.conf.bak), which is overwritten below.
    cp "$candidate" "$WORK_DIR/candidate" || die "could not read $candidate - nothing changed"
    candidate="$WORK_DIR/candidate"
    if [[ -f "$UNBOUND_CUSTOM_CONF" ]]; then
        tmp="$(dirname "$BACKUP_FILE")/.$(basename "$BACKUP_FILE").tmp.$$"
        if ! { cp -p "$UNBOUND_CUSTOM_CONF" "$tmp" && mv -f "$tmp" "$BACKUP_FILE"; }; then
            rm -f "$tmp"
            die "could not back up $UNBOUND_CUSTOM_CONF to $BACKUP_FILE - nothing changed"
        fi
        echo "Previous version saved to $BACKUP_FILE"
    fi
    tmp="$UNBOUND_LOCAL_DIR/.$(basename "$UNBOUND_CUSTOM_CONF").tmp.$$"
    if ! { cp "$candidate" "$tmp" && chmod 0644 "$tmp" && mv -f "$tmp" "$UNBOUND_CUSTOM_CONF"; }; then
        rm -f "$tmp"
        die "could not write $UNBOUND_CUSTOM_CONF - nothing changed"
    fi
    sync 2>/dev/null || true
    echo "Installed $UNBOUND_CUSTOM_CONF"
    echo "Now restart Unbound: sudo systemctl restart unbound"
}

main() {
    local install=false candidate="" rc=0
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -h|--help) usage; exit 0 ;;
            --install) install=true; shift ;;
            -*) usage >&2; exit 2 ;;
            *) [[ -z "$candidate" ]] || { usage >&2; exit 2; }; candidate="$1"; shift ;;
        esac
    done
    if [[ "$install" == "true" && -z "$candidate" ]]; then
        die "--install needs the new file, e.g. --install ~/unbound_custom.conf.new"
    fi
    if [[ -n "$candidate" ]]; then
        [[ -f "$candidate" && -r "$candidate" ]] || die "$candidate is not a readable file"
        [[ -s "$candidate" ]] || die "$candidate is empty"
        candidate=$(readlink -f "$candidate")
        if [[ "$candidate" == "$(readlink -f "$UNBOUND_CUSTOM_CONF" 2>/dev/null || true)" ]]; then
            install=false
            candidate=""
        elif [[ "$(dirname "$candidate")" == "$(readlink -f "$UNBOUND_LOCAL_DIR")" \
                && "$(basename "$candidate")" != .* ]]; then
            die "$candidate is inside unbound_local/, so Unbound already loads it. Keep the new version outside (e.g. in /home/pi) and pass that."
        fi
    fi
    [[ -x "$UNBOUND_BIN" && -r "$UNBOUND_CONF" ]] \
        || die "$UNBOUND_BIN or $UNBOUND_CONF not found - is Unbound selected as the resolver in the Firewalla app?"
    [[ -d "$UNBOUND_LOCAL_DIR" ]] || die "$UNBOUND_LOCAL_DIR does not exist (mkdir -p it first)"

    trap cleanup EXIT
    trap 'exit 130' INT TERM HUP
    WORK_DIR=$(mktemp -d "${TMPDIR:-/tmp}/check_unbound_conf.XXXXXX")

    build_test_conf "$candidate"
    run_test || rc=$?
    if (( rc != 0 )); then
        [[ "$install" == "true" ]] && echo "Nothing was installed."
        exit "$rc"
    fi
    if [[ "$install" == "true" ]]; then
        install_candidate "$candidate"
    fi
}

main "$@"
exit $?
