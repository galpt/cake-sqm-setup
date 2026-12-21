# CAKE SQM Setup Script

Interactive helper to install and configure CAKE (Common Applications Kept Enhanced) on a Linux interface. The script detects network interfaces, can create an IFB device for inbound shaping, and applies recommended CAKE options for low-latency, fair sharing. It runs on regular Linux distributions (systemd) and on OpenWrt routers (procd).

---

## Table of Contents
- [Status](#status)
- [Features](#features)
- [Requirements](#requirements)
- [Usage](#usage)
- [Examples](#examples)
- [Design Notes](#design-notes)
- [Limitations & Next Steps](#limitations--next-steps)
- [Contributing](#contributing)
- [License](#license)

## Status
- Stable interactive script that detects interfaces and applies CAKE with optional boot-time persistence on both regular Linux and OpenWrt.

## Features
- Shows the detected platform at start-up (`[OpenWrt detected]` or `[standard Linux detected]`) and which persistence backend will be used.
- Auto-detects network interfaces (hides helper devices like IFB).
- Detects existing CAKE qdiscs and offers to replace them.
- Creates `ifb-<iface>` for inbound shaping and redirects **all** ingress traffic (IPv4 and IPv6) to it.
- Finds and cleans up IFB devices created by other tools, e.g. `ifb4<iface>` from OpenWrt `sqm-scripts` / vendor SQM pages.
- Desktop / Router mode — uses `flows` for desktop (VPN-safe) or `dual-srchost`/`dual-dsthost` for router deployment.
- RTT preset choice — `oceanic` (300 ms) or `internet` (100 ms).
- Optional persistence — CAKE survives reboots (systemd on Linux; init script + hotplug handler on OpenWrt, also preserved across firmware upgrades).
- On OpenWrt, offers to disable an enabled `sqm-scripts` queue on the same interface so it cannot override CAKE.
- `--remove <iface>` cleanup with persistence warning.
- `--restore <iface>` non-interactive restore from saved config.
- `--unpersist <iface>` cleanly removes all persistence artifacts.

## Requirements
- Linux with bash 4.4 or newer
- iproute2 (`ip`, `tc`) with CAKE support, plus the `sch_cake` and `ifb` kernel modules
- Optional: `ethtool` / `iw` for autodetecting link speed
- Persistence: systemd (regular distributions) or OpenWrt procd

On OpenWrt, install the packages first:

```bash
# For OpenWrt v24.x and older
opkg update
opkg install bash ip-full tc-tiny kmod-sched-cake kmod-ifb

# For OpenWrt v25.x and newer
apk -U add bash ip-full tc-tiny kmod-sched-cake kmod-ifb
```

No other non-BusyBox tools (such as coreutils `paste`) are needed.

## Tested on
- **CachyOS x86_64** (systemd), kernel 7.3 — Lenovo IdeaPad Gaming 3 15ARH7.
- **OpenWrt 21.02** (procd, BusyBox, bash 5.1 on musl), kernel 5.4 — GL.iNet GL-MT3000 with GL `sqm-scripts` / SQM UI installed, WAN `eth0`, 300/300 Mbit.

Verified on: 16 Dec 2026.

## Install / Run
1. Make executable:

```bash
chmod +x cake-sqm-setup.sh
```

2. Run interactively (root required; on OpenWrt you are usually root already):

```bash
sudo ./cake-sqm-setup.sh
```

3. Remove CAKE from an interface (cleanup):

```bash
sudo ./cake-sqm-setup.sh --remove eth0
```

4. Restore CAKE from saved config (run automatically at boot when persistence is enabled):

```bash
sudo ./cake-sqm-setup.sh --restore eth0
```

5. Remove persistence (disable boot-time restore + delete saved config):

```bash
sudo ./cake-sqm-setup.sh --unpersist eth0
```

## Usage (interactive)
- The header shows the detected platform and persistence backend, for example:

  ```
  Platform   : OpenWrt 21.02-SNAPSHOT r15812+934-46b6ee7ffc  [OpenWrt detected]
  Persistence: OpenWrt procd (/etc/init.d/cake-sqm + /etc/hotplug.d/iface/99-cake-sqm)
  ```

- The script shows detected interfaces (hiding IFB helper devices).
- Select the interface number to configure (choose the physical WAN/egress if possible).
- Provide upload/download rates (examples: `10M`, `800k`, `1G`, `auto`, `unlimited`). You can also type the rate directly at the `[Y/n]` prompt.
  - `auto` reads the interface's physical link speed using `ethtool` or `iw` (on a WAN port this is the port speed, not your plan's speed).
  - `unlimited` installs CAKE without a bandwidth shaper.
- Choose **Desktop** (uses `flows` — recommended for VPN users) or **Router** (uses `dual-srchost`/`dual-dsthost`).
- Choose the **RTT preset**:
  - **oceanic** (300 ms, default) — tolerant of long intercontinental paths. Recommended when sites without a CDN load very slowly or time out with `internet`, e.g. academic sites hosted in Japan reached from an Indonesian ISP.
  - **internet** (100 ms) — tighter latency control; best when most traffic is nearby or served from CDNs.
- On OpenWrt, if `sqm-scripts` is enabled for the same interface, the script offers to disable it.
- Confirm to apply changes — the script replaces qdiscs atomically.
- Optionally make the configuration persistent across reboots.

## Examples
- Configure `eth0` in router mode, egress at 300 Mbit, ingress at 300 Mbit, `oceanic`, with persistence:

```bash
sudo ./cake-sqm-setup.sh
# choose interface 'eth0'
# upload: 300M
# download: 300M
# select deployment mode: 2 (router)
# select RTT preset: 1 (oceanic)
# proceed: Y
# persist across reboots: Y
```

- Configure `eth0` in desktop mode (uses `flows` — VPN-safe) with tight latency control:

```bash
sudo ./cake-sqm-setup.sh
# choose interface 'eth0'
# upload: 10M
# download: 50M
# select deployment mode: 1 (desktop)
# select RTT preset: 2 (internet)
# proceed: Y
```

- Remove CAKE and cleanup IFB for `wlan0`:

```bash
sudo ./cake-sqm-setup.sh --remove wlan0
```

- Restore CAKE from saved config (non-interactive, used at boot):

```bash
sudo ./cake-sqm-setup.sh --restore wlan0
```

- Disable boot-time restore and delete saved config:

```bash
sudo ./cake-sqm-setup.sh --unpersist wlan0
```

## Design Notes
- CAKE options used by default, per deployment mode (`<rtt>` is `oceanic` or `internet`; `<memlimit>` defaults to `32mb`):

  **Desktop mode** (uses `flows` — hashes per-flow, VPN-safe):
  - Egress:  `<rtt> diffserv4 conservative flows split-gso nonat nowash memlimit <memlimit>`
  - Ingress: `ingress <rtt> diffserv4 conservative flows split-gso nonat nowash memlimit <memlimit>`

  **Router mode** (uses `dual-srchost` / `dual-dsthost` — per-host flow accounting):
  - Egress:  `<rtt> diffserv4 conservative dual-srchost split-gso nat nowash memlimit <memlimit>`
  - Ingress: `ingress <rtt> diffserv4 conservative dual-dsthost split-gso nat nowash memlimit <memlimit>`

  All three modes hash the full 5-tuple (src IP, dst IP, proto, src port,
  dst port) for queue assignment. The difference is that `dual-srchost` and
  `dual-dsthost` additionally track per-host flow counts to ensure fairness
  between different LAN clients — ideal for router deployments.

  `flows` is required when a VPN (e.g. WireGuard) is in use. Since Linux 5.7,
  the kernel can compute the flow hash on the inner packet *before* encryption
  and preserve it for the outer qdisc. However, this only works in `flows`
  mode — the host-tracking modes need to dissect the outer (encrypted) header
  and are incompatible with hash preservation. As CAKE maintainer Toke
  Høiland-Jørgensen [explains](https://blog.lucid.net.au/2021/12/12/linux-tc-cake-notes/):
  *"all of 'srchost', 'dsthost', 'hosts', 'dual-srchost', 'dual-dsthost' and
  'triple-isolate' will do host-based hashing which is not compatible with
  preserving the hash from inside wireguard."*

  `conservative` compensates for ATM framing (`atm overhead 48`), so measured
  throughput on Ethernet/fibre links ends up roughly 10–15% below the configured rate.

- **RTT presets:** CAKE's AQM uses the RTT to decide how long a queue may stay
  above target before it starts dropping or marking. `internet` (100 ms) reacts
  quickly and keeps queues short. On long paths (for example Indonesia → Japan to
  servers without a CDN) that can cut TCP's congestion window before it has grown,
  so transfers stall. `oceanic` (300 ms) gives such flows time to ramp up and costs
  only a little latency.

- **Memory limit:** `memlimit` caps how many bytes CAKE may buffer per direction
  before it drops; it is a ceiling, not a reservation, so CAKE allocates only as
  packets actually queue. It defaults to `32mb` and is set at setup time (empty
  input keeps the default), which lets memory-constrained routers lower it, for
  example to `8mb`. At a given shaped rate the working set stays near the
  bandwidth-delay product, well below the cap, which mainly bounds pathological
  bursts rather than steady use.

- **IFB discovery:** the script reads the interface's ingress filters to find the IFB
  it actually redirects to, whatever tool created it. When ingress is reconfigured or
  removed, it also deletes leftovers known to belong to the interface (`ifb-<iface>`,
  and `ifb4<iface>` from OpenWrt `sqm-scripts`). It only ever deletes devices of kernel
  type `ifb` that no other interface still redirects to. When `ifb-<iface>` would exceed
  the 15-character interface-name limit, the IFB is named `ifbh-<8 hex digits>` (an
  FNV-1a hash of the interface name).
- The ingress redirect uses `protocol all`, so IPv6 downloads are shaped as well as IPv4.
- IFS is intentionally restricted to newline+tab to avoid accidental word-splitting; the script handles array expansions safely.
- **Persistence:** the configuration is saved to `/etc/cake-sqm/<iface>.conf`. The file
  is parsed and validated, never sourced. Configs written by older versions, which have
  no `RTT_PRESET` or `MEMLIMIT` line, restore with `oceanic` and `32mb` respectively.
  A copy of the script is installed to a
  fixed path, so boot-time restore does not depend on where the repository was cloned.
  Restores take a per-interface lock, so a boot restore and a hotplug restore cannot overlap.
  - **systemd** (regular distributions): copy at `/usr/local/sbin/cake-sqm-setup`, oneshot
    unit `cake-sqm-restore@<iface>.service` started after `network-online.target`. It
    waits up to 30 seconds for the interface to appear, so it also works for wireless
    interfaces that connect later in boot.
  - **OpenWrt procd**: copy at `/usr/sbin/cake-sqm-setup`, init script
    `/etc/init.d/cake-sqm` (START=99) for boot, and hotplug handler
    `/etc/hotplug.d/iface/99-cake-sqm`. The handler re-applies CAKE whenever the
    configured device comes up, which covers PPPoE and other devices that are recreated
    on reconnect. These files are listed in a marked block in `/etc/sysupgrade.conf`, so
    they survive firmware upgrades. `--unpersist` removes exactly that block.
  - Restore output goes to the system log on OpenWrt (`logread | grep cake-sqm`) and to
    the journal under systemd.
- **OpenWrt SQM coexistence:** `sqm-scripts` (and GL.iNet's SQM page, which drives it)
  re-applies its own shaping on every interface-up event. If it is enabled for the
  selected interface, the script offers to set `enabled=0` on those `uci sqm` sections
  and stop it on that interface. It never changes them without asking.
- **Code structure:** functions are grouped by responsibility into namespaces such as
  `Bandwidth::`, `Ifb::`, `Cake::`, `Shaper::`, `Config::`, `Persistence::` and `Ui::`.
  `_`-prefixed members are private. Persistence backends are classes: `SystemdPersistence`
  and `ProcdPersistence` extend the abstract `PersistenceBackend`. They are called through
  a small `send` dispatcher that resolves methods along the inheritance chain. The base
  class owns the install/uninstall sequence; each backend implements its hooks.

## Limitations & Next Steps
- Non-interactive flags (`--remove`, `--restore`, `--unpersist`) are available; full CLI automation (e.g. `--apply <iface> --bandwidth 10M`) is a future enhancement.
- Hardware flow offloading (e.g. MediaTek HNAT) bypasses qdiscs. Keep it disabled on interfaces shaped with CAKE.

## Contributing
- Open an issue or PR with improvements or platform-specific fixes.
- Run the script locally and add tests for additional distributions.

## License
MIT
