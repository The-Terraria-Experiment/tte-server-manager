#!/bin/bash
#
# Control surface for the timelapse uploader. Installed to
# /usr/local/bin/tte-timelapse-ctl and driven over SSM by server-manager (see
# _shared/shared/utils/tshock/WorldTimelapse.ts), which is how the web UI turns
# it on and off.
#
# Usage:
#   tte-timelapse-ctl status
#   tte-timelapse-ctl apply [--enabled=true|false] [--backup-dir=<path>]
#   tte-timelapse-ctl upload
#
# This only controls whether frames are *shipped*. How often they are *taken* is
# TShock's BackupInterval in config.json, which the lambda sets alongside this.
#
# Off means `systemctl disable`. Nothing is deleted: the uploader's state stays,
# so switching back on resumes where it left off -- except that frames taken
# while it was off are skipped (see the `since` stamp below).
#
set -euo pipefail

ENV_FILE=${TTE_TIMELAPSE_ENV_FILE:-/etc/tte-timelapse.env}
UNIT_DIR=${TTE_TIMELAPSE_UNIT_DIR:-/etc/systemd/system}

UPLOAD_TIMER=tte-timelapse-upload.timer
UPLOAD_SERVICE=tte-timelapse-upload.service
FLUSH_SERVICE=tte-timelapse-flush.service

die() { echo "tte-timelapse-ctl: $*" >&2; exit 1; }

require_root() {
	[ "$(id -u)" -eq 0 ] || die "must run as root"
}

load_config() {
	CFG_BUCKET=""
	CFG_PREFIX="timelapse"
	CFG_BACKUP_DIR="/home/ubuntu/terraria/tshock/backups"
	CFG_STATE_DIR="/var/lib/tte-timelapse"

	if [ -f "$ENV_FILE" ]; then
		# Root-owned and root-written.
		# shellcheck disable=SC1090
		. "$ENV_FILE"
		CFG_BUCKET=${TTE_TIMELAPSE_BUCKET:-$CFG_BUCKET}
		CFG_PREFIX=${TTE_TIMELAPSE_PREFIX:-$CFG_PREFIX}
		CFG_BACKUP_DIR=${TTE_TIMELAPSE_BACKUP_DIR:-$CFG_BACKUP_DIR}
		CFG_STATE_DIR=${TTE_TIMELAPSE_STATE_DIR:-$CFG_STATE_DIR}
	fi
}

save_config() {
	[ -n "$CFG_BUCKET" ] || die "TTE_TIMELAPSE_BUCKET missing from $ENV_FILE -- run install.sh first"

	cat > "$ENV_FILE" <<EOF
TTE_TIMELAPSE_BUCKET=$CFG_BUCKET
TTE_TIMELAPSE_PREFIX=$CFG_PREFIX
TTE_TIMELAPSE_BACKUP_DIR=$CFG_BACKUP_DIR
TTE_TIMELAPSE_STATE_DIR=$CFG_STATE_DIR
EOF
	chmod 0644 "$ENV_FILE"
}

# The path is written into an env file and a JSON status line, so it is held to
# characters that need no quoting in either.
check_path() {
	case "$1" in
		/*) ;;
		*) die "--backup-dir must be an absolute path, got '$1'" ;;
	esac
	case "$1" in
		*[!A-Za-z0-9/._-]*) die "--backup-dir may only contain letters, digits and / . _ -" ;;
	esac
}

# is-enabled exits 1 for a disabled unit and is-active 3 for an inactive one;
# unguarded under `set -e`, "off" would surface as a failed SSM command.
unit_enabled() { systemctl is-enabled "$1" 2>/dev/null || echo missing; }
unit_active()  { systemctl is-active  "$1" 2>/dev/null || echo inactive; }

# "2026-11-28T14.05.00Z" -> epoch seconds, or 0.
ts_to_epoch() {
	local t=$1
	if [ -z "$t" ]; then echo 0; return; fi
	t=${t//./:}
	date -u -d "$t" +%s 2>/dev/null || echo 0
}

cmd_status() {
	load_config

	local installed enabled active dir_exists pending last_raw last newest t f
	if [ -f "$UNIT_DIR/$UPLOAD_TIMER" ]; then installed=true; else installed=false; fi
	if [ "$(unit_enabled "$UPLOAD_TIMER")" = "enabled" ]; then enabled=true; else enabled=false; fi
	if [ "$(unit_active "$UPLOAD_TIMER")" = "active" ]; then active=true; else active=false; fi
	if [ -d "$CFG_BACKUP_DIR" ]; then dir_exists=true; else dir_exists=false; fi

	pending=0
	if [ "$installed" = true ] && [ -x /usr/local/bin/tte-timelapse-upload ]; then
		pending=$(env \
			TTE_TIMELAPSE_BACKUP_DIR="$CFG_BACKUP_DIR" \
			TTE_TIMELAPSE_STATE_DIR="$CFG_STATE_DIR" \
			/usr/local/bin/tte-timelapse-upload --pending 2>/dev/null || echo 0)
		case "$pending" in ''|*[!0-9]*) pending=0 ;; esac
	fi

	last_raw=$(systemctl show "$UPLOAD_SERVICE" -p ExecMainExitTimestamp --value 2>/dev/null || echo "")
	if [ -n "$last_raw" ]; then
		last=$(date -d "$last_raw" +%s 2>/dev/null || echo 0)
	else
		last=0
	fi

	# The newest frame any world has had dealt with.
	newest=""
	shopt -s nullglob
	for f in "$CFG_STATE_DIR"/worlds/*/last; do
		t=""
		read -r t < "$f" || true
		if [[ $t > $newest ]]; then newest=$t; fi
	done

	printf '{"installed":%s,"enabled":%s,"active":%s,"backupDir":"%s","backupDirExists":%s,"pendingFrames":%s,"lastUploadAt":%s,"lastFrameAt":%s}\n' \
		"$installed" "$enabled" "$active" "$CFG_BACKUP_DIR" "$dir_exists" \
		"$pending" "$last" "$(ts_to_epoch "$newest")"
}

cmd_apply() {
	require_root
	load_config

	local want_enabled="" want_dir="" arg was_enabled
	for arg in "$@"; do
		case "$arg" in
			--enabled=*)    want_enabled=${arg#*=} ;;
			--backup-dir=*) want_dir=${arg#*=} ;;
			*) die "unknown argument: $arg" ;;
		esac
	done

	if [ "$(unit_enabled "$UPLOAD_TIMER")" = "enabled" ]; then was_enabled=true; else was_enabled=false; fi
	if [ -z "$want_enabled" ]; then want_enabled=$was_enabled; fi
	case "$want_enabled" in
		true|false) ;;
		*) die "--enabled must be true or false, got '$want_enabled'" ;;
	esac

	if [ -n "$want_dir" ]; then
		check_path "$want_dir"
		CFG_BACKUP_DIR=$want_dir
	fi
	save_config

	install -d -o ubuntu -g ubuntu -m 0755 "$CFG_STATE_DIR"

	if [ "$want_enabled" = true ]; then
		# Only on off->on. Re-applying to a running uploader must not move the floor
		# forward, or frames waiting to upload would be dropped.
		if [ "$was_enabled" = false ]; then
			date -u +%Y-%m-%dT%H.%M.%SZ > "$CFG_STATE_DIR/since"
			chown ubuntu:ubuntu "$CFG_STATE_DIR/since"
		fi

		systemctl daemon-reload
		systemctl enable "$UPLOAD_TIMER" >/dev/null 2>&1 || true
		systemctl restart "$UPLOAD_TIMER"
		# Started, not just enabled: its whole job is the ExecStop, which only runs
		# if the unit is active when the box goes down.
		systemctl enable "$FLUSH_SERVICE" >/dev/null 2>&1 || true
		systemctl start "$FLUSH_SERVICE"
	else
		systemctl disable --now "$UPLOAD_TIMER" >/dev/null 2>&1 || true
		# Stopped last: stopping runs ExecStop, which ships whatever frames were
		# still waiting, so switching off ends with them in S3.
		systemctl disable "$FLUSH_SERVICE" >/dev/null 2>&1 || true
		systemctl stop "$FLUSH_SERVICE" >/dev/null 2>&1 || true
	fi

	cmd_status
}

cmd_upload() {
	require_root
	# Through systemd so the run gets the unit's idle scheduling and sandboxing
	# rather than running as unrestricted root at normal priority.
	systemctl start --wait "$UPLOAD_SERVICE"
	cmd_status
}

case "${1:-}" in
	status) cmd_status ;;
	apply)  shift; cmd_apply "$@" ;;
	upload) shift; cmd_upload "$@" ;;
	*) die "usage: tte-timelapse-ctl {status|apply [--flags]|upload}" ;;
esac
