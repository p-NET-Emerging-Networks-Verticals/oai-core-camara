#!/usr/bin/env bash
# N6: the interface UE traffic leaves by towards the internet.
#
# The UPF runs on the host's network: UE packets come out of its tun0, and it NATs them to the address of its N6
# interface (N6_IF, else the interface of the default route when configure.sh ran). They must also be routed out of
# that interface. With one default route that is a given. On a VM with several networks (several DHCP default
# routes) the kernel picks one, which may have no internet or not be N6_IF: UEs then attach but get no data. Setting
# N6_IF sends UE traffic out of that interface instead, without changing the host's own routing.
#
#   sudo scripts/n6.sh up          apply N6_IF/N6_GW from .env, then check internet access through N6
#   sudo scripts/n6.sh check       show the N6 routing and check internet access through it
#   sudo scripts/n6.sh down        remove the N6 routing (back to the host's default route)
#   sudo scripts/n6.sh install     apply it at every boot (systemd unit oai-core-n6.service), and now
#   sudo scripts/n6.sh uninstall   remove the unit and the routing
#
# How: packets that come in from tun0 use the main routing table except its default routes, and then a table whose
# only route is the default through N6. Nothing else is affected: the host's own traffic, the gNB's N2/N3 and the
# API clients keep the host's routing.
#
# Modified by P-NET (2026) from scripts/n6.sh of free5gc-core-camara (Apache-2.0): routes by tun0 instead of marking
# the connections of a Docker network. See NOTICE.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

TUN=tun0                     # the UPF's UE-side interface
TABLE=5006                   # routing table holding the default route through N6
PREF=5005                    # ip rule priorities PREF and PREF+1, before the main table (32766)
UNIT=oai-core-n6.service

die()  { echo "ERROR: $*" >&2; exit 1; }
warn() { echo "WARNING: $*" >&2; }

[[ $EUID -eq 0 ]] || die "run as root: sudo $0 ${1:-}"

load_env() {
  [[ -f "$ROOT/.env" ]] || die "no .env: run scripts/configure.sh first"
  set -a
  # shellcheck disable=SC1091
  source "$ROOT/.env"
  set +a
  N6_IF="${N6_IF:-}"
  N6_GW="${N6_GW:-}"
  CHECK_IP="${UE_DNS:-8.8.8.8}"
}

# The gateway of N6_IF: N6_GW, or its default route in the main table, or its DHCP lease (systemd-networkd)
n6_gateway() {
  if [[ -n "$N6_GW" ]]; then echo "$N6_GW"; return; fi
  local gw idx
  gw="$(ip -4 route show default dev "$N6_IF" 2>/dev/null | awk '/ via /{for (i = 1; i < NF; i++) if ($i == "via") { print $(i + 1); exit }}')"
  if [[ -z "$gw" ]]; then
    idx="$(cat "/sys/class/net/$N6_IF/ifindex" 2>/dev/null || true)"
    [[ -n "$idx" && -f "/run/systemd/netif/leases/$idx" ]] \
      && gw="$(sed -n -E 's/^ROUTER=([0-9.]+).*/\1/p' "/run/systemd/netif/leases/$idx" | head -1)"
  fi
  echo "$gw"
}

remove_routing() {
  while ip rule del pref "$PREF" 2>/dev/null; do :; done
  while ip rule del pref "$((PREF + 1))" 2>/dev/null; do :; done
  ip route flush table "$TABLE" 2>/dev/null || true
}

apply_routing() {
  ip link show "$N6_IF" >/dev/null 2>&1 || die "N6_IF=$N6_IF: no such interface (ip -br link)"
  ip -4 -o addr show dev "$N6_IF" | grep -q inet || die "N6_IF=$N6_IF has no IPv4 address"
  local gw
  gw="$(n6_gateway)"
  [[ -n "$gw" ]] || die "no gateway found for N6_IF=$N6_IF: set N6_GW in .env"

  remove_routing
  ip route add default via "$gw" dev "$N6_IF" table "$TABLE"
  # iif works before tun0 exists: the rules wait for the UPF to create it
  ip rule add iif "$TUN" lookup main suppress_prefixlength 0 pref "$PREF"
  ip rule add iif "$TUN" lookup "$TABLE" pref "$((PREF + 1))"
  echo "N6: UE traffic leaves by $N6_IF via $gw"

  # Replies arrive on N6_IF from addresses the main table may route through another interface:
  # strict reverse-path filtering (1) would drop them.
  local rpf
  rpf="$(( $(sysctl -n net.ipv4.conf.all.rp_filter) > $(sysctl -n "net.ipv4.conf.$N6_IF.rp_filter") \
          ? $(sysctl -n net.ipv4.conf.all.rp_filter) : $(sysctl -n "net.ipv4.conf.$N6_IF.rp_filter") ))"
  [[ "$rpf" != 1 ]] || warn "strict rp_filter on $N6_IF drops the replies: sysctl -w net.ipv4.conf.all.rp_filter=2 net.ipv4.conf.$N6_IF.rp_filter=2"
}

show_routing() {
  if [[ -z "$N6_IF" ]]; then
    echo "N6_IF not set: UE traffic follows the host's default route:"
    ip -4 route show default | sed 's/^/  /'
    [[ "$(ip -4 route show default | wc -l)" -le 1 ]] \
      || warn "several default routes: the kernel picks one. Set N6_IF in .env to the interface with internet access"
  elif ip rule show pref "$((PREF + 1))" | grep -q .; then
    echo "N6: $(ip route show table "$TABLE" | head -1)"
  else
    warn "N6_IF=$N6_IF is set, but the N6 routing isn't applied: sudo $0 up"
  fi
  if ip link show "$TUN" >/dev/null 2>&1; then
    # A UE address: the pool's second (the UPF holds the first, on tun0)
    local ue="${UE_POOL%/*}"
    ue="${ue%.*}.$(( ${ue##*.} + 2 ))"
    echo "A UE's packet to $CHECK_IP: $(ip -4 route get "$CHECK_IP" from "$ue" iif "$TUN" 2>&1 | head -1)"
  else
    echo "($TUN doesn't exist: the UPF isn't running)"
  fi
  local snat
  snat="$(iptables -t nat -S POSTROUTING | grep -- '-j SNAT' | grep -- "-s ${UE_POOL:-}" || true)"
  [[ -z "$snat" ]] || echo "UPF's NAT: ${snat#-A POSTROUTING }"
}

# Internet access out of the N6 interface: ping first, then TCP to port 53 where ICMP is blocked
check_internet() {
  local ok=0 dev="${N6_IF:-}" how
  if [[ -n "$dev" ]]; then
    how="through $dev"
    ping -c 3 -W 2 -q -I "$dev" "$CHECK_IP" >/dev/null 2>&1 \
      || timeout 5 bash -c "</dev/tcp/$CHECK_IP/53" 2>/dev/null \
      || ok=1
  else
    how="through the host's default route"
    ping -c 3 -W 2 -q "$CHECK_IP" >/dev/null 2>&1 \
      || timeout 5 bash -c "</dev/tcp/$CHECK_IP/53" 2>/dev/null \
      || ok=1
  fi
  if [[ $ok == 0 ]]; then
    echo "Internet through N6: OK ($CHECK_IP reachable $how)"
  else
    echo "Internet through N6: FAILED ($CHECK_IP unreachable $how)" >&2
    echo "  Find an interface with access: for i in \$(ls /sys/class/net); do ping -c1 -W2 -I \$i $CHECK_IP >/dev/null 2>&1 && echo \$i; done" >&2
    echo "  then set N6_IF (and N6_GW if needed) in .env, run scripts/configure.sh, docker compose up -d --force-recreate oai-upf, and: sudo $0 up" >&2
    return 1
  fi
}

install_unit() {
  cat > "/etc/systemd/system/$UNIT" <<EOF
# oai-core-camara: route UE traffic to the internet through N6_IF from $ROOT/.env
[Unit]
Description=oai-core-camara N6 routing
Wants=network-online.target
After=network-online.target docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=$ROOT/scripts/n6.sh up --no-check
ExecStop=$ROOT/scripts/n6.sh down

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable "$UNIT" >/dev/null
  systemctl restart "$UNIT"
  echo "Installed $UNIT: N6 routing is applied at every boot. After changing N6_IF/N6_GW: sudo systemctl restart $UNIT"
}

cmd="${1:-}"
case "$cmd" in
  up)
    load_env
    if [[ -z "$N6_IF" ]]; then
      remove_routing
      echo "N6_IF not set: UE traffic follows the host's default route"
    else
      apply_routing
    fi
    [[ "${2:-}" == --no-check ]] && exit 0
    show_routing
    check_internet
    ;;
  check | status)
    load_env
    show_routing
    check_internet
    ;;
  down)
    remove_routing
    echo "N6 routing removed: UE traffic follows the host's default route"
    ;;
  install)
    load_env
    install_unit
    check_internet || true
    ;;
  uninstall)
    systemctl disable --now "$UNIT" 2>/dev/null || true
    rm -f "/etc/systemd/system/$UNIT"
    systemctl daemon-reload
    remove_routing
    echo "Removed $UNIT and the N6 routing"
    ;;
  *)
    sed -n '2,/^set -euo/{/^set -euo/d;s/^# \{0,1\}//;p}' "$0"
    exit 2
    ;;
esac
