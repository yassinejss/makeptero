#!/usr/bin/env bash
# MakePtero - fresh Ubuntu 24.04 installer for Pterodactyl Panel + Wings + Cloudflare Tunnel
# Project: https://makeptero.vercel.app
# This script intentionally refuses existing Pterodactyl installations and containers.

set -Eeuo pipefail
IFS=$'\n\t'
MAKEPTERO_VERSION="2.2.0"
PANEL_DIR="/var/www/pterodactyl"
WINGS_DIR="/etc/pterodactyl"
STATE_FILE="/etc/makeptero.conf"
LOG_FILE="/var/log/makeptero-install.log"
BACKUP_DIR="/var/backups/makeptero"

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; CYAN='\033[0;36m'; RESET='\033[0m'

log()  { printf "${CYAN}[MakePtero]${RESET} %s\n" "$*"; }
ok()   { printf "${GREEN}[  OK  ]${RESET} %s\n" "$*"; }
warn() { printf "${YELLOW}[ WARN ]${RESET} %s\n" "$*"; }
die()  { printf "${RED}[ERROR ]${RESET} %s\n" "$*" >&2; exit 1; }

on_error() {
    local rc=$?
    printf "\n${RED}[ERROR]${RESET} Installation stopped at line %s (exit %s).\n" "${BASH_LINENO[0]:-unknown}" "$rc" >&2
    printf "Log file: %s\n" "$LOG_FILE" >&2
    exit "$rc"
}
trap on_error ERR

banner() {
cat <<'EOF'
 __  __       _        ____  _                    _
|  \/  | __ _| | _____|  _ \| |_ ___ _ __ ___   / \
| |\/| |/ _` | |/ / _ \ |_) | __/ _ \ '__/ _ \ / _ \
| |  | | (_| |   <  __/  __/| ||  __/ | |  __// ___ \
|_|  |_|\__,_|_|\_\___|_|    \__\___|_|  \___/_/   \_\
                 PTERODACTYL INSTALL & MANAGEMENT
EOF
printf "MakePtero %s | Panel + Wings + Cloudflare Tunnel\n\n" "$MAKEPTERO_VERSION"
}

require_root() {
    [[ $EUID -eq 0 ]] || die "Run as root: sudo -i, then run the MakePtero command again."
}

require_systemd() {
    [[ "$(ps -p 1 -o comm= | tr -d ' ')" == "systemd" ]] || die "systemd is not PID 1. This looks like a container/Codespace/WSL shell, not a full VPS. Use a KVM VPS or dedicated server."
    command -v systemctl >/dev/null 2>&1 || die "systemctl is unavailable."
    systemctl is-system-running >/dev/null 2>&1 || {
        local state
        state="$(systemctl is-system-running 2>/dev/null || true)"
        [[ "$state" == "degraded" ]] || die "systemd is not fully operational (state: ${state:-unknown})."
        warn "systemd reports degraded; continuing after basic checks."
    }
}

check_os() {
    [[ -r /etc/os-release ]] || die "Cannot identify Linux distribution."
    # shellcheck disable=SC1091
    local ID VERSION_ID VERSION_CODENAME PRETTY_NAME VERSION
    source /etc/os-release
    [[ "${ID:-}" == "ubuntu" && "${VERSION_ID:-}" == "24.04" ]] || die "This release currently supports Ubuntu 24.04 LTS only. Detected: ${PRETTY_NAME:-unknown}. Install a fresh Ubuntu 24.04 VPS."
    [[ "$(dpkg --print-architecture)" == "amd64" || "$(dpkg --print-architecture)" == "arm64" ]] || die "Only amd64 and arm64 are supported."
    ok "Operating system: Ubuntu 24.04 ${VERSION_CODENAME:-noble} ($(dpkg --print-architecture))"
}

check_virtualization() {
    [[ ! -e /.dockerenv && ! -e /run/.containerenv ]] || die "Nested Docker/Podman container detected."
    local virt
    virt="$(systemd-detect-virt 2>/dev/null || echo unknown)"
    case "$virt" in
        lxc)
            log "LXC detected. Verifying required nested-container features..."
            [[ "$(stat -fc %T /sys/fs/cgroup 2>/dev/null)" == "cgroup2fs" ]] || die "LXC requires cgroup v2."
            command -v keyctl >/dev/null 2>&1 || die "LXC requires keyutils/keyctl."
            keyctl show >/dev/null 2>&1 || die "LXC keyctl access is unavailable. Ask the provider to enable keyctl."
            command -v docker >/dev/null 2>&1 || die "Docker must already be installed and working before installing in LXC."
            docker info >/dev/null 2>&1 || die "Docker daemon is not usable inside this LXC."
            ok "LXC checks passed. Wings still requires an actual startup and node-heartbeat test."
            ;;
        openvz|docker|podman|container|wsl)
            die "Unsupported virtualization: $virt. Only verified LXC is conditionally allowed."
            ;;
        *) ok "Virtualization: $virt" ;;
    esac
}

check_capacity() {
    local ram_gb disk_gb
    ram_gb=$(( $(awk '/MemTotal/ {print $2}' /proc/meminfo) / 1024 / 1024 ))
    disk_gb=$(df -BG / | awk 'NR==2 {gsub(/G/,"",$4); print $4}')
    (( ram_gb >= 3 )) || die "Only ${ram_gb} GiB RAM detected. Use at least 4 GiB for a combined Panel + Wings host."
    (( disk_gb >= 20 )) || die "Only ${disk_gb} GiB free disk space detected. At least 20 GiB free is required; more is recommended for game servers."
    ok "Capacity check: ${ram_gb} GiB RAM, ${disk_gb} GiB free disk"
}

check_fresh_vps() {
    [[ ! -e "$PANEL_DIR" ]] || die "$PANEL_DIR already exists. Fresh install only."
    [[ ! -e "$WINGS_DIR" ]] || die "$WINGS_DIR already exists. Existing Wings configuration detected."
    [[ ! -e /etc/systemd/system/wings.service ]] || die "A Wings service already exists."
    [[ ! -e /etc/systemd/system/pteroq.service ]] || die "A Pterodactyl queue service already exists."
    if compgen -G "/etc/nginx/sites-enabled/*" >/dev/null; then
        local enabled
        enabled="$(find /etc/nginx/sites-enabled -mindepth 1 -maxdepth 1 -printf '%f ' 2>/dev/null || true)"
        [[ -z "$enabled" || "$enabled" == "default" ]] || die "Nginx already has enabled sites ($enabled)."
    fi
    if systemctl list-unit-files --type=service 2>/dev/null | grep -Eq '^(wings|pteroq)\.service'; then
        die "A Pterodactyl Wings/queue service already exists."
    fi
    [[ ! -e "$STATE_FILE" ]] || die "$STATE_FILE already exists. Use the recovery options or inspect it before attempting a fresh install."
    if command -v mariadb >/dev/null 2>&1 && systemctl is-active --quiet mariadb; then
        local existing_panel_db existing_user_count
        existing_panel_db="$(mariadb -NBe "SELECT SCHEMA_NAME FROM INFORMATION_SCHEMA.SCHEMATA WHERE SCHEMA_NAME='panel'" 2>/dev/null)" || die "Could not inspect MariaDB safely. Check root socket authentication before installing."
        [[ "$existing_panel_db" != "panel" ]] || die "A database named 'panel' already exists. Refusing to reuse or overwrite it."
        existing_user_count="$(mariadb -NBe "SELECT COUNT(*) FROM mysql.user WHERE User='pterodactyl' AND Host='127.0.0.1'" 2>/dev/null)" || die "Could not inspect MariaDB accounts safely."
        [[ "$existing_user_count" =~ ^[0-9]+$ ]] || die "MariaDB returned an unexpected account count."
        (( existing_user_count == 0 )) || die "The MariaDB account pterodactyl@127.0.0.1 already exists. Inspect the existing database before installing."
    fi
    if systemctl is-active --quiet cloudflared; then
        ok "Existing Cloudflare Tunnel detected; it will be preserved and reused."
    elif systemctl list-unit-files --type=service 2>/dev/null | grep -q '^cloudflared\.service'; then
        die "A cloudflared service exists but is not active. Fix it first; installer will not overwrite it."
    fi
}

valid_host() {
    local h="$1"
    [[ "$h" =~ ^([a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\.)+[a-zA-Z]{2,}$ ]]
}

apt_install_base() {
    export DEBIAN_FRONTEND=noninteractive
    log "Refreshing Ubuntu package indexes and installing required packages..."
    apt-get update
    apt-get install -y ca-certificates curl gnupg openssl tar unzip git jq lsb-release \
        nginx mariadb-server redis-server \
        php8.3 php8.3-cli php8.3-common php8.3-gd php8.3-mysql php8.3-mbstring \
        php8.3-bcmath php8.3-xml php8.3-fpm php8.3-curl php8.3-zip php8.3-intl \
        php8.3-redis
    systemctl enable --now mariadb redis-server php8.3-fpm nginx
    ok "Base services and PHP 8.3 installed"
}

install_composer() {
    if ! command -v composer >/dev/null 2>&1; then
        log "Installing Composer 2..."
        local expected_sig actual_sig
        expected_sig="$(curl -fsSL https://composer.github.io/installer.sig)"
        curl -fsSL https://getcomposer.org/installer -o /tmp/composer-setup.php
        actual_sig="$(php -r "echo hash_file('sha384', '/tmp/composer-setup.php');")"
        if [[ ! "$expected_sig" =~ ^[a-f0-9]{96}$ || "$actual_sig" != "$expected_sig" ]]; then
            rm -f /tmp/composer-setup.php
            die "Composer installer signature verification failed. No Composer installer was executed."
        fi
        php /tmp/composer-setup.php --install-dir=/usr/local/bin --filename=composer
        rm -f /tmp/composer-setup.php
    fi
    composer --version | head -n1
}

install_docker() {
    if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
        ok "Existing Docker daemon is healthy; reusing it without replacing packages."
        return
    fi
    log "Installing Docker Engine from Docker's official Ubuntu repository..."
    install -m 0755 -d /etc/apt/keyrings
    curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
    chmod a+r /etc/apt/keyrings/docker.asc
    cat > /etc/apt/sources.list.d/docker.sources <<EOF
Types: deb
URIs: https://download.docker.com/linux/ubuntu
Suites: noble
Components: stable
Architectures: $(dpkg --print-architecture)
Signed-By: /etc/apt/keyrings/docker.asc
EOF
    apt-get update
    apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
    systemctl enable --now docker
    docker info >/dev/null
    ok "Docker Engine installed and running"
}

check_docker_networking() {
    command -v docker >/dev/null 2>&1 || die "Docker is not installed."
    docker info >/dev/null 2>&1 || die "Docker daemon is not responding."
    command -v curl >/dev/null 2>&1 || die "curl is required for the Docker network test."

    local test_name="makeptero-netcheck-$(date +%s)-$RANDOM" test_port="" code="000" attempt
    for attempt in 1 2 3 4 5; do
        test_port="$(shuf -i 24000-45000 -n 1)"
        if ! ss -lntH 2>/dev/null | awk '{print $4}' | grep -Eq "[:.]$test_port$"; then
            break
        fi
        test_port=""
    done
    [[ -n "$test_port" ]] || die "Could not find a free temporary port for the Docker test."

    log "Testing Docker bridge networking and published ports with a temporary nginx container..."
    if ! docker run -d --name "$test_name" -p "127.0.0.1:$test_port:80" nginx:alpine >/dev/null; then
        docker rm -f "$test_name" >/dev/null 2>&1 || true
        die "Docker could not start the temporary test container. Check LXC nesting, cgroups, bridge networking and provider firewall."
    fi

    for attempt in $(seq 1 20); do
        code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 2 "http://127.0.0.1:$test_port/" 2>/dev/null || true)"
        [[ "$code" == "200" ]] && break
        sleep 1
    done
    docker rm -f "$test_name" >/dev/null 2>&1 || true

    [[ "$code" == "200" ]] || die "Docker container started but host port publishing did not return HTTP 200. Wings/game server networking is not verified."
    ok "Docker bridge and host port publishing test passed (temporary container removed)."
}

install_cloudflared() {
    if command -v cloudflared >/dev/null 2>&1; then
        ok "Existing cloudflared binary found; reusing it."
        return
    fi
    log "Installing cloudflared from Cloudflare's official APT repository..."
    install -d -m 0755 /usr/share/keyrings
    curl -fsSL https://pkg.cloudflare.com/cloudflare-main.gpg \
        | tee /usr/share/keyrings/cloudflare-main.gpg >/dev/null
    echo "deb [signed-by=/usr/share/keyrings/cloudflare-main.gpg] https://pkg.cloudflare.com/cloudflared any main" \
        > /etc/apt/sources.list.d/cloudflared.list
    apt-get update
    apt-get install -y cloudflared
    cloudflared --version
}

install_wings_binary() {
    local arch
    case "$(uname -m)" in
        x86_64) arch="amd64" ;;
        aarch64|arm64) arch="arm64" ;;
        *) die "Unsupported CPU architecture for Wings: $(uname -m)" ;;
    esac
    curl -fL --retry 3 --retry-delay 2 \
        -o /usr/local/bin/wings \
        "https://github.com/pterodactyl/wings/releases/latest/download/wings_linux_${arch}"
    chmod 0755 /usr/local/bin/wings
    /usr/local/bin/wings version || true
    ok "Wings binary downloaded. It will be configured after you create a Node in the Panel."
}

set_env() {
    local key="$1" value="$2"
    if grep -qE "^${key}=" .env; then
        sed -i "s|^${key}=.*|${key}=${value}|" .env
    else
        printf '%s=%s\n' "$key" "$value" >> .env
    fi
}

install_panel() {
    local panel_host="$1" db_pass="$2"
    log "Creating MariaDB database and dedicated database user..."
    mariadb -u root <<SQL
CREATE DATABASE panel CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
CREATE USER 'pterodactyl'@'127.0.0.1' IDENTIFIED BY '${db_pass}';
GRANT ALL PRIVILEGES ON panel.* TO 'pterodactyl'@'127.0.0.1';
FLUSH PRIVILEGES;
SQL

    log "Downloading the latest stable Pterodactyl Panel 1.x release..."
    install -d -m 0755 "$PANEL_DIR"
    curl -fL --retry 3 --retry-delay 2 \
        -o /tmp/pterodactyl-panel.tar.gz \
        https://github.com/pterodactyl/panel/releases/latest/download/panel.tar.gz
    tar -xzf /tmp/pterodactyl-panel.tar.gz -C "$PANEL_DIR"
    rm -f /tmp/pterodactyl-panel.tar.gz
    cd "$PANEL_DIR"

    cp .env.example .env
    chmod 600 .env
    set_env APP_ENV production
    set_env APP_DEBUG false
    set_env APP_URL "https://${panel_host}"
    set_env DB_CONNECTION mysql
    set_env DB_HOST 127.0.0.1
    set_env DB_PORT 3306
    set_env DB_DATABASE panel
    set_env DB_USERNAME pterodactyl
    set_env DB_PASSWORD "$db_pass"
    set_env CACHE_DRIVER redis
    set_env SESSION_DRIVER redis
    set_env QUEUE_CONNECTION redis
    set_env REDIS_HOST 127.0.0.1
    set_env REDIS_PASSWORD null
    set_env REDIS_PORT 6379
    set_env TRUSTED_PROXIES 127.0.0.1,::1
    set_env SESSION_SECURE_COOKIE true

    log "Installing PHP dependencies. This may take several minutes..."
    COMPOSER_ALLOW_SUPERUSER=1 composer install --no-dev --optimize-autoloader --no-interaction
    composer check-platform-reqs --no-dev
    php artisan key:generate --force
    php artisan migrate --seed --force

    chown -R www-data:www-data "$PANEL_DIR"
    chmod -R 755 "$PANEL_DIR/storage" "$PANEL_DIR/bootstrap/cache"
    chmod 640 "$PANEL_DIR/.env"

    log "Creating the first Panel administrator account..."
    printf "\nEnter the administrator details when prompted by Pterodactyl.\n"
    php artisan p:user:make

    # Keep all runtime-generated files owned by the web server.
    chown -R www-data:www-data "$PANEL_DIR"
    chmod 640 "$PANEL_DIR/.env"
    ok "Pterodactyl Panel files, database, migrations and admin account are ready"
}

configure_nginx() {
    local panel_host="$1"
    log "Configuring Nginx for the Cloudflare Tunnel origin (HTTP localhost:80)..."
    install -d -m 0755 /etc/nginx/sites-available /etc/nginx/sites-enabled
    rm -f /etc/nginx/sites-enabled/default
    cat > /etc/nginx/sites-available/pterodactyl.conf <<EOF
server {
    listen 80;
    listen [::]:80;
    server_name ${panel_host};

    root /var/www/pterodactyl/public;
    index index.php;

    client_max_body_size 100m;
    client_body_timeout 120s;
    sendfile off;

    access_log /var/log/nginx/pterodactyl-access.log;
    error_log  /var/log/nginx/pterodactyl-error.log;

    location / {
        try_files \$uri \$uri/ /index.php?\$query_string;
    }

    location ~ \.php\$ {
        fastcgi_split_path_info ^(.+\.php)(/.+)\$;
        fastcgi_pass unix:/run/php/php8.3-fpm.sock;
        fastcgi_index index.php;
        include fastcgi_params;
        fastcgi_param SCRIPT_FILENAME \$document_root\$fastcgi_script_name;
        fastcgi_param HTTP_PROXY "";
        fastcgi_intercept_errors off;
        fastcgi_buffer_size 16k;
        fastcgi_buffers 4 16k;
        fastcgi_connect_timeout 300;
        fastcgi_send_timeout 300;
        fastcgi_read_timeout 300;
    }

    location ~ /\.ht {
        deny all;
    }
}
EOF
    ln -sfn /etc/nginx/sites-available/pterodactyl.conf /etc/nginx/sites-enabled/pterodactyl.conf
    nginx -t
    systemctl enable --now nginx
    systemctl reload nginx
    cd "$PANEL_DIR"
    php artisan config:clear
    php artisan cache:clear
    php artisan view:clear
    ok "Nginx is configured and serving the Panel locally on port 80"
}

configure_queue_and_cron() {
    cat > /etc/systemd/system/pteroq.service <<'EOF'
[Unit]
Description=Pterodactyl Queue Worker
After=redis-server.service
Wants=redis-server.service
StartLimitIntervalSec=180
StartLimitBurst=30

[Service]
User=www-data
Group=www-data
WorkingDirectory=/var/www/pterodactyl
Restart=always
ExecStart=/usr/bin/php /var/www/pterodactyl/artisan queue:work --queue=high,standard,low --sleep=3 --tries=3
RestartSec=5s

[Install]
WantedBy=multi-user.target
EOF
    local cron_line="* * * * * php /var/www/pterodactyl/artisan schedule:run >> /dev/null 2>&1"
    (crontab -l 2>/dev/null | grep -Fv "$cron_line" || true; echo "$cron_line") | crontab -
    systemctl daemon-reload
    systemctl enable --now pteroq
    ok "Queue worker and scheduler enabled"
}

install_tunnel() {
    local token="${1:-}"
    if systemctl is-active --quiet cloudflared; then
        ok "Existing Cloudflare Tunnel is active; preserving its service and token."
        return
    fi
    [[ -n "$token" ]] || die "No active Cloudflare Tunnel exists and no token was supplied."
    log "Registering the Cloudflare Tunnel service..."
    cloudflared service install "$token"
    chmod 600 /etc/systemd/system/cloudflared.service 2>/dev/null || true

    # The user's earlier VPS network had UDP/QUIC restrictions. Force HTTP/2
    # so the tunnel uses outbound TCP rather than relying on UDP/7844.
    if [[ -f /etc/systemd/system/cloudflared.service ]]; then
        sed -i 's/tunnel run/tunnel --protocol http2 run/' /etc/systemd/system/cloudflared.service
    fi
    systemctl daemon-reload
    systemctl enable --now cloudflared
    sleep 2
    systemctl is-active --quiet cloudflared || {
        journalctl -u cloudflared -n 40 --no-pager
        die "cloudflared did not start. Check the tunnel token and Cloudflare dashboard."
    }
    ok "Cloudflare Tunnel service is active (HTTP/2 transport)"
}

save_state() {
    local panel_host="$1" node_host="$2"
    umask 077
    cat > "$STATE_FILE" <<EOF
PANEL_URL='https://${panel_host}'
PANEL_HOST='${panel_host}'
NODE_HOST='${node_host}'
WINGS_API_PORT='443'
EOF
    chmod 600 "$STATE_FILE"
}

get_wings_api_port() {
    [[ -s "$WINGS_DIR/config.yml" ]] || return 1
    awk '
        /^api:[[:space:]]*$/ { in_api=1; next }
        in_api && /^[^[:space:]]/ { exit }
        in_api && /^[[:space:]]+port:[[:space:]]*[0-9]+/ {
            sub(/^[[:space:]]+port:[[:space:]]*/, "")
            print
            exit
        }
    ' "$WINGS_DIR/config.yml"
}

get_wings_api_ssl() {
    [[ -s "$WINGS_DIR/config.yml" ]] || return 1
    awk '
        /^api:[[:space:]]*$/ { in_api=1; next }
        in_api && /^[^[:space:]]/ { exit }
        in_api && /^  ssl:[[:space:]]*$/ { in_ssl=1; next }
        in_ssl && /^    enabled:[[:space:]]*(true|false)/ {
            print $2
            exit
        }
    ' "$WINGS_DIR/config.yml"
}

configure_wings_mode() {
    require_root
    require_systemd
    [[ -x /usr/local/bin/wings ]] || die "Wings is not installed. Run the main installer first."
    command -v docker >/dev/null 2>&1 || die "Docker is not installed."
    docker info >/dev/null 2>&1 || die "Docker daemon is not healthy."
    [[ -s "$STATE_FILE" ]] || die "MakePtero state file is missing. Run the main installer first."

    local PANEL_URL="" PANEL_HOST="" NODE_HOST="" WINGS_API_PORT="443" DB_NAME="" DB_USER="" DB_PASSWORD=""
    # shellcheck disable=SC1090
    source "$STATE_FILE"
    valid_host "$PANEL_HOST" || die "Saved Panel hostname is missing or invalid."
    valid_host "$NODE_HOST" || die "Saved Node hostname is missing or invalid."
    [[ "$PANEL_URL" == "https://$PANEL_HOST" ]] || die "Saved Panel URL does not match the saved hostname."

    install -d -m 0755 "$WINGS_DIR"
    local backup_stamp backup_file node_id token confirm api_port api_ssl scheme code
    if [[ -s "$WINGS_DIR/config.yml" ]]; then
        warn "An existing Wings configuration was found."
        read -r -p "Back it up and replace it with a newly generated Node config? Type RECONFIGURE-WINGS: " confirm
        [[ "$confirm" == "RECONFIGURE-WINGS" ]] || die "Reconfiguration cancelled. Existing Wings config was not changed."
        backup_stamp="$(date -u +%Y%m%dT%H%M%SZ)"
        install -d -m 0700 "$BACKUP_DIR/wings"
        backup_file="$BACKUP_DIR/wings/config.yml.$backup_stamp"
        cp -a "$WINGS_DIR/config.yml" "$backup_file"
        chmod 600 "$backup_file"
        ok "Existing Wings config backed up to $backup_file"
    fi

    read -r -p "Node ID from Admin > Nodes (for example 1): " node_id
    [[ "$node_id" =~ ^[1-9][0-9]*$ ]] || die "Node ID must be a positive number."
    read -r -s -p "Paste the node auto-deploy token (input hidden): " token
    printf "\n"
    [[ -n "$token" ]] || die "Token cannot be empty."
    [[ "$token" == ptla_* ]] || {
        unset token
        die "This does not look like a Pterodactyl Application token (expected ptla_...). Use the Node auto-deploy token, not your password or a client token."
    }

    log "Configuring Wings against $PANEL_URL..."
    cd "$WINGS_DIR"
    # Stop an existing daemon only after validating the replacement token and
    # keeping a protected backup. Restore that backup automatically on failure.
    if [[ -n "$backup_file" ]]; then
        systemctl stop wings 2>/dev/null || true
        rm -f "$WINGS_DIR/config.yml"
    fi

    if /usr/local/bin/wings configure --panel-url "$PANEL_URL" --token "$token" --node "$node_id"; then
        unset token
    else
        local rc=$?
        unset token
        if [[ -n "$backup_file" && -s "$backup_file" ]]; then
            cp -a "$backup_file" "$WINGS_DIR/config.yml"
            chown root:root "$WINGS_DIR/config.yml"
            chmod 600 "$WINGS_DIR/config.yml"
            systemctl start wings 2>/dev/null || true
        fi
        die "Wings configuration failed (exit $rc). The previous config was restored when a backup existed. Check the Panel URL, Node ID, and newly generated auto-deploy token."
    fi

    if [[ ! -s "$WINGS_DIR/config.yml" ]]; then
        if [[ -n "$backup_file" && -s "$backup_file" ]]; then
            cp -a "$backup_file" "$WINGS_DIR/config.yml"
            chown root:root "$WINGS_DIR/config.yml"
            chmod 600 "$WINGS_DIR/config.yml"
            systemctl start wings 2>/dev/null || true
        fi
        die "Wings did not create config.yml. The previous config was restored when a backup existed."
    fi
    chown root:root "$WINGS_DIR/config.yml"
    chmod 600 "$WINGS_DIR/config.yml"

    backup_stamp="$(date -u +%Y%m%dT%H%M%SZ)"
    if [[ -f /etc/systemd/system/wings.service ]]; then
        install -d -m 0700 "$BACKUP_DIR/wings"
        cp -a /etc/systemd/system/wings.service "$BACKUP_DIR/wings/wings.service.$backup_stamp"
        chmod 600 "$BACKUP_DIR/wings/wings.service.$backup_stamp"
    fi

    cat > /etc/systemd/system/wings.service <<'EOF'
[Unit]
Description=Pterodactyl Wings Daemon
After=docker.service
Requires=docker.service
PartOf=docker.service
StartLimitIntervalSec=180
StartLimitBurst=30

[Service]
User=root
WorkingDirectory=/etc/pterodactyl
LimitNOFILE=4096
ExecStart=/usr/local/bin/wings
Restart=on-failure
RestartSec=5s

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable wings
    systemctl restart wings
    sleep 3

    if ! systemctl is-active --quiet wings; then
        journalctl -u wings -n 60 --no-pager
        die "Wings failed to start. Review the Wings log before retrying."
    fi

    api_port="$(get_wings_api_port || true)"
    [[ "$api_port" =~ ^[0-9]{1,5}$ ]] && (( api_port >= 1 && api_port <= 65535 )) || die "Could not read a valid api.port from config.yml."
    api_ssl="$(get_wings_api_ssl || true)"
    if [[ "$api_ssl" == "true" ]]; then scheme="https"; else scheme="http"; fi
    code="$(curl -k -sS -o /dev/null -w '%{http_code}' --max-time 6 "$scheme://127.0.0.1:$api_port/" 2>/dev/null || true)"
    [[ "$code" != "000" ]] || die "Wings service is active but its local API port $api_port did not respond. Check journalctl -u wings."
    ok "Wings is active and its local API answered HTTP $code on port $api_port."
    if [[ "$api_port" != "$WINGS_API_PORT" ]]; then
        warn "Wings listens on port $api_port. The Cloudflare Node route and Panel Node Daemon Port must match this value."
    else
        log "Cloudflare Node origin should be http://localhost:$api_port (Behind Proxy enabled)."
    fi
    log "Refresh Admin > Nodes and check the node heartbeat."
}

print_next_steps() {
    local panel_host="$1" node_host="$2"
    cat <<EOF

${GREEN}============================================================${RESET}
${GREEN}                 PANEL INSTALLATION COMPLETE${RESET}
${GREEN}============================================================${RESET}

Panel URL:       https://${panel_host}
Node hostname:   ${node_host}
Panel origin:    http://localhost:80
Wings origin:    http://localhost:443 (HTTP behind Cloudflare)
Wings SFTP:      TCP 2022 (direct connection; not through Tunnel)
Game ports:      Direct public IP / DNS-only records (not through Tunnel)

NEXT STEPS IN CLOUDFLARE
1. Open Zero Trust / Networking > Tunnels and select your tunnel.
2. Add Published Application route:
   Hostname: ${panel_host}
   Service:  http://localhost:80
3. Add a second Published Application route:
   Hostname: ${node_host}
   Service:  http://localhost:443
4. Wait until the connector status is Healthy.
5. Open https://${panel_host} and sign in with the admin account you just created.

CREATE THE NODE IN THE PANEL
1. Admin > Locations > Create New. Example short code: ma
2. Admin > Nodes > Create New.
3. FQDN: ${node_host}
4. Communicate Over SSL: Use SSL Connection
5. Behind Proxy: Behind Proxy (IMPORTANT)
6. Daemon Port: 443
7. Daemon SFTP Port: 2022
8. Set memory/disk to the actual resources available to game servers.
9. Save, open the node's Configuration tab and Generate Token.

THEN CONFIGURE WINGS
Run this on the same VPS:
  bash <(curl -fsSL https://makeptero.vercel.app) --configure-wings

Enter the Node ID and the token from the generated auto-deploy command when prompted.
Do not paste or publish that token anywhere else.

NETWORK NOTES
- Cloudflare Tunnel does not carry ordinary Minecraft/game UDP/TCP ports or SFTP on the Free plan.
- Players need a public IPv4/IPv6 address (or another suitable game proxy) and direct game ports.
- Allow TCP 2022 for SFTP and the exact TCP/UDP game allocations in BOTH the VPS firewall and provider firewall.
- Do not use 127.0.0.1 as a game allocation IP.
- If the VPS has no public IP and no game-traffic proxy, the Panel can work but players cannot connect directly to game ports.

SERVICE CHECK
  systemctl is-active nginx php8.3-fpm mariadb redis-server pteroq docker cloudflared
After configuring Wings:
  systemctl is-active wings

Useful logs:
  journalctl -u cloudflared -n 50 --no-pager
  journalctl -u wings -n 50 --no-pager
  tail -n 50 /var/log/nginx/pterodactyl-error.log

Database password saved only in root-owned ${STATE_FILE} and the Panel .env file.
Keep a secure backup of /var/www/pterodactyl/.env (especially APP_KEY).
EOF
}

main_install() {
    require_root
    require_systemd
    check_os
    check_virtualization
    check_capacity
    check_fresh_vps

    banner
    cat <<'EOF'
This installer is for a NEW, EMPTY Ubuntu 24.04 host.
KVM/dedicated hosts are supported. LXC is conditionally allowed only after its preflight checks pass.
It installs the stable Pterodactyl 1.x Panel, Docker (reused when already healthy), Wings binary and Cloudflare Tunnel (reused when already active).
It does NOT erase disks, but it will install services and configure Nginx/MariaDB.
EOF
    printf "\n"
    local confirm panel_host node_host tunnel_token="" db_pass
    read -r -p "Type INSTALL-FRESH to confirm this is a new empty VPS: " confirm
    [[ "$confirm" == "INSTALL-FRESH" ]] || die "Confirmation did not match. Nothing was installed."

    read -r -p "Panel hostname (example: panel.example.com): " panel_host
    valid_host "$panel_host" || die "Invalid panel hostname. Enter a full hostname such as panel.example.com."
    read -r -p "Node hostname (example: node1.example.com): " node_host
    valid_host "$node_host" || die "Invalid node hostname. Enter a full hostname such as node1.example.com."
    [[ "$panel_host" != "$node_host" ]] || die "Panel and Node hostnames must be different."

    if systemctl is-active --quiet cloudflared; then
        ok "Active Cloudflare Tunnel detected; reusing it without requesting or changing its token."
    else
        printf "\nCreate a Cloudflare Tunnel in the dashboard first, then paste its connector token below.\n"
        read -r -s -p "Cloudflare Tunnel token (input hidden): " tunnel_token
        printf "\n"
        [[ -n "$tunnel_token" ]] || die "Cloudflare Tunnel token cannot be empty."
    fi

    mkdir -p "$(dirname "$LOG_FILE")"
    touch "$LOG_FILE"
    chmod 600 "$LOG_FILE"
    exec > >(tee -a "$LOG_FILE") 2>&1

    db_pass="$(openssl rand -hex 24)"
    save_state "$panel_host" "$node_host"
    # Persist credentials before installation steps so an interrupted setup can be recovered.
    umask 077
    cat >> "$STATE_FILE" <<EOF
DB_NAME='panel'
DB_USER='pterodactyl'
DB_PASSWORD='${db_pass}'
EOF
    chmod 600 "$STATE_FILE"

    apt_install_base
    install_composer
    install_docker
    check_docker_networking
    install_cloudflared
    install_wings_binary
    install_panel "$panel_host" "$db_pass"
    configure_nginx "$panel_host"
    configure_queue_and_cron
    install_tunnel "$tunnel_token"
    unset tunnel_token

    unset db_pass

    print_next_steps "$panel_host" "$node_host"
}

resume_install_mode() {
    require_root
    require_systemd
    [[ -s "$STATE_FILE" ]] || die "MakePtero state file is missing; cannot safely resume."
    [[ -f "$PANEL_DIR/artisan" && -f "$PANEL_DIR/.env" ]] || die "Panel files are incomplete. Do not use --resume; inspect the install log first."
    local PANEL_URL PANEL_HOST NODE_HOST
    # shellcheck disable=SC1090
    source "$STATE_FILE"
    valid_host "${PANEL_HOST:-}" || die "Saved Panel hostname is missing or invalid."
    valid_host "${NODE_HOST:-}" || die "Saved Node hostname is missing or invalid."
    [[ "${PANEL_URL:-}" == "https://${PANEL_HOST}" ]] || die "Saved Panel URL does not match the saved hostname."
    grep -q '^APP_KEY=base64:' "$PANEL_DIR/.env" || die "Panel APP_KEY is missing. The Panel install may not have completed."
    for unit in mariadb redis-server php8.3-fpm docker cloudflared; do
        systemctl is-active --quiet "$unit" || die "Required service $unit is not active. Fix it before resuming."
    done
    [[ -x /usr/local/bin/wings ]] || die "Wings binary is missing; the previous installation did not reach the Wings download step."
    log "Resuming after Panel installation. Database migrations and administrator creation will NOT be repeated."
    configure_nginx "$PANEL_HOST"
    configure_queue_and_cron
    install_tunnel ""
    print_next_steps "$PANEL_HOST" "$NODE_HOST"
}
status_mode() {
    require_root
    local unit load state
    printf "\n%-18s %s\n" "SERVICE" "STATUS"
    printf "%-18s %s\n" "------------------" "----------"
    for unit in nginx php8.3-fpm mariadb redis-server pteroq docker cloudflared wings; do
        load="$(systemctl show "$unit" -p LoadState --value 2>/dev/null || true)"
        if [[ "$load" != "loaded" ]]; then
            state="missing"
        else
            state="$(systemctl is-active "$unit" 2>/dev/null || true)"
            [[ -n "$state" ]] || state="unknown"
        fi
        printf "%-18s %s\n" "$unit" "$state"
    done

    if [[ -s "$STATE_FILE" ]]; then
        local PANEL_URL="" PANEL_HOST="" NODE_HOST="" WINGS_API_PORT="443" DB_NAME="" DB_USER="" DB_PASSWORD=""
        # shellcheck disable=SC1090
        source "$STATE_FILE"
        printf "\nPanel URL: %s\nNode hostname: %s\n" "$PANEL_URL" "$NODE_HOST"
        if systemctl is-active --quiet nginx; then
            local panel_code
            panel_code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 6 -H "Host: $PANEL_HOST" http://127.0.0.1/ 2>/dev/null || true)"
            printf "Panel local HTTP: %s\n" "$panel_code"
        fi
        if [[ -s "$WINGS_DIR/config.yml" ]]; then
            local api_port="" api_ssl="" scheme wings_code public_code
            api_port="$(get_wings_api_port || true)"
            api_ssl="$(get_wings_api_ssl || true)"
            if [[ "$api_ssl" == "true" ]]; then scheme="https"; else scheme="http"; fi
            if [[ "$api_port" =~ ^[0-9]{1,5}$ ]]; then
                wings_code="$(curl -k -sS -o /dev/null -w '%{http_code}' --max-time 6 "$scheme://127.0.0.1:$api_port/" 2>/dev/null || true)"
                printf "Wings local API (%s): %s\n" "$api_port" "$wings_code"
            fi
            public_code="$(curl -k -sS -o /dev/null -w '%{http_code}' --max-time 10 "https://$NODE_HOST/" 2>/dev/null || true)"
            printf "Node public HTTPS: %s\n" "$public_code"
        fi
    else
        printf "\nMakePtero state file: not found\n"
    fi
}

doctor_mode() {
    require_root
    printf "\n===== MAKEPTERO HEALTH CHECK =====\n"
    status_mode
    printf "\n===== DOCKER DETAILS =====\n"
    if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
        docker info --format 'Docker version: {{.ServerVersion}} | Storage: {{.Driver}} | Cgroups: {{.CgroupVersion}}' 2>/dev/null || true
    else
        warn "Docker is not responding."
    fi
    printf "\nHTTP 401 from the Wings root URL can be normal; it proves the API answered but requires authentication.\n"
    printf "A red Node heartbeat still needs the matching Node FQDN, Daemon Port, proxy setting, and Tunnel route.\n"
}

docker_test_mode() {
    require_root
    check_docker_networking
}

logs_mode() {
    require_root
    local choice unit
    while true; do
        printf "\n===== LOG VIEWER =====\n"
        printf "1) Nginx\n2) Wings\n3) Cloudflare Tunnel\n4) Panel Queue Worker\n5) PHP-FPM\n6) MariaDB\n0) Back\n"
        read -r -p "Select a service: " choice
        case "$choice" in
            1) unit=nginx ;;
            2) unit=wings ;;
            3) unit=cloudflared ;;
            4) unit=pteroq ;;
            5) unit=php8.3-fpm ;;
            6) unit=mariadb ;;
            0) return 0 ;;
            *) warn "Choose a number from 0 to 6."; continue ;;
        esac
        journalctl -u "$unit" -n 60 --no-pager || true
    done
}

pause_menu() {
    local unused
    read -r -p "Press Enter to return to the main menu..." unused || true
}

main_menu() {
    require_root
    local choice
    while true; do
        printf "\n"
        banner
        printf "============================================================\n"
        printf "                         MAIN MENU\n"
        printf "============================================================\n"
        printf "  1) Fresh install Panel + Wings prerequisites\n"
        printf "  2) Resume an interrupted Panel setup\n"
        printf "  3) Configure / reconfigure Wings (creates a protected backup)\n"
        printf "  4) Health check and diagnostics\n"
        printf "  5) Test Docker bridge and port publishing\n"
        printf "  6) View service logs\n"
        printf "  7) Help and command reference\n"
        printf "  0) Exit\n\n"
        read -r -p "Select an option [0-7]: " choice
        case "$choice" in
            1) main_install; pause_menu ;;
            2) resume_install_mode; pause_menu ;;
            3) configure_wings_mode; pause_menu ;;
            4) doctor_mode; pause_menu ;;
            5) docker_test_mode; pause_menu ;;
            6) logs_mode ;;
            7) usage; pause_menu ;;
            0) printf "Goodbye.\n"; return 0 ;;
            *) warn "Invalid selection. Enter a number from 0 to 7."; sleep 1 ;;
        esac
    done
}

usage() {
cat <<EOF
MakePtero $MAKEPTERO_VERSION

Usage:
  bash <(curl -fsSL https://makeptero.vercel.app)                 Open numbered menu
  bash <(curl -fsSL https://makeptero.vercel.app) --install       Fresh install only
  bash <(curl -fsSL https://makeptero.vercel.app) --resume
  bash <(curl -fsSL https://makeptero.vercel.app) --configure-wings
  bash <(curl -fsSL https://makeptero.vercel.app) --status
  bash <(curl -fsSL https://makeptero.vercel.app) --doctor
  bash <(curl -fsSL https://makeptero.vercel.app) --docker-test
  bash <(curl -fsSL https://makeptero.vercel.app) --logs

Menu:
  1 Install | 2 Resume | 3 Configure Wings | 4 Diagnostics
  5 Docker test | 6 Logs | 7 Help | 0 Exit

Safety:
  - Fresh install refuses existing Panel/Wings directories and conflicting database objects.
  - Ubuntu 24.04 LTS only in this release.
  - LXC is conditionally allowed after cgroup v2, keyctl, Docker and port-publishing checks.
  - Existing active Cloudflare Tunnel services are reused without replacing their service or token.
  - Wings config and Panel .env are stored with restrictive permissions.
  - A successful HTTP 401 from the Wings root endpoint is a normal unauthenticated response.
EOF
}

case "${1:-menu}" in
    menu|--menu) main_menu ;;
    install|--install) main_install ;;
    --resume) resume_install_mode ;;
    --configure-wings) configure_wings_mode ;;
    --status) status_mode ;;
    --doctor) doctor_mode ;;
    --docker-test) docker_test_mode ;;
    --logs) logs_mode ;;
    --help|-h) usage ;;
    *) usage; exit 2 ;;
esac
