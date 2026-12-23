#!/bin/bash
# x64-setup.sh - provision a 2-NIC x86-64 PC (Debian 13 trixie) as a
# capture/bridge host: both NICs bridged (br0, mgmt addresses on br0), MNDP on,
# TZSP mirror installed but off, backports kernel + firmware, capture tools,
# non-root capture for admin1, chrony, tmux config, PacketCapture utilities.
#
# Prereq (done by hand as root, see README.md): sudo installed, admin1 has
# NOPASSWD sudo, ssh works.
#
# Usage (as admin1):
#   sudo bash x64-setup.sh --hostname sniffer1 [options]
#
# Options:
#   --hostname NAME        required
#   --emergency ADDR|none  required: fixed fallback address on br0, UNIQUE per box
#                          (e.g. 192.168.0.197), or "none". No /prefix = /24
#   --static ADDR          extra static address on br0 (e.g. 192.168.50.31); no /prefix = /24
#   --gateway IP           default gateway for --static (only needed without DHCP)
#   --dns "IP [IP]"        DNS servers (only needed without DHCP)
#   --no-dhcp              no DHCPv4 on br0 (use --static/--gateway/--dns)
#   --ntp "HOST [HOST]"    local NTP servers for chrony (default: Debian pool only)
#   --timezone TZ          default America/New_York
#   --tzsp-collector IP    pre-set TZSP_COLLECTOR in /etc/default/tzsp-mirror
#   --tmux-conf FILE       .tmux.conf to install for admin1
#                          (default: built-in mouse / sync-panes / pane-border config)
#   --lan1-mac MAC --lan2-mac MAC   override NIC detection
#   --gui                  also install GUI tools (wireshark, zenmap, geany, gedit, gkrellm)
#   --desktop-boot         keep booting into the desktop (default: text console,
#                          desktop via "sudo systemctl start graphical.target",
#                          GUI apps over "ssh -X")
#   --systemd-boot         also install the systemd-boot package. Its postinst
#                          installs systemd-boot to the ESP and adds a boot entry,
#                          i.e. it can take over booting from GRUB. Off by default.
#
# Safe to re-run. Network changes take effect at the next reboot.

set -euo pipefail

#----------------------------------------------------------------------------
# Settings
#----------------------------------------------------------------------------
ADMIN_USER=admin1
HOSTNAME_NEW=""
EMERGENCY=""          # required on the command line - no shared default
STATIC=""
GATEWAY=""
DNS=""
DHCP=yes
NTP=""
TIMEZONE="America/New_York"
TZSP_COLLECTOR=""
TMUX_CONF=""
LAN1_MAC=""
LAN2_MAC=""
GUI=no
SDBOOT=no
DESKTOP_BOOT=no

REPO_PACKETCAPTURE=https://github.com/gacragg-github/PacketCapture.git
REPO_CAPTUREONBRIDGE=https://github.com/gacragg-github/CaptureOnBridge.git

NETDIR=/etc/systemd/network
CAPS="cap_net_raw,cap_net_admin+eip"

#----------------------------------------------------------------------------
log()  { printf '\n\033[1;32m==> %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33mWARN: %s\033[0m\n' "$*" >&2; }
die()  { printf '\033[1;31mERROR: %s\033[0m\n' "$*" >&2; exit 1; }

while [[ $# -gt 0 ]]; do
    case "$1" in
        --hostname)       HOSTNAME_NEW=$2; shift 2 ;;
        --emergency)      EMERGENCY=$2; shift 2 ;;
        --static)         STATIC=$2; shift 2 ;;
        --gateway)        GATEWAY=$2; shift 2 ;;
        --dns)            DNS=$2; shift 2 ;;
        --no-dhcp)        DHCP=no; shift ;;
        --ntp)            NTP=$2; shift 2 ;;
        --timezone)       TIMEZONE=$2; shift 2 ;;
        --tzsp-collector) TZSP_COLLECTOR=$2; shift 2 ;;
        --tmux-conf)      TMUX_CONF=$(readlink -f "$2"); shift 2 ;;
        --lan1-mac)       LAN1_MAC=${2,,}; shift 2 ;;
        --lan2-mac)       LAN2_MAC=${2,,}; shift 2 ;;
        --gui)            GUI=yes; shift ;;
        --systemd-boot)   SDBOOT=yes; shift ;;
        --desktop-boot)   DESKTOP_BOOT=yes; shift ;;
        -h|--help)        sed -n '2,/^$/p' "$0"; exit 0 ;;
        *) die "unknown option: $1" ;;
    esac
done

[[ $EUID -eq 0 ]] || die "run with sudo"
[[ -n $HOSTNAME_NEW ]] || die "--hostname is required"
[[ -n $EMERGENCY ]] || die "--emergency is required (unique per box, e.g. 192.168.0.197/24, or 'none')"
# An address without a prefix gets /24 (networkd would make it a /32, which a
# laptop on that subnet cannot reach)
ip_re='^([0-9]{1,3}\.){3}[0-9]{1,3}$'
cidr_re='^([0-9]{1,3}\.){3}[0-9]{1,3}/([0-9]|[12][0-9]|3[0-2])$'
with_prefix() {   # option value
    local v=$2
    [[ $v =~ $ip_re ]] && v=$v/24
    [[ $v =~ $cidr_re ]] || die "$1: not an IPv4 address or address/prefix: $2"
    echo "$v"
}
[[ $EMERGENCY == none ]] || EMERGENCY=$(with_prefix --emergency "$EMERGENCY") || exit 1
[[ -z $STATIC ]]         || STATIC=$(with_prefix --static "$STATIC") || exit 1
id "$ADMIN_USER" >/dev/null 2>&1 || die "user $ADMIN_USER does not exist"
. /etc/os-release
[[ ${VERSION_CODENAME:-} == trixie ]] || die "expected Debian 13 trixie, found ${PRETTY_NAME:-unknown}"
[[ $DHCP == yes || -n $STATIC || $EMERGENCY != none ]] || die "br0 would have no IPv4 address"
[[ -z $TMUX_CONF || -f $TMUX_CONF ]] || die "--tmux-conf: file not found"

ADMIN_HOME=$(getent passwd "$ADMIN_USER" | cut -d: -f6)
SRC=$ADMIN_HOME/software
as_admin() { runuser -u "$ADMIN_USER" -- "$@"; }

export DEBIAN_FRONTEND=noninteractive
APT_OPTS=(-y -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold)

# No "| grep -q" here: grep exits early, apt-cache gets SIGPIPE and pipefail
# turns that into "not available" for every package.
pkg_avail() {
    local out
    out=$(apt-cache policy "$1" 2>/dev/null) || return 1
    [[ $out =~ Candidate:\ [^\(] ]]
}
# install_pkgs [-t suite] pkg... : installs the available ones, warns about the rest
install_pkgs() {
    local target=() want=() missing=() p
    if [[ $1 == -t ]]; then target=(-t "$2"); shift 2; fi
    for p in "$@"; do
        if pkg_avail "$p"; then want+=("$p"); else missing+=("$p"); fi
    done
    [[ ${#missing[@]} -eq 0 ]] || warn "not available in trixie, skipped: ${missing[*]}"
    [[ ${#want[@]} -eq 0 ]] || apt-get install "${APT_OPTS[@]}" "${target[@]}" "${want[@]}"
}

#----------------------------------------------------------------------------
log "1/12 Hostname, timezone"
#----------------------------------------------------------------------------
hostnamectl set-hostname "$HOSTNAME_NEW"
if grep -q '^127\.0\.1\.1' /etc/hosts; then
    sed -i "s/^127\.0\.1\.1.*/127.0.1.1\t$HOSTNAME_NEW/" /etc/hosts
else
    printf '127.0.1.1\t%s\n' "$HOSTNAME_NEW" >> /etc/hosts
fi
timedatectl set-timezone "$TIMEZONE"

#----------------------------------------------------------------------------
log "2/12 APT sources: trixie + updates + security + backports, all components"
#----------------------------------------------------------------------------
if [[ -s /etc/apt/sources.list ]] && grep -qE '^\s*deb' /etc/apt/sources.list; then
    cp -n /etc/apt/sources.list /etc/apt/sources.list.pre-setup
    : > /etc/apt/sources.list          # replaced by the deb822 file below
fi
cat > /etc/apt/sources.list.d/debian.sources <<'EOF'
Types: deb
URIs: http://deb.debian.org/debian
Suites: trixie trixie-updates trixie-backports
Components: main contrib non-free non-free-firmware
Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg

Types: deb
URIs: http://security.debian.org/debian-security
Suites: trixie-security
Components: main contrib non-free non-free-firmware
Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg
EOF
apt-get update
# Sanity check of the package lookup itself - stop instead of skipping everything
pkg_avail bash && pkg_avail tcpdump || die "package lookup broken (apt-cache policy tcpdump shows no candidate)"
apt-get full-upgrade "${APT_OPTS[@]}"

#----------------------------------------------------------------------------
log "3/12 Backports kernel, headers, firmware, microcode"
#----------------------------------------------------------------------------
# libelf-dev must come from backports too: the bpo kernel/headers pull a newer
# libelf1t64, and trixie's libelf-dev pins the older one (= version).
install_pkgs -t trixie-backports linux-image-amd64 linux-headers-amd64 libelf-dev
install_pkgs -t trixie-backports \
    firmware-linux firmware-linux-nonfree firmware-misc-nonfree \
    firmware-realtek firmware-iwlwifi firmware-atheros firmware-mediatek \
    firmware-intel-graphics firmware-intel-misc firmware-amd-graphics \
    wireless-regdb
if grep -q GenuineIntel /proc/cpuinfo; then install_pkgs intel-microcode; fi
if grep -q AuthenticAMD /proc/cpuinfo; then install_pkgs amd64-microcode; fi

#----------------------------------------------------------------------------
log "4/12 Packages"
#----------------------------------------------------------------------------
# Answer the wireshark "non-root capture" question (dumpcap -> group wireshark)
echo "wireshark-common wireshark-common/install-setuid boolean true" | debconf-set-selections
echo "iperf3 iperf3/start_daemon boolean false" | debconf-set-selections

PKGS=(
  # capture / analysis
  tcpdump tshark termshark tcpreplay aircrack-ng horst nmap ncat socat ethtool
  iw iproute2 net-tools libpcap0.8t64 libnetfilter-queue1 iperf3 python3-scapy
  # discovery / mgmt
  lldpd mactelnet-client snmp snmpd snmptrapd collectd
  # time
  chrony
  # shells / tools
  tmux tmuxinator htop btop time bc expect sshpass minicom curl git rsync
  plocate pciutils usbutils lshw bash-completion unzip wget rfkill keyutils
  xauth   # GUI apps over ssh -X without a local desktop
  # build
  build-essential dkms libssl-dev libusb-1.0-0 python3-pip python3-venv python-is-python3
  # UEFI / Secure Boot / TPM / firmware updates
  mokutil sbsigntool efibootmgr efitools osslsigncode systemd-boot-tools tpm2-tools fwupd
  # NetworkManager only so PacketCapture's wifisetup.sh finds nmcli; it is set
  # to manage no devices (step 8) - systemd-networkd owns the interfaces.
  network-manager
)
GUI_PKGS=(wireshark zenmap geany gedit gkrellm)

# NM config goes in before the package, so it never touches the NICs
install -d /etc/NetworkManager/conf.d
cat > /etc/NetworkManager/conf.d/90-unmanage-all.conf <<'EOF'
# systemd-networkd owns all interfaces (br0, lan1, lan2). NetworkManager is only
# installed for nmcli (PacketCapture wifisetup.sh) and must not manage anything.
[keyfile]
unmanaged-devices=*
EOF

install_pkgs "${PKGS[@]}"
[[ $GUI == yes ]] && install_pkgs "${GUI_PKGS[@]}"
[[ $SDBOOT == yes ]] && install_pkgs systemd-boot
# chrony replaces systemd-timesyncd (package conflict). Only remove timesyncd
# once chrony is really there, never leave the box without time sync.
[[ $(dpkg-query -W -f='${Status}' chrony 2>/dev/null) == "install ok installed" ]] \
    || die "chrony did not install - check the apt output above"
dpkg-query -W systemd-timesyncd >/dev/null 2>&1 && apt-get purge "${APT_OPTS[@]}" systemd-timesyncd || true

#----------------------------------------------------------------------------
log "5/12 Time sync (chrony)"
#----------------------------------------------------------------------------
if [[ -n $NTP ]]; then
    install -d /etc/chrony/sources.d
    : > /etc/chrony/sources.d/local.sources
    for s in $NTP; do echo "server $s iburst" >> /etc/chrony/sources.d/local.sources; done
fi
systemctl enable --now chrony
chronyc reload sources >/dev/null 2>&1 || true

#----------------------------------------------------------------------------
log "6/12 User $ADMIN_USER: groups, non-root packet capture"
#----------------------------------------------------------------------------
getent group wireshark >/dev/null || groupadd --system wireshark
usermod -aG wireshark,dialout,tty,sudo "$ADMIN_USER"

# dumpcap: Debian's wireshark-common already does root:wireshark 750 + caps
# (debconf answer above). tcpdump: same model - only group wireshark may run it.
dpkg-statoverride --list /usr/bin/tcpdump >/dev/null 2>&1 \
    || dpkg-statoverride --update --add root wireshark 750 /usr/bin/tcpdump
setcap "$CAPS" /usr/bin/dumpcap
setcap "$CAPS" /usr/bin/tcpdump
# Package upgrades drop file capabilities: re-apply after every dpkg run
cat > /etc/apt/apt.conf.d/80-capture-caps <<EOF
// Re-apply capture capabilities (an upgrade of tcpdump/wireshark-common drops them)
DPkg::Post-Invoke { "for f in /usr/bin/tcpdump /usr/bin/dumpcap; do [ -x \$f ] && setcap $CAPS \$f || true; done"; };
EOF

# sbin directories in PATH (ip, ethtool, iw, setcap, mndp-announce, ...)
if ! grep -q '# >>> sbin-path' "$ADMIN_HOME/.bashrc" 2>/dev/null; then
    cat >> "$ADMIN_HOME/.bashrc" <<'EOF'

# >>> sbin-path (x64-setup.sh)
for d in /usr/sbin /usr/local/sbin /sbin; do
    case ":$PATH:" in *":$d:"*) ;; *) PATH="$PATH:$d" ;; esac
done
export PATH
# <<< sbin-path
EOF
    chown "$ADMIN_USER:$ADMIN_USER" "$ADMIN_HOME/.bashrc"
fi

# SSH key: ECDSA P-384, no passphrase (kept if it already exists)
as_admin install -d -m 700 "$ADMIN_HOME/.ssh"
if [[ ! -f $ADMIN_HOME/.ssh/id_ecdsa ]]; then
    as_admin ssh-keygen -q -t ecdsa -b 384 -N '' -C "$ADMIN_USER@$HOSTNAME_NEW" -f "$ADMIN_HOME/.ssh/id_ecdsa"
fi

#----------------------------------------------------------------------------
log "7/12 Source repos in $SRC"
#----------------------------------------------------------------------------
as_admin mkdir -p "$SRC"
for url in "$REPO_PACKETCAPTURE" "$REPO_CAPTUREONBRIDGE"; do
    d=$SRC/$(basename "$url" .git)
    if [[ -d $d/.git ]]; then as_admin git -C "$d" pull --ff-only
    else as_admin git clone "$url" "$d"; fi
done
PC=$SRC/PacketCapture
COB=$SRC/CaptureOnBridge

#----------------------------------------------------------------------------
log "8/12 PacketCapture utilities + tmux config"
#----------------------------------------------------------------------------
# interfaces.sh + wifisetup.sh as the packetcapture-wifi-tools .deb
as_admin bash "$PC/packaging/build-deb.sh"
debs=("$PC"/packaging/packetcapture-wifi-tools_*_all.deb)
deb=$(ls -t "${debs[@]}")
deb=${deb%%$'\n'*}                    # newest (no "| head": SIGPIPE + pipefail)
apt-get install "${APT_OPTS[@]}" --reinstall "$deb"
# The rest are not in the .deb
install -m 755 "$PC/Code/sysdetails.sh" "$PC/Code/pcapfilter.sh" \
               "$PC/Code/CaptureTestV0.2.py" /usr/local/bin/

src_tmux=$TMUX_CONF
if [[ -z $src_tmux ]]; then
    src_tmux=$(mktemp)
    cat > "$src_tmux" <<'EOF'
# Enable mouse
set -g mouse on
# Toggle synchronize-panes: prefix + Ctrl-x
bind C-x setw synchronize-panes
set -g pane-border-status bottom
EOF
fi
if [[ -f $ADMIN_HOME/.tmux.conf ]] && ! cmp -s "$src_tmux" "$ADMIN_HOME/.tmux.conf"; then
    cp -n "$ADMIN_HOME/.tmux.conf" "$ADMIN_HOME/.tmux.conf.pre-setup"
fi
install -m 644 -o "$ADMIN_USER" -g "$ADMIN_USER" "$src_tmux" "$ADMIN_HOME/.tmux.conf"

#----------------------------------------------------------------------------
log "9/12 Network: NIC naming (lan1/lan2), bridge br0 (systemd-networkd)"
#----------------------------------------------------------------------------
perm_mac() {   # permanent MAC of an interface
    local m
    m=$(ethtool -P "$1" 2>/dev/null | awk '{print tolower($3)}') || true
    [[ -n $m && $m != 00:00:00:00:00:00 ]] || m=$(cat "/sys/class/net/$1/address")
    echo "$m"
}
# Re-run: keep the mapping chosen the first time
for n in 1 2; do
    f=$NETDIR/10-lan$n.link; v=LAN${n}_MAC
    if [[ -z ${!v} && -f $f ]]; then
        printf -v "$v" '%s' "$(awk -F= '/^PermanentMACAddress=/{print tolower($2)}' "$f")"
    fi
done
if [[ -z $LAN1_MAC || -z $LAN2_MAC ]]; then
    # On-board wired NICs: PCI devices (not USB), ethernet, not wireless
    mapfile -t NICS < <(
        for d in /sys/class/net/*; do
            n=${d##*/}
            [[ -e $d/device && ! -e $d/wireless && ! -e $d/phy80211 ]] || continue
            [[ $(cat "$d/type") == 1 ]] || continue
            p=$(readlink -f "$d/device"); [[ $p == */usb* ]] && continue
            echo "$p $n"
        done | sort | awk '{print $2}')
    [[ ${#NICS[@]} -eq 2 ]] || die "found ${#NICS[@]} wired PCI NICs (${NICS[*]:-none}); use --lan1-mac/--lan2-mac"
    # lan1 = the NIC you are connected through now (br0 takes its MAC, so the
    # DHCP server has a good chance of handing out the same address)
    defdev=$(ip -o route show default | awk 'NR==1 {print $5}')   # no early exit (SIGPIPE)
    if [[ $defdev == "${NICS[1]}" ]]; then NICS=("${NICS[1]}" "${NICS[0]}"); fi
    LAN1_MAC=$(perm_mac "${NICS[0]}"); LAN2_MAC=$(perm_mac "${NICS[1]}")
    echo "lan1 <- ${NICS[0]} ($LAN1_MAC)   lan2 <- ${NICS[1]} ($LAN2_MAC)"
fi
[[ $LAN1_MAC != "$LAN2_MAC" ]] || die "lan1 and lan2 have the same MAC"

eui64_ll() {   # MAC -> EUI-64 IPv6 link-local
    local -a o; IFS=: read -ra o <<< "$1"
    printf 'fe80::%x:%x:%x:%x\n' $(( (0x${o[0]} ^ 2) << 8 | 0x${o[1]} )) \
        $(( 0x${o[2]} << 8 | 0xff )) $(( 0xfe << 8 | 0x${o[3]} )) $(( 0x${o[4]} << 8 | 0x${o[5]} ))
}
BR0_LL=$(eui64_ll "$LAN1_MAC")

install -d "$NETDIR"
for n in 1 2; do
    v=LAN${n}_MAC
    cat > "$NETDIR/10-lan$n.link" <<EOF
# Stable name for on-board NIC $n (matched by burned-in MAC; br0 copies
# lan1's MAC but has no permanent address, so it never matches)
[Match]
PermanentMACAddress=${!v}

[Link]
Name=lan$n
# Capture fidelity: show frames as on the wire (no GRO super-frames,
# VLAN tags kept in-band), same as CaptureOnBridge's capture-offloads.service.
GenericReceiveOffload=false
GenericSegmentationOffload=false
TCPSegmentationOffload=false
ReceiveVLANCTAGHardwareAcceleration=false
TransmitVLANCTAGHardwareAcceleration=false
EOF
done

# Bridge + ports from CaptureOnBridge (STP off, fwd delay 0, mcast snooping
# off, GroupForwardMask 0xfff8 -> 802.1X/LLDP pass through)
install -m 644 "$COB/network/05-br0-ports.network" "$NETDIR/"
sed "/^Kind=bridge/a MACAddress=$LAN1_MAC" "$COB/network/05-br0.netdev" > "$NETDIR/05-br0.netdev"
install -d "$NETDIR/05-br0.network.d"
install -m 644 "$COB/network/05-br0.network.d/10-no-ipv4.conf.disabled" "$NETDIR/05-br0.network.d/"

{
    echo "# br0 = lan1+lan2; all management addresses live here (generated by x64-setup.sh)"
    echo "[Match]"
    echo "Name=br0"
    echo
    echo "[Network]"
    echo "DHCP=$([[ $DHCP == yes ]] && echo ipv4 || echo no)"
    echo "LinkLocalAddressing=ipv6"
    echo "# Predictable link-local (from br0 = lan1 MAC): reachable even when DHCP changes"
    echo "IPv6LinkLocalAddressGenerationMode=eui64"
    echo "IPv6AcceptRA=no"
    echo "ConfigureWithoutCarrier=yes"
    echo "IgnoreCarrierLoss=yes"
    [[ $EMERGENCY == none ]] || { echo "# Emergency address: always present, even without DHCP"; echo "Address=$EMERGENCY"; }
    [[ -z $STATIC ]]  || echo "Address=$STATIC"
    [[ -z $GATEWAY ]] || echo "Gateway=$GATEWAY"
    for s in $DNS; do echo "DNS=$s"; done
    echo
    echo "[DHCPv4]"
    echo "# Same client-id style as ifupdown/dhclient (MAC), same MAC as before -> likely same lease"
    echo "ClientIdentifier=mac"
    echo "RouteMetric=100"
    echo
    echo "[Link]"
    echo "RequiredForOnline=routable"
} > "$NETDIR/05-br0.network"
chmod 644 "$NETDIR"/*.link "$NETDIR"/*.netdev "$NETDIR"/*.network

# Don't let boot hang if br0 gets no address
install -d /etc/systemd/system/systemd-networkd-wait-online.service.d
cat > /etc/systemd/system/systemd-networkd-wait-online.service.d/10-timeout.conf <<'EOF'
[Service]
ExecStart=
ExecStart=/usr/lib/systemd/systemd-networkd-wait-online --any --timeout=30
EOF

# Hand over from ifupdown at next boot (backup kept for net-revert-ifupdown)
if [[ -f /etc/network/interfaces ]]; then
    cp -n /etc/network/interfaces /etc/network/interfaces.pre-bridge
    cat > /etc/network/interfaces <<'EOF'
# Interfaces are managed by systemd-networkd (/etc/systemd/network).
# Original file: /etc/network/interfaces.pre-bridge (restore: sudo net-revert-ifupdown)
auto lo
iface lo inet loopback
EOF
    systemctl disable networking.service 2>/dev/null || true
fi
if pkg_avail systemd-networkd; then install_pkgs systemd-networkd; fi   # split package on some releases
systemctl enable systemd-networkd.service

cat > /usr/local/sbin/net-revert-ifupdown <<EOF
#!/bin/sh
# Undo x64-setup.sh networking: back to ifupdown and the original NIC names.
set -e
[ -f /etc/network/interfaces.pre-bridge ] && cp /etc/network/interfaces.pre-bridge /etc/network/interfaces
rm -f $NETDIR/10-lan1.link $NETDIR/10-lan2.link $NETDIR/05-br0.netdev \\
      $NETDIR/05-br0.network $NETDIR/05-br0-ports.network
systemctl disable systemd-networkd.service systemd-networkd.socket || true
systemctl enable networking.service
update-initramfs -u -k all
echo "Reverted. Reboot to apply."
EOF
chmod 755 /usr/local/sbin/net-revert-ifupdown

#----------------------------------------------------------------------------
log "10/12 MNDP (on), TZSP mirror (installed, off), lldpd"
#----------------------------------------------------------------------------
install -m 755 "$COB/sbin/mndp-announce" "$COB/sbin/tzsp-mirror" "$COB/sbin/l2-neighbors" /usr/local/sbin/
install -m 644 "$COB/systemd/mndp-announce.service" "$COB/systemd/tzsp-mirror.service" /etc/systemd/system/
# No management port on this box: announce on br0 only (reaches both ports)
install -d /etc/systemd/system/mndp-announce.service.d
cat > /etc/systemd/system/mndp-announce.service.d/10-br0-only.conf <<'EOF'
[Service]
ExecStart=
ExecStart=/usr/local/sbin/mndp-announce br0
EOF
# TZSP config: keep local edits on re-run; TZSP_VIA empty = sent via br0
[[ -f /etc/default/tzsp-mirror ]] || install -m 644 "$COB/etc/default/tzsp-mirror" /etc/default/
[[ -z $TZSP_COLLECTOR ]] || sed -i "s/^TZSP_COLLECTOR=.*/TZSP_COLLECTOR=$TZSP_COLLECTOR/" /etc/default/tzsp-mirror
install -m 644 "$COB/etc/sysctl.d/90-tzsp-mirror.conf" /etc/sysctl.d/
sysctl -q -p /etc/sysctl.d/90-tzsp-mirror.conf

install -m 644 "$COB/etc/default/lldpd" /etc/default/lldpd          # -ccccc -H 0: LLDP + CDPv2 only, no filtering
model=$(cat /sys/class/dmi/id/product_name 2>/dev/null || echo "x86-64 PC")
cat > /etc/lldpd.d/local.conf <<EOF
configure system interface pattern lan1,lan2
configure lldp portidsubtype ifname
configure system description "$model Debian 13 trixie"
configure system ip management pattern *
EOF

systemctl daemon-reload
systemctl enable mndp-announce.service     # starts after reboot (br0 exists then)
systemctl disable tzsp-mirror.service 2>/dev/null || true
systemctl enable lldpd.service

#----------------------------------------------------------------------------
log "11/12 No suspend (always-on capture box), DNS via systemd-resolved"
#----------------------------------------------------------------------------
systemctl mask sleep.target suspend.target hibernate.target hybrid-sleep.target >/dev/null
# Text-mode boot: no desktop session, so no GNOME Software/Discover update
# checks (changelog fetches etc.) in the middle of a capture
if [[ $DESKTOP_BOOT == no ]]; then
    systemctl set-default multi-user.target
else
    systemctl set-default graphical.target
fi
# Last apt step: resolved replaces /etc/resolv.conf, DNS works again after the reboot
install_pkgs systemd-resolved
systemctl enable systemd-resolved.service

#----------------------------------------------------------------------------
log "12/12 initramfs (new NIC names), plocate db"
#----------------------------------------------------------------------------
update-initramfs -u -k all
updatedb || true

cat <<EOF

==============================================================================
 Done: $HOSTNAME_NEW
==============================================================================
 After reboot:
   lan1 = $LAN1_MAC   lan2 = $LAN2_MAC   (bridged as br0, br0 MAC = lan1)
   br0  : DHCPv4=$DHCP  emergency=$EMERGENCY  static=${STATIC:-none}
   br0  IPv6 link-local: $BR0_LL
          ssh admin1@$BR0_LL%<your-iface>
          scp file 'admin1@[$BR0_LL%<your-iface>]:'
   kernel: $(ls /boot/vmlinuz-* | sort -V | tail -1 | sed 's|/boot/vmlinuz-||') (backports)
   MNDP on (br0), lldpd on (lan1,lan2), tzsp-mirror installed but disabled
 Capture caps: $(getcap /usr/bin/tcpdump /usr/bin/dumpcap | tr '\n' ' ')
 SSH key ($ADMIN_HOME/.ssh/id_ecdsa.pub):
   $(cat "$ADMIN_HOME/.ssh/id_ecdsa.pub")

 Reboot now:  sudo reboot
 The DHCP address may change: find the box in Winbox (MNDP), on the switch
 (LLDP/CDP), at the emergency address, or on the console.
 To undo the network change: sudo net-revert-ifupdown && sudo reboot
==============================================================================
EOF
