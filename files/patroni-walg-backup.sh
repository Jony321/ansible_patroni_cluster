#!/bin/bash
set -euo pipefail

# Скрипт запускается по cron на всех нодах кластера, но выполняет бэкап/очистку только на текущем мастере.
CONTAINER_NAME="${1:?Container name required}"
PATRONI_PORT="${2:?Patroni port required}"
ACTION="${3:?Action (backup|delete) required}"
RETENTION_DAYS="${4:-7}"

# 1. Быстрая проверка через Patroni API (/primary отдаёт HTTP 200 только на лидере)
if ! curl -sf "http://127.0.0.1:${PATRONI_PORT}/primary" >/dev/null 2>&1; then
  echo "$(date -Is) [${CONTAINER_NAME}] Node is not primary, skipping wal-g ${ACTION}."
  exit 0
fi

# 2. Контрольная проверка в PostgreSQL: t = мастер, f = реплика (режим recovery)
# Флаги -tAc выводят только чистое значение без заголовков и отступов
IS_PRIMARY=$(docker exec "${CONTAINER_NAME}" psql -tAc "SELECT NOT pg_is_in_recovery()" 2>/dev/null || echo "f")
if [ "${IS_PRIMARY}" != "t" ]; then
  echo "$(date -Is) [${CONTAINER_NAME}] PostgreSQL is in recovery, skipping wal-g ${ACTION}."
  exit 0
fi

# 3. Запускаем wal-g.sh через exec (подменяем процесс bash, чтобы напрямую вернуть код ошибки в cron)
case "${ACTION}" in
  backup)
    # wal-g backup-push сам решает, делать full или delta-бэкап, опираясь на env WALG_DELTA_MAX_STEPS:
    # если прошлых бэкапов нет или достигнут лимит шагов WALG_DELTA_MAX_STEPS — создаётся full,
    # в остальные запуски — инкрементальный delta-бэкап (только изменённые страницы БД).
    #
    # Параметр WALG_DELTA_MAX_STEPS (схема full/инкремент) не передаётся в строке cron —
    # он уже проброшен ролью напрямую в env контейнера Patroni (см. tasks/run_patroni_in_docker.yml).
    # Проверить текущее значение на хосте можно командой: docker exec <container> env | grep WALG_DELTA_MAX_STEPS
    exec docker exec "${CONTAINER_NAME}" /usr/local/bin/wal-g.sh backup-push /patroni_db/postgresql/data
    ;;
  delete)
    # Удаляем бэкапы старше RETENTION_DAYS, но флаг FIND_FULL гарантирует сохранение последнего full-бэкапа
    # перед окном хранения (и всех связанных с ним дельт/WAL), чтобы цепочка восстановления оставалась целой.
    CUTOFF_DATE=$(date -u -d "-${RETENTION_DAYS} days" '+%FT%TZ')
    exec docker exec "${CONTAINER_NAME}" /usr/local/bin/wal-g.sh delete before FIND_FULL "${CUTOFF_DATE}" --confirm
    ;;
esac
