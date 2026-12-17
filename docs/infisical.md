# Infisical: секрети деплою і `.env` застосунків

Infisical Cloud зберігає:
- доступ до сервера (SSH, ghcr) і налаштування Traefik у проєкті `vps-infra`;
- `.env` кожного застосунку в його власному проєкті.

GitHub Actions автентифікується через **OIDC**: GitHub видає workflow короткоживучий токен, Infisical перевіряє його підпис і claims. Секрети лишаються лише в Infisical, у репозиторіях застосунків немає ні secrets, ні variables.

`.env` на сервері вручну більше не редагується. Кожен деплой рендерить його з Infisical, попередній зберігається як `.env.prev`. Історію змін і point-in-time recovery дає Infisical.

## 1. Організація і проєкти

app.infisical.com (або eu.infisical.com; тоді змінити `INFISICAL_DOMAIN` у workflows) → New Project. Slug проєкту має збігатися з `infisical-project` у workflow.

| Проєкт (slug) | Середовища | Шлях | Секрети |
|---|---|---|---|
| `vps-infra` | `prod` | `/deploy` | `VPS_SSH_HOST`, `VPS_SSH_USER`, `VPS_SSH_KEY`, `VPS_SSH_KNOWN_HOSTS`, `GHCR_READ_TOKEN` |
| `vps-infra` | `prod` | `/traefik` | `ACME_EMAIL`, `DASHBOARD_HOST`, `DASHBOARD_AUTH`, тимчасово `HTTP_PORT`, `HTTPS_PORT` |
| `brands` | `staging`, `prod` | `/` | ключі `deploy/.env` + `COMPOSE_FILE`, `DATA_VOLUMES`, `DB_SERVICES` (див. `brands/deploy/DO-SETUP.md`) |
| `zapys` | `prod` | `/` | серверні ключі з `zapys/.env.example` + `APP_DOMAIN` |
| `newsboard` | `prod` | `/` | ключі з `newsboard/deploy/.env.example` |
| `eventhub` | `prod` | `/` | ключі з `eventhub/deploy/.env.example` (див. `eventhub/docs/deployment.md`) |

Середовища за замовчуванням (`dev`, `staging`, `prod`) можна лишити: використовуються лише `staging` і `prod`.

## 2. Machine identities з OIDC

Organization → **Access Control → Machine Identities → Create**. Org role: **No Access**: доступ надається лише на рівні проєктів. Далі **Authentication**: видалити Universal Auth, додати **OIDC Auth**.

### `github-actions` (репозиторії bostud: brands, zapys, newsboard, deploys)

| Поле | Значення |
|---|---|
| OIDC Discovery URL | `https://token.actions.githubusercontent.com` |
| Issuer | `https://token.actions.githubusercontent.com` |
| CA Certificate | порожньо |
| Subject | `repo:{bostud,bostud@25035960}/*` |
| Audiences | `https://github.com/bostud` |
| Claims | `repository_owner_id` = `25035960`; `job_workflow_ref` = `bostud/deploys/.github/workflows/*` |
| Access Token TTL / Max TTL | `600` / `600` (деплою вистачає 10 хв, токен не живе довше) |
| Max Number of Uses | `0` |

Що перевіряє кожне поле:
- **Subject** приймає обидва формати GitHub. Старі репозиторії мають `repo:bostud/brands:…`. Репозиторії, створені після 15.07.2026, мають незмінний формат `repo:bostud@25035960/deploys@<repo id>:…`, а `bostud/deploys` буде саме таким. В Infisical `*` збігається з будь-якими символами, включно з `/` і `:`.
- **`repository_owner_id`** — числовий id акаунта bostud. На відміну від імені, його не можна перехопити, перейменувавши чи перестворивши акаунт.
- **`job_workflow_ref`** пропускає лише workflows із `bostud/deploys` (reusable `deploy.yml` і `build-push.yml`, а також `server.yml`). Workflow, дописаний будь-де ще, отримає `403`, навіть у репозиторії bostud.
- `25035960` — `id` з `https://api.github.com/users/bostud`.

Проєкти: `vps-infra`, `brands`, `zapys`, `newsboard` → Access Control → Machine Identities → **Add** → `github-actions`, роль **Viewer**.

Розбір на прикладі zapys, з claims токена, ключами проєкту і налаштуваннями GitHub, наведено в [rollout.md](rollout.md) §1.2.1.

### `github-actions-teammochar` (TeamMochar/eventhub)

eventhub належить організації TeamMochar. Workflows приватного `bostud/deploys` вона викликати не може, тож має власний workflow (`eventhub/.github/workflows/deploy.yml`) і окрему identity:

| Поле | Значення |
|---|---|
| OIDC Discovery URL, Issuer | `https://token.actions.githubusercontent.com` |
| Subject | `repo:{TeamMochar/eventhub,TeamMochar@152931729/eventhub@*}:environment:production` |
| Audiences | `https://github.com/TeamMochar` |
| Claims | `repository_owner_id` = `152931729` |
| Access Token TTL / Max TTL | `600` / `600` |

- Subject вимагає `environment:production`, тож токен дає лише job деплою.
- Проєкти: `eventhub` (Viewer), `vps-infra` (Viewer; або кастомна роль із читанням лише шляху `/deploy`).

### Identity ID у workflows

**Identity ID** не є секретом (сторінка identity → ID).
- `github-actions` → `INFISICAL_IDENTITY_ID` у `.github/workflows/{deploy,build-push,server}.yml` цього репозиторію:
  ```bash
  sed -i 's/^  INFISICAL_IDENTITY_ID: ""/  INFISICAL_IDENTITY_ID: "<id>"/' .github/workflows/{deploy,build-push,server}.yml
  git commit -am "Set the Infisical identity" && git tag -f v1 && git push origin main && git push -f origin v1
  ```
- `github-actions-teammochar` → `INFISICAL_IDENTITY_ID` у `eventhub/.github/workflows/deploy.yml`.

### Якщо логін повертає 403

Infisical відповідає 403, коли subject, audience чи claims не збігаються. Справжні значення токена можна подивитися через [github/actions-oidc-debugger](https://github.com/github/actions-oidc-debugger) або командою:
```bash
gh api repos/<owner>/<repo>/actions/oidc/customization/sub   # sub_claim_prefix для Subject
```

## 3. `vps-infra`

`/deploy`:

| Ключ | Значення |
|---|---|
| `VPS_SSH_HOST` | IP сервера |
| `VPS_SSH_USER` | `deploy` |
| `VPS_SSH_KEY` | вміст `~/.ssh/vps-deploy` (приватний ключ, багаторядковий) |
| `VPS_SSH_KNOWN_HOSTS` | вивід `ssh-keyscan -t ed25519 <IP>`, перевірений з консоллю DigitalOcean (`ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub`) |
| `GHCR_READ_TOKEN` | classic PAT bostud лише з `read:packages` (fine-grained ghcr не приймає). Потрібен, бо образи приватних репозиторіїв приватні. Читає й `ghcr.io/teammochar/eventhub`, якщо bostud має доступ до пакета. |

`/traefik`:

| Ключ | Значення |
|---|---|
| `ACME_EMAIL` | email акаунта Let's Encrypt |
| `DASHBOARD_HOST` | наприклад `traefik.brand-feed.com.ua` (+ A-запис) |
| `DASHBOARD_AUTH` | `docker run --rm httpd:2-alpine htpasswd -nbB admin '<пароль>'` |
| `HTTP_PORT`, `HTTPS_PORT` | `8000`, `8443`, **лише** до cutover ([migrate-from-nginx.md](migrate-from-nginx.md)) |

## 4. Перенесення наявних `.env` (brands)

```bash
ssh deploy@<vps> 'cat ~/brands-deploy-prod/deploy/.env' > /tmp/brands-prod.env
```

Infisical → `brands` → `prod` → **Add secret → Import from .env** (drag-and-drop файлу). Потім додати:

```
COMPOSE_FILE=docker-compose.yml:docker-compose.prod.yml
DATA_VOLUMES=brands-prod_mongo-data
DB_SERVICES=mongodb
```

`APP_PORT` лишається, поки nginx ще проксіює на loopback-порти. Так само для `staging`: файл `~/brands-deploy-stage/deploy/.env`, `docker-compose.stage.yml`, `brands-stage_mongo-data`. Після імпорту виконати `rm /tmp/brands-*.env`.

## 5. Формат і обмеження

- Workflow записує секрети як `KEY='value'`. У одинарних лапках compose не підставляє змінні, тож `$` у значеннях (bcrypt-хеші, паролі) лишається як є. Екранувати `$$` **не треба**.
- Значення не може містити одинарну лапку `'`.
- Багаторядкові значення допустимі лише для `VPS_SSH_KEY` (передається через env, а не файл).
- Значення не з'являються в логах: секрети з `/deploy` маскуються, `.env` застосунку не виводиться.

## 6. Ротація

| Що | Порядок |
|---|---|
| Секрет застосунку (API key, SMTP, OAuth) | змінити в Infisical → деплой |
| `VPS_SSH_KEY` | новий ключ → додати `.pub` в `authorized_keys` → змінити в Infisical → перевірити деплой → прибрати старий `.pub` |
| `GHCR_READ_TOKEN` | новий PAT → Infisical → наступний деплой виконає `docker login` |
| **Пароль БД** (`POSTGRES_PASSWORD`, `REDIS_PASSWORD`) | Зміна в Infisical **не** змінює пароль у вже ініціалізованій базі. Порядок: 1) `ALTER USER <user> WITH PASSWORD '<новий>'` у контейнері БД (для Redis `CONFIG SET requirepass`); 2) нове значення в Infisical; 3) деплой. Інакше застосунок не підключиться. |
| `SESSION_SECRET`, `AUTH_TOKEN_SECRET` (brands) | змінити → деплой. Усі користувачі вийдуть, API-токени стануть недійсними. |

## 7. Ручний деплой без GitHub

[Infisical CLI](https://infisical.com/docs/cli/overview) з особистим логіном (`infisical login`):

```bash
infisical export --projectId <id> --env prod --format dotenv > /tmp/app.env
scp /tmp/app.env deploy@<vps>:/opt/apps/<app>/.env && rm /tmp/app.env
ssh deploy@<vps> '/opt/deploys/bin/deploy-app <app> ghcr.io/bostud <tag>'
```
