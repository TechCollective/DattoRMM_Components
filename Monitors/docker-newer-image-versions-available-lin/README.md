# Docker - Newer Image Versions Available [Lin]

Linux Datto RMM monitor for hosts that run Docker. For each running container
on a version tag (`3.5`, `v7.6.0`, `16-alpine`) or a digest pin, it asks the
registry whether newer versions exist and reports them, so a person can decide
to bump the pin. It reports by default and alerts only when told to.

> **Status: Not Validated.** Written against the issue that asked for it and
> run only by its own test (a local test registry in CI). Not yet run on a real
> host; never *Validated* in the same change that writes it.

## What it does

[Docker Images monitor [Lin]](../docker-images-monitor-lin/) answers "has the
image behind my tag changed". That is blind to a pinned tag: a container on
`db:12.2` is current for as long as `12.2` stands still, however far behind the
project's releases it has fallen. This monitor answers the other question: is
there a newer **version**.

For every running container:

1. The image reference is read from the container (`name:tag`, `name@sha256:...`
   or both). A tag is parsed as a version, keeping its **shape**: a leading `v`,
   the number of parts (`3.5` against `3.5.1`) and any `-suffix` (`-alpine`).
2. The registry's `tags/list` endpoint is read for the repository (with the
   registry's token handshake and the host's own `docker login`), and only tags
   of the **same shape** are candidates: `16-alpine` is compared with
   `17-alpine`, never with `17` or `17-bookworm`; `3.5` never with `3.5.1`.
3. The newest candidate in each of three bands is reported, because they mean
   different work: a newer **patch** in the same minor, a newer **minor** in the
   same major, a newer **major**.
4. A **digest pin** (`name@sha256:...` with no tag) is matched to a tag through
   the image's `org.opencontainers.image.version` label: the registry is asked
   for that tag (as written, with a `v`, without one) and the tag whose digest
   is the pinned one is used, then compared like any tag.

Pre-releases (`-rc`, `-beta`, `-alpha`, `-dev`, `-nightly`) are never offered
to a stable tag: a suffix must match exactly, so `3.5.1` only sees tags with no
suffix. A running pre-release (`5.0.0-rc1`) sees tags with that same suffix.

A tag that is not a version (`latest`, `stable`, a date), a digest pin the
monitor cannot match to a tag, a registry that refuses or fails `tags/list`,
and a tag the registry does not list are **not comparable**. They are counted
and named in the status, never guessed at and never an alert.

It is **read-only**. It never pulls an image, never changes a tag, a container
or a Compose file, and never starts a stopped Docker. Its only network calls
are HTTPS requests to the image registries, sent with `curl`; its only writes
are its cache file (below) and a scratch directory it removes on every way out.

Per-host and per-container control:

| Label on the container | Effect |
|---|---|
| `tc.version.ignore=true` | The container is left out and counted as ignored. |
| `tc.version.max=<prefix>` | Nothing beyond that version prefix is offered. `12` holds a database on major 12: only 12.x versions are reported. `12.4` holds it to 12.4.x. |

A container inherits labels from its image, so an image can carry them too.
A container whose key (`name:<container>` or `compose:<project>/<service>`)
matches a pattern in the host's `/etc/tc-docker/ignore` is left out too, the
same file and the same matching [Docker - Services Not Responding
[Lin]](../docker-services-not-responding-lin/) uses. The file is read only when
it is a regular file owned by root; if the keys cannot be listed it is not
applied (the diagnostic says so). Ignored containers are counted as ignored.

### Why this is a monitor of its own

The Images monitor has a hard time budget and one job (digests behind a
registry tag), and its registry lookup is being reworked for a shared block.
This one has its own cadence (daily is plenty, where the Images monitor runs
every few minutes), its own time budget, its own cache and its own alert text,
and it does not make the Images monitor's existing checks slower or less
reliable. The cost is one more monitor per Docker host; that is the price of
not having a monitor that does two jobs badly. The Images monitor's script is
not touched.

### Why the version parsing is in bash

A monitor cannot take attachments and must not download code at run time, which
rules out any tool that is not already on the host. What was looked at:
`skopeo list-tags`, `crane ls` and `regctl tag ls` (list tags well, but are
separate installs that most hosts do not have, and they would still leave the
comparison to write); `docker buildx imagetools` (reads manifests, does not list
tags, which is why the Images monitor cannot do this); `docker search` (Docker
Hub only, no tag list); dependency bots such as Renovate and Dependabot (the
right answer for a host whose Compose files live in a repository, and out of
scope here by the issue); and `sort -V` (orders strings but knows nothing of the
shape or the suffix, so the filtering would still be ours). `curl` is
near-universal, the registry protocol is two requests, and the comparison is a
padded-number string compare in bash. Nothing is adopted from outside, so there
is no licence or provenance to record. This list is from what the author knows
of those tools; none was run.

## Installing it in Datto

Automation → Components → New Component.

| Field | Value |
|---|---|
| Name | `Docker - Newer Image Versions Available [Lin]` |
| Description | Reports running containers on a pinned version tag or digest for which the registry has a newer patch, minor or major; only alerts if set to. Never pulls. |
| Category | **Monitors**, permanent once saved |
| Script type | Bash (Linux) |
| Target OS | Linux |
| Level | not standardised yet; the manifest says 4 |
| Timeout | 120 seconds |
| Attachments | none |
| Monitor interval | daily is plenty; the registry answers are cached for 7 days either way |

Paste the whole of `docker-newer-image-versions-available-lin.sh` as the script
body, then add the input variables below. It needs `curl` and `awk` on the host and the
`docker` command. Safe to target at every Linux device: with no Docker it exits
0 and says so.

## Input variables

| Name | Type | Default | Safe range / notes |
|---|---|---|---|
| `usrNewerVersionAction` | Selection | `Warn` | `Warn`: a newer version is named in the status and the monitor exits 0. `Alert`: exit 1 for the band chosen below and above. `Ignore`: the check is off and no registry is asked. |
| `usrNewerVersionAlertOn` | Selection | `Minor` | With `Alert`, the smallest band that alerts. `Major`: a newer major only. `Minor`: a newer minor or major. `Patch`: any newer version. |
| `usrTagCacheDays` | String | `7` | Whole number 0 to 30. A registry's tag list is reused this long. 0 asks the registry on every run. |

No customer-specific value is hardcoded. An invalid value is refused: the
monitor exits 1 with `Check could not run:` naming the variable, and does not
fall back to a default.

## Registry load

Tag lists are large and change slowly, so they are cached for
`usrTagCacheDays` (7 by default, against the Images monitor's 12 hours) in
`/var/lib/tc-docker/image-tags.tsv`: one line per repository, `key`,
`seconds since 1970`, `tags`, tab separated, only version-shaped tags kept. A
digest match is cached the same way, under `repository@sha256:...`. A stable
slice of up to 10% of the lifetime is taken off per host, so hosts built from
the same images do not all refresh together.

- A rate-limit answer (HTTP 429) stops every further lookup in that run. The
  affected images use an older cached list when there is one younger than 30
  days (the status says `from old cache`), otherwise they are not comparable.
- No request starts later than 75 seconds after the run began, and each ends
  within 20 seconds, so a result is out well inside the 120-second timeout.
  Lookups left over are not comparable this run and are tried next time, the
  status saying `time limit reached`.
- A repository with more than 30 pages of tags is not comparable rather than
  read in part, because a partial list would hide the newest versions.
- Docker is asked the same few times whatever the number of containers (`docker
  ps` and one `docker inspect`, retried when a container goes between them).

If the cache cannot be saved, the monitor still runs and says so in the status.

## Exit behaviour

| Host state | Result |
|---|---|
| Docker not installed, or stopped, or no daemon on the host | Exit 0, says so. A stopped Docker is never started |
| Docker installed but no container running | Exit 0 |
| `curl` missing | Exit 0, the status says newer versions were not checked |
| Nothing newer, or newer versions with `Warn` | Exit 0; with newer versions the status names them, worst first |
| Newer versions at or above `usrNewerVersionAlertOn`, with `Alert` | Exit 1, the diagnostic holds the table of every container |
| Images not comparable (tag is not a version, registry refused, rate limited) | Exit 0, named in the status; never an alert |
| `usrNewerVersionAction` is `Ignore` | Exit 0 |
| Docker present but not answering, or not returning its container list | Exit 1, `Check could not run` |
| An input variable is invalid | Exit 1, `Check could not run`, naming the variable |
| The script dies unexpectedly or gets TERM | Exit 1, one fallback result block, `stopped unexpectedly` |

Every run prints exactly one result block. The status is cut at 900 characters
with what matters most first.

## How to tell it worked

Healthy, with newer versions reported under `Warn`:

    STATUS=3 container(s) checked for newer versions: 2 with newer versions, 1 current, 0 not comparable [1 tag list(s) cached, 1 fetched]; newer versions exist for 2 pinned image(s): db 12.2 (major 18.0, minor 12.22); app 3.5.1 (minor 3.9.4, patch 3.5.2)

Read `major 18.0, minor 12.22` as: the newest 12.x is 12.22 and the newest major
is 18.0. A band that is missing has nothing newer. With `Alert`, the same
status exits 1, and the diagnostic lists every container and its outcome:
`newer`, `current`, `ignored` or `nc` (not comparable, with the reason).

## Test order

Never a customer first.

1. One internal Docker host. Run it as a **Scripts** component first and read
   the raw output, with `Warn`.
2. One site, one device in it.
3. Wider. Turn on `Alert` only once the reports have been read and the pins that
   are deliberately old have a `tc.version.max` label.

## Known limits

- A digest pin is matched to a tag **only through the image's
  `org.opencontainers.image.version` label**. An image without it is not
  comparable: scanning a repository's tags for a digest is one registry request
  per tag.
- Only the same shape and the same suffix are compared, so a running tag such
  as `5.0.0-rc1` is never offered `5.0.0-rc2`, and a project that renames its
  suffix scheme looks like "nothing newer". Tags with more than 4 numbers, a
  number over 6 digits (dates), or a suffix not starting with `-` are not
  versions.
- A login stored by a credential helper (`credsStore`) cannot be read: such a
  registry is asked anonymously. A registry reached only over plain HTTP is not
  comparable.
- The version-ness of a tag is its look, not its meaning: `1.10` is newer than
  `1.9` because the numbers are compared, but a project that numbers otherwise
  gets nonsense. Nothing says whether an upgrade is safe (a database major
  needs a migration); this only says a version exists.
- When TERM arrives while a request is in progress, bash runs its trap when
  that request ends, at most 20 seconds later.
- The cache key for a digest match is the repository and digest, not the label
  that found it; two containers on one digest with different labels share the
  answer.
- Not run against a real Docker Hub, GHCR or other registry; the test is a
  local registry with the same endpoints. Whether Docker Hub counts a
  `tags/list` request against its anonymous rate limit has not been checked.
- Runs under bash 4 and later (`${var,,}`, associative arrays).

## Open questions

- `Level` is not standardised.
- Whether the Docker monitors should add a shared registry block once the work
  on the Images monitor lands; this one has its own copy of the request code.
