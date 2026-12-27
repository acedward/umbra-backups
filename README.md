# umbra-backups

Back up UmbraDB databases with `umbradb backup`, compress each backup with zstd, and upload it with its
checksum to a Google Cloud Storage bucket.

- One run handles every network listed in the settings file; a network that fails does not stop the others.
- The object's name carries the network, the height, the UmbraDB version and the build's commit.
- The run takes the lowest CPU and disk priority, so an API and a sync on the same machine keep working.
- Optionally keeps only the newest backups of each network in the bucket (`KEEP_REMOTE`).
- Optionally writes a download page with signed links to the newest backup of each network (`publish-page.sh`).
- No secret is stored in the settings file or in the script.

## Example

```bash
cp backup.conf.example backup.conf     # then fill it in
./backup-to-gcs.sh                     # every network of NETWORKS
./backup-to-gcs.sh preprod             # one network
./backup-to-gcs.sh --no-upload preview # back up and compress only; the file stays in WORK_DIR
```

A run prints one line per step:

```
2026-12-08T21:33:26Z mainnet: backup starts (206 GB free)
2026-12-08T21:34:53Z mainnet: height 3800091, umbradb 0.10.0 (96998ed9), plain 22219861333 bytes
2026-12-08T21:35:04Z mainnet: compressed to 3666537638 bytes, sha256 63bfcc10…
2026-12-08T21:52:35Z mainnet: uploaded gs://my-bucket/mainnet/mainnet-3800091-v0.10.0-96998ed9.backup.zst (3666537638 bytes, size checked)
```

Exit status: `0` all done, `1` at least one network or the download page failed, `2` wrong usage or settings.

## What a run does

For each network:

1. Runs `umbradb backup --out <WORK_DIR>/<network>.backup --config <its configuration>`, with
   `UMBRADB_NETWORK=<network>` in its environment. The server may keep running; the backup is one snapshot at a
   committed height.
2. Reads the height and the UmbraDB version from the backup's first line (its manifest).
3. Checks that the backup is complete (see [Complete backups only](#complete-backups-only)). If it is not, the
   network fails here: nothing is uploaded, and the bucket keeps what it has.
4. Skips the rest if an object of that name is already in the bucket.
5. Compresses with zstd and removes the plain file.
6. Writes `<name>.sha256`.
7. Uploads both files, checks the uploaded size and the uploaded `.sha256`, and removes the local copies.
8. With `PAGE_DIR` set, writes the download page, which now links the new backup.
9. With `KEEP_REMOTE=N`, deletes the network's backups in the bucket other than the N newest, with their
   `.sha256` files. Only after steps 7 and 8 succeeded, and never this run's backup. With a page, the backup that
   was just replaced stays too (see [Links during a run](#links-during-a-run)).

Before the first network, the run lists the bucket once. A sign-in or permission problem ends it there, with
status `2`, before any backup is made.

A run in which no backup reached the bucket still writes the page once at its end, to renew the links.

## Complete backups only

A module that is added to a running database records data from that block on, and one that is taken out stops.
Whoever restores such a backup cannot fill in the missing blocks without a new sync from block 0. So a backup is
uploaded only when its manifest records, from block 0 to its height and with no gap, the core and every module of
the build (`UMBRADB_BUILD`) that stores data. A run that refuses one names each module and its missing blocks:

```
check-complete: not complete at height 675021:
check-complete:   core-contract-tx-states: not recorded
```

- `NOT_REQUIRED_MODULES` lists the modules that may be absent. The default is `confidential-holdings`, which stores
  the server's own viewing sessions, not chain data.
- After an update of UmbraDB that adds a module with data, the check fails until the database has been synced with it
  from block 0, or the module is listed there.
- `REQUIRE_COMPLETE=0` turns the check off.

## Object names

```
gs://<BUCKET>/[<PREFIX>/]<network>/<network>-<height>-v<version>-<commit>.backup.zst
gs://<BUCKET>/[<PREFIX>/]<network>/<network>-<height>-v<version>-<commit>.backup.zst.sha256
```

- `<version>` is the one the backup's manifest records.
- `<commit>` is the git commit of the build folder, or `UMBRADB_COMMIT`; it is left out when neither is known.
- The object's metadata holds `network`, `height`, `umbradb-version`, `umbradb-commit` and `sha256`.

## Requirements

- `bash` (3.2 or later), `node`, `zstd`, `sha256sum` or `shasum`.
- A built UmbraDB (`dist/cli/main.js`) and the PostgreSQL 18 `pg_dump`.
- `gcloud`, unless every run uses `--no-upload`.
- Free space in `WORK_DIR` for the plain backup, 6 to 8 times the compressed size.

## Settings

`backup.conf` is a shell file read by both scripts. `backup.conf.example` lists every setting.

| Setting | Meaning |
|---|---|
| `BUCKET`, `PREFIX` | The bucket, and an optional folder inside it. |
| `GCS_IMPERSONATE`, `GCS_KEY_FILE` | How `gcloud` signs in; see below. |
| `KEEP_REMOTE` | How many backups of each network stay in the bucket (0, the default, keeps all). |
| `KEEP_REPLACED` | With a download page, keep the backup that was just replaced until the network's next upload (1, on). |
| `GCLOUD` | The `gcloud` command, when it is not on `PATH`. |
| `UMBRADB_BUILD`, `UMBRADB_COMMIT` | The build folder, and its commit when the folder is not a git checkout. |
| `UMBRADB_PG_DUMP` | The PostgreSQL 18 `pg_dump`, when it is not the first on `PATH`. |
| `PGPASSWORD_FILE` | A file holding the database password, for configurations that read `PGPASSWORD`. |
| `WORK_DIR`, `MIN_FREE_GB` | Where files are written, and the free space a network needs to start. |
| `REQUIRE_COMPLETE`, `NOT_REQUIRED_MODULES` | The check for complete data (1, on), and the modules that may be absent (`confidential-holdings`). |
| `ZSTD_LEVEL`, `ZSTD_THREADS` | Compression level (3) and threads (1; 0 means one per core). |
| `NICE_LEVEL`, `IO_IDLE` | CPU priority (19, the lowest) and the idle disk class (1, on). |
| `NETWORKS`, `CONFIG_<network>` | The networks, and the configuration file of each. |
| `SIGN_REGION` | The bucket's region, which is part of a signed link. |
| `SIGN_KEY_FILE`, `SIGN_AS` | What signs links when it is not `GCS_KEY_FILE`; see Signed download links. |
| `PAGE_DIR`, `LINK_DURATION`, `PAGE_TITLE`, `PAGE_NOTE` | The download page: its folder, how long its links work (24h), its title and a line of text. |

Anything a configuration file reads from the environment can be exported in `backup.conf`, with secrets taken
from files: `export MY_NODE_URL="$(cat /etc/umbradb/node.url)"`.

## Load on the machine

The script lowers its own priority at the start, and every process it starts inherits it:

- **CPU:** `NICE_LEVEL=19`. Backup processes get CPU only when nothing at normal priority wants it.
- **Disk:** `IO_IDLE=1` sets the idle class with `ionice` where it exists (Linux). It takes effect only with a
  disk scheduler that honours classes, such as BFQ.
- **Compression:** `ZSTD_THREADS=1`, one core at most.

One part is outside the script's reach: the database's side of the dump is one PostgreSQL backend at normal
priority. It uses at most one core while `pg_dump` runs.

A hard limit on top of the priorities belongs to whatever starts the script. `systemd/` has an example service
and a daily timer: one core at most, a ceiling on the disk's read and write rate (which works with any disk
scheduler), and a memory limit that keeps the backup's file writes out of the database's page cache.

```bash
sudo cp systemd/umbra-backups.service systemd/umbra-backups.timer /etc/systemd/system/   # then adjust them
sudo systemctl daemon-reload
sudo systemctl enable --now umbra-backups.timer
```

## Signing in to Google Cloud

Leave `GCS_IMPERSONATE` and `GCS_KEY_FILE` empty to use `gcloud`'s own credentials: a login, or the service
account attached to a Google Cloud VM. On a VM that needs no key and no login.

- `GCS_IMPERSONATE`: the login acts as this service account. The login needs the role Service Account Token
  Creator on it.
- `GCS_KEY_FILE`: a service account key file, where keys are allowed.

The account that uploads needs `roles/storage.objectCreator` and `roles/storage.objectViewer` on the bucket.
With those two it can add and read backups, and cannot delete or replace one.

With `KEEP_REMOTE` above 0 it deletes older backups, so it needs `roles/storage.objectUser` instead. A deleted
backup can still be brought back for as long as the bucket's soft delete keeps it (seven days by default).

A key file for a service account, where keys are allowed:

```bash
gcloud iam service-accounts keys create key.json --iam-account=my-account@my-project.iam.gserviceaccount.com
```

Keep it readable only by the user that runs the scripts, and name it in `GCS_KEY_FILE`.

## Signed download links

`sign-urls.sh` prints a link for every file in the bucket, or for the networks named. Anyone holding a link can
download that file, with no Google account, until it expires.

```bash
./sign-urls.sh                    # every file
./sign-urls.sh --duration 1d preprod
```

What signs decides how long a link may last:

- **A key file** (`SIGN_KEY_FILE`, or `GCS_KEY_FILE` when `SIGN_AS` is not set): signed on this machine, for up
  to seven days.
- **`SIGN_AS` through `gcloud`'s login**: for up to twelve hours. That needs the IAM Credentials API enabled in
  the project, and the role Service Account Token Creator on the service account for both the login and the
  service account itself.

Set `SIGN_REGION` to the bucket's region. Without it the scripts read it from the bucket, which the object
roles above do not allow.

## Download page

`publish-page.sh` writes `index.html` and `snapshots.json` into `PAGE_DIR`: the newest backup of every network
in `NETWORKS`, with its height, UmbraDB version and commit, size, upload time, SHA-256 and a signed link.

```bash
./publish-page.sh                         # into PAGE_DIR, links for LINK_DURATION (24h)
./publish-page.sh --out /tmp/page --duration 6h
```

- The newest backup of a network is the one uploaded last.
- Any web server can serve the folder; `nginx/snapshots.conf.example` is an example. Only the page comes from
  that server: the backups are downloaded from Google.
- The links expire, so run it more often than `LINK_DURATION`. `systemd/umbra-backups-page.timer` runs it every
  six hours; `backup-to-gcs.sh` also runs it after each upload.
- A link that lasts more than twelve hours needs a key file to sign with.
- The page is replaced only when the listing and every signature worked. On a failure the page that is there
  stays, and the page itself says so once its links have expired.
- Anyone who can open the page can download the backups. Limit who reaches the page in the web server if that
  is not wanted.

`snapshots.json` is the same data for scripts:

```bash
curl -fsS https://snapshots.example.com/snapshots.json | jq -r .snapshots.preprod.url
```

Its `revision` is the time, in milliseconds, at which the bucket was listed; a later page has a higher one.

### Links during a run

Every link on the page works at every moment of a run:

- An older backup is deleted only once the page links the new one. If the page cannot be written, the network's older
  backups stay, the run goes on with the next network, and it ends with status `1` and `failed: page`.
- The backup that was just replaced stays until the network's next upload. Someone who read the page a moment
  earlier, or is downloading that file, can finish.
- **Storage:** with `KEEP_REMOTE=1` that is one more file for each network, so about twice the space. With 2 or more,
  the replaced backup is normally among the N newest and takes no more space.
- `KEEP_REPLACED=0` deletes it as soon as the page links the new one. A download of it that is running then may fail.
- The timer and a run may write the page at the same time. Each file is replaced in one step, and a page made from an
  earlier listing of the bucket never replaces one made from a later listing.

A second run started by hand soon after the first one shortens the time a replaced backup stays.

## Tests

`test/run.sh` runs the scripts against a folder that stands in for the bucket and a stand-in for the `umbradb`
command. It needs `bash`, `node` and `zstd`, and touches nothing outside a temporary folder.

## Restoring

```bash
zstd -d preprod-3762639-v0.10.0-96998ed9.backup.zst
umbradb restore preprod-3762639-v0.10.0-96998ed9.backup --config preprod.config.ts
```

The target database must be empty, and the build must have every module the backup's history names.
