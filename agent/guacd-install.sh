#!/bin/sh
# Deploy the per-workhorse guacd (remote-desktop backend) on the host
# network, keeping lab guests away from it via the §17 INPUT drop
# (handoff §16: guacd must not be reachable from player networks).
set -e

if [ "$(id -u)" -ne 0 ]; then
  echo "Run with sudo: sudo ./guacd-install.sh" >&2
  exit 1
fi

if ! command -v docker >/dev/null 2>&1; then
  echo "docker is required: sudo apt-get install -y docker.io" >&2
  exit 1
fi

MGMT_IP="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i=1; i<=NF; i++) if ($i=="src") print $(i+1)}' | head -1)"
[ -n "$MGMT_IP" ] || MGMT_IP="$(hostname -I | awk '{print $1}')"
echo "==> Management IP: $MGMT_IP (the source address of the default route)"

echo "==> guacd on host network (binds all interfaces, incl. management)"
# --network host is REQUIRED: the grant's VNC hop addresses the guest on the
# workhorse's loopback (libvirt binds VNC to 127.0.0.1). Inside a bridge
# network the container's 127.0.0.1 is not the host's, and every connection
# dies with Guacamole error 519 (UPSTREAM_NOT_FOUND).
docker rm -f ctf-guacd 2>/dev/null || true
docker run -d --name ctf-guacd --restart unless-stopped \
  --network host guacamole/guacd:1.6.0

echo "==> Firewall guard: lab guests may not reach guacd"
# The ctflab+ INPUT drop installed by isolation-install.sh covers this; the
# old demo-subnet rule (192.168.100.0/24) is obsolete after the per-lab
# network migration and is no longer added here.

echo "==> Set management_ip = \"$MGMT_IP\" in /etc/ctf/agent.toml and restart the agent."
echo "==> guacd is running; the controller reaches it at $MGMT_IP:4822."
