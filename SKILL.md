---
name: managing-search-jobs
description: "Run and manage long-running Sourcegraph exhaustive search jobs via the `sj` wrapper. Use when asked to run an exhaustive/long search, search across many repos or revisions (rev:*), export large result sets, or track/resume search jobs."
---

# Managing Search Jobs (`sj`)

`sj` is a wrapper around `src search-jobs` for driving Sourcegraph **exhaustive
search jobs** — searches too large for interactive search (many repos, `rev:*`,
`count:all`, `type:commit` over long histories). Jobs run server-side, take a
while, and produce large JSONL result sets.

`sj` adds: a **local registry** of your jobs (with labels), **blocking waits**,
**interrupt recovery**, **result reshaping**, and **timing metrics**.

## Setup

- `sj` is the Python script in this repo (`./sj`). Invoke it directly, or via
  its absolute path if running from elsewhere. Stdlib-only; needs `python3`.
- Requires the `src` CLI on `PATH`, configured with `SRC_ENDPOINT` and
  `SRC_ACCESS_TOKEN`. Verify with `sj remote-list --limit 1`.
- Always pass `--json` when you need to parse output programmatically.
- The local job registry defaults to `~/.local/share/sj-cli/`. Override it with
  `$SJ_DATA_DIR` or the global `sj --store DIR ...` flag (flag goes before the
  subcommand).

## Core workflow

```sh
# One-shot: create, poll to completion, save + summarize results
sj run '<query>' --label my-search --out results.jsonl

# Or decouple create from collection (better for very long jobs):
sj create '<query>' --label my-search   # returns immediately
sj wait my-search                        # block until terminal
sj results my-search --format files      # reshape without dumping raw JSONL
```

The query is a normal Sourcegraph query, e.g.
`repo:^github\.com/sourcegraph/sourcegraph$ rev:*refs/heads/* type:commit count:all foo patternType:keyword`.

## Critical things to know

- **Don't dump raw results into context.** Result files are JSONL and can be
  huge (full match context + offset metadata per match). Use `sj results
  <job> --format <mode>`:
  `files` (paths), `count` (`--by-file`), `locations` (`path:line:col`),
  `lines` (matched line), `matches` (matched substring only), `jsonl` (raw).
  Add `--max-line-length N`, `--limit N`, `--with-repo`. Save the full set with
  `--out file.jsonl`, then reshape later with `sj format file.jsonl --format …`.

- **"items" are NOT repositories.** Progress like `2/23 items` counts work units
  = `1 (job) + 1 per repo + 1 per repo-revision`. A single-repo HEAD search shows
  `3` items; a `rev:*` search grows as revisions are discovered. An early
  `1/2 items` on a one-repo `rev:*` query is normal, not a bug.

- **Jobs survive interruptions.** `run` records the job (ID, label, intended
  `--out`) the instant it's created, before polling. If a `run` is killed or
  times out, the job keeps running server-side. Reconnect with:
  `sj resume my-search` (waits if needed, then downloads to the original `--out`).

- **Referring to a job:** use the label, the numeric ID (e.g. `1210`), or the
  full base64 ID. `sj` encodes numeric IDs for you (`src` only accepts base64).

- **`sj metrics <job>` gives true timing without waiting** — run/total time,
  revision count, and per-revision stats for a finished job. Add `--results` for
  match counts and throughput.

## Command reference

| Command | Purpose |
|---|---|
| `sj run <query>` | Create + wait + fetch results (one-shot) |
| `sj create <query>` | Create and track; return immediately |
| `sj list [--refresh]` | List locally tracked jobs |
| `sj status <job>` | Current state / progress |
| `sj wait <job>` | Block until terminal |
| `sj resume <job>` | Reconnect to an interrupted run |
| `sj results <job> [--format … --out …]` | Fetch / reshape / save results |
| `sj format <file\|-> [--format …]` | Reshape a saved results file |
| `sj logs <job> [--out …]` | Per-repo logs (CSV) |
| `sj metrics [job] [--results]` | True timing (from logs) & throughput; no arg = aggregate |
| `sj track <id> [--label …]` | Adopt an existing job into tracking |
| `sj forget <job>` | Stop tracking locally (job stays on server) |
| `sj cancel/restart/delete <job>` | Cancel / restart / delete (server) |
| `sj remote-list [--limit N]` | Global list across all users (escape hatch) |

Common flags: `--label`, `--out`, `--json`, `--interval`/`--timeout` (polling).
Only `run`, `create`, and `track` add to the local registry; everything else is
read-only on untracked jobs. Run `sj <command> -h` for full options.

## Exit codes (for `run` / `wait` / `resume`)

`0` completed · `1` usage/`src` error · `2` non-success terminal state
(`FAILED`/`ERRORED`/`CANCELED`) · `3` `--timeout` exceeded while still running.

## Guidance

- Prefer `create` + `wait`/`resume` over a single long-blocking `run` for jobs
  expected to take many minutes — it survives client restarts cleanly.
- Always set a `--label` so you (and later commands) can refer to the job easily.
- When reporting results to the user, lead with `--format count` /
  `--format files`, and only pull `lines`/`matches` (with `--limit`) as needed.
- For full data, save with `--out` and reshape on disk rather than re-fetching.
