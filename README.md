# Unbound DoT Custom Configuration for Firewalla

A supplemental Unbound config that enables DNS over TLS (DoT) on your Firewalla, so DNS queries to your upstream resolvers are encrypted. It also hardens Unbound and improves performance.

> Updated for **Unbound 1.26.1**, which Firewalla now ships natively (it was 1.14.0), so building your own Unbound is no longer needed. See [what changed](docs/CONFIGURATION.md#what-changed-for-1261).

> Thanks to [NLnet Labs](https://nlnetlabs.nl/projects/unbound/about/) for Unbound, and to the [DNS Privacy Project](https://dnsprivacy.org/) for the list of public DoT resolvers.

> [!WARNING]
> **AI-assisted config, script and docs.** I used Claude heavily to revise this config, write `check_unbound_conf.sh` and update the docs for Unbound 1.26.1. The quick start tests the config before it goes live; still, try it on a non-production device first if you can.

> [!NOTE]
> Not affiliated with or endorsed by Firewalla. Use at your own risk. DNS traffic between the upstream resolver and the authoritative root servers stays unencrypted, as it does for virtually all DNS setups.

## Quick start

SSH into the Firewalla:

```bash
mkdir -p ~/.firewalla/config/unbound_local/
cd /home/pi
curl -fo check.part https://raw.githubusercontent.com/upmcplanetracker/firewalla-unbound-DoT-config/main/check_unbound_conf.sh && chmod +x check.part && mv check.part check_unbound_conf.sh
curl -fo conf.part https://raw.githubusercontent.com/upmcplanetracker/firewalla-unbound-DoT-config/main/unbound_custom.conf && mv -b conf.part unbound_custom.conf.new
# optional: adjust cache sizes, IPv6 or providers (never run sudo apt upgrade on a Firewalla)
nano unbound_custom.conf.new
./check_unbound_conf.sh --install unbound_custom.conf.new && sudo systemctl restart unbound     # or toggle Unbound off and on in the app
```

`--install` first tests the new file together with everything else in `unbound_local/` on a temporary Unbound, then swaps it in with one rename and keeps the old one as `~/unbound_custom.conf.bak`. If the test fails or the file looks cut off, nothing changes. Updating? This replaces your own settings, so [carry them over first](docs/CONFIGURATION.md#updating). Don't edit the file in `unbound_local/` directly: Firewalla can restart Unbound at any time, and a half-finished edit there stops DNS.

> [!IMPORTANT]
> `unbound_custom.conf` ends with a bare `server:` line, so files that sort after it (for example from [firewalla-huge-blocklists](https://github.com/upmcplanetracker/firewalla-huge-blocklists)) load even without a `server:` line of their own. Files that sort *before* it still need one. See [Include order](docs/CONFIGURATION.md#background-info).

Afterwards, `./check_unbound_conf.sh --status` shows whether Unbound and each DNS-over-TLS server answer. If none of the servers does, DNS still works but unencrypted, and only this tells you.

## Documentation

Everything else is in **[docs/CONFIGURATION.md](docs/CONFIGURATION.md)**:

- [Background: the stock config and include order](docs/CONFIGURATION.md#background-info) and [how it works](docs/CONFIGURATION.md#how-it-works)
- [Installation](docs/CONFIGURATION.md#installation), [config test](docs/CONFIGURATION.md#test-the-config-before-restarting) and [verification](docs/CONFIGURATION.md#verification)
- [Customization](docs/CONFIGURATION.md#customization): IPv6 and choosing DNS servers
- [Memory and cache tuning](docs/CONFIGURATION.md#memory--cache-tuning) and [optional extra hardening](docs/CONFIGURATION.md#optional-extra-hardening)
- [Troubleshooting](docs/CONFIGURATION.md#troubleshooting) and [monitoring](docs/CONFIGURATION.md#monitoring)

## Related Firewalla repos

- [Adding Huge Blocklists to FW via Unbound](https://github.com/upmcplanetracker/firewalla-huge-blocklists)
- [Dashboard of what Unbound blocks, per list and device](https://github.com/upmcplanetracker/firewalla-unbound-blocktop)
- [Replacing FW Timekeeper with NTS via ntpd-rs](https://github.com/upmcplanetracker/ntpd-rs-nts-for-firewalla) and its [dashboard](https://github.com/upmcplanetracker/firewalla-nts-top)
- [Modern-only SSH crypto on Firewalla](https://github.com/upmcplanetracker/firewalla-ssh-hardening)

## Hobby project

I'm a hobbyist. This isn't meant for sale, and I never intend to make money from this repository. No thanks needed: I'm not doing this for attention.
