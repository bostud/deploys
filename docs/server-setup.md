# Одноразове налаштування сервера

Інструкція для VPS під нову інфраструктуру: Traefik на 80/443, застосунки в `/opt/apps/<app>`, секрети в Infisical. На сервері, де вже працює nginx, після цього документа переходьте до [migrate-from-nginx.md](migrate-from-nginx.md).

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

Ключ для CI генерується на своїй машині і не потрапляє в GitHub. Приватна частина зберігається лише в Infisical ([infisical.md](infisical.md), `VPS_SSH_KEY`):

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

## 4. Infisical і GitHub

1. Налаштувати Infisical за [infisical.md](infisical.md): проєкт `vps-infra`, machine identity, `/deploy`, `/traefik`.
2. Вписати Identity ID у `INFISICAL_IDENTITY_ID` у трьох workflow цього репозиторію (`deploy.yml`, `build-push.yml`, `server.yml`), закомітити і поставити тег `v1`.
3. Доступ до workflows `bostud/deploys`. Публічний репозиторій не може викликати workflows приватного, а zapys і newsboard публічні. Тому або `bostud/deploys` стає публічним (рекомендовано, секретів у ньому немає), або zapys і newsboard стають приватними, і тоді в `bostud/deploys` треба увімкнути **Settings → Actions → General → Access → «Accessible from repositories owned by the user 'bostud'»**. Див. [rollout.md](rollout.md), крок 0.
4. У `bostud/deploys` створити Environment `production` (Settings → Environments). Його використовує `server.yml`; за бажанням увімкнути Required reviewers.

## 5. Встановлення Traefik і скриптів

Actions → **server** → Run workflow (далі запускається сам при змінах у `server/`). Workflow:
- копіює `server/bin/*` у `/opt/deploys/bin/`, а `server/traefik/` у `/opt/traefik/`;
- рендерить `/opt/traefik/.env` з Infisical `vps-infra:/traefik`;
- логінить Docker у ghcr.io (`GHCR_READ_TOKEN`);
- виконує `docker compose up -d --wait`.

Поки nginx займає 80/443, у `vps-infra:/traefik` мають бути `HTTP_PORT=8000` і `HTTPS_PORT=8443`, інакше Traefik не стартує ([migrate-from-nginx.md](migrate-from-nginx.md)).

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
