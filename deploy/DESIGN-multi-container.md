# Multi-container DigitalOcean droplet with nginx subdomain routing

## Goal
One droplet runs several independent Docker apps. Nginx is the only thing
exposed to the internet and routes by hostname:

    rjc.example.com   -> container rjc:5030
    blog.example.com  -> container blog:8080
    api.example.com   -> container api:3000

Adding an app = ship an image, add one nginx file, reload. No host ports per app.

## Architecture

    Internet
       |  80/443
    [DO Cloud Firewall]  allow 22 (your IP), 80, 443 only
       |
    [UFW on droplet]     same rules; 22 = limit
       |
    +------------------- droplet ---------------------------------+
    |  docker network "edge" (user-defined bridge)                |
    |                                                             |
    |   [nginx] --http--> [rjc:5030]   [blog:8080]   [api:3000]   |
    |     |  ^                 |            |             |       |
    |     |  +- TLS wildcard   +--- volumes (per-app named) ---+   |
    |     |     cert (certbot)                                    |
    |   publishes 80, 443 on host. Apps publish NOTHING.          |
    +-------------------------------------------------------------+

Key properties:
- Apps join the `edge` network and are reached by **container name** via
  Docker's embedded DNS. No host port collisions, no port bookkeeping.
- Only nginx binds host ports. Apps are unreachable except through nginx.
- Each app has its own compose project, env file, and named volumes, so
  deploying or breaking one doesn't touch the others.

## DNS
- Base domain `example.com` on DigitalOcean DNS (free).
- `A  *.example.com  -> <droplet IP>` (wildcard) plus `A example.com`.
- New subdomains then need no DNS change.

## TLS
- One wildcard cert for `*.example.com` + `example.com` via Let's Encrypt.
- Wildcards require the **DNS-01** challenge. Use certbot with the
  `certbot-dns-digitalocean` plugin and a DO API token scoped to DNS only.
- Run certbot as a container (`certbot/dns-digitalocean`) writing to
  `/opt/stack/certs`; a weekly cron/systemd timer runs `renew` then
  `docker exec nginx nginx -s reload`.
- nginx redirects all HTTP -> HTTPS, TLS 1.2+, HSTS.

## Droplet layout

    /opt/stack/
      compose.yml              # nginx + certbot, owns network "edge"
      nginx/
        nginx.conf
        conf.d/
          00-default.conf      # catch-all: return 444 for unknown hosts
          rjc.conf             # one file per app
          blog.conf
      certs/                   # letsencrypt state (chmod 700)
      apps/
        rjc/    compose.yml  .env (chmod 600)
        blog/   compose.yml  .env
        api/    compose.yml  .env

## Core compose (`/opt/stack/compose.yml`)

    services:
      nginx:
        image: nginx:1.27-alpine
        container_name: nginx
        restart: unless-stopped
        ports: ["80:80", "443:443"]
        volumes:
          - ./nginx/nginx.conf:/etc/nginx/nginx.conf:ro
          - ./nginx/conf.d:/etc/nginx/conf.d:ro
          - ./certs:/etc/letsencrypt:ro
        networks: [edge]
        mem_limit: 128m
        logging: {driver: json-file, options: {max-size: "10m", max-file: "3"}}
    networks:
      edge:
        name: edge

## Per-app compose (`/opt/stack/apps/rjc/compose.yml`)

    services:
      rjc:
        image: ronjohn4/rjc:latest
        container_name: rjc
        restart: unless-stopped
        env_file: .env
        volumes: [rjc-data:/data]
        networks: [edge]          # no "ports:" section
        mem_limit: 256m
        logging: {driver: json-file, options: {max-size: "10m", max-file: "3"}}
    volumes:
      rjc-data:
    networks:
      edge:
        external: true

## Per-app nginx file (`nginx/conf.d/rjc.conf`)

    server {
      listen 443 ssl;
      http2 on;
      server_name rjc.example.com;

      ssl_certificate     /etc/letsencrypt/live/example.com/fullchain.pem;
      ssl_certificate_key /etc/letsencrypt/live/example.com/privkey.pem;

      # Resolve at request time so nginx still starts if this app is down.
      resolver 127.0.0.11 valid=10s;
      set $upstream http://rjc:5030;

      location / {
        proxy_pass $upstream;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
        proxy_http_version 1.1;
        proxy_set_header Upgrade $http_upgrade;       # websockets
        proxy_set_header Connection $connection_upgrade;
      }
    }

`00-default.conf` holds the HTTP->HTTPS redirect, the `$connection_upgrade`
map, and a `default_server` on 443 that returns 444, so unknown or
IP-direct requests get nothing.

## Deploy flow per app
1. Build locally for `linux/<droplet arch>` (existing script checks this).
2. `docker save | gzip | ssh ... docker load` (existing script).
3. Write the app's `.env` (chmod 600), sync its `compose.yml`.
4. `docker compose -p <app> up -d` in `/opt/stack/apps/<app>`.
5. First deploy only: drop `<app>.conf` into `nginx/conf.d/`, then
   `docker exec nginx nginx -t && docker exec nginx nginx -s reload`.
   Failed `-t` = reload skipped, existing sites keep serving.
6. Smoke test: `curl -fsS https://<app>.example.com/health`.

Script changes needed: replace `docker run` with `docker compose up`, add
volume support, an optional migration command, and the nginx-conf step
driven by `APP_SUBDOMAIN` / `APP_PORT` in the app's env file.

## Security
- **Close ports 2375/2376** (currently open on your droplet). Unauthenticated
  Docker API = root on the box. Verify dockerd isn't listening on them.
- Firewall: DO Cloud Firewall in front, UFW as second layer; SSH limited to
  your IP if it's static, key-only (`PasswordAuthentication no`), no root
  login once a sudo user exists.
- Apps never publish host ports; databases (if any) live on a separate
  internal network (`internal: true`) shared only with their app.
- Run app containers as non-root, `read_only: true` where possible,
  `cap_drop: [ALL]`.
- Secrets: per-app `.env` at 600, never in images or git.
- Optional: fail2ban on sshd; unattended-upgrades for the host OS.

## Capacity and reliability
- Your droplet looks like ~1 GB RAM (systemd showed a 1008 task limit). Add
  2 GB swap, set `mem_limit` on every container, and budget roughly
  nginx 128m + ~256m per small app. Resize to 2 GB when you pass 3 apps.
- `restart: unless-stopped` everywhere; Docker enabled at boot.
- Log rotation set per container (above). Run `docker system prune -f`
  weekly for old images from repeated deploys.
- Backups: enable DO droplet backups/snapshots, plus a nightly tar of named
  volumes (e.g. SQLite) to DO Spaces or a snapshot. SQLite: use
  `sqlite3 .backup`, not a raw file copy.
- Monitoring: DO monitoring alerts (CPU, memory, disk) and a free uptime
  check (UptimeRobot) against each subdomain.

## Decisions to confirm
1. **Containerized nginx vs host nginx.** Your UFW already allows "Nginx
   Full", so nginx may already be installed on the host and holding 80/443.
   Containerized nginx can't start until that's stopped. Containerized is
   cleaner (everything in one stack); host nginx is fine if you'd rather keep it.
2. **Wildcard cert vs per-subdomain certs.** Wildcard = one cert, no
   per-app issuance, needs DO DNS and an API token. Per-subdomain uses
   HTTP-01 and no token, but needs a certbot run for every new app.
3. **Hand-written conf per app vs auto-discovery** (`nginx-proxy` +
   `acme-companion` reading `VIRTUAL_HOST` labels). Auto-discovery means
   zero nginx edits per app but is less transparent. Default here: explicit files.
4. **Migrating `rjc`.** It currently runs from `deploy2/` on port 5030. Move
   it under `edge` without publishing the port and keep the `rjc-data` volume.
