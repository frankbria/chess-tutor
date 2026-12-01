#!/usr/bin/env bash
# Runs ON the shared staging box, as root, from .github/workflows/deploy-staging.yml.
#
#   deploy.sh <sha-tag> <ghcr-user>   pull that build, start it, add the nginx site once
#   deploy.sh --print-site            print the nginx site this script installs
#
# The ghcr.io token arrives on stdin, never on a command line. Everything here touches
# only /opt/chess-tutor, the chess-tutor compose project and its own nginx site: other
# apps share this box, so nothing else is restarted, pruned or rewritten.
set -euo pipefail

DOMAIN=chess.frankbria.net
APP_DIR=/opt/chess-tutor
BACKEND_PORT=8410
FRONTEND_PORT=3410
SITE=/etc/nginx/sites-available/chess-tutor.conf
SITE_LINK=/etc/nginx/sites-enabled/chess-tutor.conf
BACKUP_DIR=/root/chess-tutor-nginx-backups
CERT_DIR=/etc/letsencrypt/live/$DOMAIN

die() { echo "::error::$*" >&2; exit 1; }

# $1 = full: HTTPS site; anything else: the port-80 block alone, for certbot's first run.
render_site() {
  cat <<EOF
# chess-tutor staging, written by deploy.sh from frankbria/chess-tutor. Edits are overwritten.
server {
    listen 80;
    listen [::]:80;
    server_name $DOMAIN;
    location / { return 301 https://\$host\$request_uri; }
}
EOF
  [ "$1" = full ] || return 0
  cat <<EOF

server {
    listen 443 ssl;
    listen [::]:443 ssl;
    server_name $DOMAIN;

    ssl_certificate $CERT_DIR/fullchain.pem;
    ssl_certificate_key $CERT_DIR/privkey.pem;
    ssl_protocols TLSv1.2 TLSv1.3;

    proxy_http_version 1.1;
    proxy_set_header Host \$host;
    proxy_set_header X-Real-IP \$remote_addr;
    proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
    proxy_set_header X-Forwarded-Proto \$scheme;
    proxy_set_header Connection "";

    # The trailing slash strips /api. Opponent moves and the coach are server-sent
    # events, so nothing may buffer them and idle streams stay open.
    location /api/ {
        proxy_pass http://127.0.0.1:$BACKEND_PORT/;
        proxy_buffering off;
        proxy_cache off;
        proxy_read_timeout 1h;
    }

    location / {
        proxy_pass http://127.0.0.1:$FRONTEND_PORT;
    }
}
EOF
}

if [ "${1:-}" = --print-site ]; then render_site full; exit 0; fi

tag=${1:-}
ghcr_user=${2:-}
[[ $tag =~ ^sha-[0-9a-f]{7,40}$ ]] || die "image tag must be a build's sha- tag, got '$tag'"
[ -n "$ghcr_user" ] || die "usage: deploy.sh <sha-tag> <ghcr-user> (token on stdin)"
[ "$(id -u)" = 0 ] || die "must run as root: it writes an nginx site and may request a certificate"

cd "$APP_DIR"
export IMAGE_TAG=$tag
export CHESS_TUTOR_BACKEND_PORT=$BACKEND_PORT FRONTEND_PORT=$FRONTEND_PORT
export CHESS_TUTOR_FRONTEND_ORIGINS="[\"https://$DOMAIN\"]"
compose() { docker compose -f docker-compose.yml -f docker-compose.staging.yml "$@"; }

# Created once. Later edits (the coach key, issue #133) belong to the box and are kept.
if [ ! -f .env ]; then
  (umask 077 && printf 'CHESS_TUTOR_LLM_PROVIDER=none\n' > .env)
  echo "created $APP_DIR/.env with the coach off"
fi

# A port held by anything but this compose project is another app's: stop before touching it.
for port in "$BACKEND_PORT" "$FRONTEND_PORT"; do
  if [ -n "$(ss -Hltn "sport = :$port")" ] &&
     [ -z "$(docker ps -q --filter label=com.docker.compose.project=chess-tutor --filter "publish=$port")" ]; then
    die "port $port is in use by another app on this box; change the ports at the top of deploy/staging/deploy.sh"
  fi
done

# Throwaway docker config: the box's own login (shared with other apps) is never read or changed.
DOCKER_CONFIG=$(mktemp -d)
export DOCKER_CONFIG
trap 'rm -rf "$DOCKER_CONFIG"' EXIT
[ -d "$HOME/.docker/cli-plugins" ] && ln -s "$HOME/.docker/cli-plugins" "$DOCKER_CONFIG/cli-plugins"
if ! docker login ghcr.io -u "$ghcr_user" --password-stdin; then
  echo "ghcr.io login failed; pulling anonymously"
fi

compose pull backend frontend
compose up -d --no-build --remove-orphans || { compose logs --tail=60; die "compose up failed"; }

healthy=
for _ in $(seq 1 60); do
  be=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "http://127.0.0.1:$BACKEND_PORT/health" || true)
  fe=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "http://127.0.0.1:$FRONTEND_PORT/" || true)
  if [ "$be" = 200 ] && [ "$fe" = 200 ]; then healthy=1; break; fi
  sleep 5
done
if [ -z "$healthy" ]; then
  compose logs --tail=60
  die "backend or frontend did not answer 200 within 5 minutes"
fi
echo "containers healthy on 127.0.0.1:$BACKEND_PORT (backend) and :$FRONTEND_PORT (frontend)"

# Only this app's own older images; a rollback pulls its tag again. Never a global prune.
docker images --format '{{.Repository}}:{{.Tag}}' --filter 'reference=ghcr.io/frankbria/chess-tutor-*' |
  grep -v -e ":$tag\$" -e ":$tag-staging\$" | xargs -r docker rmi || true

# nginx: add only this site, test before every reload, restore the previous file on failure.
install_site() {
  local new=$1 backup=
  if [ -f "$SITE" ]; then
    mkdir -p "$BACKUP_DIR"
    backup="$BACKUP_DIR/chess-tutor.conf.$(date -u +%Y%m%dT%H%M%SZ)"
    cp -a "$SITE" "$backup"
  fi
  cp "$new" "$SITE"
  ln -sf "$SITE" "$SITE_LINK"
  if ! nginx -tq; then
    if [ -n "$backup" ]; then cp "$backup" "$SITE"; else rm -f "$SITE" "$SITE_LINK"; fi
    die "nginx -t failed with the chess-tutor site; the previous state is back and nginx was not reloaded"
  fi
  systemctl reload nginx
}

nginx -tq || die "nginx -t fails before any change; not touching nginx"
if grep -RlsE "server_name[^;]*[[:space:]]${DOMAIN}[[:space:];]" /etc/nginx/sites-enabled/ /etc/nginx/conf.d/ |
   grep -vxF "$SITE_LINK" | grep -q .; then
  die "another nginx site already claims $DOMAIN; not adding a second one"
fi
rendered=$(mktemp)
if [ ! -f "$CERT_DIR/fullchain.pem" ]; then
  render_site http > "$rendered"
  install_site "$rendered"
  certbot certonly --nginx --key-type ecdsa --cert-name "$DOMAIN" -d "$DOMAIN" --non-interactive --agree-tos
fi
render_site full > "$rendered"
if cmp -s "$rendered" "$SITE" && [ -L "$SITE_LINK" ]; then
  echo "nginx site unchanged; not reloaded"
else
  install_site "$rendered"
  echo "nginx site installed and reloaded"
fi
rm -f "$rendered"
