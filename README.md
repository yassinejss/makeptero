# MakePtero

**MakePtero** is a Bash installer and maintenance menu for a self-hosted Pterodactyl Panel + Wings node. It installs the stable Pterodactyl Panel 1.x line, configures the web stack, prepares Docker and Wings, and can reuse an already-running Cloudflare Tunnel.

> **Release:** 2.2.0  
> **Supported OS:** Ubuntu 24.04 LTS (amd64 and arm64)  
> **Status:** Community installer. Test on a disposable VPS before production use.

Pterodactyl 2.0 is still documented as an open beta; MakePtero targets the stable 1.x Panel line. Check the official Pterodactyl documentation before production upgrades.

## Features

- Numbered interactive terminal menu.
- Fresh Panel installer and guarded resume mode.
- Wings setup and explicit reconfiguration with a protected backup.
- Reuses a healthy Docker daemon and an already-active Cloudflare Tunnel.
- Docker bridge / published-port smoke test using a temporary container.
- Service status, local Panel/Wings HTTP probes, diagnostics and log viewer.
- Preflight checks for OS, virtualization, systemd, resources, MariaDB conflicts and Docker.
- Composer installer SHA-384 signature verification.
- Restrictive permissions for Panel environment and Wings configuration files.
- Bash syntax, ShellCheck and menu smoke-test workflow in GitHub Actions.

## Requirements

- Ubuntu 24.04 LTS, amd64 or arm64.
- Root access and systemd running as PID 1.
- At least 3 GiB detected RAM (4 GiB or more recommended).
- At least 20 GiB free disk; game files and backups require significantly more.
- A domain and Cloudflare Tunnel for the Panel and Wings HTTP API.
- Two different hostnames, for example `panel.example.com` and `node1.example.com`.

### Virtualization

KVM/QEMU or dedicated hardware is the recommended deployment target.

LXC is conditionally allowed only when cgroup v2, keyctl and a usable Docker daemon are available. For LXC, install/enable Docker inside the container and ask the VPS provider to enable the required nesting, keyctl, cgroup and device permissions before running MakePtero. The installer then tries a temporary nginx container and checks localhost port publishing.

Passing that smoke test is **not** proof that every game image, UDP allocation, firewall rule, SFTP connection or provider network feature will work. Test an actual disposable game server before using the node for other users. OpenVZ, Docker/Podman containers and WSL are refused.

## Install

Run as root on a new VPS:

```bash
bash <(curl -fsSL https://makeptero.vercel.app)
```

The command opens the numbered menu:

| Number | Action |
|---:|---|
| 1 | Fresh Panel installation |
| 2 | Resume an interrupted install after Panel files and APP_KEY are present |
| 3 | Configure or reconfigure Wings (backs up existing config first) |
| 4 | Health check and diagnostics |
| 5 | Docker bridge and published-port test |
| 6 | View service logs |
| 7 | Help |
| 0 | Exit |

The installer asks for an explicit `INSTALL-FRESH` confirmation, Panel hostname and Node hostname. If a Cloudflare Tunnel service is already active, it is reused without replacing its service file or token. Otherwise, the installer asks for a connector token using hidden input.

### What fresh install does

1. Refreshes Ubuntu package indexes and installs the required packages (it does not run a full unattended `apt-get upgrade`).
2. Installs PHP 8.3, Nginx, MariaDB, Redis and Composer.
3. Verifies the Composer installer signature before executing it.
4. Installs or reuses Docker and checks bridge networking with a temporary nginx container.
5. Downloads the official Wings binary.
6. Downloads the stable Pterodactyl Panel 1.x release, installs PHP dependencies, generates an APP_KEY, migrates the database and prompts for the first admin account.
7. Configures Nginx on local HTTP port 80, the queue worker and scheduler.
8. Reuses an active Cloudflare Tunnel or installs a connector if one is not already active.
9. Stores installer state and database credentials in root-only `/etc/makeptero.conf`.

The installer refuses existing Panel/Wings paths, existing Pterodactyl services, conflicting custom Nginx sites, an existing MakePtero state file, and a conflicting MariaDB database/user. It will not erase disks or automatically overwrite an existing Pterodactyl installation.

## Cloudflare Tunnel and Node settings

MakePtero does not edit Published Application routes in your Cloudflare dashboard. Add these routes manually to the same active tunnel after installation:

| Public hostname | Tunnel service |
|---|---|
| `panel.example.com` | `http://localhost:80` |
| `node1.example.com` | `http://localhost:443` |

The Node route uses local **HTTP** because Wings is behind Cloudflare and its own API TLS is disabled. The public request is HTTPS at Cloudflare. Keep the tunnel origin protocol set to HTTP; do not select HTTPS for a plain-HTTP Wings listener.

Create the Node in **Admin → Locations**, then **Admin → Nodes**:

| Node setting | Value |
|---|---|
| FQDN | `node1.example.com` |
| Communicate Over SSL | Use SSL Connection |
| Behind Proxy | Behind Proxy |
| Daemon Port | `443` |
| Daemon SFTP Port | `2022` |

These values must agree with your Cloudflare route and the Wings `api.port` in `/etc/pterodactyl/config.yml`. If you choose a different Daemon Port, point the Tunnel route at that local port and keep all three values consistent.

After saving the Node, open its Configuration tab and generate the auto-deploy token. Keep that token private. Then run:

```bash
bash <(curl -fsSL https://makeptero.vercel.app) --configure-wings
```

Enter the numeric Node ID and paste the generated token at the hidden prompt. The reconfiguration path asks for `RECONFIGURE-WINGS` before replacing an existing config and stores a protected backup under `/var/backups/makeptero/wings/`. Never publish `/etc/pterodactyl/config.yml`; it contains credentials.

## Commands

All commands can be run without opening the menu:

```bash
# Numbered menu
bash <(curl -fsSL https://makeptero.vercel.app)

# Health checks and local/public endpoint tests
bash <(curl -fsSL https://makeptero.vercel.app) --doctor

# Service states and HTTP probes
bash <(curl -fsSL https://makeptero.vercel.app) --status

# Docker network smoke test
bash <(curl -fsSL https://makeptero.vercel.app) --docker-test

# Service log viewer
bash <(curl -fsSL https://makeptero.vercel.app) --logs

# Resume interrupted setup (only when Panel files and APP_KEY are complete)
bash <(curl -fsSL https://makeptero.vercel.app) --resume

# Help
bash <(curl -fsSL https://makeptero.vercel.app) --help
```

## Network limitations

A normal Cloudflare Tunnel is suitable for the Panel web interface and Wings HTTP API. It does not automatically expose ordinary game allocations or the SFTP listener as public game ports.

- Panel web interface: Cloudflare Tunnel → local `80/tcp`.
- Wings API: Cloudflare Tunnel → local API port (default instructions here use `443/tcp`).
- SFTP: direct reachable address → `2022/tcp`.
- Game servers: direct reachable public IP/IPv6 or a separate game-traffic proxy → the assigned TCP/UDP allocations.

Allow the required SFTP and game ports in both the VPS/provider firewall and the guest firewall, where applicable. Use a reachable node allocation IP, not `127.0.0.1`. If the VPS has no public address and there is no suitable game-traffic proxy, the Panel can load while players still cannot connect to hosted servers.

Do not blindly enable UFW over SSH. First confirm the SSH port is allowed or you may lock yourself out.

## Diagnostics and recovery

```bash
systemctl is-active nginx php8.3-fpm mariadb redis-server pteroq docker cloudflared wings
journalctl -u wings -n 80 --no-pager
journalctl -u cloudflared -n 80 --no-pager
journalctl -u pteroq -n 80 --no-pager
tail -n 80 /var/log/nginx/pterodactyl-error.log
```

An unauthenticated `HTTP 401` from the Wings root endpoint can be normal: it means the HTTP API answered but requires authentication. It does not, by itself, prove that the Panel heartbeat, SFTP or game-server networking works.

Before a production change, back up the Panel database and `/var/www/pterodactyl/.env` (especially `APP_KEY`). Keep an off-server backup. The installer log is `/var/log/makeptero-install.log`; it is intended to be root-readable.

## CI validation

Every push and pull request to `main` runs:

- `bash -n index.sh`
- `shellcheck --severity=error index.sh`
- Help-output checks
- A smoke test that opens the numbered menu and exits using option `0`

These automated checks validate the shell script and menu flow; they do not replace a full test on each supported virtualization provider.

## Official documentation

- [Pterodactyl Panel documentation](https://docs.pterodactyl.io/v1/panel/getting-started)
- [Pterodactyl Wings installation](https://docs.pterodactyl.io/v1/wings/installing)
- [Pterodactyl Wings configuration](https://docs.pterodactyl.io/v1/wings/configuration)
- [Pterodactyl reverse-proxy configuration](https://docs.pterodactyl.io/v1/panel/additional-configuration)
- [Cloudflare Tunnel published application routes](https://developers.cloudflare.com/tunnel/routing/)
- [Docker Engine installation on Ubuntu](https://docs.docker.com/engine/install/ubuntu/)
