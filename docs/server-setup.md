# Одноразове налаштування сервера

Інструкція для VPS під нову інфраструктуру: Traefik на 80/443, застосунки в `/opt/apps/<app>`, секрети в Google Secret Manager. На сервері, де вже працює nginx, після цього документа переходьте до [migrate-from-nginx.md](migrate-from-nginx.md).

## 1. Docker і користувач `deploy`

```bash
docker --version && docker compose version || curl -fsSL https://get.docker.com | sudo sh
```

Користувач, під яким заходить CI. На наявному сервері brands він уже є, тоді цей крок пропускається:

```bash
sudo adduser --disabled-password --gecos "" deploy
sudo usermod -aG docker deploy
sudo install -d -m 700 -o deploy -g deploy /home/deploy/.ssh
```

Ключ для CI генерується на своїй машині і не потрапляє в GitHub. Приватна частина зберігається лише в Secret Manager ([secrets.md](secrets.md), `vps-ssh-key`):

```bash
ssh-keygen -t ed25519 -f ~/.ssh/vps-deploy -N "" -C "github-actions deploy"
```
```bash
# на сервері
echo "<вміст ~/.ssh/vps-deploy.pub>" | sudo tee -a /home/deploy/.ssh/authorized_keys
sudo chown deploy:deploy /home/deploy/.ssh/authorized_keys && sudo chmod 600 /home/deploy/.ssh/authorized_keys
```

## 2. Swap і firewall

```bash
free -h   # якщо swap 0 і RAM ≤ 2 ГБ:
sudo fallocate -l 2G /swapfile && sudo chmod 600 /swapfile && sudo mkswap /swapfile && sudo swapon /swapfile
echo '/swapfile none swap sw 0 0' | sudo tee -a /etc/fstab

sudo ufw allow OpenSSH
sudo ufw allow 80,443/tcp
sudo ufw enable
sudo ufw status
```

Правило `Nginx Full` прибирається пізніше, разом із nginx (крок 5 у [migrate-from-nginx.md](migrate-from-nginx.md)).

> Docker публікує порти в обхід ufw. Застосунки за Traefik портів не публікують. eventhub публікує `5555` (postgres) і `5672` (rabbitmq) на `0.0.0.0`, тож вони доступні з інтернету незалежно від ufw. Варто прив'язати їх до `127.0.0.1` у репозиторії eventhub.

## 3. Bootstrap

Скопіювати скрипт із локальної копії репозиторію і запустити від sudo-користувача:

```bash
scp server/bootstrap.sh <you>@<vps>:/tmp/
ssh <you>@<vps> 'sudo bash /tmp/bootstrap.sh deploy'
```

Скрипт ідемпотентний. Він створює:
- `/opt/traefik`, `/opt/traefik/acme/acme.json` (600), `/opt/deploys/bin`, `/opt/apps` з власником `deploy`;
- Docker-мережу `proxy`.

## 4. Secret Manager і GitHub

1. Налаштувати Google Cloud за [secrets.md](secrets.md): Workload Identity Federation, секрети `vps-ssh-*`, `ghcr-read-token`, `traefik-env` і IAM на них.
2. Вписати `GCP_WORKLOAD_IDENTITY_PROVIDER` і `GCP_PROJECT_ID` у три workflow цього репозиторію (`deploy.yml`, `build-push.yml`, `server.yml`, [secrets.md](secrets.md) §3), закомітити і поставити тег `v2`.
3. `bostud/deploys` публічний (Settings → General → Change visibility), бо його workflows викликають публічні zapys і newsboard. Секретів у ньому немає, Access налаштовувати не треба. Див. [rollout.md](rollout.md), крок 0.
4. У `bostud/deploys` створити Environment `production` (Settings → Environments). Його використовує `server.yml`; за бажанням увімкнути Required reviewers.

## 5. Встановлення Traefik і скриптів

Actions → **server** → Run workflow (далі запускається сам при змінах у `server/`). Workflow:
- копіює `server/bin/*` у `/opt/deploys/bin/`, а `server/traefik/` у `/opt/traefik/`;
- рендерить `/opt/traefik/.env` із секрету `traefik-env`;
- логінить Docker у ghcr.io (`ghcr-read-token`);
- виконує `docker compose up -d --wait`.

Поки nginx займає 80/443, у `traefik-env` мають бути `HTTP_PORT='8000'` і `HTTPS_PORT='8443'`, інакше Traefik не стартує, і `TRUSTED_PROXY_IPS`, щоб застосунки бачили адреси відвідувачів ([migrate-from-nginx.md](migrate-from-nginx.md) §2).

Перевірка на сервері:

```bash
cd /opt/traefik && docker compose ps          # traefik (healthy), socket-proxy
docker compose logs --tail 50 traefik         # без level=error
```

## Щоденна робота

| Дія | Як |
|---|---|
| Новий застосунок | [new-app.md](new-app.md) |
| Реліз | Actions → deploy у репозиторії застосунку |
| Відкат | той самий workflow зі старим тегом (`rollback` у zapys, `Deploy - Production` у brands) |
| Логи Traefik | `docker compose -f /opt/traefik/compose.yaml logs -f traefik` |
| Логи застосунку | `cd /opt/apps/<app> && docker compose --env-file .env --env-file .deploy.env logs -f` |
| Сертифікати | `/opt/traefik/acme/acme.json`; Traefik поновлює їх сам за 30 днів до завершення |
| Дашборд | `https://$DASHBOARD_HOST/dashboard/` (basic auth) |
