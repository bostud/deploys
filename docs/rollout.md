# Розгортання нової інфраструктури: порядок дій

> **`v2`: секрети в Google Secret Manager.** Цей чекліст написано для `deploys@v1` з Infisical. `main` і тег `v2` читають секрети з Secret Manager ([secrets.md](secrets.md)): кроки про Infisical для застосунків на `v2` замінює [secrets.md](secrets.md), для zapys — `zapys/docs/first-deploy.md`. Застосунки на `v1` ідуть за цим документом.

Єдиний чекліст переходу з nginx + certbot на Traefik + Infisical для всіх застосунків VPS. Кроки виконуються по черзі. Подробиці кожного кроку є в документах за посиланнями.

| Що | Де |
|---|---|
| Спільна інфраструктура | `bostud/deploys` (`main`, тег `v1`) |
| brands | `bostud/brands`, гілка `feature/traefik-deploy` |
| zapys | `bostud/zapys`, гілка `feature/traefik-deploy` (від `feature/manual-deploy`) |
| newsboard | `bostud/newsboard`, гілка `feature/traefik-deploy` |
| eventhub | `TeamMochar/eventhub`, гілка `feature/traefik-deploy` |

## 0. Код на GitHub

- [ ] `deploys`: `git push origin main && git push -f origin v1`.
- [ ] Гілки `feature/traefik-deploy` у brands, zapys, newsboard, eventhub: push, PR. **Не мерджити** до кроків 1–4.
- [ ] **Зробити `bostud/deploys` публічним**: Settings → General → Danger Zone → Change visibility → Public.
  - Навіщо: zapys і newsboard публічні, а GitHub не дає публічним репозиторіям викликати workflows приватного. Їхній деплой упав би ще до старту з помилкою `workflow was not found`, і налаштування Access цього не обходить.
  - Чому це безпечно: у репозиторії й в історії немає секретів. Identity ID секретом не є, а все інше лежить в Infisical. Чужий workflow, який викличе `bostud/deploys/...@v1`, отримає від Infisical `403`, бо його `repository_owner_id` і subject не bostud (§1.2).
  - Access (Settings → Actions → General) лишити як є: для публічного репозиторію він не потрібен.
- [ ] Перевірка: `curl -s -o /dev/null -w '%{http_code}\n' https://api.github.com/repos/bostud/deploys` дає `200`. brands лишається приватним (`404`), і це не заважає: приватний репозиторій може викликати workflows публічного.

## 1. Infisical

Подробиці: [infisical.md на `v1`](https://github.com/bostud/deploys/blob/v1/docs/infisical.md).

### 1.1 Проєкти і секрети

app.infisical.com → New Project. Slug має збігатися з назвою в таблиці.

| Проєкт | Середовище | Шлях | Ключі |
|---|---|---|---|
| `vps-infra` | `prod` | `/deploy` | `VPS_SSH_HOST` (IP), `VPS_SSH_USER` (`deploy`), `VPS_SSH_KEY` (приватний ключ, [server-setup.md](server-setup.md) §1), `VPS_SSH_KNOWN_HOSTS` (`ssh-keyscan -t ed25519 <IP>`), `GHCR_READ_TOKEN` (classic PAT bostud, лише `read:packages`) |
| `vps-infra` | `prod` | `/traefik` | `ACME_EMAIL`, `DASHBOARD_HOST`, `DASHBOARD_AUTH` (`docker run --rm httpd:2-alpine htpasswd -nbB admin '<пароль>'`), тимчасово `HTTP_PORT=8000`, `HTTPS_PORT=8443` |
| `brands` | `staging`, `prod` | `/` | імпорт `~/brands-deploy-{stage,prod}/deploy/.env` + `COMPOSE_FILE`, `DATA_VOLUMES`, `DB_SERVICES` ([infisical.md на `v1`](https://github.com/bostud/deploys/blob/v1/docs/infisical.md) §4, `brands/deploy/DO-SETUP.md` §3) |
| `zapys` | `prod` | `/` | `APP_DOMAIN` + серверні ключі `zapys/.env.example` (`zapys/docs/deployment.md`) |
| `newsboard` | `prod` | `/` | `newsboard/deploy/.env.example` |
| `eventhub` | `prod` | `/` | `eventhub/deploy/.env.example`; поточні значення: `docker exec sporthub_site_app env \| grep -E 'TELEGRAM_API_TOKEN\|POSTGRES_'` |

### 1.2 Machine identity `github-actions` (репозиторії bostud)

Access Control → Machine Identities → **Create**, org role **No Access**. Authentication: видалити Universal Auth, додати **OIDC Auth**:

| Поле | Значення |
|---|---|
| OIDC Discovery URL | `https://token.actions.githubusercontent.com` |
| Issuer | `https://token.actions.githubusercontent.com` |
| CA Certificate | порожньо |
| Subject | `repo:{bostud,bostud@25035960}/*` |
| Audiences | `https://github.com/bostud` |
| Claims | `repository_owner_id` = `25035960`; `job_workflow_ref` = `bostud/deploys/.github/workflows/*` |
| Access Token TTL / Max TTL | `600` / `600` |

- **Subject** приймає і старий формат (`repo:bostud/brands:…`), і незмінний формат репозиторіїв, створених після 15.07.2026 (`repo:bostud@25035960/deploys@<id>:…`). `*` в Infisical збігається з будь-якими символами, включно з `/` і `:`.
- **`repository_owner_id`** прив'язує доступ до числового id акаунта, а не до імені.
- **`job_workflow_ref`**: секрети отримують лише workflows із `bostud/deploys`.

Додати identity з роллю **Viewer** у проєкти `vps-infra`, `brands`, `zapys`, `newsboard`.

Одна identity обслуговує всі репозиторії bostud. Окрема identity для кожного репозиторію не потрібна. Репозиторій отримує доступ до проєкту Infisical через `infisical-project` у своєму workflow.

#### 1.2.1 zapys: що саме перевіряє Infisical

> Історичний розділ: zapys перейшов на `deploys@v2` і Secret Manager. Актуальна схема й claims токена: `zapys/docs/first-deploy.md` §4.3–4.5.

Що відомо про репозиторій (`https://api.github.com/repos/bostud/zapys`):

| | |
|---|---|
| Видимість | **публічний**, тому `bostud/deploys` теж має бути публічним (крок 0) |
| Repository ID | `1487626443` |
| Створено | 07.12.2026, тобто після 15.07.2026, тому GitHub видає subject у **незмінному форматі** з id |

**Ланцюжок викликів.** Actions → **deploy-manual** → Run з `develop` або `main`:

1. `guard` дозволяє лише гілки `develop` і `main`.
2. `ci` запускає тести.
3. `publish` викликає `bostud/deploys/.../build-push.yml@v1`. Він збирає `zapys-api` і `zapys-web` у `ghcr.io/bostud` через `GITHUB_TOKEN`. **Infisical не потрібен**, бо `infisical-project` не задано.
4. `deploy` викликає `zapys/.github/workflows/deploy.yml`, а той — `bostud/deploys/.../deploy.yml@v1` з `environment: production`. Тільки цей job отримує OIDC-токен і двічі входить в Infisical:
   - `vps-infra` / `prod` / `/deploy`: SSH-доступ і `GHCR_READ_TOKEN`;
   - `zapys` / `prod` / `/`: `.env` застосунку, який стає `/opt/apps/zapys/.env`.

`rollback.yml` іде тим самим шляхом, починаючи з кроку 4.

**OIDC-токен job-а deploy і поля identity `github-actions`, з якими він звіряється:**

| Claim у токені | Значення для zapys | Поле identity | Збіг |
|---|---|---|---|
| `sub` | `repo:bostud@25035960/zapys@1487626443:environment:production` | Subject `repo:{bostud,bostud@25035960}/*` | гілка `bostud@25035960`, далі `*` |
| `aud` | `https://github.com/bostud` | Audiences | так |
| `repository_owner_id` | `25035960` | Claim `repository_owner_id` | так |
| `job_workflow_ref` | `bostud/deploys/.github/workflows/deploy.yml@refs/tags/v1` | Claim `job_workflow_ref` = `bostud/deploys/.github/workflows/*` | так |

- `sub` містить `environment:production`, а не гілку, бо job деплою прив'язаний до GitHub Environment.
- `job_workflow_ref` вказує на reusable workflow, що виконує job. Це `bostud/deploys`, а не `zapys/deploy.yml` і не `deploy-manual.yml`. Незмінний формат з id стосується лише `sub`. `job_workflow_ref` лишається з іменами.

**Налаштування в Infisical для zapys:**

- [ ] Проєкт `zapys` (slug саме `zapys`), середовище `prod`, шлях `/`. Ключі беремо з серверної частини `zapys/.env.example`:

  | Ключ | Значення |
  |---|---|
  | `APP_DOMAIN` | домен без схеми, `zapys.<домен>` |
  | `API_PUBLIC_URL` | `https://<APP_DOMAIN>`, без кінцевого `/` |
  | `POSTGRES_USER`, `POSTGRES_DB` | `zapys` |
  | `POSTGRES_PASSWORD`, `REDIS_PASSWORD` | `openssl rand -hex 32` (hex, бо значення потрапляють в URL підключення) |
  | `API_OIDC_ISSUER_URL` | `https://accounts.google.com` |
  | `API_OIDC_CLIENT_ID`, `API_OIDC_CLIENT_SECRET` | OAuth client із Google Cloud console (`zapys/docs/deployment.md`, «Вхід через Google») |
  | `API_LOG_LEVEL` | `info` |
  | необов'язкові | `API_SESSION_TTL` (типово `720h`), `BACKUP_KEEP` (типово `3`) |

  **Не** задавати:
  - `API_POSTGRES_URL` і `API_REDIS_URL`: їх збирає `zapys/deploy/compose.yaml` з паролів вище;
  - `WEB_ENVIRONMENT`: він уже `production` у compose;
  - `API_OIDC_BACKCHANNEL_URL`, `ZAPYS_NAME`, `PROXY_NETWORK`.
- [ ] `zapys` → Access Control → Machine Identities → **Add** → `github-actions`, **Viewer**.
- [ ] `vps-infra` → та сама identity, **Viewer**. Без неї перший вхід у `/deploy` поверне `403`.

**Налаштування в GitHub для zapys** (Settings):

- [ ] Environments → `production` → Deployment branches and tags → **Selected branches**: `develop`, `main`. Це той самий список, що перевіряє `guard`, але тепер його застосовує сам GitHub.
- [ ] Secrets and variables → Actions: нічого не додавати. Старі `VPS_SSH_*` і змінну `APP_DOMAIN` видалити після першого успішного деплою (крок 10).
- [ ] Actions → General → Workflow permissions можна лишити **Read**: workflows самі просять `packages: write` і `id-token: write`.
- Публічний репозиторій: workflows із PR із форків не отримують ні `id-token`, ні секретів, тому токен для Infisical вони не випустять.

**Перевірка:**

1. Actions → deploy-manual → Run з `develop`.
2. Крок «Server access (Infisical vps-infra:/deploy)» має бути зеленим.
3. Якщо він повертає `403`, порівняти `sub` з таблицею вище: справжній токен покаже [actions-oidc-debugger](https://github.com/github/actions-oidc-debugger).

newsboard налаштовується так само, з такими відмінностями:
- id `1492871429`;
- `sub` = `repo:bostud@25035960/newsboard@1492871429:environment:production`;
- проєкт Infisical `newsboard`;
- `build-push` **теж** входить в Infisical (`newsboard:prod`, заради `APP_DOMAIN` у build-arg). Його `sub` = `repo:bostud@25035960/newsboard@1492871429:ref:refs/heads/main`, а `job_workflow_ref` = `bostud/deploys/.github/workflows/build-push.yml@refs/tags/v1`. Обидва проходять ті самі правила.

### 1.3 Machine identity `github-actions-teammochar` (eventhub)

Окрема identity, бо `github-actions` пускає лише репозиторії bostud (`repository_owner_id`, `job_workflow_ref`). eventhub має власний workflow і в межах організації TeamMochar від `bostud/deploys` не залежить.

| Поле | Значення |
|---|---|
| OIDC Discovery URL, Issuer | `https://token.actions.githubusercontent.com` |
| Subject | `repo:{TeamMochar/eventhub,TeamMochar@152931729/eventhub@*}:environment:production` |
| Audiences | `https://github.com/TeamMochar` |
| Claims | `repository_owner_id` = `152931729` |
| Access Token TTL / Max TTL | `600` / `600` |

Додати з роллю **Viewer** у `eventhub` і `vps-infra` (за бажанням — кастомна роль лише на шлях `/deploy`).

### 1.4 Identity ID у workflows

Identity ID не є секретом: його видно на сторінці identity.

- [ ] `deploys` (ID `github-actions`):
  ```bash
  sed -i 's/^  INFISICAL_IDENTITY_ID: ""/  INFISICAL_IDENTITY_ID: "<id>"/' .github/workflows/{deploy,build-push,server}.yml
  git commit -am "Set the Infisical identity" && git tag -f v1 && git push origin main && git push -f origin v1
  ```
- [ ] eventhub (ID `github-actions-teammochar`): те саме поле в `.github/workflows/deploy.yml` гілки `feature/traefik-deploy`.

Логін повертає 403, якщо subject, audience чи claims не збігаються. Справжні значення токена покаже [github/actions-oidc-debugger](https://github.com/github/actions-oidc-debugger).

## 2. GitHub Environments

- [ ] `bostud/deploys`: `production` (його використовує `server.yml`).
- [ ] brands: `stage`, `production` (Required reviewers).
- [ ] zapys, newsboard, eventhub: `production`.
- [ ] eventhub: пакет `ghcr.io/teammochar/eventhub` після першої збірки → Package settings → доступ на читання для bostud (власника `GHCR_READ_TOKEN`).

## 3. Сервер

Подробиці: [server-setup.md](server-setup.md).

- [ ] Docker, користувач `deploy` у групі `docker`, `authorized_keys` з публічним ключем із §1.1.
- [ ] ufw: `allow 80,443/tcp`.
- [ ] `sudo bash bootstrap.sh deploy` створює `/opt/{traefik,deploys,apps}` і мережу `proxy`.

## 4. Traefik на тимчасових портах (nginx працює далі)

Подробиці: [migrate-from-nginx.md](migrate-from-nginx.md) §1–2.

- [ ] Бекапи: `nginx -T`, `/etc/letsencrypt`, `mongodump` brands, `pg_dumpall` eventhub, усе скопіювати на свою машину.
- [ ] DNS усіх доменів вказує на сервер (`dig +short …`).
- [ ] Actions → **server** у `deploys`. Перевірка: `curl -sk --resolve podiya.space:8443:127.0.0.1 https://podiya.space:8443/api/docs` = `200`.

## 5. brands на нову схему

Подробиці: [migrate-from-nginx.md](migrate-from-nginx.md) §3, `brands/deploy/DO-SETUP.md`.

- [ ] `sudo install -d -o deploy -g deploy /opt/apps/brands-stage /opt/apps/brands-prod`.
- [ ] Змерджити PR brands → «Deploy - Stage» запуститься сам. Перевірити, що `docker volume ls` показує ті самі `brands-*_mongo-data`.
- [ ] Release → «Deploy - Production» → approve. Кількість документів до і після має збігатися.
- [ ] `sudo systemctl disable --now brands-backup@prod.timer brands-backup@stage.timer`.

## 6. Перемикання 80/443 на Traefik (~1 хв простою)

Подробиці: [migrate-from-nginx.md](migrate-from-nginx.md) §4–5.

- [ ] Видалити `HTTP_PORT`, `HTTPS_PORT` і `TRUSTED_PROXY_IPS` з `vps-infra:/traefik`.
- [ ] На сервері:
  ```bash
  sudo sed -i '/^HTTP_PORT=/d; /^HTTPS_PORT=/d; /^TRUSTED_PROXY_IPS=/d' /opt/traefik/.env
  sudo systemctl stop nginx
  cd /opt/traefik && docker compose up -d --wait
  ```
- [ ] Сертифікати Let's Encrypt на всіх доменах, `www` → основний домен, HTTP → HTTPS, Telegram `getWebhookInfo` без помилок.
- [ ] **Відкат:** `docker compose -f /opt/traefik/compose.yaml stop traefik && sudo systemctl start nginx`.

## 7. eventhub на власні labels і закриті порти баз

Подробиці: `eventhub/docs/deployment.md`, розділ «Перехід зі старого розгортання».

- [ ] Звірити `~/projects/sporthub` з репозиторієм (`git status`, `configs/prod.ini`). Там працює інша копія конфігу, ніж у репозиторії.
- [ ] `pg_dump` і лічильники таблиць до переходу.
- [ ] Перенести дані Redis і RabbitMQ в `eventhub-redis-data` / `eventhub-rabbitmq-data` (`docker cp`).
- [ ] `docker-compose -f docker-compose.prod.yaml down` у `~/projects/sporthub`. **Без `-v`.**
- [ ] `sudo install -d -o deploy -g deploy /opt/apps/eventhub`, змерджити PR, опублікувати Release.
- [ ] Перевірка: лічильники таблиць збігаються, `https://podiya.space/api/docs` = `200`, webhook бота без помилок.
- [ ] Видалити `server/traefik/dynamic/eventhub.yml` з `deploys` (запуститься `server`).

## 8. zapys

Подробиці: `zapys/docs/first-deploy.md` (покроково: Google Cloud, Secret Manager, VPS, deploys `v2`) і `zapys/docs/deployment.md`. zapys іде на `deploys@v2`.

zapys можна розгорнути й раніше, до кроків 5–6. Поки 80/443 тримає nginx, він пересилає домен zapys на Traefik через тимчасовий міст (`first-deploy.md` §4). Міст прибирається на кроці 6.

- [ ] Заархівувати OpenSpec-зміну `manual-deploy`, потім `traefik-edge`.
- [ ] DNS домену, секрет `zapys-env` і IAM (`first-deploy.md` §4), `sudo install -d -o deploy -g deploy /opt/apps/zapys`.
- [ ] Змерджити в `develop`/`main` → Actions → **deploy-manual**.

## 9. newsboard

Подробиці: `newsboard/docs/deployment.md`.

- [ ] DNS домену, Infisical `newsboard:prod`, `sudo install -d -o deploy -g deploy /opt/apps/newsboard`.
- [ ] Змерджити в `main` → Actions → **deploy**.

## 10. Прибирання (через 1–2 тижні)

Подробиці: [migrate-from-nginx.md](migrate-from-nginx.md) §6.

- [ ] `sudo systemctl disable --now nginx certbot.timer`, `apt purge nginx certbot python3-certbot-nginx`, `ufw delete allow 'Nginx Full'`.
- [ ] Видалити `~deploy/brands-deploy-*`, `/var/backups/brands`, `/etc/systemd/system/brands-backup@.*`, `~/projects/sporthub`.
- [ ] Видалити старі GitHub secrets:
  - brands: `PROD_SSH_*`, `STAGE_SSH_*`;
  - zapys: `VPS_SSH_*`, змінна `APP_DOMAIN`;
  - eventhub: `SSH_HOST_*`, `TELEGRAM_API_TOKEN`, `POSTGRES_*`, `DOCKER_*`.

## Що лишається так після переходу

- **Бекапи:** лише перед кожним релізом, 3 останні на застосунок у `/opt/apps/<app>/backups`.
- **Новий застосунок:** [new-app.md](new-app.md).
- **Секрет змінився:** змінити в Infisical і передеплоїти. Паролі баз міняються за процедурою з [infisical.md на `v1`](https://github.com/bostud/deploys/blob/v1/docs/infisical.md) §6.
