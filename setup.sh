#!/usr/bin/env bash
# Ji Fire order server installer for an Amazon (EC2 / Lightsail) Linux server.
# Installs Node.js + Caddy (automatic HTTPS), downloads the server, asks for
# the Shopify keys, and runs everything as services that restart on reboot.
#
#   curl -fsSL https://raw.githubusercontent.com/<user>/<repo>/main/setup.sh | sudo bash
set -euo pipefail

REPO_RAW="${REPO_RAW:-https://raw.githubusercontent.com/jifire178-bit/jifire-server/main}"
APP_DIR=/opt/jifire-orders
NODE_VERSION=22.12.0

say() { printf '\n\033[1;33m==> %s\033[0m\n' "$*"; }
# Values can come from the environment (EC2 User data) or be typed in.
ask() {
  local v=""
  if [ -r /dev/tty ] && { : < /dev/tty; } 2>/dev/null; then read -r -p "$1" v < /dev/tty || true; fi
  echo "$v"
}

[ "$(id -u)" = 0 ] || { echo "Run with sudo"; exit 1; }

case "$(uname -m)" in
  x86_64) NARCH=x64; CARCH=amd64 ;;
  aarch64|arm64) NARCH=arm64; CARCH=arm64 ;;
  *) echo "Unsupported CPU $(uname -m)"; exit 1 ;;
esac

say "1/6 Installing Node.js $NODE_VERSION"
if ! command -v node >/dev/null || [ "$(node -v | cut -d. -f1 | tr -d v)" -lt 18 ]; then
  curl -fsSL "https://nodejs.org/dist/v$NODE_VERSION/node-v$NODE_VERSION-linux-$NARCH.tar.xz" -o /tmp/node.tar.xz
  tar -xJf /tmp/node.tar.xz -C /usr/local --strip-components=1
  rm -f /tmp/node.tar.xz
fi
node -v

say "2/6 Installing Caddy (HTTPS)"
if ! command -v caddy >/dev/null; then
  curl -fsSL "https://caddyserver.com/api/download?os=linux&arch=$CARCH" -o /usr/local/bin/caddy
  chmod +x /usr/local/bin/caddy
fi
id caddy >/dev/null 2>&1 || useradd --system --home /var/lib/caddy --create-home --shell /usr/sbin/nologin caddy

say "3/6 Downloading the order server"
id jifire >/dev/null 2>&1 || useradd --system --home "$APP_DIR" --shell /usr/sbin/nologin jifire
mkdir -p "$APP_DIR/data"
for f in package.json env.example; do
  curl -fsSL "$REPO_RAW/$f" -o "$APP_DIR/$f"
done
# server.js: download beside the running copy, check it, keep the old one.
# A broken or half-downloaded file never replaces a working server.
NEW_CODE=0
if curl -fsSL "$REPO_RAW/server.js" -o "$APP_DIR/server.new.js" && node --check "$APP_DIR/server.new.js" 2>/dev/null; then
  if [ -f "$APP_DIR/server.js" ] && ! cmp -s "$APP_DIR/server.js" "$APP_DIR/server.new.js"; then
    cp -p "$APP_DIR/server.js" "$APP_DIR/server.js.prev"
    NEW_CODE=1
  fi
  mv -f "$APP_DIR/server.new.js" "$APP_DIR/server.js"
  echo "server.js sha256: $(sha256sum "$APP_DIR/server.js" | cut -c1-16)…"
else
  rm -f "$APP_DIR/server.new.js"
  [ -f "$APP_DIR/server.js" ] || { echo "Could not download server.js"; exit 1; }
  echo "New server.js missing or broken: the current one is kept."
fi

say "4/6 Settings"
IP=$(curl -fsS https://checkip.amazonaws.com | tr -d '[:space:]')
DOMAIN_DEFAULT="$(echo "$IP" | tr . -).sslip.io"
if [ -f "$APP_DIR/.env" ]; then
  echo "Existing .env kept ($APP_DIR/.env)."
  DOMAIN=$(grep '^PUBLIC_URL=' "$APP_DIR/.env" | sed 's#PUBLIC_URL=https://##')
  # Automatic sslip.io address: follow the server's current IP.
  if [ -z "${JF_DOMAIN:-}" ] && [[ "$DOMAIN" == *.sslip.io ]] && [ "$DOMAIN" != "$DOMAIN_DEFAULT" ]; then
    DOMAIN=$DOMAIN_DEFAULT
    sed -i "s#^PUBLIC_URL=.*#PUBLIC_URL=https://$DOMAIN#" "$APP_DIR/.env"
    echo "IP changed: new link https://$DOMAIN"
  fi
else
  echo "Server IP: $IP"
  DOMAIN=${JF_DOMAIN:-$(ask "Domain (Enter = $DOMAIN_DEFAULT): ")}
  DOMAIN=${DOMAIN:-$DOMAIN_DEFAULT}
  CID=${SHOPIFY_CLIENT_ID:-$(ask "Shopify Client ID: ")}
  CSECRET=${SHOPIFY_CLIENT_SECRET:-$(ask "Shopify Client secret: ")}
  if [ -z "$CID" ] || [ -z "$CSECRET" ]; then echo "Missing Shopify Client ID/secret"; exit 1; fi
  cp "$APP_DIR/env.example" "$APP_DIR/.env"
  sed -i "s#^PUBLIC_URL=.*#PUBLIC_URL=https://$DOMAIN#" "$APP_DIR/.env"
  sed -i "s#^SHOPIFY_CLIENT_ID=.*#SHOPIFY_CLIENT_ID=$CID#" "$APP_DIR/.env"
  sed -i "s#^SHOPIFY_CLIENT_SECRET=.*#SHOPIFY_CLIENT_SECRET=$CSECRET#" "$APP_DIR/.env"
fi
chown -R jifire:jifire "$APP_DIR"
chmod 600 "$APP_DIR/.env"

say "5/6 Creating services"
# Auto-update: every (re)start first tries to fetch the latest server.js from
# the repo. The new file replaces the old one only if it downloads fully and
# passes `node --check`; otherwise the current version keeps running.
cat > /usr/local/bin/jifire-update.sh <<UPD
#!/bin/bash
APP=$APP_DIR
RAW=$REPO_RAW
T=\$(mktemp /tmp/jf-server.XXXXXX.js) || exit 0
if curl -fsSL -m 25 "\$RAW/server.js" -o "\$T" && [ -s "\$T" ] && /usr/local/bin/node --check "\$T" 2>/dev/null; then
  if ! cmp -s "\$T" "\$APP/server.js"; then
    cp -p "\$APP/server.js" "\$APP/server.js.prev" 2>/dev/null
    install -o jifire -g jifire -m 644 "\$T" "\$APP/server.js"
    echo "jifire-update: new server.js installed"
  fi
else
  echo "jifire-update: kept the current server.js"
fi
rm -f "\$T"
exit 0
UPD
chmod 755 /usr/local/bin/jifire-update.sh

cat > /etc/systemd/system/jifire-orders.service <<EOF
[Unit]
Description=Ji Fire order server
After=network-online.target
[Service]
User=jifire
WorkingDirectory=$APP_DIR
ExecStartPre=-+/usr/local/bin/jifire-update.sh
ExecStart=/usr/local/bin/node $APP_DIR/server.js
Restart=always
RestartSec=3
LimitNOFILE=65535
[Install]
WantedBy=multi-user.target
EOF

# Extra names (e.g. app.jifirephone.com) served next to the main link.
# Default: app.jifirephone.com. A name is only added when its DNS already
# points at this server, so a wrong record can never break the main link.
EXTRA=$(grep '^EXTRA_DOMAINS=' "$APP_DIR/.env" 2>/dev/null | cut -d= -f2- | tr -d ' ' | tr ',' ' ' || true)
EXTRA=${EXTRA:-${JF_EXTRA_DOMAINS:-app.jifirephone.com}}
SITES=$DOMAIN
for d in $EXTRA; do
  if [ -n "$d" ] && [ "$d" != "$DOMAIN" ] && getent hosts "$d" 2>/dev/null | grep -qw "$IP"; then
    SITES="$SITES, $d"; echo "Extra link: https://$d"
  fi
done
mkdir -p /etc/caddy
cat > /etc/caddy/Caddyfile <<EOF
$SITES {
  header {
    Strict-Transport-Security "max-age=31536000"
    X-Content-Type-Options nosniff
    Referrer-Policy strict-origin-when-cross-origin
    -Server
  }
  reverse_proxy 127.0.0.1:8080
}
EOF
cat > /etc/systemd/system/caddy.service <<EOF
[Unit]
Description=Caddy
After=network-online.target
[Service]
User=caddy
ExecStart=/usr/local/bin/caddy run --config /etc/caddy/Caddyfile
ExecReload=/usr/local/bin/caddy reload --config /etc/caddy/Caddyfile
AmbientCapabilities=CAP_NET_BIND_SERVICE
LimitNOFILE=65535
Restart=always
[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable jifire-orders >/dev/null 2>&1
systemctl restart jifire-orders
systemctl enable caddy >/dev/null 2>&1
systemctl restart caddy

say "6/6 Checking"
UP=0
for i in $(seq 1 10); do
  sleep 3
  if curl -fsS http://127.0.0.1:8080/health >/dev/null; then UP=1; break; fi
done
if [ "$UP" = 1 ]; then echo "Order server: OK"; else
  echo "Order server failed:"; journalctl -u jifire-orders -n 20 --no-pager
  # Automatic rollback: the new code does not start, go back to the last one.
  if [ "$NEW_CODE" = 1 ] && [ -f "$APP_DIR/server.js.prev" ]; then
    echo "Rolling back to the previous server.js"
    cp -p "$APP_DIR/server.js" "$APP_DIR/server.js.bad"
    cp -p "$APP_DIR/server.js.prev" "$APP_DIR/server.js"
    systemctl restart jifire-orders
    sleep 5
    curl -fsS http://127.0.0.1:8080/health >/dev/null && echo "Previous version is running."
  fi
fi
for i in $(seq 1 20); do
  if curl -fsS "https://$DOMAIN/health" >/dev/null 2>&1; then OK=1; break; fi
  sleep 3
done
if [ "${OK:-}" = 1 ]; then
  printf '\n\033[1;32m✅ Done! Server link:\033[0m  https://%s\n\n' "$DOMAIN"
else
  printf '\n\033[1;31mHTTPS not ready.\033[0m Open ports 80 and 443 in the AWS firewall, then run:\n  sudo systemctl restart caddy\nLink: https://%s\n' "$DOMAIN"
fi
echo "Logs:  sudo journalctl -u jifire-orders -f"
echo "Edit settings:  sudo nano $APP_DIR/.env  then  sudo systemctl restart jifire-orders"
