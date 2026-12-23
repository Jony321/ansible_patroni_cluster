# ansible_patroni_cluster

Ansible-роль для развёртывания отказоустойчивого кластера PostgreSQL под управлением **Patroni** и **Consul** (DCS) в Docker-контейнерах с опциональной поддержкой резервного копирования и восстановления через **wal-g** (в S3 / MinIO или локальное хранилище).

## Возможности

1. **4 поддерживаемых сценария развёртывания одной ролью:**
   * 1 хост без `wal-g` (standalone PostgreSQL + Patroni + Consul)
   * 1 хост с `wal-g` (бэкапы, непрерывная архивация WAL и восстановление)
   * 3 хоста без `wal-g` (HA-кластер с кворумом Consul и репликацией)
   * 3 хоста с `wal-g` (HA-кластер с выгрузкой в S3 строго с текущего мастера и поддержкой failover)
2. **Безопасная Precheck-матрица:**
   * Проверка состояния локальной базы данных (`PGDATA`) и хранилища `wal-g` до изменения состояния кластера.
   * Защита от случайной перезаписи непустой БД или бакета при отсутствии флага `walg_force: true`.
   * Поддержка идемпотентных повторных запусков на уже настроенном кластере (`plan=keep`).
3. **Умный бэкап только с мастера:**
   * Скрипт-обёртка `/usr/local/bin/patroni-walg-backup.sh` по расписанию проверяет статус ноды через Patroni API (`/primary`) и функцию PostgreSQL `NOT pg_is_in_recovery()`.
   * На репликах скрипт тихо завершается, не нагружая хранилище и не создавая конфликтов.
   * При переезде мастера (`failover`/`switchover`) новый мастер автоматически продолжает выгрузку и создаёт дельта-бэкапы поверх существующих.
4. **Режимы восстановления (`walg_restore_only` и `walg_force`):**
   * `walg_restore_only: true` — развёртывание ноды только для восстановления данных (dev/staging/просмотр бэкапа), выгрузка в бакет при этом отключается (`archive_mode: off`).
   * `walg_force: true` — принудительный сброс существующей БД и ключей в Consul для повторной заливки из бакета.
   * Автоматическое восстановление кластера через кастомный `bootstrap.method: walg` в `patroni.yml`.
   * *Важно для 3-нодового кластера:* при `walg_force: true` сбрасывается локальный `PGDATA` и удаляется ключ `service/<cluster_name>` из Consul KV, поэтому плейбук с `walg_force=true` нужно запускать **на все ноды кластера сразу** (без `-l` на одну ноду). Если принудительный сброс выполнен только на одной ноде, на оставшихся репликах потребуется `patronictl reinit <cluster_name> <member>`.
5. **Поддержка Multi-cluster:**
   * Возможность развернуть несколько независимых кластеров PostgreSQL на одном сервере через переменную `patroni_clusters` (с раздельными Compose-проектами).

---

## Требования

* **Ansible:** 2.14+
* **Коллекция:** `community.docker`
* **Docker & Docker Compose v2** на целевых хостах.
* **Docker-образ с Patroni и wal-g:** например, `jony321/patroni:18.0-walg` (содержит Patroni 4.x, PostgreSQL 18, `wal-g` v3.0.x и `apprise`).
* **Коллекция:** `community.docker >= 3.6.0` (объявлена в `meta/requirements.yml`: `ansible-galaxy collection install -r meta/requirements.yml`)

### Примечания по безопасности и обновлению

* **Аутентификация PostgreSQL (`scram-sha-256`):** в `postgresql_pg_hba` по умолчанию используется `scram-sha-256` (включая `local all all scram-sha-256`), что соответствует `password_encryption` в PostgreSQL 18. Локальный `psql` по unix-сокету внутри контейнера запрашивает пароль (`PGPASSWORD`); при необходимости беспарольного доступа внутри контейнера правило `local` можно переопределить на `peer`.
* **Обновление со старой версии роли:** в этой версии Compose-проекты разделены (`patroni_consul` для Consul и `{{ item.service_name }}` — по умолчанию `patroni` — для Patroni), чтобы убрать предупреждения про orphan-контейнеры и поддержать multi-cluster. Перед обновлением уже развёрнутого кластера со старой версии роли остановите прежний Compose-проект (например, `docker compose -p patroni_cluster down`) — данные в `/var/lib/postgres/` и `/var/lib/consul/` при этом сохранятся.

---

## Основные переменные роли

Полный список переменных и их значений по умолчанию находится в `defaults/main.yml`.

### Сеть и Consul
| Переменная | По умолчанию | Описание |
|---|---|---|
| `cluster_host_ip` | `192.168.1.1` | IP текущего хоста (advertise IP) |
| `cluster_peer1_ip` | `192.168.1.2` | IP первой соседней ноды для Consul retry-join |
| `cluster_peer2_ip` | `192.168.1.3` | IP второй соседней ноды для Consul retry-join |
| `cluster_manage_docker_network` | `false` | Автоматически создавать внешнюю Docker-сеть роли |
| `cluster_docker_network_name` | `default_patroni_cluster` | Имя общей Docker-сети для Consul и Patroni |
| `consul_host` | `{{ inventory_hostname }}` | Уникальное имя ноды Consul |
| `consul_compose_project_name` | `patroni_consul` | Имя Compose-проекта для контейнера Consul |
| `consul_docker_command` | `... -bootstrap-expect 3 ...` | Команда запуска агента Consul (для 1 ноды меняется на `-bootstrap-expect 1`) |
| `consul_data_dir` | `/var/lib/consul/` | Каталог на хосте для `/consul/data` (сохраняет Raft и DCS при пересоздании контейнера) |

### Patroni и PostgreSQL
| Переменная | По умолчанию | Описание |
|---|---|---|
| `patroni_name` | `memeber_1` | Уникальное имя ноды Patroni (рекомендуется `{{ inventory_hostname }}`) |
| `cluster_name` | `cluster_1` | Имя (scope) кластера |
| `patroni_image` | `ageres210784/patroni` | Образ контейнера (для wal-g: `jony321/patroni`) |
| `patroni_image_version` | `"18.0"` | Тег образа (для wal-g: `"18.0-walg"`) |
| `cluster_database_dir` | `/var/lib/postgres/` | Каталог данных на хосте |
| `patroni_config_dir` | `/etc/patroni` | Каталог конфига `patroni.yml` на хосте |

### Настройки `wal-g`
| Переменная | По умолчанию | Описание |
|---|---|---|
| `walg_s3_prefix` | `""` | Путь к хранилищу в S3 (`s3://bucket/path`). Если пуст — wal-g выключен |
| `walg_file_prefix` | `""` | Локальный путь к бэкапам (для тестов/NFS) |
| `walg_restore_only` | `false` | Режим «только восстановление» (без записи новых WAL/бэкапов в хранилище) |
| `walg_force` | `false` | Разрешить сброс существующей БД и Consul-ключа при повторном восстановлении |
| `walg_aws_region` | `""` | AWS / S3 регион |
| `walg_aws_endpoint` | `""` | Custom S3 endpoint (для MinIO/Selectel/Yandex Cloud) |
| `walg_aws_access_key_id` | `""` | Access Key |
| `walg_aws_secret_access_key` | `""` | Secret Key |
| `walg_aws_s3_force_path_style` | `""` | Использовать Path-style адресацию (актуально для MinIO) |
| `walg_compression_method` | `"brotli"` | Метод сжатия wal-g (`brotli`, `lz4`, `gzip`, `zstd`) |
| `walg_delta_max_steps` | `6` | Максимальное количество дельта-бэкапов перед полным |
| `walg_archive_timeout` | `3600` | Таймаут принудительного сброса WAL в секундах |
| `walg_restore_name` | `"LATEST"` | Имя бэкапа для восстановления (или `LATEST`) |
| `walg_apprise_target` | `""` | URI для отправки алертов через apprise при ошибке бэкапа |
| `walg_backup_cron_schedule` | `"0 2 * * *"` | Расписание полного/дельта бэкапа |
| `walg_delete_cron_schedule` | `"0 1 * * *"` | Расписание очистки старых бэкапов |
| `walg_retention_days` | `7` | Срок хранения бэкапов в днях |


### Как работает механизм бэкапа и ротации

1. **Непрерывная архивация WAL:** при включённом `wal-g` (и `walg_restore_only: false`) в Patroni DCS выставляются `archive_mode: on` и `archive_command: wal-g wal-push %p`. PostgreSQL отправляет закрытые WAL-сегменты только на текущем мастере.
2. **Полные (full) и инкрементальные (delta) бэкапы по cron:**
   * Ежедневно по расписанию `walg_backup_cron_schedule` на всех нодах запускается `/usr/local/bin/patroni-walg-backup.sh`.
   * Скрипт проверяет через Patroni API (`/primary`) и PostgreSQL (`NOT pg_is_in_recovery()`), является ли нода мастером. Реплики завершают работу с кодом `0`, бэкап делает только мастер.
   * Вызывается `wal-g.sh backup-push`. Тип бэкапа управляется переменной `walg_delta_max_steps` (`WALG_DELTA_MAX_STEPS`):
     * при первом запуске в пустой бакет делается **full**-бэкап;
     * следующие `walg_delta_max_steps` запусков делаются **инкрементальные (delta)** бэкапы (сохраняются только изменённые страницы);
     * после исчерпания лимита `wal-g` автоматически делает новый **full**-бэкап.
   * При значении по умолчанию `walg_delta_max_steps: 6` и ежедневном cron полный бэкап делается раз в неделю (1 full + 6 delta). Для схемы «1 full в месяц + ежедневные инкременты» достаточно задать `walg_delta_max_steps: 29` или `30`.
3. **Ротация (`FIND_FULL`):**
   * По расписанию `walg_delete_cron_schedule` на мастере выполняется `wal-g delete before FIND_FULL <дата N дней назад> --confirm`.
   * `FIND_FULL` сохраняет полный бэкап, на который опираются свежие инкременты (даже если сам full был создан раньше `walg_retention_days` дней назад), и удаляет старые цепочки целиком только тогда, когда появляется более новый full за пределами окна хранения.

### Приоритет конфигурации: Consul DCS vs `patroni.yml`

1. Секция `bootstrap.dcs` в файле `patroni.yml` используется Patroni **однократно** — только при первичной инициализации нового кластера (когда в Consul ещё нет ключа `/service/<cluster_name>`).
2. После инициализации кластера единственным источником правды для динамических параметров (`ttl`, `loop_wait`, `max_connections`, `archive_mode`, `archive_command` и др.) является **Consul (DCS)**.
3. Даже при одновременной остановке и последующем запуске всех 3 нод кластера (как контейнеров `patroni`, так и `consul`) параметры из `patroni.yml` **не перетирают** патчи, внесённые в Consul через `patronictl edit-config` или REST API Patroni.
4. Для защиты KV-хранилища Consul при обновлении образа или пересоздании самого контейнера `consul` используется каталог на хосте `{{ consul_data_dir }}:/consul/data`.
   * *Примечание:* при ручном полном сносе стенда для создания кластера Consul с нуля на тех же хостах необходимо очистить не только контейнер, но и этот каталог (`rm -rf /var/lib/consul/*`).

---

## Матрица Precheck

Перед любыми действиями роль анализирует состояние локальной БД и целевого хранилища:

| Режим | Локальная БД | Хранилище wal-g | Действие роли |
|---|---|---|---|
| `restore_only: true` | Пустая / `force: true` | Не пустое | **Восстановление базы**, архивация отключена |
| `restore_only: true` | Не пустая, `force: false` | Не пустое | **FAIL:** защита существующей БД от перезаписи |
| `restore_only: true` | Любая | Пустое | **FAIL:** восстанавливать нечего |
| Стандартный (`restore_only: false`) | Пустая | Пустое | **Чистый bootstrap:** инициализация БД + запись WAL/бэкапов в хранилище |
| Стандартный | Пустая | Не пустое | **Восстановление базы:** подтягивание данных + продолжение выгрузки |
| Стандартный | Не пустая | Пустое | **Подключение:** текущая БД сохраняется, подключается архивация в бакет |
| Стандартный | Не пустая | Не пустое (`force: true`) | **Сброс и восстановление:** удаление локальной БД/Consul KV и рестор из бакета |
| Стандартный | Не пустая | Не пустое (`force: false`) | **FAIL** при новом бакете (конфликт) / **KEEP** если уже настроен этот же бакет |

---

## Примеры конфигурации

### 1. Один хост без wal-g
```yaml
cluster_host_ip: "192.168.1.10"
patroni_name: "{{ inventory_hostname }}"
cluster_manage_docker_network: true
consul_docker_command: "agent -server -advertise {{ cluster_host_ip }} -bootstrap-expect 1 -client 0.0.0.0"
```

### 2. Один хост с wal-g (запись в S3)
```yaml
cluster_host_ip: "192.168.1.10"
patroni_name: "{{ inventory_hostname }}"
cluster_manage_docker_network: true
consul_docker_command: "agent -server -advertise {{ cluster_host_ip }} -bootstrap-expect 1 -client 0.0.0.0"
patroni_image: jony321/patroni
patroni_image_version: "18.0-walg"

walg_s3_prefix: "s3://my-postgres-backups/cluster_1"
walg_aws_region: "eu-central-1"
walg_aws_access_key_id: "AKIA..."
walg_aws_secret_access_key: "SECRET..."
walg_apprise_target: "tgram://BOT_TOKEN/CHAT_ID"
```

### 3. Три хоста без wal-g
В `host_vars/node1.yml`:
```yaml
cluster_host_ip: "192.168.1.11"
cluster_peer1_ip: "192.168.1.12"
cluster_peer2_ip: "192.168.1.13"
patroni_name: "{{ inventory_hostname }}"
cluster_manage_docker_network: true
```
Для `node2` и `node3` задаются соответствующие их адресам `cluster_host_ip`, `cluster_peer1_ip`, `cluster_peer2_ip`

### 4. Три хоста с wal-g (HA-кластер + S3)
Дополнительно к сетевым переменным из примера 3 задаются параметры S3:
```yaml
cluster_host_ip: "192.168.1.11"
cluster_peer1_ip: "192.168.1.12"
cluster_peer2_ip: "192.168.1.13"
patroni_name: "{{ inventory_hostname }}"
cluster_manage_docker_network: true
patroni_image: jony321/patroni
patroni_image_version: "18.0-walg"

walg_s3_prefix: "s3://my-ha-postgres-backups/cluster_1"
walg_aws_region: "eu-central-1"
walg_aws_access_key_id: "AKIA..."
walg_aws_secret_access_key: "SECRET..."
```

### Пример запуска плейбука
```yaml
---
- name: Deploy PostgreSQL Patroni Cluster
  hosts: patroni
  become: yes

  roles:
    - sorrowless.patroni
```

Команды запуска:
```
# Стандартный запуск на все ноды
ansible-playbook -i inventory/hosts run-patroni.yml

# Запуск только precheck-проверок
ansible-playbook -i inventory/hosts run-patroni.yml --tags precheck

# Восстановление базы на отдельном хосте для просмотра (restore_only)
ansible-playbook -i inventory/hosts run-patroni.yml -l dev-db -e '{"walg_restore_only": true, "walg_force": true}'

# Принудительное восстановление кластера после сбоя (force restore)
ansible-playbook -i inventory/hosts run-patroni.yml -e '{"walg_force": true}'
```
