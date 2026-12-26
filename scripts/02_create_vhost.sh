#!/usr/bin/env bash
# ==============================================================================
# BASHBOARD MODULE: [02] Nginx Virtual Host & Architecture Deployer (TUI Edition)
# Version:          1.9.2 (Security Audit Hardened: Uploads Sensitive-Ext Deny,
#                   SAN-Safe Uploads SSL Replacement, Redis ACL flock, WP SHA-1
#                   Verification, Root-Owned ACME/Slowlog, 32-Bit Tenant Hashes,
#                   set -E Atomic Rollback, Zero-Root-Deref Permissions)
# Architecture:     Interactive TUI Configurator | Commercial Hosting Standard
# Platform:         Debian 11/12/13, Ubuntu 22.04/24.04/26.04 LTS
# ==============================================================================
set -Eeuo pipefail

ESC=$(printf '\033')
B_O=$(printf '\133')
B_C=$(printf '\135')

# ------------------------------------------------------------------------------
# 1. TERMINAL THEME & ABSOLUTE CURSOR POSITIONING
# ------------------------------------------------------------------------------
if tput setaf 1 >/dev/null 2>&1; then
    RED=$(tput setaf 1);    GREEN=$(tput setaf 2)
    YELLOW=$(tput setaf 3); BLUE=$(tput setaf 4)
    PURPLE=$(tput setaf 5); CYAN=$(tput setaf 6)
    WHITE=$(tput setaf 7);  GRAY=$(tput setaf 8 2>/dev/null || tput setaf 7)
    BOLD=$(tput bold);      NC=$(tput sgr0)
else
    RED="${ESC}${B_O}0;31m";    GREEN="${ESC}${B_O}0;32m"
    YELLOW="${ESC}${B_O}1;33m"; BLUE="${ESC}${B_O}0;34m"
    PURPLE="${ESC}${B_O}0;35m"; CYAN="${ESC}${B_O}0;36m"
    WHITE="${ESC}${B_O}1;37m";  GRAY="${ESC}${B_O}0;90m"
    BOLD="${ESC}${B_O}1m";      NC="${ESC}${B_O}0m"
fi

if tput hpa 47 >/dev/null 2>&1; then
    COL_MID=$(tput hpa 47)
else
    COL_MID="${ESC}${B_O}48G"
fi

# ------------------------------------------------------------------------------
# 2. PRIVILEGE & RUNTIME DEPENDENCY ASSERTION
# ------------------------------------------------------------------------------
if [ "$EUID" -ne 0 ]; then
    echo -e "${RED}❌ [FATAL] This module must be executed as root.${NC}" >&2
    exit 1
fi

DB_BIN="mariadb"
if ! command -v mariadb >/dev/null 2>&1; then
    if command -v mysql >/dev/null 2>&1; then
        DB_BIN="mysql"
    else
        echo -e "${RED}❌ [FATAL] Database client (mariadb/mysql) is missing.${NC}" >&2
        exit 1
    fi
fi

for cmd in nginx wget unzip curl openssl sed awk getent hostname useradd groupadd usermod wp sha256sum sha1sum flock; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        echo -e "${RED}❌ [FATAL] Missing required core utility: '$cmd'. Provision LEMP stack first.${NC}" >&2
        exit 1
    fi
done

# ------------------------------------------------------------------------------
# 3. DYNAMIC PHP SOCKET AUTODISCOVERY
# ------------------------------------------------------------------------------
detect_installed_phps() {
    local phps=()
    shopt -s nullglob
    local socks=( /run/php/php*-fpm.sock /var/run/php/php*-fpm.sock )
    shopt -u nullglob

    local sock ver
    for sock in "${socks[@]}"; do
        if [ -S "$sock" ]; then
            ver=$(basename "$sock" | grep -oE '[0-9]+\.[0-9]+' || true)
            [[ -n "$ver" ]] && phps+=("$ver")
        fi
    done

    if [ -d "/etc/php" ]; then
        local d b
        for d in /etc/php/*; do
            if [ -d "$d" ]; then
                b=$(basename "$d")
                [[ "$b" =~ ^[0-9]+\.[0-9]+$ ]] && phps+=("$b")
            fi
        done
    fi

    if [ ${#phps[@]} -gt 0 ]; then
        printf "%s\n" "${phps[@]}" | sort -uV | paste -sd "," -
    else
        echo ""
    fi
}

AVAILABLE_PHPS=$(detect_installed_phps)
DEFAULT_PHP=$(echo "$AVAILABLE_PHPS" | awk -F',' '{print $NF}' | tr -d '[:space:]')
[[ -z "$DEFAULT_PHP" ]] && DEFAULT_PHP="8.3"

# ------------------------------------------------------------------------------
# 4. CONFIGURATION DEFAULTS & VALIDATION HELPERS
# ------------------------------------------------------------------------------
readonly ACME_WEBROOT="/var/www/_acme-challenge"
readonly SLOWLOG_DIR="/var/log/php-fpm"
if [ -d "/run" ]; then
    readonly REDIS_ACL_LOCK="/run/bashboard_redis_acl.lock"
else
    readonly REDIS_ACL_LOCK="/var/run/bashboard_redis_acl.lock"
fi

DOMAIN=""
PHP_VER="$DEFAULT_PHP"
PAYLOAD_TYPE="wordpress" # 'wordpress' or 'blank'
ENABLE_MEDIA_SUBDOMAIN=0 # 1: Yes (uploads.domain), 0: No
ENABLE_LETSENCRYPT=1     # 1: Pre-flight DNS & Certbot, 0: Self-signed only
DB_NAME=""
DB_USER=""
DB_PASS=$(openssl rand -base64 24 | tr -dc 'a-zA-Z0-9' | head -c 20)
MYSQL_ADMIN="root"
MYSQL_ADMIN_PASS=""
REDIS_ACL_PROVISIONED=0
REDIS_TENANT_USER=""
REDIS_TENANT_PASS=""
REDIS_TENANT_PREFIX=""

validate_domain() {
    local d="$1"
    [[ -z "$d" ]] && return 1
    local regex="^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z0-9-]{2,63}$"
    [[ "$d" =~ $regex && "${#d}" -le 253 ]]
}

toggle_status() {
    local val="$1"
    if [ "$val" -eq 1 ]; then
        echo -e "${GREEN}[✔] ENABLED ${NC}"
    else
        echo -e "${GRAY}[ ] DISABLED${NC}"
    fi
}

detect_nginx_http2_mode() {
    local raw_ver major minor patch
    raw_ver=$(nginx -v 2>&1 | grep -oE '[0-9]+\.[0-9]+(\.[0-9]+)?' | head -n1 || echo "1.18.0")
    major=$(echo "$raw_ver" | cut -d. -f1)
    minor=$(echo "$raw_ver" | cut -d. -f2)
    patch=$(echo "$raw_ver" | cut -d. -f3)
    patch=${patch:-0}

    if [ "$major" -gt 1 ] || { [ "$major" -eq 1 ] && [ "$minor" -gt 25 ]; } || { [ "$major" -eq 1 ] && [ "$minor" -eq 25 ] && [ "$patch" -ge 1 ]; }; then
        echo "modern"
    else
        echo "legacy"
    fi
}

calculate_safe_max_children() {
    local mem_total_kb mem_total_mb reserved_ram usable_ram safe_children
    mem_total_kb=$(awk '/^MemTotal:/ {print $2}' /proc/meminfo 2>/dev/null || echo "2097152")
    mem_total_mb=$(( mem_total_kb / 1024 ))

    local vhost_count=1
    if [ -d "/etc/nginx/sites-available" ]; then
        vhost_count=$(find /etc/nginx/sites-available -maxdepth 1 -type f ! -name "default" 2>/dev/null | wc -l)
        vhost_count=$(( vhost_count + 1 ))
    fi

    reserved_ram=$(( mem_total_mb * 20 / 100 ))
    [ "$reserved_ram" -lt 1536 ] && reserved_ram=1536
    usable_ram=$(( mem_total_mb - reserved_ram ))
    [ "$usable_ram" -lt 512 ] && usable_ram=512

    safe_children=$(( usable_ram / (60 * vhost_count) ))
    [ "$safe_children" -lt 4 ] && safe_children=4
    [ "$safe_children" -gt 25 ] && safe_children=25
    echo "$safe_children"
}

rebalance_all_pools() {
    local target_workers
    target_workers=$(calculate_safe_max_children)
    shopt -s nullglob
    local pools=( /etc/php/*/fpm/pool.d/*.conf )
    shopt -u nullglob

    local p bname
    for p in "${pools[@]}"; do
        bname=$(basename "$p")
        if [[ "$bname" != "www.conf" && "$bname" != "phpmyadmin.conf" ]]; then
            sed -i -E "s/^(pm\.max_children\s*=\s*)[0-9]+/\1${target_workers}/" "$p" 2>/dev/null || true
        fi
    done

    local fpm_bin fpm
    for fpm_bin in /usr/sbin/php-fpm*; do
        if [ -x "$fpm_bin" ]; then
            if ! "$fpm_bin" -t >/dev/null 2>&1; then
                echo -e "   ${RED}⚠️  [WARNING] FPM syntax check failed during rebalance. Reload aborted.${NC}" >&2
                return 0
            fi
        fi
    done

    for fpm in $(systemctl list-unit-files --no-legend 2>/dev/null | awk '{print $1}' | grep -iE '^php[0-9.]*-fpm\.service$' || true); do
        if systemctl is-active --quiet "$fpm" 2>/dev/null; then
            systemctl reload "$fpm" 2>/dev/null || true
        fi
    done
}

# Executes MariaDB queries securely without exposing admin password in /proc argv
run_mysql_admin() {
    if [ -n "$MYSQL_ADMIN_PASS" ]; then
        MYSQL_PWD="$MYSQL_ADMIN_PASS" "$DB_BIN" -u "$MYSQL_ADMIN" "$@"
    else
        "$DB_BIN" -u "$MYSQL_ADMIN" "$@"
    fi
}

# Per-tenant Redis ACL lifecycle helpers (SHA-256 hashed passwords, flock-safe & left-to-right order)
provision_redis_tenant_acl() {
    local t_user="$1"
    local t_prefix="$2"
    local acl_file="/etc/redis/users.acl"
    local admin_cred="/etc/bashboard/redis-admin.cred"

    if ! command -v redis-cli >/dev/null 2>&1 || [ ! -f "$acl_file" ] || [ -L "$acl_file" ] || [ ! -f "$admin_cred" ] || [ -L "$admin_cred" ]; then
        return 0
    fi
    if ! systemctl is-active --quiet redis-server 2>/dev/null; then
        return 0
    fi

    local r_admin_user r_admin_pass
    r_admin_user=$(grep -E '^REDIS_ADMIN_USER=' "$admin_cred" 2>/dev/null | cut -d'=' -f2- || echo "bashboard_admin")
    r_admin_pass=$(grep -E '^REDIS_ADMIN_PASS=' "$admin_cred" 2>/dev/null | cut -d'=' -f2- || true)
    [[ -n "$r_admin_pass" ]] || return 0

    local t_pass t_sha256
    t_pass=$(openssl rand -base64 24 | tr -dc 'a-zA-Z0-9' | head -c 24)
    t_sha256=$(printf '%s' "$t_pass" | sha256sum | awk '{print $1}')

    # Left-to-right strict ACL: -@dangerous -@admin placed AFTER +@keyspace (blocks SWAPDB/MIGRATE/RESTORE/CLIENT)
    local acl_line="user ${t_user} on #${t_sha256} ~${t_prefix}* -@all +@read +@write +@keyspace +@transaction +auth +quit +ping +echo +select +hello -@dangerous -@admin -flushall -flushdb -keys +info"

    (
        umask 077
        [ -L "$REDIS_ACL_LOCK" ] && exit 1
        exec 202>>"$REDIS_ACL_LOCK"
        flock -w 10 202 || exit 1

        sed -i "/^user ${t_user} /d" "$acl_file"
        echo "$acl_line" >> "$acl_file"
        chown redis:redis "$acl_file" 2>/dev/null || chown root:redis "$acl_file" 2>/dev/null || true
        chmod 640 "$acl_file"

        if ! REDISCLI_AUTH="$r_admin_pass" redis-cli --user "$r_admin_user" ACL LOAD >/dev/null 2>&1; then
            sed -i "/^user ${t_user} /d" "$acl_file"
            chown redis:redis "$acl_file" 2>/dev/null || chown root:redis "$acl_file" 2>/dev/null || true
            chmod 640 "$acl_file"
            REDISCLI_AUTH="$r_admin_pass" redis-cli --user "$r_admin_user" ACL LOAD >/dev/null 2>&1 || true
            exit 1
        fi
    ) || return 0

    REDIS_ACL_PROVISIONED=1
    REDIS_TENANT_USER="$t_user"
    REDIS_TENANT_PASS="$t_pass"
    REDIS_TENANT_PREFIX="$t_prefix"
}

revoke_redis_tenant_acl() {
    local t_user="$1"
    local acl_file="/etc/redis/users.acl"
    local admin_cred="/etc/bashboard/redis-admin.cred"

    if [ -f "$acl_file" ] && [ ! -L "$acl_file" ] && [ -n "$t_user" ]; then
        (
            umask 077
            [ -L "$REDIS_ACL_LOCK" ] && exit 0
            exec 202>>"$REDIS_ACL_LOCK"
            flock -w 10 202 || exit 0

            sed -i "/^user ${t_user} /d" "$acl_file" 2>/dev/null || true
            chown redis:redis "$acl_file" 2>/dev/null || chown root:redis "$acl_file" 2>/dev/null || true
            chmod 640 "$acl_file" 2>/dev/null || true

            if [ -f "$admin_cred" ] && [ ! -L "$admin_cred" ] && command -v redis-cli >/dev/null 2>&1; then
                local r_admin_user r_admin_pass
                r_admin_user=$(grep -E '^REDIS_ADMIN_USER=' "$admin_cred" 2>/dev/null | cut -d'=' -f2- || echo "bashboard_admin")
                r_admin_pass=$(grep -E '^REDIS_ADMIN_PASS=' "$admin_cred" 2>/dev/null | cut -d'=' -f2- || true)
                if [ -n "$r_admin_pass" ]; then
                    REDISCLI_AUTH="$r_admin_pass" redis-cli --user "$r_admin_user" ACL LOAD >/dev/null 2>&1 || true
                fi
            fi
        ) || true
    fi
}

# ------------------------------------------------------------------------------
# 5. TUI CONFIGURATOR INTERFACE
# ------------------------------------------------------------------------------
draw_vhost_tui() {
    clear
    local domain_disp="${YELLOW}${DOMAIN:-<Press [1] to Define>}${NC}"
    local payload_disp="${GREEN}Standard WordPress (Direct Updates)${NC}"
    if [ "$PAYLOAD_TYPE" == "blank" ]; then
        payload_disp="${PURPLE}Blank Site (Placeholder Only)${NC}"
    fi

    local media_sub_disp="uploads.${DOMAIN:-example.com}"
    local ssl_disp="${GREEN}Let's Encrypt (Root ACME Webroot)${NC}"
    if [ "$ENABLE_LETSENCRYPT" -eq 0 ]; then
        ssl_disp="${YELLOW}Self-Signed Fallback Only${NC}"
    fi

    echo -e "${CYAN}┌────────────────────────────────────────────────────────────────────────────────────────────┐${NC}"
    printf "   🚀 ${BOLD}${WHITE}%-50s${NC}    ${GREEN}Module: %-25s${NC}\n" "BASHBOARD VHOST SUITE (V1.9.2)" "Virtual Host Provisioner"
    echo -e "${CYAN}├────────────────────────────────────────────────────────────────────────────────────────────┤${NC}"
    echo -e "   📋 ${PURPLE}${BOLD}VIRTUAL HOST TOPOLOGY & CONFIGURATION MATRIX${NC}"
    echo -e "      Configure the virtual host parameters before executing server changes."
    echo -e "${CYAN}├────────────────────────────────────────────────────────────────────────────────────────────┤${NC}"

    printf "   ${CYAN}[1]${NC} %-26s: %-32b ${COL_MID}${GRAY}│${NC} TLS Mode : %b\n" "Target Domain Name" "$domain_disp" "$ssl_disp"
    printf "   ${CYAN}[2]${NC} %-26s: ${YELLOW}Dedicated Pool (v%s)${NC} ${COL_MID}${GRAY}│${NC} Multi-Tenancy: ${GREEN}POSIX + SHA256 ACL${NC}\n" "PHP Architecture" "$PHP_VER"
    printf "   ${CYAN}[3]${NC} %-26s: %-32b ${COL_MID}${GRAY}│${NC} Target   : ${WHITE}/var/www/%s${NC}\n" "Application Payload" "$payload_disp" "${DOMAIN:-<domain>}"
    printf "   ${CYAN}[4]${NC} %-26s: %b ${COL_MID}${GRAY}│${NC} Host     : ${WHITE}%s${NC}\n" "Uploads Subdomain" "$(toggle_status "$ENABLE_MEDIA_SUBDOMAIN")" "$media_sub_disp"
    printf "   ${CYAN}[5]${NC} %-26s: %b ${COL_MID}${GRAY}│${NC} Rate-Limit Guard: ${GREEN}Active${NC}\n" "Let's Encrypt TLS" "$(toggle_status "$ENABLE_LETSENCRYPT")"

    if [ "$PAYLOAD_TYPE" == "wordpress" ]; then
        echo -e "${CYAN}├────────────────────────────────────────────────────────────────────────────────────────────┤${NC}"
        echo -e "   💾 ${PURPLE}${BOLD}DATABASE ORCHESTRATION (WordPress Auto-Setup)${NC}"
        local db_disp="${YELLOW}${DB_NAME:-Auto-Generated}${NC}"
        printf "      %-23s: %-32b ${COL_MID}${GRAY}│${NC} DB User  : ${YELLOW}%s${NC}\n" "Database Name" "$db_disp" "${DB_USER:-Auto-Generated}"
        local pass_status="Auto-Socket Auth"
        if [ -n "$MYSQL_ADMIN_PASS" ]; then pass_status="Configured (Hidden)"; fi
        printf "   ${CYAN}[6]${NC} %-23s: ${YELLOW}%-22s${NC} ${COL_MID}${GRAY}│${NC} Admin    : ${CYAN}%s${NC}\n" "MySQL Admin Password" "$pass_status" "$MYSQL_ADMIN"
    fi

    echo -e "${CYAN}├────────────────────────────────────────────────────────────────────────────────────────────┤${NC}"
    echo -e "   ${GREEN}${BOLD}[9] ⚡ EXECUTE PROVISIONING & DEPLOYMENT${NC}"
    echo -e "   ${RED}${BOLD}[0] ↩️  CANCEL AND RETURN TO BASHBOARD${NC}"
    echo -e "${CYAN}└────────────────────────────────────────────────────────────────────────────────────────────┘${NC}"
}

# ------------------------------------------------------------------------------
# 6. CONFIGURATION INPUT LOOP
# ------------------------------------------------------------------------------
while true; do
    draw_vhost_tui
    tput cnorm 2>/dev/null || true
    echo -ne "\n   ${BOLD}${WHITE}Choose an option to modify [0-9]:${NC} "
    read -r opt || opt="0"

    case "$opt" in
        1)
            echo ""
            while true; do
                read -rp "   Enter Target Domain (e.g., mysite.local, example.com): " raw_d
                raw_d=$(echo "$raw_d" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')
                if validate_domain "$raw_d"; then
                    DOMAIN="$raw_d"
                    clean_slug=$(echo "$DOMAIN" | tr '.-' '_')
                    d_hash=$(printf '%s' "$DOMAIN" | sha256sum | cut -c1-8)
                    # 32-bit SHA-256 collision-resistant identifiers
                    DB_NAME="${clean_slug:0:20}_${d_hash}"
                    DB_USER="u_${clean_slug:0:12}_${d_hash}"
                    break
                else
                    echo -e "   ${RED}Invalid domain syntax. Use standard FQDN without protocols.${NC}"
                fi
            done
            ;;
        2)
            echo -e "\n   ${CYAN}Detected Active PHP Engines:${NC} ${AVAILABLE_PHPS:-None}"
            read -rp "   Enter Target PHP Version (e.g. 7.4, 8.1, 8.2, 8.3, 8.4, 8.5): " raw_php
            raw_php=$(echo "$raw_php" | tr -d '[:space:]')
            if [[ "$raw_php" =~ ^[789]\.[0-9]+$ ]] && [ -x "/usr/sbin/php-fpm${raw_php}" ]; then
                PHP_VER="$raw_php"
            else
                echo -e "   ${RED}PHP ${raw_php} FPM binary (/usr/sbin/php-fpm${raw_php}) is not installed! Keeping $PHP_VER.${NC}"
                sleep 1.8
            fi
            ;;
        3)
            if [ "$PAYLOAD_TYPE" == "wordpress" ]; then
                PAYLOAD_TYPE="blank"
            else
                PAYLOAD_TYPE="wordpress"
            fi
            ;;
        4)
            ENABLE_MEDIA_SUBDOMAIN=$(( 1 - ENABLE_MEDIA_SUBDOMAIN ))
            ;;
        5)
            ENABLE_LETSENCRYPT=$(( 1 - ENABLE_LETSENCRYPT ))
            ;;
        6)
            if [ "$PAYLOAD_TYPE" == "wordpress" ]; then
                echo ""
                read -rp "   MySQL Admin Username [default: root]: " user_admin
                MYSQL_ADMIN="${user_admin:-root}"
                read -rsp "   MySQL Admin Password (leave blank if unix_socket is active): " user_pass
                echo ""
                MYSQL_ADMIN_PASS="$user_pass"
            fi
            ;;
        9)
            if [ -z "$DOMAIN" ]; then
                echo -e "\n   ${RED}Error: You must configure a Target Domain first! [Option 1]${NC}"
                sleep 1.8
                continue
            fi
            if [ ! -x "/usr/sbin/php-fpm${PHP_VER}" ]; then
                echo -e "\n   ${RED}Error: PHP-FPM v${PHP_VER} is not installed! Provision it in Option [1] first.${NC}"
                sleep 2
                continue
            fi
            break
            ;;
        0)
            echo -e "\n   ${GREEN}Returning to Bashboard...${NC}"
            exit 0
            ;;
        *)
            echo -e "\n   ${RED}Invalid option!${NC}"
            sleep 0.8
            ;;
    esac
done

# ------------------------------------------------------------------------------
# 7. SRE ATOMIC ROLLBACK TRAP & PRE-FLIGHT COLLISION GUARDS
# ------------------------------------------------------------------------------
clean_slug=$(echo "$DOMAIN" | tr '.-' '_')
domain_hash=$(printf '%s' "$DOMAIN" | sha256sum | cut -c1-8)
pool_name="${clean_slug:0:20}_${domain_hash}"
vhost_user="v_${clean_slug:0:12}_${domain_hash}"
dedicated_sock="/run/php/php${PHP_VER}-fpm-${pool_name}.sock"
slowlog_file="${SLOWLOG_DIR}/${pool_name}_slow.log"
escaped_domain_regex="${DOMAIN//./\\.}"

if [ -d "/var/www/$DOMAIN" ] || [ -f "/etc/nginx/sites-available/$DOMAIN" ] || [ -f "/etc/nginx/sites-enabled/$DOMAIN" ] || [ -f "/etc/php/${PHP_VER}/fpm/pool.d/${pool_name}.conf" ]; then
    echo -e "\n   ${RED}❌ [FATAL] Virtual Host or FPM Pool for '$DOMAIN' already exists on this server!${NC}" >&2
    echo -e "   ${YELLOW}Aborting to prevent destructive overwrite or accidental rollback.${NC}" >&2
    exit 1
fi

# Strict POSIX UID/GID collision guard: NEVER silently reuse an existing tenant user or group
if id -u "$vhost_user" >/dev/null 2>&1 || getent group "$vhost_user" >/dev/null 2>&1; then
    echo -e "\n   ${RED}❌ [FATAL] Tenant user or group '$vhost_user' already exists on this system!${NC}" >&2
    echo -e "   ${YELLOW}Aborting to prevent cross-tenant UID sharing or destructive rollback.${NC}" >&2
    exit 1
fi

# Authenticate DB & check exact pre-existence (avoids SQL LIKE '_' wildcard bug)
DB_PREEXISTED=0
if [ "$PAYLOAD_TYPE" == "wordpress" ]; then
    if ! run_mysql_admin -e "SELECT 1;" >/dev/null 2>&1; then
        echo -e "\n   ${YELLOW}⚠️  Database authentication requires credentials.${NC}"
        read -rsp "   Enter MySQL/MariaDB password for '$MYSQL_ADMIN': " MYSQL_ADMIN_PASS
        echo ""
        if ! run_mysql_admin -e "SELECT 1;" >/dev/null 2>&1; then
            echo -e "   ${RED}❌ [FATAL] MariaDB authentication failed! Aborting.${NC}" >&2
            exit 1
        fi
    fi

    check_db_out=$(run_mysql_admin -Nse "SELECT SCHEMA_NAME FROM INFORMATION_SCHEMA.SCHEMATA WHERE SCHEMA_NAME = '${DB_NAME}';" 2>/dev/null || true)
    check_user_out=$(run_mysql_admin -Nse "SELECT User FROM mysql.user WHERE User='${DB_USER}' AND Host='localhost';" 2>/dev/null || true)
    if [[ -n "$check_db_out" || -n "$check_user_out" ]]; then
        echo -e "\n   ${RED}❌ [FATAL] Database '$DB_NAME' or DB User '$DB_USER' already exists!${NC}" >&2
        echo -e "   ${YELLOW}Aborting to prevent cross-tenant database collision.${NC}" >&2
        exit 1
    fi
fi

PROVISIONING_STARTED=0

rollback_on_failure() {
    local lineno="$1"
    local exit_code="$2"
    trap - ERR
    if [ "$PROVISIONING_STARTED" -eq 1 ]; then
        PROVISIONING_STARTED=0
        echo -e "\n   ${RED}❌ [CRITICAL] Provisioning aborted at line $lineno (Exit code: $exit_code).${NC}" >&2
        echo -e "   ${YELLOW}Initiating automated atomic rollback to preserve server integrity...${NC}" >&2

        rm -f "/etc/nginx/sites-enabled/$DOMAIN" "/etc/nginx/sites-available/$DOMAIN"
        rm -f "/etc/nginx/ssl/$DOMAIN.crt" "/etc/nginx/ssl/$DOMAIN.key"
        rm -f "/etc/logrotate.d/vhost-$DOMAIN"
        rm -f "/etc/bashboard/sites/${DOMAIN}.state"
        rm -f "${slowlog_file}"*
        sed -i "/# bashboard-vhost:${escaped_domain_regex}$/d" /etc/hosts 2>/dev/null || true
        nginx -t >/dev/null 2>&1 && systemctl reload nginx 2>/dev/null || true

        rm -f "/etc/php/${PHP_VER}/fpm/pool.d/${pool_name}.conf" "$dedicated_sock"
        systemctl reload "php${PHP_VER}-fpm" 2>/dev/null || systemctl restart "php${PHP_VER}-fpm" 2>/dev/null || true

        revoke_redis_tenant_acl "$vhost_user"

        if [ "$PAYLOAD_TYPE" == "wordpress" ] && [ -n "${DB_NAME:-}" ] && [ "$DB_PREEXISTED" -eq 0 ]; then
            run_mysql_admin -e "DROP DATABASE IF EXISTS \`$DB_NAME\`; DROP USER IF EXISTS '$DB_USER'@'localhost';" 2>/dev/null || true
        fi

        if id -u "$vhost_user" >/dev/null 2>&1; then
            pkill -u "$vhost_user" -15 2>/dev/null || true
            sleep 0.2
            pkill -u "$vhost_user" -9 2>/dev/null || true
        fi

        rm -rf "/var/www/${DOMAIN:?}"
        gpasswd -d www-data "$vhost_user" >/dev/null 2>&1 || true
        userdel -f "$vhost_user" 2>/dev/null || true
        groupdel "$vhost_user" 2>/dev/null || true

        echo -e "   ${GREEN}✅ Rollback complete: Staged artifacts safely purged.${NC}" >&2
    fi
    exit "$exit_code"
}
trap 'rollback_on_failure $LINENO $?' ERR

PROVISIONING_STARTED=1

# ==============================================================================
# 8. EXECUTION PHASE: VHOST & RESOURCE ISOLATION
# ==============================================================================
clear
echo -e "${CYAN}==================================================================${NC}"
echo -e "   🚀 ${BOLD}${WHITE}Provisioning Commercial-Grade VHost for:${NC} ${YELLOW}$DOMAIN${NC}"
echo -e "${CYAN}==================================================================${NC}\n"

project_root="/var/www/$DOMAIN/public_html"
logs_dir="/var/www/$DOMAIN/logs"
php_logs_dir="/var/www/$DOMAIN/logs/php"
tmp_dir="/var/www/$DOMAIN/tmp"
nginx_conf="/etc/nginx/sites-available/$DOMAIN"
media_root="$project_root/uploads"
[ "$ENABLE_MEDIA_SUBDOMAIN" -eq 0 ] && media_root="$project_root/wp-content/uploads"

# 8.1 Dedicated Tenant User & Per-Tenant Redis ACL Provisioning
echo -e "   [1/8] Provisioning dedicated unprivileged tenant identity: ${CYAN}${vhost_user}${NC}..."

groupadd -r "$vhost_user"
useradd -r -g "$vhost_user" -s /usr/sbin/nologin -d "/var/www/$DOMAIN" -M "$vhost_user"

# Grant www-data traversal membership into tenant's primary group
usermod -a -G "$vhost_user" www-data

# Provision isolated per-tenant Redis ACL user (strictly bound to ~${pool_name}:*)
provision_redis_tenant_acl "$vhost_user" "${pool_name}:"
if [ "$REDIS_ACL_PROVISIONED" -eq 1 ]; then
    echo -e "         ${GREEN}✅ Redis SHA-256 ACL provisioned (User: ${REDIS_TENANT_USER} | Prefix: ${REDIS_TENANT_PREFIX}*)${NC}"
fi

# 8.2 Prepare Directory Hierarchy, Root-Owned ACME/Slowlog Dirs & TLS Certificates
mkdir -p "$project_root" "$logs_dir" "$php_logs_dir" "$tmp_dir" "/etc/nginx/ssl" "/etc/bashboard/sites"
mkdir -p "${ACME_WEBROOT}/.well-known/acme-challenge" "${SLOWLOG_DIR}"
chown -R root:root "${ACME_WEBROOT}"
chmod 755 "${ACME_WEBROOT}" "${ACME_WEBROOT}/.well-known" "${ACME_WEBROOT}/.well-known/acme-challenge"
chown root:root "${SLOWLOG_DIR}"
chmod 750 "${SLOWLOG_DIR}"
chmod 700 "/etc/bashboard" "/etc/bashboard/sites"
[[ "$ENABLE_MEDIA_SUBDOMAIN" -eq 1 ]] && mkdir -p "$media_root"

chown -R "$vhost_user:$vhost_user" "$tmp_dir"
chmod 700 "$tmp_dir"

cert_file="/etc/nginx/ssl/$DOMAIN.crt"
key_file="/etc/nginx/ssl/$DOMAIN.key"
if [[ ! -f "$cert_file" || ! -f "$key_file" ]]; then
    echo -e "   [2/8] Generating self-signed TLS fallback certificate..."
    openssl req -x509 -nodes -days 365 -newkey rsa:2048 \
        -keyout "$key_file" -out "$cert_file" \
        -subj "/C=US/ST=Dev/L=Infrastructure/O=Bashboard/CN=$DOMAIN" 2>/dev/null
    chmod 600 "$key_file"
fi

# 8.3 Configure PHP-FPM Pool Safely (Root-Owned Slowlog + Tenant-Owned Error Log)
safe_max_workers=$(calculate_safe_max_children)

configure_isolated_php_pool() {
    local domain="$1"
    local php_ver="$2"
    local pool_conf="/etc/php/${php_ver}/fpm/pool.d/${pool_name}.conf"

    echo -e "   [3/8] Configuring sandboxed PHP-FPM pool: ${CYAN}${pool_name}${NC} (Max Workers: ${GREEN}${safe_max_workers}${NC})..."
    mkdir -p "/etc/php/${php_ver}/fpm/pool.d" "/run/php"

    # Worker error_log lives in tenant-owned logs/php/ (written as $vhost_user)
    chown "$vhost_user:$vhost_user" "$php_logs_dir"
    chmod 750 "$php_logs_dir"
    touch "${php_logs_dir}/php_error.log"
    chown "$vhost_user:$vhost_user" "${php_logs_dir}/php_error.log"
    chmod 640 "${php_logs_dir}/php_error.log"

    # Master slowlog lives strictly in root-owned /var/log/php-fpm/ (prevents root symlink append attacks)
    touch "$slowlog_file"
    chown root:root "$slowlog_file"
    chmod 640 "$slowlog_file"

    cat > "$pool_conf" <<EOF
; ==============================================================================
; Bashboard Dedicated PHP-FPM Pool: ${domain}
; Multi-Tenancy Architecture: POSIX Isolation, Root Slowlog & OPcache Hardening
; ==============================================================================
[${pool_name}]

user = ${vhost_user}
group = ${vhost_user}

listen = ${dedicated_sock}
listen.owner = www-data
listen.group = www-data
listen.mode = 0660

pm = ondemand
pm.max_children = ${safe_max_workers}
pm.process_idle_timeout = 10s
pm.max_requests = 500

request_terminate_timeout = 120s
catch_workers_output = yes

; Isolated Worker Error Log & Root-Protected Master SlowLog
php_admin_value[error_log] = ${php_logs_dir}/php_error.log
php_admin_flag[log_errors] = on
php_admin_flag[expose_php] = off
slowlog = ${slowlog_file}
request_slowlog_timeout = 5s

; Sandboxed Temporary Storage & Session Isolation (Zero Cross-Tenant Leaks)
php_admin_value[upload_tmp_dir] = ${tmp_dir}
php_admin_value[session.save_path] = ${tmp_dir}
php_admin_value[sys_temp_dir] = ${tmp_dir}

; Strict File Access Jail (Eliminating global /tmp/ leakage)
php_admin_value[open_basedir] = /var/www/${domain}/:/dev/urandom:/usr/share/zoneinfo/

; Function Lockdown (Blocks shell spawning, env manipulation & cross-tenant OPcache introspection)
php_admin_value[disable_functions] = exec,passthru,shell_exec,system,proc_open,popen,pcntl_exec,pcntl_fork,pcntl_signal,pcntl_alarm,dl,putenv,show_source,highlight_file,proc_get_status,opcache_get_status,opcache_get_configuration,posix_kill,posix_mkfifo,posix_setpgid,posix_setsid,posix_setuid,posix_geteuid,posix_getpwuid

; Realpath Cache Performance Optimization (Neutralizes open_basedir I/O penalty)
php_admin_value[realpath_cache_size] = 4096k
php_admin_value[realpath_cache_ttl] = 600

; Hardened Execution Limits
php_value[memory_limit] = 256M
php_value[upload_max_filesize] = 128M
php_value[post_max_size] = 128M
EOF

    if ! "/usr/sbin/php-fpm${php_ver}" -t >/dev/null 2>&1; then
        echo -e "   ${RED}❌ [ERROR] PHP-FPM pool syntax validation failed!${NC}" >&2
        "/usr/sbin/php-fpm${php_ver}" -t >&2 || true
        return 1
    fi

    if systemctl is-active --quiet "php${php_ver}-fpm" 2>/dev/null; then
        systemctl reload "php${php_ver}-fpm"
    else
        systemctl enable --now "php${php_ver}-fpm"
    fi

    local retry=0
    while [ ! -S "$dedicated_sock" ] && [ "$retry" -lt 20 ]; do
        sleep 0.1
        retry=$((retry + 1))
    done

    if [ ! -S "$dedicated_sock" ]; then
        echo -e "   ${RED}❌ [ERROR] Dedicated PHP-FPM socket failed to materialize: $dedicated_sock${NC}" >&2
        return 1
    fi
}

configure_isolated_php_pool "$DOMAIN" "$PHP_VER"
php_socket="$dedicated_sock"
rebalance_all_pools

# 8.4 Compile Hardened Nginx Virtual Host Configuration (OWASP & CIS Hardened)
echo -e "   [4/8] Compiling Nginx virtual host configuration..."

rm -f /etc/nginx/sites-enabled/default

if [ ! -f "/etc/nginx/conf.d/00-bashboard-rate-limit.conf" ]; then
    mkdir -p "/etc/nginx/conf.d"
    printf "%s\n" \
        "# Bashboard Global Security Zone: Mitigates Login Brute-Force" \
        "limit_req_zone \$binary_remote_addr zone=wplogin:10m rate=10r/m;" \
        "limit_req_status 429;" > "/etc/nginx/conf.d/00-bashboard-rate-limit.conf"
fi

if [ ! -f "/etc/nginx/conf.d/00-bashboard-default-catchall.conf" ]; then
    openssl req -x509 -nodes -days 3650 -newkey rsa:2048 \
        -keyout /etc/nginx/ssl/catchall.key -out /etc/nginx/ssl/catchall.crt \
        -subj "/CN=invalid.local" 2>/dev/null
    chmod 600 /etc/nginx/ssl/catchall.key
    cat > "/etc/nginx/conf.d/00-bashboard-default-catchall.conf" <<'EOF'
# Bashboard Catch-All Default Server: Drops spoofed/unknown Host headers (444)
server {
    listen 80 default_server;
    listen [::]:80 default_server;
    listen 443 ssl default_server;
    listen [::]:443 ssl default_server;
    server_name _;
    ssl_certificate     /etc/nginx/ssl/catchall.crt;
    ssl_certificate_key /etc/nginx/ssl/catchall.key;
    return 444;
}
EOF
fi

if [ ! -f "/etc/nginx/snippets/ssl-params.conf" ]; then
    mkdir -p "/etc/nginx/snippets"
    cat > "/etc/nginx/snippets/ssl-params.conf" <<'EOF'
ssl_protocols TLSv1.2 TLSv1.3;
ssl_prefer_server_ciphers on;
ssl_ciphers "ECDHE-ECDSA-AES128-GCM-SHA256:ECDHE-RSA-AES128-GCM-SHA256:ECDHE-ECDSA-AES256-GCM-SHA384:ECDHE-RSA-AES256-GCM-SHA384";
ssl_session_cache shared:SSL:10m;
ssl_session_timeout 1d;
ssl_session_tickets off;
EOF
fi

http2_mode=$(detect_nginx_http2_mode)
listen_ssl="listen 443 ssl;"
listen_ssl_v6="listen [::]:443 ssl;"
http2_directive=""

if [ "$http2_mode" = "modern" ]; then
    http2_directive="http2 on;"
else
    listen_ssl="listen 443 ssl http2;"
    listen_ssl_v6="listen [::]:443 ssl http2;"
fi

cat > "$nginx_conf" <<EOF
# HTTP (80) -> Root-Owned ACME Webroot Responder & Canonical HTTPS Redirect
server {
    listen 80;
    listen [::]:80;
    server_name $DOMAIN www.$DOMAIN;

    location ^~ /.well-known/acme-challenge/ {
        root $ACME_WEBROOT;
        default_type "text/plain";
        try_files \$uri =404;
    }

    location / {
        return 301 https://$DOMAIN\$request_uri;
    }
}

# HTTPS (443) -> Canonical Redirect: www -> non-www
server {
    $listen_ssl
    $listen_ssl_v6
    $http2_directive
    server_name www.$DOMAIN;

    ssl_certificate     $cert_file;
    ssl_certificate_key $key_file;
    include snippets/ssl-params.conf;

    return 301 https://$DOMAIN\$request_uri;
}

# Primary Domain Virtual Host
server {
    $listen_ssl
    $listen_ssl_v6
    $http2_directive
    server_name $DOMAIN;

    root $project_root;
    index index.php index.html;

    ssl_certificate     $cert_file;
    ssl_certificate_key $key_file;
    include snippets/ssl-params.conf;

    access_log $logs_dir/nginx_access.log;
    error_log  $logs_dir/nginx_error.log;

    server_tokens off;
    client_max_body_size 256M;

    # Baseline Security Headers
    add_header X-Content-Type-Options "nosniff" always;
    add_header X-Frame-Options "SAMEORIGIN" always;
    add_header Referrer-Policy "strict-origin-when-cross-origin" always;

    # 1. Protect hidden files (.git, .env, .htaccess) while permitting ACME validation
    location ^~ /.well-known/acme-challenge/ {
        root $ACME_WEBROOT;
        default_type "text/plain";
        try_files \$uri =404;
    }

    location ~ /\.(?!well-known) {
        deny all;
    }

    # 2. Block sensitive project, dependency, lock and configuration files
    location ~* ^/(?:.*/)?(?:wp-config(?:-sample)?\.php|readme\.html|license\.txt|composer\.(?:json|lock)|package(?:-lock)?\.json|yarn\.lock|phpunit\.xml(?:\.dist)?)$ {
        deny all;
    }

    # 3. Block dump, database, backup and log files
    location ~* \.(?:bak|old|orig|save|sql|log|swp)$ {
        deny all;
    }

    # 4. Zero-Trust Media Sandboxing + Hidden/Sensitive Ext Block + Static Asset Caching
    #    (Regex blocks repeated inside ^~ locations because ^~ halts server-level regex matching)
    location ^~ /wp-content/uploads/ {
        try_files \$uri =404;
        location ~ /\. {
            deny all;
        }
        location ~* \.(?:php|phtml|phar|bak|old|orig|save|sql|log|swp)$ {
            deny all;
        }
        location ~* \.(?:js|css|png|jpg|jpeg|gif|ico|svg|webp|avif|woff|woff2|mp4|pdf)$ {
            expires 30d;
            add_header X-Content-Type-Options "nosniff" always;
            add_header X-Frame-Options "SAMEORIGIN" always;
            add_header Referrer-Policy "strict-origin-when-cross-origin" always;
            access_log off;
            log_not_found off;
        }
    }
    location ^~ /uploads/ {
        try_files \$uri =404;
        location ~ /\. {
            deny all;
        }
        location ~* \.(?:php|phtml|phar|bak|old|orig|save|sql|log|swp)$ {
            deny all;
        }
        location ~* \.(?:js|css|png|jpg|jpeg|gif|ico|svg|webp|avif|woff|woff2|mp4|pdf)$ {
            expires 30d;
            add_header X-Content-Type-Options "nosniff" always;
            add_header X-Frame-Options "SAMEORIGIN" always;
            add_header Referrer-Policy "strict-origin-when-cross-origin" always;
            access_log off;
            log_not_found off;
        }
    }

    # 5. WordPress Core Permalinks Router
    location / {
        try_files \$uri \$uri/ /index.php?\$args;
    }

    # 6. Block XML-RPC Amplification & Brute-Force Vectors
    location = /xmlrpc.php {
        deny all;
        access_log off;
        log_not_found off;
    }

    # 7. Login Brute-Force Rate Limiting (Burst: 5, Dedicated Pool Socket)
    location = /wp-login.php {
        limit_req zone=wplogin burst=5 nodelay;
        include snippets/fastcgi-php.conf;
        fastcgi_pass unix:$php_socket;
        fastcgi_param SCRIPT_FILENAME \$document_root\$fastcgi_script_name;
        fastcgi_read_timeout 120s;
        fastcgi_buffers 16 16k;
        fastcgi_buffer_size 32k;
    }

    # 8. FastCGI PHP Handler (Mapped strictly to Tenant Isolated Pool)
    location ~ \.php$ {
        include snippets/fastcgi-php.conf;
        fastcgi_pass unix:$php_socket;
        fastcgi_param SCRIPT_FILENAME \$document_root\$fastcgi_script_name;
        fastcgi_read_timeout 120s;
        fastcgi_buffers 16 16k;
        fastcgi_buffer_size 32k;
    }

    # 9. Static Assets Caching & Disk I/O Optimization
    location ~* \.(?:js|css|png|jpg|jpeg|gif|ico|svg|webp|avif|woff|woff2)$ {
        expires 30d;
        add_header X-Content-Type-Options "nosniff" always;
        add_header X-Frame-Options "SAMEORIGIN" always;
        add_header Referrer-Policy "strict-origin-when-cross-origin" always;
        access_log off;
        log_not_found off;
    }

    location = /favicon.ico { log_not_found off; access_log off; }
    location = /robots.txt  { log_not_found off; access_log off; try_files \$uri /index.php?\$args; }
}
EOF

# Append Isolated Media Subdomain HTTP + HTTPS blocks if requested by operator
if [ "$ENABLE_MEDIA_SUBDOMAIN" -eq 1 ]; then
cat >> "$nginx_conf" <<EOF

# HTTP (80) -> ACME Responder & HTTPS Redirect for uploads.$DOMAIN
server {
    listen 80;
    listen [::]:80;
    server_name uploads.$DOMAIN;

    location ^~ /.well-known/acme-challenge/ {
        root $ACME_WEBROOT;
        default_type "text/plain";
        try_files \$uri =404;
    }

    location / {
        return 301 https://uploads.$DOMAIN\$request_uri;
    }
}

# Isolated Uploads Media Subdomain Host
server {
    $listen_ssl
    $listen_ssl_v6
    $http2_directive
    server_name uploads.$DOMAIN;

    root $media_root;
    index index.html;

    ssl_certificate     $cert_file; # bashboard-ssl-uploads
    ssl_certificate_key $key_file; # bashboard-ssl-uploads
    include snippets/ssl-params.conf;

    access_log $logs_dir/uploads_access.log;
    error_log  $logs_dir/uploads_error.log;

    server_tokens off;
    client_max_body_size 256M;

    add_header X-Content-Type-Options "nosniff" always;

    location ^~ /.well-known/acme-challenge/ {
        root $ACME_WEBROOT;
        default_type "text/plain";
        try_files \$uri =404;
    }

    location ~ /\. {
        deny all;
    }

    location / {
        try_files \$uri \$uri/ =404;
    }

    # Zero-Trust Policy: Terminate executable scripts & sensitive backup/log extensions
    location ~* \.(?:php|phtml|phar|bak|old|orig|save|sql|log|swp)$ {
        deny all;
    }

    location ~* \.(?:js|css|png|jpg|jpeg|gif|ico|svg|webp|avif|mp4|pdf)$ {
        expires 365d;
        add_header Access-Control-Allow-Origin "*" always;
        add_header X-Content-Type-Options "nosniff" always;
        access_log off;
    }
}
EOF
fi

# Pre-create Nginx log files owned by www-data before Nginx reload (CVE-2016-1247 Safe)
touch "$logs_dir/nginx_access.log" "$logs_dir/nginx_error.log"
if [ "$ENABLE_MEDIA_SUBDOMAIN" -eq 1 ]; then
    touch "$logs_dir/uploads_access.log" "$logs_dir/uploads_error.log"
fi
chown www-data:"$vhost_user" "$logs_dir"/*_access.log "$logs_dir"/*_error.log
chmod 640 "$logs_dir"/*_access.log "$logs_dir"/*_error.log

ln -sf "$nginx_conf" "/etc/nginx/sites-enabled/$DOMAIN"

if nginx_test_output=$(nginx -t 2>&1); then
    systemctl reload nginx
    echo -e "   ${GREEN}✅ Nginx Virtual Host validated and reloaded successfully.${NC}"
else
    echo -e "   ${RED}❌ [ERROR] Nginx configuration test failed!${NC}" >&2
    echo -e "${YELLOW}${nginx_test_output}${NC}" >&2
    # Explicitly invoke rollback (exit 1 inside 'else' does not trigger ERR trap)
    rollback_on_failure "$LINENO" 1
fi

# ------------------------------------------------------------------------------
# 9. DATABASE PROVISIONING (For WordPress Payload)
# ------------------------------------------------------------------------------
if [ "$PAYLOAD_TYPE" == "wordpress" ]; then
    echo -e "\n   [5/8] Initializing Database & Dedicated Credentials..."

    run_mysql_admin <<EOSQL
CREATE DATABASE \`$DB_NAME\` CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
CREATE USER '$DB_USER'@'localhost' IDENTIFIED BY '$DB_PASS';
GRANT ALL PRIVILEGES ON \`$DB_NAME\`.* TO '$DB_USER'@'localhost';
FLUSH PRIVILEGES;
EOSQL
    echo -e "   ${GREEN}✅ Database \`$DB_NAME\` and isolated user \`$DB_USER\` provisioned.${NC}"
fi

# ------------------------------------------------------------------------------
# 10. APPLICATION PAYLOAD DEPLOYMENT & HEADLESS STAGING
# ------------------------------------------------------------------------------
setup_url="https://$DOMAIN/"

if [ "$PAYLOAD_TYPE" == "wordpress" ]; then
    echo -e "\n   [6/8] Staging WordPress Core & Generating Zero-Leak wp-config.php..."

    rm -rf "$tmp_dir/wp-latest.zip" "$tmp_dir/wp-latest.zip.sha1" "$tmp_dir/wordpress"
    wget -qO "$tmp_dir/wp-latest.zip" https://wordpress.org/latest.zip
    wget -qO "$tmp_dir/wp-latest.zip.sha1" https://wordpress.org/latest.zip.sha1
    wp_expected_sha1=$(tr -d '[:space:]' < "$tmp_dir/wp-latest.zip.sha1")
    if [[ ! "$wp_expected_sha1" =~ ^[0-9a-fA-F]{40}$ ]] || ! echo "${wp_expected_sha1}  ${tmp_dir}/wp-latest.zip" | sha1sum -c - >/dev/null 2>&1; then
        echo -e "   ${RED}❌ [FATAL] WordPress latest.zip SHA-1 checksum verification failed!${NC}" >&2
        rollback_on_failure "$LINENO" 1
    fi
    unzip -q -o "$tmp_dir/wp-latest.zip" -d "$tmp_dir/"

    cp -a "$tmp_dir/wordpress/." "$project_root/"
    rm -rf "$tmp_dir/wp-latest.zip" "$tmp_dir/wp-latest.zip.sha1" "$tmp_dir/wordpress"
    mkdir -p "$media_root"

    WP_PHP_BIN="php"
    [[ -x "/usr/bin/php${PHP_VER}" ]] && WP_PHP_BIN="/usr/bin/php${PHP_VER}"

    extra_wp_php="define( 'FS_METHOD', 'direct' );"
    if [ "$REDIS_ACL_PROVISIONED" -eq 1 ]; then
        extra_wp_php="${extra_wp_php}
define( 'WP_REDIS_HOST', '127.0.0.1' );
define( 'WP_REDIS_PORT', 6379 );
define( 'WP_REDIS_PREFIX', '${REDIS_TENANT_PREFIX}' );
define( 'WP_REDIS_PASSWORD', [ '${REDIS_TENANT_USER}', '__BASHBOARD_REDISPASS__' ] );"
    fi

    # Create wp-config.php under umask 077 with placeholder secrets (--skip-check avoids testing placeholder)
    (
        umask 077
        printf "%s\n" "$extra_wp_php" | "$WP_PHP_BIN" /usr/local/bin/wp core config \
            --dbname="$DB_NAME" \
            --dbuser="$DB_USER" \
            --dbpass="__BASHBOARD_DBPASS__" \
            --dbhost="localhost" \
            --path="$project_root" \
            --allow-root \
            --skip-plugins \
            --skip-themes \
            --skip-check \
            --extra-php
        chmod 600 "$project_root/wp-config.php"
        BASHBOARD_DBPASS="$DB_PASS" BASHBOARD_REDISPASS="$REDIS_TENANT_PASS" "$WP_PHP_BIN" -r '
            $f = $argv[1];
            $c = file_get_contents($f);
            $dbp = getenv("BASHBOARD_DBPASS");
            $rdp = getenv("BASHBOARD_REDISPASS");
            $c = str_replace("__BASHBOARD_DBPASS__", addcslashes($dbp, "\\'\''"), $c);
            if ($rdp !== false && $rdp !== "") {
                $c = str_replace("__BASHBOARD_REDISPASS__", addcslashes($rdp, "\\'\''"), $c);
            }
            file_put_contents($f, $c);
        ' "$project_root/wp-config.php"
    )

    # Verify live DB connectivity with real password via MYSQL_PWD (Zero /proc exposure)
    MYSQL_PWD="$DB_PASS" "$DB_BIN" -u "$DB_USER" "$DB_NAME" -e "SELECT 1;" >/dev/null

    echo -e "   ${GREEN}✅ Headless wp-config.php configured & DB verified (FS_METHOD=direct).${NC}"
    setup_url="https://$DOMAIN/wp-admin/install.php"
else
    echo -e "\n   [6/8] Creating Blank Site placeholder..."
    cat > "$project_root/index.php" <<EOF
<!DOCTYPE html>
<html lang="en">
<head>
    <meta charset="UTF-8">
    <title>$DOMAIN - Site Ready</title>
    <style>
        body { font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif; text-align: center; padding: 10% 5%; background: #0f172a; color: #f8fafc; }
        .card { background: #1e293b; border-radius: 12px; padding: 40px; display: inline-block; max-width: 600px; box-shadow: 0 10px 25px rgba(0,0,0,0.5); }
        h1 { color: #38bdf8; margin-top: 0; }
        p { color: #94a3b8; line-height: 1.6; }
        .badge { background: #0284c7; color: white; padding: 4px 12px; border-radius: 9999px; font-size: 14px; font-weight: bold; }
    </style>
</head>
<body>
    <div class="card">
        <span class="badge">Bashboard VHost Ready</span>
        <h1>$DOMAIN</h1>
        <p>This virtual host is successfully provisioned and serving over HTTPS with an isolated PHP-FPM pool.</p>
        <p><small>Tenant User: ${vhost_user} | Concurrency Ceiling: ${safe_max_workers}</small></p>
    </div>
</body>
</html>
EOF
    echo -e "   ${GREEN}✅ Blank placeholder index.php created.${NC}"
fi

# ------------------------------------------------------------------------------
# 11. ZERO-TRUST POSIX ISOLATION & SPLIT-DIR SYMLINK-SAFE LOGROTATE
# ------------------------------------------------------------------------------
echo -e "   [7/8] Applying Root-Anchored POSIX isolation & Split-Dir Logrotate..."

# 1. Root-Anchored Base Directory (root:$vhost_user 750)
chown -h "root:$vhost_user" "/var/www/$DOMAIN"
chmod 750 "/var/www/$DOMAIN"

# 2. Web payload owned by tenant: Allows one-click plugin/theme updates directly from WP Dashboard
chown -h -P -R "$vhost_user:$vhost_user" "$project_root"
runuser -u "$vhost_user" -- find "$project_root" -type d -exec chmod 755 {} +
runuser -u "$vhost_user" -- find "$project_root" -type f -exec chmod 644 {} +

# 3. wp-config.php restricted to tenant user (600)
if [ -f "$project_root/wp-config.php" ] && [ ! -L "$project_root/wp-config.php" ]; then
    chown -h "$vhost_user:$vhost_user" "$project_root/wp-config.php"
    runuser -u "$vhost_user" -- chmod 600 "$project_root/wp-config.php"
fi

# 4. Split Logs Hierarchy:
#    - logs/     -> www-data:$vhost_user (750): Tenant read-only (CVE-2016-1247 immune)
#    - logs/php/ -> $vhost_user:$vhost_user (750): Worker error log only (slowlog is in root-owned /var/log/php-fpm/)
chown -h "www-data:$vhost_user" "$logs_dir"
chmod 750 "$logs_dir"
chown -h "$vhost_user:$vhost_user" "$php_logs_dir"
chmod 750 "$php_logs_dir"

# 5. Dedicated Logrotate Drop-in (3 isolated tiers: Nginx, Worker PHP error_log, Root Master slowlog)
cat > "/etc/logrotate.d/vhost-$DOMAIN" <<EOF
# Bashboard Dedicated Logrotate Policy for $DOMAIN (CVE-2016-1247 & Symlink Safe)
$logs_dir/nginx_*.log $logs_dir/uploads_*.log {
    su www-data $vhost_user
    daily
    missingok
    rotate 14
    compress
    delaycompress
    notifempty
    create 0640 www-data $vhost_user
    sharedscripts
    postrotate
        if systemctl is-active --quiet nginx.service 2>/dev/null; then
            systemctl kill -s USR1 nginx.service 2>/dev/null || true
        elif [ -s /run/nginx.pid ]; then
            kill -USR1 \$(cat /run/nginx.pid) 2>/dev/null || true
        fi
    endscript
}

$php_logs_dir/php_*.log {
    su $vhost_user $vhost_user
    daily
    missingok
    rotate 14
    compress
    delaycompress
    notifempty
    copytruncate
}

$slowlog_file {
    su root root
    daily
    missingok
    rotate 14
    compress
    delaycompress
    notifempty
    copytruncate
}
EOF

# 6. Authoritative Root-Owned State Manifest (Stored strictly in /etc/bashboard/sites/)
(
    umask 077
    cat > "/etc/bashboard/sites/${DOMAIN}.state" <<EOF
DOMAIN=$DOMAIN
TENANT_USER=$vhost_user
POOL_NAME=$pool_name
DB_NAME=$DB_NAME
DB_USER=$DB_USER
PHP_VER=$PHP_VER
REDIS_USER=$REDIS_TENANT_USER
REDIS_PREFIX=$REDIS_TENANT_PREFIX
SLOWLOG_FILE=$slowlog_file
CREATED_AT=$(date -u +%s)
EOF
    chown root:root "/etc/bashboard/sites/${DOMAIN}.state"
    chmod 600 "/etc/bashboard/sites/${DOMAIN}.state"
)
rm -f "/var/www/$DOMAIN/.bashboard-state" 2>/dev/null || true

# 7. Deploy Hardened Global 'domain' CLI Helper & Bash Completion (Zero Injection)
cat > "/usr/local/bin/domain" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
dom="${1:-}"
if [[ -z "$dom" ]]; then
    echo "Available isolated virtual hosts:"
    sudo find /var/www -mindepth 1 -maxdepth 1 -type d ! -name "html" ! -name "_acme-challenge" -printf "  - %f\n" 2>/dev/null | sort
    echo "Usage: domain <domain.com>"
    exit 1
fi

dom=$(echo "$dom" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')
if [[ ! "$dom" =~ ^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z0-9-]{2,63}$ ]] || [ "${#dom}" -gt 253 ]; then
    echo "❌ Error: Invalid domain format." >&2
    exit 1
fi

if ! sudo test -d "/var/www/$dom/public_html"; then
    echo "❌ Error: Virtual host '/var/www/$dom/public_html' not found!" >&2
    exit 1
fi

vuser=""
if sudo test -f "/etc/bashboard/sites/${dom}.state"; then
    vuser=$(sudo grep -E '^TENANT_USER=' "/etc/bashboard/sites/${dom}.state" 2>/dev/null | cut -d'=' -f2- || true)
fi
if [[ -z "$vuser" ]]; then
    vuser=$(sudo stat -c '%U' "/var/www/$dom/public_html" 2>/dev/null || true)
fi

if [[ ! "$vuser" =~ ^v_[a-z0-9_]+$ ]] || [ "$vuser" = "v_pma_sys" ]; then
    echo "❌ Error: Refusing to switch to unverified user '$vuser'." >&2
    exit 1
fi

uhome=$(getent passwd "$vuser" 2>/dev/null | cut -d: -f6 || true)
if [[ "$uhome" != "/var/www/$dom" ]]; then
    echo "❌ Error: Tenant home directory mismatch for '$vuser'." >&2
    exit 1
fi

echo -e "\033[1;36m>>> Entering isolated shell for \033[1;33m$dom\033[1;36m (Tenant: \033[1;32m$vuser\033[1;36m) — Type 'exit' to return <<<\033[0m"
exec sudo -u "$vuser" -- env HOME="/var/www/$dom" TMPDIR="/var/www/$dom/tmp" \
    bash -c 'cd "$1" && exec /bin/bash' _ "/var/www/$dom/public_html"
EOF
chmod 755 "/usr/local/bin/domain"

if [ -d "/etc/bash_completion.d" ]; then
    cat > "/etc/bash_completion.d/bashboard-domain" <<'EOF'
_bashboard_domain_complete() {
    local cur="${COMP_WORDS[COMP_CWORD]}"
    local sites=""
    if [ -d /etc/nginx/sites-available ]; then
        sites=$(find /etc/nginx/sites-available -maxdepth 1 -type f ! -name "default" ! -name "html" -printf "%f " 2>/dev/null)
    fi
    COMPREPLY=( $(compgen -W "$sites" -- "$cur") )
}
complete -F _bashboard_domain_complete domain
EOF
fi

# ------------------------------------------------------------------------------
# 12. LET'S ENCRYPT AUTOMATION ENGINE (Root-Owned ACME Webroot & DNS Pre-Flight)
# ------------------------------------------------------------------------------
resolve_public_ip() {
    local target_d="$1"
    local ip=""

    if command -v dig >/dev/null 2>&1; then
        for ns in 1.1.1.1 8.8.8.8 9.9.9.9; do
            ip=$(dig +short +time=2 +tries=1 @"$ns" "$target_d" A 2>/dev/null \
                | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | head -n1 || true)
            if [[ -n "$ip" ]]; then
                echo "$ip"
                return 0
            fi
        done
    fi

    for doh_endpoint in \
        "https://1.1.1.1/dns-query?name=${target_d}&type=A" \
        "https://8.8.8.8/resolve?name=${target_d}&type=A"; do
        ip=$(curl -4 -s --connect-timeout 3 -m 4 -H "accept: application/dns-json" "$doh_endpoint" 2>/dev/null \
            | grep -oE '"data":"[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+"' \
            | tail -n1 | cut -d'"' -f4 || true)
        if [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
            echo "$ip"
            return 0
        fi
    done

    if command -v host >/dev/null 2>&1; then
        for ns in 1.1.1.1 8.8.8.8; do
            ip=$(host -t A -W 2 "$target_d" "$ns" 2>/dev/null \
                | awk '/has address/ {print $NF}' | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | head -n1 || true)
            if [[ -n "$ip" ]]; then
                echo "$ip"
                return 0
            fi
        done
    fi

    echo ""
}

get_server_public_ips() {
    local ips=()
    local nic_ip cached_ip ext_ip

    if command -v ip >/dev/null 2>&1; then
        while IFS= read -r nic_ip; do
            [[ -n "$nic_ip" ]] && ips+=("$nic_ip")
        done < <(ip -4 addr show scope global 2>/dev/null \
            | awk '/inet / {split($2, a, "/"); print a[1]}' \
            | grep -vE '^(10\.|127\.|169\.254\.|172\.(1[6-9]|2[0-9]|3[0-1])\.|192\.168\.|100\.(6[4-9]|[7-9][0-9]|1[0-1][0-9]|12[0-7])\.)' || true)
    fi

    if [ -f "/run/bashboard_ip" ]; then
        cached_ip=$(cat "/run/bashboard_ip" 2>/dev/null | tr -d '[:space:]' || true)
        [[ "$cached_ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] && ips+=("$cached_ip")
    fi

    if [ ${#ips[@]} -eq 0 ]; then
        for ip_url in "https://api.ipify.org" "https://icanhazip.com" "https://ifconfig.me/ip"; do
            ext_ip=$(curl -4 -s --noproxy '*' --connect-timeout 3 -m 4 "$ip_url" 2>/dev/null | tr -d '[:space:]' || true)
            if [[ "$ext_ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
                ips+=("$ext_ip")
                break
            fi
        done
    fi

    if [ ${#ips[@]} -gt 0 ]; then
        printf "%s\n" "${ips[@]}" | awk '!seen[$0]++'
    fi
}

issue_letsencrypt_ssl() {
    local domain="$1"
    local enable_media="${2:-0}"

    echo -e "\n   [8/8] Automated Let's Encrypt TLS Engine (Root ACME Webroot)..."

    if ! command -v certbot >/dev/null 2>&1; then
        echo -e "         Installing Certbot ACME client..."
        export DEBIAN_FRONTEND=noninteractive
        apt-get -o DPkg::Lock::Timeout=60 update -qq && apt-get -o DPkg::Lock::Timeout=60 install -y -qq certbot python3-certbot-nginx
    fi

    local server_ips=()
    while IFS= read -r sip; do
        [[ -n "$sip" ]] && server_ips+=("$sip")
    done < <(get_server_public_ips)

    local primary_server_ip="${server_ips[0]:-Unknown}"

    echo -e "         Executing pre-flight DNS verification against public nameservers..."
    local candidate_domains=("$domain" "www.$domain")
    [[ "$enable_media" -eq 1 ]] && candidate_domains+=("uploads.$domain")

    local verified_domains=()
    local uploads_verified=0

    for d in "${candidate_domains[@]}"; do
        local resolved_ip match_found=0
        resolved_ip=$(resolve_public_ip "$d")

        if [[ -n "$resolved_ip" ]] && [ ${#server_ips[@]} -gt 0 ]; then
            for sip in "${server_ips[@]}"; do
                if [[ "$resolved_ip" == "$sip" ]]; then
                    match_found=1
                    break
                fi
            done
        fi

        if [ "$match_found" -eq 1 ]; then
            verified_domains+=("$d")
            [[ "$d" == "uploads.$domain" ]] && uploads_verified=1
        else
            if [[ "$d" == "$domain" ]]; then
                echo -e "         ${YELLOW}⚠️  DNS pre-flight check bypassed for primary domain '$d':${NC}"
                echo -e "            Domain points to : ${RED}${resolved_ip:-Unresolved}${NC}"
                echo -e "            Server Public IP : ${GREEN}${primary_server_ip}${NC}"
                echo -e "         ${YELLOW}Skipping Let's Encrypt request to avoid Rate-Limit lockouts.${NC}"
                echo -e "         ${GRAY}Self-signed fallback certificate remains active.${NC}"
                return 0
            else
                echo -e "         ${YELLOW}ℹ️  Subdomain '$d' DNS is ${RED}${resolved_ip:-Unresolved}${YELLOW} (expected ${GREEN}${primary_server_ip}${YELLOW}). Excluding '$d' from cert request.${NC}"
            fi
        fi
    done

    local domain_args=()
    for d in "${verified_domains[@]}"; do
        domain_args+=("-d" "$d")
    done

    # Use strictly root-owned ACME webroot (immune to tenant symlink attacks on renewals)
    mkdir -p "${ACME_WEBROOT}/.well-known/acme-challenge"
    chown -R root:root "${ACME_WEBROOT}"
    chmod 755 "${ACME_WEBROOT}" "${ACME_WEBROOT}/.well-known" "${ACME_WEBROOT}/.well-known/acme-challenge"

    echo -e "         DNS verified for [${verified_domains[*]}]! Requesting official TLS certificate..."
    if certbot certonly --webroot -w "${ACME_WEBROOT}" \
        --cert-name "$domain" \
        --non-interactive --agree-tos \
        --register-unsafely-without-email \
        --keep-until-expiring \
        "${domain_args[@]}" >> /var/log/bashboard_ssl.log 2>&1; then

        local le_fullchain="/etc/letsencrypt/live/${domain}/fullchain.pem"
        local le_privkey="/etc/letsencrypt/live/${domain}/privkey.pem"

        if [[ -f "$le_fullchain" && -f "$le_privkey" ]]; then
            local esc_cert="${cert_file//./\\.}"
            local esc_key="${key_file//./\\.}"
            local esc_le_fullchain="${le_fullchain//./\\.}"
            local esc_le_privkey="${le_privkey//./\\.}"

            if [ "$enable_media" -eq 1 ] && [ "$uploads_verified" -eq 0 ]; then
                # Preserve self-signed fallback cert on uploads.$domain if it wasn't verified in SAN
                sed -i "/# bashboard-ssl-uploads$/! s|ssl_certificate[[:space:]]\+${esc_cert};|ssl_certificate     $le_fullchain;|g" "$nginx_conf"
                sed -i "/# bashboard-ssl-uploads$/! s|ssl_certificate_key[[:space:]]\+${esc_key};|ssl_certificate_key $le_privkey;|g" "$nginx_conf"
            else
                sed -i "s|ssl_certificate[[:space:]]\+${esc_cert};|ssl_certificate     $le_fullchain;|g" "$nginx_conf"
                sed -i "s|ssl_certificate_key[[:space:]]\+${esc_key};|ssl_certificate_key $le_privkey;|g" "$nginx_conf"
            fi

            if nginx -t >/dev/null 2>&1; then
                systemctl reload nginx
                if [ "$enable_media" -eq 0 ] || [ "$uploads_verified" -eq 1 ]; then
                    rm -f "$cert_file" "$key_file"
                fi
                echo -e "         ${GREEN}✅ Let's Encrypt certificate cleanly bound for: ${verified_domains[*]}${NC}"
            else
                sed -i "s|ssl_certificate[[:space:]]\+${esc_le_fullchain};|ssl_certificate     $cert_file;|g" "$nginx_conf"
                sed -i "s|ssl_certificate_key[[:space:]]\+${esc_le_privkey};|ssl_certificate_key $key_file;|g" "$nginx_conf"
                echo -e "         ${RED}❌ Nginx reload failed with new cert; reverted to self-signed fallback.${NC}"
            fi
        fi

        mkdir -p /etc/letsencrypt/renewal-hooks/deploy
        cat > /etc/letsencrypt/renewal-hooks/deploy/bashboard-nginx-reload.sh <<'EOF'
#!/usr/bin/env bash
nginx -t >/dev/null 2>&1 && systemctl reload nginx 2>/dev/null || true
EOF
        chmod 755 /etc/letsencrypt/renewal-hooks/deploy/bashboard-nginx-reload.sh
        systemctl enable --now certbot.timer >/dev/null 2>&1 || true
    else
        echo -e "         ${RED}❌ Certbot issuance failed! Check /var/log/bashboard_ssl.log for details.${NC}"
        echo -e "         ${GRAY}Self-signed fallback certificate remains active.${NC}"
    fi
}

if [ "$ENABLE_LETSENCRYPT" -eq 1 ]; then
    issue_letsencrypt_ssl "$DOMAIN" "$ENABLE_MEDIA_SUBDOMAIN" || true
fi

# ------------------------------------------------------------------------------
# 12.5 TAGGED LOCAL LOOPBACK PINNING (/etc/hosts)
# ------------------------------------------------------------------------------
extra_hosts_entries=""
[ "$ENABLE_MEDIA_SUBDOMAIN" -eq 1 ] && extra_hosts_entries="uploads.$DOMAIN"

if ! grep -qE "[[:space:]]${escaped_domain_regex}([[:space:]]|$)" /etc/hosts; then
    echo "127.0.0.1 $DOMAIN www.$DOMAIN ${extra_hosts_entries} # bashboard-vhost:${DOMAIN}" >> /etc/hosts
    echo -e "   ${GREEN}✅ Local Loopback Pinned: 127.0.0.1 mapped to ${DOMAIN} (/etc/hosts).${NC}"
fi

trap - ERR

# ------------------------------------------------------------------------------
# 13. FINAL DEPLOYMENT SUMMARY REPORT
# ------------------------------------------------------------------------------
echo -e "\n${GREEN}=================================================================="
echo -e "   🎉 Virtual Host & Environment Provisioned Successfully!"
echo -e "==================================================================${NC}"
echo -e "Primary Domain:        ${YELLOW}https://$DOMAIN${NC}"
echo -e "Canonical Redirect:    ${WHITE}https://www.$DOMAIN -> https://$DOMAIN (301)${NC}"
[[ "$ENABLE_MEDIA_SUBDOMAIN" -eq 1 ]] && echo -e "Uploads Subdomain:     ${YELLOW}https://uploads.$DOMAIN${NC} (Root: ${WHITE}$media_root${NC})"
echo -e "Payload Architecture:  ${WHITE}$( [ "$PAYLOAD_TYPE" == "wordpress" ] && echo "Standard WordPress" || echo "Blank Site" )${NC}"
echo -e "Isolated Tenant User:  ${CYAN}${vhost_user}${NC} (32-Bit Hash | Root-Anchored Parent 750)"
echo -e "Enter Tenant Shell:    ${YELLOW}domain $DOMAIN${NC}"
echo -e "Temp & Session Sandbox:${WHITE}$tmp_dir${NC} ${GREEN}(chmod 700 / sys_temp_dir)${NC}"
echo -e "PHP-FPM Worker Ceiling:${WHITE}${safe_max_workers} Workers${NC} ${GREEN}(Rebalanced & OPcache Guarded)${NC}"
echo -e "ACME TLS Webroot:      ${WHITE}${ACME_WEBROOT}${NC} ${GREEN}(Root-Owned Symlink Immune)${NC}"
echo -e "Dedicated Logrotate:   ${WHITE}/etc/logrotate.d/vhost-$DOMAIN${NC} ${GREEN}(3-Tier Isolated)${NC}"
echo -e "Web Setup Entrypoint:  ${CYAN}$setup_url${NC}"

if [ "$REDIS_ACL_PROVISIONED" -eq 1 ]; then
    echo -e "------------------------------------------------------------------"
    echo -e "Redis SHA-256 ACL Isolation (Pre-configured in wp-config.php):"
    echo -e "  - Redis ACL User:    ${YELLOW}$REDIS_TENANT_USER${NC}"
    echo -e "  - Redis Key Prefix:  ${YELLOW}${REDIS_TENANT_PREFIX}*${NC}"
    echo -e "  - Redis ACL Pass:    ${YELLOW}$REDIS_TENANT_PASS${NC}"
fi

if [ "$PAYLOAD_TYPE" == "wordpress" ]; then
    echo -e "------------------------------------------------------------------"
    echo -e "Database Details (Configured automatically via CLI):"
    echo -e "  - DB Name:           ${YELLOW}$DB_NAME${NC}"
    echo -e "  - DB User:           ${YELLOW}$DB_USER${NC}"
    echo -e "  - DB Password:       ${YELLOW}$DB_PASS${NC}"
    echo -e "  - DB Host:           ${YELLOW}localhost${NC}"
fi

echo -e "------------------------------------------------------------------"
echo -e "Logs & Diagnostic Paths:"
echo -e "  - Slow Queries (Root):${WHITE}${slowlog_file}${NC}"
echo -e "  - PHP Error Stream:   ${WHITE}${php_logs_dir}/php_error.log${NC}"
echo -e "  - Nginx Access Stream:${WHITE}${logs_dir}/nginx_access.log${NC}"
echo -e "  - Nginx Error Stream: ${WHITE}${logs_dir}/nginx_error.log${NC}"
echo -e "${GREEN}==================================================================${NC}"
exit 0