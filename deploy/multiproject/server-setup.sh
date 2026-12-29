#!/usr/bin/env bash
# Prepare a fresh Ubuntu (22.04/24.04, amd64 or arm64) server for insforge-mp.
# Run as a sudo-capable user:  sudo -E deploy/multiproject/server-setup.sh
#   - Docker Engine + compose plugin (official repo), user added to `docker`
#   - host firewall: allow 22, 80, 443 (Oracle images REJECT everything else
#     in iptables; the VCN Security List must ALSO allow 80/443 ingress)
#   - unattended security upgrades
#   - daily `insforge-mp backup --all` at 03:30
set -euo pipefail
[[ $EUID -eq 0 ]] || { echo "corre con sudo" >&2; exit 1; }
TARGET_USER="${SUDO_USER:-ubuntu}"
REPO="$(cd "$(dirname "$(readlink -f "$0")")/../.." && pwd)"
export DEBIAN_FRONTEND=noninteractive

echo "== Docker"
if ! command -v docker >/dev/null; then
  apt-get update -q
  apt-get install -yq ca-certificates curl gnupg
  install -m 0755 -d /etc/apt/keyrings
  curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
  chmod a+r /etc/apt/keyrings/docker.asc
  . /etc/os-release
  echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu ${VERSION_CODENAME} stable" \
    > /etc/apt/sources.list.d/docker.list
  apt-get update -q
  apt-get install -yq docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
fi
usermod -aG docker "$TARGET_USER"
# Keep container logs bounded.
if [[ ! -f /etc/docker/daemon.json ]]; then
  echo '{ "log-driver": "json-file", "log-opts": { "max-size": "20m", "max-file": "3" } }' > /etc/docker/daemon.json
  systemctl restart docker
fi
systemctl enable --now docker

echo "== Firewall (iptables del host)"
apt-get install -yq iptables-persistent netfilter-persistent openssl git >/dev/null
for p in 80 443; do
  iptables -C INPUT -p tcp --dport "$p" -m state --state NEW -j ACCEPT 2>/dev/null \
    || iptables -I INPUT 1 -p tcp --dport "$p" -m state --state NEW -j ACCEPT
done
netfilter-persistent save >/dev/null

echo "== Actualizaciones de seguridad automáticas"
apt-get install -yq unattended-upgrades >/dev/null
dpkg-reconfigure -f noninteractive unattended-upgrades

echo "== Respaldo diario"
cat > /etc/cron.d/insforge-mp-backup <<EOF
30 3 * * * $TARGET_USER $REPO/deploy/multiproject/insforge-mp backup --all >> /home/$TARGET_USER/insforge-mp-backup.log 2>&1
EOF

echo "== Webs (Node.js, pm2, usuario insforge-apps)"
"$REPO/deploy/multiproject/apps-setup.sh"

echo "Listo. Cierra y abre la sesión SSH para usar docker sin sudo."
