# Datto RMM API: can it reveal component script drift? (#121)

Researched 2026-11-25. Sources: the Datto RMM OpenAPI spec (build 327, v2.0.0) at
`https://<platform>-api.centrastage.net/api/v3/api-docs/Datto-RMM` (Swagger UI at
`.../api/swagger-ui/index.html`), the Datto help page
<https://rmm.datto.com/help/en/Content/2SETUP/APIv2.htm>, and read-only calls
made on 2026-11-25. No tenant data is recorded here.

## Short answers

1. Script body, hash, version or last-modified by uid: **No.** The component
   endpoints return metadata and variable definitions only.
2. Another way to see which script version ran: **No** from the API. Job
   endpoints return only the printed stdout/stderr, so a stamp the script prints
   itself is the only route.
3. Rate limits: **Yes**, 600 queries / 60 s per account. Read-only key or scope:
   **No documented scope**; access is a per-user Security Level and Component
   Level.
4. Keys: **per user**, exchanged for an OAuth 2.0 access token that expires after
   100 hours. Storing a key as a CI secret works, with caveats below.

## 1. Component endpoints and fields

The spec has exactly two paths containing "component" (spec `paths`):

- `GET /v2/account/components`, "Fetches the components records of the
  authenticated user's account." Returns `ComponentsPage`: `pageDetails` plus
  `components[]`.
- `GET /v2/job/{jobUid}/components`, "Fetches components of the job identified
  by the given job Uid." Returns `JobComponentsPage`: `pageDetails` plus
  `jobComponents[]`.

Schemas (spec `components/schemas`):

- `Component`: `id` (integer), `uid` (string), `name`, `description`,
  `categoryCode` (strings), `credentialsRequired` (boolean), `variables[]`.
- `ComponentVariable`: `name`, `defaultVal`, `type`, `description` (strings),
  `direction` (boolean), `variablesIdx` (integer).
- `JobComponent`: `uid`, `name`, `variables[]` (`JobComponentVariable`: `name`,
  `value`).

There is no get-one-component-by-uid path, and no create, update or export path.
The spec has no script, content, hash, version, checksum or modified-time field
on any component schema.

Observed via the API on 2026-11-25 (gateway `list_components`, one record): the
fields were `uid`, `name`, `description`, `categoryCode`, `credentialsRequired`,
`variables`. This matches the spec; it has no `id`, and the gateway may trim
fields. The gateway tool description also says "The API does not expose component
Level".

## 2. Job-side evidence

- `GET /v2/job/{jobUid}` returns `Job`: `id`, `dateCreated`, `name`, `uid`,
  `status`.
- `GET /v2/job/{jobUid}/results/{deviceUid}` returns `JobResults`: `jobUid`,
  `deviceUid`, `ranOn`, `jobDeploymentStatus`, `componentResults[]`
  (`JobComponentResult`: `componentUid`, `componentName`, `componentStatus`,
  `numberOfWarnings`, `hasStdOut`, `hasStdErr`).
- `GET /v2/job/{jobUid}/results/{deviceUid}/stdout` and `/stderr` return an
  array of `JobStdData`: `componentUid`, `componentName`, `stdData` (string).
- `PUT /v2/device/{deviceUid}/quickjob` runs a component. This writes; it is not
  needed for a read-only check and was not called.

None carries a script version or hash. The one thing that varies by script
version is whatever the script prints into `stdData`, so the issue's commit-stamp
fallback is the only way the API can show what ran. It shows what ran on a
device, not what is currently saved in the library. I did not call the job
endpoints (no safe job to read); they are documented from the spec only.

## 3. Rate limits and access control

From the help page:

- "Query requests to the API are limited to 600 requests within the past 60
  seconds"; writes default to 100 per 60 s.
- Counted across the whole account, not per user.
- Past 90% of quota, a one-second delay is added to each response; over the
  limit returns HTTP 429; continued requests return 403 and a temporary IP block
  (5 minutes documented).
- `GET /v2/system/request_rate` reports the status. The page documents no
  rate-limit response headers.
- No read-only token or OAuth scope is documented (the scope field is blank in
  the documented setup). Permissions come from the user's API Security Level and
  API Component Level, set when generating keys; each endpoint lists minimum
  View or Manage permissions. A key for a View-only role is the closest thing to
  read-only.
- The OpenAPI spec declares no `securitySchemes`, so it does not state auth
  requirements itself.

A drift check would make about one list call (paged), far under the limit.

## 4. Key issuance and authentication

From the help page:

- Account-wide API access must be enabled (Setup > Global Settings > Access
  Control). Each user then generates a key pair under Setup > Users > Generate
  API Keys. The secret key cannot be retrieved later; regenerating invalidates
  the old pair.
- OAuth 2.0 authorization code grant. Authorize: `<API URL>/auth/oauth/authorize`;
  token: `<API URL>/auth/oauth/token`. The documented client is `public-client`
  with secret `public`, via Basic Auth, with the user's key and secret.
- Access tokens expire after 100 hours (then HTTP 401).

For a CI secret: the key pair belongs to a named user, so use a dedicated
service user with a View-level security role, not a person's key. The workflow
must fetch a fresh token on each run. Wrong key/secret returns HTTP 400.
Regenerating the pair breaks the secret silently.

## Implications for #121

- "Drift check by comparing script body or hash with the live library": **not
  possible** through the API. Option dropped.
- "Detect drift from job output via a commit stamp": **the only API-visible
  route**, and it proves what ran on a device, not what is saved in Datto. A
  stale paste is only seen after the component runs again; a hotfix made in the
  UI is seen only if it removes the stamp.
- A metadata-only check (list `uid`, `name`, `description`, `categoryCode`,
  `variables` and compare with `component.json`) is possible, and detects
  variable or name drift and a missing uid, but not script drift.
- Credential options (a) and (b) both still work technically; there is no read
  scope, so the key's role is the limit on what a leak allows.

## Open / unverified

- Whether Datto changes the API later: the spec is build 327 and I read one
  platform's copy; other platforms may differ in version.
- Whether the library UI offers a different export or API (for example an
  internal or ComStore API). Not found in the sources read; not exhaustively
  searched.
- Job endpoints were not called, so their live field set is unconfirmed beyond
  the spec. `GET /v2/system/request_rate` and the 600/100 figures come from docs,
  not tested.
- Whether a View-only API Security Level can read `/v2/account/components`
  (the help page lists per-endpoint minimums; I did not read that table for this
  endpoint).
- Which component Level restrictions apply to listing (the gateway says Level is
  not exposed).
