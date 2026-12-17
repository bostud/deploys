#!/usr/bin/env bash
# Same shape as an app's deploy/pre-deploy.sh: back up before the release.
set -euo pipefail
exec "${DEPLOY_BIN:-/opt/deploys/bin}/backup-postgres" db
