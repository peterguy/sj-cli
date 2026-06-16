# sj — agent-friendly wrapper for `src search-jobs`

`sj` is a thin wrapper around Sourcegraph's [`src search-jobs`](https://github.com/sourcegraph/src-cli)
that makes long-running search jobs practical for an AI agent (or human) to drive:
create a job, wait for it, and collect results — while keeping a **local registry**
of the jobs you create (or `track`).

## Why a wrapper?

`src search-jobs` is complete but has rough edges for automation:

| Gap in raw `src search-jobs` | What `sj` does |
|---|---|
| `create` needs flags **before** the query (Go flag parsing stops at the first positional), an easy footgun. | Always orders args correctly. |
| `list` is **global** — it shows every user's jobs on the instance, so you can't tell which jobs are yours. | Keeps a local registry of jobs `sj` created, with optional labels. |
| No blocking wait — you must hand-roll a poll loop on `get`. | `sj wait` / `sj run` poll until a terminal state. |
| Results are large JSONL dumped to stdout. | `sj results --format` reshapes them (files, counts, lines, matches) or saves to a file. |
| An interrupted client loses its handle on the (still-running) job. | The job and its `--out` are saved at creation; `sj resume` reconnects. |
| Only raw timestamps; no derived timing. | `sj metrics` reports queue/run/total time and match throughput. |

`sj` stays transparent: it shells out to `src`, and anything it doesn't model is
reachable via `sj remote-list`.

## Job lifecycle

```
QUEUED ──▶ PROCESSING ──▶ COMPLETED   (success, exit 0)
                       ├─▶ FAILED
                       ├─▶ ERRORED
                       └─▶ CANCELED
```

## Commands

| Command | Purpose |
|---|---|
| `run <query>` | Create, wait for completion, and fetch results (one-shot) |
| `create <query>` | Create a job and track it; return immediately |
| `list` | List locally tracked jobs (`--refresh` to update live state) |
| `status <job>` | Show a job's current state / progress |
| `wait <job>` | Block until the job reaches a terminal state |
| `resume <job>` | Reconnect to an interrupted `run`: wait, then fetch results |
| `results <job>` | Fetch results; `--format` to reshape, `--out` to save |
| `format <file\|->` | Reshape an already-saved results file (same `--format` modes) |
| `logs <job>` | Fetch per-repo logs (CSV) |
| `metrics [job]` | Timing & throughput for a job, or aggregate over tracked jobs |
| `track <id>` | Adopt an existing job (by ID) into local tracking |
| `forget <job>` | Stop tracking locally (job stays on the server) |
| `cancel` / `restart` / `delete` | Cancel, restart, or delete (server + untrack) a job |
| `remote-list` | Global list of jobs across all users (every user's jobs) |

`<job>` is a label, numeric ID, or full ID (see [Referring to a job](#referring-to-a-job)).
Most commands accept `--json`.

## Requirements

- `python3` (stdlib only)
- `src` CLI on `PATH`, configured with `SRC_ENDPOINT` + `SRC_ACCESS_TOKEN`

```sh
chmod +x sj
./sj --help          # or symlink onto your PATH
```

## Usage

```sh
# One-shot: create, wait for completion, save results, print a summary
sj run 'repo:^github\.com/sourcegraph/src-cli$ searchJobs count:all' \
   --label my-search --out results.jsonl

# Fire-and-forget: create and track it, return immediately
sj create 'repo:sourcegraph TODO' --label todos

# What jobs do I have? (local registry; --refresh updates active jobs' state)
sj list
sj list --refresh

# Check one job (by ID or label)
sj status my-search

# Block until a tracked job finishes
sj wait todos

# Reconnect after an interrupted `run` (Ctrl-C, closed laptop, timeout):
# waits if still running, then downloads results to the run's original --out
sj resume my-search

# Pull results later (compact summary; --out to save JSONL, --head N to sample)
sj results todos --out todos.jsonl --head 10

# Reshape results into exactly what you need (see "Result shapes" below)
sj results todos --format files                      # unique file paths
sj results todos --format count --by-file            # match counts per file
sj results todos --format locations                  # path:line:col (grep -n style)
sj results todos --format lines --max-line-length 80 # matched line, truncated
sj results todos --format matches                    # just the matched substring

# Reshape a results file you already saved (or pipe via '-')
sj format todos.jsonl --format lines --max-line-length 100
cat todos.jsonl | sj format - --format files

# Per-repo logs (CSV)
sj logs my-search --out logs.csv

# Timing metrics (no waiting needed for finished jobs)
sj metrics my-search                 # queued / run / total time + item stats
sj metrics my-search --results       # also match counts + throughput (items/s, matches/s)
sj metrics                           # aggregate run-time stats across all tracked jobs

# Adopt a job created elsewhere (e.g. seen via remote-list) into local tracking
sj track U2VhcmNoSm9iOjEyMTA= --label borrowed

# Lifecycle management
sj cancel todos
sj restart todos
sj delete my-search          # deletes on server + drops local record
sj forget my-search          # drops local record only (job stays on server)

# Escape hatch: the global list across all users
sj remote-list --limit 20
```

### Referring to a job

Anywhere a command takes a job, you can use any of:

- a **local label** you assigned (e.g. `my-search`)
- the **numeric ID** (e.g. `1210`) — this is what `sj` displays everywhere
- the `SearchJob:1210` form
- the full base64 GraphQL ID (e.g. `U2VhcmNoSm9iOjEyMTA=`)

`sj` shows the short numeric ID in all its output; the underlying `src` CLI only
accepts the base64 GraphQL ID — which is just `base64("SearchJob:<n>")` — so `sj`
encodes numeric IDs for you. (The bare number is also what appears in
`src search-jobs list` export URLs, `.../export/1210.jsonl`.) `--json` output
keeps the canonical base64 ID.

### Exit codes
- `0` success (job `COMPLETED` for `run`/`wait`)
- `1` usage / `src` error
- `2` job reached a non-success terminal state (`FAILED`/`ERRORED`/`CANCELED`)
- `3` `--timeout` exceeded while still running

## Result shapes

Results come back as **JSON Lines**: one object per match. The bulk comes
from `type:"content"` records, whose `chunkMatches[]` each carry the full
surrounding context text plus `ranges` metadata (offset/line/column for the start
and end of every match). The matched substrings are tiny next to that metadata —
so dumping raw JSONL into an agent's context is wasteful. `--format` projects the
data down:

| `--format` | Output | Use when |
|---|---|---|
| `summary` (default) | count + small sample | quick glance |
| `files` | unique file paths | "which files matched?" |
| `count` | totals (`--by-file` for per-file) | sizing / ranking |
| `locations` | `path:line:col` (grep `-n` style) | navigate to matches |
| `lines` | `path:line: <matched line>` | read the matched line, no context |
| `matches` | `path:line:col: <matched substring>` | just the hit |
| `jsonl` | raw passthrough | feed another tool |

Modifiers: `--max-line-length N` (truncate displayed text), `--limit N`,
`--with-repo` (prefix the repo name), `--by-file` (for `count`).
Line/column numbers are shown 1-based (the raw export is 0-based).

The same options work on `sj format <file|->`, so you can re-shape a saved
results file without re-fetching. Supported record types: `content`, `path`,
`symbol`, `commit`, `repo`.

## Resuming an interrupted run

A search job runs on the server regardless of your local client — closing your
laptop or `Ctrl-C`-ing `sj run` does **not** cancel the job. `sj run` records the job
(ID, label, and your intended `--out`/`--head`) the instant it's created, *before*
it starts polling, so nothing is lost if you bail out during the wait.

To pick up where you left off:

```sh
sj run 'repo:huge rev:*refs/* type:commit …' --label big --out big.jsonl
# ^C  (board your flight)

# later, from anywhere:
sj resume big          # waits if still running, then writes results to big.jsonl
```

`sj resume` reuses the original `--out`/`--head` from the interrupted run (override
with flags if you like). If the job already finished while you were away, it skips
straight to downloading the results. You can also reconnect with the lower-level
commands at any time:

```sh
sj status big          # current state / progress (one-shot)
sj wait big            # block until terminal
sj results big --out big.jsonl   # download once COMPLETED
```

Because jobs are keyed in the local registry, recovery works across machines too:
copy `~/.local/share/sj-cli/jobs.json`, or just `sj track <id>` the job
by its numeric/base64 ID on the other machine (`sj track` will not pick up `--out` or `--head`).

## Timing & metrics

`sj metrics <job>` reports how long a search took **without waiting on it** (it
works on already-finished jobs):

- **queued** — `StartedAt - CreatedAt` (time waiting in the queue)
- **ran** — actual execution time (see "how duration is computed" below)
- **total** — from `CreatedAt` to the actual finish
- **revisions** — real units of work searched, with per-status counts and failures
- **per-rev** — avg / median / max per-revision time, plus `summed` (total work, parallelized)
- with `--results`: **match + file counts**, and throughput (**revs/s**, **matches/s**)

```
$ sj metrics 1203
U2Vh…  COMPLETED
  queued:        1s
  ran:     120h8m14s
  total:   120h9m54s
  revisions: 38429 (38429 completed)
  per-rev:   avg 56s, median 47s, max 6m50s, summed 593h34m55s
```

Run `sj metrics` with no ID for an aggregate over all tracked jobs (min / median
/ max / avg / total run time). Add `--json` for machine-readable output, or
`--refresh` to update still-running jobs first.

### How duration is computed (and why)

**The job-level timestamps are unreliable for completed jobs**, so `sj metrics`
always derives duration from the **log file** — the per-revision source of truth
(one row per repo-revision with its own `started_at`/`finished_at`). It falls
back to the API timestamps only when no log exists (tagged `(from API; no log)`).

Why: the server stamps the job-level `FinishedAt` early (often equal to
`StartedAt`), so it never reflects the true multi-revision runtime — a job that
searched 38k revisions over 5 days reports `FinishedAt - StartedAt ≈ 0s`. Once a
job completes, its per-revision rows are also cleaned up, so `RepoStats` collapses
to `1/1`. The log avoids both problems: `ran` is the wall-clock span
`max(finished_at) - min(started_at)` across all revisions, and the revision count
is the real number of units searched.

> **On "items" vs revisions.** While a job is *running*, `sj` shows progress as
> `N/M items` from `SearchJobStats`, which counts `1 (job) + 1 per repo + 1 per
> repo-revision` — so an early `1/2 items` for a one-repo `rev:*` query is
> expected, not a bug. After completion `metrics` uses the log's revision count
> instead, since the item stats collapse to `1/1`.
>
> **Resolution.** Log timestamps are second-resolution, so sub-second per-revision
> work shows `0s`.

## Local registry

Only `create`, `run`, and `track` add jobs to the registry. Read-only commands
(`status`, `metrics`, `wait`, `results`, `logs`, `cancel`, `restart`) work on any
job by ID but never start tracking one they haven't seen — they only refresh jobs
that are already tracked. Use `sj track <id>` to adopt a job, `sj forget <id>` to
stop tracking it locally.

Jobs are tracked in a `jobs.json` file. Each entry mirrors the `src` job fields
plus a local `label`, `last_checked`, and `results_file`. The store only reflects
jobs created or tracked through `sj`; the server remains the source of truth (the
registry is refreshed whenever you `status`, `wait`, `resume`, `metrics`, or
`list --refresh` a tracked job).

### Where the store lives

The registry directory is resolved in this order (highest precedence first):

1. `--store DIR` — a global flag (must come **before** the subcommand, git-style:
   `sj --store /srv/sj status 1210`). Best for explicit, one-off overrides.
2. `$SJ_DATA_DIR` — environment variable. Best for automation, containers, and
   CI: set it once and every invocation uses it.
3. `$XDG_DATA_HOME/sj-cli`
4. `~/.local/share/sj-cli` (default)

The directory is created on demand. Each store is independent, so you can keep
separate registries per project, user, or service account.
