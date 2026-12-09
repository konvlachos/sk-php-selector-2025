#!/bin/bash
# ==============================================================================
# Skamasle PHP SELECTOR for VestaCP (CentOS/RHEL 6/7)
# Extended & Hardened by Konstantinos Vlachos — version 4.1
#
# Features:
#   - Supports Remi SCL PHP 5.4 → 8.3 (Remi stopped EL7 builds at 8.3)
#   - Preserves system PHP (/usr/bin/php) – no upgrades, no replacements:
#     SCL packages come from the remi-safe repo only; the remi-phpXX repos
#     (which replace the system PHP) are never enabled.
#   - Installs parallel SCL versions (phpXX-php) under /opt/remi/phpXX/
#   - Auto-installs EPEL and the Remi repo if missing
#   - Writes the Vesta templates itself (no download):
#       * sk-phpXX      Apache + mod_fcgid (php-cgi wrapper), like upstream
#       * sk-phpXX-fpm  Apache + PHP-FPM (one pool + socket per domain),
#                       with --with-fpm; built from Vesta's own phpfcgid template
#   - Safe re-run (idempotent)
#   - Flags:
#       --with-fpm          Install phpXX-php-fpm, the sk-phpXX-fpm templates and pools
#       --with-extras       Install extra modules (pspell, imap, ldap, gmp, tidy, memcache, pecl-zip)
#       --force             Reinstall packages, apply .rpmnew configs (old ones backed up)
#       --with-deps         Detect missing PHP extensions & install their packages (intl/imagick/redis/etc)
#       --with-redis-server Install Redis server (daemon) on the system
#
# Notes:
#   - “dependencies” here means *PHP extensions* required by apps (Nextcloud/ownCloud/WordPress/etc).
#   - FPM pools are written for the domains that use an sk-phpXX-fpm template
#     (from /usr/local/vesta/data/users/*/web.conf), and by the template's
#     trigger whenever a domain is switched to it in Vesta.
# ==============================================================================

set -euo pipefail

# --------------------------- Configuration -----------------------------------
LOGFILE="/var/log/skphp.log"
VESTA_DIR="/usr/local/vesta"
TEMPLATE_DIR_HTTPD="${VESTA_DIR}/data/templates/web/httpd"
TEMPLATE_DIR_NGINX="${VESTA_DIR}/data/templates/web/nginx"
REMI_REPO_FILE="/etc/yum.repos.d/remi.repo"
BACKUP_DIR="/root/sk-php-selector-backup-$(date +%Y%m%d-%H%M%S)"

SUPPORTED=(54 55 56 70 71 72 73 74 80 81 82 83)

FPM_FLAG=0
FORCE_FLAG=0
INCLUDE_EXTRAS=0
WITH_DEPS=0
WITH_REDIS_SERVER=0

REQUESTED=() # versions asked for on the command line (e.g. 74 83)
FAILED=() # versions whose PHP binary is missing after install
# ------------------------------------------------------------------------------

# --------------------------- Color functions ----------------------------------
c_reset(){ tput sgr0 2>/dev/null || true; }
c_red(){ tput setaf 1 2>/dev/null || true; }
c_grn(){ tput setaf 2 2>/dev/null || true; }
c_yel(){ tput setaf 3 2>/dev/null || true; }
c_blu(){ tput setaf 4 2>/dev/null || true; }
say(){ echo -e "$*"; }
info(){ c_blu; say "$*"; c_reset; }
ok(){ c_grn; say "$*"; c_reset; }
warn(){ c_yel; say "$*"; c_reset; }
err(){ c_red; say "$*"; c_reset; }
# ------------------------------------------------------------------------------

# ---------------------------- Utility functions ------------------------------
die(){ err "ERROR: $*"; exit 1; }
log(){ printf '%s %s\n' "[$(date +'%F %T')]" "$*" >>"$LOGFILE"; }

# First number in /etc/redhat-release ("CentOS Linux release 7.9.2009" -> 7).
# No pipe: with pipefail, "grep | head" can fail on SIGPIPE.
detect_osver(){ sed -n 's/^[^0-9]*\([0-9][0-9]*\).*/\1/p' /etc/redhat-release 2>/dev/null; }
to_fullver(){ echo "${1:0:1}.${1:1:1}"; }

is_supported(){
  local v
  for v in "${SUPPORTED[@]}"; do [[ "$v" == "$1" ]] && return 0; done
  return 1
}

php_current_short(){
  if command -v php >/dev/null 2>&1; then
    php -v 2>/dev/null | head -n1 | grep -Po '([578])\.\d+' || true
  else
    echo ""
  fi
}

# True when an installed package provides the name (also virtual names such as
# php83-php-zip, which is provided by php83-php-pecl-zip).
# Not "rpm -qa | grep -q": with pipefail that fails on SIGPIPE and also matches substrings.
have_pkg(){ rpm -q --whatprovides "$1" >/dev/null 2>&1; }

has_systemd(){ command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; }

# Service known to the init system? (here-string instead of a pipe: see have_pkg)
svc_exists(){
  local svc="$1"
  if has_systemd; then
    local units; units="$(systemctl list-unit-files 2>/dev/null || true)"
    grep -q "^${svc}\.service" <<<"$units"
  else
    [[ -x "/etc/init.d/${svc}" ]]
  fi
}

svc_enable_restart(){
  local svc="$1"
  if has_systemd; then
    systemctl enable "$svc" >>"$LOGFILE" 2>&1 || true
    systemctl restart "$svc" >>"$LOGFILE" 2>&1
  else
    chkconfig "$svc" on >>"$LOGFILE" 2>&1 || true
    service "$svc" restart >>"$LOGFILE" 2>&1
  fi
}

svc_is_active(){
  local svc="$1"
  if has_systemd; then
    systemctl is-active "$svc" >/dev/null 2>&1
  else
    service "$svc" status >/dev/null 2>&1
  fi
}

# SCL config/state dirs: PHP 5.4/5.5 keep them under /opt/remi/phpXX/root,
# newer ones under /etc/opt/remi/phpXX and /var/opt/remi/phpXX.
scl_etc(){ if [[ -d "/etc/opt/remi/php$1" ]]; then echo "/etc/opt/remi/php$1"; else echo "/opt/remi/php$1/root/etc"; fi; }
scl_var(){ if [[ -d "/var/opt/remi/php$1" ]]; then echo "/var/opt/remi/php$1"; else echo "/opt/remi/php$1/root/var"; fi; }

verify_scl_php(){ [[ -x "/opt/remi/php$1/root/usr/bin/php" ]] ; }

backup_file(){
  local f="$1"
  [[ -e "$f" || -L "$f" ]] || return 0
  mkdir -p "${BACKUP_DIR}$(dirname "$f")"
  cp -a "$f" "${BACKUP_DIR}${f}"
}

# Point symlink $2 at $1. A real file or directory already at $2 is left alone
# (it may be the admin's own); -n replaces a symlink to a directory instead of
# creating a link inside it.
link_if_free(){
  local target="$1" link="$2"
  if [[ -L "$link" ]]; then
    ln -sfn "$target" "$link"
  elif [[ -e "$link" ]]; then
    warn "   ${link} exists and is not a symlink; left unchanged."
  else
    ln -s "$target" "$link"
  fi
}

# yum for SCL packages only. remi-safe carries the phpXX-php-* collections and
# their libraries; remi-phpXX (system PHP replacements) stays disabled and the
# base php / php-* package names are excluded, so the system PHP never changes.
yum_scl(){
  local action="$1"; shift
  yum "$action" -y \
    --setopt=tsflags=nodocs \
    --disablerepo='remi-php*' \
    --enablerepo=remi-safe \
    --exclude='php' --exclude='php-*' \
    --skip-broken \
    "$@" >>"$LOGFILE" 2>&1
}

yum_safe_install(){
  # Usage: yum_safe_install <phpver> <pkg1> <pkg2> ...
  shift
  yum_scl install "$@"
}
# ------------------------------------------------------------------------------

# ---------------------- System library dependencies ---------------------------
# RPM dependencies normally pull these in; this covers hosts where they were
# removed by hand. grep without -q reads all input (no SIGPIPE under pipefail).
ensure_system_libs() {
  local pkgs=() libs
  libs="$(ldconfig -p 2>/dev/null || true)"

  if ! grep 'libsmbclient\.so' <<<"$libs" >/dev/null; then
    pkgs+=("samba-client-libs")
  fi

  if ! grep 'libldap' <<<"$libs" >/dev/null; then
    pkgs+=("openldap" "openldap-clients")
  fi

  if [[ ${#pkgs[@]} -gt 0 ]]; then
    info "Installing missing system libraries: ${pkgs[*]}"
    yum install -y "${pkgs[@]}" >>"$LOGFILE" 2>&1 || \
      warn "Failed to install some system libraries (see $LOGFILE)."
    ldconfig 2>/dev/null || true
  fi
}
# ------------------------------------------------------------------------------

# ----------------------------- Repo management --------------------------------
ensure_remi(){
  yum install -y yum-utils >>"$LOGFILE" 2>&1 || true

  if ! rpm -q epel-release >/dev/null 2>&1; then
    info "Installing EPEL repository (needed by Remi)..."
    yum install -y epel-release >>"$LOGFILE" 2>&1 || warn "Could not install epel-release (see $LOGFILE)."
  fi

  if [[ ! -f "$REMI_REPO_FILE" ]]; then
    info "Installing Remi repository..."
    local osver; osver="$(detect_osver)"
    case "$osver" in
      7) yum install -y https://rpms.remirepo.net/enterprise/remi-release-7.rpm >>"$LOGFILE" 2>&1 ;;
      6) yum install -y https://rpms.remirepo.net/enterprise/remi-release-6.rpm >>"$LOGFILE" 2>&1 ;;
      *) die "Unsupported OS version (need CentOS/RHEL 6 or 7)." ;;
    esac || die "Could not install the Remi repository (see $LOGFILE)."
  fi

  # Only remi-safe is needed (SCL packages). "remi" and "remi-phpXX" are NOT
  # enabled: they contain replacements for the system php packages.
  yum-config-manager --enable remi-safe >>"$LOGFILE" 2>&1 || true
}

# Earlier versions of this script left one remi-phpXX repo enabled, after which
# a plain "yum update" replaces the system PHP. Warn, but do not change the
# admin's repo setup (the system PHP may come from that repo on purpose).
check_enabled_php_repos(){
  local repos; repos="$(yum repolist enabled 2>/dev/null || true)"
  local enabled
  enabled="$(grep -o '^[!*]*remi-php[0-9][0-9]*' <<<"$repos" | tr -d '!*' | sort -u | tr '\n' ' ' || true)"
  [[ -z "${enabled// /}" ]] && return 0

  local sys_php; sys_php="$(rpm -q --qf '%{VERSION}' php-common 2>/dev/null || true)"
  warn "Note: these Remi repos are enabled permanently: ${enabled}"
  warn "      They hold the SYSTEM php packages; 'yum update' will move the system PHP"
  warn "      (now: ${sys_php:-not installed}) to their version. This script does not need them."
  warn "      If that is not intended: yum-config-manager --disable 'remi-php*'"
}
# ------------------------------------------------------------------------------

# ------------------------ Redis server management -----------------------------
install_redis_server() {
  if ! command -v redis-server >/dev/null 2>&1; then
    info "Installing Redis server..."
    yum install -y redis >>"$LOGFILE" 2>&1 || warn "Failed to install Redis (check $LOGFILE)."
    svc_enable_restart redis || true
    ok "Redis server installed and (attempted) started."
  else
    ok "Redis server already installed."
  fi
}
# ------------------------------------------------------------------------------

# ------------------------------ Vesta base templates --------------------------
# Vesta runs <template>.sh after applying a template. For sk-phpXX it writes the
# domain's cgi-bin/fcgi-starter, which runs this version's php-cgi. Written
# locally (same content as sk-phpXX-centos.sh in this repo): nothing is
# downloaded and then run as root.
write_fcgi_trigger(){
  local v="$1"
  local dest="${TEMPLATE_DIR_HTTPD}/sk-php${v}.sh"

  cat > "$dest" <<EOF
#!/bin/bash
# Adding php wrapper (sk-php${v}, written by sk-php-selector2.sh)
user="\$1"
domain="\$2"
ip="\$3"
home_dir="\$4"
docroot="\$5"

wrapper_script="#!/bin/sh
PHPRC=/usr/local/lib
export PHPRC
export PHP_FCGI_MAX_REQUESTS=500
export PHP_FCGI_CHILDREN=10
exec /usr/bin/php${v}-cgi
"
wrapper_dir="\$home_dir/\$user/web/\$domain/cgi-bin"
wrapper_file="\$wrapper_dir/fcgi-starter"

mkdir -p "\$wrapper_dir"
echo "\$wrapper_script" > "\$wrapper_file"
chown "\$user:\$user" "\$wrapper_file"
chmod -f 751 "\$wrapper_file"

exit 0
EOF
  chmod 755 "$dest"
}

fixit(){
  local v="$1" full; full="$(to_fullver "$v")"
  info "Configuring base Vesta templates for PHP ${full}..."

  if [[ ! -d "$TEMPLATE_DIR_HTTPD" ]]; then
    warn "   ${TEMPLATE_DIR_HTTPD} not found (no Vesta with Apache?); templates skipped."
  elif [[ ! -e "${TEMPLATE_DIR_HTTPD}/phpfcgid.tpl" || ! -e "${TEMPLATE_DIR_HTTPD}/phpfcgid.stpl" ]]; then
    warn "   Vesta phpfcgid.tpl/.stpl not found in ${TEMPLATE_DIR_HTTPD}; sk-php${v} template skipped."
  else
    write_fcgi_trigger "$v"
    link_if_free "${TEMPLATE_DIR_HTTPD}/phpfcgid.stpl" "${TEMPLATE_DIR_HTTPD}/sk-php${v}.stpl"
    link_if_free "${TEMPLATE_DIR_HTTPD}/phpfcgid.tpl" "${TEMPLATE_DIR_HTTPD}/sk-php${v}.tpl"
    [[ -x "/usr/bin/php${v}-cgi" ]] || warn "   /usr/bin/php${v}-cgi missing: sk-php${v} sites will not run (php${v}-php-cli?)."
  fi

  local etc; etc="$(scl_etc "$v")"
  [[ -e "${etc}/php.ini" ]] && link_if_free "${etc}/php.ini" "/etc/php${v}.ini"
  [[ -d "${etc}/php.d" ]] && link_if_free "${etc}/php.d" "/etc/php${v}.d"
  ok "Base templates ready for PHP ${full}."
}
# ------------------------------------------------------------------------------

# ---------------------- FPM templates per PHP version -------------------------
fpm_supported(){
  # Apache needs mod_proxy_fcgi with unix-socket support (httpd 2.4 on EL7).
  # CentOS 6 ships httpd 2.2 without it.
  [[ -e /etc/httpd/modules/mod_proxy_fcgi.so ]]
}

web_group(){
  local g=""
  [[ -f /etc/httpd/conf/httpd.conf ]] && g="$(awk '$1=="Group"{print $2; exit}' /etc/httpd/conf/httpd.conf)"
  echo "${g:-apache}"
}

# Old versions of this script wrote nginx "templates" that were a bare
# "location" block; nginx refuses to start with such a vhost. Move them away.
remove_broken_nginx_templates(){
  local v="$1" f first
  for f in "${TEMPLATE_DIR_NGINX}/sk-php${v}-fpm.tpl" "${TEMPLATE_DIR_NGINX}/sk-php${v}-fpm.stpl"; do
    [[ -f "$f" ]] || continue
    first="$(head -n1 "$f")"
    if [[ "$first" == 'location ~ \.php$ {' ]]; then
      backup_file "$f"
      rm -f "$f"
      warn "   Removed broken nginx template $(basename "$f") (backup in ${BACKUP_DIR})."
    fi
  done
}

# Build sk-phpXX-fpm.tpl/.stpl from Vesta's phpfcgid templates: same vhost,
# but PHP goes to the domain's FPM socket instead of mod_fcgid.
generate_fpm_templates(){
  local v="$1" full; full="$(to_fullver "$v")"
  local sock_dir; sock_dir="$(scl_var "$v")/run"
  local handler="SetHandler \"proxy:unix:${sock_dir}/%domain%.sock|fcgi://localhost\""

  remove_broken_nginx_templates "$v"

  if ! fpm_supported; then
    warn "   Apache mod_proxy_fcgi not found: sk-php${v}-fpm templates skipped (needs httpd 2.4)."
    return 0
  fi

  local ext src dest tmp first
  for ext in tpl stpl; do
    src="${TEMPLATE_DIR_HTTPD}/phpfcgid.${ext}"
    dest="${TEMPLATE_DIR_HTTPD}/sk-php${v}-fpm.${ext}"
    if [[ ! -f "$src" ]]; then
      warn "   ${src} not found; sk-php${v}-fpm.${ext} skipped."
      return 0
    fi
    # Only replace our own templates (or the old broken <FilesMatch> ones).
    if [[ -f "$dest" ]] && ! grep -qF "proxy:unix:${sock_dir}/%domain%.sock" "$dest"; then
      first="$(head -n1 "$dest")"
      if [[ "$first" != '<FilesMatch \.php$>' ]]; then
        warn "   ${dest} exists and was not written by this script; left unchanged."
        continue
      fi
      backup_file "$dest"
    fi
    tmp="$(mktemp)"
    sed -e '/FCGIWrapper/d' \
        -e "s#SetHandler[[:space:]]\+fcgid-script#${handler}#" \
        "$src" > "$tmp"
    if ! grep -qF "proxy:unix:" "$tmp"; then
      rm -f "$tmp"
      warn "   ${src} has no 'SetHandler fcgid-script' line; cannot build sk-php${v}-fpm.${ext}."
      return 0
    fi
    install -m 644 "$tmp" "$dest"
    rm -f "$tmp"
  done

  write_fpm_trigger "$v"
  ok "FPM templates generated for PHP ${full}: sk-php${v}-fpm (Apache → ${sock_dir}/<domain>.sock)."
}

# Vesta trigger for sk-phpXX-fpm: writes the pool of the domain that was just
# switched to the template, then reloads that FPM. Also used by this script
# (SKPHP_NO_RELOAD=1) to write the pools of existing domains.
write_fpm_trigger(){
  local v="$1"
  local dest="${TEMPLATE_DIR_HTTPD}/sk-php${v}-fpm.sh"
  local etc var group sys_temp=""
  etc="$(scl_etc "$v")"; var="$(scl_var "$v")"; group="$(web_group)"
  # sys_temp_dir exists since PHP 5.5; an unknown php_admin_value stops FPM.
  if [[ "$v" -ge 55 ]]; then
    sys_temp=$'\nphp_admin_value[sys_temp_dir] = $tmp_dir'
  fi

  cat > "$dest" <<EOF
#!/bin/bash
# Vesta trigger for template sk-php${v}-fpm (written by sk-php-selector2.sh):
# writes the PHP ${v} FPM pool of one domain. Args: user domain ip home_dir docroot
user="\$1"
domain="\$2"
home_dir="\${4:-/home}"
pool_dir="${etc}/php-fpm.d"
sock_dir="${var}/run"
svc="php${v}-php-fpm"

[ -n "\$user" ] && [ -n "\$domain" ] || exit 0
id "\$user" >/dev/null 2>&1 || exit 0

tmp_dir="\$home_dir/\$user/tmp"
web_dir="\$home_dir/\$user/web/\$domain"
pool="\$pool_dir/\$domain.conf"

mkdir -p "\$pool_dir" "\$sock_dir"
chmod 755 "\$sock_dir"
[ -d "\$tmp_dir" ] || { mkdir -p "\$tmp_dir"; chown "\$user:\$user" "\$tmp_dir"; chmod 700 "\$tmp_dir"; }

new="\$(mktemp)"
cat > "\$new" <<POOL
; PHP ${v} pool for \$domain (Vesta user \$user), written by the sk-php${v}-fpm template.
[\$domain]
user = \$user
group = \$user
listen = \$sock_dir/\$domain.sock
listen.owner = \$user
listen.group = ${group}
listen.mode = 0660
pm = ondemand
pm.max_children = 20
pm.process_idle_timeout = 10s
pm.max_requests = 500
php_admin_value[open_basedir] = \$web_dir:\$tmp_dir
php_admin_value[upload_tmp_dir] = \$tmp_dir
php_admin_value[session.save_path] = \$tmp_dir${sys_temp}
POOL

if [ -f "\$pool" ] && cmp -s "\$new" "\$pool"; then
  rm -f "\$new"
  exit 0
fi
install -m 644 "\$new" "\$pool"
rm -f "\$new"

[ "\${SKPHP_NO_RELOAD:-0}" = "1" ] && exit 0
if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
  systemctl enable "\$svc" >/dev/null 2>&1
  systemctl reload-or-restart "\$svc" || echo "sk-php${v}-fpm: \$svc did not (re)start, see its log" >&2
else
  chkconfig "\$svc" on >/dev/null 2>&1
  service "\$svc" reload >/dev/null 2>&1 || service "\$svc" start || echo "sk-php${v}-fpm: \$svc did not start" >&2
fi
exit 0
EOF
  chmod 755 "$dest"
}
# ------------------------------------------------------------------------------

# ---------------------- Per-domain FPM pool generation ------------------------
# Pools for the domains that already use sk-phpXX-fpm. Other domains get theirs
# from the template trigger when they are switched to it.
generate_domain_pools(){
  local v="$1" full; full="$(to_fullver "$v")"
  local trigger="${TEMPLATE_DIR_HTTPD}/sk-php${v}-fpm.sh"
  [[ -x "$trigger" ]] || return 0

  local count=0

  while IFS= read -r line; do
    local conf_file user domain
    conf_file="${line%%:*}"
    user="$(echo "$conf_file" | awk -F'/' '{print $(NF-1)}')"
    domain="$(echo "$line" | sed -n "s/.*DOMAIN='\([^']*\)'.*/\1/p")"

    [[ -z "$domain" || -z "$user" ]] && continue
    [[ "$line" == *"TPL='sk-php${v}-fpm'"* ]] || continue

    SKPHP_NO_RELOAD=1 "$trigger" "$user" "$domain" "" /home "/home/${user}/web/${domain}/public_html"
    count=$((count+1))
  done < <(grep -RH "DOMAIN='" "${VESTA_DIR}"/data/users/*/web.conf 2>/dev/null || true)

  ok "Domains on sk-php${v}-fpm: ${count} (pools in $(scl_etc "$v")/php-fpm.d)."
}

# Every SCL php-fpm ships a "www" pool on 127.0.0.1:9000, so only the first
# installed version could start. Move it to the version's own socket.
fix_default_www_pool(){
  local v="$1"
  local www; www="$(scl_etc "$v")/php-fpm.d/www.conf"
  [[ -f "$www" ]] || return 0
  if grep -Eq '^[[:space:]]*listen[[:space:]]*=[[:space:]]*(127\.0\.0\.1:)?9000[[:space:]]*$' "$www"; then
    backup_file "$www"
    sed -i -E \
      -e "s#^[[:space:]]*listen[[:space:]]*=[[:space:]]*(127\.0\.0\.1:)?9000[[:space:]]*\$#listen = $(scl_var "$v")/run/php-fpm/www.sock#" \
      -e 's#^([[:space:]]*listen\.allowed_clients)#;\1#' \
      "$www"
    ok "   php${v} www pool moved from 127.0.0.1:9000 to its own socket (port 9000 is shared by all versions)."
  fi
}

check_fpm_config(){
  local v="$1"
  local fpm="/opt/remi/php${v}/root/usr/sbin/php-fpm"
  [[ -x "$fpm" ]] || return 0
  if "$fpm" -t >>"$LOGFILE" 2>&1; then
    return 0
  fi
  warn "   php${v} FPM configuration test failed (see $LOGFILE)."
  return 1
}
# ------------------------------------------------------------------------------

# ---------------------- Detect & install missing PHP deps ---------------------
# Map PHP module name -> SCL RPM package (virtual names are fine: yum and
# have_pkg resolve them, e.g. php83-php-exif is in php83-php-common)
module_to_pkg(){
  local v="$1"
  local mod="$2"

  case "$mod" in
    intl) echo "php${v}-php-intl" ;;
    imagick) echo "php${v}-php-pecl-imagick" ;;
    apcu) echo "php${v}-php-pecl-apcu" ;;
    redis) if [[ "$v" -lt 70 ]]; then echo "php${v}-php-pecl-redis"; else echo "php${v}-php-pecl-redis5"; fi ;;
    memcached) echo "php${v}-php-pecl-memcached" ;;
    memcache) echo "php${v}-php-pecl-memcache" ;;
    smbclient) echo "php${v}-php-smbclient" ;;
    bz2) echo "php${v}-php-bz2" ;;
    gmp) echo "php${v}-php-gmp" ;;
    ldap) echo "php${v}-php-ldap" ;;
    imap) echo "php${v}-php-imap" ;;
    tidy) echo "php${v}-php-tidy" ;;
    pspell) echo "php${v}-php-pspell" ;;
    soap) echo "php${v}-php-soap" ;;
    zip) echo "php${v}-php-pecl-zip" ;;
    exif) echo "php${v}-php-exif" ;;
    fileinfo) echo "php${v}-php-common" ;;
    opcache) if [[ "$v" -lt 55 ]]; then echo "php${v}-php-pecl-zendopcache"; else echo "php${v}-php-opcache"; fi ;;
    *) echo "" ;;
  esac
}

get_loaded_modules(){
  # Lowercase module list from SCL php -m ("Zend OPcache" -> "opcache")
  local v="$1"
  "/opt/remi/php${v}/root/usr/bin/php" -m 2>/dev/null \
    | tr '[:upper:]' '[:lower:]' \
    | sed -e 's/^zend opcache$/opcache/' || true
}

ensure_required_modules(){
  local v="$1"

  # Only run if php exists
  verify_scl_php "$v" || return 0

  local required=(intl imagick redis)

  # If extras requested, add more (common real-world needs)
  if [[ "$INCLUDE_EXTRAS" == "1" ]]; then
    required+=(ldap imap tidy pspell gmp zip soap opcache apcu smbclient)
  fi

  local loaded; loaded="$(get_loaded_modules "$v")"
  if [[ -z "$loaded" ]]; then
    warn "Could not read loaded modules for php${v}; skipping dep check."
    return 0
  fi

  local missing_mods=()
  local missing_pkgs=()
  local mod pkg

  for mod in "${required[@]}"; do
    if ! grep -qx "$mod" <<<"$loaded"; then
      missing_mods+=("$mod")
      pkg="$(module_to_pkg "$v" "$mod")"
      if [[ -n "$pkg" ]]; then
        have_pkg "$pkg" || missing_pkgs+=("$pkg")
      else
        warn "No RPM mapping for module '$mod' on php${v}."
      fi
    fi
  done

  if [[ ${#missing_mods[@]} -gt 0 ]]; then
    warn "php${v}: Missing PHP modules: ${missing_mods[*]}"
  else
    ok "php${v}: Required PHP modules already present."
    return 0
  fi

  if [[ ${#missing_pkgs[@]} -gt 0 ]]; then
    ensure_system_libs
    info "php${v}: Installing missing module packages: ${missing_pkgs[*]}"
    yum_safe_install "$v" "${missing_pkgs[@]}" || warn "Some dep packages failed (see $LOGFILE)."
  else
    warn "php${v}: Missing modules detected but their packages are installed (check php.d configs)."
  fi

  local loaded2; loaded2="$(get_loaded_modules "$v")"
  for mod in "${required[@]}"; do
    if grep -qx "$mod" <<<"$loaded2"; then
      ok "php${v}: module enabled -> $mod"
    else
      warn "php${v}: module still missing -> $mod (check yum / php.d configs)"
    fi
  done
}
# ------------------------------------------------------------------------------

# ----------------------------- PHP Installation -------------------------------
install_php_version(){
  local v="$1" full; full="$(to_fullver "$v")"
  local base="php${v}-php"

  say "------------------------------------------------------------------------------"
  info "Installing PHP ${full} (php${v}) — system PHP remains unchanged"
  say "------------------------------------------------------------------------------"

  if have_pkg "${base}-common" && [[ "$FORCE_FLAG" != "1" ]] \
     && { [[ "$FPM_FLAG" != "1" ]] || have_pkg "${base}-fpm"; } \
     && { [[ "$INCLUDE_EXTRAS" != "1" ]] || have_pkg "${base}-imap"; }; then
    ok "PHP ${full} already installed under /opt/remi/php${v}/"
  else
    # Core modules (always installed; includes ownCloud required ones)
    local core_modules=(
      php${v}-php php${v}-php-cli php${v}-php-common
      php${v}-php-gd php${v}-php-mbstring php${v}-php-process
      php${v}-php-xml php${v}-php-pdo php${v}-php-mysqlnd
      php${v}-php-zip php${v}-php-opcache php${v}-php-soap
      php${v}-php-xmlrpc php${v}-php-pecl-apcu
    )
    # PHP 5.4 has no bundled opcache
    if [[ "$v" -lt 55 ]]; then
      core_modules=("${core_modules[@]/php${v}-php-opcache/php${v}-php-pecl-zendopcache}")
    fi

    # Optional “extras” from your flag
    local extra_modules=(
      php${v}-php-pspell php${v}-php-imap php${v}-php-ldap
      php${v}-php-gmp php${v}-php-tidy php${v}-php-pecl-memcache
      php${v}-php-pecl-zip
    )

    local packages=("${core_modules[@]}")
    if [[ "$INCLUDE_EXTRAS" == "1" ]]; then
      packages+=("${extra_modules[@]}")
    fi
    if [[ "$FPM_FLAG" == "1" ]]; then
      packages+=(php${v}-php-fpm)
    fi

    # yum reinstall fails on packages that are not installed: install those,
    # reinstall the rest (by real name: php83-php-zip is php83-php-pecl-zip)
    local to_install=() installed=() p name
    for p in "${packages[@]}"; do
      if have_pkg "$p"; then
        name="$(rpm -q --whatprovides --qf '%{NAME}\n' "$p" 2>/dev/null | head -n1 || true)"
        [[ -n "$name" ]] && installed+=("$name")
      else
        to_install+=("$p")
      fi
    done

    if [[ ${#to_install[@]} -gt 0 ]]; then
      info "Installing: ${to_install[*]}"
      yum_scl install "${to_install[@]}" || warn "yum reported errors for php${v} (see $LOGFILE)."
    fi
    if [[ "$FORCE_FLAG" == "1" && ${#installed[@]} -gt 0 ]]; then
      warn "FORCE mode: Reinstalling PHP ${full} packages"
      mapfile -t installed < <(printf '%s\n' "${installed[@]}" | sort -u)
      yum_scl reinstall "${installed[@]}" || warn "yum reinstall reported errors for php${v} (see $LOGFILE)."
    fi

    local still_missing=()
    for p in "${packages[@]}"; do
      have_pkg "$p" || still_missing+=("$p")
    done
    if [[ ${#still_missing[@]} -gt 0 ]]; then
      warn "Not installed (not available or failed): ${still_missing[*]}"
    fi

    # FORCE: apply .rpmnew configs, keeping a backup of the old ones
    if [[ "$FORCE_FLAG" == "1" ]]; then
      for f in "$(scl_etc "$v")"/php.d/*.rpmnew; do
        [ -f "$f" ] || continue
        backup_file "${f%.rpmnew}"
        mv -f "$f" "${f%.rpmnew}"
        ok "Merged rpmnew config: ${f%.rpmnew} (old one in ${BACKUP_DIR})"
      done
    fi
  fi

  if verify_scl_php "$v"; then
    ok "Verified SCL binary: /opt/remi/php${v}/root/usr/bin/php"
    fixit "$v"

    if [[ "$FPM_FLAG" == "1" ]]; then
      fix_default_www_pool "$v"
      generate_fpm_templates "$v"
      generate_domain_pools "$v"
    fi

    if [[ "$WITH_DEPS" == "1" ]]; then
      ensure_required_modules "$v"
    fi

    # Enable and restart FPM service if requested/installed
    if [[ "$FPM_FLAG" == "1" ]]; then
      local svc="php${v}-php-fpm"
      if svc_exists "$svc"; then
        if check_fpm_config "$v" && svc_enable_restart "$svc"; then
          ok "Enabled and restarted FPM service: ${svc}"
        else
          warn "FPM service ${svc} did not start (see $LOGFILE)."
        fi
      fi
    fi
  else
    err "Binary missing for php${v}. Check $LOGFILE."
    FAILED+=("$v")
  fi
}

# ------------------------------- Summary --------------------------------------
summarize(){
  say
  say "====================== Installation summary ======================"
  printf "%-12s | %-8s | %-45s\n" "PHP version" "Status" "Binary path"
  printf "%-12s-+-%-8s-+-%-45s\n" "------------" "--------" "---------------------------------------------"

  local v
  for v in "${REQUESTED[@]}"; do
    local full; full="$(to_fullver "$v")"
    local bin="/opt/remi/php${v}/root/usr/bin/php"
    local svc="php${v}-php-fpm"
    local sock_dir; sock_dir="$(scl_var "$v")/run"
    local fpm_pool_dir; fpm_pool_dir="$(scl_etc "$v")/php-fpm.d"
    local fcgi_tpl="${TEMPLATE_DIR_HTTPD}/sk-php${v}.tpl"
    local httpd_tpl="${TEMPLATE_DIR_HTTPD}/sk-php${v}-fpm.tpl"

    if [[ -x "$bin" ]]; then
      c_grn; printf "%-12s | %-8s" "$full" "OK"; c_reset
      printf " | %-45s\n" "$bin"
    else
      c_red; printf "%-12s | %-8s" "$full" "MISSING"; c_reset
      printf " | %-45s\n" "-"
      continue
    fi

    if [[ -e "$fcgi_tpl" ]]; then
      ok "   • Vesta template: sk-php${v} (mod_fcgid)"
    else
      warn "   • Vesta template sk-php${v} missing"
    fi

    [[ "$FPM_FLAG" == "1" ]] || continue

    if svc_exists "$svc"; then
      if svc_is_active "$svc"; then
        ok "   • FPM service: ${svc} (running)"
      else
        warn "   • FPM service: ${svc} (installed but not running)"
      fi
    else
      warn "   • FPM service: ${svc} (no service unit found)"
    fi

    if [[ -f "$httpd_tpl" ]]; then
      ok "   • Vesta template: sk-php${v}-fpm (Apache → ${sock_dir}/<domain>.sock)"
    else
      warn "   • Vesta template sk-php${v}-fpm missing"
    fi

    if [[ -d "$fpm_pool_dir" ]]; then
      local pool_count
      pool_count=$(find "$fpm_pool_dir" -maxdepth 1 -type f -name "*.conf" ! -name "www.conf" 2>/dev/null | wc -l)
      ok "   • domain pools: ${pool_count} in ${fpm_pool_dir}"
    else
      warn "   • FPM pool directory missing: ${fpm_pool_dir}"
    fi
  done

  say "=================================================================="
  [[ -d "$BACKUP_DIR" ]] && say "Backups of changed files: $BACKUP_DIR"
  say "Log file: $LOGFILE"
}
# ------------------------------------------------------------------------------

# ------------------------------- Usage ----------------------------------------
usage(){
cat <<EOF

Usage:
  bash $0 all [--with-fpm] [--with-extras] [--force] [--with-deps] [--with-redis-server]
  bash $0 php74 php81 php83 [--with-fpm] [--with-extras] [--force] [--with-deps] [--with-redis-server]

Options:
  --with-fpm          Install phpXX-php-fpm, the sk-phpXX-fpm Vesta templates and per-domain pools.
  --with-extras       Install extra modules (pspell, imap, ldap, gmp, tidy, memcache, pecl-zip).
  --force             Reinstall all phpXX packages, apply .rpmnew configs (old ones backed up).
  --with-deps         Detect missing PHP extensions (intl/imagick/redis etc) and install packages.
  --with-redis-server Install Redis server (daemon) on the system.

Supported versions: ${SUPPORTED[*]}
  (PHP 8.4 and 8.5 are not built by Remi for EL6/EL7.)

Notes:
  - System PHP (/usr/bin/php) is never upgraded or replaced by this script.
  - Additional PHP versions are installed under /opt/remi/phpXX/root/usr/bin/php (SCL).
  - In Vesta pick sk-phpXX (mod_fcgid) or sk-phpXX-fpm (PHP-FPM) as the domain's web template.
EOF
}
# ------------------------------------------------------------------------------

# --------------------------------- Main ---------------------------------------
main(){
  local args=() v

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --with-fpm) FPM_FLAG=1; shift ;;
      --with-extras) INCLUDE_EXTRAS=1; shift ;;
      --with-deps) WITH_DEPS=1; shift ;;
      --force) FORCE_FLAG=1; shift ;;
      --with-redis-server) WITH_REDIS_SERVER=1; shift ;;
      -h|--help) usage; exit 0 ;;
      all) args+=("${SUPPORTED[@]}"); shift ;;
      php[0-9][0-9])
        v="${1#php}"
        is_supported "$v" || die "PHP ${v:0:1}.${v:1:1} is not supported (supported: ${SUPPORTED[*]})."
        args+=("$v"); shift ;;
      *) usage; die "Unknown option or version: $1" ;;
    esac
  done

  if [[ "${#args[@]}" -eq 0 ]]; then
    warn "No PHP versions specified."
    usage
    exit 2
  fi

  # Keep order, drop duplicates ("all php74")
  for v in "${args[@]}"; do
    is_supported "$v" || continue
    [[ " ${REQUESTED[*]-} " == *" $v "* ]] || REQUESTED+=("$v")
  done

  [[ $EUID -eq 0 ]] || die "Run as root."
  [[ -f /etc/redhat-release ]] || die "Only CentOS/RHEL supported."
  local os; os="$(detect_osver)"
  [[ "$os" == "6" || "$os" == "7" ]] || die "Only CentOS/RHEL 6 or 7 supported."

  mkdir -p "$(dirname "$LOGFILE")"
  touch "$LOGFILE"
  log "start: $0 ${REQUESTED[*]} fpm=$FPM_FLAG extras=$INCLUDE_EXTRAS deps=$WITH_DEPS force=$FORCE_FLAG"

  say "=========================================================="
  info "System check:"
  say "  • Operating system version: CentOS/RHEL $os"
  say "  • Current system PHP version: $(php_current_short || echo none)"
  say "  • PHP versions to install: ${REQUESTED[*]}"
  say "  • PHP-FPM installation: $([[ "$FPM_FLAG" == "1" ]] && echo enabled || echo disabled)"
  say "  • Extra modules installation: $([[ "$INCLUDE_EXTRAS" == "1" ]] && echo enabled || echo disabled)"
  say "  • Detect & install missing deps: $([[ "$WITH_DEPS" == "1" ]] && echo enabled || echo disabled)"
  say "  • Force reinstall option: $([[ "$FORCE_FLAG" == "1" ]] && echo enabled || echo disabled)"
  say "  • Redis server installation: $([[ "$WITH_REDIS_SERVER" == "1" ]] && echo enabled || echo disabled)"
  say "=========================================================="

  ensure_remi
  check_enabled_php_repos

  yum clean expire-cache >>"$LOGFILE" 2>&1 || true
  yum makecache fast >>"$LOGFILE" 2>&1 || true

  if [[ "$WITH_REDIS_SERVER" == "1" ]]; then
    install_redis_server
  fi

  for v in "${REQUESTED[@]}"; do
    install_php_version "$v"
  done

  summarize

  if [[ ${#FAILED[@]} -gt 0 ]]; then
    err "Failed: php${FAILED[*]} (see $LOGFILE)."
    exit 1
  fi
  ok "✅ All requested PHP versions were installed and configured."
  if [[ "$FPM_FLAG" == "1" ]]; then
    say "To move a domain to PHP-FPM: v-change-web-domain-tpl <user> <domain> sk-phpXX-fpm"
  fi
}

main "$@"
