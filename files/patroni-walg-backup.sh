#!/bin/bash
set -euo pipefail

# Скрипт запускается по cron на всех нодах кластера, но выполняет бэкап/очистку только на текущем мастере.
CONTAINER_NAME="${1:?Container name required}"
PATRONI_PORT="${2:?Patroni port required}"
ACTION="${3:?Action (backup|delete) required}"
RETENTION_DAYS="${4:-7}"

# 1. Проверка роли ноды через Patroni REST API (/primary: 200 — лидер, 503 — реплика/не-лидер).
# Явно различаем ответ реплики (503) и недоступность API (000, таймаут и т.д.), чтобы падение Patroni не маскировалось под skip.
HTTP_CODE="000"
if ! HTTP_CODE=$(curl -sS --max-time 5 -o /dev/null -w '%{http_code}' "http://127.0.0.1:${PATRONI_PORT}/primary"); then
  HTTP_CODE="${HTTP_CODE:-000}"
fi

case "${HTTP_CODE}" in
  200)
    ;;
  503)
    echo "$(date -Is) [${CONTAINER_NAME}] Node is not primary (HTTP 503), skipping wal-g ${ACTION}."
    exit 0
    ;;
  *)
    echo "$(date -Is) [${CONTAINER_NAME}] Patroni API unreachable or unexpected status (HTTP ${HTTP_CODE}) for wal-g ${ACTION}." >&2
    exit 1
    ;;
esac

# 2. Контрольная проверка в PostgreSQL: t = мастер, f = реплика (режим recovery).
# Ошибки docker exec / psql не глушатся, чтобы падение контейнера или БД вызывало ошибку cron-задачи.
if ! IS_PRIMARY=$(docker exec "${CONTAINER_NAME}" psql -tAc "SELECT NOT pg_is_in_recovery()"); then
  echo "$(date -Is) [${CONTAINER_NAME}] Failed to query PostgreSQL recovery state via docker exec." >&2
  exit 1
fi

if [ "${IS_PRIMARY}" != "t" ]; then
  echo "$(date -Is) [${CONTAINER_NAME}] PostgreSQL is in recovery, skipping wal-g ${ACTION}."
  exit 0
fi

# 3. Защита от параллельного запуска (backup/delete) для одного контейнера через flock.
# Используем файловый дескриптор 9 вместо `exec flock -n ...`, чтобы при занятом локе
# корректно залогировать пропуск и завершиться с кодом 0, а не падать как ошибка cron.
LOCK_FILE="/run/patroni-walg-${CONTAINER_NAME}.lock"
exec 9>"${LOCK_FILE}"
if ! flock -n 9; then
  echo "$(date -Is) [${CONTAINER_NAME}] Another wal-g job is already running (lock: ${LOCK_FILE}), skipping ${ACTION}."
  exit 0
fi

# 4. Запускаем wal-g.sh через exec (подменяем процесс bash, чтобы напрямую вернуть код ошибки в cron)
case "${ACTION}" in
  backup)
    # wal-g backup-push сам решает, делать full или delta-бэкап, опираясь на env WALG_DELTA_MAX_STEPS:
    # если прошлых бэкапов нет или достигнут лимит шагов WALG_DELTA_MAX_STEPS — создаётся full,
    # в остальные запуски — инкрементальный delta-бэкап (только изменённые страницы БД).
    #
    # Путь к PGDATA берём из PATRONI_POSTGRESQL_DATA_DIR внутри контейнера (с fallback на дефолт),
    # чтобы не дублировать настройку postgres_data_dir из defaults/main.yml.
    # Параметр WALG_DELTA_MAX_STEPS (схема full/инкремент) также пробрасывается напрямую в env контейнера.
    exec docker exec "${CONTAINER_NAME}" sh -c 'exec /usr/local/bin/wal-g.sh backup-push "${PATRONI_POSTGRESQL_DATA_DIR:-/patroni_db/postgresql/data}"'
    ;;
  delete)
    # Удаляем бэкапы старше RETENTION_DAYS, но флаг FIND_FULL гарантирует сохранение последнего full-бэкапа
    # перед окном хранения (и всех связанных с ним дельт/WAL), чтобы цепочка восстановления оставалась целой.
    CUTOFF_DATE=$(date -u -d "-${RETENTION_DAYS} days" '+%FT%TZ')
    exec docker exec "${CONTAINER_NAME}" /usr/local/bin/wal-g.sh delete before FIND_FULL "${CUTOFF_DATE}" --confirm
    ;;
  *)
    echo "$(date -Is) [${CONTAINER_NAME}] Unknown action '${ACTION}', expected 'backup' or 'delete'." >&2
    exit 1
    ;;
esac
