# shellcheck shell=bash
#
# Signed S3 PUTs from a shell script, without the AWS CLI. Sourced, not run:
# installed to /usr/local/lib/tte/tte-s3-put.sh by any installer that needs it.
#
# The signing here is the same SigV4 implementation as metrics/tte-metrics-upload.sh,
# which is verified against AWS's published test vectors and has run on the fleet
# since it shipped. That uploader still carries its own copy; moving it onto this
# file is a follow-up, kept out of the change that introduced this library so a
# working uploader wasn't rewritten alongside a new one. Why not the AWS CLI: it
# is Python, ~1s of CPU and ~100MB RSS per invocation, and some of the fleet is
# single-core. See metrics/README.md, "Cost of an upload".
#
# Contract for the caller:
#   - define die() before sourcing; every failure here ends in it
#   - set S3_BUCKET, and optionally S3_REGION and S3_CACHE_DIR (where the
#     instance id and region are cached between runs; must be writable)
#   - call s3_init once, then s3_put_file per object
#
# Bash rather than POSIX sh: the callers are bash, and the canonical URI needs a
# substitution that sh can only do with a fork.

S3_BUCKET=${S3_BUCKET:-}
S3_REGION=${S3_REGION:-}
S3_CACHE_DIR=${S3_CACHE_DIR:-}
S3_IID=""

_S3_IMDS=http://169.254.169.254
_S3_IMDS_TOKEN=""
_S3_RESP=""

_s3_imds_get() {
	curl -sf -m 2 -H "X-aws-ec2-metadata-token: $_S3_IMDS_TOKEN" "$_S3_IMDS/latest/meta-data/$1"
}

_s3_read_cached() {
	_cached=""
	if [ -n "$S3_CACHE_DIR" ] && [ -s "$S3_CACHE_DIR/$1" ]; then
		read -r _cached < "$S3_CACHE_DIR/$1"
	fi
}

_s3_write_cached() {
	if [ -n "$S3_CACHE_DIR" ]; then
		printf '%s\n' "$2" > "$S3_CACHE_DIR/$1"
	fi
}

# openssl's dgst output shape has moved between versions; -r pins it. Every
# result is asserted to be 64 hex chars, because a misparsed digest is a
# silently invalid signature -- a 403 later rather than an error here.
_s3_assert_hex() {
	case "$1" in
		''|*[!0-9a-f]*) die "openssl produced unexpected output '$1'; refusing to sign" ;;
	esac
	[ ${#1} -eq 64 ] || die "expected a 64-char digest, got ${#1} chars; refusing to sign"
}

# These run in $(...) subshells, so their die() only ends the subshell. Every
# call site appends its own `|| die`.
s3_sha256_file() {
	local o
	o=$(openssl dgst -sha256 -r "$1") || die "openssl failed hashing $1"
	o=${o%% *}
	_s3_assert_hex "$o"
	printf '%s' "$o"
}

_s3_sha256_str() {
	local o
	o=$(printf '%s' "$1" | openssl dgst -sha256 -r) || die "openssl failed hashing a string"
	o=${o%% *}
	_s3_assert_hex "$o"
	printf '%s' "$o"
}

# The derivation chain stays hex end to end; only the first link takes an ASCII
# key ("AWS4" + secret), hence key: vs hexkey:.
_s3_hmac_hex() {
	local o
	o=$(printf '%s' "$2" | openssl dgst -sha256 -mac HMAC -macopt "hexkey:$1" -r) || die "openssl HMAC failed"
	o=${o%% *}
	_s3_assert_hex "$o"
	printf '%s' "$o"
}

_s3_hmac_str() {
	local o
	o=$(printf '%s' "$2" | openssl dgst -sha256 -mac HMAC -macopt "key:$1" -r) || die "openssl HMAC failed"
	o=${o%% *}
	_s3_assert_hex "$o"
	printf '%s' "$o"
}

_s3_fetch_credentials() {
	local role creds parsed rest
	role=$(_s3_imds_get "iam/security-credentials/") || role=""
	[ -n "$role" ] || die "no IAM role attached to this instance"

	creds=$(_s3_imds_get "iam/security-credentials/$role") || creds=""
	[ -n "$creds" ] || die "could not read credentials for role '$role' from IMDS"

	parsed=$(printf '%s' "$creds" | awk -F'"' '
		/"AccessKeyId"/     { k = $4 }
		/"SecretAccessKey"/ { s = $4 }
		/"Token"/           { t = $4 }
		END { printf "%s %s %s", k, s, t }')

	_S3_KEY_ID=${parsed%% *}
	rest=${parsed#* }
	_S3_SECRET=${rest%% *}
	_S3_TOKEN=${rest#* }

	[ -n "$_S3_KEY_ID" ] || die "IMDS credentials had no AccessKeyId"
	[ -n "$_S3_SECRET" ] || die "IMDS credentials had no SecretAccessKey"
	# Instance-role credentials are always temporary, so the session token must be
	# sent and signed. Omitting it reads exactly like a missing IAM permission.
	[ -n "$_S3_TOKEN" ] || die "IMDS credentials had no session Token"
}

# Resolves instance id, region and credentials. Instance id and region are
# immutable for the life of the box, so they are cached; the role name is not,
# since an instance profile can be swapped.
s3_init() {
	[ -n "$S3_BUCKET" ] || die "S3_BUCKET is not set"

	_S3_IMDS_TOKEN=$(curl -sf -m 2 -X PUT "$_S3_IMDS/latest/api/token" \
		-H "X-aws-ec2-metadata-token-ttl-seconds: 300") || die "could not reach IMDS -- is this an EC2 instance?"

	_s3_read_cached .instance-id
	S3_IID=$_cached
	if [ -z "$S3_IID" ]; then
		S3_IID=$(_s3_imds_get instance-id) || S3_IID=""
		[ -n "$S3_IID" ] || die "could not resolve instance id from IMDS"
		_s3_write_cached .instance-id "$S3_IID"
	fi

	if [ -z "$S3_REGION" ]; then
		_s3_read_cached .region
		S3_REGION=$_cached
	fi
	if [ -z "$S3_REGION" ]; then
		S3_REGION=$(_s3_imds_get placement/region) || S3_REGION=""
		[ -n "$S3_REGION" ] || die "could not resolve region from IMDS"
		_s3_write_cached .region "$S3_REGION"
	fi

	_s3_fetch_credentials

	_S3_RESP=$(mktemp)
}

# Derived once per date; re-derived if a run straddles UTC midnight.
_S3_SIGNING_KEY=""
_S3_SIGNING_DATE=""

_s3_signing_key_for() {
	local k
	if [ "$1" != "$_S3_SIGNING_DATE" ]; then
		k=$(_s3_hmac_str "AWS4$_S3_SECRET" "$1") || die "could not derive kDate"
		k=$(_s3_hmac_hex "$k" "$S3_REGION")     || die "could not derive kRegion"
		k=$(_s3_hmac_hex "$k" "s3")             || die "could not derive kService"
		_S3_SIGNING_KEY=$(_s3_hmac_hex "$k" "aws4_request") || die "could not derive kSigning"
		_S3_SIGNING_DATE=$1
	fi
}

# Keys may only hold [A-Za-z0-9/._%-]: callers percent-encode anything else
# themselves (see timelapse's encode_segment). The one character that then needs
# encoding again for the request line is "%" itself, which S3's canonical URI
# expects as %25 -- the key "My%20World" is requested as /My%2520World.
_s3_uri_for_key() {
	case "$1" in
		*[!A-Za-z0-9/._%-]*) die "key '$1' holds a character this signer does not encode" ;;
	esac
	printf '/%s' "${1//%/%25}"
}

# PUTs file $1 to key $2 with content type $3. $4 is the file's sha256 if the
# caller already has it (it is the payload hash, so passing it saves a re-read
# of what may be a large file). Returns non-zero on any non-2xx so the caller
# can decide what a failure means; S3's error body goes to stderr.
s3_put_file() {
	local src=$1 key=$2 ctype=$3 payload_hash=${4:-}
	local uri amzdate datestamp host scope canonical cr_hash to_sign sig code
	local signed_headers="content-type;host;x-amz-content-sha256;x-amz-date;x-amz-security-token"

	uri=$(_s3_uri_for_key "$key") || die "could not build the request URI for $key"

	if [ -z "$payload_hash" ]; then
		payload_hash=$(s3_sha256_file "$src") || die "could not hash $src"
	fi

	# Re-read per object: a signature is only valid within 15 minutes of
	# x-amz-date, and a backlog of large objects can take longer than that.
	read -r amzdate datestamp < <(date -u '+%Y%m%dT%H%M%SZ %Y%m%d')

	_s3_signing_key_for "$datestamp"

	host="$S3_BUCKET.s3.$S3_REGION.amazonaws.com"
	scope="$datestamp/$S3_REGION/s3/aws4_request"

	# Line 3 is the empty query string and line 8 the blank line that ends the
	# canonical headers. Header names are lowercase and sorted.
	canonical="PUT
$uri

content-type:$ctype
host:$host
x-amz-content-sha256:$payload_hash
x-amz-date:$amzdate
x-amz-security-token:$_S3_TOKEN

$signed_headers
$payload_hash"

	cr_hash=$(_s3_sha256_str "$canonical") || die "could not hash the canonical request"

	to_sign="AWS4-HMAC-SHA256
$amzdate
$scope
$cr_hash"

	sig=$(_s3_hmac_hex "$_S3_SIGNING_KEY" "$to_sign") || die "could not compute the request signature"

	# --upload-file streams the body; --data-binary @file would read the whole
	# object into memory first, which matters for world files. "Expect:" drops
	# curl's 100-continue round trip.
	code=$(curl -sS --upload-file "$src" "https://$host$uri" \
		-H "Content-Type: $ctype" \
		-H "x-amz-content-sha256: $payload_hash" \
		-H "x-amz-date: $amzdate" \
		-H "x-amz-security-token: $_S3_TOKEN" \
		-H "Authorization: AWS4-HMAC-SHA256 Credential=$_S3_KEY_ID/$scope, SignedHeaders=$signed_headers, Signature=$sig" \
		-H "Expect:" \
		--retry 2 --retry-delay 2 -m 300 \
		-w '%{http_code}' -o "$_S3_RESP") || code="000"

	case "$code" in
		200|201) return 0 ;;
	esac

	echo "S3 PUT failed for $key (HTTP $code)" >&2
	if [ -s "$_S3_RESP" ]; then
		# The error code in the body (SignatureDoesNotMatch / AccessDenied /
		# RequestTimeTooSkewed) is the difference between a signing bug, an IAM gap
		# and a clock problem.
		head -c 512 "$_S3_RESP" >&2
		echo >&2
	fi
	return 1
}

s3_cleanup() {
	if [ -n "$_S3_RESP" ]; then rm -f "$_S3_RESP"; fi
}
