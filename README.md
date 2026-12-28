# sing-box

[![English](https://img.shields.io/badge/English-current-blue?style=flat-square)](README.md)
[![简体中文](https://img.shields.io/badge/%E7%AE%80%E4%BD%93%E4%B8%AD%E6%96%87-switch-lightgrey?style=flat-square)](README.zh-CN.md)

Install the latest stable sing-box on Debian, Ubuntu, or Alpine. Supports systemd, OpenRC, and background mode for containers without an init system.

A single script `sb.sh` installs four inbounds with random credentials and random free ports in `50000-59999`:

| Protocol | Transport | Port |
| --- | --- | --- |
| VLESS + REALITY + XTLS Vision | TCP | random 50000-59999 |
| Hysteria2 | UDP | random 50000-59999 |
| TUIC v5 | UDP | random 50000-59999 |
| Snell v6 | TCP | random 50000-59999 |

The selected ports are shown after installation and reused on re-install.

REALITY, Hysteria2, and TUIC all use `www.npmjs.com` as the SNI. Hysteria2 and TUIC use a self-signed certificate, so clients skip certificate verification.

## Install

```sh
curl -fsSL https://raw.githubusercontent.com/xingkb/sing-box/main/sb.sh -o sb.sh && sh sb.sh
```

The default mode is `64` (client links prefer IPv6, outbound prefers IPv4). Install output includes both IPv4 and IPv6 links when both are available.

`sb.sh` only installs and manages sing-box. Network tuning with the separate [TuneTCP](#tunetcp-network-tuning) script is optional and can be used alongside sing-box.

### Mode

`sh sb.sh <mode>` selects address preferences. The first digit is the preferred address family for client configs and link order; the second digit is the server's outbound/DNS preference, including the REALITY handshake.

| Mode | Client preference | Outbound preference |
| --- | --- | --- |
| `44` | IPv4 | IPv4 |
| `46` | IPv4 | IPv6 |
| `64` (default) | IPv6 | IPv4 |
| `66` | IPv6 | IPv6 |

```sh
sh sb.sh 66        # IPv6 preferred for clients and outbound
sh sb.sh 64 4      # mode 64, output/use IPv4 links only
sh sb.sh 66 6      # mode 66, output/use IPv6 links only
```

The selected mode is saved and reused when no mode argument is given (a fresh install defaults to `64`). Re-running the installer keeps existing credentials and valid ports.

### Address family in link output

By default both IPv4 and IPv6 links are output when both addresses are available, in the order preferred by the mode's first digit:

- omit the `4`/`6` argument: dual-stack output
- `4`: output only IPv4 links
- `6`: output only IPv6 links

Every link remark gets a `-v4` or `-v6` suffix, for example `#hysteria2-v4`, `#reality-v6`.

```sh
SERVER=203.0.113.10 sh sb.sh --show   # override the server address used in links
```

`SERVER=` works with every mode and with `--show` / `--client-config`.

## Usage

```sh
sh sb.sh --show           # print only import links (one per line, dual-stack)
sh sb.sh --show 4         # print only IPv4 import links
sh sb.sh --show 6         # print only IPv6 import links
sh sb.sh --show d         # print the detailed original view (addresses, links, credentials)
sh sb.sh --show d 4       # detailed view, IPv4 only
sh sb.sh --client-config  # write client configs (an install also does this)
sh sb.sh --uninstall      # stop and remove the installation and its firewall rules
```

`--show d` keeps the original output layout: section headers and credentials such as `uuid`, `public key`, `short id`, `sni`, `password`, and `psk` are printed on separate lines. Plain `--show` is intended for scripts and quick copying: it prints only import links / Snell config lines, with no headers or credentials.

## Ports

Ports are not hardcoded. On first install the script picks four distinct, currently unused ports from `50000-59999` using the system RNG and checks `/proc/net/*` for bound ports. Ports are saved in `config.json`; re-installing keeps them when they are still valid. The same ports are used for the service and the firewall rules.

## TuneTCP network tuning

`tunetcp.sh` (based on TuneTCP v3.0.0) is an independent Linux TCP/UDP tuning script included in this repository. It is fully standalone: `sb.sh` does not run it automatically, and you can apply or uninstall it separately from sing-box.

It can be used together with `sb.sh`: install sing-box first, then tune the kernel network stack with the `proxy` profile recommended for proxy servers. The `proxy` profile is tuned by default for cross-border/high-latency links and sing-box `Hysteria2` (QUIC/UDP), and also benefits `TUIC` and `REALITY`/`Snell`:

- auto-detects RTT/jitter/loss (use `-t <client-ip>` or `-r <ms>` to override) and warns when the target is Anycast/inaccurate; the proxy tuning is always applied, and RTT `>= 150 ms` prints an explicit high-latency proxy notice;
- sizes socket buffers to `4x BDP` (capped by RAM tier) instead of `2x`, raises TCP default buffers, and keeps loss-aware TCP retry settings;
- raises UDP per-socket minimum buffers and the `udp_mem` watermark headroom (`6x` max buffer instead of `4x`) for Hysteria2/QUIC and TUIC burst traffic;
- still installs `fq` + BBR, enables ECN/MTU probing, and keeps `balanced` unchanged as the conservative default.

One-line download and apply (recommended `proxy` profile, non-interactive):

```sh
curl -fsSL https://raw.githubusercontent.com/xingkb/sing-box/main/tunetcp.sh -o tunetcp.sh && sh tunetcp.sh -p proxy -y
```

Other common commands:

```sh
sh tunetcp.sh --status                    # read-only status
sh tunetcp.sh --dry-run -p proxy          # preview changes without writing
sh tunetcp.sh -p proxy -y                 # apply tuning (profile: proxy)
sh tunetcp.sh --uninstall                 # restore the pre-change snapshot
```

- Profiles: `balanced` (default in TuneTCP) and `proxy` (recommended for cross-border/high-latency sing-box servers).
- TuneTCP saves a snapshot under `/var/lib/tunetcp/`; `--uninstall` restores the original sysctl values and qdisc.
- Running `sh sb.sh --uninstall` only removes sing-box and does not undo TuneTCP. Run `sh tunetcp.sh --uninstall` separately if needed.

## Firewall and verification

- The script detects and opens the local firewall automatically:
  - **ufw**: `ufw allow <port>/<proto>`
  - **firewalld**: `firewall-cmd --permanent --add-port=<port>/<proto>` + reload
  - **iptables/ip6tables**: INPUT ACCEPT rules tagged `sing-box`; persistence via `netfilter-persistent save` or OpenRC `iptables save` when available
  - Rules added by the script are removed on `--uninstall`, and stale ports are cleaned up if ports change.
- **Outbound SMTP blocking**: when a local firewall is active, the same firewall pass also denies outbound TCP `25`, `465`, and `587`:
  - **ufw**: `ufw deny out 25/tcp`, `ufw deny out 465/tcp`, `ufw deny out 587/tcp`
  - **firewalld**: permanent direct `OUTPUT` DROP rules for TCP ports 25, 465, and 587 (IPv4 and IPv6), applied with reload
  - **iptables/ip6tables**: `OUTPUT` DROP rules tagged `sing-box`; persisted together with the allow rules
  - Set `BLOCK_MAIL_PORTS=0 sh sb.sh` to skip blocking or remove rules previously added by the script. Pre-existing rules are left untouched, and `--uninstall` only removes rules added here.
- If no active local firewall is detected, the script prints a warning with the ports to open and notes that outbound SMTP ports were not blocked. **Cloud security groups / provider firewalls must still be opened manually** for TCP `VLESS_PORT`, UDP `HY2_PORT`, UDP `TUIC_PORT`, TCP `SNELL_V6_PORT`.
- The downloaded sing-box archive is verified against the SHA-256 asset digest from the GitHub Release API before extraction. If the digest cannot be fetched (for example API rate limiting), set a token: `GITHUB_TOKEN=... sh sb.sh`.

## Client configs

Files are written to `/root/sing-box` and contain credentials, so copy them over a secure channel. Re-running the installer keeps the credentials and ports.

| File | Use with |
| --- | --- |
| `clash-pc.yaml` | Clash Verge Rev, Clash Party (Windows, macOS, Linux) |
| `clash-mobile.yaml` | mihomo-based apps (Android, iOS) |
| `singbox-pc.json` | sing-box 1.14+ (Windows, macOS, Linux) |
| `singbox-android.json` | sing-box 1.14+ (Android) |
| `singbox-ios.json` | sing-box 1.14+ (iOS) |
| `egern.yaml` | Egern (Apple devices) |

- Client configs contain a single `server` address: an explicit `4`/`6` argument wins, otherwise the mode's first digit is used, falling back to the other family if needed.
- **Snell v5 was removed**; only Snell v6 is kept. sing-box configs include `snell-v6`. Clash (mihomo) and Egern have no Snell v6 client, so those configs contain the remaining three nodes: `reality`, `hysteria2`, `tuic`.
- The sing-box and Clash configs multiplex REALITY traffic (h2mux with padding), normally over 4 TCP connections at most. Two cases don't get multiplexing:
  - **Egern** has no multiplex option for VLESS, so it opens one TCP connection to the server for every proxied connection.
  - **`vless://` links** have no multiplex field in the [share-link standard](https://github.com/XTLS/Xray-core/discussions/716). After importing one, turn multiplex on in the client yourself (h2mux, padding on). The server accepts connections with or without multiplex.

## License

GPL-3.0. See [LICENSE](LICENSE).
