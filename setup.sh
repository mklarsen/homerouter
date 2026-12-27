#!/usr/bin/env bash
#
# homerouter -- idempotent deployment of an Ubuntu 24.04 LTS router / Wi-Fi AP.
#
#   sudo ./setup.sh              install + apply everything
#   sudo ./setup.sh --dry-run    render and validate only, change nothing
#   sudo ./setup.sh --no-apply   install files, do not (re)start services
#   sudo ./setup.sh --verify     run the health checks only
#
set -Eeuo pipefail

REPO_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
CONF_DIR="$REPO_DIR/config"
# shellcheck source=scripts/lib.sh
source "$REPO_DIR/scripts/lib.sh"

DRY_RUN=0
APPLY=1
VERIFY_ONLY=0

BACKUP_DIR="/var/backups/homerouter/$(date +%Y%m%d-%H%M%S)"
RENDER_DIR=""

cleanup() { [[ -n ${RENDER_DIR:-} ]] && rm -rf -- "$RENDER_DIR"; return 0; }
trap 'err "aborted at line $LINENO"' ERR
trap cleanup EXIT

# ------------------------------------------------------------------ arguments
while [[ $# -gt 0 ]]; do
    case "$1" in
        --dry-run)  DRY_RUN=1; APPLY=0 ;;
        --no-apply) APPLY=0 ;;
        --verify)   VERIFY_ONLY=1 ;;
        -h|--help)  sed -n '2,10p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *)          die "unknown argument: $1" ;;
    esac
    shift
done

require_root

if [[ $VERIFY_ONLY -eq 1 ]]; then
    exec "$REPO_DIR/scripts/verify.sh"
fi

# ------------------------------------------------------------ pre-flight
log "Pre-flight checks"

if [[ -r /etc/os-release ]]; then
    # shellcheck disable=SC1091
    . /etc/os-release
    if [[ ${ID:-} != "ubuntu" || ${VERSION_ID:-} != "24.04" ]]; then
        warn "tested on Ubuntu 24.04 LTS, found ${PRETTY_NAME:-unknown} -- continuing"
    else
        ok "Ubuntu 24.04 LTS"
    fi
fi

if systemctl is-active --quiet NetworkManager 2>/dev/null; then
    warn "NetworkManager is active; this setup uses systemd-networkd via netplan."
    warn "Consider: systemctl disable --now NetworkManager"
fi

DOCKER_ACTIVE=0
if systemctl is-active --quiet docker 2>/dev/null; then
    DOCKER_ACTIVE=1
    warn "Docker is running. /etc/nftables.conf starts with 'flush ruleset', which"
    warn "also removes the rules Docker installs, so Docker is restarted afterwards"
    warn "to recreate them -- running containers will bounce."
fi

# ------------------------------------------------------------ configuration
log "Loading configuration"

load_env "$REPO_DIR"
if [[ $ENV_LOADED -eq 1 ]]; then
    ok ".env loaded"
else
    warn ".env not found -- copy .env.example to .env and fill in your values"
fi

for ifname in "$WAN_IF" "$LAN_IF" "$WIFI_IF"; do
    if ip link show "$ifname" >/dev/null 2>&1; then
        ok "interface present: $ifname"
    else
        warn "interface missing: $ifname -- check the interface map in .env"
    fi
done

if [[ $SRV_ENABLE == "1" ]]; then
    [[ -n $SRV_IF ]] || die "SRV_ENABLE=1 but SRV_IF is empty"
    for taken in $UNUSED_IFS; do
        [[ $taken == "$SRV_IF" ]] && die "SRV_IF ($SRV_IF) must not also be listed in UNUSED_IFS"
    done
    if ip link show "$SRV_IF" >/dev/null 2>&1; then
        ok "interface present: $SRV_IF (server segment)"
    else
        warn "interface missing: $SRV_IF -- server segment will not come up"
    fi
    ok "server segment enabled: $SRV_IP4/$SRV_PREFIXLEN4 on $SRV_BRIDGE_IF"
fi

for required in WAN_IP4_PRIMARY WAN_GW4 LAN_IP4 LAN_NET4; do
    [[ -n ${!required} ]] || die "$required is not set -- see .env.example"
done
for recommended in WAN_IP6 WAN_GW6 LAN_IP6 LAN_NET6; do
    [[ -n ${!recommended} ]] || warn "$recommended is empty -- IPv6 will be incomplete"
done
for extra in $WAN_IP4_EXTRA; do
    [[ $extra =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || die "WAN_IP4_EXTRA entry is not an IPv4 address: $extra"
done
ok "network settings loaded (WAN $WAN_IP4_PRIMARY, LAN $LAN_IP4/$LAN_PREFIXLEN4)"

if [[ $GW_ENABLE == "1" ]]; then
    # These values end up verbatim in the nftables ruleset, so keep them strict.
    [[ $GW_IF =~ ^[A-Za-z0-9_-]{1,15}$ ]] || die "GW_IF is not a valid interface name"
    [[ $GW_NET4 =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/[0-9]{1,2}$ ]] || die "GW_NET4 must be an IPv4 CIDR"
    [[ $GW_WAN_IP =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] \
        || die "GW_ENABLE=1 needs GW_WAN_IP set to the WAN IPv4 address the tunnel listens on"
    if ! [[ $GW_PORT =~ ^[0-9]{1,5}$ ]] || (( GW_PORT < 1 || GW_PORT > 65535 )); then
        die "GW_PORT must be a UDP port between 1 and 65535"
    fi
    [[ -z $GW_USER_TCP_PORTS || $GW_USER_TCP_PORTS =~ ^[0-9]{1,5}(,[[:space:]]*[0-9]{1,5})*$ ]] \
        || die "GW_USER_TCP_PORTS must be a comma separated list of TCP ports"
    [[ $GW_PEERS_DIR =~ ^/[A-Za-z0-9._/-]+$ ]] || die "GW_PEERS_DIR must be a plain absolute path"
    [[ $GW_IF != "$BRIDGE_IF" && $GW_NET4 != "$LAN_NET4" ]] || die "GW_IF/GW_NET4 clash with the LAN"
    if [[ $SRV_ENABLE == "1" ]]; then
        [[ $GW_IF != "$SRV_BRIDGE_IF" && $GW_NET4 != "$SRV_NET4" ]] \
            || die "GW_IF/GW_NET4 clash with the server segment"
    elif [[ $GW_NET4 == "$SRV_NET4" ]]; then
        warn "GW_NET4 ($GW_NET4) is the server segment range (SRV_NET4); enabling that segment later would clash"
    fi
    if [[ $VPN_ENABLE == "1" ]]; then
        [[ $GW_IF != "$VPN_IF" && $GW_NET4 != "$VPN_NET4" && $GW_PORT != "$VPN_PORT" ]] \
            || die "GW_IF, GW_NET4 and GW_PORT must differ from VPN_IF, VPN_NET4 and VPN_PORT"
    fi
    case " $WAN_IP4_PRIMARY $WAN_IP4_SECONDARY $WAN_IP4_TERTIARY $WAN_IP4_EXTRA " in
        *" $GW_WAN_IP "*) ;;
        *) warn "GW_WAN_IP ($GW_WAN_IP) is not one of the WAN_IP4_* addresses" ;;
    esac
    ok "tunnel gateway enabled: $GW_IF $GW_NET4, udp/$GW_PORT on $GW_WAN_IP"
fi

if [[ -z $WIFI_PASSPHRASE ]]; then
    die "WIFI_PASSPHRASE is empty -- copy .env.example to .env and set it"
fi
if (( ${#WIFI_PASSPHRASE} < 8 || ${#WIFI_PASSPHRASE} > 63 )); then
    die "WIFI_PASSPHRASE must be 8-63 characters (got ${#WIFI_PASSPHRASE})"
fi
if [[ $WIFI_PASSPHRASE == *$'\n'* ]] || [[ $WIFI_PASSPHRASE == *$'\r'* ]]; then
    die "WIFI_PASSPHRASE contains newlines (injection risk)"
fi
if [[ $WIFI_SSID == *$'\n'* || ${#WIFI_SSID} -gt 32 ]]; then
    die "WIFI_SSID must be a single line of at most 32 characters"
fi
ok "Wi-Fi settings validated (SSID: $WIFI_SSID, ${WIFI_HW_MODE}/ch${WIFI_CHANNEL})"

if [[ $DOCKER_ACTIVE -eq 1 && $DOCKER_COMPAT != "1" ]]; then
    warn "Docker is running but DOCKER_COMPAT is not 1 -- the forward chain will"
    warn "drop container traffic. Set DOCKER_COMPAT=\"1\" in .env unless you want that."
elif [[ $DOCKER_COMPAT == "1" ]]; then
    ok "Docker compatibility rules enabled"
fi

# ------------------------------------------------------------ packages
log "Checking packages"

# install.sh already installs these while the box is guaranteed to be online.
# This is the safety net for source checkouts -- and it needs internet, which a
# half-reconfigured router may no longer have.
mapfile -t missing_pkgs < <(missing_packages)
if (( ${#missing_pkgs[@]} > 0 )) && [[ $DRY_RUN -eq 0 ]]; then
    warn "installing ${#missing_pkgs[@]} missing package(s) -- requires internet access"
fi
install_packages

# ------------------------------------------------------------ render hostapd
log "Rendering configuration"

RENDER_DIR="$(mktemp -d /tmp/homerouter.XXXXXX)"
chmod 700 "$RENDER_DIR"
HOSTAPD_RENDERED="$RENDER_DIR/hostapd.conf"
NETPLAN_RENDERED="$RENDER_DIR/01-router.yaml"
NFT_RENDERED="$RENDER_DIR/nftables.conf"
DNSMASQ_RENDERED="$RENDER_DIR/dnsmasq-router.conf"
NFT_SVC_RENDERED="$RENDER_DIR/nftables-override.conf"
WAN_LINK_RENDERED="$RENDER_DIR/10-homerouter-wan.link"
LAN_LINK_RENDERED="$RENDER_DIR/11-homerouter-lan.link"
WIFI_LINK_RENDERED="$RENDER_DIR/12-homerouter-wifi.link"

render_template "$CONF_DIR/hostapd/hostapd.conf.template"      "$HOSTAPD_RENDERED"
render_template "$CONF_DIR/netplan/01-router.yaml.template"    "$NETPLAN_RENDERED"
render_template "$CONF_DIR/nftables/nftables.conf.template"    "$NFT_RENDERED"
render_template "$CONF_DIR/dnsmasq/router.conf.template"       "$DNSMASQ_RENDERED"
render_template "$CONF_DIR/systemd/nftables.service.d-homerouter.conf.template" "$NFT_SVC_RENDERED"
render_template "$CONF_DIR/systemd/10-homerouter-wan.link.template"  "$WAN_LINK_RENDERED"
render_template "$CONF_DIR/systemd/11-homerouter-lan.link.template"  "$LAN_LINK_RENDERED"
render_template "$CONF_DIR/systemd/12-homerouter-wifi.link.template" "$WIFI_LINK_RENDERED"

# Expand the optional list of unused NICs into the netplan ethernets section
# and the extra WAN addresses into the WAN address list.
{
    while IFS= read -r line; do
        if [[ $line == "#__UNUSED_IFS__" ]]; then
            for ifname in $UNUSED_IFS; do
                printf '    %s:\n      dhcp4: false\n      dhcp6: false\n      accept-ra: false\n      optional: true\n' "$ifname"
            done
        elif [[ $line == "#__WAN_IP4_EXTRA__" ]]; then
            for extra in $WAN_IP4_EXTRA; do
                printf '        - %s/%s\n' "$extra" "$WAN_IP4_PREFIXLEN"
            done
        else
            printf '%s\n' "$line"
        fi
    done < "$NETPLAN_RENDERED"
} > "$NETPLAN_RENDERED.new"
mv "$NETPLAN_RENDERED.new" "$NETPLAN_RENDERED"
chmod 0600 "$NETPLAN_RENDERED"

if [[ $WIFI_VHT != "1" || $WIFI_HW_MODE != "a" ]]; then
    # 802.11ac only exists on 5 GHz -- neutralise the VHT block.
    sed -i -E 's/^(ieee80211ac|vht_capab|vht_oper_chwidth|vht_oper_centr_freq_seg0_idx)=/#\1=/' \
        "$HOSTAPD_RENDERED"
    info "802.11ac disabled (hw_mode=$WIFI_HW_MODE, vht=$WIFI_VHT)"
fi

if [[ $WIFI_WPA3_ONLY == "1" ]]; then
    sed -i \
        -e 's/^wpa_key_mgmt=.*/wpa_key_mgmt=SAE/' \
        -e 's/^ieee80211w=.*/ieee80211w=2/' \
        -e 's/^wpa_passphrase=/#wpa_passphrase=/' \
        "$HOSTAPD_RENDERED"
    info "WPA3-SAE only mode"
fi
ok "hostapd.conf rendered"
ok "netplan / nftables / dnsmasq / interface naming rendered"

# ------------------------------------------------------------ validation
log "Validating configuration"

if nft --check --file "$NFT_RENDERED"; then
    ok "nftables ruleset syntax"
else
    die "nftables ruleset failed validation"
fi

if command -v dnsmasq >/dev/null 2>&1; then
    if dnsmasq --test --conf-file="$DNSMASQ_RENDERED" 2>&1 | grep -q "syntax check OK"; then
        ok "dnsmasq syntax"
    else
        dnsmasq --test --conf-file="$DNSMASQ_RENDERED" || true
        die "dnsmasq config failed validation"
    fi
fi

if python3 -c 'import sys,yaml; yaml.safe_load(open(sys.argv[1]))' "$NETPLAN_RENDERED" 2>/dev/null; then
    ok "netplan YAML parses"
else
    warn "could not pre-parse netplan YAML (python3-yaml missing?)"
fi

# ------------------------------------------------------------ install files
log "Installing configuration files"

CHANGED_NET=0; CHANGED_SYSCTL=0; CHANGED_NFT=0; CHANGED_LINKS=0
CHANGED_HOSTAPD=0; CHANGED_DNSMASQ=0; CHANGED_RESOLVED=0

if install_managed "$NETPLAN_RENDERED"                /etc/netplan/01-router.yaml  0600; then CHANGED_NET=1; fi
if install_managed "$CONF_DIR/sysctl/99-router.conf"  /etc/sysctl.d/99-router.conf 0644; then CHANGED_SYSCTL=1; fi
if install_managed "$NFT_RENDERED"                    /etc/nftables.conf           0755; then CHANGED_NFT=1; fi
if install_managed "$NFT_SVC_RENDERED"                /etc/systemd/system/nftables.service.d/homerouter.conf 0644; then CHANGED_NFT=1; fi
if install_managed "$HOSTAPD_RENDERED"                /etc/hostapd/hostapd.conf    0600; then CHANGED_HOSTAPD=1; fi
if install_managed "$CONF_DIR/default/hostapd"        /etc/default/hostapd         0644; then CHANGED_HOSTAPD=1; fi
if install_managed "$DNSMASQ_RENDERED"                /etc/dnsmasq.d/router.conf   0644; then CHANGED_DNSMASQ=1; fi
if install_managed "$CONF_DIR/systemd/resolved-no-stub.conf" \
                   /etc/systemd/resolved.conf.d/homerouter.conf 0644; then CHANGED_RESOLVED=1; fi
if install_managed "$WAN_LINK_RENDERED" /etc/systemd/network/10-homerouter-wan.link 0644; then CHANGED_LINKS=1; fi
if install_managed "$LAN_LINK_RENDERED" /etc/systemd/network/11-homerouter-lan.link 0644; then CHANGED_LINKS=1; fi
if install_managed "$WIFI_LINK_RENDERED" /etc/systemd/network/12-homerouter-wifi.link 0644; then CHANGED_LINKS=1; fi

# Netplan yaml files from other sources (cloud-init, installer) would conflict.
shopt -s nullglob
for stale in /etc/netplan/*.yaml /etc/netplan/*.yml; do
    [[ $stale == /etc/netplan/01-router.yaml ]] && continue
    warn "other netplan file present: $stale (may conflict -- review and remove)"
done
shopt -u nullglob

if [[ $DRY_RUN -eq 1 ]]; then
    log "Dry run complete -- nothing was changed"
    exit 0
fi

if [[ $APPLY -eq 0 ]]; then
    log "Files installed; --no-apply given, skipping service activation"
    exit 0
fi

# ------------------------------------------------------------ apply
log "Applying system state"

if [[ $CHANGED_SYSCTL -eq 1 ]] || [[ $(sysctl -n net.ipv4.ip_forward) != "1" ]]; then
    sysctl --system >/dev/null
    ok "sysctl reloaded"
fi

# Wi-Fi radio must not be soft-blocked before hostapd starts.
if command -v rfkill >/dev/null 2>&1 && rfkill list wifi | grep -q "Soft blocked: yes"; then
    rfkill unblock wifi
    ok "wifi rfkill unblocked"
fi

if [[ $CHANGED_RESOLVED -eq 1 ]]; then
    systemctl restart systemd-resolved
    ok "systemd-resolved restarted (stub listener off)"
fi
if [[ -e /run/systemd/resolve/resolv.conf && ! /etc/resolv.conf -ef /run/systemd/resolve/resolv.conf ]]; then
    ln -sf /run/systemd/resolve/resolv.conf /etc/resolv.conf
    ok "/etc/resolv.conf repointed at systemd-resolved"
fi

if [[ $CHANGED_NET -eq 1 ]]; then
    netplan generate
    warn "applying netplan -- an SSH session over the reconfigured NICs may drop"
    netplan apply
    ok "netplan applied"
    # Give networkd a moment to bring the bridge up before dnsmasq/hostapd bind.
    for _ in {1..15}; do
        ip -brief link show "$BRIDGE_IF" 2>/dev/null | grep -qE "UP|UNKNOWN" && break
        sleep 1
    done
fi

if [[ $CHANGED_LINKS -eq 1 ]]; then
    udevadm control --reload-rules
    warn "interface names are fixed by MAC; reboot to apply the new names safely"
fi

# nftables: persist across reboots, reload only when needed.
systemctl enable nftables >/dev/null 2>&1 || true
if [[ $CHANGED_NFT -eq 1 ]]; then
    systemctl daemon-reload
    ok "systemd daemon reloaded for nftables override"
fi
if [[ $CHANGED_NFT -eq 1 ]] || ! nft list table inet filter >/dev/null 2>&1; then
    nft --file /etc/nftables.conf
    ok "nftables ruleset loaded"
    if [[ $DOCKER_ACTIVE -eq 1 ]]; then
        # Docker's chains were just flushed away; restarting rebuilds them.
        systemctl restart docker
        ok "docker restarted to reinstall its firewall rules"
    fi
else
    ok "nftables ruleset already current"
fi

# hostapd ships masked on Ubuntu.
systemctl unmask hostapd >/dev/null 2>&1 || true
systemctl enable hostapd >/dev/null 2>&1 || true
systemctl enable dnsmasq >/dev/null 2>&1 || true

if [[ $CHANGED_DNSMASQ -eq 1 || $CHANGED_NET -eq 1 ]]; then
    systemctl restart dnsmasq
    ok "dnsmasq restarted"
else
    systemctl is-active --quiet dnsmasq || { systemctl start dnsmasq; ok "dnsmasq started"; }
fi

if [[ $CHANGED_HOSTAPD -eq 1 || $CHANGED_NET -eq 1 ]]; then
    systemctl restart hostapd
    ok "hostapd restarted"
else
    systemctl is-active --quiet hostapd || { systemctl start hostapd; ok "hostapd started"; }
fi

# ------------------------------------------------------------ result
if (( ${#CHANGED_ITEMS[@]} )); then
    log "Changed: ${#CHANGED_ITEMS[@]} file(s); backups in $BACKUP_DIR"
else
    log "No configuration changes were necessary"
fi

log "Running health checks"
if "$REPO_DIR/scripts/verify.sh"; then
    log "Router is up."
else
    warn "deployment finished with failing health checks -- see output above"
    exit 1
fi
