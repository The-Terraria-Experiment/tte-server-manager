#!/bin/bash
#
# Full provisioning for a fresh TTE Terraria EC2 instance. Idempotent -- every
# step is guarded, so re-running upgrades in place rather than duplicating work.
#
# Runs BEFORE SSM is usable (it installs the agent itself), so this is staged on
# the box over SSH rather than delivered by Run Command:
#
#   scp -r setup/ ubuntu@<ip>:/tmp/tte-setup/
#   ssh ubuntu@<ip>
#   sudo TTE_REST_PASSWORD=... /tmp/tte-setup/setup.sh
#
# A tModLoader box also wants TTE_EVENT_API_KEY (the pushLog API Gateway key)
# for the eventlogger step -- see step_eventlogger.
#
# The instance role must already be attached before this runs -- the script
# pulls TShock from S3 and cannot bootstrap its own credentials. See README.
#
# Provisions ONE game server flavor per instance, chosen by TTE_SERVER_TYPE
# (tshock, the default, or tmodloader) and recorded on the inst# row.
#
# Steps run in order; use --only/--skip to re-run a subset:
#   tshock:     awscli dotnet layout norestart ssm tshock metrics timelapse account config register summary
#   tmodloader: awscli layout norestart ssm tmodloader tmlmods metrics credential eventlogger tmlconfig register summary
# (preflight always runs -- later steps depend on what it resolves.)
#
set -euo pipefail

# --- configuration ------------------------------------------------------------
# All overridable from the environment. Defaults match the prod fleet.

ROOT=${TTE_ROOT:-/home/ubuntu/terraria}
RUN_AS=${TTE_USER:-ubuntu}

# Which game server this box runs: tshock or tmodloader. Written to the inst#
# row as serverType, which is how the lambdas know how to launch and manage it.
SERVER_TYPE=${TTE_SERVER_TYPE:-tshock}

TSHOCK_BUCKET=${TTE_TSHOCK_BUCKET:-ttesm-resources}
TSHOCK_KEY=${TTE_TSHOCK_KEY:-tshock/current.zip}

LOGS_BUCKET=${TTE_LOGS_BUCKET:-ttesm-logs}
CONFIG_BUCKET=${TTE_CONFIG_BUCKET:-ttesm-server-configs}
INSTANCE_TABLE=${TTE_INSTANCE_TABLE:-ttesm-instance-data}

# tModLoader artifacts. The release zip is the GitHub tModLoader.zip, mirrored
# into the bucket the same way TShock's is (a static current.zip pointer, ETag
# gated). Each mod in TML_MODS comes from <prefix>/<ModName>.tmod and is enabled.
# The web app's tModLoader update (TML_RELEASE in TModLoaderUpdate.ts) rewrites
# the default current.zip, so keep these defaults in step with it.
TML_BUCKET=${TTE_TML_BUCKET:-ttesm-resources}
TML_KEY=${TTE_TML_KEY:-tmodloader/current.zip}
TML_MODS_PREFIX=${TTE_TML_MODS_PREFIX:-tmodloader/mods}
TML_MODS=${TTE_TML_MODS:-TteControl,TteInventoryMonitor,TteEventLogger}

# tModLoader layout. NOT overridable, and deliberately so: these mirror TML_LAYOUT
# in src/lambda/_shared/shared/utils/tshock/TModLoaderLayout.ts, and the lambdas
# launch from those exact paths (relative to BASE_ROOT, which must equal ROOT).
# Change one, change both.
TML_INSTALL_DIR="$ROOT/tmodloader"
TML_SAVE_DIR="$ROOT/tml-save"
TML_CONFIG_FILE="$TML_SAVE_DIR/serverconfig.txt"
# TteControl's REST credential. Outside every validRoots path on purpose: the
# save directory is browsable from the web UI, and anything browsable can be
# downloaded (and so copied into the S3 filestore).
TML_CREDENTIAL_FILE=/etc/tte/tte-control-credential.json
# TteEventLogger's pushLog endpoint + API key, for the same reason: the mod's
# ModConfig lives in the browsable ModConfigs/. Mirrors
# TML_LAYOUT.eventLoggerEndpointFile, which the launch passes to the mod.
TML_EVENT_ENDPOINT_FILE=/etc/tte/tte-event-logger-endpoint.json
# The API Gateway key the pushLog route takes (x-api-key), and the API stage the
# box pushes to. Prod, like the TShock fleet: the player log and auto-shutoff's
# idle timer are per environment, and prod is where they matter.
EVENT_API_KEY=${TTE_EVENT_API_KEY:-}
EVENT_API_BASE=${TTE_EVENT_API_BASE:-https://y9q6bctuci.execute-api.us-east-2.amazonaws.com/prod}

# nickname=path pairs, comma-separated, paths relative to BASE_ROOT/TTE_ROOT.
# The TShock default matches the existing fleet's validRoots (checked against the
# live ttesm-instance-data table, not guessed). The tModLoader "worlds" root must
# stay <save>/Worlds: that is where -autocreate writes, and where worldgen waits for the file.
case "$SERVER_TYPE" in
	tmodloader) DEFAULT_VALID_ROOTS="main=/tml-save,worlds=/tml-save/Worlds,mods=/tml-save/Mods,modconfigs=/tml-save/ModConfigs" ;;
	*)          DEFAULT_VALID_ROOTS="main=/tshock,worlds=/worlds,plugins=/tshock/ServerPlugins" ;;
esac
VALID_ROOTS=${TTE_VALID_ROOTS:-$DEFAULT_VALID_ROOTS}
WORLD_PATH_NICKNAMES=${TTE_WORLD_PATH_NICKNAMES:-worlds}

REST_PORT=${TTE_REST_PORT:-3891}
REST_USER=${TTE_REST_USER:-ttesm_lambda_user}
REST_GROUP=${TTE_REST_GROUP:-ttesm-rest}
REST_PASSWORD=${TTE_REST_PASSWORD:-}

DOTNET_MAJOR=${TTE_DOTNET_MAJOR:-9}

# Permissions the lambda's REST calls require. Kept in sync with the endpoint
# table in the docstring on _shared/shared/utils/tshock/TShockAPI.ts -- if you
# add a REST call there that needs a new permission, add it here too or the call
# 403s on a fresh box (and only on a fresh box: already-provisioned instances
# keep whatever their group was created with, so it won't reproduce on the
# existing fleet -- grant it there by hand with
#   /group addperm ttesm-rest <perm>
# via the Run TShock Command tile).
#
# Note the trailing "tshock.*" does NOT cover plugin permissions -- those live
# under their own prefix and each needs its own entry.
REST_PERMS=(
	tshock.rest.maintenance
	tshock.rest.useapi
	tshock.rest.cfg
	tshock.rest.mute
	tshock.rest.kill
	tshock.rest.kick
	"tshock.rest.bans.*"
	tshock.rest.users.info
	tshock.rest.broadcast
	"playerinfo.*"
	"tshock.*"
	# InventoryMonitor plugin (tshock-inventory-monitor). Harmless if the plugin
	# isn't installed -- the permission simply grants nothing.
	"invmonitor.rest.*"
)

# preflight is deliberately absent -- it always runs, since later steps depend on
# the ARCH/INSTANCE_ID it resolves. tModLoader has no dotnet step (it carries its
# own runtime, installed by step_tmodloader) and no account/config steps (there is
# no TShock user table; TteControl reads the credential file step_credential writes).
case "$SERVER_TYPE" in
	tmodloader) STEPS=(awscli layout norestart ssm tmodloader tmlmods metrics credential eventlogger tmlconfig register summary) ;;
	*)          STEPS=(awscli dotnet layout norestart ssm tshock metrics timelapse account config register summary) ;;
esac

# --- plumbing -----------------------------------------------------------------

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ONLY=""
SKIP=""

# The account step leaves a server and a fifo-holder running. An EXIT trap, not a
# RETURN one -- die() exits the script outright, and a RETURN trap would never
# fire, orphaning a TShock process holding the setup world open.
ACCOUNT_SERVER_PID=""
ACCOUNT_HOLDER_PID=""

# `tte-metrics-ctl status` output from step_metrics, consumed by step_register.
# Empty when metrics was skipped via --only/--skip, which is exactly when the
# row should not claim a metrics config.
METRICS_STATUS_JSON=""
cleanup_account() {
	# Each kill needs its own `|| true`, and the reason is subtle enough to be worth
	# stating: under `set -e` the failure of a non-final command in an AND-list is
	# exempt, but the failure of the LAST one is not. `[ -n "$PID" ] && kill "$PID"`
	# therefore takes the whole script down when the kill fails -- and the kill
	# always fails on the normal path, because step_account sends /off and waits 5s,
	# so TShock has already exited and been reaped by the time this runs.
	#
	# That cost us a provisioned instance: the script died silently right after
	# "console ready after XXs" (cleanup_account is called before the step's own ok
	# line), so config, register and summary never ran. The box came up with REST
	# disabled on TShock's default port, no S3 config seed, no /etc/tte-instance.env
	# and no by-hand instructions printed -- and every TShock REST call to it was
	# refused. `2>/dev/null` hides the message but not the status; only `|| true` does.
	if [ -n "$ACCOUNT_HOLDER_PID" ]; then
		kill "$ACCOUNT_HOLDER_PID" 2>/dev/null || true
	fi
	if [ -n "$ACCOUNT_SERVER_PID" ]; then
		kill "$ACCOUNT_SERVER_PID" 2>/dev/null || true
	fi
	ACCOUNT_SERVER_PID=""
	ACCOUNT_HOLDER_PID=""
	rm -f /tmp/tte-setup-ctl /tmp/tte-setup-world.wld
	return 0
}
trap cleanup_account EXIT

log()  { printf '\033[1;36m==>\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m  ok\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m  !!\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31mFATAL\033[0m %s\n' "$*" >&2; exit 1; }

while [ $# -gt 0 ]; do
	case "$1" in
		--only) ONLY=$2; shift 2 ;;
		--skip) SKIP=$2; shift 2 ;;
		--help|-h)
			echo "usage: sudo [ENV=...] $0 [--only step,step] [--skip step,step]"
			echo "steps (TTE_SERVER_TYPE=$SERVER_TYPE): ${STEPS[*]}"
			exit 0 ;;
		*) die "unknown argument: $1" ;;
	esac
done

should_run() {
	local step=$1
	if [ -n "$ONLY" ] && [[ ",$ONLY," != *",$step,"* ]]; then return 1; fi
	if [ -n "$SKIP" ] && [[ ",$SKIP," == *",$step,"* ]]; then return 1; fi
	return 0
}

# The dotnet/aws installs put binaries somewhere the current shell hasn't seen.
export PATH=$PATH:/usr/local/bin:/usr/share/dotnet:/snap/bin

# --- steps --------------------------------------------------------------------

step_preflight() {
	log "preflight"

	[ "$(id -u)" -eq 0 ] || die "must run as root (sudo $0)"
	id "$RUN_AS" >/dev/null 2>&1 || die "user '$RUN_AS' does not exist"

	command -v apt-get >/dev/null 2>&1 || die "expected a Debian/Ubuntu instance (no apt-get)"

	case "$SERVER_TYPE" in
		tshock|tmodloader) ;;
		*) die "TTE_SERVER_TYPE must be 'tshock' or 'tmodloader' (got '$SERVER_TYPE')" ;;
	esac

	# Everything downstream needs at least one of these; fail now with a clear
	# message rather than halfway through an install.
	if [ "$SERVER_TYPE" = tmodloader ]; then
		[ -n "$TML_BUCKET" ] || die "TTE_TML_BUCKET must be set (bucket holding the tModLoader zip and mods)"
		[[ ",$TML_MODS," == *",TteControl,"* ]] || die "TTE_TML_MODS must include TteControl -- without it the server has no REST API and the web app cannot manage it"
	else
		[ -n "$TSHOCK_BUCKET" ] || die "TTE_TSHOCK_BUCKET must be set (bucket holding the TShock zip)"
	fi
	[ -n "$LOGS_BUCKET" ]   || die "TTE_LOGS_BUCKET must be set (logs bucket, for metrics + console logs)"
	[ -n "$REST_PASSWORD" ] || die "TTE_REST_PASSWORD must be set, and must match TSHOCK_PASSWORD in the secret named by TSHOCK_SECRET_NAME"
	if [ "$SERVER_TYPE" = tmodloader ] && [ "$REST_PORT" != 3891 ]; then
		warn "TTE_REST_PORT=$REST_PORT only applies to TShock; TteControl's port comes from its own ModConfig (default 3891) and must match the lambdas' TSHOCK_API_PORT"
	fi

	ARCH=$(uname -m)
	case "$ARCH" in
		x86_64)  AWS_ARCH=x86_64;  DOTNET_ARCH=x64 ;;
		aarch64) AWS_ARCH=aarch64; DOTNET_ARCH=arm64 ;;
		*) die "unsupported architecture: $ARCH" ;;
	esac

	# IMDSv2. Also doubles as the check that we're actually on EC2.
	local imds_token
	imds_token=$(curl -sS -X PUT "http://169.254.169.254/latest/api/token" \
		-H "X-aws-ec2-metadata-token-ttl-seconds: 300" --max-time 5 2>/dev/null) \
		|| die "could not reach IMDS -- is this an EC2 instance?"

	INSTANCE_ID=$(curl -sS -H "X-aws-ec2-metadata-token: $imds_token" \
		--max-time 5 "http://169.254.169.254/latest/meta-data/instance-id")
	[ -n "$INSTANCE_ID" ] || die "could not read instance id from IMDS"

	local role
	role=$(curl -sS -H "X-aws-ec2-metadata-token: $imds_token" --max-time 5 \
		"http://169.254.169.254/latest/meta-data/iam/security-credentials/" 2>/dev/null || true)
	[ -n "$role" ] || die "no IAM role attached to this instance -- attach it before running (see README)"

	export DEBIAN_FRONTEND=noninteractive
	apt-get update -qq
	apt-get install -y -qq curl unzip jq ca-certificates sqlite3 >/dev/null

	ok "instance $INSTANCE_ID ($ARCH), role $role"
}

step_awscli() {
	log "aws cli"

	if command -v aws >/dev/null 2>&1 && aws --version 2>&1 | grep -q "aws-cli/2"; then
		ok "already installed: $(aws --version 2>&1)"
		return
	fi

	local tmp
	tmp=$(mktemp -d)
	curl -sS "https://awscli.amazonaws.com/awscli-exe-linux-${AWS_ARCH}.zip" -o "$tmp/awscliv2.zip"
	unzip -q "$tmp/awscliv2.zip" -d "$tmp"
	# --update makes this safe over an existing v2 install.
	"$tmp/aws/install" --update >/dev/null
	rm -rf "$tmp"

	command -v aws >/dev/null 2>&1 || die "aws cli install did not put 'aws' on PATH"
	ok "installed $(aws --version 2>&1)"
}

step_dotnet() {
	log "dotnet ${DOTNET_MAJOR}"

	if command -v dotnet >/dev/null 2>&1 && \
	   dotnet --list-runtimes 2>/dev/null | grep -q "Microsoft.NETCore.App ${DOTNET_MAJOR}\."; then
		ok "runtime ${DOTNET_MAJOR}.x already present"
		return
	fi

	# Ubuntu 24.04+ carries dotnet 9 in its own repos. Older releases don't, so
	# fall back to Microsoft's install script rather than pinning an apt source
	# that may not exist for this release.
	if apt-get install -y -qq "dotnet-runtime-${DOTNET_MAJOR}.0" >/dev/null 2>&1; then
		ok "installed from apt"
	else
		warn "apt has no dotnet-runtime-${DOTNET_MAJOR}.0, falling back to dotnet-install.sh"
		local tmp
		tmp=$(mktemp -d)
		curl -sSL https://dot.net/v1/dotnet-install.sh -o "$tmp/dotnet-install.sh"
		chmod +x "$tmp/dotnet-install.sh"
		"$tmp/dotnet-install.sh" --channel "${DOTNET_MAJOR}.0" --runtime dotnet \
			--architecture "$DOTNET_ARCH" --install-dir /usr/share/dotnet >/dev/null
		ln -sf /usr/share/dotnet/dotnet /usr/local/bin/dotnet
		rm -rf "$tmp"
		ok "installed to /usr/share/dotnet"
	fi

	# TShock is launched by systemd-run without a login shell, so DOTNET_ROOT
	# has to be discoverable system-wide rather than from ubuntu's .bashrc.
	cat > /etc/profile.d/dotnet.sh <<-'EOF'
		export DOTNET_ROOT=/usr/share/dotnet
		export PATH=$PATH:/usr/share/dotnet
		export DOTNET_CLI_TELEMETRY_OPTOUT=1
	EOF
	chmod 0644 /etc/profile.d/dotnet.sh

	dotnet --list-runtimes 2>/dev/null | grep -q "Microsoft.NETCore.App ${DOTNET_MAJOR}\." \
		|| die "dotnet ${DOTNET_MAJOR} runtime still not visible after install"
	ok "runtime ready"
}

step_layout() {
	log "file layout"

	install -d -o "$RUN_AS" -g "$RUN_AS" -m 0755 "$ROOT"
	install -d -o "$RUN_AS" -g "$RUN_AS" -m 0755 "$ROOT/logs"
	# TSHOCK_OUT_LOGS / TSHOCK_ERR_LOGS point *inside* logs/, and the launch command redirects into
	# them with `1>> .../stdout/DATE.log`. Shell redirection creates the file but never the directory,
	# so if these are missing the redirect fails before exec and TShock silently never starts --
	# no world file, no console output, nothing to diagnose from.
	install -d -o "$RUN_AS" -g "$RUN_AS" -m 0755 "$ROOT/logs/stdout"
	install -d -o "$RUN_AS" -g "$RUN_AS" -m 0755 "$ROOT/logs/errout"

	if [ "$SERVER_TYPE" = tmodloader ]; then
		# The save directory (-tmlsavedirectory) is where tModLoader derives
		# Worlds/, Mods/ and ModConfigs/ from. Created here rather than left to the
		# first launch so the mods step has somewhere to put .tmod files, and so the
		# file browser's roots exist before anything has run.
		install -d -o "$RUN_AS" -g "$RUN_AS" -m 0755 "$TML_INSTALL_DIR"
		install -d -o "$RUN_AS" -g "$RUN_AS" -m 0755 "$TML_SAVE_DIR"
		install -d -o "$RUN_AS" -g "$RUN_AS" -m 0755 "$TML_SAVE_DIR/Worlds"
		install -d -o "$RUN_AS" -g "$RUN_AS" -m 0755 "$TML_SAVE_DIR/Mods"
		install -d -o "$RUN_AS" -g "$RUN_AS" -m 0755 "$TML_SAVE_DIR/ModConfigs"
		ok "$ROOT/{tmodloader,tml-save/{Worlds,Mods,ModConfigs},logs/{stdout,errout}}"
		return
	fi

	install -d -o "$RUN_AS" -g "$RUN_AS" -m 0755 "$ROOT/tshock"
	# Sibling to tshock/, not inside it -- matches the existing fleet's "worlds"
	# validRoots entry, and keeps world saves out of the REST-account bootstrap's
	# throwaway world (which lives in /tmp, not here).
	install -d -o "$RUN_AS" -g "$RUN_AS" -m 0755 "$ROOT/worlds"

	ok "$ROOT/{tshock,logs/{stdout,errout},worlds}"
}

# Unattended upgrades run needrestart after every package install, and needrestart
# restarts any service still mapping a replaced library. The game server maps libssl,
# so a routine OpenSSL update SIGTERMs it mid-session and systemd relaunches it a
# second later: every player sees "Lost Connection" and nothing looks down. The
# daily upgrade timer is Persistent and these boxes are off most of the day, so it
# catches up within the first hour of nearly every session. Exempting our launch
# units (tshock-* from launchWorld/beginCreateWorld, tml-* from TModLoaderLaunch)
# leaves the upgrade itself alone; the server picks up the new library on its next
# launch. Rename those units and this regex must follow.
step_norestart() {
	log "needrestart exemption for game server units"

	install -d -m 0755 /etc/needrestart/conf.d
	# A conf.d file, not an edit to needrestart.conf, so a package upgrade can't
	# overwrite it. Adds one key to the shipped override_rc map rather than
	# replacing the map. 0 = never auto-restart.
	cat > /etc/needrestart/conf.d/tte-game-server.conf <<'EOF'
# Managed by tte setup.sh (step_norestart). Never auto-restart the game server
# after a library upgrade: a restart drops every connected player.
$nrconf{override_rc}{qr(^(?:tshock|tml)-\d+-\d+(?:\.service)?$)} = 0;
EOF
	chmod 0644 /etc/needrestart/conf.d/tte-game-server.conf

	ok "/etc/needrestart/conf.d/tte-game-server.conf"
}

step_ssm() {
	log "ssm agent"

	if systemctl is-active --quiet snap.amazon-ssm-agent.amazon-ssm-agent.service 2>/dev/null \
	   || systemctl is-active --quiet amazon-ssm-agent 2>/dev/null; then
		ok "already running"
		return
	fi

	if command -v snap >/dev/null 2>&1; then
		snap install amazon-ssm-agent --classic >/dev/null 2>&1 || true
		snap start amazon-ssm-agent >/dev/null 2>&1 || true
	fi

	if ! systemctl is-active --quiet snap.amazon-ssm-agent.amazon-ssm-agent.service 2>/dev/null; then
		local tmp
		tmp=$(mktemp -d)
		local deb_arch=amd64
		[ "$ARCH" = "aarch64" ] && deb_arch=arm64
		curl -sS "https://s3.amazonaws.com/ec2-downloads-windows/SSMAgent/latest/debian_${deb_arch}/amazon-ssm-agent.deb" \
			-o "$tmp/ssm.deb"
		dpkg -i "$tmp/ssm.deb" >/dev/null
		systemctl enable --now amazon-ssm-agent
		rm -rf "$tmp"
	fi

	ok "installed"
}

step_tshock() {
	log "tshock"

	# Guarded on the object's ETag, not on $TSHOCK_KEY. TTE_TSHOCK_KEY is almost
	# always the static "current.zip" pointer (see README's versioning note), so
	# a marker keyed on the *key string* would match forever -- even after a new
	# build is pushed to that same key -- and this step would silently skip
	# every upgrade. That was the original bug: "re-run to upgrade" only worked
	# if you also changed the key. HeadObject needs only s3:GetObject, which the
	# instance role already has for the download below, so no new permission.
	local marker="$ROOT/tshock/.tte-installed-etag"
	local remote_etag
	remote_etag=$(aws s3api head-object --bucket "$TSHOCK_BUCKET" --key "$TSHOCK_KEY" \
		--query 'ETag' --output text 2>/dev/null) \
		|| die "could not read s3://${TSHOCK_BUCKET}/${TSHOCK_KEY} -- check the key and the instance role's s3:GetObject"
	# --output text renders the ETag's surrounding quotes literally rather than
	# stripping them -- they're part of the field's string value, not JSON
	# syntax -- so trim them with parameter expansion (no pipeline, so no risk
	# of the aws call's exit status being swallowed by a downstream command).
	remote_etag=${remote_etag//\"/}
	[ -n "$remote_etag" ] && [ "$remote_etag" != "None" ] \
		|| die "head-object returned no ETag for s3://${TSHOCK_BUCKET}/${TSHOCK_KEY}"

	if [ -f "$marker" ] && [ "$(cat "$marker")" = "$remote_etag" ] && [ -f "$ROOT/tshock/TShock.Server" ]; then
		ok "already installed (s3://$TSHOCK_BUCKET/$TSHOCK_KEY unchanged, etag $remote_etag)"
		return
	fi

	local tmp
	tmp=$(mktemp -d)
	aws s3 cp "s3://${TSHOCK_BUCKET}/${TSHOCK_KEY}" "$tmp/tshock.zip" >/dev/null \
		|| die "could not download s3://${TSHOCK_BUCKET}/${TSHOCK_KEY} -- check the key and the instance role's s3:GetObject"

	unzip -q -o "$tmp/tshock.zip" -d "$tmp/unpacked"

	# The zip may or may not have a single wrapping directory; normalise both.
	local src="$tmp/unpacked"
	if [ ! -f "$src/TShock.Server" ]; then
		local nested
		nested=$(find "$src" -maxdepth 2 -name TShock.Server -printf '%h\n' -quit)
		[ -n "$nested" ] || die "TShock.Server not found in the zip -- check the artifact layout"
		src=$nested
	fi

	# Preserve config.json / tshock.sqlite across upgrades; the zip shouldn't
	# carry them, but an accidental overwrite would wipe the REST account.
	cp -a "$src/." "$ROOT/tshock/"
	chown -R "$RUN_AS:$RUN_AS" "$ROOT/tshock"
	chmod +x "$ROOT/tshock/TShock.Server"
	printf '%s' "$remote_etag" > "$marker"
	chown "$RUN_AS:$RUN_AS" "$marker"
	rm -rf "$tmp"
	# Migrate off the old key-based marker so it can't linger and confuse a
	# future reader -- its absence is harmless either way, it's just stale.
	rm -f "$ROOT/tshock/.tte-installed-key"

	ok "installed from s3://$TSHOCK_BUCKET/$TSHOCK_KEY (etag $remote_etag)"
}

# Prints an S3 object's ETag, unquoted, or dies naming the object. Same approach
# and reasoning as step_tshock's inline version (which predates this and is left
# alone): upgrades are gated on content, not on the key string, because the keys
# are static pointers that get overwritten in place.
s3_etag() {
	local bucket=$1 key=$2 etag
	etag=$(aws s3api head-object --bucket "$bucket" --key "$key" --query 'ETag' --output text 2>/dev/null) \
		|| die "could not read s3://${bucket}/${key} -- check the key and the instance role's s3:GetObject"
	etag=${etag//\"/}
	[ -n "$etag" ] && [ "$etag" != "None" ] || die "head-object returned no ETag for s3://${bucket}/${key}"
	printf '%s' "$etag"
}

step_tmodloader() {
	log "tmodloader"

	local marker="$TML_INSTALL_DIR/.tte-installed-etag"
	local remote_etag
	remote_etag=$(s3_etag "$TML_BUCKET" "$TML_KEY")

	if [ -f "$marker" ] && [ "$(cat "$marker")" = "$remote_etag" ] && [ -f "$TML_INSTALL_DIR/tModLoader.dll" ]; then
		ok "already installed (s3://$TML_BUCKET/$TML_KEY unchanged, etag $remote_etag)"
	else
		# Replacing the install under a running server would swap its DLLs out from
		# under it. Nothing of ours lives in the install directory (saves, config and
		# the credential are all elsewhere), so the replace itself is safe once it's stopped.
		if pgrep -f 'tModLoader.dll' >/dev/null 2>&1; then
			die "a tModLoader server is running on this box -- stop it from the web UI before upgrading"
		fi

		local tmp
		tmp=$(mktemp -d)
		aws s3 cp "s3://${TML_BUCKET}/${TML_KEY}" "$tmp/tml.zip" >/dev/null \
			|| die "could not download s3://${TML_BUCKET}/${TML_KEY}"
		unzip -q -o "$tmp/tml.zip" -d "$tmp/unpacked"

		local src="$tmp/unpacked"
		if [ ! -f "$src/tModLoader.dll" ]; then
			local nested
			nested=$(find "$src" -maxdepth 2 -name tModLoader.dll -printf '%h\n' -quit)
			[ -n "$nested" ] || die "tModLoader.dll not found in the zip -- expected the GitHub release tModLoader.zip"
			src=$nested
		fi

		# Wholesale replace, not an overlay like TShock's: a release that drops a
		# library would otherwise leave the old one beside tModLoader.dll to be
		# loaded. The bundled runtime (dotnet/) goes too and is reinstalled below.
		rm -rf "$TML_INSTALL_DIR"
		install -d -o "$RUN_AS" -g "$RUN_AS" -m 0755 "$TML_INSTALL_DIR"
		cp -a "$src/." "$TML_INSTALL_DIR/"
		# Zips don't reliably carry the executable bit.
		chmod +x "$TML_INSTALL_DIR"/LaunchUtils/*.sh "$TML_INSTALL_DIR"/*.sh 2>/dev/null || true
		printf '%s' "$remote_etag" > "$marker"
		chown -R "$RUN_AS:$RUN_AS" "$TML_INSTALL_DIR"
		rm -rf "$tmp"
		ok "installed from s3://$TML_BUCKET/$TML_KEY (etag $remote_etag)"
	fi

	# tModLoader runs on the .NET runtime it pins in tModLoader.runtimeconfig.json,
	# installed into <install>/dotnet by its own LaunchUtils. ScriptCaller.sh does
	# this on every launch too, but only here can a failed download be seen: at
	# launch time it happens inside a detached systemd unit, and the server simply
	# never comes up. Run as the server user so the files are owned correctly.
	runuser -u "$RUN_AS" -- bash -c '
		cd "$1/LaunchUtils" || exit 1
		. ./BashUtils.sh
		LogFile=/dev/null
		. ./DotNetVersion.sh
		run_script ./InstallDotNet.sh
	' _ "$TML_INSTALL_DIR" >/dev/null 2>&1 || true
	[ -x "$TML_INSTALL_DIR/dotnet/dotnet" ] \
		|| die "tModLoader's bundled .NET runtime did not install into $TML_INSTALL_DIR/dotnet -- re-run with --only tmodloader and check outbound HTTPS to dot.net"

	ok "runtime ready ($("$TML_INSTALL_DIR/dotnet/dotnet" --list-runtimes 2>/dev/null | grep -m1 NETCore.App || echo unknown))"
}

step_tmlmods() {
	log "tmodloader mods"

	local mods_dir="$TML_SAVE_DIR/Mods"
	local enabled="$mods_dir/enabled.json"
	install -d -o "$RUN_AS" -g "$RUN_AS" -m 0755 "$mods_dir"

	local -a mods
	IFS=',' read -ra mods <<< "$TML_MODS"

	local mod
	for mod in "${mods[@]}"; do
		# The internal mod name is also the file name and the enabled.json entry.
		[[ "$mod" =~ ^[A-Za-z0-9_]+$ ]] || die "invalid mod name in TTE_TML_MODS: '$mod'"

		local key="${TML_MODS_PREFIX}/${mod}.tmod"
		local marker="$mods_dir/.tte-etag-${mod}"
		local etag
		etag=$(s3_etag "$TML_BUCKET" "$key")

		if [ -f "$marker" ] && [ "$(cat "$marker")" = "$etag" ] && [ -f "$mods_dir/${mod}.tmod" ]; then
			ok "$mod unchanged (etag $etag)"
			continue
		fi

		# Download beside, then rename: a half-written .tmod in Mods/ is a mod
		# tModLoader will try, and fail, to load.
		aws s3 cp "s3://${TML_BUCKET}/${key}" "$mods_dir/.${mod}.tmod.part" >/dev/null \
			|| die "could not download s3://${TML_BUCKET}/${key}"
		mv -f "$mods_dir/.${mod}.tmod.part" "$mods_dir/${mod}.tmod"
		printf '%s' "$etag" > "$marker"
		ok "$mod installed (etag $etag) -- takes effect at the next server launch"
	done

	# enabled.json is a JSON array of internal mod names: what the next launch
	# loads. Merged, never replaced, so mods enabled by hand or from the web UI
	# survive a re-run.
	local current='[]'
	if [ -f "$enabled" ]; then
		current=$(cat "$enabled")
	fi
	local add merged
	add=$(jq -n '$ARGS.positional' --args "${mods[@]}")
	merged=$(jq --argjson add "$add" '(. + $add) | unique' <<< "$current") \
		|| die "$enabled is not a JSON array -- fix or delete it, then re-run --only tmlmods"
	printf '%s\n' "$merged" > "$enabled"

	chown -R "$RUN_AS:$RUN_AS" "$mods_dir"
	ok "enabled: $(jq -c . <<< "$merged")"
}

step_credential() {
	log "tte-control credential"

	# Readable by the server's user (it runs TteControl), writable only by root,
	# and outside every validRoots path -- see TML_CREDENTIAL_FILE above. Rewritten
	# on every run, so re-running this step is how a rotated password reaches the
	# box; the server picks it up at its next world load.
	local dir
	dir=$(dirname "$TML_CREDENTIAL_FILE")
	install -d -o root -g "$RUN_AS" -m 0750 "$dir"

	# Values go through the environment, not --arg: jq's argv is visible in ps.
	local tmp
	tmp=$(mktemp)
	TTE_CRED_USER="$REST_USER" TTE_CRED_PASS="$REST_PASSWORD" \
		jq -n '{ username: env.TTE_CRED_USER, password: env.TTE_CRED_PASS }' > "$tmp" \
		|| { rm -f "$tmp"; die "could not build the credential file"; }
	install -o root -g "$RUN_AS" -m 0640 "$tmp" "$TML_CREDENTIAL_FILE"
	rm -f "$tmp"

	ok "$TML_CREDENTIAL_FILE (user '$REST_USER', mode 0640 root:$RUN_AS)"
}

step_eventlogger() {
	log "tte-event-logger endpoint"

	# The event feed is the only input to auto-shutoff's idle timer, the live
	# roster and the item-rule scan (docs/contracts/event-push.md), so every
	# way this step can leave it unconfigured says so loudly. It warns rather
	# than dies so --only runs of other steps don't need the key.
	if [[ ",$TML_MODS," != *",TteEventLogger,"* ]]; then
		warn "TteEventLogger isn't in TTE_TML_MODS -- this server will push no player events, and auto-shutoff will never see it idle"
		return 0
	fi

	if [ -z "$EVENT_API_KEY" ]; then
		if [ -f "$TML_EVENT_ENDPOINT_FILE" ]; then
			ok "$TML_EVENT_ENDPOINT_FILE kept (set TTE_EVENT_API_KEY to rewrite it)"
		else
			warn "TTE_EVENT_API_KEY unset and no $TML_EVENT_ENDPOINT_FILE -- TteEventLogger will discard every event, and auto-shutoff will never see this server idle. Re-run with --only eventlogger and the key."
		fi
		return 0
	fi

	# Root-owned, readable by the server's user, outside every validRoots path,
	# exactly like step_credential. The mod reads it once at load, so a new key
	# reaches a running server at its next launch.
	local url="${EVENT_API_BASE%/}/logging/${INSTANCE_ID}/players/push"
	local dir
	dir=$(dirname "$TML_EVENT_ENDPOINT_FILE")
	install -d -o root -g "$RUN_AS" -m 0750 "$dir"

	# Values go through the environment, not --arg: jq's argv is visible in ps.
	local tmp
	tmp=$(mktemp)
	TTE_EVT_URL="$url" TTE_EVT_KEY="$EVENT_API_KEY" 		jq -n '{ endpointUrl: env.TTE_EVT_URL, apiKey: env.TTE_EVT_KEY }' > "$tmp" 		|| { rm -f "$tmp"; die "could not build the event logger endpoint file"; }
	install -o root -g "$RUN_AS" -m 0640 "$tmp" "$TML_EVENT_ENDPOINT_FILE"
	rm -f "$tmp"

	ok "$TML_EVENT_ENDPOINT_FILE ($url, mode 0640 root:$RUN_AS)"
}

step_tmlconfig() {
	log "tmodloader serverconfig.txt"

	# S3 (inst#<id>/serverconfig.txt) is the source of truth, exactly as config.json
	# is for TShock: the lambdas write password= and difficulty= there and sync it
	# down before launches. So an existing object wins -- a rebuilt box gets its
	# settings back -- and only a genuinely new instance is seeded from here.
	if [ -n "$CONFIG_BUCKET" ]; then
		local key="inst#${INSTANCE_ID}/serverconfig.txt"
		if aws s3 ls "s3://${CONFIG_BUCKET}/${key}" >/dev/null 2>&1; then
			aws s3 cp "s3://${CONFIG_BUCKET}/${key}" "$TML_CONFIG_FILE" >/dev/null \
				|| die "failed to download s3://${CONFIG_BUCKET}/${key}"
			ok "restored from s3://${CONFIG_BUCKET}/${key}"
		else
			if [ ! -f "$TML_CONFIG_FILE" ]; then
				cat > "$TML_CONFIG_FILE" <<-'EOF'
					# tModLoader server config, managed by tte-server-manager.
					# The source of truth is s3://<config bucket>/inst#<id>/serverconfig.txt: the web app
					# sets password= and difficulty= there and syncs it here before launches, so edit it
					# from the web app rather than on the box. Port, max players and the world are passed
					# on the command line at launch and don't belong here.
				EOF
			fi
			aws s3 cp "$TML_CONFIG_FILE" "s3://${CONFIG_BUCKET}/${key}" >/dev/null \
				|| die "failed to seed s3://${CONFIG_BUCKET}/${key}"
			ok "seeded s3://${CONFIG_BUCKET}/${key}"
		fi
	else
		warn "TTE_CONFIG_BUCKET unset -- skipping the S3 config seed. Launch passwords and world creation will fail until inst#${INSTANCE_ID}/serverconfig.txt can be written."
		[ -f "$TML_CONFIG_FILE" ] || : > "$TML_CONFIG_FILE"
	fi
	chown "$RUN_AS:$RUN_AS" "$TML_CONFIG_FILE"

	cat > /etc/tte-instance.env <<-EOF
		TTE_ROOT=$ROOT
		TTE_INSTANCE_ID=$INSTANCE_ID
		TTE_SERVER_TYPE=$SERVER_TYPE
		TTE_REST_USER=$REST_USER
		TTE_LOGS_BUCKET=$LOGS_BUCKET
		TTE_CONFIG_BUCKET=$CONFIG_BUCKET
		TTE_TML_SOURCE=s3://$TML_BUCKET/$TML_KEY
		TTE_TML_MODS=$TML_MODS
	EOF
	chmod 0644 /etc/tte-instance.env
}

# Pulls one field out of the inst# row's metricsConfig map, or prints nothing.
# Always returns 0: a missing row, a missing attribute and a box that predates
# the setting are all normal, and under `set -e` a non-zero return here would
# abort the whole provision.
read_metrics_cfg() {
	local field=$1 dtype=$2 key val

	[ -n "$INSTANCE_TABLE" ] || return 0

	key=$(printf '{"uid":{"S":"inst#%s"}}' "$INSTANCE_ID")
	val=$(aws dynamodb get-item --table-name "$INSTANCE_TABLE" --key "$key" \
		--query "Item.metricsConfig.M.${field}.${dtype}" --output text 2>/dev/null || true)

	if [ -n "$val" ] && [ "$val" != "None" ]; then
		printf '%s' "$val"
	fi
	return 0
}

# Pulls one field out of the JSON status line tte-metrics-ctl prints. That line
# is a flat object of booleans, integers and two fixed enum strings, so no value
# can contain a comma, colon or brace -- which is what lets one awk do this
# rather than a JSON parser the box may not have.
#
# Fed by here-string, and deliberately NOT a pipeline. This was
# `printf | tr | tr | awk '... {print; exit}'`, and that `exit` is a trap: awk
# closes the pipe the moment it finds the key, the upstream `tr` gets SIGPIPE on
# its next write, `set -o pipefail` promotes 141 to the pipeline's status, and
# `set -e` then kills the whole script -- exit 141, no message, no FATAL line,
# nothing to debug from. Whether it fires is a scheduling race between the
# stages, so it is intermittent and cannot be ruled out by "it worked last time"
# -- it took down a t2.medium mid-provision. A here-string has no upstream
# process to signal, so the hazard is gone rather than made less likely.
metrics_status_field() {
	awk -v k="$1" '
		{
			gsub(/[{}"]/, "")
			n = split($0, fields, ",")
			for (i = 1; i <= n; i++) {
				p = index(fields[i], ":")
				if (p > 0 && substr(fields[i], 1, p - 1) == k) {
					print substr(fields[i], p + 1)
					exit
				}
			}
		}' <<< "$METRICS_STATUS_JSON"
}

step_metrics() {
	log "metrics collector"

	local installer="$HERE/../metrics/install.sh"
	[ -f "$installer" ] || die "metrics installer not found at $installer -- stage the whole instance-scripts/ directory, not just setup/"

	# Rebuilding a box that already has an inst# row picks its saved metrics
	# settings back up, so a fleet replacement doesn't silently reset everything
	# configured from the web UI. A genuinely new instance has no row yet (this
	# step runs before `register` seeds one) and falls through to the installer's
	# own defaults.
	local cfg_enabled cfg_mode cfg_collect cfg_upload cfg_retain
	# --output text renders a DynamoDB BOOL as Python's True/False; the installer
	# and tte-metrics-ctl both want lowercase.
	cfg_enabled=$(read_metrics_cfg enabled BOOL | tr '[:upper:]' '[:lower:]')
	cfg_mode=$(read_metrics_cfg uploadMode S)
	cfg_collect=$(read_metrics_cfg collectSec N)
	cfg_upload=$(read_metrics_cfg uploadSec N)
	cfg_retain=$(read_metrics_cfg retainDays N)

	# Built as an array for `env` rather than as inline VAR=val prefixes: prefix
	# assignments are recognised when the command is parsed, so a ${x:+VAR=val}
	# that expands later lands as an argument to bash instead of as a variable.
	local -a envs=(TTE_METRICS_BUCKET="$LOGS_BUCKET")
	if [ -n "$cfg_enabled" ]; then envs+=(TTE_METRICS_ENABLED="$cfg_enabled"); fi
	if [ -n "$cfg_mode" ]; then envs+=(TTE_METRICS_UPLOAD_MODE="$cfg_mode"); fi
	if [ -n "$cfg_collect" ]; then envs+=(TTE_METRICS_COLLECT_SEC="$cfg_collect"); fi
	if [ -n "$cfg_upload" ]; then envs+=(TTE_METRICS_UPLOAD_SEC="$cfg_upload"); fi
	if [ -n "$cfg_retain" ]; then envs+=(TTE_METRICS_RETAIN_DAYS="$cfg_retain"); fi

	if [ -n "$cfg_collect" ]; then
		ok "reusing saved metrics config from inst#${INSTANCE_ID}"
	fi

	env "${envs[@]}" bash "$installer"

	# Captured for step_register to record on the inst# row. Read back from the
	# box rather than reassembled from the values above so it reflects what was
	# actually applied -- the installer owns the defaults for anything not passed
	# in, and duplicating them here would be a third place to keep in sync.
	METRICS_STATUS_JSON=$(/usr/local/bin/tte-metrics-ctl status 2>/dev/null || true)

	ok "metrics installed"
}

# TShock only: frames are TShock's own world backups (BackupManager), which
# tModLoader doesn't have.
step_timelapse() {
	log "timelapse uploader"

	local installer="$HERE/../timelapse/install.sh"
	[ -f "$installer" ] || die "timelapse installer not found at $installer -- stage the whole instance-scripts/ directory, not just setup/"

	# A rebuild keeps timelapse on if the web UI had switched it on. The capture
	# interval needs nothing here: it lives in config.json, which the config step
	# brings down from S3.
	local key enabled=""
	if [ -n "$INSTANCE_TABLE" ]; then
		key=$(printf '{"uid":{"S":"inst#%s"}}' "$INSTANCE_ID")
		enabled=$(aws dynamodb get-item --table-name "$INSTANCE_TABLE" --key "$key" \
			--query "Item.timelapseConfig.M.enabled.BOOL" --output text 2>/dev/null || true)
		# --output text renders a BOOL as True/False.
		enabled=$(tr '[:upper:]' '[:lower:]' <<< "$enabled")
		case "$enabled" in true|false) ;; *) enabled="" ;; esac
	fi

	local -a envs=(TTE_TIMELAPSE_BUCKET="$LOGS_BUCKET" TTE_TIMELAPSE_BACKUP_DIR="$ROOT/tshock/backups")
	if [ -n "$enabled" ]; then
		envs+=(TTE_TIMELAPSE_ENABLED="$enabled")
		ok "reusing saved timelapse setting from inst#${INSTANCE_ID} (enabled=$enabled)"
	fi

	env "${envs[@]}" bash "$installer"

	ok "timelapse uploader installed"
}

step_account() {
	log "tshock rest account"

	local db="$ROOT/tshock/tshock.sqlite"
	# Tested with a command substitution rather than `sqlite3 ... | grep -q 1`, for
	# the same reason as metrics_status_field: `grep -q` exits on its first match
	# and SIGPIPEs sqlite3, which `set -o pipefail` turns into a non-zero pipeline.
	# Here that inverts the answer -- the account exists, the guard reads "no", and
	# the whole 5-minute throwaway-server bootstrap runs again on every re-run.
	if [ -f "$db" ] && [ -n "$(sqlite3 "$db" \
		"SELECT 1 FROM Users WHERE Username='${REST_USER}' LIMIT 1;" 2>/dev/null)" ]; then
		ok "'$REST_USER' already exists"
		return
	fi

	# TShock has no offline user-add. The only supported path is driving the
	# server console, which means booting it once against a throwaway world and
	# writing commands to its stdin. The console session is implicitly
	# superadmin, so no /setup code is needed.
	local world="/tmp/tte-setup-world.wld"
	local console="/tmp/tte-setup-console.log"
	local ctl="/tmp/tte-setup-ctl"

	rm -f "$world" "$console" "$ctl"
	mkfifo "$ctl"
	chown "$RUN_AS:$RUN_AS" "$ctl"
	touch "$console"
	chown "$RUN_AS:$RUN_AS" "$console"

	# Holds the write end open so TShock doesn't see EOF and exit early.
	sleep 600 > "$ctl" &
	ACCOUNT_HOLDER_PID=$!

	# TShock's config.json/tshock.sqlite path is hardcoded to a "tshock" folder
	# relative to the process's CWD, not to the executable's location -- the live
	# fleet launches from $ROOT for exactly this reason (see launchWorld.ts's
	# `cd "$TSHOCK_WD" && exec .../tshock/TShock.Server`). Without cd'ing here
	# first, TShock inherits the SSH session's login-shell CWD (ubuntu's $HOME)
	# and writes its files to the wrong place entirely.
	local prev_pwd=$PWD
	cd "$ROOT"

	# A bind port nothing else uses, so this can't collide with a live server.
	sudo -u "$RUN_AS" env DOTNET_ROOT=/usr/share/dotnet HOME="/home/$RUN_AS" \
		"$ROOT/tshock/TShock.Server" \
			-world "$world" -autocreate 1 -worldname TTESetup -seed tte \
			-port 7999 -maxplayers 1 \
		< "$ctl" > "$console" 2>&1 &
	ACCOUNT_SERVER_PID=$!
	local server=$ACCOUNT_SERVER_PID

	cd "$prev_pwd"

	# World generation dominates this wait; a small world is usually <60s but
	# a cold page cache on a t-class box can push it well past that.
	log "  booting throwaway server for console access (up to 5 min)..."
	local waited=0
	until grep -qiE "type 'help'|server started|listening on port" "$console" 2>/dev/null; do
		sleep 3
		waited=$((waited + 3))
		if ! kill -0 "$server" 2>/dev/null; then
			echo "--- console transcript ---" >&2
			cat "$console" >&2
			die "TShock exited before becoming ready"
		fi
		if [ "$waited" -ge 300 ]; then
			echo "--- console transcript ---" >&2
			cat "$console" >&2
			die "TShock never reported ready after ${waited}s"
		fi
	done
	ok "console ready after ${waited}s"

	send() { printf '%s\n' "$1" > "$ctl"; sleep 2; }

	send "/group add ${REST_GROUP}"
	for perm in "${REST_PERMS[@]}"; do
		send "/group addperm ${REST_GROUP} ${perm}"
	done
	send "/user add ${REST_USER} ${REST_PASSWORD} ${REST_GROUP}"
	sleep 3
	send "/off"
	sleep 5

	# Verify against the database rather than the console output -- TShock
	# reports most of these as success even when they partially applied.
	[ -f "$db" ] || { echo "--- console transcript ---" >&2; cat "$console" >&2; die "no tshock.sqlite was created"; }

	# Same `grep -q` SIGPIPE hazard as the existence check above, and worse here:
	# a signalled sqlite3 makes this read as "no such user" and fires the die, so
	# a successful bootstrap reports itself as a failure.
	if [ -z "$(sqlite3 "$db" "SELECT 1 FROM Users WHERE Username='${REST_USER}' LIMIT 1;" 2>/dev/null)" ]; then
		echo "--- console transcript ---" >&2
		cat "$console" >&2
		die "user '${REST_USER}' was not created -- see transcript above, and README 'account bootstrap' for the manual fallback"
	fi

	local granted
	granted=$(sqlite3 "$db" "SELECT Commands FROM GroupList WHERE GroupName='${REST_GROUP}';" 2>/dev/null || true)
	for perm in "${REST_PERMS[@]}"; do
		[[ "$granted" == *"$perm"* ]] || warn "permission '$perm' missing from group '${REST_GROUP}'"
	done

	# The transcript is the only evidence if REST auth misbehaves later.
	cp "$console" "$ROOT/logs/setup-console.log"
	chown "$RUN_AS:$RUN_AS" "$ROOT/logs/setup-console.log"

	cleanup_account
	ok "'$REST_USER' created in group '$REST_GROUP' (transcript: $ROOT/logs/setup-console.log)"
}

step_config() {
	log "tshock config"

	local cfg="$ROOT/tshock/config.json"
	[ -f "$cfg" ] || die "no config.json at $cfg -- the account step should have generated it; re-run --only account"

	# REST is off by default and the lambda has no other way in. Token endpoint
	# auth is what makes /v2/token/create accept the user/password pair the
	# lambda pulls from the secret named by TSHOCK_SECRET_NAME.
	local patched
	patched=$(jq \
		--argjson port "$REST_PORT" \
		'.Settings.RestApiEnabled = true
		 | .Settings.RestApiPort = $port
		 | .Settings.EnableTokenEndpointAuthentication = true
		 | .Settings.LogRest = true' "$cfg") \
		|| die "config.json is not valid JSON"

	printf '%s\n' "$patched" > "$cfg"
	chown "$RUN_AS:$RUN_AS" "$cfg"
	ok "REST enabled on port $REST_PORT"

	# The app treats S3 as the source of truth for config -- writeConfig and
	# applyServerPasswordToConfig both read inst#<id>/config.json and throw if
	# it's absent, so seed it now rather than on first use.
	if [ -n "$CONFIG_BUCKET" ]; then
		local key="inst#${INSTANCE_ID}/config.json"
		if aws s3 ls "s3://${CONFIG_BUCKET}/${key}" >/dev/null 2>&1; then
			ok "s3://${CONFIG_BUCKET}/${key} already exists, leaving it alone"
		else
			aws s3 cp "$cfg" "s3://${CONFIG_BUCKET}/${key}" >/dev/null \
				|| die "failed to seed config to s3://${CONFIG_BUCKET}/${key}"
			ok "seeded s3://${CONFIG_BUCKET}/${key}"
		fi
	else
		warn "TTE_CONFIG_BUCKET unset -- skipping S3 config seed. Config reads/writes and launch passwords will fail until inst#${INSTANCE_ID}/config.json exists."
	fi

	cat > /etc/tte-instance.env <<-EOF
		TTE_ROOT=$ROOT
		TTE_INSTANCE_ID=$INSTANCE_ID
		TTE_REST_PORT=$REST_PORT
		TTE_REST_USER=$REST_USER
		TTE_LOGS_BUCKET=$LOGS_BUCKET
		TTE_CONFIG_BUCKET=$CONFIG_BUCKET
		TTE_TSHOCK_SOURCE=s3://$TSHOCK_BUCKET/$TSHOCK_KEY
	EOF
	chmod 0644 /etc/tte-instance.env
}

step_register() {
	log "instance table row"

	if [ -z "$INSTANCE_TABLE" ]; then
		warn "TTE_INSTANCE_TABLE unset -- skipping. File browsing and launchWorld will reject every path until inst#${INSTANCE_ID} has validRoots/worldPaths (see README)."
		return
	fi

	local key
	key=$(printf '{"uid":{"S":"inst#%s"}}' "$INSTANCE_ID")

	# serverType is written on EVERY run, not only for a new row: it is what the
	# lambdas branch launch, worldgen and config handling on, so a box reprovisioned
	# as the other flavor must not keep reporting the old one. Read the previous
	# value first -- a flavor change also invalidates the stored validRoots (they
	# point into the old layout), so those get reseeded below instead of kept.
	local previous_type
	if ! previous_type=$(aws dynamodb get-item --table-name "$INSTANCE_TABLE" --key "$key" \
			--query 'Item.serverType.S' --output text 2>&1); then
		printf '%s\n' "$previous_type" >&2
		die "could not read inst#${INSTANCE_ID} from ${INSTANCE_TABLE} -- the instance role needs dynamodb:GetItem and dynamodb:UpdateItem on that table (see README, 'Instance role')"
	fi
	# An absent attribute reads as "None"; absent means tshock, same as the lambdas.
	[ -n "$previous_type" ] && [ "$previous_type" != "None" ] || previous_type=tshock

	aws dynamodb update-item --table-name "$INSTANCE_TABLE" --key "$key" \
		--update-expression "SET serverType = :t, updatedAt = :now" \
		--expression-attribute-values "$(printf '{":t":{"S":"%s"},":now":{"S":"%s"}}' \
			"$SERVER_TYPE" "$(date -u +%Y-%m-%dT%H:%M:%S.000Z)")" >/dev/null \
		|| die "failed to write serverType to inst#${INSTANCE_ID}"

	# The lambdas cache the instance registry (serverType included) per container
	# and only re-read it when this version row changes. Without the bump a warm
	# container keeps launching this box as its old flavor until it is recycled.
	aws dynamodb update-item --table-name "$INSTANCE_TABLE" \
		--key '{"uid":{"S":"cache#instances"}}' \
		--update-expression "SET version = :v, updatedAt = :now" \
		--expression-attribute-values "$(printf '{":v":{"S":"%s-setup-%s"},":now":{"S":"%s"}}' \
			"$(date +%s%3N)" "$INSTANCE_ID" "$(date -u +%Y-%m-%dT%H:%M:%S.000Z)")" >/dev/null \
		|| die "failed to bump the instance registry cache version"

	ok "inst#${INSTANCE_ID} serverType=${SERVER_TYPE}$([ "$previous_type" != "$SERVER_TYPE" ] && echo " (was ${previous_type})")"

	# Don't clobber an entry someone has since hand-edited via the Users page's
	# path editor (editPaths.ts) -- only seed defaults for a truly new row, or one
	# whose flavor just changed (its roots point into the other layout).
	#
	# A read that FAILS is not a row that is ABSENT, and conflating the two is how
	# this guard stops guarding. It used to be `2>/dev/null || true`, so when the
	# instance role had no `dynamodb:GetItem` on this table the AccessDenied came
	# back as an empty string, the check below passed, and the script went on to
	# overwrite a row it had never managed to read. Fail loudly instead.
	local existing
	if ! existing=$(aws dynamodb get-item --table-name "$INSTANCE_TABLE" --key "$key" \
			--query 'Item.validRoots' --output text 2>&1); then
		printf '%s\n' "$existing" >&2
		die "could not read inst#${INSTANCE_ID} from ${INSTANCE_TABLE} -- the instance role needs dynamodb:GetItem and dynamodb:UpdateItem on that table (see README, 'Instance role')"
	fi
	if [ -n "$existing" ] && [ "$existing" != "None" ]; then
		if [ "$previous_type" = "$SERVER_TYPE" ]; then
			ok "inst#${INSTANCE_ID} already has validRoots, leaving it alone"
			return
		fi
		warn "server type changed ${previous_type} -> ${SERVER_TYPE}: replacing validRoots/worldPaths with the ${SERVER_TYPE} layout"
	fi

	# Build the validRoots map and worldPaths list as DynamoDB JSON from the
	# nickname=path,nickname=path config string.
	local roots_json="{"
	local first=1
	IFS=',' read -ra pairs <<< "$VALID_ROOTS"
	for pair in "${pairs[@]}"; do
		local nickname=${pair%%=*}
		local path=${pair#*=}
		[ -n "$nickname" ] && [ -n "$path" ] || die "malformed TTE_VALID_ROOTS entry: '$pair'"
		[ "$first" -eq 1 ] || roots_json+=","
		roots_json+=$(printf '"%s":{"S":"%s"}' "$nickname" "$path")
		first=0
	done
	roots_json+="}"

	local worldpaths_json="["
	first=1
	IFS=',' read -ra nicknames <<< "$WORLD_PATH_NICKNAMES"
	for nickname in "${nicknames[@]}"; do
		[[ ",$VALID_ROOTS," == *",${nickname}="* ]] || die "worldPaths nickname '$nickname' is not in TTE_VALID_ROOTS"
		[ "$first" -eq 1 ] || worldpaths_json+=","
		worldpaths_json+=$(printf '{"S":"%s"}' "$nickname")
		first=0
	done
	worldpaths_json+="]"

	# Recording what step_metrics applied is the only thing that makes a later
	# rebuild able to restore these settings -- nothing re-applies stored config at
	# boot, so step_metrics reading this row back is the entire reconciliation
	# story. It also keeps the web UI from reporting a provisioned instance as
	# never configured, which it otherwise would: the API hands back defaults when
	# the attribute is absent and flags them as unsaved.
	#
	# Same ordering rule the lambda follows (see writeMetricsConfig): this is
	# written only after the apply on the box succeeded, so the row can never claim
	# a setting the instance is not running.
	local metrics_value=""
	if [ -n "$METRICS_STATUS_JSON" ]; then
		local m_enabled m_mode m_collect m_upload m_retain
		m_enabled=$(metrics_status_field enabled)
		m_mode=$(metrics_status_field uploadMode)
		m_collect=$(metrics_status_field collectSec)
		m_upload=$(metrics_status_field uploadSec)
		m_retain=$(metrics_status_field retainDays)

		if [ -n "$m_enabled" ] && [ -n "$m_mode" ] && [ -n "$m_collect" ] \
			&& [ -n "$m_upload" ] && [ -n "$m_retain" ]; then
			metrics_value=$(printf '{"M": {"enabled":{"BOOL":%s},"uploadMode":{"S":"%s"},"collectSec":{"N":"%s"},"uploadSec":{"N":"%s"},"retainDays":{"N":"%s"},"appliedAt":{"S":"%s"},"appliedBy":{"S":"setup.sh"}}}' \
				"$m_enabled" "$m_mode" "$m_collect" "$m_upload" "$m_retain" \
				"$(date -u +%Y-%m-%dT%H:%M:%S.000Z)")
		else
			warn "could not parse tte-metrics-ctl status -- inst#${INSTANCE_ID} will have no metricsConfig, so the UI shows it as unconfigured and a rebuild won't restore these settings"
		fi
	fi

	# UpdateItem, never PutItem -- this row has two writers. Registering an instance
	# in the web UI puts `envs` (plus name/registeredAt/registeredBy) on the SAME
	# `inst#<id>` row, and PutItem replaces the entire item rather than merging into
	# it. Seeding paths with one would therefore silently DEREGISTER an instance
	# that had already been added in the UI: the row survives, `envs` does not, and
	# `InstanceRegistry` stops listing it in every environment. The lambda side
	# avoids the mirror image of this by never using PutItem either.
	local update_expr="SET validRoots = :roots, worldPaths = :paths, updatedAt = :now"
	local attr_values
	attr_values=$(printf '{":roots":{"M":%s},":paths":{"L":%s},":now":{"S":"%s"}' \
		"$roots_json" "$worldpaths_json" "$(date -u +%Y-%m-%dT%H:%M:%S.000Z)")
	if [ -n "$metrics_value" ]; then
		update_expr+=", metricsConfig = :metrics"
		attr_values+=$(printf ',":metrics":%s' "$metrics_value")
	fi
	attr_values+="}"

	aws dynamodb update-item --table-name "$INSTANCE_TABLE" --key "$key" \
		--update-expression "$update_expr" \
		--expression-attribute-values "$attr_values" \
		|| die "failed to write inst#${INSTANCE_ID} to $INSTANCE_TABLE"

	ok "inst#${INSTANCE_ID} seeded with validRoots=[${VALID_ROOTS}] worldPaths=[${WORLD_PATH_NICKNAMES}]"
}

step_summary() {
	log "summary"

	echo
	echo "  instance    $INSTANCE_ID"
	echo "  type        $SERVER_TYPE"
	echo "  root        $ROOT"
	if [ "$SERVER_TYPE" = tmodloader ]; then
		echo "  tmodloader  $([ -f "$TML_INSTALL_DIR/tModLoader.dll" ] && echo present || echo MISSING)"
		echo "  dotnet      $([ -x "$TML_INSTALL_DIR/dotnet/dotnet" ] && echo "bundled, present" || echo "bundled, MISSING")"
		echo "  mods        $(jq -c . "$TML_SAVE_DIR/Mods/enabled.json" 2>/dev/null || echo "none enabled")"
		echo "  credential  $([ -f "$TML_CREDENTIAL_FILE" ] && echo "$TML_CREDENTIAL_FILE" || echo MISSING)"
		echo "  events      $([ -f "$TML_EVENT_ENDPOINT_FILE" ] && echo "$TML_EVENT_ENDPOINT_FILE" || echo "MISSING -- auto-shutoff can't see this server idle")"
		echo "  rest        ${REST_USER}@:3891 (TteControl)"
	else
		echo "  tshock      $(ls "$ROOT/tshock/TShock.Server" >/dev/null 2>&1 && echo present || echo MISSING)"
		echo "  dotnet      $(dotnet --list-runtimes 2>/dev/null | grep -c "Microsoft.NETCore.App ${DOTNET_MAJOR}\.") runtime(s)"
		echo "  rest        ${REST_USER}@:${REST_PORT}"
		# `|| true`, not `|| echo`: is-enabled prints "disabled" AND exits 1.
		local tl_state
		tl_state=$(systemctl is-enabled tte-timelapse-upload.timer 2>/dev/null || true)
		echo "  timelapse   ${tl_state:-not installed} (switched on per instance from the Server page)"
	fi
	echo "  metrics     $(systemctl is-active tte-metrics-collect.timer 2>/dev/null || echo inactive)"
	echo "  ssm         $(systemctl is-active snap.amazon-ssm-agent.amazon-ssm-agent.service 2>/dev/null || systemctl is-active amazon-ssm-agent 2>/dev/null || echo inactive)"
	echo "  inst# row   $([ -n "$INSTANCE_TABLE" ] && echo "seeded/checked in $INSTANCE_TABLE" || echo "SKIPPED (TTE_INSTANCE_TABLE unset)")"
	echo
	echo "  Still to do BY HAND:"
	echo
	echo "    1) confirm TSHOCK_PASSWORD in the TSHOCK_SECRET_NAME secret matches what was set here"
	echo
	echo "    2) register $INSTANCE_ID in the web UI:"
	echo
	echo "         Overview page -> Instance Registry -> ADD INSTANCE"
	echo
	echo "       Paste the instance ID and tick the environments it should serve"
	echo "       (prod, stage, or both). Requires the system.instances.list.write"
	echo "       permission. Until this is done the instance is provisioned but"
	echo "       invisible -- the inst# row seeded above carries its file paths and"
	echo "       metrics config, but no environment lists it yet."
	echo
	echo "       Takes effect within a minute, on both environments, with no deploy."
	echo
}

# --- run ----------------------------------------------------------------------

step_preflight

for step in "${STEPS[@]}"; do
	if should_run "$step"; then
		"step_$step"
	fi
done

log "done"
