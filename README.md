# MakePtero

**MakePtero** is a fresh-VPS installer that prepares a Pterodactyl Panel, Docker, the Wings binary, and a Cloudflare Tunnel connector.

The installer is intentionally conservative: it refuses an existing Pterodactyl installation and refuses container environments that do not provide a normal systemd host.

## Current release

- MakePtero: `2.0.0`
- Target: **Ubuntu 24.04 LTS**
- Panel: latest stable Pterodactyl **1.x** release
- Wings: latest official Wings release
- Web server: Nginx
- Database: MariaDB
- Cache/queue: Redis
- Container runtime: Docker Engine from Docker's official APT repository
- Tunnel: `cloudflared` from Cloudflare's official APT repository
- Tunnel transport: HTTP/2 (useful when outbound UDP/QUIC is blocked)

Pterodactyl 2.0 is currently documented as open beta, so this installer targets the stable 1.x line rather than installing the beta. Check the official docs before using this in production.

## Repository layout

```text
makeptero/
├── index.sh       # Main Bash installer, served at /
├── vercel.json    # Serves the script as plain text
└── README.md      # Setup, safety, and troubleshooting
```

## Deploy to Vercel

1. Create a GitHub repository named `makeptero`.
2. Upload `index.sh`, `vercel.json`, and `README.md` to the repository root.
3. Import the repository into Vercel.
4. Use the default project settings; no build command is required for this static project.
5. Deploy and confirm that `https://YOUR-PROJECT.vercel.app/` displays the Bash script beginning with `#!/usr/bin/env bash`.
6. Confirm that `https://YOUR-PROJECT.vercel.app/index.sh` also returns the plain-text script.
7. If your Vercel project name is not `makeptero`, update the commands in this README and the final instructions printed by `index.sh`.

## Before running

Use a **new, empty Ubuntu 24.04 LTS VPS** with:

- KVM/QEMU, VMware, Hyper-V, or dedicated hardware.
- At least 4 GiB RAM recommended for a combined Panel + Wings host.
- At least 20 GiB free disk; game files and backups need much more.
- Root access.
- A domain managed by Cloudflare.
- Two hostnames, for example:
  - `panel.example.com`
  - `node1.example.com`

The script does not wipe the disk, but it installs and configures Nginx, MariaDB, Redis, PHP-FPM, Docker, Wings, and cloudflared. It refuses to continue if it detects an existing Pterodactyl directory/service or an existing custom Nginx site.

**Do not run this on GitHub Codespaces, WSL, a Docker container, or a restricted LXC/OpenVZ container.** A normal KVM VPS is the recommended choice. Your earlier `systemd is not running in this container` error is exactly the type of environment this check is designed to stop.

## Cloudflare setup

1. Sign in to Cloudflare and add/activate your domain.
2. Open **Networking → Tunnels** and create a named tunnel.
3. Copy the connector token from the dashboard. Keep it private.
4. Run the installer below and paste the token when prompted.
5. After the connector becomes Healthy, add two **Published application** routes to that tunnel:

| Public hostname | Service URL |
|---|---|
| `panel.example.com` | `http://localhost:80` |
| `node1.example.com` | `http://localhost:8080` |

Replace the sample hostnames with the exact ones entered into the installer.

Cloudflare creates the corresponding DNS records for published application routes. Do not enable "Disable TLS certificate verification" for these HTTP origin services; the origin is plain HTTP on loopback.

## Install

Log in to the new VPS as root (or run `sudo -i`) and execute:

```bash
bash <(curl -fsSL https://makeptero.vercel.app)
```

The script will ask for:

1. Confirmation that this is a new, empty VPS (`INSTALL-FRESH`).
2. The full Panel hostname.
3. The full Node hostname.
4. The Cloudflare Tunnel connector token (input is hidden).

It then:

- Updates Ubuntu packages.
- Installs PHP 8.3 and required extensions.
- Installs MariaDB and Redis.
- Installs Composer 2.
- Installs the latest stable Pterodactyl Panel 1.x release.
- Creates a dedicated database and random database password.
- Runs Composer, creates the application key, migrates/seeds the database.
- Prompts you to create the first Panel administrator account.
- Configures Nginx on local port 80.
- Enables the Pterodactyl queue worker and scheduler.
- Installs Docker Engine.
- Downloads the official Wings binary.
- Installs and starts cloudflared as a system service, forcing HTTP/2.
- Saves private setup metadata in `/etc/makeptero.conf` with root-only permissions.

The script does **not** create the Pterodactyl Node automatically because the Panel must first generate a unique node ID and secret token.

## Finish Wings setup

After the Panel opens:

1. Sign in at `https://panel.example.com`.
2. Open **Admin → Locations → Create New**. Example: short code `ma`, description `Main VPS`.
3. Open **Admin → Nodes → Create New**.
4. Set the FQDN to `node1.example.com`.
5. Set **Communicate Over SSL** to **Use SSL Connection**.
6. Set **Behind Proxy** to **Behind Proxy**. This is essential because Cloudflare terminates HTTPS and forwards HTTP to local Wings.
7. Set **Daemon Port** to `443` (the public HTTPS port used by the Tunnel).
8. Set **Daemon SFTP Port** to `2022`.
9. Set memory and disk limits realistically; leave capacity for Ubuntu, Panel, Docker, and backups.
10. Save the Node, open its **Configuration** tab, and use **Generate Token**.

Then return to the VPS and run:

```bash
bash <(curl -fsSL https://makeptero.vercel.app) --configure-wings
```

Enter the Node ID and the token from the Panel's generated auto-deploy command when prompted. The token input is hidden. The script runs `wings configure`, creates the systemd service, and starts Wings.

Do not post the token or `/etc/pterodactyl/config.yml` publicly. They contain credentials.

## Check services

```bash
bash <(curl -fsSL https://makeptero.vercel.app) --status
```

Expected active services after Wings is configured:

- `nginx`
- `php8.3-fpm`
- `mariadb`
- `redis-server`
- `pteroq`
- `docker`
- `cloudflared`
- `wings`

Useful logs:

```bash
journalctl -u cloudflared -n 60 --no-pager
journalctl -u wings -n 60 --no-pager
journalctl -u pteroq -n 60 --no-pager
tail -n 60 /var/log/nginx/pterodactyl-error.log
```

## Important network limitations

Cloudflare Tunnel is suitable for the Panel website and the Wings HTTP API. It is **not** a general-purpose game-port or SFTP tunnel on the standard Free plan.

- Panel: public HTTPS through Tunnel → local `80/tcp`.
- Wings API: public HTTPS through Tunnel → local `8080/tcp`.
- SFTP: direct connection to the VPS on `2022/tcp`.
- Game servers: players connect directly to the VPS public IP or DNS-only hostname on the allocations you assign.
- Open the required TCP/UDP game allocations in both the VPS firewall and the hosting provider firewall.
- Use a real reachable public IP for node allocations; do not use `127.0.0.1`.
- If your VPS has no public IP and you have no separate game-traffic proxy, the Panel can still load but players will not be able to reach game servers directly.

Do not blindly enable UFW from a remote session; first allow your SSH port or you may lock yourself out.

## Safety and recovery notes

- Fresh install only. This project is not an upgrade or repair tool.
- Never run the install mode on a VPS that already contains Panel/Wings data.
- Keep an off-server backup of `/var/www/pterodactyl/.env`, especially `APP_KEY`.
- Keep the generated database password in a password manager.
- Rotate the Cloudflare Tunnel token if it is ever exposed.
- Rotate any Pterodactyl node tokens or API credentials that were pasted into chats, screenshots, logs, or public repositories.
- The script logs installation output to `/var/log/makeptero-install.log`; protect that file as root-only.
- Test on a disposable VPS before using it for production servers.

## Official documentation

- [Pterodactyl 1.x Panel installation](https://docs.pterodactyl.io/v1/panel/getting-started)
- [Pterodactyl 1.x Wings installation](https://docs.pterodactyl.io/v1/wings/installing)
- [Pterodactyl reverse proxy configuration](https://docs.pterodactyl.io/v1/panel/additional-configuration)
- [Pterodactyl Wings configuration](https://docs.pterodactyl.io/v1/wings/configuration)
- [Cloudflare Tunnel quick start](https://developers.cloudflare.com/tunnel/get-started/)
- [Cloudflare cloudflared service](https://developers.cloudflare.com/tunnel/features/locally-managed-tunnels/as-a-service/linux/)
- [Cloudflare cloudflared APT installation](https://developers.cloudflare.com/tunnel/features/locally-managed-tunnels/create-local-tunnel/)
- [Docker Engine on Ubuntu](https://docs.docker.com/engine/install/ubuntu/)
