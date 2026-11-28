#!/bin/bash
# ================================================================================
# File: install-phpmyadmin.sh
#
# Purpose:
#   Non-interactive install of phpMyAdmin on Ubuntu 26.04, pointed at the
#   MySQL RDS instance, then loads the Sakila sample database into it. Sakila
#   is the DMS migration source.
#
# Notes:
#   - NO local MySQL/MariaDB installation; only the client
#   - dbconfig-common explicitly disabled
#   - Writes /root/sakila.status: "done" after a clean load, "failed" if any
#     step fails. apply.sh polls this file over SSM before starting DMS.
#   - Rendered by Terraform templatefile(): a doubled dollar sign before a
#     brace is a bash expansion; DB_* placeholders are filled by Terraform.
# ================================================================================

set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

STATUS_FILE=/root/sakila.status
LOG=/root/userdata.log

# --------------------------------------------------------------------------------
# Failure marker
# Any error from here on marks the load failed so apply.sh stops waiting.
# --------------------------------------------------------------------------------
trap 'echo failed > "$STATUS_FILE"' ERR

# --------------------------------------------------------------------------------
# Install Apache + PHP + required extensions + MySQL client
# --------------------------------------------------------------------------------
apt-get update -y
apt-get install -y \
  apache2 \
  php \
  libapache2-mod-php \
  php-mysql \
  php-mbstring \
  php-zip \
  php-gd \
  php-curl \
  unzip \
  wget \
  mysql-client

# --------------------------------------------------------------------------------
# Preseed phpMyAdmin debconf answers (NO PROMPTS)
# --------------------------------------------------------------------------------
echo "phpmyadmin phpmyadmin/dbconfig-install boolean false" | debconf-set-selections
echo "phpmyadmin phpmyadmin/reconfigure-webserver multiselect apache2" | debconf-set-selections

apt-get install -y phpmyadmin

# --------------------------------------------------------------------------------
# Point phpMyAdmin at the MySQL RDS endpoint with cookie sign-in
# --------------------------------------------------------------------------------
tee /etc/phpmyadmin/config.inc.php >/dev/null <<EOF
<?php
\$cfg['blowfish_secret'] = '$(openssl rand -hex 16)';

\$i = 1;
\$cfg['Servers'][\$i]['auth_type'] = 'cookie';
\$cfg['Servers'][\$i]['host'] = '${DB_ENDPOINT}';
\$cfg['Servers'][\$i]['port'] = '${DB_PORT}';
\$cfg['Servers'][\$i]['connect_type'] = 'tcp';
\$cfg['Servers'][\$i]['compress'] = false;
\$cfg['Servers'][\$i]['AllowNoPassword'] = false;
EOF

# --------------------------------------------------------------------------------
# Enable the PHP module for whatever PHP version the release ships
# (8.5 on 26.04), plus rewrite.
# --------------------------------------------------------------------------------
PHP_VER="$(php -r 'echo PHP_MAJOR_VERSION.".".PHP_MINOR_VERSION;')"
a2enmod "php$${PHP_VER}" rewrite

# --------------------------------------------------------------------------------
# Redirect root URL to phpMyAdmin
# Allows http://<host>/ to work in addition to http://<host>/phpmyadmin/
# --------------------------------------------------------------------------------
echo 'RedirectMatch ^/$ /phpmyadmin/' > /etc/apache2/conf-available/root-redirect.conf
a2enconf root-redirect
systemctl restart apache2

echo "NOTE: phpMyAdmin installed; database endpoint ${DB_ENDPOINT}" >> "$LOG"

# --------------------------------------------------------------------------------
# Load the Sakila sample database (the DMS source)
# --------------------------------------------------------------------------------
cd /tmp
wget -q https://downloads.mysql.com/docs/sakila-db.zip
unzip -o sakila-db.zip >> "$LOG" 2>&1
cd sakila-db

# Pass the password through the environment, not the command line.
export MYSQL_PWD='${DB_PASSWORD}'
MYSQL=(mysql -h "${DB_ENDPOINT}" -P "${DB_PORT}" -u "${DB_USER}")

# RDS can still be finishing its first backup when the host boots; retry the
# first connection for up to ten minutes.
for i in $(seq 1 60); do
  if "$${MYSQL[@]}" -e "SELECT 1" >/dev/null 2>&1; then
    break
  fi
  echo "NOTE: Waiting for MySQL ($i/60)" >> "$LOG"
  sleep 10
done

echo "NOTE: Loading 'sakila' into ${DB_ENDPOINT}" >> "$LOG"
"$${MYSQL[@]}" -e "CREATE DATABASE IF NOT EXISTS sakila;" >> "$LOG" 2>&1
"$${MYSQL[@]}" sakila < sakila-schema.sql >> "$LOG" 2>&1
"$${MYSQL[@]}" sakila < sakila-data.sql >> "$LOG" 2>&1

echo "NOTE: Sakila load complete" >> "$LOG"
echo done > "$STATUS_FILE"
