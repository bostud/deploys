#!/usr/bin/env bash
# Tests of the secret-handling steps of .github/workflows (`make test-secrets`).
#
# Reusable workflows run in the caller's checkout, so their shell lives inline in
# `run:` blocks. Each test pulls a step's own script out of the workflow by name
# and runs it the way Actions does (bash -eo pipefail) in a sandbox: stub gcloud
# serves secrets from files, stub ssh/scp/ssh-keyscan only record their calls.
# Needs Docker (yq) and jq.
#
#   TEST_FILTER=<regex>  run only matching test_* functions
# shellcheck disable=SC2016 # literal ${VAR} and $* are the point: workflows and stubs expand them
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$root"
: "${YQ_IMAGE:=mikefarah/yq:4.55.1}"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

PROJECT=test-project
KEY=$'-----BEGIN OPENSSH PRIVATE KEY-----\nb3BlbnNzaC1rZXktdjEAAAAAkey-line-two\n-----END OPENSSH PRIVATE KEY-----'
TOKEN=ghp_testtokenvalue0123456789
KNOWN='203.0.113.7 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIknownhostkey'
APP_ENV=$'APP_DOMAIN=\'zapys.test\'\nPOSTGRES_PASSWORD=\'pg-secret-value\'\nAPI_OIDC_CLIENT_SECRET=\'oidc-secret-value\''

# ---------------------------------------------------------------------------
# helpers
# ---------------------------------------------------------------------------
die() { echo "    ASSERT: $*" >&2; exit 1; }
assert_eq() { [ "$1" = "$2" ] || die "${3:-values differ}: expected '$2', got '$1'"; }
assert_contains() { [[ "$1" == *"$2"* ]] || die "${3:-missing text}: '$2' not in: $1"; }
assert_not_contains() { [[ "$1" != *"$2"* ]] || die "${3:-unexpected text}: '$2' found in: $1"; }
mode() { stat -c '%a' "$1"; }

# Workflow as JSON, converted once per run.
wf_json() {
  local json
  json="$work/$(basename "$1" .yml).json"
  [ -s "$json" ] || docker run --rm -i "$YQ_IMAGE" -o=json < ".github/workflows/$1" > "$json"
  printf '%s' "$json"
}

# step_field <workflow> <step name prefix> <jq field>: the field of the one matching step.
step_field() {
  jq -er --arg n "$2" --arg f "$3" '
    [.jobs[].steps[] | select((.name // "") | startswith($n))]
    | if length == 1 then .[0][$f] // "" else error("\(length) steps named \($n)*") end' "$(wf_json "$1")"
}

new_sandbox() {
  sb="$work/sb.$RANDOM$RANDOM"
  mkdir -p "$sb/home" "$sb/tmp" "$sb/ws" "$sb/secrets" "$sb/bin"
  : > "$sb/calls"; : > "$sb/env"; : > "$sb/output"
  cat > "$sb/bin/gcloud" <<'EOF'
#!/usr/bin/env bash
# gcloud secrets versions access latest --secret=<name> --project=<project>
echo "gcloud $*" >> "$SB/calls"
name="" project=""
for a in "$@"; do
  case "$a" in --secret=*) name="${a#--secret=}" ;; --project=*) project="${a#--project=}" ;; esac
done
if [ "$1 $2 $3 $4" = "secrets versions access latest" ] && [ -f "$SB/secrets/$name" ]; then
  cat "$SB/secrets/$name"; exit 0
fi
echo "ERROR: (gcloud.secrets.versions.access) PERMISSION_DENIED: Permission 'secretmanager.versions.access' denied for resource 'projects/$project/secrets/$name/versions/latest' (or it may not exist)." >&2
exit 1
EOF
  for tool in ssh scp ssh-keyscan; do
    printf '#!/usr/bin/env bash\necho "%s $*" >> "$SB/calls"\ncat > /dev/null\n' "$tool" > "$sb/bin/$tool"
  done
  chmod +x "$sb/bin/"*
}

secret() { printf '%s' "$2" > "$sb/secrets/$1"; } # secret <name> <value>

server_secrets() {
  secret vps-ssh-host 203.0.113.7
  secret vps-ssh-user deploy
  secret vps-ssh-key "$KEY"
  secret vps-ssh-known-hosts "$KNOWN"
  secret ghcr-read-token "$TOKEN"
}

# run_step <workflow> <step name prefix> [VAR=value...]: runs the step's script
# in the sandbox; its output goes to $sb/out, the exit status is returned.
run_step() {
  local wf="$1" name="$2"; shift 2
  step_field "$wf" "$name" run > "$sb/step.sh"
  (
    cd "$sb/ws"
    env PATH="$sb/bin:$PATH" HOME="$sb/home" RUNNER_TEMP="$sb/tmp" SB="$sb" \
      GITHUB_WORKSPACE="$sb/ws" GITHUB_ENV="$sb/env" GITHUB_OUTPUT="$sb/output" \
      GCP_PROJECT_ID="$PROJECT" GCP_WORKLOAD_IDENTITY_PROVIDER=projects/1/locations/global/workloadIdentityPools/github/providers/github-actions \
      "$@" bash --noprofile --norc -eo pipefail "$sb/step.sh"
  ) > "$sb/out" 2>&1
}
out() { cat "$sb/out"; }
log_without_masks() { grep -v '^::add-mask::' "$sb/out" || true; }
calls() { cat "$sb/calls"; }
ssh_calls() { grep -E '^(ssh|scp|ssh-keyscan) ' "$sb/calls" || true; }

# ---------------------------------------------------------------------------
# server access: deploy.yml and server.yml share the contract
# ---------------------------------------------------------------------------
SERVER_ACCESS="Server access"

test_server_access_writes_ssh_files_and_token() {
  for wf in deploy.yml server.yml; do
    new_sandbox; server_secrets
    run_step "$wf" "$SERVER_ACCESS" || die "$wf: step failed: $(out)"
    assert_eq "$(cat "$sb/home/.ssh/id_deploy")" "$KEY" "$wf: private key"
    assert_eq "$(mode "$sb/home/.ssh/id_deploy")" 600 "$wf: key mode"
    assert_eq "$(cat "$sb/home/.ssh/known_hosts")" "$KNOWN" "$wf: known_hosts"
    local config; config="$(cat "$sb/home/.ssh/config")"
    assert_contains "$config" "Host target" "$wf: ssh config"
    assert_contains "$config" "HostName 203.0.113.7" "$wf: ssh config"
    assert_contains "$config" "User deploy" "$wf: ssh config"
    assert_contains "$config" "StrictHostKeyChecking yes" "$wf: ssh config"
    assert_eq "$(cat "$sb/tmp/ghcr-token")" "$TOKEN" "$wf: ghcr token"
    assert_eq "$(mode "$sb/tmp/ghcr-token")" 600 "$wf: token mode"
    assert_contains "$(calls)" "--project=$PROJECT" "$wf: reads from GCP_PROJECT_ID"
    assert_eq "$(ssh_calls)" "" "$wf: no connection while reading secrets"
  done
}

test_server_access_masks_key_and_token() {
  for wf in deploy.yml server.yml; do
    new_sandbox; server_secrets
    run_step "$wf" "$SERVER_ACCESS" || die "$wf: step failed: $(out)"
    while IFS= read -r line; do
      assert_contains "$(out)" "::add-mask::$line" "$wf: key line masked"
    done <<< "$KEY"
    assert_contains "$(out)" "::add-mask::$TOKEN" "$wf: token masked"
  done
}

test_server_access_keeps_secrets_out_of_env_and_log() {
  for wf in deploy.yml server.yml; do
    new_sandbox; server_secrets
    run_step "$wf" "$SERVER_ACCESS" || die "$wf: step failed: $(out)"
    local env_file; env_file="$(cat "$sb/env")"
    assert_not_contains "$env_file" "key-line-two" "$wf: key in GITHUB_ENV"
    assert_not_contains "$env_file" "$TOKEN" "$wf: token in GITHUB_ENV"
    assert_not_contains "$(log_without_masks)" "key-line-two" "$wf: key in log"
    assert_not_contains "$(log_without_masks)" "$TOKEN" "$wf: token in log"
  done
}

test_server_access_missing_secrets_named_before_any_connection() {
  for wf in deploy.yml server.yml; do
    new_sandbox; server_secrets
    rm "$sb/secrets/vps-ssh-key" "$sb/secrets/vps-ssh-known-hosts"
    if run_step "$wf" "$SERVER_ACCESS"; then die "$wf: step succeeded without vps-ssh-key"; fi
    assert_contains "$(out)" "::error::" "$wf: error annotation"
    assert_contains "$(out)" "vps-ssh-key" "$wf: names vps-ssh-key"
    assert_contains "$(out)" "vps-ssh-known-hosts" "$wf: names vps-ssh-known-hosts"
    assert_eq "$(ssh_calls)" "" "$wf: no ssh, scp or ssh-keyscan"
  done
}

test_server_access_empty_known_hosts_fails_without_keyscan() {
  for wf in deploy.yml server.yml; do
    new_sandbox; server_secrets
    secret vps-ssh-known-hosts ""
    if run_step "$wf" "$SERVER_ACCESS"; then die "$wf: step succeeded with empty known hosts"; fi
    assert_contains "$(out)" "vps-ssh-known-hosts" "$wf: names vps-ssh-known-hosts"
    assert_eq "$(ssh_calls)" "" "$wf: no ssh-keyscan fallback"
  done
}

test_server_access_rejects_malformed_host() {
  new_sandbox; server_secrets
  secret vps-ssh-host $'203.0.113.7\nProxyCommand evil'
  if run_step deploy.yml "$SERVER_ACCESS"; then die "step accepted a multi-line host"; fi
  assert_contains "$(out)" "vps-ssh-host" "names vps-ssh-host"
}

test_no_step_falls_back_to_keyscan() {
  for wf in deploy.yml server.yml; do
    assert_not_contains "$(jq -r '[.jobs[].steps[].run // ""] | join("\n")' "$(wf_json "$wf")")" "ssh-keyscan" "$wf"
  done
}

test_registry_login_uses_token_file() {
  for wf in deploy.yml server.yml; do
    new_sandbox; server_secrets
    run_step "$wf" "$SERVER_ACCESS" || die "$wf: step failed: $(out)"
    : > "$sb/calls"
    run_step "$wf" "Registry login" OWNER=bostud || die "$wf: registry login failed: $(out)"
    assert_contains "$(calls)" "docker login ghcr.io -u 'bostud' --password-stdin" "$wf: docker login over ssh"
    assert_not_contains "$(out)" "$TOKEN" "$wf: token in log"
  done
}

# ---------------------------------------------------------------------------
# settings checks
# ---------------------------------------------------------------------------
test_validate_requires_gcp_settings() {
  local wf step
  for pair in "deploy.yml:Validate inputs" "server.yml:Validate settings"; do
    wf="${pair%%:*}" step="${pair#*:}"
    for var in GCP_WORKLOAD_IDENTITY_PROVIDER GCP_PROJECT_ID; do
      new_sandbox
      if run_step "$wf" "$step" APP=zapys IMAGE_REGISTRY=ghcr.io/bostud IMAGE_TAG=abc ENV_SECRET=zapys-env \
        FILES="" REMOTE_SCRIPT="" "$var="; then
        die "$wf: '$step' passed with empty $var"
      fi
      assert_contains "$(out)" "$var" "$wf: names $var"
    done
  done
}

test_validate_inputs_accepts_complete_settings() {
  new_sandbox
  mkdir -p "$sb/ws/deploy" && touch "$sb/ws/deploy/compose.yaml"
  run_step deploy.yml "Validate inputs" APP=zapys IMAGE_REGISTRY=ghcr.io/bostud IMAGE_TAG=abc \
    ENV_SECRET=zapys-env FILES=deploy/compose.yaml REMOTE_SCRIPT="" || die "valid inputs rejected: $(out)"
}

test_validate_inputs_rejects_bad_env_secret_name() {
  new_sandbox
  if run_step deploy.yml "Validate inputs" APP=zapys IMAGE_REGISTRY=ghcr.io/bostud IMAGE_TAG=abc \
    ENV_SECRET='zapys env;x' FILES="" REMOTE_SCRIPT=""; then
    die "accepted an invalid env-secret"
  fi
  assert_contains "$(out)" "env-secret" "names the input"
}

# ---------------------------------------------------------------------------
# app .env (deploy.yml)
# ---------------------------------------------------------------------------
test_app_settings_writes_env_file() {
  new_sandbox; secret zapys-env "$APP_ENV"
  run_step deploy.yml "App settings" ENV_SECRET=zapys-env || die "step failed: $(out)"
  assert_contains "$(cat "$sb/tmp/app.env")" "POSTGRES_PASSWORD='pg-secret-value'" "app.env content"
  assert_eq "$(mode "$sb/tmp/app.env")" 600 "app.env mode"
  assert_contains "$(calls)" "--secret=zapys-env" "reads env-secret"
  assert_not_contains "$(out)" "pg-secret-value" "app.env in log"
}

test_app_settings_missing_secret_named() {
  new_sandbox
  if run_step deploy.yml "App settings" ENV_SECRET=zapys-env; then die "step succeeded without the secret"; fi
  assert_contains "$(out)" "::error::" "error annotation"
  assert_contains "$(out)" "zapys-env" "names the secret"
}

test_app_settings_invalid_env_named_without_content() {
  new_sandbox; secret zapys-env $'APP_DOMAIN=\'zapys.test\'\nBROKEN=( hidden-secret-fragment'
  if run_step deploy.yml "App settings" ENV_SECRET=zapys-env; then die "step accepted an invalid .env"; fi
  assert_contains "$(out)" "zapys-env" "names the secret"
  assert_not_contains "$(out)" "hidden-secret-fragment" "content in log"
}

test_health_url_from_app_env() {
  new_sandbox; secret zapys-env "$APP_ENV"
  run_step deploy.yml "App settings" ENV_SECRET=zapys-env || die "app settings failed: $(out)"
  run_step deploy.yml "Health URL" 'HEALTH_URL=https://${APP_DOMAIN}/api/readyz' || die "health url failed: $(out)"
  assert_contains "$(cat "$sb/output")" "url=https://zapys.test/api/readyz" "url output"
  assert_contains "$(cat "$sb/output")" "origin=https://zapys.test" "origin output"
  assert_not_contains "$(out)" "pg-secret-value" "app.env in log"
}

# ---------------------------------------------------------------------------
# traefik settings (server.yml)
# ---------------------------------------------------------------------------
test_traefik_settings_written() {
  new_sandbox
  secret traefik-env $'ACME_EMAIL=\'ops@example.com\'\nDASHBOARD_AUTH=\'admin:$2y$05$hash\''
  run_step server.yml "Traefik settings" || die "step failed: $(out)"
  assert_contains "$(cat "$sb/tmp/traefik.env")" "DASHBOARD_AUTH='admin:\$2y\$05\$hash'" "traefik.env content"
  assert_eq "$(mode "$sb/tmp/traefik.env")" 600 "traefik.env mode"
  assert_not_contains "$(out)" "hash" "traefik.env in log"
}

test_traefik_settings_require_keys() {
  new_sandbox; secret traefik-env "DASHBOARD_HOST='traefik.example.com'"
  if run_step server.yml "Traefik settings"; then die "step succeeded without ACME_EMAIL"; fi
  assert_contains "$(out)" "ACME_EMAIL" "names ACME_EMAIL"
  assert_contains "$(out)" "DASHBOARD_AUTH" "names DASHBOARD_AUTH"
}

test_traefik_settings_missing_secret_named() {
  new_sandbox
  if run_step server.yml "Traefik settings"; then die "step succeeded without traefik-env"; fi
  assert_contains "$(out)" "traefik-env" "names the secret"
}

# ---------------------------------------------------------------------------
# build-args (build-push.yml)
# ---------------------------------------------------------------------------
test_build_args_filled_from_env_secret() {
  new_sandbox; secret zapys-env "$APP_ENV"
  run_step build-push.yml "App settings for build-args" ENV_SECRET=zapys-env || die "step failed: $(out)"
  run_step build-push.yml "Build args" 'BUILD_ARGS=PUBLIC_URL=https://${APP_DOMAIN}' || die "build args failed: $(out)"
  assert_contains "$(cat "$sb/output")" "PUBLIC_URL=https://zapys.test" "substituted build-arg"
  assert_not_contains "$(out)" "pg-secret-value" "app env in log"
}

test_build_args_without_env_secret() {
  new_sandbox
  run_step build-push.yml "Build args" 'BUILD_ARGS=MODE=static' || die "build args failed: $(out)"
  assert_contains "$(cat "$sb/output")" "MODE=static" "plain build-arg"
  assert_eq "$(calls)" "" "no secret read"
}

test_build_push_reads_secrets_only_with_env_secret() {
  local cond
  for step in "Google Cloud" "App settings for build-args"; do
    cond="$(step_field build-push.yml "$step" if)"
    assert_contains "$cond" "inputs.env-secret != ''" "'$step' runs only with env-secret"
  done
}

# ---------------------------------------------------------------------------
# runner
# ---------------------------------------------------------------------------
mapfile -t tests < <(declare -F | awk '{print $3}' | grep '^test_' | grep -E "${TEST_FILTER:-.}")
failed=0
for t in "${tests[@]}"; do
  if ( "$t" ); then echo "ok   $t"; else echo "FAIL $t"; failed=$((failed + 1)); fi
done
echo
if [ "$failed" -gt 0 ]; then echo "secrets tests: $failed of ${#tests[@]} failed"; exit 1; fi
echo "secrets tests: all ${#tests[@]} passed"
