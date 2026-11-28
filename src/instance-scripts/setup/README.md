# Instance setup

Takes a bare Ubuntu EC2 instance to a fully provisioned TTE Terraria server:
AWS CLI, dotnet, the file layout the lambdas expect, TShock, the metrics
collector, the SSM agent, and the REST account the lambdas authenticate with.

Like `metrics/`, this is **not built or deployed by any pipeline**. It's staged
on the box by hand and run once.

## Why SSH and not SSM Run Command

The script installs the SSM agent, so it can't depend on it. It runs over SSH on
a fresh box; once it finishes, everything afterwards (including re-running this
script) can go through Run Command.

## Before you run it

Two things must be in place first, and neither can be done from inside the
instance — the script pulls TShock from S3, so it needs the role *already*
attached or it can't do anything at all.

### 1. Instance role

Needs `AmazonSSMManagedInstanceCore` plus an inline policy covering the
buckets/table. Bucket and table names below are the real, fleet-wide values
(same defaults baked into `setup.sh`); `<filestore-bucket>` is the one
exception — that's `S3_FILESTORE_NAME`, a separate bucket the script doesn't
touch, so it's left as a placeholder:

```jsonc
{
  "Version": "2012-10-17",
  "Statement": [
    { "Effect": "Allow", "Action": ["s3:GetObject"],
      "Resource": "arn:aws:s3:::ttesm-resources/*" },
    { "Effect": "Allow", "Action": ["s3:GetObject", "s3:PutObject"],
      "Resource": "arn:aws:s3:::ttesm-server-configs/*" },
    { "Effect": "Allow", "Action": ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"],
      "Resource": "arn:aws:s3:::<filestore-bucket>/*" },
    { "Effect": "Allow", "Action": ["s3:PutObject"],
      "Resource": ["arn:aws:s3:::ttesm-logs/metrics/*",
                   "arn:aws:s3:::ttesm-logs/timelapse/*",
                   "arn:aws:s3:::ttesm-logs/tshock-console/*"] },
    { "Effect": "Allow", "Action": ["s3:ListBucket"],
      "Resource": ["arn:aws:s3:::<filestore-bucket>", "arn:aws:s3:::ttesm-server-configs",
                   "arn:aws:s3:::ttesm-logs"] },
    { "Effect": "Allow", "Action": ["dynamodb:GetItem", "dynamodb:UpdateItem"],
      "Resource": "arn:aws:dynamodb:<region>:<account-id>:table/ttesm-instance-data" }
  ]
}
```

`s3:ListBucket` on the **logs** bucket is listed above for the TShock console
log sync, not for metrics. The metrics uploader signs its own SigV4 `PUT`s and
tracks what it has already sent in a local stamp file, so it never lists the
destination and needs nothing beyond `s3:PutObject` on `metrics/*`. The
timelapse uploader works the same way and needs only `s3:PutObject` on
`timelapse/*`.

> If you are looking at an older revision of this file, it claimed the metrics
> uploader required `s3:ListBucket` because it used `aws s3 sync`. That was true
> only for the brief window in which it did. Granting it anyway is harmless.

That last statement is for the `register` step (below) and is scoped to a single
table, matching the blast radius of everything else here. Deliberately **not**
included: anything under `lambda:*` — nothing in provisioning touches Lambda
configuration. Registering the instance happens in the web UI afterwards; see
"After it finishes."

```bash
aws ec2 associate-iam-instance-profile \
  --instance-id <instance-id> \
  --iam-instance-profile Name=<instance-profile-name>
```

### 2. Security group

```bash
aws ec2 modify-instance-attribute \
  --instance-id <instance-id> \
  --groups <sg-id>
```

The group needs inbound `7777` (Terraria) from anywhere, `22` from your IP for
the duration of setup, and `3891` (TShock REST) **from the `tshock-proxy` lambda's
security group only** — not from a CIDR:

```bash
aws ec2 authorize-security-group-ingress --group-id <sg-id> \
  --ip-permissions IpProtocol=tcp,FromPort=3891,ToPort=3891,UserIdGroupPairs="[{GroupId=<tshock-proxy-sg>}]"
```

> **Two things about 3891 that will bite you if you get them wrong.**
>
> It used to be open to `0.0.0.0/0`, because the lambdas dialled the instance's
> **public** IP over plain HTTP with the REST credentials in the query string.
> That is no longer the case: `tshock-proxy` sits in the VPC and is the only
> thing that talks to this port, so it stays closed to the internet.
>
> 1. **The instance must be in the same VPC as `tshock-proxy`'s ENIs.** Nothing
>    checks this. An instance in another VPC registers fine, shows healthy in the
>    UI, and fails every REST call.
> 2. **The lambdas dial the private IP**, and that is what makes the source-group
>    rule above work. Traffic sent to a *public* address from inside the VPC
>    hairpins out through the internet gateway and comes back with a public
>    source address, which will not match a `UserIdGroupPairs` rule.
>
> Port `7777` is unaffected and stays open to the world — that is how players
> connect. Setup still runs over SSH on `22`.

## The TShock artifact

Not set up yet on your side. The script expects a single zip at
`s3://<bucket>/<key>` (default key `tshock/current.zip`) that unpacks to:

```
TShock.Server          <- the executable
*.dll, *.json, ...     <- the rest of the release
ServerPlugins/         <- default plugins
```

A wrapping top-level directory is fine — the script normalises both shapes. To
your question of whether that's everything: it's everything the *installer*
needs. Two things are generated on first run rather than shipped in the zip, and
the script handles both — `config.json` and `tshock.sqlite`. Don't put those in
the artifact; if the zip carries a `tshock.sqlite`, it'll overwrite the REST
account on every upgrade.

To upgrade the fleet to a new TShock build, just overwrite `tshock/current.zip`
in place and re-run (`setup.sh --only tshock` is enough). `step_tshock` gates
on the object's **ETag**, not on the key, so it correctly notices the content
changed even though the key didn't — the marker used to be keyed on
`TTE_TSHOCK_KEY` itself, which meant a re-run silently no-op'd forever once
that key (almost always the static `current.zip` pointer) had been installed
once, upgrade or not. It's still worth uploading a version-tagged copy
alongside it (`tshock/5.2.0.zip`) before you overwrite the pointer, so a
rollback is a copy rather than a rebuild from an old artifact you may not
still have.

## Plugins — installed by hand, not by this script

`setup.sh` installs no plugins beyond whatever ships inside the TShock artifact.
The web UI's player-inventory view needs
[tshock-inventory-monitor](https://github.com/The-Terraria-Experiment/tshock-inventory-monitor),
which is installed per instance manually:

1. Build it: `dotnet build InventoryMonitor/InventoryMonitor.csproj -c Release`
2. Upload `InventoryMonitor.dll` to the **`plugins`** root (`/tshock/ServerPlugins`)
   through the Instance Files page — that root is already in `validRoots`, so no
   config change is needed.
3. Restart the server.

The REST permission it needs (`invmonitor.rest.*`) **is** in `REST_PERMS`, so a
box provisioned after that change already has it. Instances provisioned before it
do not, and their group is never revisited — grant it once through the Run TShock
Command tile:

```
/group addperm ttesm-rest invmonitor.rest.*
```

Without the permission the plugin is installed but every inventory read fails;
without the plugin the endpoint returns `502 INVENTORY_UNAVAILABLE` naming both
causes. Neither reproduces on a freshly provisioned box, which is exactly why
this is written down.

## tModLoader instances

Run with `TTE_SERVER_TYPE=tmodloader` (or answer `tmodloader` in
`remote-setup.sh`) to provision a tModLoader server instead of TShock. One flavor
per instance: the choice is written to the `inst#` row as `serverType`, and the
lambdas launch, create worlds and manage config accordingly.

**Artifacts to upload first**, to `ttesm-resources` (already readable by the
instance role; no IAM change):

| Key | What |
|---|---|
| `tmodloader/current.zip` | The GitHub release `tModLoader.zip`, as is. Upload a version-tagged copy beside it before overwriting, as with TShock. |
| `tmodloader/mods/TteControl.tmod` | Built from `tml-tte-control` (`dotnet build`, then take the `.tmod` from your tModLoader `Mods` folder). **Required**: it is the REST API the web app talks to, so without it the box can't be managed. |
| `tmodloader/mods/TteInventoryMonitor.tmod` | Built from `tml-inventory-monitor`, the same way. Installed by default: player inventories, item rules and the snapshot archive all read through it. |
| `tmodloader/mods/TteEventLogger.tmod` | Built from `tml-event-logger`, the same way. Installed by default: it pushes player events to `pushLog`, which is the only input to auto-shutoff's idle timer, the live roster and the item-rule scan. Needs `TTE_EVENT_API_KEY` (see `step_eventlogger`). |
| `tmodloader/mods/<Mod>.tmod` | Anything else listed in `TTE_TML_MODS`. |

Both are ETag-gated like the TShock zip, so upgrading is: overwrite the object,
then re-run `--only tmodloader` or `--only tmlmods`. A tModLoader upgrade
replaces the install directory wholesale and refuses to run while a server is up.

**Layout** (fixed, mirrored from `TML_LAYOUT` in
`src/lambda/_shared/shared/utils/tshock/TModLoaderLayout.ts`, which the lambdas
launch from):

```
$ROOT/tmodloader/                 the release, plus its bundled .NET in dotnet/
$ROOT/tml-save/                   -tmlsavedirectory
  serverconfig.txt                synced from s3://<config bucket>/inst#<id>/serverconfig.txt
  Worlds/  Mods/  ModConfigs/
/etc/tte/tte-control-credential.json   TteControl's REST credential, 0640 root:ubuntu
/etc/tte/tte-event-logger-endpoint.json   TteEventLogger's pushLog URL + API key, 0640 root:ubuntu
```

What's different from TShock, and why:

- **No `dotnet`, `account` or `config` steps.** tModLoader pins and bundles its
  own .NET runtime (`step_tmodloader` installs it up front so a failed download
  shows up here, not as a server that silently never starts). There is no TShock
  user table, so instead of creating a REST account, `step_credential` writes the
  credential file TteControl reads (`TTE_REST_USER`/`TTE_REST_PASSWORD`, the same
  pair as the secret named by `TSHOCK_SECRET_NAME`). Re-run `--only credential` after rotating it.
- **The credential is never in `ModConfigs/`.** That folder is browsable from the
  Instance Files page, and anything browsable can be downloaded and so copied
  into the S3 filestore. The credential file sits outside every `validRoots` path.
- **Neither is the event logger's API key.** `step_eventlogger` writes
  `{ endpointUrl, apiKey }` to `/etc/tte/tte-event-logger-endpoint.json`, and the
  launch names it in `TTE_EVENT_LOGGER_ENDPOINT_FILE`; the mod prefers it over its
  ModConfig. The key is `TTE_EVENT_API_KEY`, the **prod** API Gateway key (the
  TShock fleet pushes to prod too), and the URL defaults to the prod stage
  (`TTE_EVENT_API_BASE`). Without the key the step only warns, so `--only` runs
  of other steps don't need it, and a re-run without it keeps an existing file.
  But a box with no file pushes nothing, and **auto-shutoff never sees it idle**.
  The mod reads the file once at load, so a new key takes effect at the next
  launch.
- **`serverconfig.txt` lives in the save directory, not the install directory**,
  because every tModLoader release ships a sample `serverconfig.txt` and an
  upgrade would overwrite ours. S3 is its source of truth, as `config.json` is for
  TShock: a rebuilt box gets its settings back from there.
- **World creation always writes to `tml-save/Worlds/`** (tModLoader ignores the
  requested path), so the `worlds` root has to point there. Each world is a
  `.wld` plus a `.twld` that holds all modded content, so keep them together.
- **`register` writes `serverType` on every run** and bumps the registry cache
  version so warm lambdas notice. If the type changed since the last run, it also
  replaces `validRoots`/`worldPaths` with the new flavor's layout.
- **Size the instance up.** tModLoader with content mods commonly needs 2–4 GB of
  RAM or more; the smallest instance types that run TShock comfortably may not.

## Run it

### The lazy way

```bash
./setup/remote-setup.sh
```

Runs on **your own machine**, not the instance. Prompts for the instance IP
plus SSH user/key and the REST password (each with a default shown in
brackets — hit enter to accept it), then does the `scp` + `ssh` + `sudo
setup.sh` for you and drops you into a shell on the box once it's done.

SSH user/key and the REST password are remembered in
`~/.tte-setup-remote.env` (mode 600) so a repeat run against a *different* new
instance only really costs you typing the IP. The instance IP itself is
deliberately never remembered — silently defaulting it would risk re-running
setup against the wrong live box. Bucket/port/account settings stay hidden
behind a single "customize advanced settings? (y/N)" prompt, since those
already default correctly (below) and asking about all twelve every time
would defeat the point.

### The manual way

What `remote-setup.sh` does under the hood, if you'd rather drive it yourself
(or SSH agent/key setup makes the wrapper awkward for your setup):

```bash
scp -r src/instance-scripts/ ubuntu@<ip>:/tmp/tte/
ssh ubuntu@<ip>

sudo TTE_REST_PASSWORD='<matches TSHOCK_SECRET_NAME secret>' /tmp/tte/setup/setup.sh
```

The bucket/port/table variables below default to the real fleet-wide values
(confirmed against the live account, not guessed), so in practice the only
thing you need to pass is `TTE_REST_PASSWORD`. Override the rest only if this
instance is genuinely different (e.g. pointing at a test bucket).

Copy the whole `instance-scripts/` directory, not just `setup/` — the metrics
step invokes `../metrics/install.sh`, and the `timelapse` step (TShock only)
invokes `../timelapse/install.sh`, which needs `../lib/`.

The `timelapse` step installs the world timelapse uploader switched **off**;
it's turned on per server from the Server page. On a rebuild it reads
`timelapseConfig.enabled` from the `inst#<id>` row and keeps it on if it was.
An instance provisioned before this step existed can get it with
`--only timelapse`.

If the instance's `inst#<id>` row already carries a `metricsConfig` (i.e. you're
rebuilding a box whose collector was configured from the web UI), the `metrics`
step reads it back and applies it, so a fleet replacement doesn't silently reset
everyone's settings to defaults. A genuinely new instance has no row yet — this
step runs before `register` seeds one — and gets the installer's defaults.

`TTE_REST_PASSWORD` **must** match `TSHOCK_PASSWORD` in the
secret named by `TSHOCK_SECRET_NAME`. The script has no way to check this; if
they disagree, every REST call fails at token creation and the server reads as
permanently offline in the UI.

| Variable | Default | |
| --- | --- | --- |
| `TTE_ROOT` | `/home/ubuntu/terraria` | must equal the lambdas' `TSHOCK_WD` and `BASE_ROOT` |
| `TTE_USER` | `ubuntu` | |
| `TTE_SERVER_TYPE` | `tshock` | `tshock` or `tmodloader` — see "tModLoader instances". Picks the step list, layout and `validRoots` default, and is written to the `inst#` row |
| `TTE_TML_BUCKET` | `ttesm-resources` | tModLoader only |
| `TTE_TML_KEY` | `tmodloader/current.zip` | tModLoader only — the GitHub release `tModLoader.zip` |
| `TTE_TML_MODS_PREFIX` | `tmodloader/mods` | tModLoader only — each mod is `<prefix>/<ModName>.tmod` |
| `TTE_TML_MODS` | `TteControl,TteInventoryMonitor,TteEventLogger` | tModLoader only — csv of internal mod names to install and enable; must include `TteControl` |
| `TTE_EVENT_API_KEY` | — | tModLoader only — the pushLog API Gateway key (the `prod` key). Warned about, not required, but without it the box pushes no events |
| `TTE_EVENT_API_BASE` | `https://y9q6bctuci.execute-api.us-east-2.amazonaws.com/prod` | tModLoader only — the API stage the event logger pushes to; the instance ID and route are appended |
| `TTE_TSHOCK_BUCKET` | `ttesm-resources` | |
| `TTE_TSHOCK_KEY` | `tshock/current.zip` | |
| `TTE_LOGS_BUCKET` | `ttesm-logs` | |
| `TTE_CONFIG_BUCKET` | `ttesm-server-configs` | |
| `TTE_INSTANCE_TABLE` | `ttesm-instance-data` | skipped with a warning if set empty (see "Registering the instance") |
| `TTE_VALID_ROOTS` | `main=/tshock,worlds=/worlds,plugins=/tshock/ServerPlugins` (tModLoader: `main=/tml-save,worlds=/tml-save/Worlds,mods=/tml-save/Mods,modconfigs=/tml-save/ModConfigs`) | nickname=path pairs, comma-separated; matches the shape used across the existing fleet |
| `TTE_WORLD_PATH_NICKNAMES` | `worlds` | comma-separated, must be a subset of the nicknames in `TTE_VALID_ROOTS` |
| `TTE_REST_PORT` | `3891` | must equal `TSHOCK_API_PORT` |
| `TTE_REST_USER` | `ttesm_lambda_user` | must equal `TSHOCK_USER` in the secret |
| `TTE_REST_PASSWORD` | — | required |
| `TTE_DOTNET_MAJOR` | `9` | |

Idempotent — re-run to upgrade. Individual steps:

```bash
sudo ... setup.sh --only tshock      # just pull a new TShock build
sudo ... setup.sh --skip account     # everything but the account bootstrap
```

## Account bootstrap — the part most likely to need a second look

This is the step I'd expect to fail first, and the reason is worth knowing.

TShock has no offline "add user" command. Accounts are created either in-game or
from the server console, and the app's normal launch path deliberately runs
TShock with `< /dev/null` (see `launchWorld.ts`) so it has no console at all.

So the script boots TShock once against a throwaway world in `/tmp`, with a
fifo wired to stdin, and writes console commands into it:

```
/group add ttesm-rest
/group addperm ttesm-rest <each permission>
/user add ttesm_lambda_user <password> ttesm-rest
/off
```

The console session is implicitly superadmin, so no `/setup` code is involved.
Afterwards it verifies **against `tshock.sqlite`, not the console output** —
TShock reports several of these as successful even when they partially applied.
On failure it dumps the full transcript. A successful run also saves it to
`$ROOT/logs/setup-console.log`.

The permission list lives in `REST_PERMS` at the top of `setup.sh` and mirrors
the docstring on `_shared/shared/utils/tshock/TShockAPI.ts`. **If you add a REST call
there that needs a new permission, add it in both places** — existing instances
won't pick it up, and the symptom is a 403 on one specific feature.

If the console commands don't take (TShock version differences in command syntax
are the likely cause), the fallback is seeding SQLite directly — the users table
stores a BCrypt hash, so inspect the live schema before writing to it:

```bash
sqlite3 /home/ubuntu/terraria/tshock/tshock.sqlite ".schema Users" ".schema GroupList"
```

I'd try fixing the console syntax first; hand-writing BCrypt hashes into a
schema TShock owns is the more fragile of the two.

## Registering the instance

Two things make a provisioned box actually usable in the app. They get very
different treatment here, on purpose.

**The DynamoDB row is automated** (the `register` step). It writes
`inst#<id>` with `validRoots`/`worldPaths` from `TTE_VALID_ROOTS` /
`TTE_WORLD_PATH_NICKNAMES` — checked against the live table's existing entries
rather than guessed, so the default matches what the rest of the fleet already
uses. It's guarded: if the row already has `validRoots` (e.g. you later
customized paths through the Users page's path editor), the step leaves it
alone rather than overwriting your changes on a re-run.

**Registering the instance is done in the web UI**, on the Overview page under
*Instance Registry* → ADD INSTANCE. Paste the instance ID, tick the
environments it should serve (prod, stage, or both), and save. It needs the
`system.instances.list.write` permission, and takes effect on both
environments within a minute.

Seeding the row and registering it are two separate things, on purpose. The
`inst#<id>` row this script writes carries the instance's *configuration* —
file paths, world paths, metrics settings. The `envs` array the UI writes onto
that same row is its *registration*: which sites list it. A box that has been
provisioned but not yet registered is a normal, expected state — it keeps
everything `setup.sh` gave it and simply isn't shown anywhere yet. Registering
uses `UpdateItem`, so it can never clobber what this script wrote.

> This used to be a hand-edited `EC2_INSTANCE_IDS` Lambda environment variable
> (plus a matching `AUTO_SHUTOFF_SERVER_IDS_PROD`/`_STAGE` pair on
> auto-shutoff, and a third dead copy on logs-manager). That was genuinely
> unpleasant: `update-function-configuration` replaces the entire variable map
> rather than merging, so each edit meant fetching the whole map, hand-editing
> one key, and writing it back without dropping anything; and editing
> `$LATEST` didn't make it live, since a version is only published and an
> alias repointed on a push to `stage`/`main`. It also could never be
> automated from the box, which would have needed
> `lambda:UpdateFunctionConfiguration` on the instance role — a far larger
> blast radius than the scoped S3/Dynamo access above, on a box that already
> has a REST port open to the internet by design. Moving the list into
> DynamoDB removes all of that: the instance role never gained a permission,
> and nothing needs a deploy.

Finally: **confirm the stored REST password matches** what you passed as
`TTE_REST_PASSWORD` — the script can't check this itself, and a mismatch
surfaces as every REST call failing at token creation.

## Library updates must not restart the game server

Ubuntu's unattended upgrades run `needrestart` after each install, and needrestart
restarts every service still using a replaced library. The game server uses libssl,
so a routine OpenSSL update used to SIGTERM it mid-session, and systemd brought it
straight back. Players saw "Lost Connection" and nothing looked down. The daily
upgrade timer catches up on missed runs at boot, and these boxes are off most of the
day, so it hit within the first hour of most sessions.

The `norestart` step writes `/etc/needrestart/conf.d/tte-game-server.conf`, which
exempts the launch units (`tshock-*`, `tml-*`) from those restarts. Upgrades still
install. The server picks up the new library on its next launch. To add it to a box
provisioned before this step existed, without a full re-setup, write the same file
(this works over SSM Run Command too). `--only norestart` works as well, but
preflight still demands `TTE_REST_PASSWORD` and the rest of the environment:

```bash
sudo install -d /etc/needrestart/conf.d
printf '%s\n' '# Managed by tte setup.sh (step_norestart).' \
  '$nrconf{override_rc}{qr(^(?:tshock|tml)-\d+-\d+(?:\.service)?$)} = 0;' \
  | sudo tee /etc/needrestart/conf.d/tte-game-server.conf >/dev/null
```

No restart of anything is needed. needrestart reads the file on its next run.

Check it with `journalctl -u apt-daily-upgrade` after the next upgrade run. A
pending game-server restart is now listed as skipped instead of performed.

## Then snapshot an AMI

Once one instance is verified working, image it. New instances become "launch
from AMI, attach role and SG" with no script run at all, and this script stays
the reproducible record of what's in that image.

Exclude the instance-specific bits before imaging, or fix them on first boot —
`/etc/tte-instance.env` records the instance ID it was built for, the S3 config
seed is keyed `inst#<id>`, and the `register` step's Dynamo row is keyed the
same way. Re-running `--only config,register` on the new instance corrects all
three (`register`'s guard only skips if the *new* instance's row already has
`validRoots` — a fresh instance ID means a fresh row, so it won't no-op here).

## Verify

```bash
tte-metrics-ctl status
sudo tte-metrics-ctl upload --selftest   # proves SigV4 signing + S3 IAM
systemctl list-timers 'tte-metrics-*'
tte-timelapse-ctl status                 # TShock only; "enabled":false until switched on
sqlite3 /home/ubuntu/terraria/tshock/tshock.sqlite "SELECT Username, Usergroup FROM Users;"
jq '.Settings | {RestApiEnabled, RestApiPort, EnableTokenEndpointAuthentication}' \
  /home/ubuntu/terraria/tshock/config.json
aws ssm describe-instance-information --query "InstanceInformationList[?InstanceId=='<id>']"
```

End to end, with a world running:

```bash
curl "http://localhost:3891/v2/token/create?username=ttesm_lambda_user&password=<pass>"
```

A token in the response means the lambdas will authenticate. That's the single
most useful check — it exercises the account, the group, the config patch, and
the port together.
