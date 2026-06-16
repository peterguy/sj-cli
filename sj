#!/usr/bin/env python3
"""sj — an agent-friendly wrapper around `src search-jobs`.

Why this exists (gaps in the raw `src search-jobs` CLI):
  1. `src search-jobs create` requires flags BEFORE the query (Go flag parsing
     stops at the first positional arg). `sj` handles arg ordering for you.
  2. `src search-jobs list` is GLOBAL: it shows every user's jobs on the
     instance, so it's useless for "which jobs did I create?". `sj` keeps a
     local registry of the jobs it created, with optional human labels.
  3. There is no blocking wait. `sj wait` / `sj run` poll until a terminal
     state so an agent can create-then-collect in one step.
  4. Results are large JSONL. `sj results` saves to a file and prints a compact
     summary (count + sample) instead of flooding stdout/agent context.

This wrapper shells out to `src` and stays a thin, transparent layer:
  - Every command accepts a tracked job by its full ID *or* by a local label.
  - Anything `src` knows that `sj` doesn't is reachable via `sj remote-list`.

State machine: QUEUED -> PROCESSING -> {COMPLETED, FAILED, ERRORED, CANCELED}
"""

import argparse
import base64
import csv
import io
import json
import os
import subprocess
import sys
import time
from datetime import datetime, timezone

TERMINAL_STATES = {"COMPLETED", "FAILED", "ERRORED", "CANCELED"}
ACTIVE_STATES = {"QUEUED", "PROCESSING"}


# --------------------------------------------------------------------------
# Local registry
# --------------------------------------------------------------------------
# Directory holding jobs.json. Resolution order (highest precedence first):
#   1. --store DIR            (set by main() from the CLI flag)
#   2. $SJ_DATA_DIR           (env var; best for automation/containers/CI)
#   3. $XDG_DATA_HOME/sj-cli
#   4. ~/.local/share/sj-cli
_store_dir_override = None


def store_dir():
    if _store_dir_override:
        return os.path.expanduser(_store_dir_override)
    env = os.environ.get("SJ_DATA_DIR")
    if env:
        return os.path.expanduser(env)
    base = os.environ.get("XDG_DATA_HOME") or os.path.expanduser("~/.local/share")
    return os.path.join(base, "sj-cli")


def store_path():
    d = store_dir()
    os.makedirs(d, exist_ok=True)
    return os.path.join(d, "jobs.json")


def load_store():
    p = store_path()
    if not os.path.exists(p):
        return {"jobs": {}}
    try:
        with open(p) as f:
            data = json.load(f)
        data.setdefault("jobs", {})
        return data
    except (json.JSONDecodeError, OSError):
        return {"jobs": {}}


def save_store(data):
    p = store_path()
    tmp = p + ".tmp"
    with open(tmp, "w") as f:
        json.dump(data, f, indent=2)
    os.replace(tmp, p)


def _apply_job(entry, job, label, extra):
    entry.update(
        {
            "id": job["ID"],
            "query": job.get("Query", entry.get("query")),
            "state": job.get("State", entry.get("state")),
            "username": job.get("Creator", {}).get("Username", entry.get("username")),
            "created_at": job.get("CreatedAt", entry.get("created_at")),
            "started_at": job.get("StartedAt", entry.get("started_at")),
            "finished_at": job.get("FinishedAt", entry.get("finished_at")),
            "url": job.get("URL", entry.get("url")),
            "log_url": job.get("LogURL", entry.get("log_url")),
            "repo_stats": job.get("RepoStats", entry.get("repo_stats")),
            "last_checked": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        }
    )
    if label:
        entry["label"] = label
    if extra:
        entry.update(extra)
    return entry


def record_job(job, label=None, extra=None, create=True):
    """Insert/update a job in the local registry from a `src` job dict.

    With create=False, an *untracked* job is NOT added: a transient entry is
    returned for display only (so read-only commands like `status`/`metrics`
    don't silently start tracking arbitrary jobs). Already-tracked jobs are
    always refreshed.
    """
    store = load_store()
    jid = job["ID"]
    if jid not in store["jobs"] and not create:
        return _apply_job({}, job, label, extra)  # transient, not persisted
    entry = _apply_job(store["jobs"].get(jid, {}), job, label, extra)
    store["jobs"][jid] = entry
    save_store(store)
    return entry


def normalize_id(ref):
    """Encode a numeric or `SearchJob:N` reference into the GraphQL ID `src` wants.

    A job's GraphQL ID is base64("SearchJob:<n>"), e.g. 1210 -> U2VhcmNoSm9iOjEyMTA=.
    The bare number is what shows up in the export URL (.../export/1210.jsonl).
    Full base64 IDs and anything else are returned unchanged.
    """
    raw = None
    if ref.isdigit():
        raw = f"SearchJob:{ref}"
    elif ref.startswith("SearchJob:") and ref.split(":", 1)[1].isdigit():
        raw = ref
    if raw:
        return base64.b64encode(raw.encode()).decode()
    return ref


def display_id(jid):
    """Decode a GraphQL job ID to its short numeric form for display.

    base64("SearchJob:1210") -> "1210". Returns the input unchanged if it isn't
    a recognizable SearchJob ID.
    """
    try:
        decoded = base64.b64decode(jid).decode()
        if decoded.startswith("SearchJob:"):
            return decoded.split(":", 1)[1]
    except (ValueError, UnicodeDecodeError):
        pass
    return jid


def resolve_id(ref):
    """Resolve a user-supplied reference (label, numeric ID, or full ID) to a job ID."""
    store = load_store()
    if ref in store["jobs"]:
        return ref
    matches = [j["id"] for j in store["jobs"].values() if j.get("label") == ref]
    if len(matches) == 1:
        return matches[0]
    if len(matches) > 1:
        die(f"label {ref!r} is ambiguous; matches {len(matches)} jobs: {matches}")
    # Not a known label: accept numeric / SearchJob:N forms, else assume it's
    # already a full ID and let `src` validate it.
    return normalize_id(ref)


# --------------------------------------------------------------------------
# src invocation
# --------------------------------------------------------------------------
def run_src(args, capture=True):
    cmd = ["src", "search-jobs"] + args
    try:
        proc = subprocess.run(cmd, capture_output=capture, text=True)
    except FileNotFoundError:
        die("`src` CLI not found on PATH. Install it: https://github.com/sourcegraph/src-cli")
    if proc.returncode != 0:
        msg = (proc.stderr or proc.stdout or "").strip() if capture else ""
        die(f"`{' '.join(cmd)}` failed (exit {proc.returncode}): {msg}")
    return proc.stdout if capture else ""


def src_json(args):
    # `src` uses Go flag parsing, which stops at the first positional arg, so
    # flags MUST come before positionals (e.g. the query/id). Insert -json
    # immediately after the subcommand name.
    out = run_src([args[0], "-json"] + args[1:])
    try:
        return json.loads(out)
    except json.JSONDecodeError:
        die(f"could not parse JSON from `src search-jobs {' '.join(args)}`:\n{out}")


# --------------------------------------------------------------------------
# helpers
# --------------------------------------------------------------------------
def die(msg, code=1):
    print(f"error: {msg}", file=sys.stderr)
    sys.exit(code)


def fmt_job(entry):
    rs = entry.get("repo_stats") or {}
    total = rs.get("Total", 0)
    done = rs.get("Completed", 0)
    failed = rs.get("Failed", 0)
    progress = f"{done}/{total} items" + (f", {failed} failed" if failed else "")
    label = f"[{entry['label']}] " if entry.get("label") else ""
    return (
        f"{label}{display_id(entry['id'])}  {entry.get('state','?'):<10} {progress}\n"
        f"    query: {entry.get('query','')}"
    )


def get_job(jid):
    job = src_json(["get", jid])
    # `src get` returns a single object
    return job


def try_fetch_logs(jid):
    """Fetch a job's log CSV, returning None on any failure (best-effort)."""
    try:
        return run_src(["logs", jid])
    except SystemExit:
        return None


# --------------------------------------------------------------------------
# Timing / metrics
#
# The server stamps CreatedAt, StartedAt and FinishedAt, so we can measure how
# long a search took WITHOUT waiting on it -- a single `get` on a finished job
# is enough. Caveat: these timestamps are second-resolution, so jobs that run
# in well under a second report 0s.
# --------------------------------------------------------------------------
def parse_ts(s):
    if not s:
        return None
    try:
        return datetime.strptime(s, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc)
    except ValueError:
        try:
            return datetime.fromisoformat(s.replace("Z", "+00:00"))
        except ValueError:
            return None


def fmt_dur(secs):
    if secs is None:
        return "?"
    secs = int(round(secs))
    if secs < 60:
        return f"{secs}s"
    m, s = divmod(secs, 60)
    if m < 60:
        return f"{m}m{s}s"
    h, m = divmod(m, 60)
    return f"{h}h{m}m{s}s"


def compute_metrics(entry, now=None, results_raw=None, log_metrics=None):
    created = parse_ts(entry.get("created_at"))
    started = parse_ts(entry.get("started_at"))
    finished = parse_ts(entry.get("finished_at"))
    state = entry.get("state")
    now = now or datetime.now(timezone.utc)
    lm = log_metrics

    queued = (started - created).total_seconds() if created and started else None

    # Duration: the log (per-revision started_at/finished_at) is the only
    # reliable source for completed jobs -- the job-level FinishedAt is stamped
    # early and never reflects the true multi-revision runtime. Fall back to the
    # API timestamps only when the log is missing/empty.
    log_finish = parse_ts(lm.get("wall_finish")) if lm else None
    if lm and lm.get("wall_seconds") is not None:
        ran = lm["wall_seconds"]
        duration_source = "logs"
    elif started and finished:
        ran = (finished - started).total_seconds()
        duration_source = "api"
    elif started and state == "PROCESSING":
        ran = (now - started).total_seconds()  # elapsed so far
        duration_source = "api"
    else:
        ran = None
        duration_source = None

    end = log_finish or finished
    if created and end:
        total = (end - created).total_seconds()
    elif created and state in ACTIVE_STATES:
        total = (now - created).total_seconds()
    else:
        total = None

    rs = entry.get("repo_stats") or {}
    m = {
        "id": entry.get("id"),
        "label": entry.get("label"),
        "state": state,
        "finished": state in TERMINAL_STATES,
        "created_at": entry.get("created_at"),
        "started_at": entry.get("started_at"),
        "finished_at": entry.get("finished_at"),
        "queued_seconds": queued,
        "run_seconds": ran,
        "total_seconds": total,
        "duration_source": duration_source,
        # NOTE: these are SearchJobStats "items", NOT repositories. The server
        # counts 1 (the search job) + 1 per repo + 1 per repo-revision, so even a
        # single-repo HEAD search reports 3, and rev:* searches grow as
        # revisions are discovered during processing. After completion the
        # per-revision rows are cleaned up and this collapses to 1/1 -- use the
        # log's revision count for the real number of units searched.
        "items_total": rs.get("Total"),
        "items_completed": rs.get("Completed"),
        "items_failed": rs.get("Failed"),
        "items_in_progress": rs.get("InProgress"),
    }
    if lm:
        m["log"] = lm
    if results_raw is not None:
        objs = parse_jsonl(results_raw)
        nmatches = sum(sum(1 for _ in iter_locations(o)) for o in objs)
        m["result_files"] = len(objs)
        m["result_matches"] = nmatches
        if ran and ran > 0:
            processed = lm["revisions"] if lm else (rs.get("Completed") or 0)
            m["revisions_per_sec"] = round(processed / ran, 2)
            m["matches_per_sec"] = round(nmatches / ran, 2)
    return m


def print_metrics(m):
    label = f"[{m['label']}] " if m.get("label") else ""
    print(f"{label}{display_id(m['id'])}  {m['state']}")
    suffix = "" if m["finished"] else "  (elapsed; still running)"
    src = m.get("duration_source")
    src_tag = "  (from API; no log)" if src == "api" else ""
    print(f"  queued:  {fmt_dur(m['queued_seconds']):>8}")
    print(f"  ran:     {fmt_dur(m['run_seconds']):>8}{suffix}{src_tag}")
    print(f"  total:   {fmt_dur(m['total_seconds']):>8}")
    lm = m.get("log")
    if lm:
        statuses = ", ".join(f"{n} {s}" for s, n in sorted(lm["status"].items()))
        print(f"  revisions: {lm['revisions']} ({statuses})")
        print(f"  per-rev:   avg {fmt_dur(lm['rev_avg'])}, median {fmt_dur(lm['rev_median'])}, "
              f"max {fmt_dur(lm['rev_max'])}, summed {fmt_dur(lm['rev_sum'])}")
        if lm.get("failures"):
            print(f"  failures:  {len(lm['failures'])} (e.g. {lm['failures'][0]})")
    else:
        print(
            f"  items:   {m.get('items_completed', 0)}/{m.get('items_total', 0)} completed"
            + (f", {m['items_failed']} failed" if m.get("items_failed") else "")
            + (f", {m['items_in_progress']} in progress" if m.get("items_in_progress") else "")
        )
    if "result_matches" in m:
        print(f"  results: {m['result_matches']} matches in {m['result_files']} files")
    if "matches_per_sec" in m:
        print(f"  rate:    {m['revisions_per_sec']} revs/s, {m['matches_per_sec']} matches/s")


def compute_log_metrics(raw_csv):
    """Derive real per-revision timing from a job's log CSV.

    For a COMPLETED exhaustive job, the job-level StartedAt/FinishedAt and
    RepoStats are unreliable -- FinishedAt is stamped almost immediately and the
    per-revision rows are cleaned up (RepoStats collapses to 1/1). The log is
    the source of truth: one row per repo-revision with started_at/finished_at.
    """
    if not raw_csv:
        return None
    rows = list(csv.DictReader(io.StringIO(raw_csv)))
    if not rows:
        return None

    def ts(s):
        try:
            return datetime.strptime(s, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc)
        except (ValueError, TypeError):
            return None

    starts, fins, durs, status, failures = [], [], [], {}, []
    for r in rows:
        st, fn = ts(r.get("started_at")), ts(r.get("finished_at"))
        if st:
            starts.append(st)
        if fn:
            fins.append(fn)
        if st and fn:
            durs.append((fn - st).total_seconds())
        s = r.get("status", "") or "unknown"
        status[s] = status.get(s, 0) + 1
        msg = (r.get("failure_message") or "").strip()
        if msg:
            failures.append(f"{r.get('revision', '?')}: {msg}")

    durs_sorted = sorted(durs)
    median = durs_sorted[len(durs_sorted) // 2] if durs_sorted else None
    return {
        "revisions": len(rows),
        "status": status,
        "failures": failures,
        "wall_start": min(starts).strftime("%Y-%m-%dT%H:%M:%SZ") if starts else None,
        "wall_finish": max(fins).strftime("%Y-%m-%dT%H:%M:%SZ") if fins else None,
        "wall_seconds": (max(fins) - min(starts)).total_seconds() if starts and fins else None,
        "rev_sum": sum(durs) if durs else None,
        "rev_avg": (sum(durs) / len(durs)) if durs else None,
        "rev_median": median,
        "rev_max": max(durs) if durs else None,
    }


def print_json(obj):
    print(json.dumps(obj, indent=2))


# --------------------------------------------------------------------------
# commands
# --------------------------------------------------------------------------
def cmd_create(args):
    job = src_json(["create", args.query])
    entry = record_job(job, label=args.label)
    if args.json:
        print_json(entry)
    else:
        print(fmt_job(entry))


def wait_for(jid, interval, timeout, as_json):
    """Poll a job until it reaches a terminal state. Returns (entry, state).

    Each poll refreshes the local registry, so interrupting at any point leaves
    the latest known state on disk -- the job keeps running server-side and can
    be reconnected later with `sj wait`/`sj resume`/`sj status`.
    """
    start = time.time()
    while True:
        entry = record_job(get_job(jid), create=False)
        state = entry.get("state")
        if not as_json:
            rs = entry.get("repo_stats") or {}
            print(
                f"\r{display_id(jid)} {state} "
                f"({rs.get('Completed',0)}/{rs.get('Total',0)} items, "
                f"{int(time.time()-start)}s)   ",
                end="", file=sys.stderr, flush=True,
            )
        if state in TERMINAL_STATES:
            if not as_json:
                print(file=sys.stderr)
            return entry, state
        if timeout and (time.time() - start) > timeout:
            die(f"timed out after {timeout}s; job still {state}", code=3)
        time.sleep(interval)


def finish_job(entry, state, out, head, as_json):
    """After a job is terminal: fetch results if completed, print, and exit."""
    if state != "COMPLETED":
        if as_json:
            print_json(entry)
        else:
            print(fmt_job(entry))
        die(f"job ended in non-success state {state}", code=2)
    summary = collect_results(entry["id"], out=out, head=head)
    if as_json:
        print_json({**entry, "results": summary})
    else:
        print(fmt_job(entry))
        print_results_summary(summary)


def cmd_wait(args):
    jid = resolve_id(args.id)
    entry, state = wait_for(jid, args.interval, args.timeout, args.json)
    if args.json:
        print_json(entry)
    else:
        print(fmt_job(entry))
    sys.exit(0 if state == "COMPLETED" else 2)


def cmd_run(args):
    job = src_json(["create", args.query])
    # Persist the intended output destination immediately, so the run can be
    # recovered (resumed) even if interrupted before results are fetched.
    entry = record_job(job, label=args.label, extra={
        "out": os.path.abspath(args.out) if args.out else None,
        "head": args.head,
    })
    jid = entry["id"]
    handle = args.label or display_id(jid)
    if not args.json:
        print(f"created {display_id(jid)} (tracked as {handle!r})", file=sys.stderr)
        print(f"safe to interrupt -- reconnect with: sj resume {handle}",
              file=sys.stderr)
    entry, state = wait_for(jid, args.interval, args.timeout, args.json)
    finish_job(entry, state, args.out, args.head, args.json)


def cmd_resume(args):
    """Reconnect to a previously created job: wait if needed, then collect results.

    Useful after an interrupted `sj run` (Ctrl-C, closed laptop, timeout). The
    job runs server-side regardless; this picks up where you left off, writing
    results to the original --out unless you override it.
    """
    jid = resolve_id(args.id)
    saved = load_store()["jobs"].get(jid, {})
    out = args.out if args.out is not None else saved.get("out")
    head = args.head if args.head is not None else saved.get("head", 5)
    entry = record_job(get_job(jid), create=False)
    state = entry.get("state")
    if state not in TERMINAL_STATES:
        entry, state = wait_for(jid, args.interval, args.timeout, args.json)
    finish_job(entry, state, out, head, args.json)


# --------------------------------------------------------------------------
# Result reshaping
#
# A results file is JSON Lines: one JSON object per matched item. The common
# `type:"content"` record is what makes files large -- each carries
# `chunkMatches[]`, and every chunk holds the full surrounding context text
# plus `ranges` metadata (offset/line/column for start & end of every match).
# The matched substrings themselves are tiny by comparison. These helpers let
# you project the data down to just what you need.
#
# NOTE: exported line/column numbers are 0-based; we display them +1 (grep style).
# --------------------------------------------------------------------------
FORMAT_MODES = ("summary", "files", "count", "locations", "lines", "matches", "jsonl")


def _clean(s, max_len=0):
    s = (s or "").replace("\n", "\\n").replace("\t", " ")
    if max_len and len(s) > max_len:
        return s[:max_len] + "\u2026"
    return s


def iter_locations(obj):
    """Yield one dict per match within a JSONL record, normalized across types.

    Keys: repo, path, line (0-based|None), col (0-based|None), matched, line_text.
    """
    typ = obj.get("type")
    repo = obj.get("repository", "")
    path = obj.get("path", "")
    if typ == "content":
        cms = obj.get("chunkMatches") or []
        if not cms:
            yield {"repo": repo, "path": path, "line": None, "col": None,
                   "matched": "", "line_text": ""}
            return
        for cm in cms:
            content = cm.get("content", "") or ""
            cs = cm.get("contentStart") or {}
            cs_off, cs_line = cs.get("offset", 0), cs.get("line", 0)
            clines = content.split("\n")
            ranges = cm.get("ranges") or []
            if not ranges:
                bl = cm.get("bestLineMatch", cs_line)
                li = bl - cs_line
                lt = clines[li] if 0 <= li < len(clines) else content
                yield {"repo": repo, "path": path, "line": bl, "col": 0,
                       "matched": "", "line_text": lt}
                continue
            for r in ranges:
                s, e = r.get("start") or {}, r.get("end") or {}
                line, col = s.get("line", cs_line), s.get("column", 0)
                so, eo = s.get("offset"), e.get("offset")
                matched = ""
                if so is not None and eo is not None:
                    a, b = so - cs_off, eo - cs_off
                    if 0 <= a <= b <= len(content):
                        matched = content[a:b]
                li = line - cs_line
                lt = clines[li] if 0 <= li < len(clines) else ""
                yield {"repo": repo, "path": path, "line": line, "col": col,
                       "matched": matched, "line_text": lt}
    elif typ == "path":
        yield {"repo": repo, "path": path, "line": None, "col": None,
               "matched": path, "line_text": path}
    elif typ == "symbol":
        for sym in obj.get("symbols") or []:
            name = sym.get("name", "")
            yield {"repo": repo, "path": path, "line": sym.get("line"), "col": None,
                   "matched": name, "line_text": f"{sym.get('kind','')} {name}".strip()}
    elif typ == "commit":
        msg = (obj.get("message") or "").split("\n")[0]
        yield {"repo": repo, "path": (obj.get("oid", "") or "")[:12], "line": None,
               "col": None, "matched": msg, "line_text": msg}
    elif typ == "repo":
        yield {"repo": repo, "path": "", "line": None, "col": None,
               "matched": repo, "line_text": obj.get("description", "")}
    else:
        yield {"repo": repo, "path": path, "line": None, "col": None,
               "matched": "", "line_text": ""}


def parse_jsonl(raw):
    objs = []
    for ln in raw.splitlines():
        ln = ln.strip()
        if not ln:
            continue
        try:
            objs.append(json.loads(ln))
        except json.JSONDecodeError:
            continue
    return objs


def format_results(raw, mode, max_len=0, limit=0, with_repo=False, by_file=False):
    if mode == "jsonl":
        out = [ln for ln in raw.splitlines() if ln.strip()]
        return "\n".join(out[:limit] if limit else out)

    objs = parse_jsonl(raw)

    def pfx(loc):
        return (loc["repo"] + "\t") if with_repo else ""

    if mode == "files":
        seen, out = set(), []
        for o in objs:
            repo, path = o.get("repository", ""), o.get("path", "")
            if not path and o.get("type") == "commit":
                path = (o.get("oid", "") or "")[:12]
            key = (repo, path) if with_repo else path
            if key in seen:
                continue
            seen.add(key)
            out.append((repo + "\t" + path) if with_repo else path)
            if limit and len(out) >= limit:
                break
        return "\n".join(out)

    if mode == "count":
        nmatches, files, repos, per_file = 0, set(), set(), {}
        for o in objs:
            repo, path = o.get("repository", ""), o.get("path", "")
            repos.add(repo)
            files.add((repo, path))
            c = sum(1 for _ in iter_locations(o))
            nmatches += c
            per_file[(repo, path)] = per_file.get((repo, path), 0) + c
        out = [f"{nmatches} matches in {len(files)} files across {len(repos)} repos"]
        if by_file:
            ranked = sorted(per_file.items(), key=lambda kv: -kv[1])
            for (repo, path), c in (ranked[:limit] if limit else ranked):
                label = (repo + "\t" + path) if with_repo else path
                out.append(f"{c}\t{label}")
        return "\n".join(out)

    # per-location modes: locations, lines, matches
    out, count, seen_lines = [], 0, set()
    for o in objs:
        for loc in iter_locations(o):
            line, col = loc["line"], loc["col"]
            lineno = "" if line is None else str(line + 1)
            colno = "" if col is None else str(col + 1)
            if mode == "locations":
                pos = loc["path"]
                if lineno:
                    pos += ":" + lineno
                if colno:
                    pos += ":" + colno
                rec = pfx(loc) + pos
            elif mode == "lines":
                key = (loc["repo"], loc["path"], line)
                if key in seen_lines:
                    continue
                seen_lines.add(key)
                pos = loc["path"] + (":" + lineno if lineno else "")
                rec = pfx(loc) + pos + ": " + _clean(loc["line_text"], max_len)
            elif mode == "matches":
                pos = loc["path"] + (":" + lineno if lineno else "") + (":" + colno if colno else "")
                rec = pfx(loc) + pos + ": " + _clean(loc["matched"], max_len)
            out.append(rec)
            count += 1
            if limit and count >= limit:
                return "\n".join(out)
    return "\n".join(out)


def collect_results(jid, out=None, head=0):
    """Fetch results JSONL, save to file if requested, return a compact summary."""
    raw = run_src(["results", jid])
    lines = [ln for ln in raw.splitlines() if ln.strip()]
    if out:
        with open(out, "w") as f:
            f.write(raw)
        store = load_store()
        if jid in store["jobs"]:
            store["jobs"][jid]["results_file"] = os.path.abspath(out)
            save_store(store)
    sample = []
    for ln in lines[: head or 0]:
        try:
            sample.append(json.loads(ln))
        except json.JSONDecodeError:
            sample.append(ln)
    return {"count": len(lines), "out": os.path.abspath(out) if out else None, "sample": sample}


def print_results_summary(summary):
    print(f"\nresults: {summary['count']} matches", end="")
    if summary["out"]:
        print(f" -> {summary['out']}")
    else:
        print(" (not saved; use --out to write JSONL)")
    for item in summary["sample"]:
        if isinstance(item, dict):
            path = item.get("path", "")
            repo = item.get("repository", "")
            print(f"  {repo}  {path}")
        else:
            print(f"  {item[:120]}")


def cmd_results(args):
    jid = resolve_id(args.id)
    raw = run_src(["results", jid])
    if args.out:
        with open(args.out, "w") as f:
            f.write(raw)
        store = load_store()
        if jid in store["jobs"]:
            store["jobs"][jid]["results_file"] = os.path.abspath(args.out)
            save_store(store)
    if args.format == "summary":
        lines = [ln for ln in raw.splitlines() if ln.strip()]
        summary = {"count": len(lines),
                   "out": os.path.abspath(args.out) if args.out else None,
                   "sample": [json.loads(ln) if ln.strip().startswith("{") else ln
                             for ln in lines[: args.head or 0]]}
        if args.json:
            print_json(summary)
        else:
            print_results_summary(summary)
        return
    print(format_results(raw, args.format, max_len=args.max_line_length,
                         limit=args.limit, with_repo=args.with_repo,
                         by_file=args.by_file))


def cmd_format(args):
    if args.file == "-":
        raw = sys.stdin.read()
    else:
        if not os.path.exists(args.file):
            die(f"no such file: {args.file}")
        with open(args.file) as f:
            raw = f.read()
    print(format_results(raw, args.format, max_len=args.max_line_length,
                         limit=args.limit, with_repo=args.with_repo,
                         by_file=args.by_file))


def cmd_logs(args):
    jid = resolve_id(args.id)
    extra = ["-out", args.out] if args.out else []
    out = run_src(["logs", jid] + extra)
    if args.out:
        print(f"logs -> {os.path.abspath(args.out)}")
    else:
        sys.stdout.write(out)


def cmd_status(args):
    jid = resolve_id(args.id)
    job = get_job(jid)
    entry = record_job(job, create=False)
    if args.json:
        print_json(entry)
    else:
        print(fmt_job(entry))


def job_log_metrics(jid, state):
    """Best-effort per-revision metrics from a job's log (None if no log yet)."""
    if state == "QUEUED":
        return None
    return compute_log_metrics(try_fetch_logs(jid))


def cmd_metrics(args):
    if args.id:
        jid = resolve_id(args.id)
        try:
            entry = record_job(get_job(jid), create=False)
        except SystemExit:
            entry = load_store()["jobs"].get(jid)
            if not entry:
                raise
        results_raw = None
        if args.results and entry.get("state") == "COMPLETED":
            results_raw = run_src(["results", jid])
        log_metrics = job_log_metrics(jid, entry.get("state"))
        m = compute_metrics(entry, results_raw=results_raw, log_metrics=log_metrics)
        if args.json:
            print_json(m)
        else:
            print_metrics(m)
        return

    # Aggregate over all locally tracked jobs.
    store = load_store()
    jobs = list(store["jobs"].values())
    if args.refresh:
        for j in jobs:
            if j.get("state") in ACTIVE_STATES:
                try:
                    record_job(get_job(j["id"]))
                except SystemExit:
                    pass
        jobs = list(load_store()["jobs"].values())
    metrics = [
        compute_metrics(j, log_metrics=job_log_metrics(j["id"], j.get("state")))
        for j in jobs
    ]
    if args.json:
        print_json(metrics)
        return
    if not metrics:
        print("no locally tracked jobs")
        return
    metrics.sort(key=lambda m: m.get("created_at") or "", reverse=True)
    for m in metrics:
        label = f"[{m['label']}] " if m.get("label") else ""
        print(f"{m['state']:<10} queued {fmt_dur(m['queued_seconds']):>6} "
              f"ran {fmt_dur(m['run_seconds']):>6} "
              f"total {fmt_dur(m['total_seconds']):>6}  {label}{display_id(m['id'])}")
    runs = [m["run_seconds"] for m in metrics
            if m["finished"] and m["run_seconds"] is not None]
    if runs:
        runs_sorted = sorted(runs)
        median = runs_sorted[len(runs_sorted) // 2]
        print(f"\n{len(runs)} finished: run time min {fmt_dur(min(runs))}, "
              f"median {fmt_dur(median)}, max {fmt_dur(max(runs))}, "
              f"avg {fmt_dur(sum(runs)/len(runs))}, total {fmt_dur(sum(runs))}")


def cmd_list(args):
    store = load_store()
    jobs = list(store["jobs"].values())
    if args.refresh:
        for j in jobs:
            if j.get("state") in ACTIVE_STATES or args.refresh == "all":
                try:
                    record_job(get_job(j["id"]))
                except SystemExit:
                    pass
        store = load_store()
        jobs = list(store["jobs"].values())
    jobs.sort(key=lambda j: j.get("created_at") or "", reverse=True)
    if args.state:
        jobs = [j for j in jobs if j.get("state") == args.state.upper()]
    if args.json:
        print_json(jobs)
        return
    if not jobs:
        print("no locally tracked jobs (use `sj create` / `sj run`)")
        return
    for j in jobs:
        print(fmt_job(j))


def cmd_cancel(args):
    jid = resolve_id(args.id)
    run_src(["cancel", jid])
    try:
        record_job(get_job(jid), create=False)
    except SystemExit:
        pass
    print(f"canceled {display_id(jid)}")


def cmd_restart(args):
    jid = resolve_id(args.id)
    job = src_json(["restart", jid])
    entry = record_job(job, create=False)
    print(fmt_job(entry))


def cmd_delete(args):
    jid = resolve_id(args.id)
    run_src(["delete", jid])
    store = load_store()
    if jid in store["jobs"] and not args.keep_local:
        del store["jobs"][jid]
        save_store(store)
    if args.keep_local:
        print(f"deleted {display_id(jid)} on server (kept local record)")
    else:
        print(f"deleted {display_id(jid)} on server and removed local tracking")


def cmd_track(args):
    # Adopt an existing job (created elsewhere) into the local registry.
    job = get_job(normalize_id(args.id))
    entry = record_job(job, label=args.label)
    print(fmt_job(entry))


def cmd_forget(args):
    store = load_store()
    jid = resolve_id(args.id)
    if jid in store["jobs"]:
        del store["jobs"][jid]
        save_store(store)
        print(f"forgot {display_id(jid)} (job still exists on server)")
    else:
        die(f"{args.id} not tracked locally")


def cmd_remote_list(args):
    extra = []
    if args.limit:
        extra += ["-limit", str(args.limit)]
    jobs = src_json(["list"] + extra)
    if args.json:
        print_json(jobs)  # canonical base64 IDs, like the other --json output
        return
    if not jobs:
        print("no search jobs")
        return
    for j in jobs:
        user = j.get("Creator", {}).get("Username") or "-"
        print(f"{display_id(j.get('ID','')):<6} {j.get('State',''):<10} "
              f"{user:<18} {j.get('Query','')}")


# --------------------------------------------------------------------------
# CLI
# --------------------------------------------------------------------------
def build_parser():
    p = argparse.ArgumentParser(
        prog="sj",
        description="Agent-friendly wrapper around `src search-jobs` with local job tracking.",
    )
    p.add_argument("--store", metavar="DIR",
                   help="directory for the local job registry "
                        "(overrides $SJ_DATA_DIR; default $XDG_DATA_HOME/sj-cli)")
    sub = p.add_subparsers(dest="cmd", required=True)

    def add_id(sp):
        sp.add_argument("id", help="job ID or local label")

    sp = sub.add_parser("create", help="create a job and track it locally")
    sp.add_argument("query", help="Sourcegraph search query")
    sp.add_argument("--label", help="local human-friendly name for this job")
    sp.add_argument("--json", action="store_true")
    sp.set_defaults(func=cmd_create)

    sp = sub.add_parser("run", help="create, wait for completion, and fetch results")
    sp.add_argument("query")
    sp.add_argument("--label")
    sp.add_argument("--out", help="write results JSONL to this file")
    sp.add_argument("--head", type=int, default=5, help="sample N results in summary")
    sp.add_argument("--interval", type=float, default=3.0, help="poll interval seconds")
    sp.add_argument("--timeout", type=float, default=0, help="give up after N seconds (0=never)")
    sp.add_argument("--json", action="store_true")
    sp.set_defaults(func=cmd_run)

    sp = sub.add_parser("wait", help="poll a job until it reaches a terminal state")
    add_id(sp)
    sp.add_argument("--interval", type=float, default=3.0)
    sp.add_argument("--timeout", type=float, default=0)
    sp.add_argument("--json", action="store_true")
    sp.set_defaults(func=cmd_wait)

    sp = sub.add_parser("resume", help="reconnect to a job after an interrupted run: wait then fetch results")
    add_id(sp)
    sp.add_argument("--out", default=None, help="override results file (default: the run's original --out)")
    sp.add_argument("--head", type=int, default=None, help="sample N results in summary")
    sp.add_argument("--interval", type=float, default=3.0)
    sp.add_argument("--timeout", type=float, default=0)
    sp.add_argument("--json", action="store_true")
    sp.set_defaults(func=cmd_resume)

    sp = sub.add_parser("status", help="get current state of a job")
    add_id(sp)
    sp.add_argument("--json", action="store_true")
    sp.set_defaults(func=cmd_status)

    sp = sub.add_parser("metrics", help="timing metrics for a job, or aggregate over tracked jobs")
    sp.add_argument("id", nargs="?", help="job ID or label (omit for aggregate over all tracked)")
    sp.add_argument("--results", action="store_true",
                    help="also fetch results to report match counts and throughput")
    sp.add_argument("--refresh", action="store_true",
                    help="(aggregate) refresh active jobs from server first")
    sp.add_argument("--json", action="store_true")
    sp.set_defaults(func=cmd_metrics)

    sp = sub.add_parser("list", help="list locally tracked jobs")
    sp.add_argument("--refresh", nargs="?", const="active", choices=["active", "all"],
                    help="refresh state from server (active jobs, or 'all')")
    sp.add_argument("--state", help="filter by state")
    sp.add_argument("--json", action="store_true")
    sp.set_defaults(func=cmd_list)

    sp = sub.add_parser("results", help="fetch results (JSONL); reshape, summarize, or save")
    add_id(sp)
    sp.add_argument("--out", help="write raw results JSONL to this file")
    sp.add_argument("--format", choices=FORMAT_MODES, default="summary",
                    help="output shape: summary|files|count|locations|lines|matches|jsonl")
    sp.add_argument("--max-line-length", type=int, default=0,
                    help="truncate displayed text at N chars (0=no limit)")
    sp.add_argument("--limit", type=int, default=0, help="max rows to print (0=all)")
    sp.add_argument("--with-repo", action="store_true", help="include repository name")
    sp.add_argument("--by-file", action="store_true", help="(count) break down per file")
    sp.add_argument("--head", type=int, default=5, help="(summary) sample N results")
    sp.add_argument("--json", action="store_true")
    sp.set_defaults(func=cmd_results)

    sp = sub.add_parser("format", help="reshape an existing results JSONL file (or '-' for stdin)")
    sp.add_argument("file", help="path to a results .jsonl file, or '-' for stdin")
    sp.add_argument("--format", choices=FORMAT_MODES, default="lines",
                    help="output shape: files|count|locations|lines|matches|jsonl")
    sp.add_argument("--max-line-length", type=int, default=0,
                    help="truncate displayed text at N chars (0=no limit)")
    sp.add_argument("--limit", type=int, default=0, help="max rows to print (0=all)")
    sp.add_argument("--with-repo", action="store_true", help="include repository name")
    sp.add_argument("--by-file", action="store_true", help="(count) break down per file")
    sp.set_defaults(func=cmd_format)

    sp = sub.add_parser("logs", help="fetch per-repo logs (CSV)")
    add_id(sp)
    sp.add_argument("--out", help="write logs CSV to this file")
    sp.set_defaults(func=cmd_logs)

    sp = sub.add_parser("cancel", help="cancel a running job")
    add_id(sp)
    sp.set_defaults(func=cmd_cancel)

    sp = sub.add_parser("restart", help="restart a job")
    add_id(sp)
    sp.set_defaults(func=cmd_restart)

    sp = sub.add_parser("delete", help="delete a job on the server and untrack it")
    add_id(sp)
    sp.add_argument("--keep-local", action="store_true", help="keep the local record")
    sp.set_defaults(func=cmd_delete)

    sp = sub.add_parser("track", help="adopt an existing job (by ID) into local tracking")
    sp.add_argument("id", help="job ID to start tracking")
    sp.add_argument("--label", help="local human-friendly name for this job")
    sp.set_defaults(func=cmd_track)

    sp = sub.add_parser("forget", help="remove a job from local tracking only")
    add_id(sp)
    sp.set_defaults(func=cmd_forget)

    sp = sub.add_parser("remote-list", help="passthrough to `src search-jobs list` (global)")
    sp.add_argument("--limit", type=int, default=10)
    sp.add_argument("--json", action="store_true")
    sp.set_defaults(func=cmd_remote_list)

    return p


def main():
    global _store_dir_override
    args = build_parser().parse_args()
    if args.store:
        _store_dir_override = args.store
    args.func(args)


if __name__ == "__main__":
    main()
