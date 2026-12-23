# CaptureOnBridge

Turn a small two-port Linux box into a **transparent inline tap**: a bridge
between two ports that passes all traffic (including STP, LLDP, CDP, 802.1X),
and mirrors every forwarded frame to a Wireshark PC as **TZSP** over UDP.

Built and tested on a **FriendlyElec NanoPi R5S** (RK3568, 1x 1G + 2x 2.5G
RTL8125B) running **Armbian 26.11 Debian 13 "trixie", kernel 6.18**
(systemd-networkd via netplan). Anything with two bridgeable ports and a third
port for management/mirror output should work.

Hardware and OS links:

- [NanoPi R5S product page (FriendlyElec)](https://www.friendlyelec.com/index.php?route=product/product&product_id=287)
- [NanoPi R5S wiki (FriendlyElec)](https://wiki.friendlyelec.com/wiki/index.php/NanoPi_R5S)
- [Armbian for NanoPi R5S](https://armbian.com/boards/nanopi-r5s)

```
  host A ──── lan1 ┐            ┌ lan2 ──── host B         (tapped link)
                   └── br0 ─────┘
                        │  (mgmt IPs on br0)
                   tzsp-mirror ── wan1 ──► Wireshark PC (UDP 37008)
                        └─ or, if wan1 is not connected: back out through
                           br0 across the tapped link ("bump in the wire")
```

The TZSP stream follows the routing table: out the management port when it is
connected, otherwise through the bridge itself.

Also included: a MikroTik **MNDP announcer** (so the box shows up in Winbox
neighbors with its IPv4/IPv6 addresses) and an **lldpd** config that sends LLDP
and CDP on all ports, advertising every management address.

**x86-64 PCs with two NICs:** [`x64-setup/`](x64-setup/) has a one-shot
provisioning script for Debian 13 that builds the same tap without a separate
management port (both NICs bridged, management addresses on `br0`), plus the
backports kernel, capture tools and non-root capture.

## Contents

| Path | Installs to | Purpose |
|---|---|---|
| `network/05-br0.netdev` | `/etc/systemd/network/` | Bridge: STP off, forward delay 0, multicast snooping off, `GroupForwardMask=0xfff8` |
| `network/05-br0-ports.network` | `/etc/systemd/network/` | Enslave `lan1`/`lan2`, no addresses; networkd's own LLDP sender off (`EmitLLDP=no`) because lldpd sends LLDP/CDP on these ports |
| `network/05-br0.network` | `/etc/systemd/network/` | Mgmt addressing on `br0`: DHCPv4 (metric 200) + IPv6 link-local |
| `network/05-br0.network.d/10-no-ipv4.conf.disabled` | `/etc/systemd/network/05-br0.network.d/` | Optional drop-in: no IPv4 (DHCP off) on `br0` (inactive until renamed to `.conf`) |
| `network/05-wan1.network` | `/etc/systemd/network/` | Management port: DHCP (metric 100) + fixed **emergency address `192.168.0.196/24`**, kept even without link |
| `sbin/tzsp-mirror` | `/usr/local/sbin/` | TZSP mirror (Python 3, stdlib only) |
| `systemd/capture-offloads.service` | `/etc/systemd/system/` | At boot, turns GRO/GSO/TSO/VLAN offload off on `lan1`/`lan2` so every capture (tcpdump or the mirror) sees one packet per wire frame, VLAN tags in-band |
| `systemd/tzsp-mirror.service` | `/etc/systemd/system/` | Runs the mirror (also turns the offloads off on start, and leaves them off when it stops) |
| `etc/default/tzsp-mirror` | `/etc/default/` | Collector IP, capture interfaces, egress interface |
| `etc/sysctl.d/90-tzsp-mirror.conf` | `/etc/sysctl.d/` | `net.core.rmem_max` so the 32 MB capture buffer is honoured |
| `etc/sysctl.d/90-capture-on-bridge-routing.conf` | `/etc/sysctl.d/` | `ignore_routes_with_linkdown`: an unplugged `wan1` stops attracting traffic, so routing (and TZSP) falls back to `br0` |
| `sbin/mndp-announce` | `/usr/local/sbin/` | MNDP announcer (IPv4 broadcast + IPv6 `ff02::1`) |
| `sbin/l2-neighbors` | `/usr/local/sbin/` | Neighbor listener: MNDP, LLDP and CDP in one table, with IPv4 and IPv6 |
| `systemd/mndp-announce.service` | `/etc/systemd/system/` | Runs the announcer on `wan1 br0` |
| `etc/default/lldpd`, `etc/lldpd.d/local.conf` | `/etc/default/`, `/etc/lldpd.d/` | LLDP + CDP on `wan1`, `lan1`, `lan2`, all management addresses |

Both services run as a `DynamicUser` with only `CAP_NET_RAW`.

## Install

```sh
sudo apt install ethtool lldpd python3 tcpdump

# bridge + management port
sudo install -m 644 network/05-br0.netdev network/05-br0.network \
    network/05-br0-ports.network network/05-wan1.network /etc/systemd/network/
# 05-wan1.network overrides netplan's DHCP config for wan1 (05-* sorts first).
# Armbian's netplan file matches "lan*" with DHCP, which would win over the
# bridge config: remove the "all-lan-interfaces" block from
# /etc/netplan/10-dhcp-all-interfaces.yaml, then:
sudo netplan generate
sudo systemctl restart systemd-networkd     # bridge settings apply at creation

# mirror
sudo install -m 755 sbin/tzsp-mirror sbin/mndp-announce sbin/l2-neighbors /usr/local/sbin/
sudo install -m 644 systemd/*.service /etc/systemd/system/
sudo install -m 644 etc/default/tzsp-mirror etc/default/lldpd /etc/default/
sudo install -m 644 etc/sysctl.d/90-tzsp-mirror.conf \
    etc/sysctl.d/90-capture-on-bridge-routing.conf /etc/sysctl.d/
sudo install -m 644 etc/lldpd.d/local.conf /etc/lldpd.d/
sudoedit /etc/default/tzsp-mirror           # set TZSP_COLLECTOR
sudo sysctl --system
sudo systemctl daemon-reload
sudo systemctl enable --now capture-offloads mndp-announce
sudo systemctl restart lldpd
sudo systemctl start tzsp-mirror            # or enable --now to run at boot
```

Adjust `05-wan1.network` (emergency address) and interface names to your box.
If you are connected over `wan1` while applying network changes, arm a
rollback first, e.g.
`sudo systemd-run --on-active=180 --unit=net-rollback <restore command>`, and
stop `net-rollback.timer` once you can still log in.

### Management addressing: bridge vs. management port

`br0` and `wan1` are independent and normally sit on **different networks**:

| Interface | Addresses | Use |
|---|---|---|
| `wan1` (management port) | DHCP + **`192.168.0.196/24`** (always present) + IPv6 link-local | Normal management; emergency access by plugging a laptop with a `192.168.0.x/24` address straight into `wan1` |
| `br0` (bridge) | DHCP from the tapped network + IPv6 link-local | Reach the box from the tapped network when `wan1` is not connected |

Both are advertised by LLDP/CDP and MNDP (see below), so the box can be found
from either side.

If the management port is available and the bridge should **not** have an IPv4
address on the tapped network, enable the drop-in (IPv6 link-local stays):

```sh
sudo install -d /etc/systemd/network/05-br0.network.d
sudo install -m 644 network/05-br0.network.d/10-no-ipv4.conf.disabled /etc/systemd/network/05-br0.network.d/

# enable: br0 releases its DHCP IPv4 address
sudo mv /etc/systemd/network/05-br0.network.d/10-no-ipv4.conf{.disabled,}
sudo networkctl reload && sudo networkctl reconfigure br0

# disable again
sudo mv /etc/systemd/network/05-br0.network.d/10-no-ipv4.conf{,.disabled}
sudo networkctl reload && sudo networkctl reconfigure br0
```

The drop-in sets `DHCP=no` (and an empty `Address=`, which clears any static
address you may have added to `05-br0.network`). lldpd picks up the change by
itself and stops advertising the `br0` IPv4 address. Make sure you are
connected through `wan1` before enabling it.

Verify:

```sh
bridge link                                                     # lan1/lan2 master br0
cat /sys/class/net/br0/bridge/{stp_state,group_fwd_mask,multicast_snooping}   # 0 0xfff8 0
journalctl -u tzsp-mirror -f
```

## tzsp-mirror

- **One** `AF_PACKET` socket for all capture interfaces, narrowed by a kernel
  BPF filter (non-outgoing frames on the listed ifindexes only). A single kernel
  queue keeps arrival order; one socket per port reorders data vs. ACKs and
  makes Wireshark's TCP analysis report spurious retransmissions.
- Capture on the **bridge ports** (`lan1 lan2`): each forwarded frame is seen
  once, on its ingress port. (Capturing on `br0` in promiscuous mode also sees
  forwarded frames, but every frame then reports `br0` — `PACKET_ORIGDEV` does
  not cross the bridge.)
- **Egress follows the routing table** (`TZSP_VIA` empty): `wan1` when it is
  connected, otherwise `br0`. Sent through `br0`, the stream travels across
  the tapped link to the collector — a bump-in-the-wire tap that needs no
  management port. It cannot loop: the box's own outgoing frames are excluded
  by the capture filter, and frames that are already TZSP are skipped.
  Costs of the `br0` path: the mirrored traffic is added to the tapped link
  (fine at low rates; not for a busy link) and other captures on that link
  will see the TZSP stream. Set `TZSP_VIA=wan1` to force the management port
  (the stream is then never sent across the tapped link, and stops if `wan1`
  is unplugged).
- Fail-over to `br0` relies on `90-capture-on-bridge-routing.conf`: `wan1`
  keeps its configuration without carrier (for the emergency address),
  including its DHCP default route, and the kernel must ignore that route
  while the link is down.
- Full frames are mirrored; a 1514-byte frame plus headers exceeds a 1500 MTU,
  so each mirrored full-size frame leaves as **two IP fragments**.

### Configuration: `/etc/default/tzsp-mirror`

Read by `tzsp-mirror.service` (`EnvironmentFile=`). systemd does not allow a
comment after a value, so comments go on their own lines.

| Variable | Example | Meaning |
|---|---|---|
| `TZSP_COLLECTOR` | `192.0.2.10` | IP of the PC running Wireshark/dumpcap (placeholder in the repo — set your own) |
| `TZSP_IFACES` | `"lan1 lan2"` | Interfaces to capture. Use the bridge ports to get the ingress port in each frame; `"br0"` also works but every frame then reports `br0` |
| `TZSP_VIA` | *(empty)* | Empty = routing table decides (`wan1` if connected, else `br0`). Set an interface name (e.g. `wan1`) to force it |
| `TZSP_FILTER` | *(empty)* | pcap filter (tcpdump / Wireshark capture-filter syntax) limiting what is mirrored, e.g. `"not tcp port 22"`. Empty = everything. See [Filtering](#filtering-what-is-mirrored) |

Other options are set on the `ExecStart=` line of the service:

| Option | Default | Meaning |
|---|---|---|
| `--stats N` | `3600` | Log a stats line every N seconds (`0` = off); use `10` while testing |
| `--port N` | `37008` | Collector UDP port (Wireshark decodes TZSP on 37008 by default) |
| `--name S` | hostname | Value of the device-name tag |
| `--no-tags` | off | Send the plain 5-byte TZSP header without option tags |
| `--filter EXPR` | *(empty)* | Same as `TZSP_FILTER` (the service passes it through) |

After editing either file: `sudo systemctl daemon-reload && sudo systemctl restart tzsp-mirror`.

### Filtering what is mirrored

`TZSP_FILTER` takes a normal pcap filter expression. At start-up the mirror
compiles it with `tcpdump -y EN10MB -ddd` into classic BPF and appends it to its
own kernel filter (after the "received on a capture port" checks). Frames the
filter rejects are dropped in the kernel and never reach the Python process, so
filtering also lowers the CPU cost. The bridge itself is not affected: it keeps
forwarding everything; only the copy sent to the collector is filtered.

```sh
# /etc/default/tzsp-mirror
TZSP_FILTER="not tcp port 22"                                   # skip SSH
TZSP_FILTER="host 192.168.50.21 or arp or stp or ether proto 0x88cc"  # one host + L2 control
TZSP_FILTER="vlan 20 and udp"                                   # VLAN tags are in-band (offload off)
```

```sh
sudo systemctl restart tzsp-mirror
journalctl -u tzsp-mirror -n 1     # "... filter: not tcp port 22"
```

- Needs `tcpdump` on the box (only to compile the expression; the mirror does
  not run tcpdump while capturing).
- An invalid expression stops the service with tcpdump's error message in the
  journal.
- Filters see frames exactly as received on the port, with VLAN tags in the
  frame (VLAN offload is off, see `capture-offloads.service`), so `vlan`
  filters work.
- The stats line counts only frames that passed the filter (`kernel_rx`).

### TZSP tags added to every frame

| Tag | Wireshark field | Content |
|---|---|---|
| 40 | `tzsp.packet_id` | Sequence number — **gaps at the receiver = frames lost in transport** |
| 80 | `tzsp.device_name` | Hostname (`--name`) |
| 81 | `tzsp.capture_location` | Ingress port (`lan1` / `lan2`) |
| 82 | `tzsp.time_stamp` | Kernel receive timestamp (seconds + nanoseconds) |

Tags 80–84 need a recent Wireshark (tested with 4.6). `--no-tags` sends the
plain 5-byte TZSP header. Useful display filters: `tzsp.capture_location == "lan2"`,
`tzsp && tcp.port == 5201`; add `tzsp.packet_id` / `tzsp.time_stamp` as columns.

### Stats

With `--stats N` the mirror logs every N seconds:

```
lan1=492, lan2=5789, kernel_rx=6281, kernel_drops=0, send_errors=0, last_packet_id=7132
```

`kernel_drops` > 0 means the capture buffer overflowed on the box;
`send_errors` > 0 means sending out the egress interface failed.

## Receiving in Wireshark

**Capture with Npcap on the network adapter**, not with the `udpdump` extcap:

```
dumpcap -i <adapter> -B 512 -f "udp port 37008 or (ip[6:2] & 0x1fff != 0)" -w mirror.pcapng
```

The second half of the filter keeps non-first IP fragments (they carry no UDP
header). Wireshark reassembles the fragments and decodes TZSP on 37008
automatically.

In a side-by-side test on Windows (wired 1G, ~40 Mbit/s mirrored iperf3):

| Receiver | Missing packet IDs | Out of order |
|---|---|---|
| Npcap / dumpcap `-B 512` | **0** | **0** |
| `udpdump` extcap | ~26 % | 355 |

`udpdump` receives through a normal Windows UDP socket (OS reassembly, small
default socket buffer), which drops and reorders under iperf-style line-rate
bursts. It is fine for light traffic.

## Performance (NanoPi R5S)

- Bridge only, 1G TCP iperf3: ~936 Mbit/s, ~21 % total CPU (about half of one
  core in softirq), no user time.
- Mirroring is per-packet in Python: fine for low/moderate rates; at 1G line
  rate the mirror stream alone would exceed the 1G egress port.
- The RTL8125B ports get a random MAC on every boot (`r8169: can't read MAC
  address`); `br0` keeps a stable MAC derived from the machine ID.

## LLDP / CDP (lldpd)

`etc/default/lldpd` sets `DAEMON_ARGS="-ccccc -H 0"`:

- `-ccccc`: CDPv1 off, CDPv2 always sent, even before any CDP neighbor is
  seen. (`-cc` sends CDPv1 always and v2 only once a CDP peer is heard, so
  both versions end up on the wire.)
- `-H 0`: no neighbor filtering. Because the bridge forwards everyone's
  LLDP/CDP, lldpd's default filter sees several protocols on one port, keeps
  only the protocol fewer neighbors use, and hides the rest. With several of
  these taps in series that hides the other taps. Its outgoing filter also
  drops LLDP on ports where only CDP is heard, and the taps then copy each
  other's choice.

`etc/lldpd.d/local.conf`:

```
configure system interface pattern wan1,lan1,lan2
configure lldp portidsubtype ifname
configure system description "NanoPi R5S Armbian trixie"
configure system ip management pattern *
```

- **All ports:** LLDP and CDP go out `wan1` *and* both bridge ports, so the
  switches/hosts on either side of the tap see the box even when the
  management port is not connected. Port IDs are the interface names; the
  chassis ID is `wan1`'s MAC (stable across reboots).
- **All management addresses:** `pattern *` advertises every address
  (`wan1`'s DHCP and emergency addresses, the DHCP address on `br0`, IPv6
  link-locals), so a
  neighbor on the tapped side learns an address it can reach — normally the
  `br0` one, which is usually on a different network than `wan1`. Without it
  lldpd advertises only the first IPv4/IPv6 address, usually `wan1`'s. The
  pattern is global: every port advertises the same full list (lldpd has no
  per-port management address).
- **Side effect:** the box is no longer invisible on the tapped link. A device
  on `lan1` now lists two neighbors on that port: this box, and the device on
  `lan2` whose LLDP/CDP is forwarded across the bridge. lldpd likewise lists
  the far-side devices as neighbors on each bridge port.
- **Invisible-tap variant:** set `configure system interface pattern wan1` and
  drop the management line; the bridge still forwards everyone else's
  LLDP/CDP untouched.

```sh
sudo systemctl restart lldpd
sudo lldpcli show interfaces        # what is sent, per port
sudo lldpcli show neighbors summary # who is seen, per port
```

## mndp-announce

Sends MikroTik Neighbor Discovery Protocol announcements every 30 s on the
given interfaces (identity, version, platform, board, uptime, interface name,
IPv4 and IPv6 address), over IPv4 broadcast and IPv6 `ff02::1`. The box then
shows up in Winbox's Neighbors list (and `/ip neighbor print`) with an address
to connect to.

- Run it on `wan1 br0` (the service default). The `br0` announcement is a
  broadcast, so the bridge floods it out **both** `lan1` and `lan2`: devices on
  either side of the tap and on the management LAN all see it. Don't list
  `lan1`/`lan2` directly — they have no addresses, and a frame sent on a port
  bypasses the bridge and reaches only that side.
- Each announcement carries one IPv4 address. A **DHCP address is preferred**,
  because it belongs to the network the interface is attached to; a static
  address is used when there is no lease (on `wan1`: the emergency address
  `192.168.0.196`). So on the tapped network Winbox shows the address handed
  out there, and on the management LAN the `wan1` address.

## l2-neighbors

Lists the devices that announce themselves with MNDP, LLDP or CDP, in one
table: protocol, receiving interface, MAC, IPv4, IPv6, name, the far
device's port, and its platform/version. Like mactelnet's `mndp`, which shows
MNDP only and no IPv6 address.

```sh
sudo l2-neighbors                      # all physical NICs, until Ctrl+C
sudo l2-neighbors -i lan2 -t 65        # one port, stop after 65 s
sudo l2-neighbors --proto lldp,cdp -q  # final table only
sudo l2-neighbors --json               # one JSON object per new/changed neighbor
```

- New or changed neighbors are printed as they are heard, and a sorted table
  is printed at the end. MNDP, LLDP and CDP are each sent every 30-60 s, so
  `-t 65` catches everyone.
- It listens on physical NICs by default (so on a bridge: `lan1`/`lan2`,
  not `br0`) and reports the port each frame came in on. VLAN-tagged frames
  show as `lan2.50`.
- On a transparent bridge every device on the segment is heard, not only the
  cabled neighbor, so the far switch and other inline taps appear as well
  (the same applies to lldpd with `-H 0`).
- Needs root (raw socket). Uses tcpdump, if installed, to compile a kernel
  filter so that only discovery frames reach Python.
