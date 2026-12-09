# DattoRMM Components

How TechCollective writes, reviews and keeps its Datto RMM components, and the language of the components themselves.

## Language

### Component lifecycle

**Component Library**:
The set of components saved in our Datto RMM account, which devices actually run.
_Avoid_: Live library, Datto copy, ComStore (that is Datto's public store)

**Paste**:
Copying a merged component's script over the existing component in the Component Library, keeping its identity.
_Avoid_: Deploy, publish, sync

**Import**:
Loading a built export into the Component Library, which creates a new component.
_Avoid_: Upload, paste

**Drift**:
A difference between a component in the Component Library and the same component on `main`.
_Avoid_: Out of sync, mismatch

### Security baseline monitoring

**Finding**:
A setting on a device that is weaker than our baseline.
_Avoid_: Weakness, issue, violation

**Accepted finding**:
A finding a site has agreed to keep, which the monitor does not report.
_Avoid_: Exception, exclusion, suppressed finding

### Docker host monitoring

**Expected list**:
The per-host list of containers that should exist on that host.
_Avoid_: Container list, whitelist, monitored list

**Expected container**:
A container on the host's expected list.

**Unlisted container**:
A container on the host that is neither on the expected list nor matched by an ignore pattern.
_Avoid_: New container, unknown container

**Ignore pattern**:
A per-host pattern naming containers that are never expected and never reported as unlisted.
_Avoid_: Exclude list, ignore list

**Reviewed**:
The state of an expected list once a person has confirmed it is correct for the host.
_Avoid_: Approved, confirmed list
