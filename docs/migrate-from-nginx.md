# Перехід з nginx + certbot на Traefik

Стан до переходу: системний nginx тримає 80/443 і проксіює:

| Домен | Куди |
|---|---|
| `brand-feed.com.ua`, `www.` | `127.0.0.1:8080` (brands-prod) |
| `stage.brand-feed.com.ua` | `127.0.0.1:8081` (brands-stage) |
| `podiya.space`, `www.`, `telegrambot.podiya.space` | `:1338` (контейнерний nginx eventhub) |

Стан після: Traefik тримає 80/443. brands маршрутизується за labels, eventhub через `server/traefik/dynamic/eventhub.yml`. zapys і newsboard додаються як нові застосунки.

Простій під час перемикання становить близько хвилини (крок 4). Бази даних не зачіпаються: змінюється лише edge, а дані brands лишаються в тих самих томах.

**Передумови:** виконано кроки 1–4 з [server-setup.md](server-setup.md) (bootstrap, Secret Manager, `GCP_*` у workflows, доступ до `deploys`).

## 1. Інвентаризація і бекапи

На сервері, до будь-яких змін:

```bash
mkdir -p ~/pre-traefik && cd ~/pre-traefik

# конфігурація і сертифікати (для відкату)
sudo nginx -T > nginx-T.conf 2>&1
sudo tar czf letsencrypt.tgz /etc/letsencrypt
docker ps --format 'table {{.Names}}\t{{.Image}}\t{{.Ports}}' > docker-ps.txt
sudo ss -tlnp > ports.txt
docker volume ls > volumes.txt

# бази даних
docker exec brands-prod-mongodb-1  mongodump --archive --gzip > brands-prod.archive.gz
docker exec brands-stage-mongodb-1 mongodump --archive --gzip > brands-stage.archive.gz
docker exec eventhub_postgres sh -c 'pg_dumpall -U "$POSTGRES_USER"' | gzip > eventhub.sql.gz
ls -lh
```

Скопіювати `~/pre-traefik` на свою машину (`scp -r`). Звірити кількість документів, щоб порівняти після переїзду:

```bash
docker exec brands-prod-mongodb-1 mongosh brands --quiet --eval \
  'db.getCollectionNames().map(c => c + " " + db[c].countDocuments()).join("\n")' | tee brands-prod.counts
```

Що перевірити в `nginx-T.conf`:
- `server_name` блоків podiya.space збігаються з роутерами в `server/traefik/dynamic/eventhub.yml`. Інших сайтів, крім перелічених у таблиці вгорі, немає. Якщо є, додайте для них файл у `dynamic/`.
- DNS кожного домену вказує на цей сервер:
  ```bash
  for d in brand-feed.com.ua www.brand-feed.com.ua stage.brand-feed.com.ua podiya.space www.podiya.space telegrambot.podiya.space; do
    printf '%-28s %s\n' "$d" "$(dig +short "$d" | tr '\n' ' ')"; done
  ```
  Домен без A-запису видалити з роутерів, інакше Let's Encrypt щоразу відмовлятиме і з'їдатиме ліміт невдалих перевірок.

## 2. Traefik на тимчасових портах

1. У секрет `traefik-env` додати `HTTP_PORT='8000'`, `HTTPS_PORT='8443'` і `TRUSTED_PROXY_IPS` (нова версія, [secrets.md](secrets.md) §4).
   `TRUSTED_PROXY_IPS` — адреса, з якої Traefik бачить nginx: шлюз мережі `proxy`. Дізнатися на сервері:
   ```bash
   docker network inspect proxy --format '{{(index .IPAM.Config 0).Gateway}}/32'   # наприклад 172.18.0.1/32
   ```
   Без неї Traefik замінює `X-Real-Ip` від nginx адресою Docker-мережі, і застосунки не розрізняють відвідувачів (zapys тоді не обмежує кількість запитів). У блоці nginx, що пересилає на Traefik, потрібен рядок `proxy_set_header X-Real-IP $remote_addr;`.
2. Actions → **server** → Run workflow.
3. Перевірка на сервері: eventhub через Traefik (сертифікат поки самопідписаний, тож `-k`):
   ```bash
   curl -sk -o /dev/null -w '%{http_code}\n' --resolve podiya.space:8443:127.0.0.1 https://podiya.space:8443/api/docs
   ```
   Має бути `200`. На `/` eventhub і через nginx віддає `404`: кореневої сторінки в нього немає. `502`/`504` означає, що Traefik не досягає `host.docker.internal:1338`; тоді перевірити `docker compose -f /opt/traefik/compose.yaml logs traefik`.

Порти 8000/8443 Docker відкриває назовні в обхід ufw. Це тимчасово, до кроку 4.

## 3. brands на нову схему (nginx ще працює)

1. Заповнити Infisical `brands` (`staging`, `prod`) за [infisical.md на `v1`](https://github.com/bostud/deploys/blob/v1/docs/infisical.md) §4 (brands ще на `deploys@v1`; перехід на `v2` — [secrets.md](secrets.md) §6).
2. Каталоги:
   ```bash
   sudo install -d -o deploy -g deploy /opt/apps/brands-stage /opt/apps/brands-prod
   ```
3. Змерджити `feature/traefik-deploy` у `main` репозиторію brands. «Deploy - Stage» запуститься сам. Він кладе файли в `/opt/apps/brands-stage`, рендерить `.env` з Infisical, робить `mongodump` у `backups/` і перестворює контейнер `app` з labels.
   - Compose-проєкт лишається `brands-stage`, том `brands-stage_mongo-data` той самий (тепер `external`).
   - Порт `127.0.0.1:8081` лишається, тож nginx працює далі.
4. Перевірка stage:
   ```bash
   docker volume ls | grep mongo-data                       # ті самі імена, що в volumes.txt
   curl -sk --resolve stage.brand-feed.com.ua:8443:127.0.0.1 https://stage.brand-feed.com.ua:8443/healthz
   curl -s https://stage.brand-feed.com.ua/healthz          # через nginx, як і раніше
   ls -l /opt/apps/brands-stage/backups/
   ```
5. Production: опублікувати GitHub Release → «Deploy - Production» з цим тегом → approve. Потім так само перевірити й порівняти лічильники з `brands-prod.counts`:
   ```bash
   cd /opt/apps/brands-prod && docker compose --env-file .env --env-file .deploy.env exec -T mongodb mongosh brands --quiet --eval \
     'db.getCollectionNames().map(c => c + " " + db[c].countDocuments()).join("\n")' | diff - ~/pre-traefik/brands-prod.counts && echo "same data"
   ```
6. Старі щоденні бекапи більше не потрібні: тепер бекап робиться перед кожним деплоєм, на сервері лишаються 3 останні.
   ```bash
   sudo systemctl disable --now brands-backup@prod.timer brands-backup@stage.timer
   ```

## 4. Перемикання (≈1 хв простою)

1. У секреті `traefik-env` видалити `HTTP_PORT`, `HTTPS_PORT` і `TRUSTED_PROXY_IPS` (нова версія). Наступний запуск `server` уже не поверне тимчасові порти.
2. На сервері одним блоком:
   ```bash
   sudo sed -i '/^HTTP_PORT=/d; /^HTTPS_PORT=/d; /^TRUSTED_PROXY_IPS=/d' /opt/traefik/.env
   sudo systemctl stop nginx
   cd /opt/traefik && docker compose up -d --wait
   ```
3. Сертифікати видаються протягом кількох секунд після першого звернення до кожного роутера:
   ```bash
   docker compose -f /opt/traefik/compose.yaml logs -f traefik | grep -iE 'acme|certificate|error'
   ```
4. Перевірка:
   ```bash
   for d in brand-feed.com.ua stage.brand-feed.com.ua podiya.space www.podiya.space telegrambot.podiya.space; do
     printf '%-26s %s  ' "$d" "$(curl -s -o /dev/null -w '%{http_code}' "https://$d/")"
     echo | openssl s_client -connect "$d:443" -servername "$d" 2>/dev/null | openssl x509 -noout -issuer | sed 's/.*O = //'
   done
   curl -sI http://brand-feed.com.ua/ | head -3             # 301/308 → https
   curl -sI https://www.brand-feed.com.ua/ | head -3        # 301/308 → https://brand-feed.com.ua/
   curl -sI https://stage.brand-feed.com.ua/ | grep -i x-robots-tag
   curl -s "https://api.telegram.org/bot<TELEGRAM_API_TOKEN>/getWebhookInfo"   # last_error_message порожній
   ```
   Issuer має бути Let's Encrypt (`R1x`/`E…`), а не `TRAEFIK DEFAULT CERT`. Коди: brands `200`; `podiya.space/` `404` (так і раніше, кореневої сторінки немає); `telegrambot.podiya.space/` `404`/`405` (бот слухає лише свій webhook-шлях). Головне, щоб не було `502`/`504`.

## 5. Відкат

Якщо щось не так, nginx повертається за секунди, а сертифікати certbot ще чинні:

```bash
cd /opt/traefik && docker compose stop traefik
sudo systemctl start nginx
```

brands при цьому працює далі: loopback-порти не змінювались.

## 6. Прибирання (через 1–2 тижні стабільної роботи)

```bash
sudo systemctl disable --now nginx certbot.timer
sudo apt purge -y nginx nginx-common certbot python3-certbot-nginx && sudo apt autoremove -y
sudo ufw delete allow 'Nginx Full'
sudo rm -rf ~deploy/brands-deploy-prod ~deploy/brands-deploy-stage /var/backups/brands
sudo rm -f /etc/systemd/system/brands-backup@.* && sudo systemctl daemon-reload
```

- Видалити старі GitHub secrets: `PROD_SSH_*`, `STAGE_SSH_*` у brands.
- За бажанням прибрати loopback-порти brands (`ports: !reset []` в override-файлах), бо вони більше не потрібні.

## 7. eventhub на labels (без nginx-контейнера)

На кроці 4 eventhub працює далі як раніше: Traefik веде його на порт 1338 через `dynamic/eventhub.yml`. Перехід на власні labels, `/opt/apps/eventhub` і закриття публічних портів PostgreSQL `5555` і RabbitMQ `5672` описано в `eventhub/docs/deployment.md` (гілка `feature/traefik-deploy` репозиторію TeamMochar/eventhub), розділ «Перехід зі старого розгортання». Після нього видалити `server/traefik/dynamic/eventhub.yml` звідси.

## 8. zapys і newsboard

Обидва застосунки нові. Після кроку 4 для кожного: DNS → секрет `<app>-env` і IAM ([secrets.md](secrets.md)) → `sudo install -d -o deploy -g deploy /opt/apps/<app>` → Actions → deploy. Деталі в `docs/deployment.md` кожного репозиторію.
