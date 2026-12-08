# Docker - Services Not Responding [Lin]

A Datto RMM custom monitor for Linux Docker hosts. It alerts when a container
is running but the service in it has stopped answering. It works out what to
check from what Docker itself says about each container, so one monitor covers
every Docker host without a list written per host.

> **Status: Not Validated.** Version 4 (version 3 written 2026-12-03) against our monitor
> contract and security checklist; CI runs its Tier 1 `test.json` on every
> pull request. Version 1 has run through a Datto agent on one internal
> Docker host, against a real Traefik, PostgreSQL, Redis, InfluxDB and
> Grafana, with every check passing. Not yet run against a real MySQL,
> MariaDB or MongoDB, and the changes in versions 2 and 3 (below) have not
> yet run through a Datto agent. Follow the [test order](#test-order) before
> widening it.
>
> **Version 4:** behaviour is unchanged. The code that builds the checks and
> the three probes moved into a shared block, `tc-docker service checks`, so
> the image updater can carry the same code. Upgrading: paste the new body
> over the existing monitor; no input variable changes.
>
> **Version 3:** a container whose key matches the host's ignore file,
> `/etc/tc-docker/ignore`, is left out, so a host's helper and data
> containers are named once, in one place, for every Docker monitor
> (`usrUseIgnoreList`; see [Containers left out](#containers-left-out)). A
> container no check applies to is named in the status for its first
> `usrNoCheckNameDays` days (default 7) and then only counted. Upgrading:
> paste the new body over the existing monitor and add those two input
> variables. The state file keeps its version 2 lines, so no failure count
> is lost; the first run after the upgrade names every no-check container
> once more.
>
> **Version 2:** the status names every container no check applies to, where
> version 1 named six and counted the rest, and that list now comes last; the
> image name `pg-gvm` (the Greenbone Community Edition database) is
> recognised as PostgreSQL.

## What it does

Each run lists the running containers (`docker ps` and `docker inspect`,
twice each: once for what to check, once for each container's key) and makes
every check that applies to each:

| Check | Applies when | How it is made | Fails on |
|---|---|---|---|
| **Published port** | The container publishes a TCP port | A TCP connection to the container's own address and port | Nothing accepts the connection |
| **Traefik route** | A `traefik.http.routers.<name>.rule` label names a `Host(...)` | An HTTP request to the local Traefik for that hostname | No answer, or an HTTP 5xx |
| **Software** | The last part of the image name is one it recognises | See the table below | The probe says not ready |
| **Label** | A `tc.check.*` label asks for one | See [Labels](#labels) | As the label's row says |

**Why the port is asked on the container's address.** Docker's own forwarder
listens on the host side of a published port and accepts a connection whatever
the container does. A container that publishes port 80 and listens on nothing
still "answers" on the host port.

**Software it recognises**, by the last part of the image name (`postgres`
in `registry.example.com/library/postgres:16`):

| Image name | Probe | Where it runs |
|---|---|---|
| `postgres`, `postgresql`, `postgis`, `timescaledb`, `pgvector`, `pg-gvm` | `pg_isready -q` | Inside the container |
| `mysql`, `mariadb`, `percona`, `percona-server` | `mariadb-admin ping` or `mysqladmin ping` | Inside the container |
| `redis`, `valkey`, `keydb` | `redis-cli ping` (or `valkey-cli`, `keydb-cli`); `PONG` or a password prompt both pass | Inside the container |
| `mongo`, `mongodb`, `mongodb-community-server` | `mongosh` (or `mongo`) `ping` | Inside the container |
| `influxdb` | `GET /ping` on port 8086, expecting below 400 | From the host, to the container's address |
| `grafana`, `grafana-oss`, `grafana-enterprise` | `GET /api/health` on port 3000, expecting below 400 | From the host, to the container's address |

**It is not read-only in the strict sense.** It changes no container, image
or daemon setting and never starts a stopped Docker, but:

- a database probe, and a `tc.check.exec` label, **runs one command inside the
  container** with `docker exec`;
- it makes network calls, all of them to this host's own containers and to the
  local Traefik, none of them off the host;
- it writes one file, its own state, in `/var/lib/tc-docker` (created,
  root-only, when missing). It reads `/etc/tc-docker/ignore` and never
  writes it.

It does not repeat what
[`Docker - Container Health and Resource Usage [Lin]`](../docker-container-health-and-resource-usage-lin/)
watches (a failing Docker `HEALTHCHECK`, restart loops, exits) or what
[`Docker - Containers Differ From Expected [Lin]`](../docker-containers-differ-from-expected-lin/)
watches (a container that is stopped or gone). It checks **running**
containers only. Run all three.

### Containers left out

Three things leave a container out: not checked, not named, and counted in
the status, for example
`11 container(s) left out (9 by the host's ignore list, 2 by tc.check.skip)`.

| Mechanism | Where it is set | Matches |
|---|---|---|
| **The host's ignore list** | `/etc/tc-docker/ignore` on the host, changed with [`Docker - Update Expected Containers [Lin]`](../../Scripts/docker-update-expected-containers-lin/) (**Add ignore**) | The container's key: `compose:<project>/<service>`, or `name:<container name>` |
| `tc.check.skip=true` | A label on the container | That container |
| `usrExclude` | The monitor policy | Container names |

**The ignore list is the one to use.** It is the same file
[`Docker - Containers Differ From Expected [Lin]`](../docker-containers-differ-from-expected-lin/)
reads, and the key is worked out with the same code (the shared block
`tc-docker shared`), so a run-once helper or a container that only holds data
is named once per host, not once per monitor. `usrExclude` stays for a host
with no ignore file.

**What this decides.** Before version 3 a pattern in the ignore file meant
"do not alert when this container is stopped or unlisted". Now it means
"this container is not something we monitor on this host". If a container
must be ignored by the Containers monitor and still have its services
checked, set `usrUseIgnoreList` to `No` for that host and leave containers
out with `tc.check.skip` or `usrExclude` instead.

The file is read only when it is a regular file (not a symlink) owned by
root. Otherwise no container is left out by it, the status says
`/etc/tc-docker/ignore not read (...)`, and the check runs as usual: it is
never a failure. No ignore file is not worth a mention. A pattern that is not
a valid regular expression matches nothing. A container whose Compose labels
are not plain names has no key and is never matched.

### Containers no check applies to

A container with no published port, no route, no recognised image and no
label has nothing to ask. It is counted at the end of the status, and
**named only while it is new**: for `usrNoCheckNameDays` days (default 7)
after its key was first seen.

    no check applies to 9 container(s) (2 new: report-worker; mailer)

- On a host's first run every such container is new, so the whole list
  appears: read it then. After that a name in the list is a container that
  was added recently.
- First seen is kept by key, so a recreated or redeployed container is not
  new again.
- `usrNoCheckNameDays` `0` names every one on every run, as version 2 did:
  `no check applies to 3 container(s): worker; cron; backup`.
- When the state cannot be saved, nothing could ever stop being new, so
  every one is named and the status says why.

### A failure must persist

A service is briefly unreachable whenever its container restarts. So:

- a check that fails is tried once more, a second later, before it counts;
- a check must then fail on `usrConsecutive` runs in a row (default 2) before
  the monitor alerts. Until then it is named in the status, exit 0.

The count is kept in the state file. When the state cannot be saved, a failure
could never be seen twice, so **every failure alerts on its first run** and
the status says why. A count is not continued when the previous run was more
than 6 hours ago.

### Traefik routes

- The local Traefik is the first running container whose image name ends in
  `traefik`. Its published host port 443 (HTTPS) is used, otherwise 80
  (HTTP). A Traefik on the host network is asked on `127.0.0.1`, port 443 then 80.
- Every hostname in `Host(...)` is asked. `HostRegexp` is not.
- The path is `/`, or the rule's first `Path(...)` or `PathPrefix(...)`, or
  the container's `tc.check.http=/path` label.
- The certificate is **not** verified, and a redirect is not followed. Any
  answer below 500 passes: a login page, a redirect and a 404 all show the
  application is answering.
- A container with `traefik.enable=false` has no route checked.
- With no Traefik container, or no `curl` on the host, routes are not checked
  and the status says how many.

### Labels

Set on a container (in its Compose file, under `labels:`) to change that
container's checks. `true` and `false` also read as `yes`/`no` and `1`/`0`.

| Label | Effect |
|---|---|
| `tc.check.skip=true` | No check at all for this container |
| `tc.check.ports=false` | No published-port check |
| `tc.check.routes=false` | No Traefik route check |
| `tc.check.software=false` | No software probe |
| `tc.check.http=/path` | The path asked for on this container's routes |
| `tc.check.http=PORT/path` | An extra check: `GET http://<container address>:PORT/path`, failing on no answer or a 5xx |
| `tc.check.tcp=PORT` or `PORT,PORT` | An extra check: a TCP connection to the container's address on each port (10 at most) |
| `tc.check.exec=COMMAND` | An extra check: `COMMAND` run with `sh -c` inside the container; any exit but 0 fails |

A label value that is not understood is ignored, and the status names the
container and the label.

Whoever can set a label on a container can already run anything in it, so
`tc.check.exec` gives nobody a new ability. The command runs inside the
container, never on the host.

### Docker stopped, missing or not answering

Checked before anything else, with the same code and the same results as the
other Docker monitors (the shared blocks `tc-docker running` and `tc-docker
bounded`): not installed and stopped are exit 0; installed but unreachable, or
not answering within 40 seconds, is exit 1. A stopped Docker is never started.

### Time limits

- The listing commands share one deadline, 40 seconds after the start.
- One check may take `usrProbeTimeout` seconds (default 5, 10 at most), and a
  failing one is tried twice.
- No check starts later than 55 seconds after the start. What was not reached
  is counted in the status as left for the next run, and never as a failure.

So every path prints its result inside 80 seconds.

### State file

`/var/lib/tc-docker/service-checks.tsv`, written and read with the code the
other Docker monitors use (the shared blocks `tc-docker state` and `tc-docker
monitor state`; the rules are in the
[Health monitor's README](../docker-container-health-and-resource-usage-lin/README.md#state-file)).
Two kinds of tab-separated line:

- three columns, one line per check that is failing: the check (container
  name, kind and target), the runs in a row it has failed, and the run's time
  in seconds since 1970. A check that passes has no line. Version 2 wrote
  only these, and version 3 reads them unchanged;
- four columns, one line per container no check applies to: the word `seen`,
  the container's key, when it was first seen and when it was last seen
  (seconds since 1970). A line is dropped once its container has not been
  seen for 90 days.

## Installing it in Datto

Automation → Components → New Component, or import the `.cpt` CI builds from
`component.json`.

| Field | Value |
|---|---|
| Name | `Docker - Services Not Responding [Lin]` |
| Description | Alerts when a running container's published port, Traefik route or recognised database stops answering. Runs one command inside database containers. |
| Category | **Monitors**. Permanent; cannot be changed after the first save. |
| Script type | Shell (Unix) |
| Target OS | Linux |
| Level | 4 in `component.json`, as the other Docker monitors. Not standardised; decide at save time |
| Timeout | **120 seconds**: every path prints its result inside 80 |
| Attachments | none |
| Monitor interval | 15 minutes suggested |

Paste the whole of `docker-services-not-responding-lin.sh` as the script body,
then add the input variables below.

**On the interval.** At 15 minutes and `usrConsecutive` 2, a service that
stops answering alerts 15 to 30 minutes later. An interval longer than 6 hours
means no failure is ever counted twice, so nothing alerts unless
`usrConsecutive` is 1.

## Input variables

| Name | Type | Default | Safe range / notes |
|---|---|---|---|
| `usrConsecutive` | String | `2` | 1–10. Runs in a row a check must fail before it alerts. `1` alerts on the first failure. |
| `usrProbeTimeout` | String | `5` | 1–10. Seconds one check may take. |
| `usrCheckPorts` | **Selection** | `Yes` | `Yes` / `No`. Published-port checks. |
| `usrCheckRoutes` | **Selection** | `Yes` | `Yes` / `No`. Traefik route checks. |
| `usrCheckSoftware` | **Selection** | `Yes` | `Yes` / `No`. Software probes. `No` also means no command is run inside any container except a `tc.check.exec` label's. |
| `usrExclude` | String | *(empty)* | Extended regex matched against container names, e.g. `^(ci-\|tmp-)`. A pattern starting with `-` is a pattern, not an option. For a host with no ignore file; see [Containers left out](#containers-left-out). |
| `usrUseIgnoreList` | **Selection** | `Yes` | `Yes` / `No`. Leave out every container whose key matches `/etc/tc-docker/ignore`. `No` for a host where a container is ignored by the Containers monitor but should still have its services checked. |
| `usrNoCheckNameDays` | String | `7` | 0–365. Days a container no check applies to is named in the status after it is first seen. `0` names every one on every run. |

No client-specific value is hardcoded. An invalid value in any of these makes
the monitor refuse to run: exit 1 with `STATUS=Check could not run: ...`,
naming the variable and the value.

## Exit behaviour

| Host state | Result |
|---|---|
| Docker not installed | **Exit 0**: "Docker is not installed on this host; nothing to check" |
| No `docker` command but a socket or `docker.service` | **Exit 1** |
| Docker stopped (systemd) | **Exit 0**, says so; no docker command run |
| Docker installed, daemon unreachable | **Exit 1**, quoting the daemon's own error line |
| Docker does not answer | **Exit 1**: "Docker did not answer within 40 seconds" |
| `docker ps` fails, or `docker inspect` fails on three tries | **Exit 1**: "Docker did not return its container list" |
| No containers running | **Exit 0**, says so |
| No check applies to any container | **Exit 0**, says so |
| Every check passed | **Exit 0**, with the number of each kind |
| A check failing for fewer runs than `usrConsecutive` | **Exit 0**, the check and what it saw named in the status |
| A check failing for `usrConsecutive` runs in a row | **Exit 1**, with a diagnostic line per failing check |
| A container no check applies to | Counted at the end of the status, and named for its first `usrNoCheckNameDays` days. Never an alert |
| A container whose key matches the ignore file, `usrExclude`, or labelled `tc.check.skip` | Not checked, not named; counted in the status with the mechanism |
| The ignore file is a symlink, not a regular file, or not owned by root | Not read; the check still runs and the status says `/etc/tc-docker/ignore not read (...)`. Never an alert |
| Listing the containers' keys fails on three tries | The checks are still made; no container is left out by the ignore list, every container no check applies to is named, and the status says so. Never an alert |
| A software probe whose tool is not in the container | Named in the status. Never an alert |
| A `tc.check.exec` command that cannot be run | A failure, like any other exit but 0 |
| A check not reached inside 55 seconds | Counted in the status, left for the next run |
| The state file cannot be saved | The check still runs; every failure alerts at once, every container no check applies to is named, and the status says `state not saved (<why>)` |
| A required tool (`awk`, `grep`, `sed`, `date`, `timeout` with `-k`, `stat`, `mktemp`, `tr`) missing | **Exit 1** with `STATUS=Check could not run: ...` |
| `curl` missing | HTTP checks are not made, and the status says how many |
| An input variable is invalid | **Exit 1**, refuses loudly |
| The script dies unexpectedly | **Exit 1** via an `EXIT` trap: `Check could not run: the monitor stopped unexpectedly (exit N)` |

## How to tell it worked

A healthy status reads like:

    STATUS=All 9 service check(s) passed on 12 container(s) (4 port, 3 route, 2 software, 0 label); 9 container(s) left out (9 by the host's ignore list); no check applies to 3 container(s) (1 new: backup)

The "no check applies" count is always the last thing in the status. On the
first run on each host it names every such container: read it then. Those
containers are watched for being up, by the other two monitors, and for
nothing else. Give one a `tc.check.*` label if it has something worth asking,
or **Add ignore** it if it is not a service at all.

An alert reads like:

    STATUS=1 service check(s) failing: web route app.example.com/: HTTP 502; 8 of 9 passed

with a diagnostic that lists each failing check, how many runs in a row it has
failed, which Traefik the routes were asked through, and the labels that
change a container's checks.

## Test order

Never a client first.

1. **One internal Docker host, saved as a `Scripts` component.** Run it twice
   and read the raw job output. Check the list of checks it found against what
   the host actually serves, and the "no check applies" list.
2. **One site, one device, job scoped to that device**, still as a Script.
3. **Save as a Monitor and widen.**

## Known limits

- **Docker only.** Podman is not handled.
- **It shows a service answers, not that it answers correctly.** A login page
  that loads passes; whether login works is not checked. Use `tc.check.http`
  or `tc.check.exec` for a check that knows the application.
- **It runs on the host.** A fault between the outside world and the host
  (DNS, a firewall, an expired certificate) is not seen.
- **Traefik only**, and only routers defined by container labels. Routes in
  Traefik's file provider, and other proxies, are not read.
- **A background worker** with no port, no route and no recognised image has
  no check unless a label gives it one.
- **A container on a network the host cannot reach** (macvlan, some overlay
  setups) fails its port check although it works. Set `tc.check.ports=false`
  on it.
- **A container on the host network** has no address of its own: its
  published-port and address-based checks are not made, and the status counts them.
- **A database on a port or socket that is not its default**, or a Redis that
  accepts TLS only, fails its probe although it works. Set
  `tc.check.software=false` and, if wanted, a `tc.check.exec` that knows the
  setup.
- **IPv4 only** for a container's address.
- UDP ports are not checked.
- bash 4.2 or later; GNU `timeout` (with `-k`), `stat` and `mv` (`-T`).
- "Docker is stopped" relies on systemd, as in the other Docker monitors.

## Open questions

- **The result keyword.** As for every monitor here: see
  [`Monitors/README.md`](../README.md).
- **Component Level** (access tier) is not standardised. Decide at save time.
- **Whether a 404 from Traefik should fail a route.** Traefik answers 404 for
  a hostname it has no router for, which is a real fault, but an application
  can answer 404 on `/` and be healthy. It passes for now.
- **Whether the Docker image updater should run these checks itself** after an
  update, or read this monitor's state file.
