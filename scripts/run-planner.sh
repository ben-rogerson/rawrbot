#!/bin/bash
set -e

TASKS_TO_GENERATE=5
MAX_PENDING_TASKS=20

# Self-edit guard - see the same block in run-worker.sh. bash reads a script
# lazily by byte offset, so a concurrent `_meta` worker rewriting this file
# mid-run would make bash resume at a stale offset.
if [ -z "${RAWR_PLANNER_SNAPSHOT:-}" ]; then
  if RAWR_PLANNER_SNAPSHOT="$(mktemp -t run-planner.XXXXXX 2>/dev/null)" \
     && cat "${BASH_SOURCE[0]}" > "$RAWR_PLANNER_SNAPSHOT" 2>/dev/null; then
    RAWR_PLANNER_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    export RAWR_PLANNER_SNAPSHOT RAWR_PLANNER_SCRIPT_DIR
    exec bash "$RAWR_PLANNER_SNAPSHOT" "$@"
  fi
  unset RAWR_PLANNER_SNAPSHOT
  echo "run-planner: WARNING: could not snapshot script, running in place (self-edit unsafe)" >&2
fi
trap 'rm -f ${RAWR_PLANNER_SNAPSHOT:+"$RAWR_PLANNER_SNAPSHOT"}' EXIT

SCRIPT_DIR="${RAWR_PLANNER_SCRIPT_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
[ -f "${SCRIPT_DIR}/../.env" ] && source "${SCRIPT_DIR}/../.env"
source "${SCRIPT_DIR}/claude-run.sh"
WORKDIR="${WORKDIR:?WORKDIR must be set in .env}"
TODAY=$(date +%Y-%m-%d)
MEMORY_FILE="memory/${TODAY}.md"

# Enforce the rolling tasks.json archive window before any prompt assembly.
# Non-fatal: an un-trimmed prompt is degraded, a lost slot is worse.
bash "${SCRIPT_DIR}/trim-tasks.sh" || echo "run-planner: WARNING: trim-tasks failed, continuing with un-trimmed tasks.json" >&2

# Enforce the goals.md WHOLE-FILE byte budget before any prompt assembly.
# Non-fatal for the same reason as above. Exit 3 is not a failure: the file is
# still over cap with the dated block at its floor, so the Live rules need
# distilling - the planner's job, so the report is embedded as <goals_budget>.
GOALS_BUDGET_RC=0
GOALS_BUDGET_OUT=$(bash "${SCRIPT_DIR}/trim-goals.sh" 2>&1) || GOALS_BUDGET_RC=$?
[ -n "$GOALS_BUDGET_OUT" ] && echo "$GOALS_BUDGET_OUT"
GOALS_BUDGET_REPORT=""
if [ "$GOALS_BUDGET_RC" -eq 3 ]; then
  GOALS_BUDGET_REPORT="$GOALS_BUDGET_OUT"
elif [ "$GOALS_BUDGET_RC" -ne 0 ]; then
  echo "run-planner: WARNING: trim-goals failed, continuing with un-trimmed goals.md" >&2
fi
export GOALS_BUDGET_REPORT

# Enforce the memory/index.md WHOLE-FILE byte budget before any prompt assembly.
# Same shape as trim-goals above: it moves only dated bullets, and exit 3 means
# still over cap at the dated floor, so undated bullets need distilling - embedded
# as <memory_index_budget>. Non-fatal for the same reason as above.
MEMORY_INDEX_BUDGET_RC=0
MEMORY_INDEX_BUDGET_OUT=$(bash "${SCRIPT_DIR}/trim-memory-index.sh" 2>&1) || MEMORY_INDEX_BUDGET_RC=$?
[ -n "$MEMORY_INDEX_BUDGET_OUT" ] && echo "$MEMORY_INDEX_BUDGET_OUT"
MEMORY_INDEX_BUDGET_REPORT=""
if [ "$MEMORY_INDEX_BUDGET_RC" -eq 3 ]; then
  MEMORY_INDEX_BUDGET_REPORT="$MEMORY_INDEX_BUDGET_OUT"
elif [ "$MEMORY_INDEX_BUDGET_RC" -ne 0 ]; then
  echo "run-planner: WARNING: trim-memory-index failed, continuing with un-trimmed memory/index.md" >&2
fi
export MEMORY_INDEX_BUDGET_REPORT

# launchd agent health (read-only, once per local day shared with worker/cleanup,
# but re-run when today's state is older than AGENT_CHECK_MAX_AGE_MIN so the
# planner never embeds a pre-dawn verdict). Embedded as <agent_health>. Never blocks the slot.
export AGENT_CHECK_MAX_AGE_MIN="${AGENT_CHECK_MAX_AGE_MIN:-30}"
AGENT_CHECK_ONCE_PER_DAY="${AGENT_CHECK_ONCE_PER_DAY:-1}" bash "${SCRIPT_DIR}/check-agents.sh" \
  || echo "run-planner: agent check reported unacked errors or failed (see <agent_health>)" >&2

# goals.md is required - abort if missing
if [ ! -f "${WORKDIR}/goals.md" ]; then
  echo "[run-planner] ERROR: goals.md not found. Aborting." >&2
  exit 1
fi

# Bootstrap daily memory file if it doesn't exist
mkdir -p "${WORKDIR}/memory"
touch "${WORKDIR}/${MEMORY_FILE}"

# Collect projects listing (top-level directory names only)
PROJECTS_LIST=$(ls -d "${WORKDIR}/projects"/*/ 2>/dev/null | xargs -I{} basename {} | tr '\n' ', ' || echo "(none)")

# Collect existing plan filenames to avoid clashes
mkdir -p "${WORKDIR}/plans"
EXISTING_PLANS=$(ls "${WORKDIR}/plans"/*.md 2>/dev/null | xargs -I{} basename {} .md | tr '\n' ', ' || echo "(none)")

log_event() {
  local agent="$1" event="$2" detail="${3:-}"
  RAWR_AGENT="$agent" RAWR_EVENT="$event" RAWR_DETAIL="$detail" \
  python3 -c "
import json, datetime, os
entry = {'ts': datetime.datetime.utcnow().strftime('%Y-%m-%dT%H:%M:%SZ'),
         'agent': os.environ['RAWR_AGENT'], 'event': os.environ['RAWR_EVENT'],
         'detail': os.environ.get('RAWR_DETAIL', '')}
with open(os.environ.get('RAWR_EVENTS_LOG') or '${WORKDIR}/rawr-events.log', 'a') as f:
    f.write(json.dumps(entry) + '\n')
"
  # Copy the agent's state to data-hub when a run ends or skips. Not in tests, which set RAWR_EVENTS_LOG.
  if [ "$event" != "start" ] && [ -z "${RAWR_EVENTS_LOG:-}" ]; then "${WORKDIR}/scripts/hub-sync.sh" >/dev/null || true; fi
}

INITIAL_PLAN_COUNT=$(ls "${WORKDIR}/plans"/*.md 2>/dev/null | wc -l | tr -d ' ' || echo "0")
PENDING_COUNT=$(python3 -c "
import json, sys
try:
    data = json.load(open('${WORKDIR}/tasks.json'))
    tasks = data.get('tasks', data) if isinstance(data, dict) else data
    print(sum(1 for t in tasks if not t.get('completedAt')))
except Exception:
    print(0)
" 2>/dev/null || echo "0")

TS=$(date +%Y%m%dT%H%M%SZ)
LOG_FILE="${WORKDIR}/logs/planner-${TS}.jsonl"
mkdir -p "${WORKDIR}/logs"

# Build prompt via python to avoid shell quoting issues with file contents
PROMPT_FILE=$(mktemp)
trap 'rm -f "$PROMPT_FILE" ${RAWR_PLANNER_SNAPSHOT:+"$RAWR_PLANNER_SNAPSHOT"}' EXIT

python3 - "$WORKDIR" "$TODAY" "$MEMORY_FILE" "$PROJECTS_LIST" "$PROMPT_FILE" "$TASKS_TO_GENERATE" "$MAX_PENDING_TASKS" "$EXISTING_PLANS" <<'PYEOF'
import sys, os, json

workdir = sys.argv[1]
today = sys.argv[2]
memory_file = sys.argv[3]
projects_list = sys.argv[4]
prompt_file = sys.argv[5]
tasks_to_generate = sys.argv[6]
max_pending_tasks = sys.argv[7]
existing_plans = sys.argv[8]

def read_file(path, default="(empty)"):
    try:
        with open(path) as f:
            return f.read().strip() or default
    except FileNotFoundError:
        return default

# Prompt-size filter for the <progress> embed, in two layers.
# 1) Per-line cap (2026-09-02): clip each line at PROGRESS_LINE_MAX on a word
#    boundary. Its premise was "300 leaves the median line untouched and clips
#    only the tail" (median then 215 chars). By 2026-09-25 that had flipped:
#    62 of 111 embedded planner lines were clipped, the median embedded line was
#    341 chars (300 + a 50-char per-line marker, ~3.1KB of pure marker), and the
#    section sat at its implicit ceiling (~100 x 350B = 30.0KB, 23% of the
#    planner prompt). A row-count cap just moves growth into per-row prose.
# 2) Whole-section BYTE budget (2026-09-26): after clipping, fill from the
#    NEWEST line backwards until the next line would exceed PROGRESS_MAX_KB,
#    never below the PROGRESS_KEEP_MIN most-recent lines; output stays
#    chronological, and a one-line census heads the section and explains the
#    (now short) clip marker once.
# memory/progress.txt on disk is NOT modified - this is an embed-time view;
# scripts/cleanup.sh still bounds the file itself at 200 lines, and every other
# reader (the worker's Telegram line, the auditor's `auditor:` lookup,
# status.sh, progress-explorer) reads the full untruncated file from disk.
PROGRESS_LINE_MAX = 300
PROGRESS_TRUNC_MARKER = " \u2026[+]"
PROGRESS_WINDOW = 100
PROGRESS_MAX_KB = 20
PROGRESS_KEEP_MIN = 15
try:
    PROGRESS_MAX_KB = float(os.environ.get("PROGRESS_MAX_KB") or PROGRESS_MAX_KB)
    PROGRESS_KEEP_MIN = int(os.environ.get("PROGRESS_KEEP_MIN") or PROGRESS_KEEP_MIN)
except ValueError:
    pass


def cap_line(line, limit=PROGRESS_LINE_MAX):
    """Clip an over-long progress line on a word boundary. Blank and short
    lines pass through byte-for-byte. Any failure returns the line unchanged."""
    try:
        if limit <= 0 or len(line) <= limit:
            return line
        head = line[:limit]
        cut = head.rfind(" ")
        if cut > limit // 2:
            head = head[:cut]
        return head.rstrip() + PROGRESS_TRUNC_MARKER
    except Exception:
        return line


def apply_progress_budget(window, total):
    """Keep the newest lines that fit PROGRESS_MAX_KB (floor PROGRESS_KEEP_MIN),
    chronological order, prefixed by a census line."""
    cap = int(PROGRESS_MAX_KB * 1024) - 256  # room for the census line
    floor_bytes = PROGRESS_KEEP_MIN * (PROGRESS_LINE_MAX + len(PROGRESS_TRUNC_MARKER.encode()) + 1)
    if floor_bytes >= cap:
        print(f"progress budget: WARNING floor ({PROGRESS_KEEP_MIN} lines, up to {floor_bytes}B) "
              f">= cap ({cap}B) - the floor overrides the byte budget", file=sys.stderr)
    kept, used = [], 0
    for line in reversed(window):
        size = len(line.encode()) + 1
        if len(kept) >= PROGRESS_KEEP_MIN and used + size > cap:
            break
        kept.append(line)
        used += size
    kept.reverse()
    census = (f"# {len(kept)} of {len(window)} lines ({total} in file), {used / 1024:.1f}KB "
              f"(budget {PROGRESS_MAX_KB:g}KB, newest kept); lines ending \"{PROGRESS_TRUNC_MARKER.strip()}\" "
              f"are clipped at {PROGRESS_LINE_MAX} chars - full text and older lines in memory/progress.txt")
    return [census] + kept


def tail_file(path, n=PROGRESS_WINDOW, default="(empty)", line_max=PROGRESS_LINE_MAX):
    try:
        with open(path) as f:
            lines = f.readlines()
        window = lines[-n:]
        try:
            window = [cap_line(x.rstrip("\n"), line_max) for x in window]
            # Leading blank lines would waste budget and are stripped anyway.
            while window and not window[0].strip():
                window.pop(0)
            window = [x + "\n" for x in apply_progress_budget(window, len(lines))]
        except Exception:
            window = lines[-n:]
        return "".join(window).strip() or default
    except FileNotFoundError:
        return default

goals_md = read_file(os.path.join(workdir, "goals.md"))
# trim-goals.sh exit 3 report (exported by the shell above): goals.md is still
# over its whole-file cap with the dated block at its floor, and Live rules are
# never auto-archived. Empty string when under budget, so the prompt is unchanged.
goals_budget_report = os.environ.get("GOALS_BUDGET_REPORT", "").strip()
goals_budget_section = (
    "<goals_budget>\n" + goals_budget_report + "\n\n"
    "Required in STEP 4 this pass: distil goals.md's Live rules by at least the amount above - merge "
    "bullets that state one lesson from several incidents into one bullet each. Merging is allowed, "
    "dropping a constraint is not. Do not move Live rules to the archive by hand.\n"
    "</goals_budget>\n"
) if goals_budget_report else ""
# trim-memory-index.sh exit 3 report: memory/index.md is over its whole-file cap
# with the dated bullets at their floor. Empty when under budget.
memory_index_budget_report = os.environ.get("MEMORY_INDEX_BUDGET_REPORT", "").strip()
memory_index_budget_section = (
    "<memory_index_budget>\n" + memory_index_budget_report + "\n\n"
    "Required this pass: distil memory/index.md's undated bullets by at least the amount above. For each "
    "bullet you shrink, append its full original text verbatim to memory/index-key-decisions-archive.md under "
    "a `## Distilled " + today + "` heading, then replace it in index.md with a short form that keeps every "
    "still-reusable rule and names the archive. Merging is allowed, dropping a constraint is not. Never "
    "touch dated bullets or the pointer lines - the script owns those.\n"
    "</memory_index_budget>\n"
) if memory_index_budget_report else ""
# scripts/check-agents.sh state (logs/agent-check.state.json): the summary line
# (<=~620 B) plus one line per acked finding and per stale ack, the ack lines
# under their own byte cap (AGENT_HEALTH_ACK_MAX_B, causes shortened first, then
# youngest acked lines dropped; STALE ACK and ACK SCOPE MISS lines are never
# dropped). A scope miss is a live finding whose ack exists but does not cover
# the agent's exit code (check-agents.sh `exitCodes`). A
# state file without acked/staleAcks (old shape) renders the summary alone.
# Empty when the guard has never recorded, so the prompt is unchanged.
def build_agent_health(workdir, state_path=None):
    import json as _json
    try:
        with open(state_path or os.path.join(workdir, "logs", "agent-check.state.json")) as f:
            st = _json.load(f)
        summary = str(st.get("summary", "")).strip()[:640]
        if not summary:
            return ""
        try:
            cap = int(os.environ.get("AGENT_HEALTH_ACK_MAX_B", "1500"))
        except ValueError:
            cap = 1500
        acked = [a for a in (st.get("acked") or []) if isinstance(a, dict)]
        stale = [a for a in (st.get("staleAcks") or []) if isinstance(a, dict)]
        acked.sort(key=lambda a: -(a.get("ageDays") if isinstance(a.get("ageDays"), int) else -1))
        stale_lines = ["STALE ACK: %s/%s matched nothing since %s - remove it"
                       % (a.get("label", "?"), a.get("kind", "?"), a.get("unmatchedSince", "?")) for a in stale]
        stale_lines = ["ACK SCOPE MISS: %s %s exit %s is NOT acked (ack covers only %s) - investigate, do not widen the ack"
                       % (a.get("label", "?"), a.get("kind", "?"), a.get("exitCode", "?"), a.get("covers", "?"))
                       for a in (st.get("ackScopeMisses") or []) if isinstance(a, dict)] + stale_lines
        def render(cause_max, keep):
            lines = []
            for a in acked[:keep]:
                age = a.get("ageDays")
                line = "acked: %s %s %sd owner=%s" % (a.get("label", "?"), a.get("kind", "?"),
                                                      age if isinstance(age, int) else "?", a.get("owner", "?"))
                cause = " ".join(str(a.get("cause") or "").split())
                if cause_max and cause:
                    if len(cause) > cause_max:
                        head = (cause_max - 5) // 2  # clip the middle, the open action sits at the end
                        cause = cause[:head].rstrip() + " ... " + cause[-(cause_max - 5 - head):].lstrip()
                    line += " - " + cause
                lines.append(line)
            if keep < len(acked):
                lines.append("(+%d more acked - see scripts/check-agents.ack.json)" % (len(acked) - keep))
            return "\n".join(lines + stale_lines)
        ack_block = ""
        for cause_max, keep in ([(c, len(acked)) for c in (140, 100, 70, 40, 0)]
                                + [(0, k) for k in range(len(acked) - 1, -1, -1)]):
            ack_block = render(cause_max, keep)
            if len(ack_block.encode()) <= cap:
                break
        stale_note = ""
        try:
            import datetime as _dt
            age = (_dt.datetime.now(_dt.timezone.utc) - _dt.datetime.fromisoformat(st["ranAt"])).total_seconds() / 60
            if age > float(os.environ.get("AGENT_CHECK_MAX_AGE_MIN") or 30):
                stale_note = ("STALE: computed %s ago (the start-of-run check did not refresh it) - "
                              "verify with launchctl print before acting\n"
                              % ("%.1fh" % (age / 60) if age >= 90 else "%d min" % age))
        except Exception:
            pass
        return ("<agent_health ranAt=\"" + str(st.get("ranAt", "?")) + "\">\n" + stale_note + summary + "\n"
                + (ack_block + "\n" if ack_block else "")
                + "Unacked ERRORs are installed launchd agents that cannot run; acks live in "
                "scripts/check-agents.ack.json.\n</agent_health>\n")
    except Exception:
        return ""
agent_health_section = build_agent_health(workdir)
notes_md =read_file(os.path.join(workdir, "notes.md"))
# Prompt-size filter: pending tasks are embedded verbatim (the worker executes
# from them); completed tasks collapse to a one-line summary. tasks.json on disk
# is untouched - this is an embed-time view only, and any write must be built
# from the file read off disk. Falls back to the whole-file embed on any error.
def build_tasks_json(workdir):
    raw = read_file(os.path.join(workdir, "tasks.json"), "[]")
    note = ("Completed tasks below are summarised to one line for prompt size. "
            "tasks.json on disk holds the full records and is the source of "
            "truth for any read-modify-write.")
    try:
        data = json.loads(raw)
        tasks = data["tasks"] if isinstance(data, dict) else data
        if not isinstance(tasks, list):
            raise ValueError("unexpected tasks.json shape")
        out = []
        for t in tasks:
            if not isinstance(t, dict):
                raise ValueError("unexpected task shape")
            if t.get("completedAt") is None:
                out.append(t)
                continue
            draft = t.get("draft") or {}
            desc = draft.get("description") or t.get("description") or ""
            summary = " ".join(str(desc).split())
            if len(summary) > 160:
                summary = summary[:157].rstrip() + "..."
            out.append({
                "id": t.get("id"),
                "state": t.get("state"),
                "project": draft.get("project") or t.get("project"),
                "priority": draft.get("priority") or t.get("priority"),
                "completedAt": t.get("completedAt"),
                "summary": summary,
            })
        if isinstance(data, dict):
            result = dict(data)
            result["tasks"] = out
            result["_embedNote"] = note
        else:
            result = out
        return json.dumps(result, indent=2)
    except Exception:
        return raw

tasks_json = build_tasks_json(workdir)
# Prompt-size filter: memory/tasks-archive-index.txt is append-only (+1 row per
# completed task forever) and was the single largest prompt section on
# 2026-09-01 at 34.4KB / 187 rows. goals.md's live rules declare the
# phase-rollout era closed, so those numbered families collapse to ONE summary
# line each at embed time and every other row is emitted byte-for-byte in its
# original position. Open channels are never collapsed - notably
# portfolio-blog-*, which is drawn nearly every pass and whose 19 rows are its
# duplicate-check surface. The file on disk is not modified; read it directly
# when a specific archived task matters. Any error falls back to the verbatim
# whole-file embed.
CLOSED_FAMILIES = [
    ("deploy-batch-*", ("deploy-batch-",),
     "batched Cloudflare Workers/Pages deployments of the Hono+Lowdb SPA fleet"),
    ("vitest-coverage-*", ("vitest-coverage-", "vitest-unit-coverage-rollout"),
     "Vitest unit suites + per-file coverage gates rolled across the fleet"),
    ("property-based-testing-*", ("property-based-testing-",),
     "fast-check property tests layered onto already-vitest-covered projects"),
    ("hono-integration-tests-*", ("hono-integration-tests-",),
     "in-memory Hono app.request() integration suites rolled across the fleet"),
    ("hono-rpc-*", ("hono-rpc-",),
     "Hono RPC migration replacing hand-written fetch wrappers with typed clients"),
    ("ai-eval-harness-*", ("ai-eval-harness",),
     "Evalite eval suites added to the AI-powered projects"),
    ("resend-email-*", ("resend-email-", "resend-transactional-email"),
     "Resend transactional email flows + the shared email-template package"),
    ("portfolio-e2e-expansion-*", ("portfolio-e2e-expansion",),
     "Playwright target-count expansion of the cross-project e2e suite"),
]
# Whole-section byte budget (added 2026-09-19). The family collapse above is a
# one-off content fix; the file still gains ~1 row (~185B) per completed task
# forever. Over ARCHIVE_INDEX_MAX_KB the OLDEST full rows (by completedAt from
# memory/tasks-archive.json) are DEGRADED to their bare id, never deleted - an
# id-only row still answers "has this been done?", so the dedupe contract holds
# for every task ever archived. Rows with no completedAt, family-summary lines
# and # comments are never degraded, so a missing date can't push a recent row
# to the front of the queue. Floor check (memory-index lesson: a floor >= cap
# makes a budget a silent no-op): the non-degradable weight - comments, family
# lines, dateless rows, every degradable row at id-only, census - measured
# 2026-09-19 at 5.5KB (ARCHIVE_INDEX_MAX_KB=1 run) vs a 20KB cap, so the cap
# binds with ~14.5KB of full-row headroom (~100 full rows kept). The floor grows
# ~40B per archived task, so it reaches the cap after ~350 more tasks; if it
# ever does, the census says so instead of pretending to fit.
ARCHIVE_INDEX_MAX_KB = 20
try:
    ARCHIVE_INDEX_MAX_KB = float(os.environ.get("ARCHIVE_INDEX_MAX_KB") or ARCHIVE_INDEX_MAX_KB)
except ValueError:
    pass
def apply_archive_budget(out, stamps):
    cap = int(ARCHIVE_INDEX_MAX_KB * 1024)
    def row_id(line):
        if not line.strip() or line.startswith("#"):
            return None
        return line.split(":", 1)[0].strip()
    rows = [i for i, line in enumerate(out) if row_id(line) is not None]
    queue = sorted((i for i in rows if row_id(out[i]) in stamps),
                   key=lambda i: (stamps[row_id(out[i])], i))
    degraded = 0
    def census(floor_note=""):
        full = len(rows) - degraded
        return (f"# {len(rows)} rows: {full} full, {degraded} id-only "
                f"(oldest-first degraded to fit a {ARCHIVE_INDEX_MAX_KB:g}KB budget"
                f"{floor_note}); full summaries in memory/tasks-archive-index.txt")
    def size(lines):
        return len(("\n<archived_task_index>\n" + "\n".join(lines)
                    + "\n</archived_task_index>\n").encode())
    work = list(out)
    for i in queue:
        if size([census()] + work) <= cap:
            break
        work[i] = row_id(work[i])
        degraded += 1
    head = census()
    if size([head] + work) > cap:
        head = census(f"; floor {size([head] + work) / 1024:.1f}KB still over cap")
    return [head] + work
def build_archive_section(workdir):
    def wrap(body):
        return f"\n<archived_task_index>\n{body}\n</archived_task_index>\n"
    try:
        raw = read_file(os.path.join(workdir, "memory/tasks-archive-index.txt"), "")
    except Exception:
        return ""
    if not raw or raw == "(empty)":
        return ""
    try:
        dates = {}
        stamps = {}
        try:
            with open(os.path.join(workdir, "memory/tasks-archive.json")) as f:
                archived = json.load(f)
            archived = archived["tasks"] if isinstance(archived, dict) else archived
            for t in archived:
                if isinstance(t, dict) and t.get("id") and t.get("completedAt"):
                    dates[t["id"]] = str(t["completedAt"])[:10]
                    stamps[t["id"]] = str(t["completedAt"])
        except Exception:
            dates = {}
            stamps = {}
        def family_of(line):
            if not line.strip() or line.startswith("#"):
                return None
            task_id = line.split(":", 1)[0].strip()
            for lab, prefixes, _gloss in CLOSED_FAMILIES:
                if any(task_id.startswith(p) for p in prefixes):
                    return lab
            return None
        lines = raw.split("\n")
        # A family that matches fewer than two rows is not worth a summary line -
        # leave those rows verbatim rather than inventing a family of one.
        counts = {}
        for line in lines:
            lab = family_of(line)
            if lab:
                counts[lab] = counts.get(lab, 0) + 1
        collapsible = {lab for lab, n in counts.items() if n >= 2}
        glosses = {lab: gloss for lab, _p, gloss in CLOSED_FAMILIES}
        matched = {}
        out = []
        for line in lines:
            label = family_of(line)
            if label not in collapsible:
                out.append(line)
                continue
            task_id = line.split(":", 1)[0].strip()
            entry = matched.get(label)
            if entry is None:
                entry = {"ids": [], "pos": len(out)}
                matched[label] = entry
                out.append(None)
            entry["ids"].append(task_id)
        for label, entry in matched.items():
            spans = sorted(d for d in (dates.get(i) for i in entry["ids"]) if d)
            span = f", {spans[0]}..{spans[-1]}" if spans else ""
            out[entry["pos"]] = (
                f"{label}: [collapsed: {len(entry['ids'])} archived tasks{span}] "
                f"{glosses[label]}"
            )
        if any(line is None for line in out):
            raise ValueError("unfilled family placeholder")
        if matched:
            note = ("# Closed rollout families collapsed to one line each: "
                    + ", ".join(sorted(matched))
                    + ". Every other row is verbatim or id-only (see the "
                      "budget census); full list in memory/tasks-archive-index.txt")
            at = 0
            while at < len(out) and out[at].startswith("#"):
                at += 1
            out.insert(at, note)
        return wrap("\n".join(apply_archive_budget(out, stamps)))
    except Exception:
        return wrap(raw)

archive_section = build_archive_section(workdir)
progress = tail_file(os.path.join(workdir, "memory/progress.txt"))
memory_md = read_file(os.path.join(workdir, "memory/index.md"))
# Tier-filtered catalog embed: full rows for active-tier projects only, one-line
# index for favourite/archived (duplicate-topic checks still cover the whole fleet).
# Falls back to the whole-md embed if the JSON is missing/unparseable.
# Per-field character budgets. Each scanner pass rewrites keyFeatures/techPatterns
# longer, so the section grew without any project being added: measured 2026-08-30
# at 38.8KB for 21 active rows, of which keyFeatures+techPatterns alone were 34.1KB.
# At 600 the section renders 20.8KB and keeps 203 of 295 list items - enough for
# duplicate-topic detection, which is all this embed is for. The full record stays
# on disk in memory/project-catalog.json.
CATALOG_FIELD_MAX = 600
CATALOG_AI_MAX = 200
# Whole-section byte budget. The per-field caps bound a row, not the section:
# it grows with every active project. Over budget, the field caps step down
# until the section fits; every active row and every index line is always kept.
# At the floor an over-budget section is embedded anyway with a stderr warning.
CATALOG_SECTION_MAX_KB = 24
CATALOG_CAP_STEPS = [(CATALOG_FIELD_MAX, CATALOG_AI_MAX), (450, 160), (300, 120), (200, 80), (120, 60)]
try:
    CATALOG_SECTION_MAX_KB = float(os.environ.get("CATALOG_SECTION_MAX_KB") or CATALOG_SECTION_MAX_KB)
except ValueError:
    pass
def build_catalog_section(workdir):
    def md_fallback():
        catalog_md = read_file(os.path.join(workdir, "memory/project-catalog.md"), "")
        return f"\n<project_catalog>\n{catalog_md}\n</project_catalog>\n" if catalog_md else ""
    try:
        with open(os.path.join(workdir, "memory/project-catalog.json")) as f:
            data = json.load(f)
        projects = data["projects"]
        if not isinstance(projects, list) or not projects:
            raise ValueError("no projects")
    except Exception:
        return md_fallback()
    def cell(v):
        if isinstance(v, list):
            v = ", ".join(str(x) for x in v)
        v = "" if v is None else str(v)
        return v.replace("|", "/").replace("\n", " ").strip()
    def capped(v, budget):
        # Leading whole items within a character budget, then a marker naming
        # where the rest lives. Never slices an item mid-word, and always emits
        # at least the first item. Any surprise degrades to the uncapped cell().
        try:
            if not isinstance(v, list):
                s = cell(v)
                if len(s) <= budget:
                    return s
                return s[:budget].rstrip() + " ... (truncated; full row in memory/project-catalog.json)"
            items, used = [], 0
            for x in v:
                s = cell(x)
                add = len(s) + (2 if items else 0)
                if items and used + add > budget:
                    return ", ".join(items) + " ... (+%d more; full row in memory/project-catalog.json)" % (len(v) - len(items))
                items.append(s)
                used += add
            return ", ".join(items)
        except Exception:
            return cell(v)
    missing = [cell(p.get("slug")) for p in projects if not p.get("fleetStatus")]
    if missing:
        print(f"catalog: {len(missing)} row(s) with no fleetStatus: {', '.join(missing)}", file=sys.stderr)
    active = [p for p in projects if p.get("fleetStatus") == "active"]
    others = [p for p in projects if p.get("fleetStatus") != "active"]
    if not active:
        return md_fallback()
    updated = str(data.get("updatedAt", ""))[:10]
    def render(field_max, ai_max):
        lines = [f"## Project Catalog ({updated}) - active tier, long fields capped", ""]
        lines += ["| Slug | Domain | Key Features | Tech Patterns | AI | Deployed |",
                  "|---|---|---|---|---|---|"]
        for p in active:
            lines.append("| " + " | ".join([
                cell(p.get("slug")), cell(p.get("domain")),
                capped(p.get("keyFeatures"), field_max),
                capped(p.get("techPatterns"), field_max),
                capped(p.get("aiIntegration"), ai_max),
                "yes" if p.get("deployed") else "no"]) + " |")
        lines += ["", "### Non-active tiers (index only)", ""]
        for p in others:
            lines.append(f"- {cell(p.get('slug'))} ({cell(p.get('fleetStatus')) or 'unknown'}) - {cell(p.get('domain'))}")
        return "\n<project_catalog>\n" + "\n".join(lines) + "\n</project_catalog>\n"
    cap = int(CATALOG_SECTION_MAX_KB * 1024)
    for field_max, ai_max in CATALOG_CAP_STEPS:
        section = render(field_max, ai_max)
        if len(section.encode("utf-8")) <= cap:
            return section
    print(f"WARNING: <project_catalog> is {len(section.encode('utf-8'))} bytes at the floor field caps "
          f"({field_max}/{ai_max}), over the {CATALOG_SECTION_MAX_KB:g}KB budget; embedded anyway",
          file=sys.stderr)
    return section

catalog_section = build_catalog_section(workdir)

with open(os.path.join(workdir, 'prompts', 'planner.md')) as f:
    template = f.read()

if template.startswith('---'):
    parts = template.split('---', 2)
    if len(parts) >= 3:
        template = parts[2].lstrip('\n')

replacements = {
    '<<WORKDIR>>': workdir,
    '<<TODAY>>': today,
    '<<MEMORY_FILE>>': memory_file,
    '<<GOALS_MD>>': goals_md,
    '<<GOALS_BUDGET>>': goals_budget_section,
    '<<MEMORY_INDEX_BUDGET>>': memory_index_budget_section,
    '<<AGENT_HEALTH>>': agent_health_section,
    '<<NOTES_MD>>': notes_md,
    '<<TASKS_JSON>>': tasks_json,
    '<<ARCHIVE_SECTION>>': archive_section,
    '<<PROGRESS>>': progress,
    '<<MEMORY_MD>>': memory_md,
    '<<CATALOG_SECTION>>': catalog_section,
    '<<PROJECTS_LIST>>': projects_list,
    '<<EXISTING_PLANS>>': existing_plans,
    '<<TASKS_TO_GENERATE>>': tasks_to_generate,
    '<<MAX_PENDING_TASKS>>': max_pending_tasks,
}
for placeholder, value in replacements.items():
    template = template.replace(placeholder, value)

with open(prompt_file, 'w') as f:
    f.write(template)
PYEOF

cd "${WORKDIR}"
echo "run-planner: starting ($(date '+%Y-%m-%d %H:%M'))"
echo "run-planner: calling claude (planning may take 1-2 minutes)..."
log_event "planner" "start" "pending=$PENDING_COUNT initial_plans=$INITIAL_PLAN_COUNT"
RC=0
run_claude "$PROMPT_FILE" "$LOG_FILE" || RC=$?
if [ "$RC" != "0" ]; then
  # set -e used to kill the script here with no event; record why, keep the rc
  # so launchd/check-agents still see the failure.
  FAIL_EVENT=$(claude_failure_event "$RC")
  log_event "planner" "$FAIL_EVENT" "$(claude_failure_detail "$LOG_FILE" "$RC")"
  echo "run-planner: $FAIL_EVENT: $(claude_failure_detail "$LOG_FILE" "$RC") (log: $LOG_FILE)" >&2
  exit "$RC"
fi
echo "run-planner: claude finished (log: $LOG_FILE)"

# Handoff validation
FINAL_PLAN_COUNT=$(ls "${WORKDIR}/plans"/*.md 2>/dev/null | wc -l | tr -d ' ' || echo "0")
if [ "$PENDING_COUNT" -le "$MAX_PENDING_TASKS" ] && [ "$FINAL_PLAN_COUNT" -le "$INITIAL_PLAN_COUNT" ]; then
  log_event "planner" "error" "expected new plans but none written (pending=$PENDING_COUNT max=$MAX_PENDING_TASKS)"
  echo "run-planner: WARNING: queue was below cap but no new plans were written" >&2
elif [ "$PENDING_COUNT" -gt "$MAX_PENDING_TASKS" ]; then
  log_event "planner" "skip" "queue at $PENDING_COUNT (max $MAX_PENDING_TASKS), no plans generated"
else
  NEW_PLANS=$((FINAL_PLAN_COUNT - INITIAL_PLAN_COUNT))
  log_event "planner" "success" "$NEW_PLANS new plan(s) staged"
fi
echo "run-planner: done"

if [ -n "${TELEGRAM_BOT_TOKEN}" ] && [ -n "${TELEGRAM_CHAT_ID}" ]; then
  PLAN_COUNT=$(ls "${WORKDIR}/plans"/*.md 2>/dev/null | wc -l | tr -d ' ')
  if [ "$PLAN_COUNT" -gt 0 ]; then
    MSG="Morning plan: ${PLAN_COUNT} plan(s) staged for review in plans/"
  else
    MSG="Morning plan: no new plans staged"
  fi
  curl -s -X POST "https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/sendMessage" \
    --data-urlencode "chat_id=${TELEGRAM_CHAT_ID}" \
    --data-urlencode "text=${MSG}" > /dev/null || true
fi
