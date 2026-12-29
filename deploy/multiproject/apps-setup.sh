#!/usr/bin/env bash
# Prepare the server to host web apps (insforge-mp app ...). Idempotent.
# Run as a sudo-capable user:  sudo -E deploy/multiproject/apps-setup.sh
#   - Node.js 22 LTS (NodeSource) + pm2 + corepack (pnpm/yarn)
#   - system user `insforge-apps` (no login, no sudo, no docker) that owns and
#     runs every app; pm2 starts at boot as that user
#   - APPS_HOME (default /srv/insforge-apps)
#   - firewall: ports 4001-4999 reachable ONLY from Docker networks (the
#     proxy); the internet still only sees 22/80/443
#   - /usr/local/bin/insforge-mp, so `ssh server insforge-mp ...` works
set -euo pipefail
[[ $EUID -eq 0 ]] || { echo "corre con sudo" >&2; exit 1; }
TARGET_USER="${SUDO_USER:-ubuntu}"
APPS_HOME="${APPS_HOME:-/srv/insforge-apps}"
APPS_USER=insforge-apps
APPS_USER_HOME=/var/lib/insforge-apps
HERE="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
export DEBIAN_FRONTEND=noninteractive
# sudo -E keeps the caller's HOME: never let root's pm2 write there.
export HOME=/root PM2_HOME=/root/.pm2
apt() { apt-get -o DPkg::Lock::Timeout=600 "$@"; }

echo "== Node.js 22"
if ! command -v node >/dev/null || [[ "$(node -p 'process.versions.node.split(".")[0]')" -lt 20 ]]; then
  apt update -q
  apt install -yq ca-certificates curl gnupg
  install -m 0755 -d /etc/apt/keyrings
  curl -fsSL https://deb.nodesource.com/gpgkey/nodesource-repo.gpg.key | gpg --dearmor --yes -o /etc/apt/keyrings/nodesource.gpg
  echo "deb [signed-by=/etc/apt/keyrings/nodesource.gpg] https://deb.nodesource.com/node_22.x nodistro main" \
    > /etc/apt/sources.list.d/nodesource.list
  apt update -q
  apt install -yq nodejs
fi
command -v pm2 >/dev/null || npm install -g pm2@latest --no-audit --no-fund >/dev/null
corepack enable || true
echo "node $(node -v), pm2 $(node -p "require('$(npm root -g)/pm2/package.json').version")"

echo "== Usuario $APPS_USER"
id "$APPS_USER" >/dev/null 2>&1 || useradd --system --create-home --home-dir "$APPS_USER_HOME" --shell /usr/sbin/nologin "$APPS_USER"
chmod 750 "$APPS_USER_HOME"
# The admin user runs builds/pm2 as insforge-apps (never the reverse).
echo "$TARGET_USER ALL=($APPS_USER) NOPASSWD: ALL" > /etc/sudoers.d/insforge-apps
chmod 440 /etc/sudoers.d/insforge-apps
visudo -cf /etc/sudoers.d/insforge-apps >/dev/null

echo "== Carpeta $APPS_HOME"
install -d -m 755 -o "$APPS_USER" -g "$APPS_USER" "$APPS_HOME"

echo "== pm2 al arranque"
asapp() { sudo -u "$APPS_USER" -H env PM2_HOME="$APPS_USER_HOME/.pm2" "$@"; }
pm2 startup systemd -u "$APPS_USER" --hp "$APPS_USER_HOME" >/dev/null
systemctl enable "pm2-$APPS_USER" >/dev/null 2>&1 || true
# Let systemd own the daemon (it resurrects the saved apps at boot).
systemctl is-active --quiet "pm2-$APPS_USER" || { asapp pm2 kill >/dev/null 2>&1 || true; systemctl start "pm2-$APPS_USER"; }
if ! asapp pm2 jlist 2>/dev/null | grep -q pm2-logrotate; then
  asapp pm2 install pm2-logrotate >/dev/null 2>&1 || echo "aviso: no se pudo instalar pm2-logrotate"
  asapp pm2 set pm2-logrotate:max_size 10M >/dev/null 2>&1 || true
  asapp pm2 set pm2-logrotate:retain 5 >/dev/null 2>&1 || true
fi
asapp pm2 save --force >/dev/null

echo "== Firewall: 4001-4999 solo desde redes Docker"
dpkg -s netfilter-persistent >/dev/null 2>&1 || apt install -yq iptables-persistent netfilter-persistent >/dev/null
for net in 172.16.0.0/12 192.168.0.0/16; do
  iptables -C INPUT -s "$net" -p tcp --dport 4001:4999 -j ACCEPT 2>/dev/null \
    || iptables -I INPUT 1 -s "$net" -p tcp --dport 4001:4999 -j ACCEPT
done
netfilter-persistent save >/dev/null

echo "== Acciones del panel sobre las webs (borrar, reiniciar, detener)"
MP_HOME_DIR="${MP_HOME:-/home/$TARGET_USER/insforge-mp}"
install -d -m 700 -o "$TARGET_USER" -g "$TARGET_USER" "$MP_HOME_DIR" \
  "$MP_HOME_DIR/app-requests" "$MP_HOME_DIR/app-requests.tmp" "$MP_HOME_DIR/app-results"
cat > /etc/systemd/system/insforge-mp-apps.service <<UNIT
[Unit]
Description=insforge-mp: web app requests from the panel
# Requests can come in bursts; the script validates every one of them.
StartLimitIntervalSec=0
[Service]
Type=oneshot
User=$TARGET_USER
Environment=MP_HOME=$MP_HOME_DIR
ExecStart=$HERE/insforge-mp app process-requests
UNIT
cat > /etc/systemd/system/insforge-mp-apps.path <<UNIT
[Unit]
Description=insforge-mp: watch panel requests
StartLimitIntervalSec=0
[Path]
DirectoryNotEmpty=$MP_HOME_DIR/app-requests
[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload
systemctl reset-failed insforge-mp-apps.service insforge-mp-apps.path >/dev/null 2>&1 || true
systemctl enable insforge-mp-apps.path >/dev/null 2>&1
systemctl restart insforge-mp-apps.path

echo "== Comando insforge-mp"
ln -sfn "$HERE/insforge-mp" /usr/local/bin/insforge-mp

echo "Listo. Ahora, como $TARGET_USER: insforge-mp init   (monta $APPS_HOME en el proxy)"
