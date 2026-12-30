# Секрети деплою: Google Secret Manager (`v2`)

Workflows `v2` (`deploy.yml`, `build-push.yml`, `server.yml`) читають секрети з **Google Secret Manager** одного Google Cloud project. GitHub Actions автентифікується без ключів: OIDC-токен job-а обмінюється на федеративний токен Google через **Workload Identity Federation** (пул `github`, provider `github-actions`). У репозиторіях застосунків немає ні secrets, ні variables.

`.env` на сервері вручну не редагується. Кожен деплой бере останню версію секрету застосунку, попередній `.env` зберігається як `.env.prev`.

Покрокове налаштування з нуля (project, OAuth, WIF, секрети, IAM) на прикладі zapys: [`zapys/docs/first-deploy.md`](https://github.com/bostud/zapys/blob/main/docs/first-deploy.md) §4–5.

## 1. Секрети

Secret Manager не має папок: кожен секрет окремий, групи позначено мітками.

| Секрет | Мітка | Хто читає | Значення |
|---|---|---|---|
| `vps-ssh-host` | `scope=vps-infra` | `deploy`, `server` | IP сервера |
| `vps-ssh-user` | `scope=vps-infra` | `deploy`, `server` | `deploy` |
| `vps-ssh-key` | `scope=vps-infra` | `deploy`, `server` | приватний ключ CI разом із рядками `-----BEGIN/END-----` |
| `vps-ssh-known-hosts` | `scope=vps-infra` | `deploy`, `server` | `ssh-keyscan -t ed25519 <IP>`, звірений з консоллю провайдера (`ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub`) |
| `ghcr-read-token` | `scope=vps-infra` | `deploy`, `server` | classic PAT лише з `read:packages` (fine-grained ghcr не приймає) |
| `traefik-env` | `scope=vps-infra` | `server` | `.env` Traefik: `ACME_EMAIL`, `DASHBOARD_AUTH` (обов'язкові), `DASHBOARD_HOST`, тимчасово `HTTP_PORT`, `HTTPS_PORT`, `TRUSTED_PROXY_IPS` |
| `<app>-env` | `app=<app>` | `deploy` (input `env-secret`), `build-push` (якщо заданий) | `.env` застосунку |

**Усі п'ять секретів доступу до сервера обов'язкові.** Secret Manager відповідає однаково (`PERMISSION_DENIED … or it may not exist`) і на відсутній, і на заборонений секрет, тож workflow не вгадує: він називає всі непрочитані секрети й зупиняється до першого SSH. Довіри до ключа сервера з `ssh-keyscan` у `v2` немає.

## 2. Формат `.env`-секретів

- Один `KEY='value'` на рядок, без `export`. Workflow читає файл як shell (підстановка `${VAR}` у `health-url` і `build-args`) і перевіряє синтаксис `bash -n`; помилка називає секрет, але не показує вміст.
- У одинарних лапках compose не підставляє змінні, тож `$` у значеннях (bcrypt-хеші, паролі) лишається як є. Екранувати `$$` не треба.
- Значення не може містити одинарну лапку `'`.
- Паролі, що потрапляють в URL підключення, генерувати hex: `openssl rand -hex 32`.

Створення без сліду в історії shell:
```bash
umask 077; f=$(mktemp); "${EDITOR:-vi}" "$f"
gcloud secrets create <app>-env --data-file="$f" --labels=app=<app> && shred -u "$f"
```

## 3. Workload Identity Federation і доступ

Provider пускає лише токени workflows із цього репозиторію (`attribute-condition`):
```
assertion.repository_owner_id == '25035960' && assertion.job_workflow_ref.startsWith('bostud/deploys/.github/workflows/')
```
Тобто токен обмінює тільки код `bostud/deploys`, навіть якщо в репозиторії застосунку з'явиться інший workflow; чужий власник отримує відмову ще в Google STS.

Роль `roles/secretmanager.secretAccessor` видається **на кожен секрет окремо**:

| Секрет | Member |
|---|---|
| `vps-ssh-*`, `ghcr-read-token` | `principalSet://iam.googleapis.com/projects/<PROJECT_NUMBER>/locations/global/workloadIdentityPools/github/*` |
| `traefik-env` | `principalSet://…/workloadIdentityPools/github/attribute.repository/bostud/deploys` |
| `<app>-env` | `principal://…/workloadIdentityPools/github/subject/repo:bostud@25035960/<app>@<repo id>:environment:production` |

Subject містить environment, тож `.env` застосунку читає лише job в environment `production` (input `environment` у `deploy.yml`) цього репозиторію. Інші застосунки на тому ж пулі його не бачать. Репозиторії, створені до 15.07.2026, мають subject старого формату `repo:bostud/<app>:environment:production`.

### Значення у workflows

`GCP_WORKLOAD_IDENTITY_PROVIDER` і `GCP_PROJECT_ID` у `env:` трьох workflows. Вони не секретні: без токена з потрібними claims нічого не дають. Порожні значення зупиняють workflow першим кроком.
```bash
PROVIDER='projects/<PROJECT_NUMBER>/locations/global/workloadIdentityPools/github/providers/github-actions'
sed -i -e "s|^  GCP_WORKLOAD_IDENTITY_PROVIDER: \"\"|  GCP_WORKLOAD_IDENTITY_PROVIDER: \"$PROVIDER\"|" \
       -e 's|^  GCP_PROJECT_ID: ""|  GCP_PROJECT_ID: "<PROJECT_ID>"|' \
  .github/workflows/{deploy,build-push,server}.yml
```

### Якщо читання падає

Крок «Server access» або «App settings» показує повідомлення `gcloud` і назви непрочитаних секретів. Причини, від найчастішої:
1. немає IAM-прив'язки на цей секрет або `sub` токена не збігається з member (інший environment, старий/новий формат subject);
2. секрету немає або остання версія порожня/знищена;
3. крок «Google Cloud» упав: неправильний provider, project або в job-а немає `id-token: write`.

Справжні claims токена: [github/actions-oidc-debugger](https://github.com/github/actions-oidc-debugger).

## 4. Зміна значень і ротація

Будь-яка зміна — нова версія секрету; деплой бере `latest`:
```bash
umask 077; f=$(mktemp)
gcloud secrets versions access latest --secret=<name> > "$f" && "${EDITOR:-vi}" "$f"
gcloud secrets versions add <name> --data-file="$f" && shred -u "$f"
```
Старі версії після успішного деплою варто знищувати (`gcloud secrets versions destroy <N> --secret=<name>`), лишаючи попередню для відкату: оплата йде за активні версії.

| Що | Порядок |
|---|---|
| Секрет застосунку (API key, SMTP, OAuth) | нова версія `<app>-env` → деплой |
| `vps-ssh-key` | новий ключ → `.pub` в `authorized_keys` → нова версія → перевірити деплой → прибрати старий `.pub` |
| `ghcr-read-token` | новий PAT → нова версія → наступний деплой виконає `docker login` |
| **Пароль БД** (`POSTGRES_PASSWORD`, `REDIS_PASSWORD`) | нова версія секрету **не** змінює пароль в ініціалізованій базі. Порядок: 1) `ALTER USER <user> WITH PASSWORD '<новий>'` у контейнері БД (для Redis `CONFIG SET requirepass`); 2) нова версія `<app>-env`; 3) деплой |

## 5. Ручний деплой без GitHub

```bash
gcloud secrets versions access latest --secret=<app>-env > /tmp/app.env
scp /tmp/app.env deploy@<vps>:/opt/apps/<app>/.env && rm /tmp/app.env
ssh deploy@<vps> '/opt/deploys/bin/deploy-app <app> ghcr.io/bostud <tag>'
```

## 6. `v1` (Infisical)

Тег `v1` читає секрети з Infisical (inputs `infisical-project`, `infisical-env`, `infisical-path`) і не змінюється. Його документація: [`docs/infisical.md` на тезі `v1`](https://github.com/bostud/deploys/blob/v1/docs/infisical.md). Перехід застосунку на `v2`: створити секрет `<app>-env` з тим самим вмістом і IAM-прив'язку (§3), у workflow застосунку замінити `@v1` на `@v2` і `infisical-*` на `env-secret: <app>-env`.

Застосунки поза акаунтом bostud (eventhub організації TeamMochar) провайдер `github-actions` не пускає: для них потрібен окремий provider з власною умовою, або вони лишаються на `v1`.
