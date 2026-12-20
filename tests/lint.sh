#!/usr/bin/env bash
# Static checks (`make lint`). Needs only Docker.
#   ACTIONLINT_IMAGE, SHELLCHECK_IMAGE  pinned tool images (set by the Makefile)
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$root"
: "${ACTIONLINT_IMAGE:=rhysd/actionlint:1.7.12}"
: "${SHELLCHECK_IMAGE:=koalaman/shellcheck:v0.12.0}"

status=0
step() { printf '\n== %s\n' "$1"; }
fail() { echo "FAIL: $1" >&2; status=1; }

step "actionlint (.github/workflows, templates/app/deploy.yml)"
docker run --rm -v "$root:/repo:ro" -w /repo "$ACTIONLINT_IMAGE" -color \
  .github/workflows/*.yml templates/app/deploy.yml || fail "actionlint"

step "secrets come from Secret Manager (v2)"
if grep -n -i 'infisical' .github/workflows/*.yml templates/app/deploy.yml; then fail "Infisical in workflows"; fi
for wf in deploy build-push server; do
  for name in GCP_WORKLOAD_IDENTITY_PROVIDER GCP_PROJECT_ID; do
    grep -q "^  $name: " ".github/workflows/$wf.yml" || fail "$name missing in $wf.yml"
  done
done
grep -q 'bostud/deploys/.github/workflows/deploy.yml@v2' templates/app/deploy.yml || fail "template must call deploy.yml@v2"

step "shellcheck"
mapfile -t scripts < <({ find server scripts tests templates -name '*.sh' -type f; find server/bin -type f; } | sort -u)
docker run --rm -v "$root:/repo:ro" -w /repo "$SHELLCHECK_IMAGE" -x "${scripts[@]}" || fail "shellcheck"

step "docker compose config (server/traefik)"
docker compose -f server/traefik/compose.yaml --env-file server/traefik/.env.example config -q || fail "traefik compose config"

step "docker compose config (templates/app, rendered by new-app.sh)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
for variant in "" --postgres; do
  rm -rf "$tmp/repo" && mkdir -p "$tmp/repo"
  # shellcheck disable=SC2086 # empty variant means no flag
  scripts/new-app.sh lint-app "$tmp/repo" $variant >/dev/null
  printf 'APP_DOMAIN=lint.example.com\nPOSTGRES_USER=u\nPOSTGRES_PASSWORD=p\nPOSTGRES_DB=d\n' > "$tmp/repo/deploy/.env"
  IMAGE_REGISTRY=ghcr.io/x IMAGE_TAG=t docker compose -f "$tmp/repo/deploy/compose.yaml" --env-file "$tmp/repo/deploy/.env" \
    --profile migrate config -q || fail "template compose config ${variant:-(web only)}"
  docker run --rm -v "$tmp/repo:/repo:ro" -w /repo "$ACTIONLINT_IMAGE" .github/workflows/deploy.yml \
    || fail "generated workflow ${variant:-(web only)}"
done

if [ "$status" -eq 0 ]; then echo; echo "lint: OK"; fi
exit "$status"
