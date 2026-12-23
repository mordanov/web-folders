# Application Onboarding to web-folders

You are integrating a new application into the shared `web-folders` infrastructure on the VPS. This infrastructure runs a single Docker Compose stack with a shared nginx reverse proxy, one PostgreSQL 18.7 instance (`recipes-db`), and a shared certbot for TLS certificates.

The shared PostgreSQL image includes PostGIS and pgvector. Keep application
databases and roles separate and continue to connect to `recipes-db`; Docker
aliases also preserve the assistant, reminders, and Solfeo hostnames during the
cross-stack consolidation.

Follow every step below in order. Do not skip any step, even if it seems optional for the specific app.

---

## 0. Gather facts before starting

Before touching any file, establish the following facts about the application being onboarded. Read the app's own `docker-compose.yml`, `.env.example`, and nginx config to answer every question.

| Fact | Where to find it | Example |
|---|---|---|
| `APP_ID` | Kebab-case name, used as file prefix | `travelsearch` |
| `APP_PREFIX` | SCREAMING_SNAKE prefix for all env vars | `TRAVELSEARCH` |
| `PRIMARY_DOMAIN` | The cert-primary domain (one hostname) | `travelsearch.mainpage.com` |
| `SERVER_NAMES` | Full nginx `server_name` value (space-separated) | `travelsearch.mainpage.com` |
| Services | List of backend / worker / frontend service names | `travelsearch-backend`, `travelsearch-worker`, `travelsearch-frontend` |
| DB needed? | Does the app have its own Postgres database? | yes / no |
| DB name, user, password var names | From the app's own compose/env | `travelsearch`, `travelsearch_user`, `TRAVELSEARCH_POSTGRES_PASSWORD` |
| Redis needed? | Does the app use Redis (e.g. arq job queue)? | yes / no |
| Backend port | The port the backend listens on | `8000` |
| Backend `/api/` prefix? | Does nginx rewrite `/api/` → `/`? | yes (rewrite) / no (pass-through) |
| Extra locations | Telegram webhook, WebSocket, etc. | `/telegram/webhook` |
| `proxy_read_timeout` | Long if Playwright/scraping, short otherwise | `200s` / `60s` |
| Health check path | Used by `deploy-one-db.sh` | `/api/v1/health` |
| Mainpage link key | Key in `mainpage-landing/start.sh` link map | `TRAVELSEARCH` |
| VITE_ build args | Any env vars baked into the frontend at build time | `VITE_API_BASE_URL` |
| Priority | Integer controlling nginx template render order; pick the next available slot after the highest existing priority | `150` |
| GHCR image names | `ghcr.io/mordanov/<name>:latest` per service | `ghcr.io/mordanov/travelsearch-backend:latest` |

---

## 1. Add an entry to `sites.yaml`

File: `web-folders/sites.yaml`

Append a new entry to the `sites:` list. Choose a `priority` value that is higher than the current highest (use increments of 10).

```yaml
  - id: <APP_ID>
    priority: <PRIORITY>
    cert_label: <APP_ID>
    domain:
      primary_var: <APP_PREFIX>_PRIMARY_DOMAIN
      server_names_var: <APP_PREFIX>_SERVER_NAMES
    db:                                    # omit this block if app has no DB
      db_var: <APP_PREFIX>_POSTGRES_DB
      user_var: <APP_PREFIX>_POSTGRES_USER
      password_var: <APP_PREFIX>_POSTGRES_PASSWORD
    health_path: /api/v1/health            # adjust or omit if unused
    compose_services: [<APP_ID>-backend, <APP_ID>-worker, <APP_ID>-frontend]
```

`compose_services` is used by `deploy-one-db.sh` and CI debug dumps. List every Docker Compose service name that belongs to this app.

### Application without a public domain (worker)

A bot, a worker or an internal API with no domain goes under `workers:` instead of `sites:`. Use the same `id`, `db` and `compose_services` fields. Do **not** add a `domain` block, nginx templates, `nginx.environment` variables or `nginx.depends_on` entries. Skip steps 2, 3d and 8 for such an application. `db-password-sync` and the deploy scripts read `workers:` in the same way as `sites:`.

```yaml
workers:
  - id: <APP_ID>
    db:
      db_var: <APP_PREFIX>_POSTGRES_DB
      user_var: <APP_PREFIX>_POSTGRES_USER
      password_var: <APP_PREFIX>_POSTGRES_PASSWORD
    compose_services: [<APP_ID>-migrate, <APP_ID>, <APP_ID>-bot]
```

---

## 2. Create three nginx templates

Directory: `web-folders/nginx/templates/`

Create exactly three files. Use the google-timeline templates as the canonical reference.

### `<APP_ID>-http.conf.template`

HTTP-only mode, active before the TLS certificate is issued. Must include the ACME challenge location.

```nginx
server {
    listen 80;
    listen [::]:80;
    server_name ${<APP_PREFIX>_SERVER_NAMES};

    # ACME challenge for certbot
    location /.well-known/acme-challenge/ {
        root /var/www/certbot;
    }

    location /api/ {
        set $<app_id_underscored>_backend http://<APP_ID>-backend:<PORT>;
        proxy_pass $<app_id_underscored>_backend;
        include /etc/nginx/snippets/proxy-common.conf;
        proxy_read_timeout <TIMEOUT>;
    }

    # Add extra locations here (e.g. /telegram/webhook → backend).

    location / {
        set $<app_id_underscored>_frontend http://<APP_ID>-frontend:80;
        proxy_pass $<app_id_underscored>_frontend;
        include /etc/nginx/snippets/proxy-common.conf;
    }
}
```

Notes:
- If the app's backend expects requests **without** the `/api/` prefix, add `rewrite ^/api/(.*)$ /$1 break;` before `proxy_pass`. If the backend already handles the `/api/` prefix internally, omit the rewrite.
- If there is no separate frontend service and nginx serves static files directly, replace the `/` block accordingly.
- Use a unique `set $variable_name` per upstream to avoid nginx resolver issues when a container is temporarily down.

### `<APP_ID>-http-redirect.conf.template`

Active after the certificate exists. Handles HTTP → HTTPS redirect while still serving ACME challenges.

```nginx
server {
    listen 80;
    server_name ${<APP_PREFIX>_SERVER_NAMES};

    # ACME challenge for certbot
    location /.well-known/acme-challenge/ {
        root /var/www/certbot;
    }

    # Redirect all other requests to HTTPS
    location / {
        return 301 https://$host$request_uri;
    }
}
```

### `<APP_ID>-https.conf.template`

TLS server block. Identical routing to the HTTP template.

```nginx
server {
    listen 443 ssl;
    listen [::]:443 ssl;
    server_name ${<APP_PREFIX>_SERVER_NAMES};

    ssl_certificate /etc/letsencrypt/live/${<APP_PREFIX>_PRIMARY_DOMAIN}/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/${<APP_PREFIX>_PRIMARY_DOMAIN}/privkey.pem;
    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_ciphers HIGH:!aNULL:!MD5;
    ssl_session_cache shared:SSL:10m;
    ssl_session_timeout 1d;

    location /api/ {
        set $<app_id_underscored>_backend http://<APP_ID>-backend:<PORT>;
        proxy_pass $<app_id_underscored>_backend;
        include /etc/nginx/snippets/proxy-common.conf;
        proxy_read_timeout <TIMEOUT>;
    }

    # Mirror extra locations from the HTTP template here.

    location / {
        set $<app_id_underscored>_frontend http://<APP_ID>-frontend:80;
        proxy_pass $<app_id_underscored>_frontend;
        include /etc/nginx/snippets/proxy-common.conf;
    }
}
```

---

## 3. Update `docker-compose.yaml`

File: `web-folders/docker-compose.yaml`

Make four separate changes.

### 3a. Add Postgres env vars to `recipes-db` (if the app needs a DB)

Append to the `recipes-db` service `environment:` block, immediately before the `volumes:` key. Do not add another PostgreSQL server service:

```yaml
      <APP_PREFIX>_POSTGRES_DB: ${<APP_PREFIX>_POSTGRES_DB:-<db_name>}
      <APP_PREFIX>_POSTGRES_USER: ${<APP_PREFIX>_POSTGRES_USER:-<db_user>}
      <APP_PREFIX>_POSTGRES_PASSWORD: ${<APP_PREFIX>_POSTGRES_PASSWORD:?<APP_PREFIX>_POSTGRES_PASSWORD is required}
```

The database name and user may have defaults. The password never has a default: a missing value must stop `docker compose`, so the pipeline fails instead of creating a role with a guessable password.

### 3b. Add the same vars to `db-password-sync`

The `db-password-sync` container reads these at every `compose up` to create/update the role and database. Append the same three vars to its `environment:` block, immediately before the `volumes:` key.

### 3c. Add service definitions

Add the new services to the `services:` block. Follow this structure:

**If the app needs Redis**, add a dedicated Redis service first:

```yaml
  <APP_ID>-redis:
    image: redis:7-alpine
    restart: unless-stopped
    command: redis-server --save "" --appendonly no
    healthcheck:
      test: ["CMD", "redis-cli", "ping"]
      interval: 5s
      timeout: 3s
      retries: 10
      start_period: 5s
```

**Backend service:**

```yaml
  <APP_ID>-backend:
    image: ghcr.io/mordanov/<APP_ID>-backend:latest
    restart: unless-stopped
    environment:
      DATABASE_URL: postgresql+asyncpg://${<APP_PREFIX>_POSTGRES_USER:-<db_user>}:${<APP_PREFIX>_POSTGRES_PASSWORD:?<APP_PREFIX>_POSTGRES_PASSWORD is required}@recipes-db:5432/${<APP_PREFIX>_POSTGRES_DB:-<db_name>}
      REDIS_URL: redis://<APP_ID>-redis:6379/0   # omit if no Redis
      JWT_SECRET: ${<APP_PREFIX>_JWT_SECRET:?<APP_PREFIX>_JWT_SECRET is required}
      # ... all other backend env vars from the app's .env.example ...
      APP_ENV: ${<APP_PREFIX>_APP_ENV:-production}
    expose:
      - "8000"
    depends_on:
      recipes-db:
        condition: service_healthy
      db-password-sync:
        condition: service_completed_successfully
      <APP_ID>-redis:           # omit if no Redis
        condition: service_healthy
```

**Worker service (if the app has one):**

```yaml
  <APP_ID>-worker:
    image: ghcr.io/mordanov/<APP_ID>-backend:latest   # same image as backend
    restart: unless-stopped
    command: ["python", "-m", "arq", "app.workers.scheduler.WorkerSettings"]
    environment:
      # Mirror all env vars from the backend service
    depends_on:
      recipes-db:
        condition: service_healthy
      db-password-sync:
        condition: service_completed_successfully
      <APP_ID>-redis:
        condition: service_healthy
      <APP_ID>-backend:
        condition: service_started
```

**Frontend service:**

```yaml
  <APP_ID>-frontend:
    image: ghcr.io/mordanov/<APP_ID>-frontend:latest
    restart: unless-stopped
    expose:
      - "80"
```

### 3e. Add CI validation placeholders for `:?`-required variables

File: `web-folders/.github/workflows/deploy-vps.yml`

The `validate-config` job runs `docker compose config` to catch syntax errors before deployment. Any env var declared with `:?` in `docker-compose.yaml` (meaning it is required and must not be empty) will fail this check unless a placeholder value is supplied in the CI step.

For every `:?` variable you added in step 3c, append a placeholder line to the `Validate docker-compose` run block, immediately before the `docker compose … config` line:

```yaml
          <APP_PREFIX>_JWT_SECRET="${<APP_PREFIX>_JWT_SECRET:-placeholder-<APP_ID>-jwt-secret}" \
          <APP_PREFIX>_SOME_API_KEY="${<APP_PREFIX>_SOME_API_KEY:-placeholder-<APP_ID>-some-api-key}" \
```

**Rules:**

- Every secret and every password uses `${VAR:?VAR is required}` and has **no default value**. This includes database passwords, JWT secrets, API keys, tokens and S3 keys. A missing value must make the pipeline fail.
- Use `:-` with a safe default only for non-secret values (database name, database user, log level, feature toggles).
- Every `${VAR:?...}` in docker-compose.yaml needs exactly one `VAR="${VAR:-placeholder-...}" \` line in the CI `validate-config` step. The placeholder exists only in CI. Never copy it to the VPS `.env`.
- `docker compose` checks `:?` for the whole file. A missing value on the VPS breaks every application, so fill the VPS `.env` (step 5) before the change reaches the VPS.

---

### 3d. Add domain vars to `nginx.environment` and `nginx.depends_on`

In the `nginx:` service, add to `environment:`:

```yaml
      <APP_PREFIX>_PRIMARY_DOMAIN: ${<APP_PREFIX>_PRIMARY_DOMAIN:-<PRIMARY_DOMAIN>}
      <APP_PREFIX>_SERVER_NAMES: ${<APP_PREFIX>_SERVER_NAMES:-<SERVER_NAMES>}
```

Add to `nginx.depends_on:`:

```yaml
      - <APP_ID>-backend
      - <APP_ID>-worker    # omit if no worker
      - <APP_ID>-frontend
```

---

## 4. Update `.env.example`

File: `web-folders/.env.example`

Add a block to the file. Follow the same layout as every other app block. Secrets and passwords stay empty in `.env.example`:

```dotenv
# --- <APP_ID> ---
<APP_PREFIX>_PRIMARY_DOMAIN=<PRIMARY_DOMAIN>
<APP_PREFIX>_SERVER_NAMES=<SERVER_NAMES>

# Database
<APP_PREFIX>_POSTGRES_DB=<db_name>
<APP_PREFIX>_POSTGRES_USER=<db_user>
<APP_PREFIX>_POSTGRES_PASSWORD=          # required, no default. Generate with: openssl rand -hex 16

# JWT
# Generate with: python -c "import secrets; print(secrets.token_hex(32))"
<APP_PREFIX>_JWT_SECRET=                 # required, no default

# ... all other vars from the app's own .env.example, prefixed with <APP_PREFIX>_ ...

# CORS — comma-separated list of allowed origins
<APP_PREFIX>_CORS_ORIGINS=https://<PRIMARY_DOMAIN>

# App environment
<APP_PREFIX>_APP_ENV=production
```

Also add the mainpage landing toggle if the app has a link on the mainpage:

```dotenv
MAINPAGE_ENABLE_<MAINPAGE_KEY>=1
```

And in `docker-compose.yaml`, add the toggle to `mainpage-landing.environment:`:

```yaml
      MAINPAGE_ENABLE_<MAINPAGE_KEY>: ${MAINPAGE_ENABLE_<MAINPAGE_KEY>:-1}
```

---

## 5. Update the actual `.env` on the VPS

SSH to the VPS and append the real values for the new app to `/home/deploy/web-folders/.env`. Use the `.env.example` block as the template. Fill in:

- `<APP_PREFIX>_POSTGRES_PASSWORD` — generate with `openssl rand -hex 16`
- `<APP_PREFIX>_JWT_SECRET` — generate with `python3 -c "import secrets; print(secrets.token_hex(32))"`
- All tokens, API keys, and credentials from the app's configuration
- `<APP_PREFIX>_PRIMARY_DOMAIN` and `<APP_PREFIX>_SERVER_NAMES` — the real production hostnames

---

## 6. Create a CI workflow template

File: `web-folders/ci-workflow-templates/<APP_ID>.yml`

Copy the closest existing template (e.g. `google-timeline.yml`) and adapt it. Key points:

- Update `tags:` in each build step to `ghcr.io/mordanov/<APP_ID>-<service>:latest`
- Update the `docker compose pull` and `docker compose up -d --no-deps` service list in the deploy step
- If the frontend needs VITE_ build args baked in at build time, add them as `build-args:` and source them from `${{ secrets.VARNAME }}` or `${{ vars.VARNAME }}`
- The secrets `VPS_HOST`, `VPS_USER`, `VPS_SSH_KEY` are already set on all repos — do not add them

### Application with its own pipeline (image tag instead of `:latest`)

An application can have its own `ci-cd.yml` that deploys one commit at a time. It pushes `ghcr.io/mordanov/<APP_ID>:sha-<commit>` and runs a deploy script over SSH. This pipeline needs six secrets: `VPS_HOST`, `VPS_USER`, `VPS_PORT` (optional), `VPS_SSH_KEY`, `VPS_KNOWN_HOSTS` and `VPS_WEB_FOLDERS_DIR`. In this case:

- The compose services use `image: ghcr.io/mordanov/<APP_ID>:${<APP_PREFIX>_IMAGE_TAG:?set <APP_PREFIX>_IMAGE_TAG}` instead of `:latest`. The deploy script writes the tag to the VPS `.env`.
- A one-shot `<APP_ID>-migrate` service runs `alembic upgrade head`. The application and the bot wait for it with `service_completed_successfully`.
- The first deploy fails with `no such service` until the services exist in the VPS `docker-compose.yaml`. Merge and pull the infra change first.
- Skip the template copy above. Add a row to `ci-workflow-templates/README.md` only if you also add a template.

### Application with several images and services

Some applications ship more than one image (for example a backend image and a static frontend image) and several services (a one-shot migrate job, a helper server). Add every service to `docker-compose.yaml` and to `compose_services` in `sites.yaml`. Then follow these rules:

- Use ONE `<APP_PREFIX>_IMAGE_TAG` for all images of the application. The pipeline pushes every image with the same `sha-<commit>` tag.
- The pipeline passes all services to the deploy script in start order: migrate job, helper services, backend, then the service nginx points at.
- Point the nginx upstreams at the service names of this compose file, not at the names in the application's own compose file. When the frontend image has its own proxy rules, route `/api/` to the backend directly in the three templates.
- Do not add the application's own PostgreSQL service. Use `recipes-db` and the `<APP_PREFIX>_POSTGRES_*` variables.
- A helper service without authentication is reachable by all applications on the shared network. Allow this only for public data.
- Use a kebab-case `id` in `sites.yaml`. The template file names must start with the same `id`.
- Example: `epam-chatbot` (services `epam-chatbot`, `epam-chatbot-migrate`, `epam-chatbot-news-mcp`, `epam-chatbot-frontend`).

Add the new row to the table in `ci-workflow-templates/README.md`.

Copy the template to the app's own repository:

```bash
cp web-folders/ci-workflow-templates/<APP_ID>.yml \
   ../<app-repo>/.github/workflows/build-deploy.yml
```

---

## 7. Add a favicon and app icons to the frontend

Directory: `<app-repo>/web/public/` (or `frontend/public/` — wherever Vite's `publicDir` points)

Every onboarded app needs a complete icon set so the browser tab, bookmarks, and the iOS home-screen shortcut all look intentional. Do this before the first CI build so the images land in the Docker image.

### Files to create

| File | Size | Purpose |
|---|---|---|
| `favicon.svg` | vector | Modern browsers (replaces Vite's default `vite.svg`) |
| `favicon-32x32.png` | 32 × 32 | Standard favicon fallback |
| `favicon-16x16.png` | 16 × 16 | Legacy favicon fallback |
| `apple-touch-icon.png` | 180 × 180 | iOS home screen / Safari |
| `icon-192x192.png` | 192 × 192 | PWA manifest |
| `icon-512x512.png` | 512 × 512 | PWA manifest (also used as `maskable`) |
| `site.webmanifest` | — | PWA metadata |

### Design the SVG

Create `public/favicon.svg`. Use a simple, flat icon that reads at 16 px:
- Pick a motif from the app's domain (clapperboard for a movie catalog, printer for a label system, etc.)
- Use the app's primary/background colors from its CSS theme tokens
- `viewBox="0 0 100 100"`, background `<rect>` with `rx="18"` for rounded corners
- B/W high-contrast shapes only — avoid gradients and thin strokes that disappear at small sizes

### Generate PNGs with Pillow

Pillow is available in the project's Python venv. Write a small script and run it once from the repo root. The `rr()` helper draws rounded rectangles:

```python
# scripts/gen_icons.py  (run once, commit the PNGs, delete the script)
from PIL import Image, ImageDraw
import os

def rr(draw, box, r, fill):
    x0, y0, x1, y1 = box
    r = min(r, (x1-x0)//2, (y1-y0)//2)
    if r <= 0:
        draw.rectangle(box, fill=fill); return
    draw.rectangle([x0+r, y0, x1-r, y1], fill=fill)
    draw.rectangle([x0, y0+r, x1, y1-r], fill=fill)
    for cx, cy in [(x0+r,y0+r),(x1-r,y0+r),(x0+r,y1-r),(x1-r,y1-r)]:
        draw.ellipse([cx-r,cy-r,cx+r,cy+r], fill=fill)

def make_icon(size):
    img = Image.new('RGBA', (size, size), (0,0,0,0))
    d = ImageDraw.Draw(img)
    sc = lambda v: round(v * size / 100)   # scale from 100×100 space
    # --- draw your icon here using rr(), d.rectangle(), etc. ---
    # Scale every coordinate with sc(). See movie-catalog for a worked example.
    return img

os.makedirs('web/public', exist_ok=True)
for path, size in {
    'web/public/favicon-16x16.png':   16,
    'web/public/favicon-32x32.png':   32,
    'web/public/apple-touch-icon.png': 180,
    'web/public/icon-192x192.png':    192,
    'web/public/icon-512x512.png':    512,
}.items():
    make_icon(size).save(path, 'PNG')
    print(f'✓ {path}')
```

Use PIL's `clipPath` equivalent (create a mask layer, draw shapes on it, then `img.paste(layer, mask=mask)`) when you need the rounded clapper-clip effect on an inner element.

### Create `site.webmanifest`

```json
{
  "name": "<App full name>",
  "short_name": "<Short name>",
  "description": "<One line>",
  "start_url": "/",
  "display": "standalone",
  "background_color": "<app bg hex>",
  "theme_color": "<app bg hex>",
  "icons": [
    { "src": "/icon-192x192.png", "sizes": "192x192", "type": "image/png" },
    { "src": "/icon-512x512.png", "sizes": "512x512", "type": "image/png" },
    { "src": "/icon-512x512.png", "sizes": "512x512", "type": "image/png", "purpose": "maskable" }
  ]
}
```

### Update `index.html`

Replace the default Vite favicon line with:

```html
<link rel="icon" type="image/svg+xml" href="/favicon.svg" />
<link rel="icon" type="image/png" sizes="32x32" href="/favicon-32x32.png" />
<link rel="icon" type="image/png" sizes="16x16" href="/favicon-16x16.png" />
<link rel="apple-touch-icon" sizes="180x180" href="/apple-touch-icon.png" />
<link rel="manifest" href="/site.webmanifest" />
<meta name="theme-color" content="<app bg hex>" />
```

---

## 8. Issue the TLS certificate

On the VPS, after the stack has been restarted with the new services in HTTP-only mode, issue the certificate:

```bash
cd /home/deploy/web-folders
docker compose exec certbot certbot certonly \
  --webroot -w /var/www/certbot \
  --email "$LETSENCRYPT_EMAIL" \
  --agree-tos --no-eff-email \
  -d <PRIMARY_DOMAIN>
```

Once the cert appears at `/etc/letsencrypt/live/<PRIMARY_DOMAIN>/`, the nginx cert-poll loop (default 300 s) will automatically switch the vhost from HTTP-only to the redirect + HTTPS templates. To activate it immediately, recreate nginx so its startup renderer sees the new certificate:

```bash
docker compose up -d --force-recreate nginx
```

---

## 9. First-time deployment on the VPS

If the images do not yet exist on the VPS (CI has not run yet), pull and start them manually:

```bash
cd /home/deploy/web-folders

# Load env
set -a && . .env && set +a

# Pull images (bypasses pull_policy: never in compose file)
docker pull ghcr.io/mordanov/<APP_ID>-backend:latest
docker pull ghcr.io/mordanov/<APP_ID>-frontend:latest   # if exists

# Start — db-password-sync runs automatically and creates the role/DB
docker compose up -d --no-deps \
  <APP_ID>-redis \        # if app uses Redis
  <APP_ID>-backend \
  <APP_ID>-worker \       # if app has a worker
  <APP_ID>-frontend

# Reload nginx to pick up the new vhost
docker compose exec nginx nginx -s reload
```

After the first successful CI build, future deployments are fully automated.

---

## 10. Verify

Run these checks before declaring the app live:

```bash
cd /home/deploy/web-folders

# All new services are running
docker compose ps <APP_ID>-backend <APP_ID>-frontend

# Backend health check returns 200
curl -sf https://<PRIMARY_DOMAIN><HEALTH_PATH> && echo OK

# TLS cert is valid and trusted
curl -sv https://<PRIMARY_DOMAIN> 2>&1 | grep -E "subject:|issuer:|SSL"

# nginx config is valid
docker compose exec nginx nginx -t
```

---

## Checklist

- [ ] `sites.yaml` — new entry added
- [ ] `nginx/templates/<APP_ID>-http.conf.template` — created
- [ ] `nginx/templates/<APP_ID>-http-redirect.conf.template` — created
- [ ] `nginx/templates/<APP_ID>-https.conf.template` — created
- [ ] `docker-compose.yaml` — Postgres vars added to `recipes-db` and `db-password-sync` (no default for the password)
- [ ] `docker-compose.yaml` — service definitions added
- [ ] No secret or password has a default value (`:?` only)
- [ ] `.github/workflows/deploy-vps.yml` — CI placeholder lines added for all `:?` variables
- [ ] `docker-compose.yaml` — domain vars added to `nginx.environment`
- [ ] `docker-compose.yaml` — services added to `nginx.depends_on`
- [ ] `.env.example` — new block added
- [ ] `.env` on VPS — real values filled in
- [ ] CI workflow template created and copied to app repo
- [ ] `ci-workflow-templates/README.md` — table row added
- [ ] `public/favicon.svg` — designed and committed
- [ ] `public/favicon-{16,32}.png`, `apple-touch-icon.png`, `icon-{192,512}.png` — generated and committed
- [ ] `public/site.webmanifest` — created
- [ ] `index.html` — favicon links updated
- [ ] TLS certificate issued
- [ ] Health check passes
