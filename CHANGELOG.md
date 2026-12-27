# Changelog

All notable changes to this project are documented here.
The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/)
and the project follows [Semantic Versioning](https://semver.org/).

**How releases work:** add your entry under `Unreleased` in the same pull
request as the change. When you want to publish, rename `Unreleased` to
`## [x.y.z] - YYYY-MM-DD` (and add a fresh, empty `Unreleased` above it).
Merging that pull request builds and publishes the release, using the section
as the release notes. Merges without a new version heading do not release.

## [Unreleased]

### Added

- Optional `WAN_IP4_EXTRA` (space-separated IPv4 addresses): further addresses of the ISP block, added to the WAN interface in netplan with `WAN_IP4_PREFIXLEN`. Entries are validated in `setup.sh` and checked by `scripts/verify.sh`. Empty by default, so existing setups render unchanged; no firewall or NAT rule uses these addresses.
- Optional group-aware tunnel gateway (`GW_ENABLE`, off by default, independent of the `VPN_*` section with its own interface, subnet and port). The firewall accepts the tunnel handshake only on one WAN address (`GW_WAN_IP`, which may be the primary address or one of `WAN_IP4_EXTRA`), never forwards or NATs peers to the WAN, and sorts peers into the `gw_admin_peers` and `gw_user_peers` nftables sets (filled from `GW_PEERS_DIR/*.nft` and at runtime). Admin peers get SSH to the router, the LAN and every service published on the router address; user peers only the `GW_USER_TCP_PORTS` there; everything else from the tunnel is dropped before the Docker accepts. dnsmasq answers on the tunnel interface. With the gateway disabled, the rendered files are byte-identical to before; `selftest.sh` checks that.

### Security

- Firewall: remove the stateless `WAN -> LAN` accept rules (any TCP ACK, all UDP, ICMP) from the `forward` chain. They let unsolicited packets reach the LAN from the WAN segment, with NAT as the only protection. Return traffic of NATed flows is still accepted through the `ct state` rule, and unsolicited WAN-to-LAN traffic now falls through to the drop policy (DNAT'd flows are unaffected).
- Firewall: drop bogon source addresses arriving on the WAN in the `forward` chain too, not only in `input`.

## [0.5.0] - 2026-11-23

### Added

- `addons/homerouter-vpn` skeleton: re-brandable VPN service container with health and brand endpoints, plus an optional WireGuard firewall section (`VPN_ENABLE`, off by default; peers cannot reach the LAN unless `VPN_TO_LAN=1`).
- `homerouter-vpn` peer API: Bearer-token protected peer create/list/delete with an address pool, persisted peer list, `wg` and in-memory backends, OpenAPI spec and Bruno collection.
- `homerouter-vpn` Authentik SSO: OIDC sign-in (authorization code with PKCE), group gating, self-service peers per user with limits and optional expiry, and a reconciler that revokes peers when an account is disabled or leaves the group.
- `homerouter-vpn` portal: embedded brandable web page to sign in, add and remove devices, with one-time `.conf` download and QR code (strict CSP, no inline code).
### Fixed

- Fix dnsmasq (DNS/DHCP) not starting on boot. The nftables drop-in ordered nftables `After=docker.service`, which created an ordering cycle (nftables → docker → nss-lookup → dnsmasq → network-online → network-pre → nftables) that systemd broke by deleting jobs. The ordering is removed (nftables already loads before Docker); the retry policy stays.

## [0.4.2] - 2026-10-20

- Add a default-off, subnet-scoped exception for a Docker reverse proxy to reach one host TCP service port.
- Fix DeClean's toolbar popup collapsing to Chrome's initial narrow viewport by giving the popup document a stable intrinsic width.
- Simplify DeClean's popup to status, setup and a single Clean action; run saved cache-only presets immediately while retaining confirmation for risky cleanup.
- Style DeClean to match the original proxy extension, with a dark neon default and distinct inactive, active, clearing and approval-pending states.
- Add DeClean (Developer Cleaner), a standalone, default-off extension POC with cleanup presets, per-type origin rules, confirmation, opt-in automation, settings sync and an About section explaining its name.
- Add proxy-router and proxy-extension addons under `addons/`.
- Add an independent standard-library Go HTTP/CONNECT proxy with `/vpnadm` and a user-management API.
- Add versioned REST CRUD, optional Bearer-token service auth, OpenAPI/Bruno docs, and a host-path overview for proxy data.
- Add a browser-readable API reference while preserving the OpenAPI YAML download.
- Fix proxy-user create feedback, guard against duplicate submissions, and report duplicate usernames as HTTP 409.
- Add INFO/WARNING/ERROR/DEBUG traffic logs with persistent admin/API log-level control.
- Show live in-flight proxy users and connections in the admin overview and user list.
- Let the extension request server-side closure of a proxy user's in-flight connections on explicit disconnect.
- Bind-mount proxy user data at `/opt/stacks/proxy-data` and preserve the existing user store during migration.
- Retain upstream GOST attribution; replace the vendored GOST implementation with Homerouter-owned proxy code.
- Bump the proxy extension to `1.3.9`, verify credentials independently of Chrome's auth cache, and request server-side tunnel closure on disconnect.
- Add `/api/v1/proxy/verify` for direct HTTPS proxy-credential verification.
- Organize the proxy admin interface into English user, logging, and API views; remove the duplicate credential-verification path from OpenAPI.
- Add connected-state toolbar icon variants and automated, versioned proxy-extension ZIP releases.
- Persist interface role names by matching WAN, LAN, and Wi-Fi devices by MAC.

## [0.4.1] - 2026-09-04

### Fixed

- `dnsutils` was reported as missing on every run: it is a transitional package
  on recent Ubuntu releases, so dpkg never considers it installed. The presence
  of `dig` is checked instead, and `bind9-dnsutils` is installed when available.

## [0.4.0] - 2026-09-04

### Added
- `DOCKER_COMPAT` for boxes that also run Docker: forward rules for `docker0`
  and `br-*` bridges, so container traffic is not caught by the drop policy.
  `setup.sh` detects a running Docker daemon, warns when the option is off, and
  restarts Docker after loading the ruleset so it can reinstall its own chains.

### Fixed

- Wrong copyright holder in `LICENSE`.

### Changed

- Documented that the spare `enp5s0f*np*` interfaces are SFP/SFP+ cage ports,
  which stay `NO-CARRIER` until a transceiver is fitted.

## [0.3.1] - 2026-09-04

### Fixed

- A broken third-party apt repository no longer aborts the installation:
  `apt-get update` failures are reported as a warning and the install continues
  with the package lists already on disk.

## [0.3.0] - 2026-09-04

### Added

- `CONTRIBUTING.md` covering the development workflow, release process and an
  operational handover section for whoever runs the box.

### Changed

- `install.sh` installs the runtime packages, since it always runs while the box
  still has its original internet connection. `setup.sh` keeps the same logic as
  a fallback, so a deploy after the uplink has been reconfigured no longer
  depends on `apt`. Opt out with `--no-packages`.

## [0.2.0] - 2026-09-04

### Added

- `CHANGELOG.md`, which now drives releases: the newest version heading decides
  the tag, and its section becomes the release notes.
- `scripts/changelog.sh` for reading and validating the changelog, wired into CI.

### Changed

- Releases are published when a merge introduces a new version heading instead
  of on every merge to `main`.

## [0.1.5] - 2026-09-04

### Added

- Optional server/DMZ segment: a separate layer-2 network (default
  `10.10.20.0/24` on `br1`) for self-hosted services, enabled with `SRV_ENABLE=1`.
- Per-segment DHCPv4, SLAAC/RA and DNS options in dnsmasq, tagged so settings
  never leak between segments.
- Firewall policy for the new segment: outbound and LAN-to-server traffic is
  allowed, server-to-LAN is blocked unless `SRV_TO_LAN=1`, and the router only
  answers DNS/DHCP/ping there.
- Dedicated SNAT for the server segment via the secondary WAN address, so hosted
  services get their own public identity.
- `verify.sh` checks for the server bridge, its uplink and the isolation rule.

### Changed

- Default LAN moved from `192.168.1.0/24` to `10.10.10.0/24`.
- `selftest.sh` renders and validates both segment states on every run.
- Port-forwarding examples now target the server subnet.

## [0.1.4] - 2026-09-04

### Added

- Branch ruleset for `main` tracked as code: pull request required, CI must pass,
  force-push and deletion blocked.

## [0.1.3] - 2026-09-04

### Added

- `ci` workflow: ShellCheck, template rendering, `nft --check`, `dnsmasq --test`,
  netplan YAML parsing and a guard against committed site-specific values.
- `release` workflow: builds a versioned tarball with `SHA256SUMS` and publishes
  a GitHub release.
- `install.sh` bootstrap installer with checksum verification, for the
  `curl | sudo bash` one-liner.
- `scripts/selftest.sh` for running the same validation locally.

### Fixed

- ShellCheck findings in `setup.sh`, `scripts/lib.sh` and `scripts/selftest.sh`.

## [0.1.2] - 2026-09-04

### Added

- Initial release: Ubuntu 24.04 LTS router and Wi-Fi access point.
- Netplan WAN with up to three static IPv4 addresses plus static IPv6, and a LAN
  bridge for cable and Wi-Fi clients.
- hostapd access point with WPA2/WPA3 mixed mode or WPA3-only.
- dnsmasq DNS cache, DHCPv4 and IPv6 router advertisements.
- nftables stateful firewall with default-drop input/forward, IPv4 NAT and
  commented port-forwarding examples.
- Idempotent `setup.sh` with `--dry-run`, `--no-apply` and `--verify`, backups of
  every replaced file, and `scripts/verify.sh` health checks.
- All site-specific values moved to a git-ignored `.env`; the repository ships
  only templates.
