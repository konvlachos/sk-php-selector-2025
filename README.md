# sk-php-selector
PHP selector for VestaCP on CentOS 6/7

# RUN AT YOUR OWN RISK

This installs PHP 5.4, 5.5, 5.6, 7.0, 7.1, 7.2, 7.3, 7.4, 8.0, 8.1, 8.2, 8.3 on CentOS 6 and CentOS 7,
next to the system PHP, from Remi's Software Collections (`/opt/remi/phpXX`).
PHP 8.4 and 8.5 are not available: Remi does not build them for EL6/EL7.

**Use sk-php-selector2.sh, in this you can select what php version install.
sk-php-selector3.sh is same as sk-php-selector2.sh but with simplified code (no FPM and no options).**

# So you can select just one version running it as:

bash sk-php-selector2.sh php72

bash sk-php-selector2.sh php80

# Or install multiple versions

bash sk-php-selector2.sh php56 php71

# or install all

bash sk-php-selector2.sh all

This works fine, the configuration of php need some work so try it first in a test environment.

# Options (sk-php-selector2.sh)

| Option | What it does |
| --- | --- |
| `--with-fpm` | Installs `phpXX-php-fpm` and adds the `sk-phpXX-fpm` Vesta templates (Apache → PHP-FPM, one pool and socket per domain). |
| `--with-extras` | Installs extra modules: pspell, imap, ldap, gmp, tidy, memcache, pecl-zip. |
| `--with-deps` | Checks the loaded extensions (intl, imagick, redis; with `--with-extras` also ldap, imap, tidy, pspell, gmp, zip, soap, opcache, apcu, smbclient) and installs the missing ones. |
| `--force` | Reinstalls the packages and applies `.rpmnew` configs (the old files are backed up to `/root/sk-php-selector-backup-<date>`). |
| `--with-redis-server` | Installs and starts the Redis server. |

Example: `bash sk-php-selector2.sh php74 php83 --with-fpm --with-deps`

Log: `/var/log/skphp.log`

# Vesta templates

* `sk-phpXX`: Apache + mod_fcgid (a `cgi-bin/fcgi-starter` wrapper runs `/usr/bin/phpXX-cgi`), same as before.
* `sk-phpXX-fpm` (with `--with-fpm`): built from Vesta's own `phpfcgid` template, but PHP goes to
  `/var/opt/remi/phpXX/run/<domain>.sock` (PHP 5.4/5.5: `/opt/remi/phpXX/root/var/run/`).
  The domain's pool (runs as the Vesta user, open_basedir = the domain's web folder + `~/tmp`) is written
  when the domain is switched to the template, e.g. `v-change-web-domain-tpl user example.com sk-php83-fpm`.
  Needs Apache 2.4 (mod_proxy_fcgi), so CentOS 7 only.

The default `www` pool of every SCL php-fpm listens on 127.0.0.1:9000, so only one version could run;
with `--with-fpm` it is moved to the version's own socket (backup kept).

# System PHP is not touched

The SCL packages come from the `remi-safe` repo. The `remi-phpXX` repos hold replacements for the system
`php` packages and are never enabled. Older versions of this script left one of them enabled; then a plain
`yum update` upgrades the system PHP. The script warns about it, fix with:

    yum-config-manager --disable 'remi-php*'

------------

This can break phpmyadmin, in this case you need delete some mod_php files in /etc/httpd/conf.d/ you can move out all php??.conf just leave php.conf ( not delete maybe you need restore it )

This is aleatory and need more debugin, not always was broken so I cant say you exactly, but the solution is easy

# Differences between version 2 and 3

This work in same way, sk-php-selector3.sh have short code, and sk-php-selector2.sh have a lite more code, but this one  you can modify in easy way, and  you can add for each php version diferent modules, just edit yum install line as your need, if you need specific module in php 7 and orther in php 5 and want customice it use sk-php-selector2.sh

sk-php-selector is a first version may work, but I not recomend you use it
