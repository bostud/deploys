#!/bin/sh
set -eu
case "${1:-serve}" in
  migrate)
    [ "$FAIL_MIGRATE" = 1 ] && { echo "broken migration in $RELEASE" >&2; exit 1; }
    psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -qc \
      "CREATE TABLE IF NOT EXISTS migrations_log (release text NOT NULL); INSERT INTO migrations_log VALUES ('$RELEASE');"
    ;;
  serve)
    touch /tmp/ready
    exec sleep infinity
    ;;
esac
