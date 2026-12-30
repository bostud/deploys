#!/usr/bin/env bash
# Smoke test of server/traefik (`make test`): the real compose stack on spare
# ports, its own proxy network and an unreachable ACME server, so nothing on
# this machine or at Let's Encrypt is touched. Certificates fall back to
# Traefik's self-signed default. Needs only Docker, curl and openssl.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
NAME=deploys-traefik-test
NET="$NAME-proxy"
HTTP=28180
HTTPS=28543
EVENTHUB_PORT=28338                   # stands in for eventhub's host port 1338
WHOAMI_IMAGE=traefik/whoami:v1.12.0

work="$(mktemp -d)"
stack="$work/traefik"

die() { echo "ASSERT: $*" >&2; exit 1; }
assert_eq() { [ "$1" = "$2" ] || die "${3:-values differ}: expected '$2', got '$1'"; }
assert_contains() { [[ "$1" == *"$2"* ]] || die "${3:-missing text}: '$2' not in: $1"; }

dc() { docker compose -f "$stack/compose.yaml" --env-file "$stack/.env" "$@"; }
https() { local host="$1"; shift; curl -sk --max-time 5 --resolve "$host:$HTTPS:127.0.0.1" "$@"; }

cleanup() {
  local rc=$?
  [ "$rc" -eq 0 ] || dc logs --no-color traefik 2>/dev/null | tail -n 40 >&2 || true
  dc down -t 1 >/dev/null 2>&1 || true
  docker rm -f "$NAME-whoami" "$NAME-stage" "$NAME-hidden" "$NAME-eventhub" >/dev/null 2>&1 || true
  docker network rm "$NET" >/dev/null 2>&1 || true
  rm -rf "$work"
  exit "$rc"
}
trap cleanup EXIT

echo "== traefik stack on :$HTTP/:$HTTPS"
cp -R "$root/server/traefik" "$stack"
mkdir -p "$stack/acme"
sed -i "s/:1338/:$EVENTHUB_PORT/" "$stack/dynamic/eventhub.yml"
cat > "$stack/.env" <<EOF
TRAEFIK_NAME='$NAME'
PROXY_NETWORK='$NET'
HTTP_PORT='$HTTP'
HTTPS_PORT='$HTTPS'
ACME_EMAIL='test@example.com'
ACME_CA_SERVER='https://127.0.0.1:1/directory'
DASHBOARD_HOST='traefik.test'
DASHBOARD_AUTH='admin:$(openssl passwd -apr1 secret)'
EOF

docker network create "$NET" >/dev/null
# An app's edge service: labels only, no published ports.
docker run -d --name "$NAME-whoami" --network "$NET" \
  -l traefik.enable=true \
  -l 'traefik.http.routers.t-whoami.rule=Host(`whoami.test`)' \
  -l traefik.http.routers.t-whoami.tls=true \
  -l traefik.http.services.t-whoami.loadbalancer.server.port=80 \
  "$WHOAMI_IMAGE" >/dev/null
docker run -d --name "$NAME-stage" --network "$NET" \
  -l traefik.enable=true \
  -l 'traefik.http.routers.t-stage.rule=Host(`stage.whoami.test`)' \
  -l traefik.http.routers.t-stage.tls=true \
  -l traefik.http.routers.t-stage.middlewares=noindex@file \
  "$WHOAMI_IMAGE" >/dev/null
# On the network but without traefik.enable: must stay unpublished.
docker run -d --name "$NAME-hidden" --network "$NET" \
  -l 'traefik.http.routers.t-hidden.rule=Host(`hidden.test`)' \
  "$WHOAMI_IMAGE" >/dev/null
# A service published on a host port only, like eventhub's nginx.
docker run -d --name "$NAME-eventhub" -p "$EVENTHUB_PORT:80" "$WHOAMI_IMAGE" >/dev/null

dc up -d --wait --wait-timeout 60 >/dev/null 2>&1 || { dc ps; die "stack did not become healthy"; }

# Routers from labels appear shortly after the container events.
for _ in $(seq 1 30); do
  [ "$(https whoami.test -o /dev/null -w '%{http_code}' "https://whoami.test:$HTTPS/")" = 200 ] && break
  sleep 1
done

echo "== label routing, shared middlewares"
body="$(https whoami.test -D "$work/h" "https://whoami.test:$HTTPS/")"
assert_contains "$body" "Hostname:" "whoami answered"
assert_contains "$body" "X-Forwarded-Proto: https" "forwarded proto"
assert_contains "$(cat "$work/h")" "strict-transport-security: max-age=31536000" "HSTS from secure-headers@file"
assert_contains "$(cat "$work/h")" "x-content-type-options: nosniff" "nosniff from secure-headers@file"

echo "== noindex@file on stage"
https stage.whoami.test -o /dev/null -D "$work/h" "https://stage.whoami.test:$HTTPS/"
assert_contains "$(cat "$work/h")" "x-robots-tag: noindex, nofollow" "stage header"

echo "== http -> https"
redirect="$(curl -s -o /dev/null -w '%{http_code} %{redirect_url}' --resolve "whoami.test:$HTTP:127.0.0.1" "http://whoami.test:$HTTP/a?b=1")"
[[ "$redirect" =~ ^(301|308)\ https://whoami\.test/a\?b=1$ ]] || die "http redirect: $redirect"

echo "== containers without traefik.enable stay hidden"
assert_eq "$(https hidden.test -o /dev/null -w '%{http_code}' "https://hidden.test:$HTTPS/")" "404" "hidden container"

echo "== file provider -> host port (eventhub)"
for host in podiya.space www.podiya.space telegrambot.podiya.space; do
  assert_contains "$(https "$host" "https://$host:$HTTPS/")" "Host: $host" "$host via host.docker.internal"
done

echo "== dashboard behind basic auth"
assert_eq "$(https traefik.test -o /dev/null -w '%{http_code}' "https://traefik.test:$HTTPS/dashboard/")" "401" "dashboard without auth"
assert_eq "$(https traefik.test -o /dev/null -w '%{http_code}' -u admin:secret "https://traefik.test:$HTTPS/dashboard/")" "200" "dashboard with auth"

# Requests from this machine reach Traefik from the gateway of the network, as
# host nginx's do on the server.
echo "== the visitor's address (X-Real-Ip): claimed by a visitor, passed on by a trusted proxy"
gateway="$(docker network inspect -f '{{(index .IPAM.Config 0).Gateway}}' "$NET")"
real_ip() { https whoami.test -H 'X-Real-Ip: 203.0.113.5' "https://whoami.test:$HTTPS/" | tr -d '\r' | sed -n 's/^X-Real-Ip: //p'; }
assert_eq "$(real_ip)" "$gateway" "a claimed address must be replaced"
echo "TRUSTED_PROXY_IPS='$gateway/32'" >> "$stack/.env"
dc up -d --wait --wait-timeout 60 >/dev/null 2>&1 || { dc ps; die "stack did not become healthy with TRUSTED_PROXY_IPS"; }
for _ in $(seq 1 30); do
  [ "$(https whoami.test -o /dev/null -w '%{http_code}' "https://whoami.test:$HTTPS/")" = 200 ] && break
  sleep 1
done
assert_eq "$(real_ip)" "203.0.113.5" "the address from a trusted proxy must be kept"

echo
echo "traefik tests: OK"
