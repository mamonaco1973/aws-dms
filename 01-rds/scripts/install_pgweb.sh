#!/bin/bash
# ==============================================================================
# FILE: install_pgweb.sh
# ==============================================================================
# ORCHESTRATION SCRIPT: PGWEB INSTALL
# ==============================================================================
# Installs and configures pgweb as a systemd-managed web UI for PostgreSQL.
# The PostgreSQL RDS instance starts empty: the DMS task in 02-dms creates
# the sakila schema and loads it.
#
# High-level flow:
#   1) Install required packages (postgresql-client, unzip).
#   2) Install the pgweb binary.
#   3) Register pgweb as a systemd service on port 80.
#
# Notes:
# - pgweb listens on all interfaces (0.0.0.0) and starts unconnected; you
#   sign in to the target database from its login form.
# ==============================================================================

set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

# ------------------------------------------------------------------------------
# UPDATE AND INSTALL DEPENDENCIES
# ------------------------------------------------------------------------------
# postgresql-client gives psql for checking the migrated data by hand.
# ------------------------------------------------------------------------------

apt-get update -y
apt-get install -y postgresql-client unzip wget

# ------------------------------------------------------------------------------
# INSTALL PGWEB
# ------------------------------------------------------------------------------

PGWEB_VERSION="0.17.0"
PGWEB_BIN="/usr/local/bin/pgweb"

cd /tmp
wget -q "https://github.com/sosedoff/pgweb/releases/download/v${PGWEB_VERSION}/pgweb_linux_amd64.zip"
unzip -o pgweb_linux_amd64.zip >> /root/pgweb.log 2>&1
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
systemctl status pgweb --no-pager >> /root/pgweb.log 2>&1 || true
