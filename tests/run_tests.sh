#!/bin/bash
#
# Tests for unbound_custom.conf and check_unbound_conf.sh against a real
# Unbound, in a fake /home/pi/.firewalla tree (stock conf from Firewalla's
# Unbound 1.26.1). Needs: unbound, and the root trust anchor from
# dns-root-data (/usr/share/dns/root.key). No root needed.
#
#   tests/run_tests.sh
#
# Exit status: 0 = passed, 1 = failed, 77 = skipped (nothing was tested).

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
    exit 77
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
unbound -d -c <(printf 'server:\n username: ""\n chroot: ""\n interface: 127.0.0.1\n port: 18954\n use-syslog: no\n pidfile: "%s/busy.pid"\n' "$T") > /dev/null 2>&1 &
busy=$!
sleep 1
OUT=$(env FW_HOME="$FW" UNBOUND_BIN="$(command -v unbound)" CHECK_TIMEOUT=60 TMPDIR="$T" \
    bash "$CHECK" 2>&1 < /dev/null); RC=$?
kill "$busy" 2>/dev/null; wait "$busy" 2>/dev/null
check "busy port: exit 2, also when the other side uses SO_REUSEPORT" [ "$RC" -eq 2 ]
check "busy port: says so" grep -q 'port 18954 is busy' <<< "$OUT"

# Settings that used to crash the script or blame the config.
run_env() {     # run_env VAR=VALUE... -- ARGS...
    local vars=()
    while [[ "$1" != "--" ]]; do vars+=("$1"); shift; done; shift
    OUT=$(env FW_HOME="$FW" UNBOUND_BIN="$(command -v unbound)" CHECK_TIMEOUT=60 TMPDIR="$T" \
        "${vars[@]}" timeout -k 1 90 bash "$CHECK" "$@" 2>&1)
    RC=$?
}
for bad in CHECK_TIMEOUT=5m CHECK_TIMEOUT=abc TEST_PORT=abc TEST_PORT=99999 TEST_PORT=8953 TMPDIR=/nonexistent; do
    run_env "$bad" --
    check "$bad: exit 2, not a config error" [ "$RC" -eq 2 ]
done

# fake_unbound LINE... - an executable that stands in for Unbound.
fake_unbound() { printf '%s\n' '#!/bin/bash' "$@" > "$T/fake"; chmod +x "$T/fake"; }
# shellcheck disable=SC2016  # expanded by the fake binary
fake_unbound 'kill -9 $$'
run_env UNBOUND_BIN="$T/fake" --
check "test Unbound killed (out of memory): exit 2" [ "$RC" -eq 2 ]
fake_unbound 'exit 127'
run_env UNBOUND_BIN="$T/fake" --
check "Unbound's libraries missing: exit 2" [ "$RC" -eq 2 ]
fake_unbound 'trap "" TERM' "cat /proc/self/oom_score_adj > '$T/oom'" 'while :; do sleep 0.2; done'
run_env UNBOUND_BIN="$T/fake" CHECK_TIMEOUT=2 --
check "Unbound that ignores SIGTERM: no hang" [ "$RC" -eq 2 ]
check "Unbound that ignores SIGTERM: not left running" bash -c "! pgrep -f '[f]ake -d -c $T/' > /dev/null"
check "test Unbound is the first to go if memory runs out" [ "$(cat "$T/oom")" == 1000 ]

for state in missing empty; do
    rm -f "$RUN/root.key"; [[ "$state" == empty ]] && : > "$RUN/root.key"
    run_check
    check "$state root.key: exit 2" [ "$RC" -eq 2 ]
done
cp /usr/share/dns/root.key "$RUN/root.key"

# Things the real Unbound refuses to start with.
mkdir "$LOCAL/folder"; run_check
check "folder in unbound_local: exit 1" [ "$RC" -eq 1 ]
rmdir "$LOCAL/folder"
ln -s /nonexistent "$LOCAL/dangling.conf"; run_check
check "dangling link in unbound_local: exit 1" [ "$RC" -eq 1 ]
rm -f "$LOCAL/dangling.conf"

# Listen addresses with their own port must not be bound by the test.
printf 'server:\n    interface: 127.0.0.1@8955 # x\n    ip-address: 127.0.0.1@8956\n    interface-action: 127.0.0.1@8955 allow\n' > "$LOCAL/a_listen.conf"
fake_unbound "[[ \$1 == -d ]] && cat \"\$(dirname \"\$3\")/unbound_local/a_listen.conf\" > '$T/seen'" "exec '$(command -v unbound)' \"\$@\""
run_env UNBOUND_BIN="$T/fake" --
check "interface with a port: config still loads" [ "$RC" -eq 0 ]
check "interface with a port: not bound by the test" bash -c "! grep -qE '895[56]' '$T/seen'"
check "interface with a port: line numbers kept" [ "$(wc -l < "$T/seen")" -eq 4 ]
rm -f "$LOCAL/a_listen.conf"

# Cut-off downloads that are still valid Unbound syntax.
BAK="$T/home/pi/unbound_custom.conf.bak"
cp "$LOCAL/unbound_custom.conf" "$T/live_before"
cp "$BAK" "$T/bak_before"
lines=$(wc -l < "$REPO_DIR/unbound_custom.conf")
survived=""
for ((n = 1; n < lines; n++)); do
    head -n "$n" "$REPO_DIR/unbound_custom.conf" > "$T/cut.conf"
    run_check --install "$T/cut.conf"
    [[ "$RC" -ne 0 ]] || survived+=" $n"
done
check "file cut off after any line: never installed (installed at:${survived:- none})" [ -z "$survived" ]
check "file cut off after any line: live file unchanged" cmp -s "$T/live_before" "$LOCAL/unbound_custom.conf"
printf 'server:\n    verbosity: 1\n' > "$T/minimal.conf"
run_check --install --force "$T/minimal.conf"
check "--force installs it anyway" cmp -s "$T/minimal.conf" "$LOCAL/unbound_custom.conf"
cp "$T/live_before" "$LOCAL/unbound_custom.conf"; cp "$T/bak_before" "$BAK"
sed 's/@853#.*/@853/' "$REPO_DIR/unbound_custom.conf" > "$T/noname.conf"
run_check "$T/noname.conf"
check "forwarders without #hostname: warning" grep -q "certificate is not verified" <<< "$OUT"

# unwanted-reply-threshold: harmful up to 1.26.1, in whichever file it is.
# shellcheck disable=SC2016  # expanded by the fake binary
as_version() { fake_unbound "[[ \$1 == -V ]] && { echo 'Version $1'; exit; }" "exec '$(command -v unbound)' \"\$@\""; }
printf 'server:\n    unwanted-reply-threshold: 10000\n' > "$LOCAL/a_mine.conf"
as_version 1.26.1; run_env UNBOUND_BIN="$T/fake" --
check "unwanted-reply-threshold on 1.26.1: warning, config still loads" bash -c "[ $RC -eq 0 ] && grep -q CVE-2026-109125 <<< '${OUT//\'/}'"
as_version 1.26.2; run_env UNBOUND_BIN="$T/fake" --
check "unwanted-reply-threshold on 1.26.2: fixed there, no warning" bash -c "! grep -q CVE-2026-109125 <<< '${OUT//\'/}'"
printf 'server:\n    unwanted-reply-threshold: 0\n' > "$LOCAL/z_mine.conf"
as_version 1.26.1; run_env UNBOUND_BIN="$T/fake" --
check "turned off again by a later file: no warning" bash -c "! grep -q CVE-2026-109125 <<< '${OUT//\'/}'"
rm -f "$LOCAL/a_mine.conf" "$LOCAL/z_mine.conf"
run_env UNBOUND_BIN="$T/fake" --
check "not set: no warning" bash -c "! grep -q CVE-2026-109125 <<< '${OUT//\'/}'"

# Running the same install again keeps the real previous version.
cp "$LOCAL/unbound_custom.conf" "$T/v1"
sed 's/verbosity: 1/verbosity: 3/' "$T/v1" > "$T/v2"
run_check --install "$T/v2"; run_check --install "$T/v2"
check "same install twice: exit 0" [ "$RC" -eq 0 ]
check "same install twice: backup is still the previous version" cmp -s "$T/v1" "$BAK"

# FILE or unbound_local/ edited while the test runs.
fake_unbound "echo 'bogus: 1' >> '$T/edited.conf'" "exec '$(command -v unbound)' \"\$@\""
cp "$T/v1" "$T/edited.conf"
run_env UNBOUND_BIN="$T/fake" -- --install "$T/edited.conf"
check "FILE edited during the test: the tested version is installed" cmp -s "$T/v1" "$LOCAL/unbound_custom.conf"
fake_unbound "echo 'server:' > '$LOCAL/late.conf'" "exec '$(command -v unbound)' \"\$@\""
run_env UNBOUND_BIN="$T/fake" -- --install "$T/v2"
check "unbound_local changed during the test: refused" [ "$RC" -eq 2 ]
check "unbound_local changed during the test: live file unchanged" cmp -s "$T/v1" "$LOCAL/unbound_custom.conf"
rm -f "$LOCAL/late.conf"

# Power cut / SIGKILL right before each rename, then the same command again.
mkdir "$T/bin"
cat > "$T/bin/mv" << EOF
#!/bin/bash
n=\$(( \$(cat "$T/mv_count") + 1 )); echo "\$n" > "$T/mv_count"
[[ "\$n" -eq "\$KILL_AT" ]] && { kill -9 "\$PPID"; exit 1; }
exec $(command -v mv) "\$@"
EOF
chmod +x "$T/bin/mv"
for what in update restore; do
    for at in 1 2 3; do
        cp "$T/v1" "$LOCAL/unbound_custom.conf"
        if [[ "$what" == update ]]; then
            cp "$T/bak_before" "$BAK"; new="$T/v2"
        else
            cp "$T/v2" "$BAK"; new="$BAK"
        fi
        echo 0 > "$T/mv_count"
        run_env PATH="$T/bin:$PATH" KILL_AT="$at" -- --install "$new"
        check "$what killed before rename $at: really killed" [ "$RC" -eq 137 ]
        check "$what killed before rename $at: live file is complete" \
            bash -c "cmp -s '$T/v1' '$LOCAL/unbound_custom.conf' || cmp -s '$T/v2' '$LOCAL/unbound_custom.conf'"
        pkill -f "$T/check_unbound_conf"; rm -rf "$T"/check_unbound_conf.*
        run_check --install "$new"
        check "$what killed before rename $at: retry finishes it" cmp -s "$T/v2" "$LOCAL/unbound_custom.conf"
        check "$what killed before rename $at: retry keeps the previous version" cmp -s "$T/v1" "$BAK"
        check "$what killed before rename $at: no temp files left" \
            [ -z "$(find "$LOCAL" "$T/home/pi" -maxdepth 1 -name '.unbound_custom*')" ]
    done
done

# Two runs at once.
( exec 9< "$LOCAL"; flock 9; touch "$T/locked"; sleep 5 ) &
locker=$!
until [[ -e "$T/locked" ]]; do sleep 0.1; done
run_check
check "second run at the same time: refused" [ "$RC" -eq 2 ]
kill "$locker"; pkill -P "$locker"; wait "$locker" 2>/dev/null
until flock -n "$LOCAL" true; do sleep 0.2; done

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
