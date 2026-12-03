#!/usr/bin/env bash
# Renders config/config.yaml (every OAI NF) and config/oai-em.yaml from templates/ with the site settings in .env,
# after checking them. Run it after editing .env, then (re)start the stack: docker compose up -d
#
#   scripts/configure.sh          create .env from .env.example if missing, fill empty values, render
#
# Safe to run again: it only rewrites the files rendered from templates/ and empty values in .env.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

die()  { echo "ERROR: $*" >&2; exit 1; }
warn() { echo "WARNING: $*" >&2; }

command -v envsubst >/dev/null || die "envsubst not found: apt-get install gettext-base (scripts/prepare-host.sh does it)"

if [[ ! -f .env ]]; then
  cp .env.example .env
  echo "Created .env from .env.example: review it, then run this script again if you change it."
fi

# Sets KEY=VALUE in .env, replacing an existing line
set_env() {
  if grep -qE "^$1=" .env; then
    sed -i -E "s|^$1=[^#]*|$1=$2 |" .env
  else
    echo "$1=$2" >> .env
  fi
}

set -a
# shellcheck disable=SC1091
source .env
set +a

# The address and interface of the default route
default_ip() { ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "src") { print $(i + 1); exit }}'; }
default_if() { ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "dev") { print $(i + 1); exit }}'; }
# The interface holding an address
if_of_ip() { ip -4 -o addr show | awk -v ip="$1" '{split($4, a, "/"); if (a[1] == ip) { print $2; exit }}'; }

for var in N2_IP N3_IP; do
  if [[ -z "${!var:-}" ]]; then
    ip="$(default_ip)"
    [[ -n "$ip" ]] || die "$var is empty and no default route to guess it from: set it in .env"
    printf -v "$var" '%s' "$ip"
    set_env "$var" "$ip"
    echo "$var not set: using $ip (default route), saved in .env"
  fi
done

# MySQL takes its passwords when its volume is created; generate them once
for var in DB_PASSWORD DB_ROOT_PASSWORD; do
  if [[ -z "${!var:-}" ]]; then
    pw="$(head -c 18 /dev/urandom | base64 | tr -d '/+=')"
    printf -v "$var" '%s' "$pw"
    set_env "$var" "$pw"
    echo "$var not set: generated one, saved in .env"
  fi
done

API_BIND_IP="${API_BIND_IP:-0.0.0.0}"
if [[ -z "${API_HOST:-}" ]]; then
  if [[ "$API_BIND_IP" == 0.0.0.0 ]]; then API_HOST="$N2_IP"; else API_HOST="$API_BIND_IP"; fi
  set_env API_HOST "$API_HOST"
  echo "API_HOST not set: using $API_HOST, saved in .env"
fi

# ---- Checks ----
ipv4='^[0-9]{1,3}(\.[0-9]{1,3}){3}$'
[[ "${MCC:-}" =~ ^[0-9]{3}$ ]]          || die "MCC must be 3 digits (got '${MCC:-}')"
[[ "${MNC:-}" =~ ^[0-9]{2,3}$ ]]        || die "MNC must be 2 or 3 digits (got '${MNC:-}')"
[[ "${TAC:-}" =~ ^[0-9a-fA-F]{6}$ ]]    || die "TAC must be 6 hex digits, e.g. 000064 for TAC 100 (got '${TAC:-}')"
[[ "${SST:-}" =~ ^[0-9]{1,3}$ && "$SST" -le 255 ]] || die "SST must be 0-255 (got '${SST:-}')"
[[ "${DNN:-}" =~ ^[A-Za-z0-9.-]+$ ]]    || die "DNN must be letters, digits, dots and dashes (got '${DNN:-}')"
[[ "${UE_POOL:-}" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}/[0-9]{1,2}$ ]] || die "UE_POOL must be an IPv4 CIDR (got '${UE_POOL:-}')"
[[ "${UE_DNS:-}" =~ $ipv4 ]]            || die "UE_DNS must be an IPv4 address (got '${UE_DNS:-}')"
[[ "${UE_POOL%%/*}" == 192.168.70.* ]] && die "UE_POOL overlaps the core's Docker network 192.168.70.128/26"
for var in DB_PASSWORD DB_ROOT_PASSWORD; do
  # They go into YAML, a shell environment and a JDBC connection unquoted
  [[ "${!var}" =~ ^[A-Za-z0-9_-]{8,}$ ]] || die "$var must be at least 8 letters, digits, '_' or '-'"
done
[[ "$N2_IP" =~ $ipv4 ]] || die "N2_IP must be an IPv4 address (got '$N2_IP')"
[[ -n "$(if_of_ip "$N2_IP")" ]] || warn "N2_IP=$N2_IP is not an address of this host: docker compose won't be able to publish on it"
[[ "$N3_IP" =~ $ipv4 ]] || die "N3_IP must be an IPv4 address (got '$N3_IP')"
# The UPF runs on the host's network and listens on the interface itself: it must be this host's
N3_IF="$(if_of_ip "$N3_IP")"
[[ -n "$N3_IF" ]] || die "N3_IP=$N3_IP is not an address of this host (ip -br addr): the UPF listens for GTP-U on it"
[[ "$(sysctl -n net.ipv4.ip_forward 2>/dev/null || echo 0)" == 1 ]] \
  || warn "IPv4 forwarding is off: UEs will get no data (sudo scripts/prepare-host.sh turns it on)"

# ---- N6: where UE traffic reaches the internet ----
N6_IF="${N6_IF:-}"
N6_GW="${N6_GW:-}"
n6_ok=
if [[ -n "$N6_IF" ]]; then
  ip link show "$N6_IF" >/dev/null 2>&1 || die "N6_IF=$N6_IF is not an interface of this host (ip -br link)"
  ip -4 -o addr show dev "$N6_IF" | grep -q inet || die "N6_IF=$N6_IF has no IPv4 address"
  [[ -z "$N6_GW" || "$N6_GW" =~ $ipv4 ]] || die "N6_GW must be an IPv4 address (got '$N6_GW')"
  if [[ -z "$N6_GW" ]] && ! ip -4 route show default dev "$N6_IF" | grep -q via; then
    warn "N6_IF=$N6_IF has no default route to take the gateway from: set N6_GW in .env (scripts/n6.sh also reads DHCP leases)"
  fi
  # ping -I binds to the interface: it tests N6_IF's own default route, the gateway scripts/n6.sh uses by default
  if ip -4 route show default dev "$N6_IF" | grep -q via; then
    ping -c 2 -W 2 -q -I "$N6_IF" "$UE_DNS" >/dev/null 2>&1 && n6_ok=yes || n6_ok=no
  fi
  [[ "$n6_ok" != no ]] || warn "N6_IF=$N6_IF: no internet access through it ($UE_DNS unreachable): UEs will get no data"
  UPF_N6_IF="$N6_IF"
else
  UPF_N6_IF="$(default_if)"
  [[ -n "$UPF_N6_IF" ]] || die "N6_IF is empty and the host has no default route: set N6_IF in .env"
  defaults="$(ip -4 route show default | awk '{for (i = 1; i < NF; i++) if ($i == "dev") print $(i + 1)}' | sort -u)"
  if [[ "$(echo "$defaults" | grep -c .)" -gt 1 ]]; then
    warn "N6_IF is empty and the host has default routes through several interfaces ($(echo "$defaults" | paste -sd ' ')):" \
         "UE traffic leaves by whichever the kernel picks, and the UPF NATs it only on $UPF_N6_IF. Set N6_IF in .env."
  fi
  ping -c 2 -W 2 -q "$UE_DNS" >/dev/null 2>&1 && n6_ok=yes || n6_ok=no
  [[ "$n6_ok" == yes ]] || warn "no internet access through the host's default route ($UE_DNS unreachable): UEs will get no data"
fi

# ---- Quality profiles: oai-em's and the PCF's must name the same QoS ----
# name<TAB>5qi of every profile, and of every qos_references entry
profiles="$(awk '/^[[:space:]]*- name:/ {n = $3} /^[[:space:]]*fiveQi:/ && n {print n "\t" $2; n = ""}' templates/oai-em.yaml | sort)"
references="$(cat config/pcf/qos_references/*.yaml \
  | awk '/^[A-Za-z0-9_.-]+:[[:space:]]*$/ {n = $1; sub(/:$/, "", n)} /^[[:space:]]+5qi:/ && n {print n "\t" $2; n = ""}' | sort)"
[[ -n "$profiles" ]] || die "templates/oai-em.yaml has no quality profiles"
mismatch="$(comm -23 <(echo "$profiles") <(echo "$references"))"
if [[ -n "$mismatch" ]]; then
  die "quality profiles without a qos_references entry of the same name and 5QI (config/pcf/qos_references/):" \
      "$(echo "$mismatch" | awk -F'\t' '{printf "%s (5QI %s) ", $1, $2}')"
fi

export MCC MNC TAC SST DNN UE_POOL UE_DNS N3_IF UPF_N6_IF DB_PASSWORD

# ---- Render ----
# shellcheck disable=SC2016 # literal names: envsubst substitutes only these
VARS='${MCC} ${MNC} ${TAC} ${SST} ${DNN} ${UE_POOL} ${UE_DNS} ${N3_IF} ${UPF_N6_IF} ${DB_PASSWORD}'
for tmpl in templates/*.yaml; do
  name="$(basename "$tmpl")"
  {
    echo "# GENERATED by scripts/configure.sh from templates/$name and .env: edit those, not this file."
    envsubst "$VARS" < "$tmpl"
  } > "config/$name.tmp"
  chmod 0644 "config/$name.tmp"
  mv "config/$name.tmp" "config/$name"
done

n6_desc="$UPF_N6_IF${N6_GW:+ via $N6_GW}${n6_ok:+ (internet: $n6_ok)}"
cat <<EOF
Rendered config/ for PLMN $MCC/$MNC, TAC $TAC, slice SST $SST, DNN $DNN, UE pool $UE_POOL.
  gNB → AMF (N2, SCTP 38412): $N2_IP
  gNB → UPF (N3, UDP 2152):   $N3_IP ($N3_IF)
  UPF → internet (N6):        $n6_desc
  quality profiles:           $(echo "$profiles" | cut -f1 | paste -sd ' ')
Next: docker compose up -d   (or, if it's running: docker compose up -d --force-recreate)
EOF
if [[ -n "$N6_IF" ]]; then
  echo "      sudo scripts/n6.sh install   (routes N6 through $N6_IF now and at every boot; after changing it: sudo scripts/n6.sh up)"
fi
