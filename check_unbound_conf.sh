#!/bin/bash
#
# check_unbound_conf.sh - test Firewalla's Unbound configuration on a
# throwaway Unbound before it goes live, and optionally install a new
# unbound_custom.conf in one atomic step.
#
#   ./check_unbound_conf.sh                  test unbound_local/ as it is now
#   ./check_unbound_conf.sh FILE             test with FILE as unbound_custom.conf
#   ./check_unbound_conf.sh --install FILE   test, then put FILE in place
#       --force                              install even if FILE looks cut off
#                                            or has no DoT forwarders
#   ./check_unbound_conf.sh --status         Unbound's version, whether it answers,
#                                            and whether each DoT server does
#   ./check_unbound_conf.sh --version
#
# The test Unbound reads Firewalla's stock unbound.conf and every file in
# unbound_local/ exactly like the real one, but on its own port, with its own
# pidfile and its own copy of the DNSSEC trust anchor, so the running
# resolver is never touched. It waits until Unbound has finished loading
# (large blocklists can take minutes), not a fixed number of seconds.
#
# Exit status: 0 = config loads (and FILE was installed with --install),
#              1 = config does not load (nothing changed),
#              2 = could not run the test, or refused (nothing changed),
#              130 = interrupted.
#              With --status: 0 = all is well, 1 = something does not answer,
#              2 = could not look.
#
# Needs only what Firewalla already has (bash, coreutils, util-linux, sed,
# grep; --status also openssl and dig). Run it
# as pi; no sudo needed. https://github.com/upmcplanetracker/firewalla-unbound-DoT-config

set -euo pipefail

VERSION="2.1.0"   # same as the release tag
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
# --status: seconds one server may take to connect and answer.
STATUS_TIMEOUT="${STATUS_TIMEOUT:-5}"

# The version being replaced waits here until the new one is in place. Found
# at the start of an --install, it means the last one was interrupted.
BACKUP_PENDING="$(dirname "$BACKUP_FILE")/.$(basename "$BACKUP_FILE").pending"
STAGE_PREFIX="$(dirname "$UNBOUND_CUSTOM_CONF")/.$(basename "$UNBOUND_CUSTOM_CONF").tmp"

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
    rm -f "$STAGE_PREFIX.$$" "$BACKUP_PENDING.$$"
}

die() {
    echo "ERROR: $1" >&2
    exit "${2:-2}"
}

usage() {
    sed -n '3,/^# Needs only/p' "$0" | sed -e '$d' -e 's/^# \{0,1\}//'
}

# live_port - the port the running resolver listens on.
live_port() {
    sed -nE 's/^[[:space:]]*port:[[:space:]]*([0-9]+).*/\1/p' "$UNBOUND_CONF" | tail -n 1
}

# unbound_version - of the binary Firewalla uses, such as 1.26.1; nothing if unknown.
unbound_version() {
    LD_LIBRARY_PATH="$UNBOUND_RUN_DIR${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" \
        timeout -k 1 10 "$UNBOUND_BIN" -V 2>/dev/null | sed -nE '1s/^Version ([0-9]+\.[0-9]+\.[0-9]+).*/\1/p' || true
}

# validate_env - reject settings that would otherwise crash the script, be
# reported as a broken config, or put the test on the live resolver's port.
validate_env() {
    local live_port
    [[ "$CHECK_TIMEOUT" =~ ^[1-9][0-9]{0,5}$ ]] \
        || die "CHECK_TIMEOUT must be a whole number of seconds, not '$CHECK_TIMEOUT'"
    [[ "$TEST_PORT" =~ ^[1-9][0-9]{3,4}$ ]] && (( TEST_PORT >= 1024 && TEST_PORT <= 65535 )) \
        || die "TEST_PORT must be a port from 1024 to 65535, not '$TEST_PORT'"
    live_port=$(live_port)
    [[ "$TEST_PORT" != "$live_port" ]] \
        || die "TEST_PORT $TEST_PORT is the running resolver's port - pick another one"
}

# list_local - identity (name, inode, size, mtime) of every file Unbound
# loads from unbound_local/, to notice changes made during the test.
list_local() {
    local f
    for f in "$UNBOUND_LOCAL_DIR"/*; do
        stat -L -c '%n %i %s %y' "$f" 2>/dev/null || true
    done
}

# conf_problems FILE - print why FILE looks incomplete, nothing if it is
# fine. A cut-off download or copy is often still valid Unbound syntax: it
# loads, but without the DoT forwarders, and DNS silently goes out in
# plaintext.
conf_problems() {
    local text
    # A '#' only starts a comment at the start of a word (not in IP@853#name).
    text=$(sed -E 's/(^|[[:space:]])#.*//; s/[[:space:]]+$//; /^$/d' "$1")
    grep -qE '^[[:space:]]*forward-(tls|ssl)-upstream:[[:space:]]*"?yes' <<< "$text" \
        && grep -qE '^[[:space:]]*forward-(addr|host):' <<< "$text" \
        || echo "it has no DoT forwarders (forward-tls-upstream: yes plus forward-addr:), so DNS would not be encrypted"
    [[ "$(tail -n 1 <<< "$text")" =~ ^[[:space:]]*server:$ ]] \
        || echo "it does not end with the bare 'server:' line, so it may be cut off"
}

# warn_unauthenticated FILE - forwarders without '#hostname' are encrypted,
# but Unbound does not check who is answering.
warn_unauthenticated() {
    local lines
    lines=$(grep -nE '^[[:space:]]*forward-addr:[[:space:]]*"?[^[:space:]#"]+"?([[:space:]]|$)' "$1") || return 0
    echo "WARNING: no '#hostname' on these forwarders, so their certificate is not verified:" >&2
    sed 's/^/    line /' <<< "$lines" >&2
}

# warn_reply_threshold FOLDER - unwanted-reply-threshold helps an attacker on Unbound
# up to 1.26.1 (CVE-2026-109125: the cache flush it triggers gives away the
# port of a query). Looks at every file in FOLDER; the last value counts.
warn_reply_threshold() {
    local version value
    value=$(cat "$1"/* 2>/dev/null | grep -E '^[[:space:]]*unwanted-reply-threshold:' \
        | tail -n 1 | grep -oE '[0-9]+') || value=0
    [[ ! "$value" =~ ^0*$ ]] || return 0
    version=$(unbound_version)
    if [[ -n "$version" && "$(printf '%s\n' "$version" 1.26.2 | sort -V | head -n 1)" == 1.26.2 ]]; then
        return 0    # 1.26.2 or later
    fi
    echo "WARNING: unwanted-reply-threshold is set. On Unbound ${version:-up to 1.26.1} it makes cache poisoning easier, not harder" >&2
    echo "    (CVE-2026-109125, fixed in 1.26.2). Remove that line; Unbound's default is off." >&2
}

# add_test_file FILE LINK - add FILE to the test's unbound_local/. Whatever
# the glob matches goes in, also a folder or a dangling link: the real
# Unbound does not start with those, so the test has to fail on them too.
add_test_file() {
    local file="$1" link="$2" bind='(^|[[:space:]])(interface|ip-address):'
    if [[ -e "$file" && ! -r "$file" ]]; then
        die "$file is not readable by $(id -un), so it can't be tested"
    fi
    if [[ -f "$file" ]] && grep -qE "$bind" "$file"; then
        # Listen addresses (they can carry their own @port) belong to the
        # running resolver. Blank them; line numbers stay the same.
        sed -E -e "s/${bind}[[:space:]]*[^[:space:]]+/\\1/g" \
            -e 's/(^|[[:space:]])interface-(action|view|tag|tag-action|tag-data):.*/\1/' \
            "$file" > "$link" || die "could not write $link"
    else
        ln -s "$file" "$link" || die "could not write $link"
    fi
}

# build_test_conf CANDIDATE - write $WORK_DIR/unbound.conf: the stock conf
# with its include pointed at a copy of unbound_local/ in which CANDIDATE
# (if any) stands in for unbound_custom.conf.
build_test_conf() {
    local candidate="$1" proposed="$WORK_DIR/unbound_local" conf="$WORK_DIR/unbound.conf" f
    mkdir -p "$proposed" || die "could not write to $WORK_DIR"
    # Unbound's "include: dir/*" skips dot files, so the copy does too.
    for f in "$UNBOUND_LOCAL_DIR"/*; do
        [[ -n "$candidate" && "$f" == "$UNBOUND_CUSTOM_CONF" ]] && continue
        add_test_file "$f" "$proposed/$(basename "$f")"
    done
    if [[ -n "$candidate" ]]; then
        add_test_file "$candidate" "$proposed/$(basename "$UNBOUND_CUSTOM_CONF")"
    fi

    # Own copy of the trust anchor: Unbound rewrites this file, and the
    # live resolver's copy must not be touched.
    if grep -qE '^[[:space:]]*auto-trust-anchor-file:' "$UNBOUND_CONF"; then
        [[ -s "$UNBOUND_RUN_DIR/root.key" ]] \
            || die "$UNBOUND_RUN_DIR/root.key is missing or empty. No Unbound can start without it, whatever is in unbound_local/"
        cp "$UNBOUND_RUN_DIR/root.key" "$WORK_DIR/root.key" || die "could not copy root.key to $WORK_DIR"
    fi
    sed -E \
        -e "s|^([[:space:]]*include:[[:space:]]*\"?)$UNBOUND_LOCAL_DIR/?\*|\1$proposed/*|" \
        -e "s|^([[:space:]]*auto-trust-anchor-file:).*|\1 \"$WORK_DIR/root.key\"|" \
        "$UNBOUND_CONF" > "$conf" || die "could not write $conf"
    grep -qF "$proposed/*" "$conf" \
        || die "no 'include: $UNBOUND_LOCAL_DIR/*' line in $UNBOUND_CONF - has Firewalla changed its layout?"
    # Appended last so nothing in unbound_local/ can make the test clash
    # with the running resolver. so-reuseport (on by default) would let two
    # Unbounds share a port and split the queries instead of failing.
    cat >> "$conf" << EOF || die "could not write $conf"

server:
    port: $TEST_PORT
    so-reuseport: no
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
    # - oom_score_adj: if memory runs out, the kernel should kill this
    #   Unbound, not the running resolver.
    # - timeout -k: Unbound can swallow a SIGTERM while it starts, and if this
    #   script is SIGKILLed nobody else stops the test Unbound.
    (
        { echo 1000 > /proc/self/oom_score_adj; } 2>/dev/null || true
        exec timeout -k 2 "$((CHECK_TIMEOUT + 30))" \
            env LD_LIBRARY_PATH="$UNBOUND_RUN_DIR${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" \
            "$UNBOUND_BIN" -d -c "$WORK_DIR/unbound.conf"
    ) > "$log" 2>&1 9<&- &
    TEST_PID=$!
    echo "Testing with a temporary Unbound on port $TEST_PORT (the running resolver is not touched)..."
    while (( elapsed < CHECK_TIMEOUT )); do
        if ! kill -0 "$TEST_PID" 2>/dev/null; then
            wait "$TEST_PID" || rc=$?
            TEST_PID=""
            case "$rc" in
                126|127)
                    echo "ERROR: could not run $UNBOUND_BIN (is Firewalla updating it?):"
                    tail -n 5 "$log" | sed 's/^/    /'
                    return 2 ;;
                137|143)
                    echo "ERROR: the test Unbound was killed (exit $rc), most likely because memory ran out."
                    echo "    This says nothing about the config. Check 'free -h' and 'sudo dmesg | tail'."
                    return 2 ;;
            esac
            if grep -qiE 'address already in use|can.t bind' "$log"; then
                echo "ERROR: port $TEST_PORT is busy. Run again with TEST_PORT=<free port>."
                return 2
            fi
            echo "FAIL: the configuration does not load (unbound exited with $rc):"
            grep -viE '\] (info|debug|notice):' "$log" | tail -n 15 | sed 's/^/    /'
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

# copy_synced FROM TO - copy FROM to TO and flush it to disk, so that a later
# rename can't leave an empty file behind after a power cut.
copy_synced() {
    cp "$1" "$2" && chmod 0644 "$2" && sync "$2"
}

# finish_interrupted - complete the backup of an --install that was cut off
# (power loss, SIGKILL) between its two renames.
finish_interrupted() {
    rm -f "$STAGE_PREFIX".* "$BACKUP_PENDING".*
    [[ -f "$BACKUP_PENDING" ]] || return 0
    if cmp -s "$BACKUP_PENDING" "$UNBOUND_CUSTOM_CONF"; then
        rm -f "$BACKUP_PENDING"     # cut off before the new file went in
    else
        mv -fT "$BACKUP_PENDING" "$BACKUP_FILE" || die "could not write $BACKUP_FILE - nothing changed"
        echo "An earlier --install was interrupted; the version it replaced is now in $BACKUP_FILE"
    fi
}

# install_candidate CANDIDATE - replace unbound_custom.conf with CANDIDATE (the
# private copy that was tested) and keep the current one as the backup.
# Everything is written and flushed first; what remains is two renames, so
# Unbound (which Firewalla can restart at any time) only ever sees the old or
# the complete new file, and no version is lost wherever this is cut off.
install_candidate() {
    local candidate="$1" stage="$STAGE_PREFIX.$$" had_previous=false
    finish_interrupted
    if cmp -s "$candidate" "$UNBOUND_CUSTOM_CONF"; then
        # Backing up now would overwrite the real previous version.
        echo "Already installed: $UNBOUND_CUSTOM_CONF has the same content. $BACKUP_FILE was left alone."
        echo "If Unbound was not restarted since: sudo systemctl restart unbound"
        return 0
    fi
    [[ ! -d "$BACKUP_FILE" && ! -d "$UNBOUND_CUSTOM_CONF" ]] \
        || die "$BACKUP_FILE or $UNBOUND_CUSTOM_CONF is a folder - nothing changed"
    copy_synced "$candidate" "$stage" || die "could not write $stage - nothing changed"

    trap '' INT TERM HUP
    if [[ -f "$UNBOUND_CUSTOM_CONF" ]]; then
        had_previous=true
        copy_synced "$UNBOUND_CUSTOM_CONF" "$BACKUP_PENDING.$$" \
            && mv -fT "$BACKUP_PENDING.$$" "$BACKUP_PENDING" \
            && sync "$(dirname "$BACKUP_PENDING")" \
            || die "could not back up $UNBOUND_CUSTOM_CONF - nothing changed"
    fi
    if ! mv -fT "$stage" "$UNBOUND_CUSTOM_CONF"; then
        rm -f "$BACKUP_PENDING"
        die "could not write $UNBOUND_CUSTOM_CONF - nothing changed"
    fi
    sync "$UNBOUND_LOCAL_DIR" || true
    if [[ "$had_previous" == "true" ]]; then
        mv -fT "$BACKUP_PENDING" "$BACKUP_FILE" \
            || die "$UNBOUND_CUSTOM_CONF was installed, but the previous version could not be moved from $BACKUP_PENDING to $BACKUP_FILE"
        echo "Previous version saved to $BACKUP_FILE"
    fi
    echo "Installed $UNBOUND_CUSTOM_CONF"
    echo "Now restart Unbound: sudo systemctl restart unbound"
}

# local_setting NAME - the last value of a setting in unbound_local/, without quotes.
local_setting() {
    cat "$UNBOUND_LOCAL_DIR"/* 2>/dev/null \
        | sed -nE "s/^[[:space:]]*$1:[[:space:]]*\"?([^[:space:]\"]+).*/\1/p" | tail -n 1 || true
}

# forwarders - "ADDRESS PORT NAME" for each DNS server that unbound_local/ sends queries to over
# TLS, in the order of the files. NAME is "-" if there is none to check the certificate against.
forwarders() {
    local f line
    for f in "$UNBOUND_LOCAL_DIR"/*; do
        grep -qE '^[[:space:]]*forward-(tls|ssl)-upstream:[[:space:]]*"?yes' "$f" 2>/dev/null || continue
        while IFS= read -r line; do
            [[ "$line" =~ ^[[:space:]]*forward-addr:[[:space:]]*\"?([0-9A-Fa-f:.]+)(@([0-9]+))?(#([A-Za-z0-9._-]+))? ]] || continue
            # Unbound's own defaults: 853 with a name, 53 without.
            printf '%s %s %s\n' "${BASH_REMATCH[1]}" \
                "${BASH_REMATCH[3]:-$([[ -n "${BASH_REMATCH[5]}" ]] && echo 853 || echo 53)}" "${BASH_REMATCH[5]:--}"
        done < <(grep -E '^[[:space:]]*forward-addr:' "$f")
    done
}

# ask_dot ADDRESS PORT NAME - connect with TLS, check the certificate for NAME ("-": don't) and ask
# for example.com. Sets ANSWER_MS and returns 0 when an answer came, or sets ANSWER_WHY.
ask_dot() {
    local address="$1" port="$2" name="$3" bundle start reply pid fd
    local -a verify=()
    ANSWER_MS="" ANSWER_WHY=""
    bundle=$(local_setting tls-cert-bundle)
    if [[ "$name" != "-" ]]; then
        verify=(-servername "$name" -verify_hostname "$name" -verify_return_error)
        [[ -z "$bundle" ]] || verify+=(-CAfile "$bundle")
    fi
    [[ "$address" != *:* ]] || address="[$address]"
    # A query for example.com, A record, with its length in front as DNS over TCP and TLS has it.
    printf '\x00\x1d\x4e\x54\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00\x07example\x03com\x00\x00\x01\x00\x01' > "$WORK_DIR/query"
    start=${EPOCHREALTIME/[.,]/}
    # -quiet: only the answer on stdout, and the connection stays open after the query was sent.
    exec {fd}< <(exec timeout -k 1 "$STATUS_TIMEOUT" openssl s_client -quiet -connect "$address:$port" \
        "${verify[@]}" < "$WORK_DIR/query" 2> "$WORK_DIR/tls.log")
    pid=$!
    # Length (2 bytes), ID, flags: enough to see that it answers this query.
    reply=$(head -c 6 <&"$fd" | od -An -tx1 | tr -d ' \n')
    ANSWER_MS=$(( (${EPOCHREALTIME/[.,]/} - start) / 1000 ))
    kill "$pid" 2>/dev/null || true
    exec {fd}<&-
    # The query's ID, and a first flag byte with the "this is an answer" bit; the last digit is the result.
    if [[ "$reply" =~ ^....4e54[89a-f]..([0-9a-f])$ ]]; then
        [[ "${BASH_REMATCH[1]}" != "0" ]] || return 0
        ANSWER_WHY="answers with DNS error $((16#${BASH_REMATCH[1]}))"
    elif ANSWER_WHY=$(grep -m 1 -oE 'verify error:.*' "$WORK_DIR/tls.log"); then
        ANSWER_WHY="certificate not valid for $name: ${ANSWER_WHY##*:}"
    elif grep -q 'refused' "$WORK_DIR/tls.log"; then
        ANSWER_WHY="connection refused"
    elif grep -qiE 'unreachable|no route|not supported by protocol|cannot assign' "$WORK_DIR/tls.log"; then
        ANSWER_WHY="no route to it$([[ "$address" != *:* ]] || echo " (no IPv6 connection?)")"
    elif (( ANSWER_MS >= STATUS_TIMEOUT * 1000 - 100 )); then
        ANSWER_WHY="no answer in $STATUS_TIMEOUT s"
    else
        ANSWER_WHY="no DNS over TLS on this port"
    fi
    return 1
}

# show_status - what runs, and whether each DNS server answers. Changes nothing.
show_status() {
    local version port reply state address name working=0 total=0 bad=0
    version=$(unbound_version)
    echo "Unbound:     ${version:-version unknown} ($UNBOUND_BIN)"
    warn_reply_threshold "$UNBOUND_LOCAL_DIR"

    port=$(live_port)
    if ! command -v dig > /dev/null; then
        echo "Resolver:    not tested, dig is not installed"
    elif reply=$(dig +time="$STATUS_TIMEOUT" +tries=1 -p "${port:-53}" @127.0.0.1 example.com A 2>/dev/null) \
            && grep -q 'status: NOERROR' <<< "$reply"; then
        state=$(sed -nE 's/^;; Query time: ([0-9]+) msec.*/\1/p' <<< "$reply")
        echo "Resolver:    answers on port ${port:-53} (${state:-?} ms$(grep -qE '^;; flags:[^;]* ad[ ;]' <<< "$reply" && echo ", DNSSEC checked"))"
    else
        state=$(sed -nE 's/.*status: ([A-Z]+),.*/\1/p' <<< "$reply")
        echo "Resolver:    DOES NOT ANSWER on port ${port:-53}${state:+ ($state)}: DNS is down. See 'Troubleshooting' in docs/CONFIGURATION.md"
        bad=1
    fi

    command -v openssl > /dev/null || die "openssl is not installed, so the DNS servers can't be tested"
    echo "DNS over TLS servers:"
    while read -r address port name; do
        total=$((total + 1))
        if ask_dot "$address" "$port" "$name"; then
            working=$((working + 1))
            state="ok, ${ANSWER_MS} ms$([[ "$name" != "-" ]] || echo ", BUT NO NAME: certificate not checked")"
        else
            state="FAILED: $ANSWER_WHY"
        fi
        [[ "$name" == "-" ]] && name="" || name="#$name"
        printf '  %-40s %s\n' "$address@$port$name" "$state"
    done < <(forwarders)
    if (( total == 0 )); then
        echo "  none: DNS is not encrypted. Install unbound_custom.conf as described in the README."
        return 1
    elif (( working == 0 )); then
        if [[ "$(local_setting forward-first)" == "yes" ]]; then
            echo "None answers, so Unbound asks the DNS root servers itself (forward-first: yes). That is NOT ENCRYPTED."
        else
            echo "None answers, so only names in the cache still work."
        fi
        return 1
    elif (( working < total )); then
        echo "$working of $total answer. Unbound uses the ones that do, so DNS stays encrypted."
        return 1
    fi
    echo "All $total answer. The times include connecting; Unbound keeps connections open and is faster."
    return "$bad"
}

main() {
    local install=false force=false status=false in_place=false candidate="" source="" problems="" before="" rc=0
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -h|--help) usage; exit 0 ;;
            --install) install=true; shift ;;
            --force) force=true; shift ;;
            --status) status=true; shift ;;
            --version) echo "check_unbound_conf.sh $VERSION"; exit 0 ;;
            -*) usage >&2; exit 2 ;;
            *) [[ -z "$candidate" ]] || { usage >&2; exit 2; }; candidate="$1"; shift ;;
        esac
    done
    if [[ "$status" == "true" && ( "$install" == "true" || -n "$candidate" ) ]]; then
        die "--status goes with no other option"
    fi
    if [[ "$install" == "true" && -z "$candidate" ]]; then
        die "--install needs the new file, e.g. --install ~/unbound_custom.conf.new"
    fi
    if [[ -n "$candidate" ]]; then
        [[ -f "$candidate" && -r "$candidate" ]] || die "$candidate is not a readable file"
        [[ -s "$candidate" ]] || die "$candidate is empty"
        candidate=$(readlink -f "$candidate")
        if [[ "$candidate" == "$(readlink -f "$UNBOUND_CUSTOM_CONF" 2>/dev/null || true)" ]]; then
            [[ "$install" == "true" ]] && in_place=true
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

    if [[ "$status" == "true" ]]; then
        [[ "$STATUS_TIMEOUT" =~ ^[1-9][0-9]?$ ]] || die "STATUS_TIMEOUT must be 1 to 99 seconds, not '$STATUS_TIMEOUT'"
        trap cleanup EXIT
        trap 'exit 130' INT TERM HUP
        WORK_DIR=$(mktemp -d "${TMPDIR:-/tmp}/check_unbound_conf.XXXXXX") \
            || die "could not create a temporary folder in ${TMPDIR:-/tmp}"
        show_status && exit 0
        exit 1
    fi

    validate_env

    # One run at a time: two would fight over TEST_PORT and the backup. The
    # lock is on the folder itself, so there is no lock file to go stale.
    exec 9< "$UNBOUND_LOCAL_DIR" || die "$UNBOUND_LOCAL_DIR is not readable"
    flock -n 9 || die "another check_unbound_conf.sh is still running"

    trap cleanup EXIT
    trap 'exit 130' INT TERM HUP
    WORK_DIR=$(mktemp -d "${TMPDIR:-/tmp}/check_unbound_conf.XXXXXX") \
        || die "could not create a temporary folder in ${TMPDIR:-/tmp}"

    source="${candidate:-$UNBOUND_CUSTOM_CONF}"
    if [[ -n "$candidate" ]]; then
        # Test and install the same bytes, even if FILE is edited meanwhile.
        cp "$candidate" "$WORK_DIR/candidate" || die "could not copy $candidate to $WORK_DIR"
        candidate="$WORK_DIR/candidate"
    fi
    if [[ -r "${candidate:-$source}" ]]; then
        problems=$(conf_problems "${candidate:-$source}")
        warn_unauthenticated "${candidate:-$source}"
    fi
    if [[ -n "$problems" ]]; then
        echo "WARNING: $source looks incomplete:" >&2
        sed 's/^/    /' <<< "$problems" >&2
        if [[ "$install" == "true" && "$force" != "true" ]]; then
            die "not installed. Download or copy it again, or add --force if this is what you want."
        fi
    fi

    before=$(list_local)
    build_test_conf "$candidate"
    warn_reply_threshold "$WORK_DIR/unbound_local"
    run_test || rc=$?
    if (( rc != 0 )); then
        [[ "$install" == "true" ]] && echo "Nothing was installed."
        exit "$rc"
    fi
    if [[ "$install" == "true" ]]; then
        [[ "$(list_local)" == "$before" ]] \
            || die "files in $UNBOUND_LOCAL_DIR changed during the test (blocklist update?), so this combination is untested. Nothing was installed, run it again."
        install_candidate "$candidate"
    elif [[ "$in_place" == "true" ]]; then
        echo "$source is the live file, so there is nothing to install."
    fi
}

main "$@"
exit $?
