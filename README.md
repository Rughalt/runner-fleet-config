# Seele and Lux — Incus Actions runners

`provision-seele-runners.sh` turns an Ubuntu VPS into a small Incus-based runner
factory for GitHub Actions or an existing Forgejo instance. It creates one prepared Ubuntu
VM, snapshots it as a golden source, then makes fast CoW clones named
`selee-trotter-01` for GitHub or `lux-poro-01` for Forgejo. Runner software is
downloaded and configured only inside each clone. The base VM never contains
provider credentials or a configured runner.

Existing Docker on the host is not installed, removed, reconfigured, or restarted.
Docker is installed inside the VMs.

## Container-first CI

Runner hosts provision **Docker and the runner basics only**. The flutter class
(`RUNNER_CLASS=flutter`) is the exception: it also installs JDK 17, Android
cmdline-tools / platform-tools / `android-35` / build-tools 35.0.0, and Flutter.
**No class installs or configures a host Postgres.** CI services (Postgres,
Redis, and the like) run as a per-job container, published on loopback and a
non-default port, then gated with `pg_isready`. That is the yukihime pattern:

```yaml
services:
  postgres:
    image: postgres:16
    ports: ['127.0.0.1:55432:5432']
    env:
      POSTGRES_PASSWORD: postgres
steps:
  - run: pg_isready -h 127.0.0.1 -p 55432
```

Leftover host clusters from earlier CI runs are detected by `fix-runner-tools.sh`
and reported. Removing them is a manual step.

GitHub Actions tool caches live at `RUNNER_TOOL_CACHE=/opt/hostedtoolcache`,
outside the work directory, so workspace cleanup cannot leave a half-written
tree under `_work/_tool`. Daily and on-demand cleanup prune both the new
location and any leftover `_work/_tool` / `_actions` caches. Pruning happens
only at the tool/version level (`_tool/<name>/<version>`, `_actions/<owner>/<repo>/<ref>`):
a version directory is removed together with its `.complete` marker, and nested
`bin/` / `lib/` / `dist/` trees are never treated as versions.

## Direct runner on a small Ubuntu host (Mikr.us potato)

`provision-potato-runner.sh` installs exactly one persistent runner directly on
an Ubuntu (amd64/arm64) systemd host without Incus. If Docker is absent it
installs Ubuntu's `docker.io` package and enables the daemon; it does not
replace an existing install. A stopped or broken Docker install is reported
rather than repaired automatically. `INSTALL_DOCKER=0` requires preinstalled Docker.

The runner user is added to the Docker group, which is **root-equivalent**.
Use a dedicated host and trusted workflows; don't run untrusted PRs on it.
Repository mode does not tune an existing daemon by default. Set
`APPLY_DOCKER_LIMITS=0` to skip tuning even on fresh installs, or `=1` to
explicitly apply the fleet GC/log/cleanup policy to existing Docker. Org and
Forgejo modes still apply the fleet policy by default.

### GitHub personal repository (no organization)

Make a fine-grained PAT owned by the account that administers the target repo.
Select only that repository and grant repository **Administration: Read and
write**. The script exchanges the PAT for the short-lived GitHub runner
registration token. Keep the PAT on the host in a root-only file, not in Git,
workflow YAML, chat, shell history, or a runner user's home. From a trusted
checkout on a dedicated host:

```bash
sudo install -m 0600 .env.potato.example /root/zimniok.env
sudoedit /root/zimniok.env
sudo ENV_FILE=/root/zimniok.env ./provision-potato-runner.sh
```

Set `GITHUB_REPO=OWNER/REPOSITORY` and `GH_TOKEN=github_pat_...`. Leave
`ORG` and `RUNNER_GROUP` commented out. For a Zimniok-specific selector,
set `RUNNER_NAME=zimniok` and `GITHUB_LABELS=cakecat,potato,mikrus,zimniok`
before the first run; the target workflow uses `runs-on: [self-hosted, zimniok]`.
A public repository requires explicit `ALLOW_PUBLIC_GITHUB_REPO=1`.
Avoid shared/production hosts and jobs from untrusted contributors.

For an organization runner, set `ORG` (and optionally `RUNNER_GROUP`)
instead of `GITHUB_REPO`. An omitted `RUNNER_NAME` is chosen and persisted
after checking for name collisions in the selected scope. The provisioner
will not repurpose an existing managed runner for a different scope. Use the
matching config for `--cleanup`; repo-scoped runners are not re-registered
by the organization fleet healer.

GitHub automatically supplies `self-hosted`, `Linux`, and the architecture label
(`X64` on an amd64 Mikr.us). The provisioner adds `cakecat`, `potato`, and
`mikrus`. Keep `cakecat-madeira` (and any other potato) **only for light jobs
that need no database or service containers**, and target it with the dedicated
`cakecat` label:

```yaml
runs-on: [self-hosted, cakecat]
```

Do not use bare `self-hosted` or `[self-hosted, Linux, X64]` for jobs that need
Docker, Postgres, or sudo: those selectors can still land on the potato. Send
container/DB work to a class label such as `seele`, `docker`, or `flutter`.

To use the same potato with Forgejo instead, select `RUNNER_PROVIDER=forgejo`
and provide `FORGEJO_URL`, `FORGEJO_API_TOKEN`, and a narrow
`FORGEJO_SCOPE`. Forgejo jobs use the existing Docker daemon and the configured
`FORGEJO_LABELS`; current Forgejo Runner v13 requires Docker 25 or newer. The
downloaded Forgejo binary and detached signature are verified against Forgejo's
published release-signing fingerprint before installation.

Optional `HOST_SWAP_SIZE=1G` creates persistent swap only if the potato has no
active swap; existing swap and a non-swap `/swapfile` are never overwritten.
Passwordless sudo is disabled unless `RUNNER_PASSWORDLESS_SUDO=1` is explicitly
set. Routine operations are idempotent:

```bash
sudo ./provision-potato-runner.sh --status
sudo ./provision-potato-runner.sh --restart
sudo ./provision-potato-runner.sh --cleanup
```

Cleanup requires the matching provider token and settings. It removes the
managed service, files, and remote runner registration, but retains the Linux
user and leaves Docker untouched.

## Runner classes and routing

| Class | How it is provisioned | Host tools | Target with |
|---|---|---|---|
| seele / topaz-small | `provision-seele-runners.sh` (`.env` / `.env.topaz-small.example`) | Docker + runner basics | `seele`, `topaz`, `docker` |
| flutter | `provision-seele-runners.sh` with `RUNNER_CLASS=flutter` (`.env.topaz-flutter.example`) | Docker + JDK 17 + Android SDK pieces + Flutter | `flutter` |
| potato / cakecat | `provision-potato-runner.sh` | existing host Docker + runner basics | `cakecat` (light, no-DB jobs only) |

`github-runner-r220-1` and `github-runner-r220-2` are **retired**. They are not
managed by this repo and have no Docker. Do not route jobs there; replace them
with a Seele or potato host provisioned from this repository.

Every GitHub runner still receives the automatic `self-hosted`, `Linux`, and
`X64` labels. Workflows should use a class label so jobs do not hop between
seele, flutter, and cakecat by accident.

## Repairing tool caches (`fix-runner-tools.sh`)

`fix-runner-tools.sh` is idempotent maintenance for persistent runner VMs. It
is **dry-run by default**, reuses `--vm` / `--incus` / `--local`, and never
touches runner registration or credentials.

```bash
sudo ./fix-runner-tools.sh --dry-run
sudo ./fix-runner-tools.sh --vm topaz-flutter-trotter-01
sudo ./fix-runner-tools.sh --apply --vm topaz-flutter-trotter-01
sudo ./fix-runner-tools.sh --apply --local
```

On each target it:

- checks free disk on `/`
- validates cached JDKs with `bin/java -version` (and Node / Go / Flutter trees
  the same way, including subosito/flutter-action's
  `flutter/<channel>-<version>-<arch>/bin/flutter` layout), and with `--apply`
  removes a broken **version directory together with its `.complete` /
  `.completed` markers**
- clears the Android SDK download cache and half-installed or broken
  `platform-tools` (`adb version`)
- reports stray host Postgres clusters (`pg_lsclusters`, `ss -ltnp`) and never
  configures, starts, or stops them
- reports host drift (apparmor sysctl, dummy addresses, a `sumomo` user, PHP
  alternatives, containers older than ~24h)
- with `--apply` on Incus VMs, installs the corrected
  `/usr/local/sbin/runner-daily-cleanup` (existing clones keep the old
  golden-image copy until this runs or they are rebuilt)
- writes a systemd drop-in for `RUNNER_TOOL_CACHE=/opt/hostedtoolcache` and, on
  a flutter host, `JAVA_HOME` / `ANDROID_HOME` / `ANDROID_SDK_ROOT`. Job PATH is
  taken from `/opt/actions-runner/.path` (`runsvc.sh` overrides systemd
  `Environment=PATH`), so `--apply` prepends the Flutter/Android toolchain
  dirs there without duplicating them. `daemon-reload` does not restart a
  running service; restart the runner to apply the drop-in.

An active `Runner.Worker` turns the visit into a report-only run.

Existing flutter-class runners that were cloned from an older golden image get
the host JDK / Android / Flutter toolchain only after that class's golden image
is rebuilt. The drop-in can be pushed onto a live clone; the toolchain itself
cannot.

## On-demand disk cleanup

`cleanup-runner-disks.sh` reclaims disposable runner data without changing
runner registrations. With no target option it discovers both provisioner-owned
Incus runner VMs and the locally managed potato runner:

```bash
sudo ./cleanup-runner-disks.sh --dry-run
sudo ./cleanup-runner-disks.sh
```

Use `--incus`, `--vm selee-trotter-01`, or `--local` to narrow the target.
Normal cleanup removes stopped containers, old unused images and builder cache,
stale job workspaces, Go caches, apt cache, old journals, and runner diagnostic
logs. In Incus VMs it also runs `fstrim`, allowing released guest blocks to be
reclaimed by the CoW storage pool.

A workspace counts as stale when none of the files inside it were touched
recently. The directory timestamp is deliberately ignored: a repository that ran
a job today keeps a fresh timestamp while the checkouts underneath it are still
weeks old. Old checkouts of an actively used repository are therefore removed
as well. Downloaded Actions and runner-tool versions are kept by default, but a
version that has not been used for 30 days is pruned while the newest version
of each package is always retained. Pruning only considers the version
directory (`_tool/<name>/<version>`, `_actions/<owner>/<repo>/<ref>`, and
`/opt/hostedtoolcache/<name>/<version>`). Nested `bin/` / `lib/` trees are not
versions, and a `.complete` marker is never left behind without its tree.
GitHub runners keep their workspaces in `/opt/actions-runner/_work`, Forgejo
runners in `/home/runner/work`; both are covered.

`--aggressive` additionally removes all unused images/build cache and reusable
GitHub Actions/tool caches. Docker volumes are not pruned by default; add the
separate `--include-volumes` switch to remove volumes Docker confirms are unused.
An active GitHub
worker or Forgejo job container causes that VM to be skipped rather than
interrupted. For an idle target, its runner service is briefly stopped to prevent
a new job from arriving during deletion, then restored to its previous state.
Stopped or errored VMs are also left stopped; recover those with
`rescue-runner-disks.sh` instead.

`--force` overrides that skip: it terminates the running job, force-kills a
runner service that refuses to stop, and restarts the runner afterwards even
when the runner was stopped before the cleanup. A runner whose disk is still at
least 98% full after the cleanup stays offline, so `--force` never hands a full
VM back to GitHub or Forgejo. Inside an Incus VM the job containers of that VM
are terminated as well; on the direct potato only the runner worker process is
killed, because host Docker containers may belong to unrelated services.

```bash
sudo ./cleanup-runner-disks.sh --force --vm selee-trotter-01
sudo ./cleanup-runner-disks.sh --force --local
```

An owned runner VM whose root filesystem is at least 98% full enters emergency
cleanup instead of being skipped as busy. The script stops and kills the runner
service cgroup, terminates its active job containers, cleans the disk, and runs
`fstrim`. Emergency cleanup automatically uses aggressive cache/image cleanup,
but still requires the separate `--include-volumes` opt-in for unused volumes.
A literal `No space left on device`/`ENOSPC` during ordinary cleanup
triggers the same rescue followed by one retry. The runner service is restarted
only after usage falls below 98%; otherwise it remains offline so GitHub or
Forgejo cannot feed more jobs into the full VM. This automatic job termination
is restricted to provisioner-owned Incus runner VMs and never targets host Docker.

### Finding what fills the disk

`--analyze` reports what consumes the space instead of deleting it. It is
read-only: nothing is removed, no service is stopped, no job is interrupted, and
it works on busy and idle VMs alike.

```bash
sudo ./cleanup-runner-disks.sh --analyze
sudo ./cleanup-runner-disks.sh --analyze --vm selee-trotter-01
sudo ./cleanup-runner-disks.sh --analyze --local
```

The report lists the largest consumers of the root filesystem, breaks the runner
workspaces down by size and age, flags lingering checkouts, shows what Docker
would reclaim, and finishes with an estimate of what the normal, aggressive and
volume-pruning cleanups would free. It answers why a previous cleanup did not
help, for example because the space sits in `_actions`/`_tool` caches that only
`--aggressive` removes, in `_diag` diagnostic logs, or in a checkout that the
previous staleness rule never noticed.

It also reports files that were deleted but are still held open by a running
process. Those blocks stay on the filesystem until the holder closes the file,
so no cleanup can reclaim them and the only way out is to restart the holder.
This is the reason behind "the disk is full but `du` does not explain it".

The direct potato may share Docker with other host services, so local cleanup
does not touch host Docker unless explicitly authorized:

```bash
sudo ./cleanup-runner-disks.sh --local --include-host-docker
sudo ./cleanup-runner-disks.sh --local --aggressive --include-host-docker
sudo ./cleanup-runner-disks.sh --vm selee-trotter-01 --aggressive --include-volumes
```

The host-Docker and volume flags can remove unused objects belonging to
non-runner workloads. They never remove volumes attached to running or stopped
containers, but an unattached volume may still contain valuable data. Run
`--dry-run`, `docker system df -v`, and `docker volume ls` first on a shared host.

### Docker volumes are never pruned automatically

Docker volumes are the one thing the cleanup never touches on its own, and they
are the most common reason a runner VM keeps running out of space: unused
volumes are invisible to `docker system prune`, they survive every normal
cleanup, and they are not reported by `du` under the runner's workspace. A
runner whose disk is filled by volumes stays full until they are pruned
explicitly:

```bash
sudo ./cleanup-runner-disks.sh --vm selee-trotter-01 --include-volumes
```

The cleanup now says so explicitly when it finishes: it reports how much of
unused volume space was left on the disk because `--include-volumes` was not
given. `--analyze` shows the same volume figure under
`with --include-volumes` in its reclaim estimate.

The in-guest daily timer also leaves volumes alone by default, for the same
reason. Set `DAILY_CLEANUP_VOLUMES=1` when the provisioner builds the runner
images if that VM should prune its own unused volumes every night:

```bash
DAILY_CLEANUP=1 DAILY_CLEANUP_VOLUMES=1 sudo ./provision-seele-runners.sh
```

This only prunes volumes that no container references, but an unattached volume
can still hold real data, so it stays opt-in. Because the timer is baked into
the golden snapshot, existing clones keep the old behaviour until they are
rebuilt.

## Preventing Docker from filling disks

Guest Docker (and leftover workspaces / act caches) filled two Seele VMs to
ERROR at 100% host disk. `apply-docker-limits.sh` is the idempotent retrofit
and the source of the guest installer used by both provisioners. Default is
**dry-run** (writes nothing). `--apply` installs the limits on running owned
VMs and on the managed potato, detected via `user.seele.role` / potato state.

```bash
sudo ./apply-docker-limits.sh --dry-run
sudo ./apply-docker-limits.sh --apply
sudo ./apply-docker-limits.sh --apply --vm selee-trotter-01
sudo ./apply-docker-limits.sh --apply --local
```

On existing Seele hosts, run `--apply` from this repo on the Incus host. On an
existing potato, run `--apply --local` there. New VMs get the same installer
from `provision-seele-runners.sh`; new potatoes get it from
`provision-potato-runner.sh`. Clones from an older golden image keep the old
guest until this retrofit (or a rebuild) runs.

What it installs:

1. **Per-job / idle Docker cleanup** — `/usr/local/sbin/runner-job-cleanup.sh`
   (the `.sh` suffix is required: `actions/runner` rejects hook scripts without
   `.sh`/`.ps1`/`.js`) runs `docker container prune`, dangling
   `docker image prune`, and `docker builder prune --keep-storage 2GB` (or the
   class's `DOCKER_BUILD_CACHE_LIMIT`), each
   wrapped in `timeout 300`. It never prunes volumes and never kills running
   containers. GitHub Actions runners set `ACTIONS_RUNNER_HOOK_JOB_COMPLETED`
   in `/opt/actions-runner/.env` (the runner reads hooks from that file;
   `runsvc.sh` sets `PATH` from `.path`, so the hook script prefixes a safe
   PATH). A pre-existing hook that already points somewhere else is left
   unchanged. An older install that used `/usr/local/sbin/runner-job-cleanup`
   (no extension) is migrated. Forgejo Runner has no post-job hook:
   `runner-idle-cleanup.timer` runs the same script with `--if-idle` every 15
   minutes, skips while `Runner.Worker` or any container is running, and prunes
   only containers older than 10 minutes. The GitHub hook never fails the job
   if prune commands error.
2. **Docker daemon limits** — merges into `/etc/docker/daemon.json` without
   replacing other keys:
   `"builder":{"gc":{"enabled":true,"defaultKeepStorage":"5GB"}}` (or the
   class's `DOCKER_BUILD_CACHE_LIMIT`, see below). `log-opts`
   (`max-size=10m` / `max-file=3`) are added only when the current log-driver
   is `json-file`, `local`, or unset; other drivers are never overridden.
   Invalid JSON is left untouched. The merged file is validated with
   `dockerd --validate` when that flag exists. Docker is restarted only when no
   runner job or containers are running; a failed restart restores the previous
   `daemon.json`.
3. **Daily threshold prune** — the existing `runner-daily-cleanup.timer` still
   skips while a job runs. After the conservative prune, if guest `/` is at
   least 70% it additionally drops unused images older than 48h (Docker's
   `until=` filter is image *creation* time, not last-used) and extra build
   cache, then `sync -f /` and `fstrim` so the host CoW pool can reclaim blocks.
4. **Host guard in `heal-runners.sh`** — when host `/`, `/var`,
   `/var/lib/incus`, or an Incus pool is at least 85% full, heal automatically
   runs `cleanup-runner-disks.sh --incus --no-emergency` on RUNNING VMs (busy
   guests and VMs at 98%+ are skipped so jobs are never killed; the emergency
   command is printed instead). After that, `sync -f` and `fstrim -v` run on
   each loop-backed Incus pool mount so `seele-cow.img` can shrink. Pool
   *growth* still triggers at 90% pool usage and is skipped at 95% host usage.
   Offline rescue of ERROR/STOPPED VMs stays print-only
   (`rescue-runner-disks.sh --apply` is never launched unattended).
5. **Guest `fstrim.timer`** — enabled daily so discarded blocks return to the
   loop-backed btrfs pool (`seele-cow`) without waiting for an on-demand
   cleanup.
6. **Workspace and Forgejo cache cleanup** — stale GitHub `_work` / Forgejo
   `~/work` trees keep the existing age rule. `~/.cache/act` (act's action
   clone cache) and `~/.cache/actcache` (the cache *server* default) are capped
   at 7 days / 2 GiB by evicting whole top-level entries, never files inside a
   kept git clone, and never `*.db`. New and re-registered Forgejo
   `runner-config.yml` files set `cache.enabled` and `cache.dir` to
   `~/.cache/actcache` (Forgejo Runner v13 has no native max-size field; the
   timer enforces the cap).
7. **Status** — `runner-fleet-status.sh` adds a Disk limits table
   (`gc` / `job` / `hook` / `idle` / `fstrim` / `daily`) and warns when an
   expected piece is missing.

Volumes stay opt-in. Host Postgres is still not installed. No secrets are
logged (`.env` and Forgejo config are merged without dumping their contents).

## Rescuing a full pool / ERROR VMs

When the Incus pool fills the host disk, runner VMs land in `STOPPED` or
`ERROR` and `cleanup-runner-disks.sh` will not start them. `rescue-runner-disks.sh`
attaches the VM root disk on the host, runs `e2fsck -fy` on the ext4 rootfs,
mounts the guest filesystem, and deletes only allowlisted disposable data —
without booting the guest first.

This automates the manual recovery that used to be Incus surgery: force-stop an
ERROR VM, attach its qcow2/raw/LVM disk (`qemu-nbd` or `losetup`), repair the
ext4 rootfs, mount the guest root, remove runner `_work` / `_diag` / tool-cache
leftovers / apt archives / old journals, `fstrim` so the sparse pool file can
give space back to the host, then detach. Runner registration files (`.runner`,
`.credentials*`) and Docker volumes are never touched. Docker overlay/buildkit
is skipped as unsafe offline; prune it with the live cleaner after the VM is
bootable.

Default is dry-run (read-only attach and mount; e2fsck is only reported). The
host mountpoint lives on tmpfs (`/run`), so the script still works when `/`
has near-zero free space (no large temp files, no volume export). If the host
is already critically full, free a few hundred MB first so mount/nbd metadata
can be allocated.

Offline `e2fsck -fy` always runs after the rootfs partition is identified and
before any read-write mount, including in the ERROR/STOPPED flow. It is
re-run until the filesystem is clean, capped at three passes. Exit 0 is
clean, 1/2 means errors were corrected, 4+ after the cap aborts that VM, and
8+ is an operational error. Rescue never fscks a mounted filesystem or a disk
whose VM is running and healthy.

Rescue attaches a STOPPED disk only. Healthy RUNNING VMs are skipped — use
`cleanup-runner-disks.sh`. ERROR VMs are force-stopped only with `--apply`,
and attach proceeds only after the instance is exactly STOPPED. Rescue cannot
help if the Incus pool filesystem itself fails to mount.

A RUNNING VM whose Incus agent never comes up, and whose `incus console
--show-log` shows `RUN fsck MANUALLY` or `(initramfs)`, is stuck in the
initramfs fsck prompt. `runner-fleet-status.sh` and `heal-runners.sh` report
that state. Heal prints the repair command and does not run it. Rescue
accepts that VM: `incus stop --force`, offline e2fsck, then `incus start`,
and it waits for the agent.

```bash
sudo ./rescue-runner-disks.sh
sudo ./rescue-runner-disks.sh --vm selee-trotter-01
sudo ./rescue-runner-disks.sh --apply
sudo ./rescue-runner-disks.sh --apply --vm selee-trotter-01
sudo ./rescue-runner-disks.sh --apply --start --vm selee-trotter-01
sudo ./rescue-runner-disks.sh --apply --fsck-only --start --vm selee-trotter-01
```

`--fsck-only` repairs the ext4 rootfs and skips allowlisted cleanup/`fstrim`.
`--start` boots the VM afterwards and starts its runner service. Once it is up,
reclaim Docker space that rescue left alone:

```bash
sudo ./cleanup-runner-disks.sh --vm selee-trotter-01 --aggressive
```

`heal-runners.sh` automatically runs `cleanup-runner-disks.sh --incus` on
RUNNING VMs when the host or an Incus pool is at least 85% full, so guests are
trimmed before they hit ERROR at 95%+. It skips pool growth when the host is
at least 95% full (growing a loop image would fill `/` further) and prints the
offline rescue command. It does not run `rescue-runner-disks.sh --apply`
unattended.

New loop-backed pools and `resize-runner-storage.sh` keep a host free-space
reserve (`MIN_HOST_FREE_GIB`, 12 GiB by default). `runner-fleet-status.sh`
warns when host `/`, `/var`, `/var/lib/incus`, or an Incus pool crosses 85%.

## Docker disk space per class

Docker keeps its data in `/var/lib/docker` on the VM root disk, together with
the OS, the class toolchain (JDK/Android/Flutter for `flutter`), runner
workspaces and the guest swap file. The root disk is an Incus disk device in
the profile's pool (`seele-cow` by default), sized by `VM_DISK`.

For a class whose jobs need a known amount of Docker space, set
`DOCKER_DISK_SIZE` in that class's env file (whole `MiB`/`GiB`/`TiB`). The
root disk becomes `VM_DISK + DOCKER_DISK_SIZE`, so `VM_DISK` keeps meaning
"everything except Docker". After each VM boots, the provisioner checks that
`/var/lib/docker` has at least `DOCKER_DISK_SIZE` free and warns otherwise.
The whole VM disk stays the hard upper bound, so Docker can never use more
than the VM's root disk, and the existing builder GC, job cleanup and daily
threshold prune still apply. Unset keeps the previous sizing.

```bash
# .env.topaz-docker8g: VM_DISK=15GiB + DOCKER_DISK_SIZE=16GiB -> 31GiB root disk
sudo ENV_FILE="$PWD/.env.topaz-docker8g" ./provision-seele-runners.sh
```

New VMs get the bigger disk at creation, and cloud-init grows the partition
and filesystem on first boot, so a new class needs nothing else.

To add or raise `DOCKER_DISK_SIZE` on an existing fleet, grow each runner
first with the supported offline path (it pauses the runner, stops the VM,
grows the device, then the partition and filesystem), then rerun the
provisioner, which finds the disk already at size:

```bash
sudo ./resize-runner-storage.sh --vm topaz-docker8g-trotter-01 --vm-size 31GiB --dry-run
sudo ./resize-runner-storage.sh --vm topaz-docker8g-trotter-01 --vm-size 31GiB
sudo ENV_FILE="$PWD/.env.topaz-docker8g" ./provision-seele-runners.sh
```

Always pass `--vm`: without it the resize script grows every owned runner VM
on the host, including other classes. The provisioner warns with this exact
command when a VM has less free Docker space than requested. Lowering the
value never shrinks an existing disk. Disks are thin-provisioned, but make
sure the pool has room for the larger VMs (`resize-runner-storage.sh
--pool-size`).

## Docker build cache per class

Builds that install a lot from apt (for example shizuku with mecab) need more
Docker build cache than the defaults keep: builder GC keeps 5GB, and the
per-job hook, Forgejo idle timer, daily timer and on-demand cleaner prune the
cache down to 2GB. Set `DOCKER_BUILD_CACHE_LIMIT` (Docker units `MB`/`GB`/
`TB`, binary like Docker's own parsing) in a class's env file to use one value
for all of them:

- `daemon.json` `builder.gc.defaultKeepStorage`
- `runner-job-cleanup.sh` (GitHub job-completed hook and Forgejo idle timer)
- the conservative `docker builder prune --filter until=24h` in the daily
  timer and in `cleanup-runner-disks.sh`

The provisioner records the value in the guest as
`/etc/runner-fleet-config/docker-build-cache.env`, and the cleanup scripts
read it there, so a later `apply-docker-limits.sh --apply` or
`cleanup-runner-disks.sh` keeps the class value. Unset removes the record and
restores the previous 5GB/2GB behaviour. Docker is restarted only when
`daemon.json` actually changes, and only while the runner is idle (otherwise
the new limit applies at the next Docker restart, for example a VM reboot).

Under disk pressure the old safety net still wins: when guest `/` is at least
70% full the daily timer prunes the build cache to 2GB, and
`--aggressive` / emergency cleanup removes all of it. So give such a class
enough disk: `DOCKER_DISK_SIZE` should cover the cache plus images and
containers. The provisioner warns when `DOCKER_BUILD_CACHE_LIMIT` is larger
than `DOCKER_DISK_SIZE`. `.env.topaz-docker8g.example` uses an 8GB cache with
16GiB of Docker space (root disk 31GiB), so cache, images and the OS stay
below the 70% line.

Existing VMs pick the value up on the next provisioner run for that class
(`apply_docker_limits_to_guest` runs for every runner, new or existing); no
resize is needed for the cache limit itself.

## Growing runner storage

`resize-runner-storage.sh` safely grows (never shrinks) an Incus-managed
loop-backed pool and the root filesystems of provisioner-owned runner VMs. It
refuses a pool it cannot prove belongs to this provisioner, preserves a host
free-space reserve, and refuses to interrupt an active runner or Docker job.
Use a dry run first:

```bash
sudo ./resize-runner-storage.sh --pool-size 48GiB --vm-size 20GiB --dry-run
sudo ./resize-runner-storage.sh --pool-size 48GiB --vm-size 20GiB
```

Without `--vm`, every owned runner VM is resized sequentially. To grow only one
Trotter, use `--vm selee-trotter-01`. Each selected runner service is paused,
the VM is stopped and grown, the Ubuntu partition/filesystem is expanded, and
the previous service state is restored. A failure leaves the runner disabled
rather than feeding jobs to a half-resized VM. New golden images include
`cloud-guest-utils`; an older runner must already have `growpart` available.
The minimum host reserve defaults to 12 GiB and can be increased with
`MIN_HOST_FREE_GIB`.

For VM disks on Btrfs, both the provisioner and resize script set
`size.state` to twice the root-disk size. This is quota headroom, not a second
preallocated copy of the virtual disk. Btrfs CoW can temporarily account both
old and rewritten extents of the VM disk image; without the 2x state quota it
can return `ENOSPC` while the guest still appears to have free space. Repair
existing Trotters without changing their root-disk sizes with:

```bash
sudo ./resize-runner-storage.sh --repair-btrfs-headroom --dry-run
sudo ./resize-runner-storage.sh --repair-btrfs-headroom
```

## Fleet status dashboard

`runner-fleet-status.sh` is a read-only overview of the host, Incus storage
pools, every provisioner-owned runner VM in the current Incus project, and the
direct potato runner when present:

```bash
sudo ./runner-fleet-status.sh
sudo ./runner-fleet-status.sh --watch 10
sudo ./runner-fleet-status.sh --no-docker
```

It reports host CPU/load, RAM, swap and root-disk space (plus `/var` and
`/var/lib/incus`); Incus pool usage; and
per-runner state, service health, resource limits, uptime, load, RAM, swap, root
filesystem usage/free space, and Docker usage/reclaimable space. A Disk limits
section shows whether builder GC, the job-cleanup script, the GitHub
job-completed hook, the Forgejo idle timer, `fstrim.timer`, and the daily
cleanup timer are installed. The health
column distinguishes the Incus VM state from actual runner health (`OK`,
`DISK_HIGH`, `DISK_FULL`, `SERVICE_DOWN`, `NOT_RUNNING`, `INITRAMFS_FSCK`, or
`AGENT_DOWN`). The final section
highlights host/pool usage above 85%, runner VM disks above 80%, swap above 70%,
stopped/error VMs, inactive runner services, missing disk limits, and VMs that
are RUNNING but stuck in initramfs fsck.
`--no-docker` provides a faster
refresh when the Docker disk accounting calls are not needed.

## What it builds

- Incus with a managed NAT bridge (`incusbr0` by default) and a dedicated
  `seele-runners` profile; the existing `default` profile is not modified.
- A non-`dir` storage pool: an existing ready Btrfs/LVM/ZFS pool is reused when
  available. Otherwise a non-destructive loop-backed Btrfs pool is created, with
  loop-backed LVM-thin as the fallback.
- `seele-base`, an Ubuntu 24.04 VM with Docker, build tools, `sudo`, and a `runner`
  user that has passwordless sudo and Docker access. Host Postgres is never
  installed. The flutter class golden image also carries JDK 17, Android SDK
  pieces, and Flutter. Existing flutter runners cloned before that class's
  golden image was rebuilt do not pick up the host toolchain until a rebuild.
  The golden VM also carries persistent guest swap, a daily cleanup timer,
  Docker builder GC / log rotation, `fstrim.timer`, the job-cleanup script, and
  `/opt/hostedtoolcache`, so every clone inherits them. GitHub clones then get
  the job-completed hook; Forgejo clones get the idle timer and `cache.dir`.
- The stopped snapshot `seele-base/golden-v1`.
- The requested runner VMs, registered with GitHub's `Default` group or the
  selected Forgejo scope and managed by systemd.

The loop-backed fallback is safe for a VPS with no spare block device, but a
dedicated disk/partition or explicitly reserved VG/dataset performs better. The
script never guesses that a device, VG, or zpool is disposable.

## Requirements

- Ubuntu 24.04 or newer on the host.
- Working nested virtualization: `/dev/kvm` must exist and be accessible.
- Defaults expect at least 4 vCPUs, 7168 MiB RAM, and 30 GiB free under `/var`.
- Outbound DNS and HTTPS to Ubuntu, the selected Actions provider, and the Incus
  image server.
- A GitHub fine-grained token belonging to an organization owner, with the
  organization permission **Self-hosted runners: Read and write**. A classic PAT
  needs `admin:org` (and `repo` when required for private repositories).

GitHub recommends self-hosted runners only for trusted workflows. In particular,
do not expose this runner group to arbitrary workflows from public-repository
forks: jobs can access the VM, Docker daemon, network, and persisted workspace.

### OVH VPS preflight

OVH VPS product pages do not constitute a reliable promise that nested KVM is
enabled for every range or generation. Check the actual machine before running the
provisioner:

```bash
sudo test -r /dev/kvm -a -w /dev/kvm && echo 'KVM OK' || echo 'NO KVM'
sudo apt-get update && sudo apt-get install -y cpu-checker
sudo kvm-ok
```

Continue only when `/dev/kvm` is present and `kvm-ok` reports usable acceleration.
If it is absent, ask OVH whether nested virtualization is available for that exact
offer, or use an OVH dedicated server/Public Cloud flavor that exposes KVM. Incus
system containers could run without it, but this design deliberately uses VMs.

## Usage

Copy the script to Seele, make it executable, and run:

```bash
chmod +x provision-seele-runners.sh
read -rsp 'GitHub token: ' GH_TOKEN; export GH_TOKEN; echo
sudo --preserve-env=GH_TOKEN ./provision-seele-runners.sh
unset GH_TOKEN
```

Alternatively, put supported settings in `.env` beside the shell prompt from
which you invoke the script:

```dotenv
GH_TOKEN=github_pat_redacted
RUNNER_COUNT=2
VM_MEMORY=1536MiB
```

Then run `sudo ./provision-seele-runners.sh`. The script reads `$PWD/.env`
without executing it as shell code, ignores unsupported keys with a warning,
and gives already-exported variables precedence. Keep this file mode `0600` and
out of version control. Set `ENV_FILE=/absolute/path/to/file` to use another
location.

To remove a failed or obsolete generation before a fresh attempt:

```bash
sudo ./provision-seele-runners.sh --stop-running
sudo --preserve-env=GH_TOKEN ./provision-seele-runners.sh --cleanup
```

`--stop-running` stops a previous provisioning process and its child operations,
using escalating signals only when necessary, then exits. It does not delete any
Incus or GitHub resources. Normal and cleanup runs hold a lock and record their PID,
so a second accidental invocation fails instead of racing the first one.

Cleanup deletes only instances and profiles carrying this provisioner's
`user.seele.*` ownership markers. It removes a storage pool or network only when
recorded as created by this provisioner; reused infrastructure is retained. If a
runner VM exists, `GH_TOKEN` is mandatory so the matching organization runner
registration is removed before its VM. Cleanup exits after removal and never starts
a new provisioning run in the same invocation.

The default creates two runners sized for the 7.6 GiB Seele host. To create
three or change VM sizing deliberately:

```bash
sudo --preserve-env=GH_TOKEN,RUNNER_COUNT,VM_CPUS,VM_MEMORY,VM_DISK \
  RUNNER_COUNT=3 VM_CPUS=2 VM_MEMORY=2048MiB VM_DISK=20GiB \
  ./provision-seele-runners.sh
```

Environment assignments normally belong before `sudo`; a shell that rejects the
example can use:

```bash
export RUNNER_COUNT=3 VM_CPUS=2 VM_MEMORY=2048MiB VM_DISK=20GiB
sudo --preserve-env=GH_TOKEN,RUNNER_COUNT,VM_CPUS,VM_MEMORY,VM_DISK \
  ./provision-seele-runners.sh
```

Useful settings:

| Variable | Default | Purpose |
|---|---:|---|
| `RUNNER_COUNT` | `2` | Creates deterministic names through `selee-trotter-NN`. |
| `RUNNER_LABELS` | `seele,selee-trotter,docker` | Extra comma-separated GitHub labels. |
| `RUNNER_CLASS` | `general` | `general` = Docker + runner basics. `flutter` also installs JDK 17, Android SDK pieces, and Flutter into that class's golden image. Existing flutter clones get the host toolchain only after a golden rebuild. Never installs host Postgres. |
| `VM_CPUS` / `VM_MEMORY` / `VM_DISK` | `2` / `1536MiB` / `15GiB` | Per-VM limits. |
| `DOCKER_BUILD_CACHE_LIMIT` | unset | Docker build cache a class keeps, e.g. `8GB` (`MB`/`GB`/`TB`). Unset = 5GB builder GC and 2GB after each job; see [Docker build cache per class](#docker-build-cache-per-class). |
| `DOCKER_DISK_SIZE` | unset | Extra root-disk space reserved for Docker, e.g. `8GiB`. The VM root disk becomes `VM_DISK + DOCKER_DISK_SIZE`; see [Docker disk space per class](#docker-disk-space-per-class). |
| `HOST_SWAP_SIZE` | `2G` | Creates `/swapfile` only when the host has no active swap. |
| `GUEST_SWAP_SIZE` | `1G` | Persistent swap baked into the golden VM and its clones. |
| `DAILY_CLEANUP` | `1` | Enables conservative daily cleanup inside runner VMs. |
| `DAILY_CLEANUP_VOLUMES` | `0` | Also prune unused Docker volumes in that daily timer. |
| `POOL_SIZE_GIB` | 60% of free, max 40 | New loop pool size in GiB (minimum 20). Never larger than host free space minus `MIN_HOST_FREE_GIB`. |
| `MIN_HOST_FREE_GIB` | `12` | Host free-space reserve a new or grown loop pool must leave. |
| `INCUS_STORAGE_POOL` | auto | Reuse this existing Btrfs/LVM/ZFS pool. |
| `APT_FORCE_IPV4` | `auto` | Retry apt over IPv4; use `1` to force it immediately. |
| `RUNNER_VERSION` | `latest` | Pin a runner version without the leading `v`. |
| `REPLACE_OFFLINE_RUNNER` | `0` | Replace a verified stale same-named remote runner. |

### Multiple runner classes on one host

Use a separate env file, runner prefix, and base VM for every hardware class.
The fleets can share the same Incus profile, network and storage pool. Example
files `.env.topaz-flutter.example`, `.env.topaz-small.example` and
`.env.topaz-docker8g.example` list labels,
sizes, and the class tool contract. Copy them locally (never commit a filled
`.env.*`) and provision a Flutter class, then a smaller general-purpose class:

```bash
sudo ENV_FILE="$PWD/.env.topaz-flutter" ./provision-seele-runners.sh
sudo ENV_FILE="$PWD/.env.topaz-small" ./provision-seele-runners.sh
```

`RUNNER_LABELS` is applied during the first GitHub registration, so workflows
can select only the larger workers with `runs-on: [self-hosted, flutter]`.
`RUNNER_CLASS=flutter` is what actually installs the Android/Flutter host
toolchain into that class's golden image; labels alone do not. Existing
flutter-class runners cloned from an older golden image get that host
toolchain only after the golden image is rebuilt.
Changing labels in the env does not silently re-register an existing runner;
update its labels in GitHub or recreate that fleet deliberately. Each VM stores
its fleet prefix as an ownership marker. `--cleanup` with one env file removes
only that prefix and base VM, and retains a shared profile, pool and network
while another fleet still uses them.

## Forgejo Actions: Lux and the Poro fleet

The same VM factory can create persistent Forgejo Actions runners. Forgejo must
already exist and be reachable over HTTPS; the script does not install or alter
the Forgejo server, its domain, proxy, or TLS configuration.

Create a narrowly scoped Forgejo access token that is allowed to list, create,
and delete runners at the chosen scope, then create a root-readable `.env` in
the directory where the script is invoked:

```dotenv
RUNNER_PROVIDER=forgejo
FORGEJO_URL=https://git.example.com
FORGEJO_API_TOKEN=replace-me
FORGEJO_SCOPE=org:my-organization
FORGEJO_RUNNER_COUNT=2
FORGEJO_RUNNER_PREFIX=lux-poro
FORGEJO_LABELS=docker:docker://node:20-bookworm
```

Supported scopes are `global`, `user`, `org:NAME`, and
`repo:OWNER/REPOSITORY`. Prefer the narrowest scope that covers the intended
workflows. `global` requires a Forgejo site administrator token. This automated
API registration requires Forgejo 15 or newer; it creates a distinct UUID and
secret for every VM rather than reusing the deprecated shared registration-token
flow.

Run:

```bash
chmod 600 .env
sudo ./provision-seele-runners.sh
```

This produces `lux-poro-01`, `lux-poro-02`, and so on. Each clone downloads the
pinned Forgejo Runner (or `latest`), verifies its detached signature against
Forgejo's release-signing fingerprint plus the published SHA-256 checksum,
receives only its own connection credential, and starts
`forgejo-runner.service` as the unprivileged `runner` user with Docker access.
The API token never enters a VM or the golden snapshot. Forgejo Runner v13 needs
Docker 25 or newer and the script checks this before installing the service.

## Swap and automatic cleanup

If the host has no active swap, the normal provisioning run creates a persistent
`/swapfile` of `HOST_SWAP_SIZE` (2 GiB by default). An existing host swap is left
unchanged, and an existing non-swap `/swapfile` is never overwritten. The script
also refuses to allocate the file if fewer than 8 GiB would remain on `/`.

Each fresh golden VM receives `GUEST_SWAP_SIZE` (1 GiB by default). Set either
size to `0` to disable its automatic creation. Because these settings are baked
into the golden snapshot, changing them requires a cleanup and fresh rebuild;
existing clones are intentionally not mutated behind your back.

With `DAILY_CLEANUP=1`, every runner VM gets a persistent systemd timer. Once per
day, with a randomized delay, it removes stopped containers and unused networks
older than 24 hours, unused images older than 7 days, old builder cache, stale
job workspaces, unused action and runner-tool versions older than 30 days
(whole version directories plus their `.complete` markers, never the files
inside a kept version), runner diagnostic logs older than 7 days, apt cache,
and journals older than 7 days. If the guest root is still at least 70% full it
also drops unused images older than 48 hours (Docker `until=` is image
creation time, not last-used) and extra build cache. It then runs `sync -f /`
and `fstrim`. A workspace counts as stale when none of its
files were touched recently, so old checkouts of a repository that is still in
use are removed as well. Forgejo/act caches under `~/.cache/act` and
`~/.cache/actcache` are capped at 7 days and 2 GiB. Downloaded actions and tool
caches are preserved at
the newest version, and Docker volumes are never pruned. The
whole run is skipped while a GitHub worker or any Docker container is active.
The timer cleans guests only; host Docker remains untouched unless this is the
direct potato, where `apply-docker-limits.sh` may merge `daemon.json` as above.

The default label runs jobs in a `node:20-bookworm` Docker container:

```yaml
jobs:
  build:
    runs-on: docker
    steps:
      - uses: actions/checkout@v6
```

To inspect a Poro:

```bash
sudo incus exec lux-poro-01 -- systemctl status forgejo-runner --no-pager
sudo incus exec lux-poro-01 -- journalctl -u forgejo-runner -n 100 --no-pager
```

## Restarting and rescuing runners

`restart-runners.sh` is a separate maintenance helper. It discovers owned GitHub
Trotters and Forgejo Poros from their `user.seele.role` markers, starts stopped
VMs, waits for the Incus agent, and restarts the correct systemd service without
touching runner registrations or provisioning resources:

```bash
chmod +x restart-runners.sh
sudo ./restart-runners.sh
sudo ./restart-runners.sh --vm selee-trotter-02
```

An owned runner left in Incus `ERROR` state (for example after host OOM kills its
QEMU process) is force-stopped to clear the stale runtime state and then started
normally. If recovery fails, instance diagnostics are printed and the helper
continues attempting the remaining runner VMs.

For small Go-build runners, it can safely add a persistent swap file only when
the VM has no active swap. Existing swap and a non-swap `/swapfile` are never
overwritten:

```bash
sudo SWAP_SIZE=2G ./restart-runners.sh --ensure-swap
```

Before creating VM swap, the helper conservatively assumes that every selected
VM needs the full requested allocation. It refuses the operation if `/var` would
retain less than 8 GiB (`MIN_HOST_FREE_AFTER_SWAP_GIB`) so thin/CoW storage is
not silently driven to exhaustion. Select a single VM with `--vm`, lower
`SWAP_SIZE`, or free host storage instead of bypassing the check casually.

Rerunning is idempotent: a VM with its local connection file and matching remote
runner is reused. If Forgejo contains the name but a failed VM never received its
credential, the script stops; set `REPLACE_OFFLINE_RUNNER=1` only after verifying
that the remote entry is stale. Cleanup requires the same `FORGEJO_URL`,
`FORGEJO_SCOPE`, and API token so the remote identity is removed before its VM.

To use storage explicitly reserved for Incus, all three values are required. This
double opt-in exists because Incus assumes control over the supplied storage:

```bash
export INCUS_STORAGE_DRIVER=lvm
export INCUS_STORAGE_SOURCE=incus-vg
export CONFIRM_STORAGE_SOURCE=incus-vg
sudo --preserve-env=GH_TOKEN,INCUS_STORAGE_DRIVER,INCUS_STORAGE_SOURCE,CONFIRM_STORAGE_SOURCE \
  ./provision-seele-runners.sh
```

Equivalent drivers are `zfs` (a dedicated zpool/dataset) and `btrfs` (a dedicated
path/device). Do not point this at a VG, dataset, partition, or device used by
anything else.

Re-running the same command is intentional and safe: the golden snapshot is not
rebuilt, existing VMs are not overwritten, and a locally configured runner is not
registered again. If GitHub already has a same-named online runner but the VM is
unconfigured, the script stops instead of stealing its identity.

If a run stops after creating `seele-base` but before creating `golden-v1`, leave
the VM and pool in place and rerun the same command. The ownership marker lets the
provisioner resume the incomplete base safely.

Golden snapshot detection uses Incus' snapshot API directly. If a previous call
created the database record but returned an error to the client, a rerun recognizes
the existing `golden-v1` instead of attempting to create a duplicate record.

The first VM boot can take a few minutes. The provisioner waits up to four minutes
for the Incus guest agent before declaring failure; on failure it prints instance
information and the VM console log for diagnosis.

Cloud-init exit code `2` means it completed with recoverable warnings. The
provisioner prints the detailed status and continues; exit code `1` or an unexpected
failure remains fatal and includes the `cloud-final` journal in diagnostics.
The status command is evaluated in a conditional so Bash's `ERR` trap cannot
mistake that expected exit code `2` for an unhandled provisioning failure.

The dedicated profile also attaches Incus' official `agent:config` CD-ROM fallback.
This covers VPS environments where the normal 9p-based agent delivery is not
available. An incomplete base VM is restarted on resume so a newly attached agent
device is detected. The host dependency `genisoimage` is installed so Incus can
build that agent CD-ROM.

On x86_64 Ubuntu 26.04 (`resolute`), the UEFI payload is supplied by
`ovmf-generic` rather than relying on the older `ovmf` package name. The
provisioner selects the firmware package for the host architecture, verifies the
OVMF CODE/VARS files, and restarts Incus so its cached QEMU feature check sees
newly installed firmware. This fixes the otherwise misleading
`Instance type "virtual-machine" is not supported` error whose daemon log says
`Unable to locate a UEFI firmware`.

The QEMU SPICE backend is also installed explicitly as
`qemu-system-modules-spice`. Ubuntu packages it separately and the provisioner
uses `--no-install-recommends`; without the explicit dependency, Incus can pass
its feature check but the first VM fails at `-spice` with `There is no option
group 'spice'`.

Some VM images stop once during the initial Incus-agent/NoCloud handoff instead of
remaining up across the requested guest reboot. The provisioner automatically
starts such a VM again, up to two times, before treating repeated stops as a real
boot failure. If Incus still has the `agent:config` ISO mounted while reporting the
VM stopped, the script waits and retries the start instead of modifying daemon-owned
mounts or failing immediately with `device or resource busy`. If the VM resumes
by itself between the state check and the explicit start, `already running` is
recognized as success instead of being retried as a mount failure.

The otherwise quiet first-boot stages are reported separately: Incus agent,
cloud-init, DHCPv4, DNS, and GitHub connectivity. A VM that remains running but
receives no IPv4 address now stops after 90 seconds with guest and bridge
diagnostics instead of appearing to hang.

Provider connectivity is verified with a real HTTPS request, explicitly over
IPv4 and with five retries. This avoids treating a transient timeout or an
unusable IPv6 address selected by a raw `/dev/tcp` hostname lookup as a permanent
GitHub/Forgejo outage.

Every cloned VM receives a small Netplan override with
`dhcp-identifier: mac`. Ubuntu cloud images can otherwise preserve the golden
VM's DHCP client identity across copies, causing several clones with different
MAC addresses to receive the same IPv4 lease. Existing owned clones are repaired
in place on their next provisioning run before network validation.

When UFW is active, the script adds idempotent bridge-scoped rules for DHCPv4,
DNS, and routed egress from the detected Incus IPv4/IPv6 subnets. It does not
disable UFW, open the public interface, restart Docker, or rewrite Docker's
firewall configuration.

Resources created by the provisioner carry `user.seele.*` ownership markers. An
unmarked legacy VM or profile with a conflicting name is never adopted or changed;
the run stops and asks you to rename it. An incompatible legacy pool called
`seele-cow` is left alone and the new pool receives the next free suffix.

## Healing lost runners

GitHub automatically deletes a self-hosted runner registration after it has not
connected for more than 14 days. A Trotter that stayed stopped, errored, or
disk-full for two weeks is therefore gone from the organization while its VM
still carries stale credentials in `/opt/actions-runner/.runner`. The
provisioner deliberately refuses that state ("configured locally but missing
from GitHub"), so a lost registration used to require manual reconciliation.

`heal-runners.sh` reconciles every runner on the host — GitHub and Forgejo
Incus VMs plus the managed potato runner — against the remote registrations and
repairs only what diverged:

```bash
sudo ./heal-runners.sh --dry-run
sudo ./heal-runners.sh
sudo ./heal-runners.sh --vm selee-trotter-01
sudo ./heal-runners.sh --local
```

A VM counts as a runner when its `user.seele.role` marker says so, when any
other `user.seele.*` marker is present (older or partial provisioning), when a
remote registration carries its name, or when a probe finds runner software
inside it. A stopped VM without any markers is listed and left alone unless
`--probe-unmarked` allows starting it for inspection. Instances in a different
Incus project are not seen; switch the project first.

For each runner it compares the local credentials with the remote record:

| Local credentials | Remote registration | Action |
|---|---|---|
| present | present | ensure the service is enabled and running; nothing else |
| present | absent | wipe the stale `.runner*`/`.credentials*`, re-register fresh |
| absent | offline | re-register over the stale entry with `--replace` |
| absent | absent | fresh registration |
| absent | present | reported and skipped (see below) |

Re-registration preserves the runner's identity: the org and runner group are
read back from the stale `.runner` or the potato state file, and labels are
copied from the surviving remote record. When nothing is left to copy, the
usual `.env` values apply (`ORG`, `RUNNER_GROUP`, `RUNNER_LABELS` for the
fleet, `GITHUB_LABELS` for the potato, `FORGEJO_*` for Lux/Poros). Forgejo
runners get a new remote identity written into their existing
`runner-config.yml`, keeping their configured labels.

The one case that is never touched implicitly is a remote registration that
still exists while the machine holds no credentials — that usually means the
name belongs to another installation. After verifying the remote entry is
stale, opt in explicitly:

```bash
sudo ./heal-runners.sh --replace-remote
```

`REPLACE_OFFLINE_RUNNER=1` in `.env` is equivalent. The script holds the same
locks as the provisioners, starts stopped/errored VMs first, needs the matching
provider token (`GH_TOKEN` or `FORGEJO_URL`/`FORGEJO_API_TOKEN`), and reports a
per-runner summary instead of stopping at the first failure. It finishes by
listing remote registrations that no local runner claims — stale orphans of
deleted VMs or runners living on other machines — so a runner missing from both
lists has to be recreated with the provisioner. Scheduling it from cron or a
systemd timer makes the 14-day auto-removal self-healing.

## Workflow

Do **not** use bare `self-hosted` or `[self-hosted, Linux, X64]`: those selectors
can land on `cakecat-madeira` (light potato, no passwordless sudo by default) or
on a retired r220 host. Target a class label:

```yaml
jobs:
  build:
    runs-on: [self-hosted, seele]
    steps:
      - uses: actions/checkout@v4
      - run: docker version
```

```yaml
runs-on: [self-hosted, flutter]    # Android / Gradle / Flutter jobs
runs-on: [self-hosted, cakecat]    # light jobs with no DB or service containers
```

## Safe migration from the partial old setup

### Full destructive rebuild of this managed fleet

Use this when the current Trotters and their golden image are disposable. It
removes only VMs and infrastructure carrying this provisioner's ownership
markers, plus matching remote runner registrations. It does not touch host
Docker or unmarked Incus resources.

Put the GitHub token in the local `.env`, stop any stuck earlier provisioner,
then run cleanup as a separate operation before provisioning again:

```bash
chmod 600 .env
sudo ./provision-seele-runners.sh --stop-running
sudo ./provision-seele-runners.sh --cleanup
sudo ./provision-seele-runners.sh
```

The cleanup command is intentionally destructive and exits when finished. The
final command creates the smaller two-runner generation, host swap, the new
golden snapshot, guest swap, and cleanup timers. If pool deletion reports a
remaining dependency, stop instead of deleting its backing file manually and
inventory the exact owner:

```bash
sudo incus list --all-projects
sudo incus image list --all-projects
sudo incus storage volume list seele-cow --all-projects
```

Only remove a legacy project or image after confirming it belongs exclusively to
the abandoned runner generation.

1. Disable workflows or set the old runners temporarily offline so jobs cannot
   land during migration. Do not delete anything yet.
2. Inventory the old state:

   ```bash
   sudo incus list
   sudo incus storage list
   sudo incus network list
   sudo systemctl list-units 'actions.runner*'
   docker ps --format 'table {{.Names}}\t{{.Status}}'
   ```

3. Preserve anything useful. Export old Incus instances before touching them:

   ```bash
   sudo incus stop OLD_VM
   sudo incus export OLD_VM ./OLD_VM-backup.tar.gz --optimized-storage
   ```

4. Rename conflicting old instances instead of deleting them. If an old VM is
   already called `selee-trotter-01`, stop it and use an unmistakable quarantine name:

   ```bash
   sudo incus stop selee-trotter-01
   sudo incus move selee-trotter-01 legacy-selee-trotter-01
   ```

5. In **Organization settings → Actions → Runners**, remove stale old runner
   registrations that use the target names. If uncertain, leave them in place:
   the new script will stop safely. `REPLACE_OFFLINE_RUNNER=1` is available only
   after you have verified that the same-named registration is genuinely stale.
6. Run the new script. Verify every `selee-trotter-NN` is `Idle` in GitHub and run a small
   trusted test workflow using `runs-on: [self-hosted, seele]`.
7. Keep the quarantined setup for a short observation period. Only then remove old
   instances, obsolete pools, or host services manually. The provisioning script
   deliberately performs no cleanup and never touches host Docker.

### Manual cleanup of the old setup

Do this only after the new Trotters have completed a real test job. Commands below
use explicit placeholder names on purpose; do not replace them with wildcards.

First inventory every dependency and write down the exact legacy names:

```bash
sudo incus list -c ns4t
sudo incus profile list
sudo incus storage list
sudo incus network list
sudo systemctl list-units --all 'actions.runner*'
```

For each suspected legacy VM, inspect it before acting:

```bash
OLD_VM=legacy-seele-01
sudo incus config show "$OLD_VM" --expanded
sudo incus info "$OLD_VM"
```

Remove its old registration in **GitHub organization settings → Actions →
Runners**. Make sure the displayed name is the old runner, not a new
`selee-trotter-NN`. Then stop, optionally export, and interactively delete that one
VM:

```bash
OLD_VM=legacy-seele-01
sudo incus stop "$OLD_VM" --timeout 120
sudo incus export "$OLD_VM" "./${OLD_VM}-backup.tar.gz" --optimized-storage
sudo incus delete --interactive "$OLD_VM"
```

If an old runner was installed directly on the host rather than in Incus, locate
its directory from the unit before removing anything:

```bash
sudo systemctl list-units --all 'actions.runner*'
sudo systemctl cat 'actions.runner.EXACT-OLD-NAME.service'
```

After removing the matching registration in GitHub, run `./svc.sh stop` and
`sudo ./svc.sh uninstall` from that runner's exact installation directory. Rename
the directory into quarantine first; do not recursively delete a guessed path.

Finally inspect legacy infrastructure objects. The `used_by` list must be empty
before deletion:

```bash
OLD_PROFILE=exact-old-profile
OLD_POOL=exact-old-pool
OLD_NETWORK=exact-old-network

sudo incus profile show "$OLD_PROFILE"
sudo incus storage show "$OLD_POOL"
sudo incus network show "$OLD_NETWORK"
```

Only for exact, verified, unused legacy objects:

```bash
sudo incus profile delete "$OLD_PROFILE"
sudo incus storage delete "$OLD_POOL"
sudo incus network delete "$OLD_NETWORK"
```

Never delete `seele-runners`, the pool referenced by that profile, or its network
while the new VMs exist. Do not delete the Incus `default` profile. Pool deletion
also removes its remaining volumes and, for an Incus-managed loop pool, its backing
loop file, so an unexpected `used_by` entry is a hard stop.

## Operations and recovery

```bash
# VM and IP status
sudo incus list '^selee-trotter-'

# Runner service inside a VM
sudo incus exec selee-trotter-01 -- systemctl --no-pager --full status 'actions.runner*'

# Runner diagnostic logs
sudo incus exec selee-trotter-01 -- bash -lc 'ls -lt /opt/actions-runner/_diag | head'

# Reboot a runner VM
sudo incus restart selee-trotter-01
```

To add capacity later, keep the same base and increase `RUNNER_COUNT`; only missing
sequential VMs are cloned and registered. To deliberately rebuild the golden image
after package changes, use a new `GOLDEN_SNAPSHOT` name and preferably a new
`BASE_VM` name. This leaves the working generation available for rollback.

## Design notes

- Package installation happens once in the base VM. Apt uses finite timeouts and
  retries, then falls back to IPv4 when the normal path stalls.
- Runner archives are downloaded in each clone and verified against the SHA-256
  digest published in GitHub's release API before extraction.
- Registration tokens are short-lived, written only to a root-readable file in
  the VM's `/run`, and removed after configuration. The long-lived GitHub token is
  never copied into a VM.
- The default group is named explicitly during unattended registration. Confirm
  its repository access policy in organization settings.
