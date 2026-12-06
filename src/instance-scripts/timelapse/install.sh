#!/bin/bash
#
# Installs the timelapse uploader on a TShock instance. Idempotent -- re-run it
# to pick up script changes.
#
# Needs the whole instance-scripts/ directory staged together: the S3 signing
# library comes from ../lib.
#
# Usage:
#   sudo TTE_TIMELAPSE_BUCKET=<logs-bucket> ./install.sh
#
# Optional:
#   TTE_TIMELAPSE_BACKUP_DIR  TShock's backups folder (default
#                             /home/ubuntu/terraria/tshock/backups). The web UI
#                             passes its own value on every apply.
#   TTE_TIMELAPSE_ENABLED     true|false. Unset keeps the current state; a fresh
#                             install defaults to off, since timelapse is opt-in
#                             per instance from the web UI.
#
set -euo pipefail

ENV_FILE=/etc/tte-timelapse.env

# Caller's values beat what the box already has, which beats defaults. Captured
# before the env file is sourced, which would otherwise overwrite them.
ARG_BUCKET=${TTE_TIMELAPSE_BUCKET:-}
ARG_BACKUP_DIR=${TTE_TIMELAPSE_BACKUP_DIR:-}
ARG_ENABLED=${TTE_TIMELAPSE_ENABLED:-}

if [ -f "$ENV_FILE" ]; then
	FRESH_INSTALL=0
	# shellcheck disable=SC1090
	. "$ENV_FILE"
else
	FRESH_INSTALL=1
fi

BUCKET=${ARG_BUCKET:-${TTE_TIMELAPSE_BUCKET:-}}
PREFIX=${TTE_TIMELAPSE_PREFIX:-timelapse}
BACKUP_DIR=${ARG_BACKUP_DIR:-${TTE_TIMELAPSE_BACKUP_DIR:-/home/ubuntu/terraria/tshock/backups}}
STATE_DIR=${TTE_TIMELAPSE_STATE_DIR:-/var/lib/tte-timelapse}

ENABLED=$ARG_ENABLED
if [ -z "$ENABLED" ] && [ "$FRESH_INSTALL" -eq 1 ]; then
	ENABLED=false
fi

[ -n "$BUCKET" ] || { echo "TTE_TIMELAPSE_BUCKET must be set to the logs bucket name" >&2; exit 1; }
[ "$(id -u)" -eq 0 ] || { echo "must run as root" >&2; exit 1; }

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
lib="$here/../lib/tte-s3-put.sh"
[ -f "$lib" ] || { echo "S3 library not found at $lib -- stage the whole instance-scripts/ directory" >&2; exit 1; }

install -d -m 0755 /usr/local/lib/tte
install -m 0644 "$lib" /usr/local/lib/tte/tte-s3-put.sh
install -m 0755 "$here/tte-timelapse-upload.sh" /usr/local/bin/tte-timelapse-upload
install -m 0755 "$here/tte-timelapse-ctl.sh" /usr/local/bin/tte-timelapse-ctl

install -d -o ubuntu -g ubuntu -m 0755 "$STATE_DIR"

cat > "$ENV_FILE" <<EOF
TTE_TIMELAPSE_BUCKET=$BUCKET
TTE_TIMELAPSE_PREFIX=$PREFIX
TTE_TIMELAPSE_BACKUP_DIR=$BACKUP_DIR
TTE_TIMELAPSE_STATE_DIR=$STATE_DIR
EOF
chmod 0644 "$ENV_FILE"

for unit in tte-timelapse-upload.service tte-timelapse-upload.timer tte-timelapse-flush.service; do
	install -m 0644 "$here/systemd/$unit" "/etc/systemd/system/$unit"
done

systemctl daemon-reload

apply_args=()
if [ -n "$ENABLED" ]; then apply_args+=(--enabled="$ENABLED"); fi
/usr/local/bin/tte-timelapse-ctl apply "${apply_args[@]}" >/dev/null

echo "installed. backups: $BACKUP_DIR  bucket: s3://$BUCKET/$PREFIX/"
echo "status: $(/usr/local/bin/tte-timelapse-ctl status)"
