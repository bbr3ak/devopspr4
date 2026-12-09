#!/usr/bin/env bash
set +x
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."

: "${DB_POSTGRES_PASSWORD:?set DB_POSTGRES_PASSWORD}"
export MM_BIND_PORT="${MM_BIND_PORT:-8065}"
export MATTERMOST_SITE_URL="${MATTERMOST_SITE_URL:-http://localhost:$MM_BIND_PORT}"
MATTERMOST_POSTGRES_DSN="$(
    python3 - <<'PY'
import os

password = os.environ["DB_POSTGRES_PASSWORD"].replace("\\", "\\\\").replace("'", "\\'")
print(f"host=db-postgres port=5432 dbname=mattermost user=mmuser sslmode=disable password='{password}'")
PY
)"
export MATTERMOST_POSTGRES_DSN

state_dir="${MIGRATION_STATE_DIR:-$HOME/.mattermost-pr4}"
mkdir -p "$state_dir"
marker="$state_dir/.migration_completed"
run_dir="$(mktemp -d "$state_dir/run.XXXXXXXX")"

fail() {
    printf 'Ошибка: %s\nДиагностика: %s\n' "$1" "$run_dir" >&2
    exit 1
}

legacy() { docker compose -f legacy/docker-compose.yml "$@"; }
prod() { docker compose -f docker-compose.prod.yml "$@"; }

pg() {
    PGPASSWORD="$DB_POSTGRES_PASSWORD" prod exec -T -e PGPASSWORD db-postgres \
        psql -h 127.0.0.1 -U mmuser -d mattermost -X -v ON_ERROR_STOP=1 "$@"
}

mysql() {
    MYSQL_PWD="$DB_MYSQL_ROOT_PASSWORD" legacy exec -T -e MYSQL_PWD db-mysql \
        mysql --user=root --database=mattermost --default-character-set=utf8mb4 \
        --batch --skip-column-names --raw "$@"
}

write_marker() {
    local temporary
    temporary="$(mktemp "$state_dir/marker.XXXXXXXX")"
    printf '%s\n' "$cluster_id" > "$temporary"
    mv -f "$temporary" "$marker"
}

pgloader_config() {
    python3 - <<'PY'
import os
from urllib.parse import quote

mysql_password = quote(os.environ["DB_MYSQL_PASSWORD"], safe="")
pg_password = quote(os.environ["DB_POSTGRES_PASSWORD"], safe="")
print(f"""
LOAD DATABASE
     FROM mysql://mmuser:{mysql_password}@db-mysql/mattermost
     INTO postgresql://mmuser:{pg_password}@db-postgres/mattermost
 WITH include drop, create tables, create no indexes, no foreign keys
 CAST type tinyint when (<= precision 4) to boolean drop typemod using tinyint-to-boolean
 EXCLUDING TABLE NAMES MATCHING 'schema_migrations', 'db_migrations', 'db_lock',
     'Configurations', 'ConfigurationFiles', 'db_config_migrations';
""")
PY
}

verify_content() {
    pg -At < scripts/content.sql | LC_ALL=C sort > "$run_dir/postgres.content"
    cmp -s "$run_dir/mysql.content" "$run_dir/postgres.content" ||
        fail "Идентификаторы или содержимое данных MySQL и PostgreSQL различаются."
}

apply_schema() {
    printf 'Схема PostgreSQL для Mattermost %s\n' "$1"
    MM_IMAGE_TAG="$1" prod run --rm --no-deps --entrypoint /mattermost/bin/mattermost \
        mattermost db migrate > "$run_dir/schema-$1.log" 2>&1 ||
        fail "Не удалось обновить схему до версии $1."
}

prod up -d --wait --wait-timeout 180 db-postgres
cluster_id="$(pg -Atc 'SELECT system_identifier FROM pg_control_system()')"
state_table="$(pg -Atc "SELECT to_regclass('pr4_migration.state') IS NOT NULL")"
completed=false
if [[ "$state_table" == t && "$(pg -Atc 'SELECT completed FROM pr4_migration.state')" == t ]]; then
    completed=true
fi

if [[ -f "$marker" && ( "$completed" != true || "$(< "$marker")" != "$cluster_id" ) ]]; then
    fail "Флаг .migration_completed относится к другой базе PostgreSQL или её состояние изменилось."
fi

if [[ "$completed" == true ]]; then
    write_marker
    echo 'Миграция уже выполнена. Бэкап и pgloader пропущены.'
else
    : "${DB_MYSQL_ROOT_PASSWORD:?set DB_MYSQL_ROOT_PASSWORD}"
    : "${DB_MYSQL_PASSWORD:?set DB_MYSQL_PASSWORD}"
    [[ -n "$(legacy ps --status running -q db-mysql)" ]] ||
        fail "Исходный MySQL должен быть запущен."

    existing_app="$(prod ps --status running -q mattermost)"
    if [[ -n "$existing_app" && "$(docker inspect -f '{{.Config.Image}}' "$existing_app")" \
        != mattermost/mattermost-team-edition:9.5.14 ]]; then
        fail "Обнаружен работающий Mattermost на целевом стеке без отметки миграции."
    fi

    if [[ "$state_table" != t ]]; then
        [[ "$(pg -Atc "SELECT count(*) FROM pg_tables WHERE schemaname IN ('public', 'mattermost')")" == 0 ]] ||
            fail "Целевая база содержит данные, а состояние миграции отсутствует."
    fi

    echo 'Останавливаю Mattermost 9.5 перед резервным копированием.'
    legacy stop mattermost
    mysql < scripts/content.sql | LC_ALL=C sort > "$run_dir/mysql.content"
    for kind in user team channel post; do
        grep -q "^$kind|" "$run_dir/mysql.content" || fail "В исходной базе нет данных типа $kind."
    done
    backup="$run_dir/mattermost-mysql.sql.gz"
    echo 'Сохраняю резервную копию MySQL.'
    MYSQL_PWD="$DB_MYSQL_ROOT_PASSWORD" legacy exec -T -e MYSQL_PWD db-mysql \
        mysqldump --user=root --single-transaction --no-tablespaces --set-gtid-purged=OFF \
        --default-character-set=utf8mb4 mattermost | gzip > "$backup.part"
    gzip -t "$backup.part"
    mv "$backup.part" "$backup"

    if [[ "$state_table" != t ]]; then
        pg <<'SQL'
BEGIN;
CREATE SCHEMA pr4_migration;
CREATE TABLE pr4_migration.state (completed boolean NOT NULL);
INSERT INTO pr4_migration.state VALUES (false);
COMMIT;
SQL
    fi

    echo 'Загружаю строки MySQL во временную схему PostgreSQL с include drop.'
    if ! pgloader_config | docker run --rm -i --platform linux/amd64 --network mattermost-pr4_default \
        mattermost/mattermost-pgloader:latest sh -ec '
            umask 077
            load_file="$(mktemp)"
            cat > "$load_file"
            exec pgloader --on-error-stop "$load_file"
        ' > "$run_dir/pgloader.log" 2>&1; then
        fail 'pgloader завершился с ошибкой.'
    fi
    if grep -Eq '(^|[[:space:]])(ERROR|FATAL|KABOOM)([[:space:]:]|$)' "$run_dir/pgloader.log"; then
        fail 'В журнале pgloader есть ошибки переноса.'
    fi

    # public can be reset only while the database records an unfinished migration.
    pg -qc 'DROP SCHEMA public CASCADE; CREATE SCHEMA public AUTHORIZATION mmuser;' \
        > "$run_dir/reset.log" 2>&1
    apply_schema 9.5.14
    pg < scripts/copy-schema.sql > "$run_dir/copy.log" 2>&1 ||
        fail 'Не удалось заполнить штатную схему PostgreSQL.'
    verify_content

    apply_schema 12.0.1
    verify_content
    printf 'Перенесены пользователи, команды, каналы, участники, сообщения и записи о файлах (%s строк проверки).\n' \
        "$(wc -l < "$run_dir/postgres.content" | tr -d ' ')"

    # Persist the completed data load before exposing a writable application.
    pg -qc 'BEGIN; DROP SCHEMA mattermost CASCADE; UPDATE pr4_migration.state SET completed = true; COMMIT;' \
        > "$run_dir/finish.log" 2>&1
    write_marker
fi

echo 'Разворачиваю Mattermost Team Edition 12.0.1.'
MM_IMAGE_TAG=12.0.1 prod up -d --remove-orphans --wait --wait-timeout 180

for ((attempt = 0; attempt < 90; attempt++)); do
    base_url="http://127.0.0.1:$MM_BIND_PORT"
    if curl --noproxy '*' --fail --silent --max-time 5 "$base_url/api/v4/system/ping" > "$run_dir/ping.json" &&
        python3 -c 'import json, sys; sys.exit(json.load(sys.stdin).get("status") != "OK")' < "$run_dir/ping.json" &&
        [[ "$(curl --noproxy '*' --fail --silent --location --max-time 5 --output /dev/null \
            --write-out '%{http_code}' "$base_url/")" == 200 ]]; then
        echo 'HTTP 200: веб-интерфейс и /api/v4/system/ping. Mattermost 12.0.1 работает на PostgreSQL.'
        exit 0
    fi
    sleep 2
done

prod logs --no-color --tail=200 > "$run_dir/compose.log" 2>&1
fail 'Mattermost не прошёл HTTP-проверку.'
