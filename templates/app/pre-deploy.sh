#!/usr/bin/env bash
# Run by deploy-app before migrations: a failed backup stops the release.
# Keeps the newest BACKUP_KEEP (default 3) dumps in /opt/apps/__APP__/backups.
set -euo pipefail
exec "${DEPLOY_BIN:-/opt/deploys/bin}/backup-postgres" postgres
