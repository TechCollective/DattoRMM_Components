# Docker - Update Expected Containers [Lin]

A Datto RMM script component for Linux Docker hosts. It shows, or changes, a
host's **expected-containers list**, its **ignore patterns** and its **review
state**. It is the one supported way to change any of them.

> **Status: Not Validated.** Written 2026-11-09; version 2 adds Confirm
> reviewed on 2026-11-10; version 3 (2026-11-13) reads container labels so
> that a hostile one cannot forge a container, and refuses to act when Docker
> does not return its container list. Every action, and refusal of bad input,
> passed the repo's Linux Tier 1 harness against a live Docker 29 daemon in a
> sandbox. Version 1 ran through a Datto agent; version 3 has not.
>
> - **Version 4** (2026-11-16) changes only Show's `STOPPED, UNLISTED` line, to
>   match the prune in Host Maintenance version 9, which records a stopped
>   container first and removes it only after a wait: Show now says whether the
>   container is **waiting** (and from when the prune can remove it) or **not
>   yet recorded**. Run against a live Docker 29 daemon in a sandbox through
>   the Tier 1 harness; not yet through a Datto agent.
> - **Version 5** (2026-11-17) never starts a stopped Docker. Versions 1 to 4
>   ran `docker info` first on every run, and on a host where `docker.socket`
>   listens while `docker.service` is stopped, that started Docker again (and
>   every container with a `restart: always` policy with it). It now asks
>   systemd first, the way Host Maintenance and the monitors do, and runs no
>   docker command when Docker is stopped: see
>   [When Docker is not running](#when-docker-is-not-running). Add with a bare
>   name now refuses (exit 3) when Docker is stopped or does not answer,
>   instead of guessing `name:…`. The usual system directories are appended to
>   `PATH`, as in the monitors. Run in a sandbox through the Tier 1 harness
>   against a live Docker 29 daemon, with systemd's answers simulated (the
>   sandbox has no systemd); the stopped-Docker steps have not yet run on a
>   real systemd host, and nothing has run through a Datto agent.
> - **Version 6** (2026-11-17) moves code and changes no behaviour. Show now
>   reads the prune's `/var/lib/tc-docker/pending-removal` with
>   `tc_pending_lines`, a function in the block the Docker components share
>   (`tc-docker shared`), which the prune and the monitor use too, instead of
>   a parser of its own; and the first line of the `tc-docker running` block
>   says it is identical in every tc-docker component. Versions 5 and 6 were
>   run side by side on the same 33 pending-removal files (well formed, and
>   malformed in each way the parser checks) with a stand-in `docker`, under
>   gawk, mawk 1.3.4 and busybox awk: Show printed the same every time. Where
>   `awk` is mawk 1.3.3 (the default on Debian 10, Ubuntu 18.04 and older)
>   there is one difference, and it is a repair: for a record dated
>   2038-01-19 or later (which the prune cannot write before then, so today
>   only a hand edit puts one there), version 5 printed an empty date and
>   version 6 prints the date. The Tier 1 test passed against a live Docker
>   29 daemon in a sandbox, with systemd's answers simulated for the
>   stopped-Docker steps, as for version 5; those steps have not run on a
>   real systemd host, and nothing has run through a Datto agent.
> - **Version 8** (2026-11-30) changes only Show (#139). A stopped container
>   the list doesn't protect that matches an ignore pattern is now shown as
>   `STOPPED, ignored`, saying the monitor does not alert on it; it was shown
>   as `STOPPED, UNLISTED ... Add it to keep it`, which disagreed with the
>   monitor. The prune stage on the line is unchanged, and so is every other
>   action. Covered by the Tier 1 test, which runs in CI; not through a
>   Datto agent.
> - **Version 7** (2026-11-17) changes comments only. The script's header
>   comment is short (what it is, what it changes, the exit codes) and points
>   to this README; everything it said is here. Every line of code is the
>   same as version 6's. The Tier 1 test passed in the same sandbox, with
>   systemd's answers simulated; nothing has run through a Datto agent.

## What it does

Two files on the host drive the Docker components:

| File | What it holds | Who reads it |
|---|---|---|
| `/etc/tc-docker/expected-containers` | The containers this host is expected to run, one key per line | The weekly prune, which never removes a stopped container on the list. The monitor, which alerts when one is stopped or gone. |
| `/etc/tc-docker/ignore` | Extended regular expressions matched against a container's key | The monitor, which never reports a match as unlisted |
| `/etc/tc-docker/reviewed` | When the list was confirmed, and an optional note | The weekly prune, which removes no containers or images until this file exists. The monitor, which reports a host without it. |

[`Docker - Configure Host Maintenance [Lin]`](../docker-configure-host-maintenance-lin/)
creates both files once, from what is running at the time, and never changes
them again. This component changes them, so every change is a Datto job, with
its time, its author and its output on record.

Log rotation and build-cache limits in Docker's `daemon.json` are a separate
component,
[`Docker - Configure Daemon Limits [Lin]`](../docker-configure-daemon-limits-lin/)
(part of Host Maintenance up to its version 14). It reads none of these files.

A key identifies a container:

| Key | Used for |
|---|---|
| `compose:<project>/<service>` | A Docker Compose service. Survives the container being recreated or scaled. |
| `name:<container name>` | Any other container |

It **changes no container**. It writes only the three files above. When it
changes one, the previous version is kept as `<file>.prev`.

### Actions (`usrAction`)

| Action | What it does |
|---|---|
| **Show** (default) | Changes nothing. Prints both lists and the review state, then compares them with the host now. See the Show details below. |
| **Confirm reviewed** | Records that a person has checked the list, with the date and an optional note from `usrItems`. **The weekly prune removes no containers and no images on a host until this has been run once.** It refuses, with exit 3, if the host has no list yet. |
| **Accept current** | Replaces the list with every container present now, running or stopped. Containers matching an ignore pattern, Compose one-offs, `--rm` containers and containers with unreadable Compose labels (named in the output) are left out. Use it after a deliberate change, when the host's current state is correct. It refuses, with exit 3, to replace a non-empty list with an empty one; use Remove if that is really intended. |
| **Add** | Adds the entries in `usrItems`. A bare container name becomes that container's key: `compose:…` if it is a Compose service, otherwise `name:…`. When Docker is stopped, does not answer, or does not return its container list, or the container's Compose labels are unreadable, a bare name is refused with exit 3 rather than guessed, and nothing is added. Keys (`name:…`, `compose:…`) need no daemon. |
| **Remove** | Removes the entries in `usrItems`, for a container that was retired on purpose. A bare name is matched to its container's key as for Add; when Docker is stopped or does not answer, it is taken as `name:…` and the output says so. |
| **Add ignore** / **Remove ignore** | The same, for patterns in the ignore file. For example, `^name:runner-` keeps GitLab CI job containers out of the monitor. |

Every action except Show ends by running Show, so the output always says
where the host now stands.

A container's labels are untrusted: a container inherits them from its image.
They are read JSON-encoded, so a tab or newline in a label cannot add a field
or a container to what this component sees. A container whose Compose labels
are set but are not plain names (letters, digits, `_`, `.`, `-`) has no key:
it is shown as `UNREADABLE` by container name and short id, never by the label,
and can never be on the list.

When `docker info` answers but `docker ps` or `docker inspect` fails three
times, the actions that need the container list (Accept current, Add with a
bare name) change nothing and exit 3. "Docker did not answer" is never read
as "no containers".

### When Docker is not running

It never starts a stopped Docker. On most installs `docker.socket` keeps
listening while `docker.service` is stopped, and **any** docker command
(`docker info`, `docker ps`) starts Docker again, along with every container
whose restart policy is `always`. So where systemd manages `docker.service`,
the component asks systemd first, and when systemd says the service is not
active it runs no docker command at all. Only when the service is active, or
systemd does not manage Docker, does it ask `docker info`. This is the same
check Host Maintenance, its prune, Daemon Limits and the monitors use (the
shared block `tc-docker running`).

| Docker is | Show | Accept current; Add with a bare name | Add with a key; Remove; Add ignore; Remove ignore; Confirm reviewed |
|---|---|---|---|
| Running | Lists, review state, comparison | Work as usual | Work as usual |
| **Stopped** (systemd says `docker.service` is not active) | Lists and review state, then `Docker is stopped (docker.service is inactive) and was left stopped: this component ran no docker command, so there is no comparison.` | Change nothing, exit 3 | Work as usual; a bare name given to Remove is taken as `name:…` |
| **Not answering** (`docker info` fails) | Lists and review state, then `The Docker daemon did not answer (docker info failed), so there is no comparison.` | Change nothing, exit 3 | Work as usual; a bare name given to Remove is taken as `name:…` |

To review a host whose Docker is stopped on purpose, use keys rather than bare
names, or start Docker first.

Whatever `PATH` the agent gives it, the usual system directories
(`/usr/local/sbin`, `/usr/local/bin`, `/usr/sbin`, `/usr/bin`, `/sbin`,
`/bin`, `/snap/bin`) are appended, never prepended, so a docker client
installed in any of them is found, as in the monitors.

### Show details

| Shown as | Meaning |
|---|---|
| `running` | An expected entry with a running container |
| `STOPPED` | An expected entry whose container exists but isn't running |
| `MISSING` | An expected entry with no container at all |
| `UNLISTED` | A running container not on the list |
| `ignored` | A running container matching an ignore pattern |
| `STOPPED, UNLISTED` | A stopped container the list doesn't protect (and no restart policy or `tc.keep` label does). After review the prune records it once it has been stopped `OLDER_THAN_HOURS`, and removes it `GRACE_HOURS` after that; Show says which stage it is at, below. Add it and start it to keep it; if it is stopped on purpose, Add ignore it. |
| `STOPPED, ignored` | The same, for a container matching an ignore pattern: the monitor does not alert on it, and the prune removes it at the same stages. |
| `UNREADABLE` | A container, running or stopped, whose Compose labels are not plain names. Shown as its container name and short id. It cannot be listed, and the prune never removes it. Find out where it came from. |

The `STOPPED, UNLISTED` line reads the prune's record,
`/var/lib/tc-docker/pending-removal`, and its settings,
`/etc/default/tc-docker-prune`:

| Line ends with | Meaning |
|---|---|
| `nothing is removed until the list is reviewed; ...` | The list is not reviewed, so the prune removes nothing yet. |
| `WAITING: recorded for removal <time>; the prune can remove it from <time>` | The prune has recorded it. The first run on or after the second time removes it, if it is still stopped and unprotected then. |
| `not yet recorded for removal: the prune records it once it has been stopped <n>h, then removes it <m>h later` | Reviewed, but the prune has not recorded it yet: it has not been stopped long enough, or no prune has run since. |

A line of the record that is not well formed is not trusted: that container
shows as not yet recorded. A missing record means nothing is waiting.

If Docker is stopped, does not answer, or does not return its container
list, Show prints the lists and the review state, says there is no
comparison, and does not change the exit code of the action that ran before
it.

### Reviewing a new host

When Host Maintenance first reaches a server, it creates the list from every
container there, running or stopped, and marks it not reviewed. To review it:

1. Run **Show**.
2. **Remove** anything retired. A stopped container left on the list is kept
   for good.
3. **Add** anything missing, or **Add ignore** for containers that churn.
4. Run **Confirm reviewed**, with a note such as your name and the ticket
   number.

### Typical uses

| Situation | Run |
|---|---|
| The monitor says `unlisted (name:newapp)` and the app is meant to be there | Add, `usrItems` = `newapp` |
| The monitor says `missing (compose:shop/worker)` and that service was retired | Remove, `usrItems` = `compose:shop/worker` |
| A host was rebuilt or redeployed, and what runs now is right | Show first, then Accept current |
| A CI host keeps reporting job containers | Add ignore, `usrItems` = `^name:runner-` |
| The monitor says the list is not reviewed | Show, fix the list, then Confirm reviewed with `usrItems` = `your name, ticket number` |

## Installing it in Datto

Automation → Components → New Component, or import the `.cpt` from the latest
release.

| Field | Value |
|---|---|
| Name | `Docker - Update Expected Containers [Lin]` |
| Description | Shows or changes this host's Docker expected-containers list, ignore patterns and review state; changes no container. |
| Category | **Scripts** |
| Script type | Shell (Unix) |
| Target OS | Linux |
| Level | Not standardised yet; decide at save time (`component.json` carries 5) |
| Timeout | 120 seconds |
| Attachments | none |

## Input variables

| Name | Type | Default | Safe range / notes |
|---|---|---|---|
| `usrAction` | **Selection** | `Show` | Show, Confirm reviewed, Accept current, Add, Remove, Add ignore, Remove ignore |
| `usrItems` | String | *(empty)* | **Add and Remove:** container names, `name:<name>` or `compose:<project>/<service>`, separated by spaces or commas. Names must be valid Docker names. **The ignore actions:** extended regular expressions, separated by spaces only, because a regex may contain a comma. Each is checked before anything is written. **Confirm reviewed:** an optional note, up to 120 printable characters. |

No customer-specific value is hardcoded. An invalid value makes it refuse with
exit `2` and change nothing.

## Exit codes

| Code | Meaning |
|---|---|
| `0` | Done. Also returned when Docker is not installed. |
| `1` | Unexpected failure, such as a write failing. |
| `2` | An input variable is invalid. Nothing was changed. |
| `3` | Nothing was changed, because: Accept current or Add (with a bare name) needs Docker's container list and Docker is stopped (it is left stopped), does not answer, or did not return it; Accept current found no containers and the list is not empty; Add was given the bare name of a container whose Compose labels are unreadable; or Confirm reviewed was run on a host with no list yet. |

## How to tell it worked

    /etc/tc-docker/expected-containers: written (4 entries; previous version kept as /etc/tc-docker/expected-containers.prev).
      added:   name:newapp

    Expected list (/etc/tc-docker/expected-containers):
      compose:shop/web
      ...
    Compared with this host now:
      running  compose:shop/web
      STOPPED  name:legacy
      UNLISTED name:surprise
      STOPPED, UNLISTED  name:old-report  - WAITING: recorded for removal 2026-11-20 04:09 CST; the prune can remove it from 2026-11-26 04:09 CST; Add it to keep it
    Done.

## Test order

Never a customer first.

1. CI's "Component tests" check on the pull request (`test.json`, Tier 1).
2. Show on one internal Docker host, then one change.
3. Show on one client host, then one change.

## Known limits

- **A rewrite drops hand-written comments.** The component writes a fresh
  header each time. Comments added over SSH are lost on the next change; the
  previous version survives in `.prev`.
- **Only one `.prev` is kept.**
- **A review stays in force after later changes.** Changes made with this
  component are deliberate, so they don't reset the review. To withdraw a
  review, delete `/etc/tc-docker/reviewed` on the host.
- **It doesn't check that a name you add exists.** Adding a container that
  isn't deployed yet is allowed on purpose. The monitor reports it as missing
  until it runs.
- **Show on its own exits 0 when Docker is stopped, does not answer, or does
  not return its container list.** It says there is no comparison; the
  monitor is what alerts on it.
- **Its docker commands have no time limit of their own.** A daemon that
  accepts connections and never answers holds the run until the component's
  120 second timeout. The monitors stop their docker commands after 40
  seconds; this component does not yet.
- **Stopped is systemd's answer.** On a host where systemd does not manage
  Docker, there is no socket activation to avoid, and `docker info` is asked
  directly, as before.
- **Show reports the prune's record as it was at the last prune.** A
  container started and stopped again since still shows as waiting; the next
  prune drops its record and starts its wait again. The times are in the
  host's time zone, and `GRACE_HOURS` is read from the settings file, so a
  value the prune refuses still shows a date.
- **An unreadable container cannot be ignored or listed.** Its key is made
  from its id, which changes when it is recreated. Fix the labels (or the
  image they come from) instead.
- It shares its container-identity code, and from version 6 its reading of
  the prune's `pending-removal` file, with Host Maintenance (twice: the
  component and the prune script it installs) and the monitor, in a block
  marked `tc-docker shared`, and its "is Docker running" check with Host
  Maintenance, the prune, the three monitors and (from its version 1)
  [`Docker - Configure Daemon Limits [Lin]`](../docker-configure-daemon-limits-lin/),
  in a block marked `tc-docker running`, seven copies in all. Every copy of a
  block must stay byte-identical; CI's
  "Shared blocks match" check fails the pull request when they are not.

## Open questions

- **Level** is not standardised. `component.json` carries 5, because it writes
  files as root that decide what the weekly prune keeps.
