# x64-setup: 2-NIC x86-64 capture box (Debian 13 trixie)

`x64-setup.sh` turns a fresh Debian 13 install on a small x86-64 PC with two
wired NICs into the same kind of inline tap as the NanoPi R5S build: both NICs
bridged as `br0` (no separate management port), management addresses on `br0`,
MNDP + LLDP/CDP on, TZSP mirror installed but off. It also installs the
trixie-backports kernel and firmware, capture tools with non-root capture for
`admin1`, chrony, a tmux config, an ECDSA P-384 SSH key and the
[PacketCapture](https://github.com/gacragg-github/PacketCapture) utilities.

The script clones this repository from GitHub on the box and installs the
bridge, MNDP, TZSP and lldpd files from it, so only the script itself has to be
copied over.

What it sets up:

| Item | Result |
|---|---|
| NIC names | `lan1`, `lan2` (`.link` files matched on the burned-in MAC); `lan1` = the NIC used for ssh during setup |
| Bridge | `br0` = `lan1` + `lan2`, MAC of `lan1`, settings from `../network/05-br0*.netdev/.network` |
| Addresses on `br0` | DHCPv4, a fixed emergency address (unique per box), optional static address, EUI-64 IPv6 link-local |
| Discovery | `mndp-announce` on `br0`, lldpd on `lan1,lan2` |
| TZSP | `tzsp-mirror` installed, disabled |
| Capture | `tcpdump` and `dumpcap` group `wireshark` + `cap_net_raw,cap_net_admin`, re-applied after package upgrades |
| Boot | text console (`multi-user.target`), no suspend; `--desktop-boot` keeps the desktop |
| NetworkManager | installed only for `nmcli` (PacketCapture `wifisetup.sh`), manages no devices |

## 0. By hand, as root, after the base install (console or `su -`)

```sh
apt update && apt install -y sudo
usermod -aG sudo admin1
echo 'admin1 ALL=(ALL:ALL) NOPASSWD: ALL' > /etc/sudoers.d/admin1
chmod 0440 /etc/sudoers.d/admin1
visudo -cf /etc/sudoers.d/admin1          # must say "parsed OK"
```

The file name must not contain a `.` (sudo skips such files in `sudoers.d`).

## 1. From the PC

```sh
scp x64-setup.sh admin1@<box>:
ssh admin1@<box>
```

Over IPv6 link-local, `ssh` takes the address as is, `scp` needs brackets:
`scp x64-setup.sh 'admin1@[fe80::...%<pc-iface>]:'`.

## 2. On each box (use a different hostname + emergency IP per box)

```sh
sudo bash x64-setup.sh --hostname sniffer1 --emergency 192.168.0.197 2>&1 | tee setup.log
sudo reboot
```

```sh
sudo bash x64-setup.sh --hostname sniffer2 --emergency 192.168.0.198 2>&1 | tee setup.log
sudo reboot
```

Addresses without a prefix get `/24`; give one explicitly (`192.168.0.197/16`)
for anything else. Useful extras: `--static 192.168.50.31`,
`--no-dhcp --gateway .. --dns ".."`, `--ntp "10.0.0.1"`,
`--tzsp-collector 192.168.50.21`, `--gui`, `--desktop-boot`,
`--tmux-conf ~/my.tmux.conf`. `sudo bash x64-setup.sh --help` lists all options.

The script is safe to re-run; pass the same `--emergency` again, or it is
rewritten in `05-br0.network`. The summary at the end prints the `br0` IPv6
link-local address to reconnect to after the reboot (DHCP may hand out a new
IPv4 address).

## 3. Verify after reboot

```sh
uname -r                                  # backports kernel
networkctl; bridge link                   # lan1/lan2 master br0
ip -br addr show br0                      # DHCP + emergency /24 + fe80
cat /sys/class/net/br0/bridge/{stp_state,group_fwd_mask,multicast_snooping}   # 0 0xfff8 0
id                                        # wireshark dialout tty sudo
tcpdump -ni br0 -c 5                      # as admin1, no sudo
dumpcap -D
chronyc tracking
systemctl status mndp-announce lldpd --no-pager
```

## Finding a box

- `sudo l2-neighbors` on another box (installed by this script): MNDP, LLDP
  and CDP neighbors in one table, with IPv4 and IPv6 addresses.
- `mndp` (mactelnet-client) or Winbox: lists the DHCP IPv4 address and MAC
  (`mndp` does not show the IPv6 TLV).
- IPv6 link-local from the MAC (EUI-64): flip bit `02` of the first byte and
  insert `ff:fe`, e.g. `1c:83:41:29:6f:41` -> `fe80::1e83:41ff:fe29:6f41`.
- LLDP/CDP neighbor table on the switch, the emergency address, or the console.

## TZSP mirror (off by default)

```sh
sudoedit /etc/default/tzsp-mirror         # TZSP_COLLECTOR=<Wireshark PC>
sudo systemctl start tzsp-mirror          # or: enable --now (at every boot)
journalctl -u tzsp-mirror -f
```

There is no management port, so the stream goes out br0 across the tapped link
(bump in the wire). That adds the mirrored traffic to the tapped link, so on a
busy link narrow it with `TZSP_FILTER` (e.g. `"not tcp port 22"` or a host filter).

## Undo the network change

```sh
sudo net-revert-ifupdown && sudo reboot
```
