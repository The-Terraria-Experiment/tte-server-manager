# World timelapse uploader

Ships a TShock server's world backups to S3 so someone can render a timelapse
from them. Switched on per server from the World Timelapse tile on the Server
page. Like the rest of `instance-scripts/`, nothing builds or deploys this; it is
installed by `setup.sh`'s `timelapse` step.

## How it fits together

1. **TShock takes the frames.** Its BackupManager saves the world to a new file
   every `BackupInterval` minutes, and deletes each one after `BackupKeepFor`
   minutes:

       <tshock>/backups/<World>.wld.<yyyy-MM-ddTHH.mm.ssZ>.bak

   Switching timelapse on from the site sets `BackupInterval` to the chosen
   interval (2–60 min) and `BackupKeepFor` to 240 in config.json, then reloads
   TShock's config. Switching off puts back what those two settings held before.
2. **`tte-timelapse-upload`** runs every 2 minutes and uploads each new backup to

       s3://ttesm-logs/timelapse/<instance-id>/<encoded world>/<timestamp>.wld

3. **S3 deletes frames 7 days after upload** (a lifecycle rule on `timelapse/`,
   set by hand). The site turns the frames into signed links and a curl config
   file for whoever renders them.

## What the uploader does and doesn't do

- **Skips duplicates.** The backup timer keeps running when nobody is online,
  and the world doesn't change then. A frame whose sha256 matches the previous
  upload for that world is recorded and not sent.
- **Waits 60 seconds** after a file was last written before sending it, since
  TShock saves from a background thread (15 seconds on shutdown).
- **Skips backups from before it was switched on.** `tte-timelapse-ctl` writes a
  `since` timestamp on every off→on switch. Older `.bak` files are TShock's
  ordinary crash backups, not frames.
- **Keeps order per world.** State is one timestamp per world
  (`/var/lib/tte-timelapse/worlds/<encoded>/last`). A failed upload stops that
  world for the run, so a later frame can't be recorded as sent while an earlier
  one is missing.
- **Never deletes anything locally.** TShock's `BackupKeepFor` does that. The
  uploader has to keep up within it; at 240 minutes and a run every 2 that's
  generous, unless the box can't reach S3 for hours.
- **Flushes on shutdown** through `tte-timelapse-flush.service` (`ExecStop`,
  90s cap). Whatever doesn't make it goes up on the next boot.

The world name is percent-encoded against `[A-Za-z0-9._-]`, byte for byte with
uppercase hex. That must match `encodePlayerSegment` in
`_shared/shared/utils/tshock/InventoryArchive.ts`, which the lambdas use to find a
world's frames.

Uploads are SigV4-signed `curl` PUTs through `../lib/tte-s3-put.sh`, the same
signing as the metrics uploader, for the same reason: the AWS CLI costs ~1s of
CPU per run on single-core boxes.

## Install

Needs `s3:PutObject` on `arn:aws:s3:::<logs-bucket>/timelapse/*` for the
instance role. Nothing else.

```bash
sudo TTE_TIMELAPSE_BUCKET=ttesm-logs ./install.sh   # from a staged instance-scripts/timelapse/
```

or `setup.sh --only timelapse`. Installs switched off.

## Commands

```bash
tte-timelapse-ctl status                 # JSON: installed, enabled, pendingFrames, lastFrameAt, ...
sudo tte-timelapse-ctl apply --enabled=true
sudo tte-timelapse-ctl upload            # run the uploader now, through systemd
tte-timelapse-upload --pending           # frames waiting, no upload
journalctl -u tte-timelapse-upload.service -n 50
```

`apply` only switches the uploader. It doesn't touch config.json, so turning it
on by hand doesn't change how often TShock saves. Use the site for that.
