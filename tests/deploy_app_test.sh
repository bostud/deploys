#!/usr/bin/env bash
# Tests of server/bin/deploy-app and the backup helpers (`make test`).
#
# Simulates /opt/apps/<app> in a temp directory: a local registry stands in for
# GHCR, tests/fixtures/testapp is built as releases r1, r2, r3 and r-bad (its
# migration fails). Each migration run appends a row to migrations_log, so a
# test can tell whether migrations ran. Needs only Docker.
#
#   TEST_FILTER=<regex>  run only matching test_* functions
#   KEEP_IMAGES=1        keep the built test images after the run
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$root"

APP=deploys-test                      # app name, compose project and volume prefix
REG_PORT="${REG_PORT:-5056}"
REG="127.0.0.1:$REG_PORT/deploys"
REG_CONTAINER="$APP-registry"
RELEASES=(r1 r2 r3)
BAD=r-bad

work="$(mktemp -d)"
apps="$work/apps"                     # the simulated /opt/apps
srv="$apps/$APP"

# ---------------------------------------------------------------------------
# helpers
# ---------------------------------------------------------------------------
die() { echo "    ASSERT: $*" >&2; exit 1; }
assert_eq() { [ "$1" = "$2" ] || die "${3:-values differ}: expected '$2', got '$1'"; }
assert_contains() { [[ "$1" == *"$2"* ]] || die "${3:-missing text}: '$2' not in: $1"; }

# docker compose for the simulated app, with the running release's tags.
dc() {
  local tag=none
  [ -f "$srv/.deploy.env" ] && tag="$(deploy_env_tag)"
  (cd "$srv" && IMAGE_REGISTRY="$REG" IMAGE_TAG="$tag" docker compose --env-file .env "$@")
}

psql_q() { dc exec -T db psql -U app -d app -tAc "$1"; }

deploy() { # deploy <tag> [env assignments...]: run deploy-app like CI does over ssh
  local tag="$1"; shift
  env DEPLOY_APPS_ROOT="$apps" "$@" "$root/server/bin/deploy-app" "$APP" "$REG" "$tag"
}

deploy_env_tag() { sed -n 's/^IMAGE_TAG=//p' "$srv/.deploy.env"; }
running_tag() { docker inspect -f '{{.Config.Image}}' "$(dc ps -q web)" | sed 's/.*://'; }
started_at() { docker inspect -f '{{.State.StartedAt}}' "$(dc ps -q web)"; }
migrations() { psql_q 'SELECT count(*) FROM migrations_log'; }
dumps() { find "$srv/backups" -maxdepth 1 -name "$APP-*.dump" 2>/dev/null | sort; }

seed_data() { psql_q "CREATE TABLE kept (v text); INSERT INTO kept VALUES ('kept');" >/dev/null; }
assert_data_kept() { assert_eq "$(psql_q 'SELECT v FROM kept')" "kept" "seeded row ($1)"; }

new_server() {
  if [ -f "$srv/compose.yaml" ]; then dc --profile migrate down --remove-orphans -t 1 >/dev/null 2>&1 || true; fi
  docker volume rm -f "$APP-pgdata" >/dev/null
  rm -rf "$apps"
  mkdir -p "$srv"
  cp tests/fixtures/testapp/compose.yaml tests/fixtures/testapp/pre-deploy.sh "$srv/"
  # Single-quoted, the way Infisical's secrets-action writes the file.
  cat > "$srv/.env" <<EOF
TEST_NAME='$APP'
DATA_VOLUMES='$APP-pgdata'
DB_SERVICES='db'
EOF
}

# A docker wrapper first on PATH that fails pg_dump and passes everything else.
fault_pg_dump() {
  mkdir -p "$work/fault"
  cat > "$work/fault/docker" <<SH
#!/usr/bin/env bash
case " \$* " in *pg_dump*) echo "injected pg_dump failure" >&2; exit 1;; esac
exec $(command -v docker) "\$@"
SH
  chmod +x "$work/fault/docker"
}

remove_test_containers() {
  local ids
  mapfile -t ids < <(docker ps -aq --filter "name=^$APP-")
  [ "${#ids[@]}" -eq 0 ] || docker rm -f "${ids[@]}" >/dev/null 2>&1 || true
}

cleanup() {
  local rc=$?
  if [ -f "$srv/compose.yaml" ]; then dc --profile migrate down --remove-orphans -t 1 >/dev/null 2>&1 || true; fi
  remove_test_containers
  docker volume rm -f "$APP-pgdata" >/dev/null 2>&1 || true
  if [ -z "${KEEP_IMAGES:-}" ]; then
    for tag in "${RELEASES[@]}" "$BAD"; do docker image rm -f "$REG/testapp:$tag" >/dev/null 2>&1 || true; done
  fi
  rm -rf "$work"
  exit "$rc"
}
trap cleanup EXIT

# ---------------------------------------------------------------------------
# fixtures
# ---------------------------------------------------------------------------
setup_registry_and_images() {
  echo "== building test images and local registry on 127.0.0.1:$REG_PORT"
  remove_test_containers
  docker run -d --name "$REG_CONTAINER" -p "127.0.0.1:$REG_PORT:5000" registry:2 >/dev/null
  for tag in "${RELEASES[@]}"; do
    docker build -q --build-arg RELEASE="$tag" -t "$REG/testapp:$tag" tests/fixtures/testapp >/dev/null
  done
  docker build -q --build-arg RELEASE="$BAD" --build-arg FAIL_MIGRATE=1 -t "$REG/testapp:$BAD" tests/fixtures/testapp >/dev/null
  for tag in "${RELEASES[@]}" "$BAD"; do docker push -q "$REG/testapp:$tag" >/dev/null; done
}

# ---------------------------------------------------------------------------
# tests
# ---------------------------------------------------------------------------
test_first_deploy_creates_volume_backs_up_and_migrates() {
  deploy r1
  assert_eq "$(running_tag)" "r1" "running tag"
  assert_eq "$(deploy_env_tag)" "r1" ".deploy.env tag"
  docker volume inspect "$APP-pgdata" >/dev/null || die "data volume not created"
  assert_eq "$(migrations)" "1" "migrations ran once"
  assert_eq "$(dumps | wc -l)" "1" "a dump of the (empty) database"
  assert_eq "$(docker port "$(dc ps -q db)")" "" "db must not publish ports"
}

test_data_survives_releases_down_v_and_rollback() {
  deploy r1
  seed_data
  deploy r2
  assert_data_kept "after a new release"
  dc --profile migrate down -v --remove-orphans -t 1 >/dev/null 2>&1
  deploy r2
  assert_data_kept "after down -v and a redeploy"
  deploy r1
  assert_eq "$(running_tag)" "r1" "rolled back"
  assert_data_kept "after rollback"
}

test_backups_keep_only_newest_three() {
  deploy r1
  seed_data
  for tag in r2 r3 r1 r2; do sleep 1; deploy "$tag" >/dev/null; done
  mapfile -t left < <(dumps)
  assert_eq "${#left[@]}" "3" "dumps kept after 5 releases"
  [[ "$(basename "${left[2]}")" =~ ^$APP-[0-9]{8}T[0-9]{6}Z-r2\.dump$ ]] || die "newest dump name: ${left[2]}"
  local listing; listing="$(dc exec -T db pg_restore --list < "${left[2]}")"
  assert_contains "$listing" "kept" "dump content"
}

test_failed_migration_keeps_old_release_and_data() {
  deploy r1
  seed_data
  local before; before="$(started_at)"
  if deploy "$BAD" >/dev/null 2>&1; then die "deploy with a broken migration succeeded"; fi
  assert_eq "$(running_tag)" "r1" "running tag"
  assert_eq "$(deploy_env_tag)" "r1" ".deploy.env tag"
  assert_eq "$(started_at)" "$before" "old release was not restarted"
  assert_data_kept "after a failed migration"
}

test_failed_backup_stops_before_migrations_and_deletes_nothing() {
  deploy r1
  deploy r2
  local before; before="$(dumps)"
  fault_pg_dump
  local out
  if out="$(deploy r3 "PATH=$work/fault:$PATH" 2>&1)"; then die "deploy succeeded with a failing pg_dump"; fi
  assert_contains "$out" "injected pg_dump failure" "failure cause"
  assert_eq "$(migrations)" "2" "r3 migration must not run"
  assert_eq "$(dumps)" "$before" "no dump may be deleted"
  assert_eq "$(find "$srv/backups" -name '*.tmp' | wc -l)" "0" "temporary dump left behind"
  assert_eq "$(running_tag)" "r2" "running tag"
}

test_unknown_tag_changes_nothing() {
  deploy r1
  if deploy r404 >/dev/null 2>&1; then die "deploy of a missing tag succeeded"; fi
  assert_eq "$(deploy_env_tag)" "r1" ".deploy.env tag"
  assert_eq "$(running_tag)" "r1" "running tag"
}

test_rejects_invalid_arguments() {
  local bin="$root/server/bin/deploy-app"
  if DEPLOY_APPS_ROOT="$apps" "$bin" "$APP" "$REG" 'bad tag;rm' >/dev/null 2>&1; then die "accepted an invalid tag"; fi
  if DEPLOY_APPS_ROOT="$apps" "$bin" '../etc' "$REG" r1 >/dev/null 2>&1; then die "accepted an invalid app"; fi
  if DEPLOY_APPS_ROOT="$apps" "$bin" missing-app "$REG" r1 >/dev/null 2>&1; then die "accepted an app without a directory"; fi
  if "$bin" >/dev/null 2>&1; then die "accepted no arguments"; fi
  rm "$srv/.env"
  if deploy r1 >/dev/null 2>&1; then die "deployed without .env"; fi
  [ ! -e "$srv/.deploy.env" ] || die ".deploy.env written by a rejected deploy"
}

# ---------------------------------------------------------------------------
# runner
# ---------------------------------------------------------------------------
setup_registry_and_images

mapfile -t tests < <(declare -F | awk '{print $3}' | grep '^test_' | grep -E "${TEST_FILTER:-.}")
passed=0; failed=()
for t in "${tests[@]}"; do
  echo "== $t"
  new_server
  set +e
  ( set -e; "$t" )
  rc=$?
  set -e
  if [ "$rc" -eq 0 ]; then passed=$((passed + 1)); echo "   ok"; else failed+=("$t"); echo "   FAILED"; fi
done

echo
echo "deploy-app tests: $passed passed, ${#failed[@]} failed"
[ "${#failed[@]}" -eq 0 ] || { printf '  - %s\n' "${failed[@]}"; exit 1; }
