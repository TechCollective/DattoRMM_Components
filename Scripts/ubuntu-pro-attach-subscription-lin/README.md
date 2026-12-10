# Ubuntu Pro - Attach Subscription [Lin]

Attaches an Ubuntu LTS server, 16.04 or later, to an Ubuntu Pro subscription
and enables extended security maintenance (ESM). It is meant for servers past
the end of standard support as much as for current ones.

> **Status: Not Validated.** Written 2026-12-10. Run in Ubuntu 16.04 to 24.04
> containers with a made-up token only. No real attach has been made with it.

## What it does

1. Refuses anything that is not an Ubuntu LTS release from 16.04 onwards, read
   from `/etc/os-release`. An LTS past its standard support is accepted: that
   is what Pro is for. An interim release is refused, because Pro does not
   extend it; the fix there is a release upgrade.
2. Reads the token from the site variable `UbuntuProToken`.
3. Runs `apt-get update`, then installs or upgrades `ubuntu-advantage-tools`
   (the Pro client) and `ca-certificates`, waiting up to 300 seconds if another
   process holds the apt lock. A failed `apt-get update` is a warning, so one
   broken third-party repository does not stop the attach.
4. If the machine is already attached, it does not attach again. It enables
   any requested service that is off, and never disables or detaches anything.
5. Otherwise it attaches with `pro attach --attach-config`, enabling
   `esm-infra` and `esm-apps`, and `livepatch` when asked.
6. Prints each requested service and its state.

**It installs no updates.** After a green run the server can receive ESM
updates; installing them is patch management's job.

It calls Canonical's contract server and the host's apt repositories. It
writes no UDF.

### The token

The token is never printed, never put on a command line and never written to
a UDF. It reaches the Pro client in a temporary file only root can read, which
is deleted as soon as the attach returns and again on exit. Anything the Pro
client prints has the token removed before it is shown.

## Installing it in Datto

Automation → Components → New Component.

| Field | Value |
|---|---|
| Name | `Ubuntu Pro - Attach Subscription [Lin]` |
| Description | Attaches an Ubuntu LTS server to Ubuntu Pro using the site variable UbuntuProToken and enables ESM; installs no updates. |
| Category | **Scripts** |
| Script type | Shell (Unix) |
| Target OS | Linux |
| Level | 5 |
| Timeout | 900 seconds: up to 300 waiting for the apt lock, the rest for `apt-get update`, the client install and the attach on a slow server |
| Attachments | None |

Paste the whole of `ubuntu-pro-attach-subscription-lin.sh` as the script body,
then add the input variable below.

**Then select the site variable in the component.** In the component's
Variables section, under **Global & Site**, select `UbuntuProToken`. Datto
passes a site variable to a job only if the component selects it by name. An
import does not carry this selection, so do it after every import. Without it
the run exits 2 saying the variable is missing, even though the site has it.

### The site variable

On each site that has a subscription: the site's **Settings** → Variables →
**Add Variable**.

| Field | Value |
|---|---|
| Name | `UbuntuProToken` (exact case) |
| Value | That subscription's token |
| Masked | **Ticked.** It cannot be changed after the variable is saved |

Datto's help says a masked variable is shown in clear text in the log file
when extended logging is turned on for a component. Leave extended logging off
for this one.

## Input variables

| Name | Type | Default | Safe range / notes |
|---|---|---|---|
| `usrEnableLivepatch` | Boolean | `false` | `true` also enables Livepatch. Livepatch does not work in containers or on some kernels; the run then exits 6. |

The token is a site variable, not an input variable, so nobody types it into
a job. No customer-specific value is hardcoded.

## Exit behaviour

| Exit | Meaning |
|---|---|
| 0 | Attached, and every requested service is enabled |
| 1 | Unexpected error: not root, `pro status` unreadable (its message is printed), or stopped mid-run |
| 2 | `UbuntuProToken` is missing, empty, or holds characters a token never has |
| 3 | Not Ubuntu, or not an LTS release from 16.04 onwards |
| 4 | apt failure: no Pro client that supports `--attach-config` is present |
| 5 | The attach failed |
| 6 | Attached, but a requested service is not enabled |

It never exits 0 on a failed attach: the result is read back from
`pro status`, not from the attach command's exit code.

## How to tell it worked

A first run ends like this:

    Ubuntu Pro: attached
      esm-infra: enabled
      esm-apps: enabled
    ESM is enabled. This component installed no updates: they are installed by patch management.

A second run says `Already attached to an Ubuntu Pro subscription; not
attaching again.` and ends the same way.

A wrong token ends with `ERROR: the attach failed` and exit 5.

## Test order

Never a customer first.

1. One internal device, with a real token in its site's variable. Do the
   Tier 2 steps in `test.json` here.
2. One site, one device in it, with the job scoped to that device.
3. Wider, only after the first two.

## Known limits

- **No real attach has been run.** CI and the container runs use a made-up
  token, so only the failure paths are proven. Exit 0 and exit 6 are untested.
- A service counts as enabled only when `pro status` reports `enabled`. If the
  Pro client reports a working service in some other word, the run exits 6.
- A machine attached to a different subscription is left as it is. This
  component never detaches.
- An unattached host that cannot reach Canonical's contract server exits 1 at
  the status check, with the Pro client's message, before any attach.
- Ubuntu 14.04 is refused.
- Needs `bash`, `apt-get` and `python3` (the Pro client depends on it).

## Open questions

- The site variable did not reach the script until it was selected in the
  component (first run on a device, 2026-12-10: exit 2 with the site variable
  set). Whether selecting it under Global & Site fixes that is Datto's
  documented behaviour, not yet confirmed here by a run.
- Whether `component.json` and a built export can carry the Global & Site
  selection, so an import needs no hand step.
- Whether Datto hides a masked variable's value in job output. This component
  does not print it either way.
- Component `Level` is 5 here; Level is not standardised yet.
