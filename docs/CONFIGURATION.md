# Unbound DoT for Firewalla: configuration and reference

Everything beyond the quick start. [Back to the README](../README.md).

## Background Info

The stock unbound conf file is located at `/home/pi/.firewalla/run/unbound/unbound.conf`.  It is editable but will get continually overwritten by Firewalla, so don't edit it.  This is the stock file as shipped with Unbound 1.26.1 (December 2026):
```
server:
    # If no logfile is specified, syslog is used
    #logfile: ""
    username: ""
    chroot: ""
    directory: "/home/pi/.firewalla/run/unbound"
    pidfile: "/home/pi/.firewalla/run/unbound/unbound.pid"
    do-daemonize: no

    verbosity: 0

    interface: 127.0.0.1
    access-control: 127.0.0.1/32 allow
    port: 8953

    do-ip4: yes
    do-ip6: yes

    prefer-ip4: yes
    prefer-ip6: no

    do-udp: yes
    do-tcp: yes


    # Reduce latency
    serve-expired: yes

    msg-cache-size: 4m
    rrset-cache-size: 8m

    num-threads: 1
    outgoing-range: 700
    num-queries-per-thread: 350

    outgoing-num-tcp: 150
    incoming-num-tcp: 100

    root-hints: "/home/pi/.firewalla/run/unbound/root.hints"
    # Trust glue only if it is within the server's authority
    harden-glue: yes

    auto-trust-anchor-file: "/home/pi/.firewalla/run/unbound/root.key"
    # Require DNSSEC data for trust-anchored zones, if such data is absent, the zone becomes BOGUS
    harden-dnssec-stripped: yes

    # Don't use Capitalization randomization as it known to cause DNSSEC issues sometimes
    # see https://discourse.pi-hole.net/t/unbound-stubby-or-dnscrypt-proxy/9378 for further details
    use-caps-for-id: no

    # Reduce EDNS reassembly buffer size to avoid IP fragmentation.
    edns-buffer-size: 1232

    # Perform prefetching of close to expired message cache entries
    # This only applies to domains that have been frequently queried
    prefetch: yes
    prefetch-key: yes

    # minimum wait time for responses, increase if uplink is long. In msec.
    infra-cache-min-rtt: 500

    # Ensure privacy of local IP ranges
    private-address: 192.168.0.0/16
    private-address: 169.254.0.0/16
    private-address: 172.16.0.0/12
    private-address: 10.0.0.0/8
    private-address: fd00::/8
    private-address: fe80::/10

remote-control:
    control-enable: yes
    control-interface: 127.0.0.1
    control-port: 9053
    control-use-cert: no

include: /home/pi/.firewalla/config/unbound_local/*
```
As you can see by the include: line on the bottom, it loads all the parameters above and then tells Unbound to search in the local/user editable directory.  If the same settings are in the user config file, it will replace the default ones with the user ones.

> **⚠️ Include order matters.** The `include:` uses a wildcard, so every file in `unbound_local/` is read in alphabetical order, as if it were pasted onto the end of the stock conf (hidden files, whose names start with `.`, are skipped). The stock conf ends in its `remote-control:` section, so a file that sorts *before* `unbound_custom.conf` must start with its own `server:` line. `unbound_custom.conf` has a `forward-zone:` block and then ends with a bare `server:` line, so files that sort *after* it are parsed as `server:` settings even without one. Files from [firewalla-huge-blocklists](https://github.com/upmcplanetracker/firewalla-huge-blocklists) always start with `server:`. Never keep backups or editor copies (`*.bak`, `*~`) in `unbound_local/`: Unbound loads them too.

To check which Unbound version you are running (the bundled binary needs its own library folder on the path, which is why running it directly fails with a `libhiredis` error):

    cd /home/pi/.firewalla/run/unbound && LD_LIBRARY_PATH=$PWD ./unbound -V | head -1

* * *

## How It Works

This configuration tells Unbound to forward all DNS queries with encryption to trusted DoT resolvers instead of performing plaintext recursive resolution itself. Here's what each part does:

*   **`forward-tls-upstream: yes`** — This is the magic line. It tells Unbound to encrypt every forwarded query using TLS.
*   **`forward-addr: IP@PORT#HOSTNAME`** — These are your upstream DoT servers. The `#HOSTNAME` part is critical—Unbound uses it to validate the server's TLS certificate, ensuring you're actually talking to Cloudflare, Google, Quad9, etc. and not some imposter.
*   **`forward-first: yes`** — Try the DoT forwarders first. If _all_ of them are unreachable (rare, but possible), Unbound falls back to acting as a traditional plaintext recursive resolver. Your internet keeps working. When DoT becomes available again it will switch back to that. Rather have no DNS than unencrypted DNS? See [Never fall back to plaintext](#never-fall-back-to-plaintext).

**Server selection**: Unbound doesn't use the servers in order, and it doesn't pick the fastest one either. It measures response times, spreads your queries at random over the servers that answer reasonably fast, and avoids those that are slow or down. (In a test with forwarders 5, 60 and 150 ms away, the first two got half of the queries each.) So **every provider you list sees a share of your lookups**. If you want only one to see them, keep only that provider's `forward-addr` lines.

**DNSSEC**: Firewalla's Unbound already has DNSSEC validation enabled. You don't need to add anything to this config. Verify it's working with:

    dig sigok.ippacket.stream @127.0.0.1 -p 8953
    dig sigfail.ippacket.stream @127.0.0.1 -p 8953
    

The first should return `NOERROR`, the second should return `SERVFAIL`.

* * *

## Installation

1.  **SSH** into your Firewalla device
2.  **Create** the configuration directory (if it doesn't exist):
    
        mkdir -p ~/.firewalla/config/unbound_local/
    
3.  **Download** the config and the test script to `/home/pi` (not into `unbound_local/`, which Unbound loads as soon as it restarts):
    
        cd /home/pi
        curl -fo check.part https://raw.githubusercontent.com/upmcplanetracker/firewalla-unbound-DoT-config/main/check_unbound_conf.sh && chmod +x check.part && mv check.part check_unbound_conf.sh
        curl -fo conf.part https://raw.githubusercontent.com/upmcplanetracker/firewalla-unbound-DoT-config/main/unbound_custom.conf && mv -b conf.part unbound_custom.conf.new
    
    An interrupted download only leaves a `.part` file behind. If you already had an `unbound_custom.conf.new`, it is kept as `unbound_custom.conf.new~`.
    
4.  **Adjust** it if you want (cache sizes, IPv6, providers):
    
        # never run sudo apt upgrade as this will break your firewalla
        /home/pi/firewalla/scripts/apt-get.sh install nano
        nano unbound_custom.conf.new
    
5.  **Test and install** it in one step (see [Test the Config Before Restarting](#test-the-config-before-restarting)):
    
        ./check_unbound_conf.sh --install unbound_custom.conf.new
    
6.  **Restart** Unbound:
    
        sudo systemctl restart unbound
    
    Or toggle Unbound off/on in the Firewalla app

To change the config later, do the same with a copy: `cp ~/.firewalla/config/unbound_local/unbound_custom.conf ~/unbound_custom.conf.new`, edit the copy, then `./check_unbound_conf.sh --install ~/unbound_custom.conf.new`. To go back to the previous version: `./check_unbound_conf.sh --install ~/unbound_custom.conf.bak`. That swaps the two versions, so running it a second time swaps them back.

### Updating

The downloaded file knows nothing about changes you made (cache sizes, IPv6, providers). Before installing it, see what would change and copy your own settings over:

    diff -u ~/.firewalla/config/unbound_local/unbound_custom.conf ~/unbound_custom.conf.new

* * *

## Test the Config Before Restarting

Firewalla does not ship `unbound-checkconf`. `check_unbound_conf.sh` does the same check by starting a throwaway second Unbound with the full stock conf and every file in `unbound_local/`, exactly as the real one will read them:

    ./check_unbound_conf.sh                                # test what is in unbound_local/ now
    ./check_unbound_conf.sh unbound_custom.conf.new        # test a new version without installing it
    ./check_unbound_conf.sh --install unbound_custom.conf.new   # test, then install

(`--status` is something else: it looks at the [running resolver and the DNS servers](#verification).)

*   **OK** (`exit 0`): the configuration loads.
*   **FAIL** (`exit 1`): prints the file and line of the error. Nothing was changed.
*   **UNKNOWN / ERROR** (`exit 2`): the test could not run (test port busy, out of memory, another run still going) or the install was refused. This says nothing about your config. Nothing was changed.
*   **WARNING**: the config loads, but looks cut off, has no DoT forwarders, has forwarders without `#hostname` (certificate not verified), or sets [`unwanted-reply-threshold`](#optional-extra-hardening). `--install` refuses the first two, because Unbound would run without DoT and not complain; add `--force` if it is intended.

What it takes care of, compared with running a second Unbound by hand:

*   It waits until Unbound has **finished loading**, however long that takes with big blocklists (up to `CHECK_TIMEOUT`, 300 s), instead of a fixed 10 s that can end before a broken line deep in a large list is reached.
*   It runs on its own port (18954, `TEST_PORT=` to change it), pidfile and **copy of the DNSSEC trust anchor** (`root.key`), which Unbound rewrites, so the live resolver's files are never touched. `interface:` lines in `unbound_local/` are left out of the test, because they would make it listen on the live resolver's port; they are the one thing it does not check.
*   If memory runs out while two Unbounds hold your blocklists, the kernel is told to kill the **test** Unbound, not the running one.
*   It always stops the test Unbound, even on Ctrl-C or a dropped SSH session. If the script itself is killed, the test Unbound ends on its own 30 s after `CHECK_TIMEOUT`.
*   `--install` replaces `unbound_custom.conf` through a hidden temp file and a rename, so Unbound never sees a half-written file, and keeps the previous version as `~/unbound_custom.conf.bak`. It installs exactly the bytes it tested, even if you save the file again meanwhile.
*   `--install` is **safe to repeat**. Installing the same file again leaves the backup alone, and if a power cut interrupts it, the next `--install` completes the backup.

* * *

## Verification

Is Unbound running, and does each DNS server answer over TLS?

    ./check_unbound_conf.sh --status

```
Unbound:     1.26.1 (/home/pi/.firewalla/run/unbound/unbound)
Resolver:    answers on port 8953 (14 ms, DNSSEC checked)
DNS over TLS servers:
  1.1.1.1@853#cloudflare-dns.com           ok, 41 ms
  1.0.0.1@853#cloudflare-dns.com           ok, 39 ms
  9.9.9.9@853#dns.quad9.net                FAILED: no answer in 5 s
2 of 3 answer. Unbound uses the ones that do, so DNS stays encrypted.
```

It connects to every `forward-addr` in `unbound_local/`, checks the certificate for the name after the `#`, and asks for `example.com`. It changes nothing and needs no `sudo`. The exit status is `0` if all is well and `1` if anything doesn't answer. If **no** server answers, Unbound falls back to unencrypted DNS (unless you [turned that off](#never-fall-back-to-plaintext)), and browsing works as if nothing were wrong: this is where you see it.

Is the service up, according to systemd: `sudo systemctl status unbound`

To see detailed query activity (temporary):

1.  Change `verbosity: 1` to `verbosity: 4` in a copy and install it (see [Installation](#installation))
2.  Restart Unbound
3.  Browse websites and check logs: `sudo journalctl -u unbound -f`
4.  Reset verbosity to `1` (or comment it out) when done

* * *

## Customization

### IPv6 Configuration

**IPv6 is enabled by default in the stock conf file but the IPv6 resolvers are commented out**. If your network supports IPv6:

1. Uncomment the IPv6 `forward-addr` entries for your chosen providers (in a copy, installed with `check_unbound_conf.sh --install`)
2. Restart Unbound

**Important**: Leave `prefer-ip4: no` as-is. The stock conf file already has `prefer-ip6: no`.  When both are set to `no`, Unbound treats IPv4 and IPv6 servers alike. If you set one to `yes`, Unbound will stubbornly prefer that protocol even when the other is performing better—which can actually hurt performance.

**If you don't have IPv6**, you don't need to change anything. Don't uncomment the IPv6 servers without working IPv6 — Unbound will waste time timing out on them.

### Adding/Removing DNS Servers

Edit the `forward-addr` lines to use your preferred DoT providers. Format: `IP_ADDRESS@PORT#SERVER_HOSTNAME`

Additional providers:

*   **Control-D**: `76.76.2.0@853#dns.controld.com` / `76.76.10.0@853#dns.controld.com`
*   **NextDNS**: `45.90.28.0@853#dns.nextdns.io` / `45.90.30.0@853#dns.nextdns.io`

More servers: [DNS Privacy Project](https://dnsprivacy.org/public_resolvers/#dns-over-tls-dot)

### Never Fall Back to Plaintext

With `forward-first: yes`, someone who can block port 853 on your line can make your DNS go out unencrypted. To rule that out, set this in the `forward-zone:` of a copy and [install it](#installation):

    forward-first: no

Every lookup then fails (`SERVFAIL`) while no DoT server can be reached, for the whole network. Your time service needs a server given by IP address in that case, because a clock that is far off stops DoT too (see [Every lookup fails after a reboot](#every-lookup-fails-after-a-reboot)).

* * *

## Memory & Cache Tuning

The configuration includes commented cache settings that match the stock conf file:

    # msg-cache-size: 4m
    # rrset-cache-size: 8m

Bigger caches mean more answers come straight from memory, but they must be sized to your box. A few things to know first:

*   **Keep `rrset-cache-size` at 2× `msg-cache-size`.** That's the ratio Unbound's own docs recommend.
*   **The memory isn't used up front.** Unbound only uses memory as the cache fills, so a large setting won't show in `htop` right away. Size for the worst case, not what you see on day one.
*   **Real usage is higher than the configured number.** Unbound's own bookkeeping adds overhead on top of the configured cache sizes. As a rough guide, plan for about **twice** `msg-cache-size + rrset-cache-size`.
*   **Blocklists use memory too, separately.** Every `local-zone` entry is held in memory outside these caches. A few hundred thousand blocklist entries can take more memory than the caches themselves.
*   **A home network rarely fills a big cache.** Past ~`64m`/`128m`, most households see little extra benefit. Larger values mostly buy headroom.
*   **Firewalla runs a lot else** (Redis, its Node.js services, Zeek on some models). Leave plenty of room for them.

Check your total and free RAM first:

    free -h

| Total RAM | Suggested max `msg-cache-size` / `rrset-cache-size` |
|-----------|-----------------------------------------------------|
| ≤ 1 GB | **Keep commented out** (stock 4m / 8m) |
| 2–4 GB | `32m` / `64m` |
| 8 GB | `128m` / `256m` |
| 16 GB | `256m` / `512m` |

| Step | Action |
|------|--------|
| 1 | Note baseline memory: `free -h` and `htop` while browsing |
| 2 | Start small: `16m` / `32m` |
| 3 | Increase in steps, installing with `check_unbound_conf.sh --install` and restarting Unbound each time |
| 4 | After a few days, check Unbound's actual usage: `ps -o rss,cmd -C unbound` (RSS is in KB) |

> **⚠️ Important**: Always monitor memory usage after changes while generating network traffic. If Firewalla starts swapping or services restart, step back down.

* * *

## Optional Extra Hardening

These are **not** in `unbound_custom.conf` by default. Add any you want to the first `server:` section of a copy, then [test and install it](#test-the-config-before-restarting).

    # Use DNSSEC NSEC/NSEC3 records to answer for names that provably don't
    # exist without asking upstream again. Fewer queries leave the box.
    aggressive-nsec: yes

    # Track more upstream servers' RTT/EDNS data. Costs a little memory.
    infra-cache-numhosts: 10000

> **Did you add `unwanted-reply-threshold` from an earlier version of this page? Take it out.** It was suggested here as protection against cache poisoning. Up to and including Unbound 1.26.1, which Firewalla ships, it does the opposite: an attacker can make Unbound flush its cache and learn from that which port a query uses, which makes poisoning feasible ([CVE-2026-109125](https://nlnetlabs.nl/projects/unbound/security-advisories/)). Without the setting (Unbound's default) the attack doesn't work. `check_unbound_conf.sh` warns if it finds it.

**Settings removed from earlier versions of this config and why** (don't add them back):

| Setting | Why it was removed |
|---------|--------------------|
| `harden-referral-path: yes` | Marked experimental and off by default in Unbound's docs. It adds extra queries to authoritative servers and can cause SERVFAILs, which hurts most on the recursive fallback path. |
| `unwanted-reply-threshold: 10000` | Was only ever optional. Makes cache poisoning easier on Unbound up to 1.26.1, see above. |
| `so-reuseport: yes` | Does nothing with Firewalla's `num-threads: 1`. |
| `qname-minimisation: yes`, `harden-below-nxdomain: yes`, `jostle-timeout: 200` | Already Unbound's defaults in 1.26.1, so setting them changes nothing. |

* * *

## Troubleshooting

### Unbound Won't Start

If Unbound fails after configuration changes, move the custom file out of the include path (this keeps any blocklist files you have):

    mv -b ~/.firewalla/config/unbound_local/unbound_custom.conf ~/unbound_custom.conf.broken
    sudo systemctl restart unbound

`~/unbound_custom.conf.bak` is still the last version that `--install` replaced; `./check_unbound_conf.sh --install ~/unbound_custom.conf.bak` puts it back.

If it still fails, run `./check_unbound_conf.sh` to see which file and line break it, and check that every file sorting before `unbound_custom.conf` starts with `server:` (see the include-order note above). As a last resort, move everything out of the folder to get Firewalla's default configuration back; the files stay in a new `~/unbound_local.disabled.*` folder so you can put them back one at a time:

    d=$(mktemp -d ~/unbound_local.disabled.XXXX) && mv ~/.firewalla/config/unbound_local/* "$d"/
    sudo systemctl restart unbound

### Every Lookup Fails After a Reboot

Check the clock with `date`. If it is far off, no TLS certificate and no DNSSEC signature looks valid, so both DoT and the recursive fallback fail, and an NTP server given by name can't be looked up to fix it. Set the time by hand (`sudo date -s '2026-12-21 12:00'`), restart Unbound, and give your time service at least one plain NTP server by IP address (NTS needs a roughly correct clock itself).

### Plex or Another App Can't Find Its Server on the LAN

The stock conf removes private addresses (`192.168.x.x`, `10.x.x.x`, ...) from the answers of public DNS names. That stops DNS rebinding attacks, but some apps rely on such names: Plex uses `*.plex.direct` for direct connections at home. Allow the domain, in a copy that you [install](#installation):

    private-domain: "plex.direct"

The line is in `unbound_custom.conf`, commented out. Only add domains you trust: whoever runs one can point its names at devices on your LAN.

### Verify DoT is Working

    # Unbound should hold TLS connections to your forwarders on port 853
    dig google.com @127.0.0.1 -p 8953 > /dev/null
    sudo ss -tnp state established '( dport = :853 )'

    # Verify no DNS leaks to your ISP: the answer should be an address
    # belonging to Cloudflare/Google/Quad9, not your ISP
    dig +short whoami.akamai.net @127.0.0.1 -p 8953
    
* * *

## Monitoring

For a dashboard of what is blocked, by which list and for which device, see [firewalla-unbound-blocktop](https://github.com/upmcplanetracker/firewalla-unbound-blocktop). Its logging add-on (`use-syslog: no`) sends Unbound's log to `/log/blocktop/blocks.log`, and then the `journalctl` commands on this page show nothing new. Use `cat /log/blocktop/blocks.log` in place of `sudo journalctl -u unbound --since … --no-pager`, and `tail -F /log/blocktop/blocks.log` in place of `sudo journalctl -u unbound -f`.

To see the top 40 blocks over the past week: `sudo journalctl -u unbound --since "7 days ago" --no-pager | grep always_null | awk '{for(i=1;i<=NF;i++) if($i=="info:") print $(i+1)}' | sort | uniq -c | sort -nr | head -n 40`

To see the top 20 blocks over the past 24 hours: `sudo journalctl -u unbound --since "24 hours ago" --no-pager | grep always_null | awk '{for(i=1;i<=NF;i++) if($i=="info:") print $(i+1)}' | sort | uniq -c | sort -nr | head -n 20`

To watch blocks live: `sudo journalctl -u unbound -f -o cat | grep --line-buffered always_null` or `sudo journalctl -u unbound -f -o cat | grep --line-buffered -v "Empty markkey"`


* * *

## What Changed for 1.26.1

*   Firewalla now ships Unbound **1.26.1** natively (previously 1.14.0, from 2021). That's five years of DNSSEC, DoT and security fixes, so building your own Unbound is no longer necessary. For newer fixes, see [below](#security-fixes-after-1261).
*   The stock conf shown above is the one shipped with 1.26.1.
*   1.26.1 changes one default: `val-clean-additional` is now off. This config doesn't set it, so there's nothing to do.
*   `unbound_custom.conf` was trimmed: `harden-referral-path` and `so-reuseport` were removed, settings that are already defaults were dropped, `hide-identity`/`hide-version` were added, and `serve-expired` now has limits (`serve-expired-ttl`, `serve-expired-client-timeout`). See [Optional Extra Hardening](#optional-extra-hardening) for the reasons.
*   `unbound_custom.conf` now sets `deny-any: yes`: queries of type `ANY` get an empty answer. Normal lookups (`A`, `AAAA`, `MX`, ...) are not affected.
*   Added a config test, an include-order warning for blocklist users, and RAM-based cache guidance.
*   `unbound_custom.conf` now ends with a bare `server:` line, so a file sorting after it without its own `server:` line no longer stops Unbound.
*   Added `check_unbound_conf.sh`: it waits for big blocklists to finish loading, uses its own copy of the trust anchor, and installs a new config atomically. Installing no longer means editing the live file in `unbound_local/`.

### Security Fixes After 1.26.1

Unbound 1.26.2 (October 2026) and 1.26.3 (December 2026) fix 16 security problems that Firewalla's 1.26.1 still has. With the stock conf plus this config, little of that is within reach:

*   Most need a feature that neither file turns on: DNS over QUIC, DNSCrypt, DNS64, `fast_reload`, `tcp-connection-limit`, an extra trust anchor, or `unwanted-reply-threshold` (see [Optional Extra Hardening](#optional-extra-hardening)).
*   Three need a malicious DNS server that Unbound asks directly. With DoT it only asks the providers you list. It asks others while it falls back to plain recursion; `forward-first: no` [rules that out](#never-fall-back-to-plaintext). The worst of them, CVE-2026-129515, crashes Unbound when a device on your network sends a query of type `ANY` or `RRSIG` for the attacker's domain. `deny-any: yes` already answers `ANY` queries itself.
*   One (CVE-2026-134909) needs one of your DoT providers to misbehave.

So there is no need to build your own Unbound for this. The newer version comes with a Firewalla update; [check yours](#background-info) from time to time. Details: [Unbound's advisories](https://nlnetlabs.nl/projects/unbound/security-advisories/).

* * *

## User Configuration File

The full, commented config is in [`unbound_custom.conf`](../unbound_custom.conf). Download it from there (see [Installation](#installation)), so it's always the current version.

* * *

## Tests

`tests/run_tests.sh` checks the config and `check_unbound_conf.sh` against a real Unbound in a fake Firewalla tree (any Linux box with `unbound` and `dns-root-data`, otherwise it exits 77 for "skipped"; not needed on the Firewalla).

* * *
