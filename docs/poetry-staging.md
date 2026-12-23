# poetry-site: staging (levgorev.miveralta.ru)

Runbook для выполнения на VPS, в каталоге `/home/deploy/web-folders`. Порядок шагов важен.
Production (`poetry-backend`, www.levgorev.ru) этими шагами не изменяется.

## 1. DNS

A-запись `levgorev.miveralta.ru` -> IP VPS.
Проверка: `dig +short levgorev.miveralta.ru` печатает IP VPS.

## 2. Переменные в `.env`

Добавить (значения БД, пароля, `SECRET_KEY` и admin-пароля отличны от production):

```
POETRY_STAGING_PRIMARY_DOMAIN=levgorev.miveralta.ru
POETRY_STAGING_SERVER_NAMES=levgorev.miveralta.ru
POETRY_STAGING_POSTGRES_DB=poetry_staging
POETRY_STAGING_POSTGRES_USER=poetry_staging_user
POETRY_STAGING_POSTGRES_PASSWORD=<новый секрет>
POETRY_STAGING_SECRET_KEY=<новый секрет>
POETRY_STAGING_ADMIN_USERNAME=admin
POETRY_STAGING_ADMIN_PASSWORD=<новый секрет>
POETRY_STAGING_POET_NAME=<как в production>
```

`POETRY_STAGING_TAG` задаётся CI из poetry-site (по умолчанию `latest`).
Проверка: `docker compose config >/dev/null` завершается без ошибок.

## 2a. Чекаут фронтенда для staging (до деплоя web-folders)

nginx отдаёт фронтенд из каталогов рядом с `web-folders`: production из `/home/deploy/poetry-site`,
staging из `/home/deploy/poetry-site-staging`. CI poetry-site обновляет их сам (`git fetch` и
`git reset --hard <sha>`): production при push в `main`, staging при каждом PR.

Staging-чекаут нужно создать один раз, **до** деплоя `web-folders` (иначе Docker создаст пустой каталог от root,
и `git clone` в него не пройдёт):

```
cd /home/deploy && git clone https://github.com/mordanov/poetry-site.git poetry-site-staging
```

Ожидание: `/home/deploy/poetry-site-staging/frontend/templates/index.html` существует.
Production-чекаут `/home/deploy/poetry-site` уже есть. Локальные правки в обоих каталогах будут затёрты при деплое.

## 3. Сертификат

```
./issue-certificates.sh
```

Скрипт обходит все сайты из `sites.yaml` (включая `poetry-staging`) через certbot webroot;
уже выданные сертификаты не перевыпускаются (`--keep-until-expiring`).
Ожидание: `Issuing certificate for poetry-staging: levgorev.miveralta.ru`, затем `Done.`
Ошибка certbot выводится как `WARNING ... continuing` и не прерывает скрипт, смотрите вывод.

## 4. Роль, БД и nginx

```
./deploy-one-db.sh
```

Создаёт роль и БД `poetry_staging` (идемпотентно), поднимает стек, рендерит nginx и проверяет health
каждого сайта. Выполнить ДО клонирования (шаг 5). Скрипт делает `compose up -d` для всех сервисов
стека, как и обычный деплой.
Ожидание: `Ensuring poetry-staging role/database exist...`, `poetry-staging health check passed`.
Staging-backend на этом этапе стартует с пустой БД и может создать схему; клон на шаге 5 это учитывает
(см. риски).

## 5. Клонирование production -> staging (один раз)

```
./scripts/clone-poetry-staging.sh
```

- Требует существующую БД staging (шаг 4), иначе завершается с ошибкой.
- Идемпотентен: если в таблице `poems` staging-БД уже есть строки, печатает `already populated, skipping`. Пустые таблицы, которые бэкенд создаёт при первом старте (шаг 4), не считаются данными: схема `public` пересоздаётся и заполняется копией production.
- Останавливает `poetry-staging-backend` на время копирования, затем запускает снова.
- Делает `pg_dump` production (только чтение), восстанавливает в одной транзакции и копирует
  том uploads.

Ожидание: `Staging clone complete`.

## 6. Проверка через PR

Открыть тестовый PR в poetry-site. CI соберёт образ `sha-<sha>`, выставит `POETRY_STAGING_TAG` и
перезапустит `poetry-staging-backend`.
Проверка: `curl -fsS https://levgorev.miveralta.ru/api/health` возвращает 200; данные (стихи,
комментарии) совпадают с production.

## 7. Откат и безопасность

```
sed -i 's/^POETRY_STAGING_TAG=.*/POETRY_STAGING_TAG=latest/' .env
docker compose up -d --no-deps poetry-staging-backend
```

- Никогда не выполнять `docker compose down -v`.
- Всегда `--no-deps` и имя сервиса: `poetry-backend` и остальные сайты не затрагиваются.

## Риски

- Staging содержит копию данных production, включая комментарии. Доступ к нему ограничивайте как к production.
- Временный дамп production лежит в `/tmp` на VPS (`mktemp`) только пока работает скрипт и
  удаляется при выходе (`trap`). При аварийном убийстве процесса проверьте `/tmp` и удалите файл.
- Не проверенные на реальном VPS допущения скрипта клонирования:
  - роль `RECIPES_POSTGRES_USER` — суперпользователь (нужно для `SET ROLE` на роль staging);
  - в дампе нет `CREATE EXTENSION` (иначе восстановление под `SET ROLE` может упасть);
  - имена томов определяются разбором `docker compose config` (awk); при пустом результате скрипт
    завершится с `Could not resolve uploads volume names`.
- При сбое восстановления транзакция откатывается (`-1`), БД остаётся пустой, backend остановлен:
  прочитайте ошибку psql, исправьте причину, запустите скрипт снова; при необходимости
  `docker compose up -d --no-deps poetry-staging-backend`.
