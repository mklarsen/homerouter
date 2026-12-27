#!/usr/bin/env bash
#
# homerouter -- offline self-test: render every template and validate the result.
# Runs in CI and locally; changes nothing on the system.
#
#   ./scripts/selftest.sh            # uses .env, or .env.example as a fallback
#
set -Eeuo pipefail

REPO_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=scripts/lib.sh
source "$REPO_DIR/scripts/lib.sh"

CONF_DIR="$REPO_DIR/config"
WORK_DIR="$(mktemp -d)"
trap 'rm -rf -- "$WORK_DIR"' EXIT

if [[ ! -f "$REPO_DIR/.env" ]]; then
    info "no .env -- self-testing against .env.example"
    cp "$REPO_DIR/.env.example" "$WORK_DIR/.env"
    ENV_SOURCE="$WORK_DIR"
else
    ENV_SOURCE="$REPO_DIR"
fi

log "Loading configuration"
load_env "$ENV_SOURCE"
ok "config loaded (WAN ${WAN_IP4_PRIMARY:-unset}, LAN ${LAN_IP4}/${LAN_PREFIXLEN4})"

run_pass() {
    local mode="$1" out="$WORK_DIR/srv$1" docker_host_rule
    mkdir -p "$out"

    # Optional blocks share the mode switch, so both rendered variants are
    # validated without changing the host.
    SRV_ENABLE_OVERRIDE="$mode" VPN_ENABLE_OVERRIDE="$mode" GW_ENABLE_OVERRIDE="$mode" \
        DOCKER_COMPAT_OVERRIDE="$mode" DOCKER_HOST_INPUT_ENABLE_OVERRIDE="$mode" \
        DOCKER_HOST_INPUT_TCP_PORT_OVERRIDE="5005" load_env "$ENV_SOURCE"
    docker_host_rule="iifname \"br-*\" ip saddr $DOCKER_HOST_INPUT_NET4 ip daddr $LAN_IP4 tcp dport $DOCKER_HOST_INPUT_TCP_PORT accept"

    log "Rendering templates (SRV_ENABLE=$mode)"
    render_template "$CONF_DIR/hostapd/hostapd.conf.template"   "$out/hostapd.conf"
    render_template "$CONF_DIR/netplan/01-router.yaml.template" "$out/01-router.yaml"
    render_template "$CONF_DIR/nftables/nftables.conf.template" "$out/nftables.conf"
    render_template "$CONF_DIR/dnsmasq/router.conf.template"    "$out/router.conf"
    ok "4 templates rendered"

    # shellcheck disable=SC2016  # the ${...} pattern is matched literally
    if grep -rn '\${[A-Z0-9_]\+}' "$out" >/dev/null 2>&1; then
        # shellcheck disable=SC2016
        grep -rn '\${[A-Z0-9_]\+}' "$out" || true
        die "unsubstituted variables left in the rendered output"
    fi
    ok "no unresolved placeholders"

    if command -v nft >/dev/null 2>&1; then
        check "nftables ruleset syntax" nft --check --file "$out/nftables.conf"
    else
        warn "nft not installed -- skipping firewall syntax check"
    fi

    if [[ $mode == "1" ]]; then
        check "Docker-to-host rule uses configured subnet and port" grep -Fq \
            "$docker_host_rule" \
            "$out/nftables.conf"
    else
        check "Docker-to-host rule remains commented by default" grep -Fq \
            "#         $docker_host_rule" \
            "$out/nftables.conf"
    fi

    if [[ $mode == "1" ]]; then
        check "WireGuard port open on the WAN" grep -Fq \
            "iifname \$WAN udp dport $VPN_PORT limit rate 30/second accept" "$out/nftables.conf"
        check "VPN peers isolated from the LAN" bash -c \
            "! grep -qE '^ +iifname \\\$WG oifname \\\$LAN accept' '$out/nftables.conf'"
    else
        check "WireGuard port stays closed by default" bash -c \
            "! grep -qE '^ +iifname \\\$WAN udp dport $VPN_PORT' '$out/nftables.conf'"
    fi

    if command -v dnsmasq >/dev/null 2>&1; then
        check "dnsmasq syntax" bash -c \
            "dnsmasq --test --conf-file='$out/router.conf' 2>&1 | grep -q 'syntax check OK'"
    else
        warn "dnsmasq not installed -- skipping DHCP/DNS syntax check"
    fi

    if [[ $mode == "1" ]]; then
        check "tunnel handshake pinned to the WAN address" grep -Fq \
            "iifname \$WAN ip daddr \$GWADDR udp dport $GW_PORT limit rate 30/second accept" "$out/nftables.conf"
        check "tunnel address defined" grep -Fq "define GWADDR  = $GW_WAN_IP" "$out/nftables.conf"
        check "SSH to the router only for the admin group" grep -Fq \
            "iifname \$GW ip saddr @gw_admin_peers tcp dport 22 accept" "$out/nftables.conf"
        check "SSH to the router is allowed by exactly one rule (admin group)" \
            test "$(grep -cE 'iifname [$]GW .*dport 22 ' "$out/nftables.conf")" = 1
        check "user group limited to the configured TCP ports" grep -Fq \
            "ct original protocol tcp ct original proto-dst { $GW_USER_TCP_PORTS } accept" "$out/nftables.conf"
        check "tunnel peers are not forwarded to the WAN" bash -c \
            "! grep -qE 'iifname [\$]GW oifname [\$]WAN' '$out/nftables.conf'"
        check "tunnel traffic is dropped before the Docker accepts" bash -c \
            "awk '/tunnel: default deny/{d=NR} /docker user networks/{if(!u)u=NR} END{exit !(d && u && d<u)}' '$out/nftables.conf'"
        check "tunnel peers are not NATed" bash -c \
            "! grep -E '[\$]GW|GWNET4' '$out/nftables.conf' | grep -qE 'snat|masquerade'"
        check "peers are included from $GW_PEERS_DIR" grep -Fxq "include \"$GW_PEERS_DIR/*.nft\"" "$out/nftables.conf"
        check "dnsmasq answers on the tunnel interface" grep -Fxq "interface=$GW_IF" "$out/router.conf"
        check "dnsmasq serves no DHCP on the tunnel interface" grep -Fxq "no-dhcp-interface=$GW_IF" "$out/router.conf"
    else
        check "tunnel gateway leaves no trace by default" bash -c \
            "! grep -qE 'GWNET4|GWADDR|gw_admin_peers|gw_user_peers|#gw-off#|interface=$GW_IF' '$out/nftables.conf' '$out/router.conf'"
        # shellcheck disable=SC2016  # the ${...} tokens are matched literally
        grep -vF -e '${GW_CMT}' -e '${GW_USER_CMT}' "$CONF_DIR/nftables/nftables.conf.template" \
            > "$out/nftables.nogw.template"
        # shellcheck disable=SC2016
        grep -vF -e '${GW_CMT}' "$CONF_DIR/dnsmasq/router.conf.template" > "$out/router.nogw.template"
        render_template "$out/nftables.nogw.template" "$out/nftables.nogw.conf"
        render_template "$out/router.nogw.template"   "$out/router.nogw.conf"
        check "disabled gateway renders byte-identical nftables.conf" cmp -s "$out/nftables.conf" "$out/nftables.nogw.conf"
        check "disabled gateway renders byte-identical dnsmasq config" cmp -s "$out/router.conf" "$out/router.nogw.conf"
    fi

    if python3 -c 'import yaml' >/dev/null 2>&1; then
        check "netplan YAML parses" python3 -c \
            'import sys,yaml; yaml.safe_load(open(sys.argv[1]))' "$out/01-router.yaml"
    else
        warn "python3-yaml not installed -- skipping netplan YAML check"
    fi

    check "hostapd has an ssid"      grep -q '^ssid=..*' "$out/hostapd.conf"
    check "hostapd has a passphrase" grep -qE '^(wpa_passphrase|sae_password)=..*' "$out/hostapd.conf"

    if [[ $mode == "1" ]]; then
        check "server bridge configured"  grep -q "^    $SRV_BRIDGE_IF:" "$out/01-router.yaml"
        check "server DHCP range present" grep -q "^dhcp-range=set:srv," "$out/router.conf"
        check "server isolated from LAN" bash -c \
            "! grep -qE '^ +iifname \\\$SRV oifname \\\$LAN accept' '$out/nftables.conf'"
    fi
}

# The optional server segment changes every rendered file, so validate both
# states regardless of what .env says.
for mode in 0 1; do
    run_pass "$mode"
done

echo
if (( FAILED_CHECKS == 0 )); then
    ok "self-test passed"
    exit 0
fi
err "$FAILED_CHECKS check(s) failed"
exit 1
