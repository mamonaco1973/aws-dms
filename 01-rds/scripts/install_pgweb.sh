#!/bin/bash
# ==============================================================================
# FILE: install_pgweb.sh
# ==============================================================================
# ORCHESTRATION SCRIPT: PGWEB INSTALL AND TARGET DATABASE
# ==============================================================================
# Installs pgweb as a systemd-managed web UI for PostgreSQL, then creates
# the empty "sakila" database on the PostgreSQL RDS instance. DMS can
# create schemas and tables but not databases, so the target database has
# to exist before the task runs.
#
# High-level flow:
#   1) Install required packages (postgresql-client, unzip).
#   2) Install the pgweb binary and register it on port 80.
#   3) Wait for PostgreSQL, then create the sakila database.
#
# Notes:
# - pgweb listens on all interfaces (0.0.0.0) and starts unconnected; you
#   sign in to the target database from its login form.
# - Writes /root/sakila-db.status: "done" once the database exists,
#   "failed" if any step fails. apply.sh polls this file over SSM.
# - Rendered by Terraform templatefile(): a doubled dollar sign before a
#   brace is a bash expansion; DB_* placeholders are filled by Terraform.
# ==============================================================================

set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

STATUS_FILE=/root/sakila-db.status
LOG=/root/pgweb.log

# ------------------------------------------------------------------------------
# FAILURE MARKER
# ------------------------------------------------------------------------------
# Any error from here on marks the setup failed so apply.sh stops waiting.
# ------------------------------------------------------------------------------
trap 'echo failed > "$STATUS_FILE"' ERR

# ------------------------------------------------------------------------------
# UPDATE AND INSTALL DEPENDENCIES
# ------------------------------------------------------------------------------
# postgresql-client gives psql, used below to create the target database
# and for checking the migrated data by hand.
# ------------------------------------------------------------------------------

apt-get update -y
apt-get install -y postgresql-client unzip wget

# ------------------------------------------------------------------------------
# INSTALL PGWEB
# ------------------------------------------------------------------------------

PGWEB_VERSION="0.17.0"
PGWEB_BIN="/usr/local/bin/pgweb"

cd /tmp
wget -q "https://github.com/sosedoff/pgweb/releases/download/v$${PGWEB_VERSION}/pgweb_linux_amd64.zip"
unzip -o pgweb_linux_amd64.zip >> "$LOG" 2>&1
install -m 0755 pgweb_linux_amd64 "$PGWEB_BIN"

# ------------------------------------------------------------------------------
# CREATE SYSTEMD UNIT FILE
# ------------------------------------------------------------------------------
# Bind to all interfaces on port 80 so the browser can reach it directly.
# ------------------------------------------------------------------------------

cat <<EOF > /etc/systemd/system/pgweb.service
[Unit]
Description=Pgweb - Web UI for PostgreSQL
After=network.target

[Service]
Type=simple
ExecStart=$PGWEB_BIN --listen=80 --bind 0.0.0.0
Restart=on-failure
User=root
WorkingDirectory=/root

[Install]
WantedBy=multi-user.target
EOF

# ------------------------------------------------------------------------------
# ENABLE AND START PGWEB SERVICE
# ------------------------------------------------------------------------------

systemctl daemon-reload
systemctl enable --now pgweb
systemctl status pgweb --no-pager >> "$LOG" 2>&1 || true

# ------------------------------------------------------------------------------
# CREATE THE SAKILA TARGET DATABASE
# ------------------------------------------------------------------------------
# Connects to the default "postgres" database to create "sakila". RDS for
# PostgreSQL forces SSL. The password goes through the environment, not
# the command line.
# ------------------------------------------------------------------------------

export PGPASSWORD='${DB_PASSWORD}'
PSQL=(psql "host=${DB_ENDPOINT} port=5432 user=${DB_USER} dbname=postgres sslmode=require" -v ON_ERROR_STOP=1 -tAq)

# The instance can still be finishing its first backup when the host
# boots; retry the first connection for up to ten minutes.
for i in $(seq 1 60); do
  if "$${PSQL[@]}" -c "SELECT 1" >/dev/null 2>&1; then
    break
  fi
  echo "NOTE: Waiting for PostgreSQL ($i/60)" >> "$LOG"
  sleep 10
done

# CREATE DATABASE has no IF NOT EXISTS; check first so a re-run is safe.
EXISTS="$("$${PSQL[@]}" -c "SELECT 1 FROM pg_database WHERE datname = 'sakila'")"
if [ "$EXISTS" != "1" ]; then
  "$${PSQL[@]}" -c "CREATE DATABASE sakila" >> "$LOG" 2>&1
fi

echo "NOTE: Database 'sakila' ready on ${DB_ENDPOINT}" >> "$LOG"
echo done > "$STATUS_FILE"
