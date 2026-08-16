# CloudZero (Community Connector)

A [Workato](https://www.workato.com/) community connector for the
[CloudZero](https://www.cloudzero.com/) Cost Intelligence Platform v2 API.

It lets a Workato recipe read cost analytics out of CloudZero, push third-party
spend *into* CloudZero via AnyCost Stream, and send the unit-metric and
allocation telemetry that makes cost-per-unit reporting work — plus two polling
triggers for reacting to new insights and budget changes.

> **Read the [Rate Limits](#-rate-limits-read-this-before-you-build-a-recipe),
> [Destructive operations](#-destructive-operations) and
> [Verification Status](#verification-status) sections before you build
> anything on this.** They are not boilerplate.

---

## Capability areas

### Cost analytics (read)

Query the CloudZero cost API — spend over a date range, grouped by dimension,
filtered, at daily/monthly granularity. `get_costs` returns a single page;
`get_all_costs` follows CloudZero's pagination cursor and concatenates pages
until the data runs out or its page guard trips.

**These actions are the rate-limited ones.** See below.

### AnyCost Stream ingestion (write)

Push cost data for a provider CloudZero does not natively bill-ingest (an
internal platform, a SaaS vendor, an AI provider) as
[Common Bill Format](https://docs.cloudzero.com/docs/anycost-cbf) rows, to:

```
POST /v2/connections/billing/anycost/{connection_id}/billing_drops
```

Rows are CBF records — `lineitem/type`, `resource/service`, `resource/id`,
`time/usage_start`, `cost/cost`, and friends. The `month` field targets the
billing month, and `operation` decides what happens to what is already there.
The default is **`sum`** (additive). The other mode, `replace_hourly`, deletes
the month first — **see [Destructive operations](#-destructive-operations)
before you opt into it.**

### Unit-metric and allocation telemetry

Send the denominator side of unit economics: stream records that let CloudZero
compute cost-per-unit (cost per tenant, per request, per build), and allocation
telemetry used to split shared costs across consumers. Five actions, on
`/v1/telemetry/…`:

| Action | Does |
| --- | --- |
| **Send unit metric telemetry** | Appends records to a stream. The stream is created on first write. Additive — re-running the same job sends the records again and double-counts the metric. |
| **Delete unit metric telemetry records** | 🔥 Removes the records you supply from a stream. The stream survives. Refuses an empty payload rather than issuing an unqualified delete. |
| **Delete telemetry stream** | 🔥🔥 **Deletes the entire stream and every record in it.** Not reversible. See below. |
| **Send allocation telemetry** | Writes allocation records. `operation` defaults to `sum` (append); `replace` overwrites the stored records these rows match. |
| **Delete allocation telemetry** | 🔥 Removes the allocation records you supply. CloudZero exposes this as a `POST` to `/delete`, not an HTTP `DELETE`, which is why this action does not auto-retry. |

The three 🔥 actions destroy data. See
[Destructive operations](#-destructive-operations).

### Insights and budgets (read-only)

Read CloudZero-generated cost insights and budget definitions/status. These are
deliberately read-only — this connector will not create, mutate, or dismiss an
insight or budget.

### Polling triggers

Two triggers: new/updated insights, and budget changes.

**They poll because CloudZero has no outbound webhooks.** There is no
subscription endpoint to register a Workato webhook URL with, so there is no
way to build these as real-time triggers. Polling is the only option, not a
shortcut. Set the interval as coarse as your use case tolerates.

### `custom_action`

An escape hatch for any v2 endpoint this connector does not wrap: pick a verb,
supply a path and payload, get the parsed response back. It inherits the
connection's auth and base URL. Note it is the **least-tested** thing here (see
[Verification Status](#verification-status)) — and if you point it at
`/v2/billing/costs` you are spending the same daily quota.

---

## Setup

### 1. Get a CloudZero API key

Create one in the CloudZero web app under
**Settings → API Keys** (<https://app.cloudzero.com/organization/api-keys>).
You need an account with permission to manage API keys. Copy it at creation
time — CloudZero will not show the secret again.

For AnyCost Stream you additionally need a **billing connection ID**, which is
the UUID of the AnyCost Stream connection created for you (see the beta note
below). It is a per-connection value, not an account-wide one.

### 2. Connect in Workato

The connection has exactly two fields:

| Field | Required | Default | Notes |
| --- | --- | --- | --- |
| **API key** | yes | — | Your CloudZero API key. Sent in the `Authorization` header. |
| **API host** | no | `https://api.cloudzero.com` | Override only for a non-production or region-specific endpoint. Include the scheme, no trailing slash. |

Click **Connect**. The test hits `/v2/billing/dimensions` — see below for why
that matters.

---

## 🚨 Rate limits: read this before you build a recipe

### `/v2/billing/costs` allows 60 requests per day. Per day — not per minute.

That is the documented limit on CloudZero's cost query endpoint
([reference](https://docs.cloudzero.com/reference/getbillingcosts)), and it is
the single most important constraint on this connector. The endpoint also has a
30-second server-side timeout.

**60/day is roughly one call every 24 minutes.** A recipe that trips this will
not degrade gracefully; it will start failing and stay failed for the rest of
the day.

### Never put a cost action inside a per-record loop

This is the mistake that burns the quota, and it burns it in seconds:

```
❌  For each of 200 cost centers:
        get_costs(filter: this cost center)      ← 200 calls. Dead at #60.
```

Do this instead — **schedule, cache, then fan out:**

```
✅  Scheduled recipe, once or twice a day:
        1. get_all_costs(group_by: cost center)  ← ONE query, every group
        2. Write the result to a datastore / table / lookup
                                                  (Workato lookup table, S3,
                                                   a database, Data Tables…)

    Separate recipe, runs as often as you like:
        3. Read the cached rows and fan out per record — zero API calls
```

The general rule: **one broad grouped query beats N narrow ones.** CloudZero's
`group_by` exists precisely so you can get the whole breakdown out of one query
(a handful of pages at worst) instead of one query per entity. If you find
yourself filtering to one entity at a time, you are using the wrong shape.

**Every page costs a request.** Assume each cursor fetch is one of your 60, so a
five-page pull is five queries — that is exactly why `get_all_costs` has a
`max_pages` guard. What *is* documented is that a cursor stays valid for **24
hours**, and that results are static as of the first query: you can spread the
paging out, but you cannot page for free.

### Why `get_all_costs` has a `max_pages` guard

Because auto-pagination plus a 60/day budget is a footgun. A loop that keeps
requesting "next page" against an unexpected response shape — or a genuinely
enormous result — could otherwise consume the entire day's allowance in one
job step and leave you with nothing. `max_pages` bounds the blast radius of a
single action call.

If you hit the guard, the result is **truncated, not complete.** Prefer a
coarser `granularity` or a narrower date range over simply raising the cap.

### The connection test is free on purpose

Testing a connection calls **`/v2/billing/dimensions`**, *not*
`/v2/billing/costs`. The documented 60/day limit is specific to the cost-query
endpoint; `dimensions` is not published as being under it, so
you can save the connection, re-test it, and let Workato re-validate it as
often as you need **without spending any of your cost-query budget.** This was
a deliberate design choice; please don't "improve" the test to hit `costs`.

---

## 🔥 Destructive operations

Five things in this connector delete data. None of them is a default — every one
has to be chosen.

### AnyCost: opting in to `replace_hourly`

The `operation` field on a billing drop **defaults to `sum`**, which is
additive and safe. Changing it to `replace_hourly` makes the drop destructive.

| `operation` | Effect on the target month |
| --- | --- |
| `sum` **(default)** | **Appends.** Adds these rows to what is already there. |
| `replace_hourly` *(opt-in)* | **OVERWRITES all existing data for that month.** Anything CloudZero already held for the month, from any previous drop, is replaced by what is in *this* payload. |

**The failure mode:** switch to `replace_hourly` and then send a partial batch —
one page of a paginated export, a chunk from a retry, a test payload with two
rows — and you have silently deleted the rest of the month's cost data for that
connection. It will look like your spend collapsed.

Rules of thumb:

- Leave `operation` on `sum` unless you have a specific reason not to.
- Select `replace_hourly` **only** when the payload is the *complete,
  authoritative* dataset for the whole month, and you are intentionally
  reasserting it.
- If you are chunking a large month across multiple action calls, `replace_hourly`
  on **every** chunk means only the last chunk survives. Do not do this.
- Test against a non-production AnyCost connection first if you possibly can.

### Allocation telemetry: `replace`

**Send allocation telemetry** also defaults to `sum`. Its `replace` mode
overwrites the stored allocation records the rows you send match, and what it
overwrites is not recoverable. Same rule: only when your payload is
authoritative.

### 🔥🔥 `Delete telemetry stream` removes the stream *and* all of its records

This is the bluntest action here. It takes a single input — a stream name — and
**deletes the whole stream and every record ever written to it. There is no
undo.** Any unit metric or allocation definition built on that stream stops
resolving. A typo in the stream name is a data-loss event, and because the
action is retried on 5xx/429 it may well succeed on a later attempt after
appearing to fail. Do not put it in a recipe that receives a stream name from
an untrusted or unreviewed source.

### The record-level deletes

**Delete unit metric telemetry records** and **Delete allocation telemetry**
remove only the records you enumerate in the payload, and the stream itself
survives. Both refuse an empty payload rather than issuing an unqualified
delete. They are still irreversible — nothing here can put a deleted telemetry
record back.

### AnyCost Stream is a beta, rep-gated feature

AnyCost Stream is **not** self-serve. The connection must be provisioned for
your organization by CloudZero, and the feature is in beta — availability,
field semantics, and behavior can change without a version bump on your side.
Talk to your CloudZero representative or <support@cloudzero.com> to get an
AnyCost Stream connection and its `connection_id`. If you don't have one, the
ingestion actions in this connector have nothing to talk to.

---

## Verification Status

**Be skeptical of this connector. It has never spoken to a real CloudZero
account.**

This connector was built and tested **against hand-authored mocks only, with no
live CloudZero credentials and no live CloudZero organization.** Nothing in this
repository is evidence that it works end to end against the real API.

**This section is the authoritative statement of what has and has not been
verified.** Where anything else — in this README, in the connector source, or in
help text Workato renders in the recipe editor — reads as more certain than
this, this section wins, and the discrepancy is a bug worth reporting.

Every API fact in this connector came from one of exactly three places:

1. CloudZero's **published OpenAPI specification** (a document),
2. the **source code of CloudZero's official adaptors and tooling** on GitHub
   (`cloudzero-anycost-example`, `cloudzero-litellm-toolkit`, and friends),
3. **<docs.cloudzero.com>**.

Nothing has ever been observed on the wire against `api.cloudzero.com`. Where
this project's code or comments say a behaviour is "documented", that means
"read in one of those three sources" — never "seen in a response".

### What that actually means

- **Request shapes are asserted.** The specs assert what the connector *sends* —
  method, path, headers, query string, JSON body — against expectations written
  by hand, under WebMock with outbound network access disabled. That part is
  real testing, and it does catch regressions. It is not contact with a server.
- **Response shapes are derived, not observed.** The mock responses were written
  from CloudZero's published OpenAPI specification and from the source of
  CloudZero's own official adaptors and tooling. They are informed guesses about
  the wire format, not recordings of it. Where the real API differs from its
  published spec — extra envelopes, different null handling, renamed fields,
  different cursor semantics — **these tests will pass and the connector will
  still be wrong.**
- A green test suite here means "consistent with the documentation," not
  "known to work."

### Specifically unverified

| Area | Status |
| --- | --- |
| Real cost query behavior and pagination | **Unverified.** No real cursor has ever been followed. Multi-page traversal, cursor expiry, and the end-of-data signal are all untested against live data. |
| A real AnyCost billing drop | **Unverified.** No CBF payload has ever been accepted by CloudZero from this code. `replace_hourly` vs `sum` semantics are documented, not observed. |
| Telemetry writes (unit-metric, allocation) | **Unverified.** Never seen to land, and never seen to show up in CloudZero's UI. |
| Telemetry deletes and stream deletion | **Unverified — and destructive.** The paths, payload shape, and blast radius of `delete_unit_metric_telemetry`, `delete_allocation_telemetry`, and `delete_telemetry_stream` come from CloudZero's published spec only. Nothing has been deleted, so nothing confirms these delete *only* what this README says they delete. Treat them as more dangerous than documented, not less. |
| Platform field rendering | **Unverified.** How these input/output fields actually render in the Workato recipe editor — pick lists, datapill trees, nested arrays, dynamic schemas — has not been seen in the product UI. |
| `custom_action` | **Effectively untested.** The `workato-connector-sdk` gem cannot simulate `custom_action` at all, so no local test can exercise it. Treat it as unproven code. |
| Error and rate-limit handling | **Unverified.** No real response of any status has ever been received — no 401, no 429, no CloudZero error body. The error messages this connector produces are written against the documented error format, and the specs exercise them with mocked responses under WebMock. |
| Trigger polling over time | **Unverified.** Cursor/watermark advance across successive real poll cycles is untested. |

**If you are the first person to run this against a real account:** start
read-only, use a non-production AnyCost connection, and please open an issue
with what differed. Corrections from real traffic are the most valuable thing
this project can receive.

---

## Known discrepancy: `Authorization` header format

Reading CloudZero's own published code turned up an **inconsistency** in how the
API key is sent. This was found by comparing two repositories, not by getting a
401 — no request from this connector has ever reached CloudZero:

| Source | Sends |
| --- | --- |
| [`cloudzero-anycost-example`](https://github.com/Cloudzero/cloudzero-anycost-example) | the **raw API key** — `headers={"Authorization": cloudzero_api_key}` |
| [`cloudzero-litellm-toolkit`](https://github.com/Cloudzero/cloudzero-litellm-toolkit) | **`Bearer <key>`** — `'Authorization': f'Bearer {self.api_key}'` |

Both are official CloudZero repositories. They disagree.

**This connector sends the raw key**, with no `Bearer ` prefix, because that is
what CloudZero's published OpenAPI security scheme specifies and what the
majority of CloudZero's own published tooling does (the AnyCost example, the UCA
tools, the telemetry library, and the Azure insights adaptor all send the raw
key). That is a majority vote among documents — which form the live API actually
accepts is unverified.

> **Troubleshooting:** if a key you believe is valid returns **401
> Unauthorized**, try the `Bearer <key>` form **before** concluding the key is
> bad or revoked. The API may accept either, or may expect only one. If `Bearer`
> turns out to be required, that is a bug in this connector — please open an
> issue.

---

## Local development

Requires **Ruby 3.3 or newer**. This floor comes from the development toolchain,
not from the connector: `connector.rb` runs on Workato's own interpreter, and the
`workato-connector-sdk` gem itself only needs 2.7.6. Two gems in the committed
`Gemfile.lock` set the floor — `activesupport 8.0.5.1` needs >= 3.2, and
`parallel 2.1.0` (pulled in by `rubocop`) needs >= 3.3. So 3.1 and 3.2 both fail
at dependency resolution before a single spec runs. To develop on 3.2, pin
`parallel` below 2.0 and re-resolve the lock. 3.3 also matches the Workato
production runtime (3.3.6).

You also need the **ICU development headers** first. `workato-connector-sdk`
depends transitively on `charlock_holmes`, a native extension that compiles
against them; a clean container has libicu's runtime but not its headers, and
the gem install fails with `checking for main() in -licui18n... no`. Install
them **before** `gem install` / `bundle install` — afterwards is too late,
the build has already failed:

```bash
sudo apt-get install -y libicu-dev     # required by charlock_holmes — do this first
gem install workato-connector-sdk
bundle install
```

Set up credentials by copying the committed template — see
[`settings.yaml.example`](settings.yaml.example) for the encrypted-settings
workflow. Never commit a real key.

```bash
# Verify the connection (calls /v2/billing/dimensions — costs no cost-query quota)
workato exec test --settings=settings.yaml.enc --connection=cloudzero

# Invoke a single action against real credentials
workato exec actions.get_costs \
  --settings=settings.yaml.enc \
  --connection=cloudzero \
  --input=fixtures/actions/get_costs/input.json

# The full mock-based suite — no network access required
bundle exec rspec

# Lint
bundle exec rubocop
```

`workato exec actions.<name>` runs one action; `workato exec triggers.<name>`
runs a trigger. Sample payloads live under `fixtures/`.

> ⚠️  `workato exec actions.get_costs` hits the **real** rate-limited endpoint.
> Every local invocation spends one of your 60 daily cost queries. `workato
> exec test` does not.

---

## Contributing

Corrections from anyone with a live CloudZero account are especially welcome —
particularly real response bodies that contradict what is mocked here. Please
scrub API keys and any real cost figures from anything you attach.

Run `bundle exec rspec` and `bundle exec rubocop` before opening a PR. CI runs on
Ruby 3.3 only — see the version note above for why lower legs cannot install.

## Disclaimer

Community-maintained and **not** an official CloudZero or Workato product.
Not affiliated with, endorsed by, or supported by CloudZero, Inc. "CloudZero"
and "AnyCost" are trademarks of CloudZero, Inc. See [LICENSE](LICENSE).
