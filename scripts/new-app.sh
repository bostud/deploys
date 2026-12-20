#!/usr/bin/env bash
# Adds VPS deployment to a repository (docs/new-app.md):
#   scripts/new-app.sh <app> <repo dir> [options]
#
#   --port N           port the container listens on            (default: 8080)
#   --context DIR      docker build context, repo-relative      (default: .)
#   --dockerfile PATH  Dockerfile, repo-relative                (default: <context>/Dockerfile)
#   --health PATH      path polled after a release              (default: /)
#   --postgres         add PostgreSQL, migrations and a pre-deploy backup
#   --force            overwrite existing files
#
# Writes deploy/compose.yaml (+ deploy/pre-deploy.sh) and
# .github/workflows/deploy.yml from templates/app, then prints what is left
# to do by hand (Secret Manager, DNS, server directory).
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
usage() { sed -n '2,13s/^# \{0,1\}//p' "${BASH_SOURCE[0]}" >&2; exit 2; }

[ "$#" -ge 2 ] || usage
app="$1"
repo="$2"
shift 2
port=8080 context=. dockerfile="" health=/ postgres="" force=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --port) port="${2:?}"; shift 2 ;;
    --context) context="${2:?}"; shift 2 ;;
    --dockerfile) dockerfile="${2:?}"; shift 2 ;;
    --health) health="${2:?}"; shift 2 ;;
    --postgres) postgres=1; shift ;;
    --force) force=1; shift ;;
    *) usage ;;
  esac
done
dockerfile="${dockerfile:-${context%/}/Dockerfile}"
dockerfile="${dockerfile#./}"

[[ "$app" =~ ^[a-z0-9][a-z0-9-]*$ ]] || { echo "app must be lowercase letters, digits and dashes: $app" >&2; exit 2; }
[[ "$port" =~ ^[0-9]{1,5}$ ]] || { echo "invalid port: $port" >&2; exit 2; }
[[ "$health" == /* ]] || { echo "--health must start with /: $health" >&2; exit 2; }
[ -d "$repo" ] || { echo "not a directory: $repo" >&2; exit 2; }

outputs=(deploy/compose.yaml .github/workflows/deploy.yml)
[ -z "$postgres" ] || outputs+=(deploy/pre-deploy.sh)
if [ -z "$force" ]; then
  for f in "${outputs[@]}"; do
    [ ! -e "$repo/$f" ] || { echo "$repo/$f exists; use --force to overwrite" >&2; exit 1; }
  done
fi

files=deploy/compose.yaml
[ -z "$postgres" ] || files="deploy/compose.yaml deploy/pre-deploy.sh"

render() { # render <template> <output>
  mkdir -p "$(dirname "$repo/$2")"
  sed -e "s|__APP__|$app|g" -e "s|__PORT__|$port|g" -e "s|__CONTEXT__|$context|g" \
    -e "s|__DOCKERFILE__|$dockerfile|g" -e "s|__HEALTH__|$health|g" -e "s|__FILES__|$files|g" \
    "$root/templates/app/$1" > "$repo/$2"
  echo "wrote $2"
}

if [ -n "$postgres" ]; then
  render compose.postgres.yaml deploy/compose.yaml
  render pre-deploy.sh deploy/pre-deploy.sh
  chmod 755 "$repo/deploy/pre-deploy.sh"
else
  render compose.yaml deploy/compose.yaml
fi
render deploy.yml .github/workflows/deploy.yml

cat <<EOF

Left to do (docs/new-app.md):
  1. DNS: an A record of your domain pointing at the VPS.
  2. Secret Manager: secret "$app-env" with KEY='value' lines: APP_DOMAIN$([ -z "$postgres" ] || echo ", POSTGRES_USER,
     POSTGRES_PASSWORD, POSTGRES_DB, DATA_VOLUMES=$app-postgres-data, DB_SERVICES=postgres")
     and the app's settings; grant it to the repository's production environment (docs/secrets.md).
  3. Server: sudo install -d -o deploy -g deploy /opt/apps/$app
  4. Commit, push to main, then Actions → deploy → Run workflow.
EOF
