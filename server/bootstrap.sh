#!/usr/bin/env bash
# One-time server preparation (docs/server-setup.md). Run as a sudo user:
#   sudo ./bootstrap.sh [deploy user]
# Idempotent: safe to run again. Everything after this is done by the
# deploy user through GitHub Actions (server.yml, deploy.yml).
set -euo pipefail

user="${1:-deploy}"
id "$user" >/dev/null 2>&1 || { echo "user '$user' does not exist (docs/server-setup.md)" >&2; exit 1; }
grep -qw docker <<< "$(id -nG "$user")" || { echo "user '$user' is not in the docker group" >&2; exit 1; }

# /opt/traefik      edge stack (server.yml)
# /opt/traefik/acme certificates, readable only by root inside the container
# /opt/deploys/bin  deploy-app and backup helpers (server.yml)
# /opt/apps/<app>   one directory per app and environment (deploy.yml)
install -d -o "$user" -g "$user" -m 755 /opt/traefik /opt/traefik/dynamic /opt/deploys /opt/deploys/bin /opt/apps
install -d -o "$user" -g "$user" -m 700 /opt/traefik/acme
if [ ! -f /opt/traefik/acme/acme.json ]; then
  install -o "$user" -g "$user" -m 600 /dev/null /opt/traefik/acme/acme.json
fi

# The network every app's edge services join so Traefik can reach them.
docker network inspect proxy >/dev/null 2>&1 || docker network create proxy >/dev/null

echo "bootstrap: OK (user $user, /opt/{traefik,deploys,apps}, network proxy)"
