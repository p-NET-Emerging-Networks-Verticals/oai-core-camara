#!/usr/bin/env bash
# Prepares an Ubuntu 22.04/24.04 VM to run this core:
#   - Docker Engine and the compose plugin, from Docker's apt repository
#   - the sctp (N2) and tun (the UPF's UE-side interface) modules loaded now and at boot
#   - IPv4 forwarding on, for UE traffic between the UPF's tun0 and N6
#
#   sudo scripts/prepare-host.sh
#
# Safe to run again: each step is skipped when already done. Environment:
#   SKIP_DOCKER=1   don't install Docker (e.g. it's managed some other way)
#
# Modified by P-NET (2026) from scripts/prepare-host.sh of free5gc-core-camara (Apache-2.0): no gtp5g, which OAI's
# simple-switch UPF doesn't use; the tun module instead. See NOTICE.
set -euo pipefail

log()  { echo -e "\n==> $*"; }
die()  { echo "ERROR: $*" >&2; exit 1; }

[[ $EUID -eq 0 ]] || die "run as root: sudo $0"

# ---- OS ----
# shellcheck disable=SC1091
. /etc/os-release
case "${ID}:${VERSION_ID}" in
  ubuntu:22.04 | ubuntu:24.04) ;;
  *) die "supported: Ubuntu 22.04, 24.04 (this is ${PRETTY_NAME:-unknown})" ;;
esac
KVER="$(uname -r)"
echo "Ubuntu ${VERSION_ID}, kernel ${KVER}"

export DEBIAN_FRONTEND=noninteractive

# ---- Packages ----
log "Installing tools"
apt-get update -q
apt-get install -y -q --no-install-recommends \
  ca-certificates curl gnupg gettext-base iproute2 iptables iputils-ping kmod

# ---- Docker ----
if [[ "${SKIP_DOCKER:-0}" == 1 ]]; then
  log "Docker: skipped (SKIP_DOCKER=1)"
elif command -v docker >/dev/null && docker compose version >/dev/null 2>&1; then
  log "Docker: already installed ($(docker --version | cut -d, -f1), $(docker compose version --short 2>/dev/null || echo compose))"
else
  log "Installing Docker Engine and the compose plugin"
  install -m 0755 -d /etc/apt/keyrings
  curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
  chmod a+r /etc/apt/keyrings/docker.asc
  echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu ${VERSION_CODENAME} stable" \
    > /etc/apt/sources.list.d/docker.list
  apt-get update -q
  apt-get install -y -q docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
  systemctl enable --now docker
fi
if [[ -n "${SUDO_USER:-}" && "${SUDO_USER}" != root ]] && getent group docker >/dev/null \
   && ! id -nG "$SUDO_USER" | grep -qw docker; then
  usermod -aG docker "$SUDO_USER"
  echo "Added ${SUDO_USER} to the docker group: log out and in again to use docker without sudo"
fi

# ---- Modules at boot, forwarding ----
log "Loading sctp and tun now and at boot; enabling IPv4 forwarding"
modprobe sctp || die "the kernel has no sctp module (needed for N2): apt-get install linux-modules-extra-${KVER}"
modprobe tun || true
[[ -c /dev/net/tun ]] || die "no /dev/net/tun: the UPF needs the tun driver"
cat > /etc/modules-load.d/oai-core.conf <<'EOF'
# oai-core-camara: N2 (NGAP over SCTP) and the UPF's UE-side interface
sctp
tun
EOF
cat > /etc/sysctl.d/99-oai-core.conf <<'EOF'
# oai-core-camara: route UE traffic between the UPF's tun0 and N6
net.ipv4.ip_forward = 1
EOF
sysctl -q -p /etc/sysctl.d/99-oai-core.conf

# ---- Summary ----
log "Done"
cat <<EOF
  Docker:   $(docker --version 2>/dev/null | cut -d, -f1 || echo "not installed")
  sctp:     $(lsmod | grep -q '^sctp' && echo loaded || echo "not loaded")
  tun:      $([[ -c /dev/net/tun ]] && echo present || echo missing)
  forward:  net.ipv4.ip_forward=$(sysctl -n net.ipv4.ip_forward)

Next, from the repository: edit .env (cp .env.example .env), then
  scripts/configure.sh
  docker compose up -d
If a host firewall is on, open: 38412/sctp (N2) and 2152/udp (N3) from the gNB;
8080 and 9090-9095/tcp from where the APIs are used; and everything in on the core's bridge,
where the SMF reaches the UPF (e.g. ufw allow in on oai-core).
EOF
