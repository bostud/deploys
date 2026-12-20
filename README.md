# deploys

Спільна інфраструктура розгортання застосунків на персональному VPS:

- **Traefik v3** на 80/443 сам знаходить контейнери за Docker labels і отримує сертифікати Let's Encrypt (HTTP-01). Окремий server-блок nginx чи certbot для кожного сайту більше не потрібен.
- **Reusable GitHub Actions workflows** `build-push.yml` і `deploy.yml`, спільні для всіх проєктів.
- **Google Secret Manager** зберігає доступ до сервера, налаштування Traefik і `.env` кожного застосунку. GitHub Actions отримує доступ через Workload Identity Federation (OIDC, без ключів), тому в репозиторіях проєктів немає жодних секретів.
- **`deploy-app`** на сервері: бекап БД, міграції, запуск релізу. Дані переживають кожен реліз.

```mermaid
flowchart LR
    GH[GitHub Actions<br>build-push.yml → deploy.yml] -->|OIDC → WIF| SM[(Google Secret Manager<br>vps-ssh-*, traefik-env, &lt;app&gt;-env)]
    GH -->|push образів| GHCR[(ghcr.io)]
    GH -->|ssh: deploy-app| VPS
    subgraph VPS
      T[traefik :80/:443] -->|labels, мережа proxy| A[brands-prod / brands-stage<br>zapys / newsboard / ...]
      T -->|file provider, host:1338| E[eventhub nginx]
      A --> D[(БД у зовнішніх томах)]
    end
    U[Користувач] -->|HTTPS| T
```

## Що де лежить

| Репозиторій | Сервер | Призначення |
|---|---|---|
| `server/traefik/` | `/opt/traefik/` | стек Traefik + docker-socket-proxy, спільні middlewares, маршрути eventhub |
| `server/bin/` | `/opt/deploys/bin/` | `deploy-app`, `backup-postgres`, `backup-mongo` |
| `server/bootstrap.sh` | | одноразова підготовка сервера (sudo) |
| | `/opt/apps/<app>/` | compose-файли, `.env` (із секрету `<app>-env`), `.deploy.env`, `backups/` |
| `.github/workflows/build-push.yml` | | reusable: збірка образів у `ghcr.io/<owner>` |
| `.github/workflows/deploy.yml` | | reusable: реліз застосунку на VPS |
| `.github/workflows/server.yml` | | встановлення `server/` на VPS (push у `server/**` або вручну) |
| `templates/app/`, `scripts/new-app.sh` | | підключення нового застосунку за кілька хвилин |

## Конвенції для застосунків

- Каталог на сервері `/opt/apps/<app>`, де `<app>` це застосунок і середовище: `brands-prod`, `brands-stage`, `zapys`.
- До зовнішньої мережі `proxy` підключаються **лише** edge-сервіси (web/api). БД лишаються в мережі проєкту й не публікують портів.
- Labels:
  ```yaml
  traefik.enable: "true"
  traefik.docker.network: ${PROXY_NETWORK:-proxy}
  traefik.http.routers.<app>[-<service>].rule: Host(`${APP_DOMAIN}`)
  traefik.http.routers.<app>[-<service>].tls: "true"
  traefik.http.services.<app>[-<service>].loadbalancer.server.port: "<port>"
  ```
  Імена router/service/middleware мають префікс `<app>`, бо простір імен спільний для всіх проєктів. Entry point `websecure`, certResolver, HSTS/nosniff (`secure-headers@file`) і стиснення (`compress@file`) задані на рівні Traefik, вказувати їх не треба. Для stage є `noindex@file`.
- Томи з даними оголошуються як `external: true` з фіксованим `name:` і перелічуються в `DATA_VOLUMES`. Так їх не видаляють ні `down -v`, ні перейменування.
- Міграції виконує one-shot сервіс `migrate` (profile `migrate`): після бекапу і до старту релізу. Схема змінюється за правилом expand/contract, щоб відкат на попередній образ працював.
- `pre-deploy.sh` робить бекап (`backup-postgres` / `backup-mongo`). На сервері зберігаються 3 останні бекапи на застосунок. Якщо бекап не вдався, реліз не відбувається.

## Документація

- **[docs/rollout.md](docs/rollout.md): порядок переходу на нову інфраструктуру, чекліст з початку до кінця.**
- [docs/server-setup.md](docs/server-setup.md): одноразове налаштування сервера.
- [docs/secrets.md](docs/secrets.md): секрети в Google Secret Manager, Workload Identity Federation, IAM, ротація; `v1` (Infisical).
- [docs/migrate-from-nginx.md](docs/migrate-from-nginx.md): перехід з nginx + certbot на Traefik.
- [docs/new-app.md](docs/new-app.md): швидкий деплой нового застосунку.

## Розробка

```bash
make lint   # actionlint, shellcheck, compose config стеку й шаблонів
make test   # deploy-app проти імітації сервера (збереження даних, бекапи, відкат) і стек Traefik на запасних портах
```

Проєкти посилаються на тег `v2` (Secret Manager). Сумісні зміни в `.github/workflows/` або `server/bin/` виходять переміщенням тегу:
```bash
git tag -f v2 && git push -f origin v2
```
Несумісні зміни inputs виходять як `v3`. Тег `v1` (Infisical) заморожено для застосунків, які ще не перейшли ([docs/secrets.md](docs/secrets.md) §6).
