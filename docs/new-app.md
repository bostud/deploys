# Швидкий деплой нового застосунку

Потрібен репозиторій із Dockerfile. Підключення займає близько 10 хвилин, без nginx-конфігів, certbot і вибору портів.

## 1. Згенерувати файли

```bash
~/projects/personal/deploys/scripts/new-app.sh myapp ~/projects/myapp --port 3000 --health /healthz
# з PostgreSQL, міграціями та бекапом перед релізом:
~/projects/personal/deploys/scripts/new-app.sh myapp ~/projects/myapp --port 3000 --postgres
```

Скрипт створює:
- `deploy/compose.yaml`: сервіс `web` з labels Traefik у мережі `proxy`. З `--postgres` додаються `postgres` із зовнішнім томом `myapp-postgres-data` і one-shot `migrate` (profile `migrate`).
- `deploy/pre-deploy.sh` (лише з `--postgres`): `backup-postgres` перед міграціями, на сервері зберігаються 3 останні дампи.
- `.github/workflows/deploy.yml`: ручний запуск з `main`, `build-push.yml@v1` → `deploy.yml@v1`.

Перевірити й підлаштувати:
- `command` сервісу `migrate` під свій інструмент міграцій;
- шлях `health-url`;
- для кількох сервісів (api + web на одному домені) див. zapys або newsboard: `PathPrefix(\`/api/\`)` для API, `Host(...)` для решти.

## 2. Налаштувати

1. **DNS:** A-запис домену → IP VPS.
2. **Infisical:** проєкт `myapp` (slug = ім'я застосунку), середовище `prod`:
   - `APP_DOMAIN=myapp.example.com`;
   - з `--postgres`: `POSTGRES_USER`, `POSTGRES_PASSWORD` (`openssl rand -hex 32`), `POSTGRES_DB`, `DATA_VOLUMES=myapp-postgres-data`, `DB_SERVICES=postgres`;
   - решта налаштувань застосунку;
   - Access Control → додати identity `github-actions` з роллю **Viewer**.
3. **Сервер:**
   ```bash
   sudo install -d -o deploy -g deploy /opt/apps/myapp
   ```
4. **GitHub:** нічого. Secrets і variables не потрібні.

## 3. Задеплоїти

Закомітити, запушити в `main`, потім Actions → **deploy** → Run workflow.

1. Образ збирається в `ghcr.io/bostud/myapp-web:<sha>`. Повторний запуск того ж коміту збірку пропускає.
2. `.env` рендериться з Infisical в `/opt/apps/myapp/.env`.
3. `deploy-app` створює томи, піднімає БД, робить бекап, запускає міграції та стартує реліз.
4. Traefik бачить контейнер з labels і за кілька секунд отримує сертифікат.
5. Workflow чекає, поки `https://$APP_DOMAIN<health>` поверне 200.

## Відкат

Перезапустити workflow на попередньому коміті або викликати `deploy.yml@v1` зі старим `image-tag` (див. `rollback.yml` у zapys). Відкат образу дані не змінює. Схема БД мусить лишатися сумісною з попереднім релізом (expand/contract).

## Відновлення з бекапу

```bash
cd /opt/apps/myapp && ls backups/            # 3 останні: myapp-<UTC>-<tag>.dump
dc() { docker compose --env-file .env --env-file .deploy.env "$@"; }
# спершу перевірити дамп у тимчасовому контейнері
docker run --rm -d --name restore-check -e POSTGRES_PASSWORD=x postgres:18-alpine && sleep 5
docker exec -i restore-check pg_restore -U postgres -d postgres --no-owner < backups/<файл>.dump
docker exec restore-check psql -U postgres -c '\dt *.*' | head; docker rm -f restore-check
# потім, якщо справді треба:
dc stop web
dc exec -T postgres sh -c 'pg_restore --clean --if-exists -U "$POSTGRES_USER" -d "$POSTGRES_DB"' < backups/<файл>.dump
dc start web
```

MongoDB (`backup-mongo`): `dc exec -T mongodb mongorestore --archive --gzip --drop < backups/<файл>.archive.gz`.

## Оновлення major-версії БД

Образи БД закріплені на major (`postgres:18-alpine`, `mongo:7`). Новий major не підхоплює старі файли даних, тому порядок такий:
1. Деплой із бекапом.
2. Новий том з новим ім'ям у `compose.yaml` і `DATA_VOLUMES`.
3. Деплой.
4. `pg_restore` / `mongorestore` з бекапу.
5. Старий том видалити лише після перевірки.
