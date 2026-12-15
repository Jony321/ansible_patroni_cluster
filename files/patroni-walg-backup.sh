#!/bin/bash
set -euo pipefail

CONTAINER_NAME="${1:?Container name required}"
PATRONI_PORT="${2:?Patroni port required}"
ACTION="${3:?Action (backup|delete) required}"
RETENTION_DAYS="${4:-7}"

# 1. Проверка через Patroni API (/primary возвращает 200 только на мастере)
if ! curl -sf "http://127.0.0.1:${PATRONI_PORT}/primary" >/dev/null 2>&1; then
  echo "$(date -Is) [${CONTAINER_NAME}] Node is not primary, skipping wal-g ${ACTION}."
  exit 0
fi

# 2. Контрольная проверка прямо в PostgreSQL
IS_PRIMARY=$(docker exec "${CONTAINER_NAME}" psql -tAc "SELECT NOT pg_is_in_recovery()" 2>/dev/null || echo "f")
if [ "${IS_PRIMARY}" != "t" ]; then
  echo "$(date -Is) [${CONTAINER_NAME}] PostgreSQL is in recovery, skipping wal-g ${ACTION}."
  exit 0
fi

case "${ACTION}" in
  backup)
    exec docker exec "${CONTAINER_NAME}" /usr/local/bin/wal-g.sh backup-push /patroni_db/postgresql/data
    ;;
  delete)
    CUTOFF_DATE=$(date -u -d "-${RETENTION_DAYS} days" '+%FT%TZ')
    exec docker exec "${CONTAINER_NAME}" /usr/local/bin/wal-g.sh delete before FIND_FULL "${CUTOFF_DATE}" --confirm
    ;;
  *)
    echo "Unknown action: ${ACTION}" >&2
    exit 1
    ;;
esac
