# Docker - Configure Image Updates [Lin]

A Datto RMM script component for Linux Docker hosts that run Docker Compose. It
installs an hourly **updater** that applies newer builds of the tags a Compose
project already uses, **only inside a maintenance window**, checks the project
afterwards, and **rolls it back when it is worse than before**.

It never edits a tag or a Compose file. A version bump (`1.25` to `1.26`) stays
a person's job; the updater only pulls a newer build of the tag the project
already uses. It never starts a stopped Docker.

> **Status: Not Validated.** Written 2026-12. Tier 1 tests run in CI on a
> runner with Docker and a local test registry. It has not run on a real host.
> Before it goes wide: one internal host in `Dry run`, then one real window on
> that host, then wider. Never a customer first.

## What it does

`Docker Images monitor [Lin]` alerts when a running container's image is behind
its tag, and until now a technician then ran `docker compose pull` and
`docker compose up -d` in each project by hand. This component installs what
does that unattended, inside a window, and undoes it when the result is bad.

`Apply` installs:

| Path | What it is |
|---|---|
| `/usr/local/sbin/tc-docker-update` | The updater. Its first line of output is its version |
| `/etc/default/tc-docker-update` | Its settings, from the input variables. Read as text, never executed |
| `/etc/systemd/system/tc-docker-update.service` and `.timer` | Runs it hourly (plus up to 10 minutes of fixed random delay), and only while Docker is running (`Requisite=docker.service`: starting the service never starts Docker) |
| `/etc/tc-docker/update-window` | The window, written from `usrWindow`. **Never invented**: with no window the updater changes nothing and says so |
| `/etc/tc-docker/hooks/` | Created empty, root-only (see *Hooks*) |

`Report` changes nothing and says what `Apply` would do. A second `Apply` is
harmless. It is a separate component from
[`Docker - Configure Host Maintenance [Lin]`](../docker-configure-host-maintenance-lin/)
so a host can have the prune without the updater.

It changes no container, image or daemon setting when it is installed, unless
`usrRunNow` is `Yes`. Running the updater then updates projects, in the way
described below, whatever the window says.

## The window

`/etc/tc-docker/update-window` holds one or more lines of
`DAYS HH:MM-HH:MM TIMEZONE`, for example

    Tue,Thu 05:00-07:00 America/New_York
    Sun 23:00-01:30 UTC

- `DAYS` are three-letter day names separated by commas. `TIMEZONE` is a tz
  database name the host has (`/usr/share/zoneinfo`).
- A window whose end is before its start crosses midnight and belongs to the
  day it starts on (the second line above is Sunday night into Monday).
- Comments (`#`) and blank lines are ignored. **Anything else that does not
  parse makes the whole file invalid**, and an invalid file is the same as no
  file. `usrWindow` refuses what does not parse (exit 2), several windows are
  separated by `;` there, and a blank `usrWindow` leaves the file as it is.
- No new project starts with less than `usrMarginMinutes` (default 20) of the
  window left.

## Each hourly run

1. Docker stopped: it says so, runs no docker command and exits 0. Docker is
   left stopped.
2. Another run in progress (a lock, `/run/tc-docker-update.lock`): it says so
   and exits 0 without touching anything. A host without `flock` (util-linux)
   cannot take the lock: that is an error that says so, exit 1.
3. No valid window file: nothing is done, and the status says
   `no window configured`. Outside the window: nothing is done, quietly, and
   the status says `outside window`.
4. It finds the Compose projects from the running containers' labels
   (`com.docker.compose.project`, `.project.working_dir`, `.project.config_files`).
   A container not started by Compose is named and never touched.
5. For each project it works out whether an image is behind its tag in the
   registry and old enough, with the same lookup as the Images monitor
   (`docker buildx imagetools inspect`, the same rate-limit and cache rules),
   its own cache `/var/lib/tc-docker/update-image-digests.tsv` (answers reused
   for an hour), so it works where the monitor is not assigned.
6. It applies the policy below, and records the reason for anything it rules
   out.
7. It updates one project at a time, **the project that holds the reverse
   proxy (an image named traefik, caddy, nginx-proxy or nginx-proxy-manager)
   last**, so a broken proxy does not make every other project's checks fail.
   **It stops at the first project that fails** (rolled back, or rollback
   failed): no further project is touched in that run. A project that is only
   skipped (a hook refused, a dump failed) does not stop the run.
8. It removes its own rollback tags older than `usrRollbackKeepDays`.

### Policy: what updates on its own

| Case | What happens |
|---|---|
| A version-looking tag whose digest moved (`1.25`, `v3.7`, `16-alpine`) | Updated |
| A moving-name tag (`latest`, `stable`, `edge`, `main`, `nightly`; here, any tag that does not start with a digit, optionally after a `v`) | **Not updated** unless a container of the project is labelled `tc.update=auto` |
| An image pinned by digest (`name@sha256:...`) | Nothing to do; named as pinned |
| Any container of the project labelled `tc.update=manual` | The whole project is skipped |
| A recognised database image on a moving-name tag | **Never**, whatever the label: it can cross a major version |
| A service whose image did not come from a registry (built or loaded on the host) | The project is skipped: it cannot be pulled |

Labels on containers (Compose `labels:`):

- `tc.update=auto` or `tc.update=manual` (anything else skips the project and says so).
- `tc.update.min-age-days=N` (0-365): the minimum age for that project, over
  `usrMinAgeDays`. Needed because some vendors rebuild more often than weekly,
  so the newest build is never seven days old and the project would never
  update. If several containers carry it, the largest value counts.

**The whole project moves together.** If any service is behind, the updater
pulls and brings up the whole project, so services that share an image move
together. That also means every service a pull would change must be behind and
allowed by the policy above: a service on `latest` without `tc.update=auto`, a
database on a moving tag, a service whose newer build is younger than the
minimum age (pending) and a service the registry could not be asked about
(unchecked) each keep the whole project where it is, and the reason names the
service. Nothing in a project is pulled or recreated while one of its services
is held back.

## Updating one project

1. The `pre-update` hook, if there is one. A non-zero exit skips the project.
2. The "before" snapshot: every service check that applies to the project's
   containers (the shared block `tc-docker service checks`, the same code as
   `Docker - Services Not Responding [Lin]`), and which of them pass.
3. A dump of every recognised database (below). A failed dump skips the project.
4. Each service's current image id is tagged `tc-rollback/<project>-<service>:<epoch>`.
5. `docker compose pull`, then `docker compose up -d`, for the whole project, in
   its working directory with its recorded config files and, when the
   containers carry the label `com.docker.compose.project.environment_file`
   (Compose sets it for `--env-file`), those env files (or the `update` hook,
   in their place).
6. After `usrSettleSeconds`, verification: every container that was running is
   running again, none is restart-looping, none reports `unhealthy` (one still
   `starting` is retried), and **every service check that passed before passes
   now**. "Worse" is judged against the snapshot taken before the update: a
   container's restart count counts only when it has risen by 3 or more since
   then, and a service that was already `unhealthy` is not failed for it. A
   failure is tried twice more, `usrSettleSeconds` apart. A run-once
   helper that was not running before is judged only by its exit code.
7. The `post-update` hook. A non-zero exit is a failed verification.
8. On failure: each original image reference is pointed back at its recorded
   image id (`docker tag`), `docker compose up -d` runs again without pulling,
   the same verification runs once more, and the result is `rolled back` (or
   `rollback failed`).

**Rollback does not undo data changes.** A new image that migrated its data on
start is put back, but the data stays migrated. For a project with a database
the result names the dump taken before the update, and a person restores it if
needed. The updater never restores a dump.

### Databases and their dumps

Recognised by image name, as the Services monitor does: PostgreSQL
(`pg_dumpall`), MySQL and MariaDB (`mariadb-dump` or `mysqldump`) and MongoDB
(`mongodump`) are dumped; Redis, Valkey and KeyDB are recognised, with nothing to
dump. The tool runs inside the container, with the credentials **already in the
container's own environment** (`POSTGRES_PASSWORD`/`POSTGRES_USER`,
`MARIADB_ROOT_PASSWORD`/`MYSQL_ROOT_PASSWORD`,
`MONGO_INITDB_ROOT_USERNAME`/`PASSWORD`), read there, and never printed or
written to the job output or the journal. The dump tool's own messages are not
shown either. A database whose credentials are not in those variables fails its
dump, which skips the project.

Dumps go to `/var/backups/tc-docker/<project>/<service>-<epoch>.sql.gz` (or
`.archive.gz`), root-only (directories 0700, files 0600). `usrDumpsKept` (default
3) are kept per database.

**A project that stores data some other way cannot be recognised.** A database
the table does not know, or data in plain files, gets no dump and no rollback of
its data. Label such a project `tc.update=manual`, or give it hooks.

### Hooks: one-off scripts for one project

A host can supply its own script for one project, to run before the update,
after it, or in place of the standard steps, without changing the component.
Under `/etc/tc-docker/hooks/<project>/`:

| File | When | Exit code |
|---|---|---|
| `pre-update` | Before anything is changed | Non-zero: skip this project |
| `update` | **In place of** the standard pull and up | Non-zero: a failed update, rolled back |
| `post-update` | After the standard verification | Non-zero: verification failed, rolled back |

A hook runs only when it is a regular file (not a symlink), executable, and it
and every directory above it is owned by root and not writable by group or
others; otherwise it is **refused, the project is skipped, and the reason is
recorded**. The check is made again when the project is updated; a hook refused
then skips the project too (a `post-update` hook refused then, after the
project changed, counts as a failed verification and is rolled back). It runs in the project's working directory with a clean
environment and a time limit of 10 minutes (exit 124 is the limit), with:

- `TC_UPDATE_PROJECT`: the project name
- `TC_UPDATE_WORKDIR`: its working directory
- `TC_UPDATE_SERVICES`: the services whose image is behind (`pre-update`,
  `update`) or whose image changed (`post-update`)

A hook's output is **not shown** (it may hold anything); it can log for itself.
A hook is a file on the host, not an input variable, so nothing
customer-specific enters this repository.

## Rollback tags and the prune

`Docker - Configure Host Maintenance [Lin]`'s prune (version 16 on) removes
untagged images only, so a `tc-rollback/*` tag protects the old image from it,
and nothing else will ever remove it. The updater removes its own tags after
`usrRollbackKeepDays` (default 7).

## The status file

`/var/lib/tc-docker/update-status` is written on every run that gets past the
lock, with `tc_state_write` (root-only directory 0700, file 0600, replaced
whole). **This format is the contract with the monitor that reads it**
(`Docker - Image Updates Not Applied [Lin]`). Lines starting with `#` are
comments. Fields are separated by one tab; none is empty (`-` for none) and
none holds a tab or newline.

    updater  <version>  <run epoch>  <window configured>  <outcome>
    project  <name>  <checked epoch>  <result>  <reason>  <windows waiting>  <window id>

- `updater`: one line. `version` is the updater's `TC_UPDATE_VERSION`. `run
  epoch` is when the run started (seconds since 1970). `window configured` is
  `yes` when `/etc/tc-docker/update-window` holds a valid window, otherwise
  `no`. `outcome` is `no window configured`, `outside window` or `ran`.
- `project`: one line per Compose project seen in the last run that ran
  (`outcome` `ran`; a run that does not look at projects leaves the project
  lines of the last one that did). `result` is one of:
  - `current`: nothing is behind (or a newer build is not old enough yet)
  - `updated`: updated and verified
  - `skipped`: left alone; the reason says why (policy, hook, dump, window
    margin, registry unreadable, an earlier failure in the run)
  - `rolled back`: the update failed verification and the old images are running
  - `rollback failed`: the update failed and rolling back did not verify either;
    a person must look
  `reason` is plain printable text, at most 300 characters. `windows waiting`
  is how many update windows (counting the one in progress) a project has
  been behind its tag and old enough without being updated; it is 0 for
  `current` and `updated`. `window id` is `YYYYMMDD@N` (the date the window
  started and its line in the window file) of the last window counted, or `-`.
  Only runs inside a window count windows; a manual run changes neither.

A dry run writes nothing. A manual run (`usrRunNow` `Yes`) writes the file the
way a timer run does, with outcome `ran`.

Each run also prints one line per project, `project <name>: <result> - <reason>`,
to the journal (`journalctl -u tc-docker-update`).

## Manual runs and a first run on a host

`usrRunNow` runs the updater from the component, ignoring the window and the
margin. Datto stops the component after 3600 seconds, so a manual run starts no
new project once 2400 seconds have passed; the projects it did not start are
named, as skipped, in its output and the status:

- `Dry run` shows what it would update and why not, per project, and changes,
  writes and records nothing (apart from its registry cache). Run it first on
  every host.
- `Yes` updates now. It is the answer to the first gap below.

On the host: `tc-docker-update --dry-run` and `tc-docker-update --run-now`.

## Installing it in Datto

Automation → Components → New Component.

| Field | Value |
|---|---|
| Name | Docker - Configure Image Updates [Lin] |
| Description | Installs an hourly updater that applies newer builds of the tags a Docker Compose project already uses, only inside a maintenance window, checks each project afterwards and rolls back a worse one. |
| Category | **Scripts** |
| Script type | Bash |
| Target OS | Linux |
| Level | Not standardised yet; decide at save time (`component.json` carries 5, as the other Docker Scripts components; the Docker monitors use 4) |
| Timeout | 3600 seconds (a `Yes` run updates projects one after the other) |
| Attachments | None |

Paste the whole of `docker-configure-image-updates-lin.sh` as the script body,
then add the input variables below. Nothing customer-specific is hardcoded.

## Input variables

| Name | Type | Default | Safe range / notes |
|---|---|---|---|
| `usrMode` | Selection | Apply | `Report` says what it would change and changes nothing |
| `usrWindow` | String | blank | `DAYS HH:MM-HH:MM TIMEZONE`, several separated by `;`. Blank leaves `/etc/tc-docker/update-window` alone. Invalid: exit 2 |
| `usrMinAgeDays` | String | 7 | 0-365. A newer build must be this old. Overridden per project by `tc.update.min-age-days` |
| `usrRollbackKeepDays` | String | 7 | 1-90 |
| `usrDumpsKept` | String | 3 | 1-30, per database |
| `usrMarginMinutes` | String | 20 | 0-240 |
| `usrSettleSeconds` | String | 30 | 1-600 |
| `usrRunNow` | Selection | No | `Dry run`, or `Yes` (updates now, whatever the window says) |

The numbers are written to `/etc/default/tc-docker-update` and checked again by
the updater, which refuses a value out of range and does nothing.

## How to tell it worked

`Apply` prints one line per thing it wrote, ending `Docker image updates: done`;
a second `Apply` says `already as it should be` for every one:

    /usr/local/sbin/tc-docker-update: written.
    /etc/default/tc-docker-update: written.
    Timer: installed tc-docker-update.service and .timer (hourly, only while Docker is running).
    /etc/tc-docker/update-window: written.

On the host, `systemctl status tc-docker-update.timer` is active, and each
hourly run leaves one line per project in the journal (`journalctl -u
tc-docker-update`):

    tc-docker-update version 2
    Inside the update window, 93 minutes left.
    project shop: updated - services changed: web
    project blog: current - up to date
    project wiki: skipped - a container is labelled tc.update=manual

Outside the window it prints nothing but its version, and the status file's
`updater` line says `outside window`. With no window it says `No window
configured` and records `no window configured`: that is a host nobody has set a
window for, which the monitor for the status file alerts on.

## Exit codes (the component)

| Code | Meaning |
|---|---|
| 0 | Done, or nothing to do (also: Docker is not installed) |
| 1 | A write or systemctl call failed, or the updater run by `usrRunNow` exited 1 (a project was rolled back, or the run failed) |
| 2 | An input variable is invalid; nothing was changed |
| 3 | Left as it was: no systemd, the snap package, or `usrRunNow` with Docker stopped or not answering |

The updater itself exits 0 when it is done, outside the window, with Docker
stopped or while another run holds the lock; 1 when a project was rolled back or
its rollback failed, or the run itself failed.

## Known gaps

- **A security fix can take up to two weeks to arrive.** With a seven-day
  minimum age and a weekly window, a fix has to be seven days old and then wait
  for a window. The manual run mode (`usrRunNow` `Yes`) is the answer.
- **An unattended failure relies on the alert reaching a person.** Alert routing
  for the Docker monitors has not been verified end to end. The monitor for the
  updater's status file is a separate component and is not part of this one.
- **Rollback does not undo data changes.** See *Updating one project*.
- **Compose only.** Containers started with `docker run`, and Podman, are not
  handled: they are named and left alone.
- **The service checks cannot see a missing DNS record or an expired
  certificate.** They ask the host's own containers, and the local reverse proxy
  by hostname, so a route can pass while its name does not resolve from outside.
  A passed verification means "the services answer from this host".
- A project's data that is not in a recognised database is not dumped.
- `docker compose up -d` starts every service of the project that is not
  running, including one someone stopped on purpose. A project like that
  should be labelled `tc.update=manual`.
- It does not parse a reverse proxy's log as a health signal: a proxy that keeps
  renewing certificates for hostnames whose service was removed logs noise that
  looks like an update failure.
- A pull or `up` error is shown as the last line of what Compose said (200
  characters); run the commands by hand in the project to see the rest.
- Compose is run again from the container labels: project name, working
  directory, config files and env files (`--env-file`, when the label is set).
  What the labels do not hold is not reproduced: `--profile` or
  `COMPOSE_PROFILES`, and variables exported in the shell that first ran
  `docker compose up`. A project that depends on those should be labelled
  `tc.update=manual` or use an `update` hook.
- `docker buildx` and `docker compose` (the plugins) must be installed; without
  them nothing is updated, and the reason is recorded.

## Shared code

The script carries blocks CI keeps identical in every component that has them:
`tc-docker running` (the installer and the updater), `tc-docker shared`,
`tc-docker state` and `tc-docker monitor state` (the updater's status and cache
files), `tc-docker registry` (shared with the Images monitor: what is behind,
and old enough), `tc-docker service checks` (shared with the Services monitor)
and `tc-docker window` (the window's syntax and clock, twice in this script: the
installer validates `usrWindow` with the code the updater runs).
