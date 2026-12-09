# Практика №4. Миграция Mattermost

Исходный стек использует Mattermost Team Edition 9.5.14 и MySQL 8.0. Целевой стек использует Mattermost Team Edition 12.0.1 и PostgreSQL 15. Оба Compose-файла используют проект `mattermost-pr4`, сеть `mattermost-pr4_default` и том `mattermost-pr4_mattermost_data`. Порт Mattermost доступен локально на `127.0.0.1:8065`. Порты баз данных не публикуются.

## Проверка с чистого Docker-окружения

Нужны Docker с Compose v2 или новее, Bash, Python 3 и curl. На Apple Silicon для образов Mattermost и pgloader нужна поддержка `linux/amd64` в Docker.

1. Создайте `.env` по шаблону `.env.example`. Для учебного запуска можно сгенерировать пароли следующей командой. Она создаёт файл только при его отсутствии.

   ```bash
   if [ ! -e .env ]; then
     (
       umask 077
       for key in DB_MYSQL_ROOT_PASSWORD DB_MYSQL_PASSWORD DB_POSTGRES_PASSWORD; do
         printf '%s=%s\n' "$key" "$(openssl rand -hex 24)"
       done
     ) > .env
   fi
   ```

2. Запустите legacy-стек и подготовьте демонстрационные данные. Скрипт создаёт первого администратора, команду, приватный канал, четыре сообщения, аватар и вложение. Он сохраняет данные для входа в локальный файл `.local/demo.json` с правами `0600`. Для ручной подготовки можно создать свои данные в веб-интерфейсе.

   ```bash
   docker compose --env-file .env -f legacy/docker-compose.yml up -d --wait
   curl --retry 30 --retry-connrefused --retry-delay 2 -fsS \
     http://127.0.0.1:8065/api/v4/system/ping
   python3 scripts/demo.py seed
   python3 scripts/demo.py verify --version 9.5.14
   ```

3. Дважды запустите тот же скрипт, который вызывает GitHub Actions. Команда `. ./.env` рассчитана на сгенерированный выше файл с шестнадцатеричными паролями.

   ```bash
   (set -a; . ./.env; set +a; bash scripts/migrate.sh)
   python3 scripts/demo.py verify
   (set -a; . ./.env; set +a; bash scripts/migrate.sh)
   python3 scripts/demo.py verify
   docker compose --env-file .env -f docker-compose.prod.yml ps
   ```

   Первый прогон создаёт сжатый бэкап, переносит данные и проверяет их содержимое. Второй выводит `Миграция уже выполнена. Бэкап и pgloader пропущены.`. Для показа результата войдите на [localhost:8065](http://127.0.0.1:8065) и откройте приватный канал **Migration Check**.

## GitHub Actions

Для прогона через GitHub подготовьте legacy-стек и тестовые данные **на том же Docker-демоне**, к которому обращается раннер. Зарегистрируйте в репозитории self-hosted runner с меткой `mattermost-pr4`. В **Settings → Secrets and variables → Actions** задайте `DB_MYSQL_ROOT_PASSWORD`, `DB_MYSQL_PASSWORD` и `DB_POSTGRES_PASSWORD` с теми же значениями, что использовались локально. Отправьте ветку `migration`; затем повторите успешный запуск из вкладки **Actions** через **Re-run all jobs**. Workflow также объявляет ручной запуск `workflow_dispatch` для репозитория, где workflow доступен в ветке по умолчанию.

## Как выполняется перенос

- Скрипт останавливает запись в старый Mattermost перед `mysqldump`. Официальный образ `mattermost/mattermost-pgloader:latest` загружает таблицы в промежуточную схему PostgreSQL с `include drop`, поэтому новый прогон заменяет частично загруженные таблицы.
- Mattermost 9.5.14 создаёт штатную схему PostgreSQL. Скрипт копирует в неё строки, затем применяет миграции схемы Mattermost 12.0.1. Идентификаторы и контрольные суммы пользователей, команд, каналов, участников, сообщений и файлов сравниваются до и после обновления. Плагины выключены в обоих учебных стеках.
- Завершение переноса фиксируется в самой целевой базе и в `~/.mattermost-pr4/.migration_completed`. База позволяет восстановить флаг, если запуск прервался после записи в PostgreSQL. После фиксации данных Compose запускает Mattermost 12.0.1 с `--remove-orphans`, удаляет старый контейнер MySQL и сохраняет том MySQL. При сбое развёртывания повторяется запуск приложения и HTTP-проверки.
- Бэкап и закрытые диагностические файлы лежат в `~/.mattermost-pr4/run.*`. Локально можно задать другой каталог через `MIGRATION_STATE_DIR`. Бэкап содержит данные пользователей и остаётся на машине с Docker, в лог GitHub Actions выводятся только этапы и результаты проверок.

Документация Mattermost по [миграции PostgreSQL](https://docs.mattermost.com/administration-guide/manage/admin/postgres-migration-assist-tool) и [обновлению сервера](https://docs.mattermost.com/administration-guide/upgrade/upgrading-mattermost-server).
