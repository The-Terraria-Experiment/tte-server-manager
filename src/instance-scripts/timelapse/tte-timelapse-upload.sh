#!/bin/bash
#
# Uploads TShock's world backups to S3 as timelapse frames. Runs on a timer
# (tte-timelapse-upload.timer), on shutdown (tte-timelapse-flush.service), or on
# demand through `tte-timelapse-ctl upload`.
#
# TShock does the capturing. Its BackupManager saves the world every
# BackupInterval minutes to its own file:
#
#   <tshock>/backups/<World>.wld.<yyyy-MM-ddTHH.mm.ssZ>.bak
#
# and deletes them after BackupKeepFor minutes. The web app sets both in
# config.json when timelapse is switched on. This script only ships those files:
#
#   s3://$BUCKET/$PREFIX/$INSTANCE_ID/<encoded world>/<yyyy-MM-ddTHH.mm.ssZ>.wld
#
# The world segment is percent-encoded against [A-Za-z0-9._-], byte for byte,
# with uppercase hex. That is exactly what encodePlayerSegment in
# _shared/shared/utils/tshock/InventoryArchive.ts produces, and the lambdas use
# that function to address a world's frames -- change one, change both.
#
# Usage:
#   tte-timelapse-upload            upload new frames
#   tte-timelapse-upload --flush    same, with a shorter settle time (shutdown)
#   tte-timelapse-upload --pending  print how many frames are waiting; no upload
#
set -euo pipefail
export LC_ALL=C

BUCKET=${TTE_TIMELAPSE_BUCKET:-}
PREFIX=${TTE_TIMELAPSE_PREFIX:-timelapse}
BACKUP_DIR=${TTE_TIMELAPSE_BACKUP_DIR:-/home/ubuntu/terraria/tshock/backups}
STATE_DIR=${TTE_TIMELAPSE_STATE_DIR:-/var/lib/tte-timelapse}
LIB=${TTE_S3_LIB:-/usr/local/lib/tte/tte-s3-put.sh}

# TShock writes a backup from a background thread, not atomically. A file
# younger than this may still be growing, so it waits for the next run. At
# shutdown the server has normally already exited, so the wait can be short;
# it isn't zero because a stop that didn't go through us can race a save.
SETTLE_SEC=60

MODE=upload
case "${1:-}" in
	"")        ;;
	--flush)   SETTLE_SEC=15 ;;
	--pending) MODE=pending ;;
	*)         echo "usage: tte-timelapse-upload [--flush|--pending]" >&2; exit 2 ;;
esac

die() { echo "tte-timelapse-upload: $*" >&2; exit 1; }

# <World>.wld.<timestamp>.bak. The timestamp is TShock's
# "{1:yyyy-MM-ddTHH.mm.ssZ}" -- dots, not colons, so it is also a valid file
# name on Windows, which is where the frames end up.
FRAME_RE='^(.+)\.([0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}\.[0-9]{2}\.[0-9]{2}Z)\.bak$'

# Percent-encodes one key segment. One od fork per world, not per frame: the
# result is cached in ENCODED below.
encode_segment() {
	local hex h n c out=""
	hex=$(printf '%s' "$1" | od -An -v -tx1) || return 1
	for h in $hex; do
		n=$((16#$h))
		if (( (n >= 48 && n <= 57) || (n >= 65 && n <= 90) || (n >= 97 && n <= 122) || n == 45 || n == 46 || n == 95 )); then
			printf -v c "\\x$h"
			out+=$c
		else
			out+="%${h^^}"
		fi
	done
	# "." and ".." are path segments with a meaning of their own.
	if [[ $out =~ ^\.+$ ]]; then out=${out//./%2E}; fi
	printf '%s' "$out"
}

read_state() {
	_state=""
	if [ -s "$1" ]; then read -r _state < "$1" || true; fi
}

# Frames older than this were taken before timelapse was last switched on.
# They are TShock's ordinary crash backups at its ordinary interval, not frames.
# tte-timelapse-ctl writes it on every off->on transition.
read_state "$STATE_DIR/since"
SINCE=$_state

declare -A ENCODED=()
declare -A LAST=()
declare -A HASH=()
declare -A BLOCKED=()

# Per world: the timestamp of the last frame dealt with (uploaded, or skipped as
# a duplicate) and the hash of the last frame uploaded.
load_world() {
	local world=$1 enc
	if [ -n "${ENCODED[$world]+x}" ]; then return 0; fi
	enc=$(encode_segment "$world") || die "could not encode world name '$world'"
	ENCODED[$world]=$enc
	read_state "$STATE_DIR/worlds/$enc/last"
	LAST[$world]=$_state
	read_state "$STATE_DIR/worlds/$enc/hash"
	HASH[$world]=$_state
}

save_world() {
	local world=$1 enc=${ENCODED[$1]}
	mkdir -p "$STATE_DIR/worlds/$enc"
	printf '%s\n' "${LAST[$world]}" > "$STATE_DIR/worlds/$enc/last"
	printf '%s\n' "${HASH[$world]}" > "$STATE_DIR/worlds/$enc/hash"
}

shopt -s nullglob
# Glob order is name order under LC_ALL=C, so each world's frames come out
# oldest first. That ordering is what lets one timestamp per world stand in for
# a list of everything already sent.
files=("$BACKUP_DIR"/*.bak)

now=$(date +%s)
pending=0
uploaded=0
duplicates=0
failed=0
initialized=0

for path in "${files[@]}"; do
	name=${path##*/}
	[[ $name =~ $FRAME_RE ]] || continue
	world=${BASH_REMATCH[1]}
	ts=${BASH_REMATCH[2]}
	world=${world%.wld}

	# Timestamps compare as strings: fixed width, most significant first.
	if [ -n "$SINCE" ] && [[ $ts < $SINCE ]]; then continue; fi

	load_world "$world"
	if [ -n "${LAST[$world]}" ] && ! [[ ${LAST[$world]} < $ts ]]; then continue; fi

	if [ "$MODE" = pending ]; then
		pending=$((pending + 1))
		continue
	fi

	# A failed frame stops its world for this run, so a later frame can never be
	# recorded as sent while an earlier one is still missing.
	if [ -n "${BLOCKED[$world]+x}" ]; then continue; fi

	mtime=$(stat -c %Y "$path" 2>/dev/null) || continue
	if (( now - mtime < SETTLE_SEC )); then continue; fi

	if [ "$initialized" -eq 0 ]; then
		[ -r "$LIB" ] || die "S3 library not found at $LIB -- re-run install.sh"
		S3_BUCKET=$BUCKET
		S3_CACHE_DIR=$STATE_DIR
		# shellcheck source=../lib/tte-s3-put.sh
		. "$LIB"
		trap s3_cleanup EXIT
		s3_init
		initialized=1
	fi

	hash=$(s3_sha256_file "$path") || die "could not hash $path"

	# The backup timer keeps running while nobody is connected, and Terraria does
	# not advance a world with no players in it. Those saves come out identical,
	# so they are recorded as dealt with and not sent.
	if [ "$hash" = "${HASH[$world]}" ]; then
		LAST[$world]=$ts
		save_world "$world"
		duplicates=$((duplicates + 1))
		continue
	fi

	key="$PREFIX/$S3_IID/${ENCODED[$world]}/$ts.wld"
	if s3_put_file "$path" "$key" "application/octet-stream" "$hash"; then
		LAST[$world]=$ts
		HASH[$world]=$hash
		save_world "$world"
		uploaded=$((uploaded + 1))
	else
		BLOCKED[$world]=1
		failed=$((failed + 1))
	fi
done

if [ "$MODE" = pending ]; then
	echo "$pending"
	exit 0
fi

if [ "$uploaded" -gt 0 ] || [ "$duplicates" -gt 0 ] || [ "$failed" -gt 0 ]; then
	echo "uploaded $uploaded frame(s), skipped $duplicates unchanged, $failed failed"
fi

if [ "$failed" -gt 0 ]; then
	die "$failed frame(s) failed to upload; they will be retried on the next run"
fi
