# Розгортання нової інфраструктури: порядок дій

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
- [ ] `bostud/deploys` → Settings → Actions → General → Access → **«Accessible from repositories owned by the user 'bostud'»**.

## 1. Infisical

Подробиці: [infisical.md](infisical.md).

### 1.1 Проєкти і секрети

app.infisical.com → New Project. Slug має збігатися з назвою в таблиці.

| Проєкт | Середовище | Шлях | Ключі |
|---|---|---|---|
| `vps-infra` | `prod` | `/deploy` | `VPS_SSH_HOST` (IP), `VPS_SSH_USER` (`deploy`), `VPS_SSH_KEY` (приватний ключ, [server-setup.md](server-setup.md) §1), `VPS_SSH_KNOWN_HOSTS` (`ssh-keyscan -t ed25519 <IP>`), `GHCR_READ_TOKEN` (classic PAT bostud, лише `read:packages`) |
| `vps-infra` | `prod` | `/traefik` | `ACME_EMAIL`, `DASHBOARD_HOST`, `DASHBOARD_AUTH` (`docker run --rm httpd:2-alpine htpasswd -nbB admin '<пароль>'`), тимчасово `HTTP_PORT=8000`, `HTTPS_PORT=8443` |
| `brands` | `staging`, `prod` | `/` | імпорт `~/brands-deploy-{stage,prod}/deploy/.env` + `COMPOSE_FILE`, `DATA_VOLUMES`, `DB_SERVICES` ([infisical.md](infisical.md) §4, `brands/deploy/DO-SETUP.md` §3) |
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

### 1.3 Machine identity `github-actions-teammochar` (eventhub)

Окрема identity, бо репозиторій організації TeamMochar не може викликати workflows приватного `bostud/deploys`.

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

- [ ] Видалити `HTTP_PORT`/`HTTPS_PORT` з `vps-infra:/traefik`.
- [ ] На сервері:
  ```bash
  sudo sed -i '/^HTTP_PORT=/d; /^HTTPS_PORT=/d' /opt/traefik/.env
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

Подробиці: `zapys/docs/deployment.md`.

- [ ] Заархівувати OpenSpec-зміну `manual-deploy`, потім `traefik-edge`.
- [ ] DNS домену, Infisical `zapys:prod` (§1.1), `sudo install -d -o deploy -g deploy /opt/apps/zapys`.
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
- **Секрет змінився:** змінити в Infisical і передеплоїти. Паролі баз міняються за процедурою з [infisical.md](infisical.md) §6.
