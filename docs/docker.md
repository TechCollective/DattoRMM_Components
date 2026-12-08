# Docker on Linux hosts: the components and how they fit

This guide is for a technician setting up or looking after a Linux host that
runs Docker. It explains what each of our ten Docker components does, how they
depend on each other, the order to set them up in, and what you should expect
to see once they are running.

It is an overview. **Each component's own README is the reference** for its
input variables, exit codes and edge cases, and it wins wherever this guide is
less exact. Links to all ten are in the next section.

## The ten components

| Component | Kind | What it is for |
|---|---|---|
| [Docker - Configure Host Maintenance [Lin]](../Scripts/docker-configure-host-maintenance-lin/) | Script | Creates the host's **expected-containers list** (once) and installs a **weekly prune** that cleans up what nothing uses |
| [Docker - Update Expected Containers [Lin]](../Scripts/docker-update-expected-containers-lin/) | Script | The one way to **look at or change** the expected list, the ignore patterns, and whether a person has **reviewed** the list |
| [Docker - Configure Daemon Limits [Lin]](../Scripts/docker-configure-daemon-limits-lin/) | Script | Adds **log rotation and build-cache limits** to Docker's `daemon.json` |
| [Docker - Configure Image Updates [Lin]](../Scripts/docker-configure-image-updates-lin/) | Script | Installs an **hourly updater** that applies newer builds of the tags a Compose project already uses, **only inside a maintenance window**, checks each project afterwards with the service checks and **rolls back** a worse one |
| [Docker - Containers Differ From Expected [Lin]](../Monitors/docker-containers-differ-from-expected-lin/) | Monitor | Alerts when an **expected container is stopped or gone**, a stopped container is **about to be pruned**, the list has **gone unreviewed**, or the host's prune is **out of date** |
| [Docker - Container Health and Resource Usage [Lin]](../Monitors/docker-container-health-and-resource-usage-lin/) | Monitor | Alerts on **unhealthy, restart-looping, out-of-memory, crashed or resource-hungry** containers |
| [Docker Images monitor [Lin]](../Monitors/docker-images-monitor-lin/) | Monitor | Alerts when a running container's **image is behind** what its tag now points to in the registry |
| [Docker - Services Not Responding [Lin]](../Monitors/docker-services-not-responding-lin/) | Monitor | Alerts when a running container's **published port, Traefik route or recognised database stops answering**; it works out what to check from what Docker says about each container |
| [Docker - Image Updates Not Applied [Lin]](../Monitors/docker-image-updates-not-applied-lin/) | Monitor | The **watcher for the image updater**: reads its status file and alerts when the host has **no update window**, a project's update **failed or was rolled back**, an update has **waited too many windows**, the updater's **timer is not active** or the updater is **too old**. Healthy where the updater is not installed; read-only |
| [Docker - Newer Image Versions Available [Lin]](../Monitors/docker-newer-image-versions-available-lin/) | Monitor | Reports containers on a pinned version tag or digest that have a **newer patch, minor or major version** in the registry, so a person can bump them; reports only unless set to alert. Independent of the others and never pulls |

The first four are scripts you run as jobs and the last six are monitors.

All ten are safe to target at every Linux device: on a host without Docker
they exit 0 and change nothing.

## How they fit together

The core idea is a per-host **expected-containers list**: the containers this
host is supposed to run. Host Maintenance creates it, a person reviews it
using Update Expected Containers, the weekly prune protects what is on it, and
the Containers Differ From Expected monitor compares the host against it.

```mermaid
flowchart LR
    HM["Configure Host Maintenance<br/>(script, run once, then after updates)"]
    UE["Update Expected Containers<br/>(script, run by a person)"]
    DL["Configure Daemon Limits<br/>(script, run once)"]
    P["Weekly prune<br/>/usr/local/sbin/tc-docker-prune<br/>(systemd timer on the host)"]
    L[("/etc/tc-docker/<br/>expected-containers, ignore, reviewed")]
    R[("/var/lib/tc-docker/<br/>pending-removal + monitor state")]
    DJ[("/etc/docker/daemon.json")]
    CD["Containers Differ From Expected<br/>(monitor)"]
    HR["Health and Resource Usage<br/>(monitor)"]
    IM["Images monitor<br/>(monitor)"]

    HM -- "creates once" --> L
    HM -- "installs" --> P
    UE -- "changes, confirms review" --> L
    P -- "reads" --> L
    P -- "records waiting containers" --> R
    CD -- "reads" --> L
    CD -- "reads" --> R
    CD -- "checks prune version" --> P
    DL -- "adds missing limits" --> DJ
    HR -- "own state" --> R
    IM -- "own cache" --> R
```

Daemon Limits, the Health monitor and the Images monitor are independent: each
is useful on its own and none reads the expected list. Host Maintenance,
Update Expected Containers and the Containers Differ From Expected monitor are
one system and are meant to be deployed together.

### What lives on the host

| Path | Written by | What it is |
|---|---|---|
| `/etc/tc-docker/expected-containers` | Host Maintenance (once), then Update Expected Containers | One key per line: `compose:<project>/<service>` or `name:<container>` |
| `/etc/tc-docker/ignore` | Same | Regular expressions for containers that are **not something we monitor on this host**: ones that come and go (CI jobs, for example), run-once helpers, containers that only hold data. They never count as unexpected, and [Docker - Services Not Responding [Lin]](../Monitors/docker-services-not-responding-lin/) neither checks nor names them (its `usrUseIgnoreList` turns that off for a host) |
| `/etc/tc-docker/reviewed` | Update Expected Containers (Confirm reviewed) | Proof that a person checked the list. **Until it exists the prune removes no container and no image** |
| `/usr/local/sbin/tc-docker-prune` | Host Maintenance | The prune script. Its first line of output is its version |
| `/etc/default/tc-docker-prune` | Host Maintenance | The prune's settings (age and grace period). Read as text, never executed |
| `/etc/systemd/system/tc-docker-prune.service` and `.timer` | Host Maintenance | Runs the prune on schedule, only while Docker is already running |
| `/var/lib/tc-docker/pending-removal` | The prune | Stopped containers the prune has recorded and will remove after the grace period |
| `/var/lib/tc-docker/` (other files) | The three monitors | Each monitor's own state: first-seen times, restart baselines, registry cache |
| `/usr/local/sbin/tc-docker-update`, `/etc/default/tc-docker-update` | Configure Image Updates | The image updater (its first line of output is its version) and its settings |
| `/etc/systemd/system/tc-docker-update.service` and `.timer` | Configure Image Updates | Runs the updater hourly, only while Docker is already running |
| `/etc/tc-docker/update-window` | Configure Image Updates (from `usrWindow`) | When updates may be applied. With no window the updater changes nothing |
| `/etc/tc-docker/hooks/<project>/` | A person | Optional `pre-update`, `update` and `post-update` scripts for one project; run only when root-only |
| `/var/lib/tc-docker/update-status` | The updater | Per project: the last attempt, what happened and why (the format is in its README) |
| `/var/backups/tc-docker/<project>/` | The updater | Database dumps taken before an update, root-only |
| `/etc/docker/daemon.json` | Daemon Limits | Docker's own settings; only missing keys are added, with a backup |

Everything under `/var/lib/tc-docker` is root-only. The Health and Images
monitors used `/var/lib/tc-docker-monitor` before; they read their old file
once and leave the old folder alone, so you can delete it by hand later.

## Rules every component follows

- **Nothing ever starts a stopped Docker.** If someone stopped Docker on
  purpose, the scripts, the prune and the monitors leave it stopped. They ask
  systemd first and run no docker command while `docker.service` is stopped.
- **Nothing restarts Docker.** A `daemon.json` change waits for the next
  restart or reboot, and the output says `RESTART PENDING`.
- **Nothing is deleted on a host until a person reviews its list.** Before
  review, the prune only clears unused networks and build cache.
- **A stopped container is never removed without warning.** After review the
  prune first records it as waiting, the monitor reports it with the date it
  will go, and the prune removes it only on a later run, at least the grace
  period after recording it.
- **Never removed:** volumes, tagged images, containers on the list,
  containers with restart policy `always` or `unless-stopped`, and anything
  labelled `tc.keep`.
- **"Docker did not answer" is never read as "no containers."** If Docker does
  not return its container list, the prune removes nothing and the monitors
  alert.
- **Monitors always say something.** Every run prints exactly one result
  block, and an unexpected failure still produces an alert with text in it.

## Setting it up in Datto RMM

The fleet setup is one device filter, one weekly job and one monitoring
policy, plus a one-time review on each host. Roll it out to one internal
Docker host first, then one client device, then everyone.

### 1. Put the components in Datto

Create or update all ten components from this repo; each README's
*Installing it in Datto* section has the name, category, description, timeout
and input variables. Record the UID Datto assigns to each one, by pull request
(see [`tools/README.md`](../tools/README.md)).

The Health monitor replaces the old `Docker Monitor [LIN]`. Untarget the old
one when the new one goes live; do not run both.

### 2. Device filter: All Linux Docker

Create a device filter named **All Linux Docker** with three criteria, all of
which must match:

| Field | Condition | Value |
|---|---|---|
| Software Package | contains | `docker` |
| Operating System | contains | `Linux` |
| Device Type | contains | `server` |

The job and the policy below both target this filter. When you first create
it, compare its device list with the Docker hosts you know of:

- Docker is found through the device's software audit (packages such as
  `docker-ce` or `docker.io`). A host whose Docker was installed some other
  way, or whose audit is out of date, is missed.
- A Linux machine that Datto classes as a desktop or laptop is left out by
  the device type criterion, even if it runs Docker.

Every component is also safe on a host the filter catches by mistake: with no
Docker daemon they exit 0 and change nothing.

### 3. Weekly job: Docker host maintenance

Create a job that targets **All Linux Docker**, runs **weekly**, and runs these
two components in this order:

| Order | Component | Variables |
|---|---|---|
| 1 | [Docker - Configure Host Maintenance [Lin]](../Scripts/docker-configure-host-maintenance-lin/) | Defaults (`usrMode` Apply, prune Sunday 04:00 host time, 168 hours old, 144 hours' grace, Prune now No) |
| 2 | [Docker - Configure Daemon Limits [Lin]](../Scripts/docker-configure-daemon-limits-lin/) | Defaults (`usrMode` Apply, 10 MB × 3 log files per container, build cache 100 GB max and 20 GB reserved) |

Suggested post-condition on Daemon Limits: warn when the output contains
`RESTART PENDING`, fail when it contains `DAEMON WILL NOT START`.

Running it every week is safe, and it is what keeps the fleet in step:

- **A new Docker host is set up automatically.** The first run creates its
  expected list (not reviewed, so nothing is deleted yet) and installs the
  prune.
- **An updated prune reaches every host within a week**, because Host
  Maintenance replaces the installed prune whenever it differs.
- **Nothing is redone.** Host Maintenance never rewrites a list that exists,
  and Daemon Limits only adds settings that are missing and never changes one
  someone set.
- **Docker is never started or restarted.** A `daemon.json` change waits for
  Docker's next restart or a reboot (`RESTART PENDING`).

The first time, run the job by hand on one internal host with `usrMode` =
`Report` on both components. That changes nothing and prints the list Host
Maintenance would create and what Daemon Limits would add. Read it, then let
the weekly job run in Apply mode.

### 4. Monitoring policy: Docker Policy

Create a monitoring policy named **Docker Policy**, targeting **All Linux
Docker**, with these three component monitors, all with their default
variables:

| Monitor | Runs every | Notes |
|---|---|---|
| [Docker - Container Health and Resource Usage [Lin]](../Monitors/docker-container-health-and-resource-usage-lin/) | 5 minutes | A CPU or memory breach alerts after 2 runs in a row (about 10 minutes); unhealthy, restart-looping, out-of-memory and crashed containers alert on the first run that sees them |
| [Docker - Containers Differ From Expected [Lin]](../Monitors/docker-containers-differ-from-expected-lin/) | 30 minutes | Needs the expected list the weekly job creates |
| [Docker Images monitor [Lin]](../Monitors/docker-images-monitor-lin/) | 5 minutes | Registry answers are cached for 12 hours, so a short interval does not add registry traffic. Needs the `docker-buildx-plugin` package on the host |
| [Docker - Services Not Responding [Lin]](../Monitors/docker-services-not-responding-lin/) | Monitor | Alerts when a running container's **published port, Traefik route or recognised database stops answering**; it works out what to check from what Docker says about each container |

All three have a 120-second timeout.

**Run the weekly job once before turning the policy on**, or turn it on with
the Containers Differ From Expected monitor's `usrStalePruneAction` set to
`Warn` for the first week. That monitor alerts on a host whose installed prune
is older than it accepts, which is every host the job has not reached yet.

### 5. Review each host's list, once

The weekly job creates each host's list **not reviewed**, and until someone
reviews it the prune deletes no containers or images on that host. The
Containers Differ From Expected monitor names an unreviewed list in its status
and alerts once it has waited 14 days.

To review, run **Docker - Update Expected Containers [Lin]** as a quick job on
the host:

1. `usrAction` = **Show**. It lists the expected containers and compares them
   with what is on the host.
2. **Remove** anything that has been retired. A stopped container left on the
   list is kept forever.
3. **Add** anything missing, or **Add ignore** for containers that come and go
   (for example `^name:runner-` for GitLab CI jobs).
4. **Confirm reviewed**, with `usrItems` set to your name and the ticket
   number.

From then on the prune may remove stopped, unprotected containers (after the
wait) and old untagged images on that host. After the review, Update Expected
Containers is only needed when something changes: see
[Changing things later](#changing-things-later).

### 6. Image updates, per host and optional

[Docker - Configure Image Updates [Lin]](../Scripts/docker-configure-image-updates-lin/)
is not part of the weekly job: run it on a host when you want its Compose
projects kept up to date unattended. It installs an hourly updater that does
what a technician did by hand after the Images monitor alerted (pull, then
`up -d`, in each project), but only inside the host's **maintenance window**
(`/etc/tc-docker/update-window`, written from its `usrWindow` variable), and
only a newer build of the tag a project already uses: it never edits a tag or a
Compose file. After each project it runs the same service checks as the
Services monitor, compared with how they were before, and rolls the project
back when one that passed now fails.

- **No window means no updates.** The updater records `no window configured`
  and changes nothing; it never invents a window.
- **Order of a first rollout:** run it as `Report`, then `Apply` with
  `usrRunNow` set to `Dry run`, on one internal host, read what it says it
  would update and why not, then let it run one real window there, and only
  then widen.
- A project that needs something the standard steps do not do (a one-off
  procedure) gets hook scripts in `/etc/tc-docker/hooks/<project>/`; a
  project that must never update on its own gets the label `tc.update=manual`.
- The Images monitor stays as the safety net: anything still behind after a
  window is an alert for a person. A moving-name tag (`latest`) and a database
  on one are never updated unless labelled, and a database is dumped first.
- It writes `/var/lib/tc-docker/update-status`, per project; the format is
  in its README.
- **Pair it with [Docker - Image Updates Not Applied [Lin]](../Monitors/docker-image-updates-not-applied-lin/).**
  That monitor reads the status file and alerts when the updater is not doing
  its job: a host with no window (which the updater itself only records), a
  project that failed or was rolled back, one that has waited through more
  than `usrMaxWaitingWindows` windows (3 by default), an inactive timer, or an
  updater older than `usrMinUpdaterVersion`. It is healthy where the updater is
  not installed, so it can be targeted at every Docker host; it never runs the
  updater or changes anything.

## What to expect day to day

### The weekly prune

Each Sunday (by default) the prune runs on the host. Its output is in the
host's journal (`journalctl -u tc-docker-prune.service`). Expect it to:

- clear unused networks and build cache older than 7 days;
- once the list is reviewed: record stopped containers that nothing protects
  and that have been stopped for 7 days, remove ones it recorded at least 6
  days earlier and that are still stopped, and remove untagged images over 7
  days old that no container uses;
- keep everything else, and list what it kept and why.

With the defaults, a container that stops and stays stopped is removed about
two weeks later: one week to become old enough, then recorded, then removed at
the next weekly run. The monitor names it, with its removal date, the whole
time it is waiting.

If Docker is stopped when the timer fires, the prune does not run that week.
It is not made up later.

### Alerts and what to do about them

From **Docker - Containers Differ From Expected [Lin]**:

| The alert says | What it means | What to do |
|---|---|---|
| `... stopped (name:x)` or `... missing (compose:p/s)` | An expected container is not running, or no longer exists | Start or redeploy it. If it was retired on purpose, **Remove** it from the list |
| `Docker is stopped ...; its expected containers are not running` | `docker.service` is stopped on a host with expected containers | If that was on purpose, it clears when Docker starts. Otherwise `systemctl start docker` |
| `N stopped container(s) will be removed by the prune (name:x from <date>)` | The prune has recorded a stopped container and will remove it on that date | To keep it: **Add** it to the list and start it. If it is stopped on purpose: **Add ignore** it (see [Run-once Compose helpers](#run-once-compose-helpers)). To let it go: do nothing |
| `list NOT REVIEWED for N days` | Nobody has confirmed this host's list | Do step 5 above. While it is unreviewed, stopped or missing containers do not alert on their own |
| `prune on this host is version N, older than M` | The host's installed prune is out of date | Run Configure Host Maintenance on the host again |
| `unlisted (name:x)` | A container has been running for over 24 hours and is not on the list (a warning by default, not an alert) | If it belongs there, **Add** it; if it churns, **Add ignore**; otherwise find out where it came from |
| `with unreadable Compose labels` | A container's Compose labels are not plain names, so it cannot be listed and is never pruned | Find out where it came from |
| `Check could not run: Docker did not answer within 40 seconds` or `... did not return its container list` | Docker is up but not answering properly | Look at `systemctl status docker` and `journalctl -u docker` on the host |

From **Docker - Container Health and Resource Usage [Lin]**: a container
reported unhealthy by its healthcheck, restarting 3 or more times between runs,
killed for running out of memory, or exiting with an error in the last hour;
or over 90% of its own CPU allowance or memory limit for 2 runs in a row. The
diagnostic lists every running container with its numbers. A container stopped
with `docker stop` is named but does not alert, by default.

From **Docker Images monitor [Lin]**: a container whose tag has moved on in
the registry and whose new image is at least 7 days old (containers on pinned
versions are reported, not alerted), or a registry that has not answered for
7 days (usually a broken `docker login` for root, or permanent rate limiting).
It never pulls an image.

### Run-once Compose helpers

Many Compose stacks have containers that run once during `docker compose up`
and then stay stopped: they copy data into a volume, write a config file or
run a database migration. They have no restart policy, so after review the
prune records them and the monitor alerts that they will be removed.

Do not **Add** them. A stopped container on a reviewed list alerts on every
run. Their exit code does not help either: a helper that idles after its work
is killed at shutdown and shows 137, like a service that died.

- **Add ignore** a pattern that names only the helper services, for example
  `^compose:shop/(init-data|migrate)$`. The alert stops, the real services
  stay covered, and the pattern still matches after the next deploy. The
  prune still removes the helpers, which is harmless: it never touches
  volumes, and the next `docker compose up` recreates them.
- To keep the containers as well, label them `tc.keep`, for example in a
  `docker-compose.override.yml`. The prune leaves them and the monitor does
  not report them.

### When Docker is stopped on purpose

Stopping Docker for maintenance is fine. The prune skips that week, the
Health and Images monitors report "Docker is stopped" as healthy, and the
Containers Differ From Expected monitor alerts only if the host has expected
containers (they are not running, after all). Nothing starts Docker again
behind your back.

## Changing things later

| Situation | Run |
|---|---|
| A new app is deployed and belongs on the host | Update Expected Containers, **Add** |
| A container or Compose service was retired | Update Expected Containers, **Remove** |
| A host was rebuilt and what runs now is right | Update Expected Containers, **Show**, then **Accept current** |
| A CI or test host keeps reporting short-lived containers | Update Expected Containers, **Add ignore** |
| You want a different prune schedule, age or grace period | Change `usrPruneSchedule`, `usrPruneOlderThanHours` or `usrPruneGraceHours` in the weekly job. The most recent run of Host Maintenance sets them on the host, so a quick job with other values is undone by the next weekly run. For a few hosts that need their own values, give them their own job and keep them out of the weekly one |
| You want to prune now rather than wait for Sunday | A quick job: Configure Host Maintenance with `usrPruneNow` = `Yes` and the same prune settings as the weekly job |
| You want to stop pruning containers on a host | Delete `/etc/tc-docker/reviewed`. The prune goes back to removing nothing but networks and build cache, and clears its waiting list |
| A component was updated in this repo | Paste the new version into Datto. The weekly job replaces each host's prune within a week; run the job by hand to do it sooner |

The expected list can also be edited by hand over SSH; nothing overwrites it.
Update Expected Containers is preferred because Datto's job history records
who changed what.

## Rolling out a new version

1. Update the components in Datto from this repo (see each README's
   *Installing it in Datto*). Record the UID Datto assigns, by pull request.
2. **Let the weekly job reach every Docker host before updating the
   Containers Differ From Expected monitor**, or run the job by hand first.
   The monitor flags a host whose installed prune is older than it accepts,
   and alerts by default. Alternatively, set the monitor's
   `usrStalePruneAction` to `Warn` in Docker Policy until the job has run.
3. After updating the Images monitor, check one run on a host in Docker
   Policy: its input variables were renamed with a `usr` prefix in version 3,
   and the old names are only read as a fallback.

## Where to look on a host

    cat /etc/tc-docker/expected-containers
    cat /etc/tc-docker/reviewed                # absent: not reviewed yet
    cat /var/lib/tc-docker/pending-removal     # containers waiting to be removed
    systemctl list-timers tc-docker-prune.timer
    journalctl -u tc-docker-prune.service      # what each prune removed and kept
    sudo /usr/local/sbin/tc-docker-prune       # run the prune by hand

## For people changing the code

The components share code: blocks marked `# >>> tc-docker ...` must be
byte-identical in every copy, and CI's "Shared blocks match" check fails a pull
request when they are not. Change every copy together. Each component has a
`test.json` that CI runs on a real Docker host for every pull request; see
[`tools/test-harness/README.md`](../tools/test-harness/README.md) and
[`CONTRIBUTING.md`](../CONTRIBUTING.md).
