Unbound DoT Custom Configuration for Firewalla
==============================================

This supplemental configuration enables DNS over TLS (DoT) for your Firewalla device, encrypting DNS queries between your Firewalla and upstream resolvers for improved privacy.  It also hardens Unbound and improves performance.

> **Updated for Unbound 1.26.1** — Firewalla now ships Unbound 1.26.1 natively (it was 1.14.0), so building your own Unbound is no longer needed. This config and README have been revised for that version. See [What changed for 1.26.1](#what-changed-for-1261).

> **Note**: DNS traffic between the upstream resolver and authoritative root servers remains unencrypted—this is standard for virtually all DNS resolutions, regardless of setup.

Background Info
---------------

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

> **⚠️ Include order matters.** The `include:` uses a wildcard, so every file in `unbound_local/` is read in alphabetical order, as if it were pasted onto the end of the stock conf. `unbound_custom.conf` ends inside a `forward-zone:` block. If you also keep blocklist files in `unbound_local/` (e.g. from [firewalla-huge-blocklists](https://github.com/upmcplanetracker/firewalla-huge-blocklists)), **every one of them must start with its own `server:` line**. Otherwise their `local-zone:` lines are parsed as part of the `forward-zone:` and Unbound will not start.

To check which Unbound version you are running (the bundled binary needs its own library folder on the path, which is why running it directly fails with a `libhiredis` error):

    cd /home/pi/.firewalla/run/unbound && LD_LIBRARY_PATH=$PWD ./unbound -V | head -1

* * *

How It Works
------------

This configuration tells Unbound to forward all DNS queries with encryption to trusted DoT resolvers instead of performing plaintext recursive resolution itself. Here's what each part does:

*   **`forward-tls-upstream: yes`** — This is the magic line. It tells Unbound to encrypt every forwarded query using TLS.
*   **`forward-addr: IP@PORT#HOSTNAME`** — These are your upstream DoT servers. The `#HOSTNAME` part is critical—Unbound uses it to validate the server's TLS certificate, ensuring you're actually talking to Cloudflare, Google, Quad9, etc. and not some imposter.
*   **`forward-first: yes`** — Try the DoT forwarders first. If _all_ of them are unreachable (rare, but possible), Unbound falls back to acting as a traditional plaintext recursive resolver. Your internet keeps working. When DoT becomes available again it will switch back to that.

**Smart Server Selection**: Unbound doesn't just pick the first server in the list. It measures response times and automatically routes your queries to the fastest, most reliable server at any given moment.

**DNSSEC**: Firewalla's Unbound already has DNSSEC validation enabled. You don't need to add anything to this config. Verify it's working with:

    dig sigok.verteiltesysteme.net @127.0.0.1 -p 8953
    dig sigfail.verteiltesysteme.net @127.0.0.1 -p 8953
    

The first should return `NOERROR`, the second should return `SERVFAIL`.

* * *

Installation
------------

1.  **SSH** into your Firewalla device
2.  **Create** the configuration directory (if it doesn't exist):
    
        mkdir -p ~/.firewalla/config/unbound_local/
    
3.  **Create** `unbound_custom.conf` in that directory:
    
        # never run sudo apt upgrade as this will break your firewalla
        /home/pi/firewalla/scripts/apt-get.sh install nano
        nano ~/.firewalla/config/unbound_local/unbound_custom.conf
    
4.  **Paste** the contents of [`unbound_custom.conf`](unbound_custom.conf) into the file and save
5.  **Test** the config before going live (see [Test the Config Before Restarting](#test-the-config-before-restarting))
6.  **Restart** Unbound:
    
        sudo systemctl restart unbound
    
    Or toggle Unbound off/on in the Firewalla app

* * *

Test the Config Before Restarting
---------------------------------

Firewalla does not ship `unbound-checkconf`, but you can do the same check by starting a throwaway second Unbound in the foreground on a spare port. It reads the full stock conf and every file in `unbound_local/` exactly as the real one will, and doesn't touch the running resolver:

    cd /home/pi/.firewalla/run/unbound
    sed -e 's/^\s*port: 8953/    port: 18953/' \
        -e 's|unbound.pid|unbound-test.pid|' \
        -e 's/control-enable: yes/control-enable: no/' \
        unbound.conf > /tmp/unbound-test.conf
    LD_LIBRARY_PATH=$PWD timeout 10 ./unbound -d -c /tmp/unbound-test.conf; echo "exit=$?"

*   **Good:** no error output; it runs until `timeout` stops it after 10 seconds → `exit=124` (Unbound logs to syslog, so you won't see a startup message here)
*   **Bad:** prints the file and line number of the error right away → `exit=1`

While it runs you can query it from a second SSH session: `dig example.com @127.0.0.1 -p 18953`.

* * *

Verification
------------

Check that Unbound is running:

    sudo systemctl status unbound

To see detailed query activity (temporary):

1.  Change `verbosity: 1` to `verbosity: 4` in `unbound_custom.conf`
2.  Restart Unbound
3.  Browse websites and check logs: `sudo journalctl -u unbound -f`
4.  Reset verbosity to `1` (or comment it out) when done

* * *

Customization
-------------

### IPv6 Configuration

**IPv6 is enabled by default in the stock conf file but the IPv6 resolvers are commented out**. If your network supports IPv6:

1. Uncomment the IPv6 `forward-addr` entries for your chosen providers
2. Restart Unbound

**Important**: Leave `prefer-ip4: no` as-is. The stock conf file already has `prefer-ip6: no`.  When both are set to `no`, Unbound will use the fastest performing DNS server regardless of protocol. If you set one to `yes`, Unbound will stubbornly prefer that protocol even when the other is performing better—which can actually hurt performance.

**If you don't have IPv6**, you don't need to change anything. Don't uncomment the IPv6 servers without working IPv6 — Unbound will waste time timing out on them.

### Adding/Removing DNS Servers

Edit the `forward-addr` lines to use your preferred DoT providers. Format: `IP_ADDRESS@PORT#SERVER_HOSTNAME`

Additional providers:

*   **Control-D**: `76.76.2.0@853#dns.controld.com` / `76.76.10.0@853#dns.controld.com`
*   **NextDNS**: `45.90.28.0@853#dns.nextdns.io` / `45.90.30.0@853#dns.nextdns.io`

More servers: [DNS Privacy Project](https://dnsprivacy.org/public_resolvers/#dns-over-tls-dot)

* * *

Memory & Cache Tuning
---------------------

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
| 3 | Increase in steps, restarting Unbound each time |
| 4 | After a few days, check Unbound's actual usage: `ps -o rss,cmd -C unbound` (RSS is in KB) |

> **⚠️ Important**: Always monitor memory usage after changes while generating network traffic. If Firewalla starts swapping or services restart, step back down.

* * *

Optional Extra Hardening
------------------------

These are **not** in `unbound_custom.conf` by default. Add any you want to the `server:` section, then [test the config](#test-the-config-before-restarting).

    # Cross-check: if this many unexpected replies arrive, Unbound assumes a
    # cache-poisoning attempt and flushes its caches. Caveat: a flush on a
    # busy network briefly costs you every cached answer.
    unwanted-reply-threshold: 10000

    # Use DNSSEC NSEC/NSEC3 records to answer for names that provably don't
    # exist without asking upstream again. Fewer queries leave the box.
    aggressive-nsec: yes

    # Track more upstream servers' RTT/EDNS data. Costs a little memory.
    infra-cache-numhosts: 10000

**Settings removed from earlier versions of this config and why** (don't add them back):

| Setting | Why it was removed |
|---------|--------------------|
| `harden-referral-path: yes` | Marked experimental and off by default in Unbound's docs. It adds extra queries to authoritative servers and can cause SERVFAILs, which hurts most on the recursive fallback path. |
| `so-reuseport: yes` | Does nothing with Firewalla's `num-threads: 1`. |
| `qname-minimisation: yes`, `harden-below-nxdomain: yes`, `jostle-timeout: 200` | Already Unbound's defaults in 1.26.1, so setting them changes nothing. |

* * *

Troubleshooting
---------------

### Unbound Won't Start

If Unbound fails after configuration changes, move the custom file out of the include path (this keeps any blocklist files you have):

    mv ~/.firewalla/config/unbound_local/unbound_custom.conf ~/unbound_custom.conf.bak
    sudo systemctl restart unbound

If it still fails, check that every remaining file in `unbound_local/` starts with `server:` (see the include-order note above). As a last resort, `rm -R ~/.firewalla/config/unbound_local/*` restores the default Firewalla configuration, **including removing your blocklists**.

Then run the [config test](#test-the-config-before-restarting) to find the line that's breaking it.

### Verify DoT is Working

    # Unbound should hold TLS connections to your forwarders on port 853
    dig google.com @127.0.0.1 -p 8953 > /dev/null
    sudo ss -tnp state established '( dport = :853 )'

    # Verify no DNS leaks to your ISP: the answer should be an address
    # belonging to Cloudflare/Google/Quad9, not your ISP
    dig +short whoami.akamai.net @127.0.0.1 -p 8953
    
* * *

Monitoring
----------

To see the top 40 blocks over the past week: `sudo journalctl -u unbound --since "7 days ago" --no-pager | grep always_null | awk '{for(i=1;i<=NF;i++) if($i=="info:") print $(i+1)}' | sort | uniq -c | sort -nr | head -n 40`

To see the top 20 blocks over the past 24 hours: `sudo journalctl -u unbound --since "24 hours ago" --no-pager | grep always_null | awk '{for(i=1;i<=NF;i++) if($i=="info:") print $(i+1)}' | sort | uniq -c | sort -nr | head -n 20`

To watch blocks live: `sudo journalctl -u unbound -f -o cat | grep --line-buffered always_null` or `sudo journalctl -u unbound -f -o cat | grep --line-buffered -v "Empty markkey"`


* * *

What Changed for 1.26.1
-----------------------

*   Firewalla now ships Unbound **1.26.1** natively (previously 1.14.0, from 2021). That's five years of DNSSEC, DoT and security fixes, so building your own Unbound is no longer necessary.
*   The stock conf shown above is the one shipped with 1.26.1.
*   1.26.1 changes one default: `val-clean-additional` is now off. This config doesn't set it, so there's nothing to do.
*   `unbound_custom.conf` was trimmed: `harden-referral-path` and `so-reuseport` were removed, settings that are already defaults were dropped, `hide-identity`/`hide-version` were added, and `serve-expired` now has limits (`serve-expired-ttl`, `serve-expired-client-timeout`). See [Optional Extra Hardening](#optional-extra-hardening) for the reasons.
*   Added a config test, an include-order warning for blocklist users, and RAM-based cache guidance.

* * *

User Configuration File
-----------------------

The full, commented config is in [`unbound_custom.conf`](unbound_custom.conf). Copy it from there, so it's always the current version.

* * *

Disclaimer
----------

Not affiliated with or endorsed by Firewalla. Use at your own risk. Testing on a non-production device first is recommended.

If you are interested in this you may also be interested in my other Firewalla/Unbound repos-
- [Adding Huge Blocklists to FW via Unbound](https://github.com/upmcplanetracker/firewalla-huge-blocklists)
- [Replacing FW Timekeeper with NTS via ntpd-rs](https://github.com/upmcplanetracker/ntpd-rs-nts-for-firewalla)
