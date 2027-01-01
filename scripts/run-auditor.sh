#!/bin/bash
# run-validate.sh
#
# Automated idea validator: reviews staged plans/, approves strong ones,
# cancels weak/duplicate ones, and holds ambiguous ones for manual review.

set -e

# Self-edit guard - see the same block in run-worker.sh. bash reads a script
# lazily by byte offset, so a concurrent `_meta` worker rewriting this file
# mid-run would make bash resume at a stale offset. Must precede arg parsing so
# "$@" is still intact for the re-exec.
if [ -z "${RAWR_AUDITOR_SNAPSHOT:-}" ]; then
  if RAWR_AUDITOR_SNAPSHOT="$(mktemp -t run-auditor.XXXXXX 2>/dev/null)" \
     && cat "${BASH_SOURCE[0]}" > "$RAWR_AUDITOR_SNAPSHOT" 2>/dev/null; then
    RAWR_AUDITOR_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    export RAWR_AUDITOR_SNAPSHOT RAWR_AUDITOR_SCRIPT_DIR
    exec bash "$RAWR_AUDITOR_SNAPSHOT" "$@"
  fi
  unset RAWR_AUDITOR_SNAPSHOT
  echo "run-auditor: WARNING: could not snapshot script, running in place (self-edit unsafe)" >&2
fi
trap 'rm -f ${RAWR_AUDITOR_SNAPSHOT:+"$RAWR_AUDITOR_SNAPSHOT"}' EXIT

PREAPPROVED=""
PRECANCELLED=""
while [[ $# -gt 0 ]]; do
  case $1 in
    --approve) PREAPPROVED="$2"; shift 2 ;;
    --cancel)  PRECANCELLED="$2"; shift 2 ;;
    *) shift ;;
  esac
done

SCRIPT_DIR="${RAWR_AUDITOR_SCRIPT_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
[ -f "${SCRIPT_DIR}/../.env" ] && source "${SCRIPT_DIR}/../.env"
source "${SCRIPT_DIR}/claude-run.sh"
WORKDIR="${WORKDIR:?WORKDIR must be set in .env}"
TODAY=$(date +%Y-%m-%d)
MEMORY_FILE="memory/${TODAY}.md"

# Enforce the rolling tasks.json archive window before any prompt assembly.
# Non-fatal: an un-trimmed prompt is degraded, a lost slot is worse.
bash "${SCRIPT_DIR}/trim-tasks.sh" || echo "run-auditor: WARNING: trim-tasks failed, continuing with un-trimmed tasks.json" >&2

# Enforce the goals.md WHOLE-FILE byte budget before any prompt assembly.
# Non-fatal for the same reason as above. Exit 3 = over cap at the dated floor;
# the Live rules need a planner distil pass (run-planner.sh embeds the report).
bash "${SCRIPT_DIR}/trim-goals.sh" || { [ $? -eq 3 ] && echo "run-auditor: goals.md over byte budget at its floor - planner distil pending" >&2 || echo "run-auditor: WARNING: trim-goals failed, continuing with un-trimmed goals.md" >&2; }

# Bootstrap daily memory file
mkdir -p "${WORKDIR}/memory"
touch "${WORKDIR}/${MEMORY_FILE}"

# Exit early if no staged plans
STAGED_COUNT=$(ls "${WORKDIR}/plans"/*.md 2>/dev/null | wc -l | tr -d ' ')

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

if [ "$STAGED_COUNT" -eq 0 ]; then
  echo "run-auditor: no staged plans, nothing to do"
  log_event "auditor" "skip" "no staged plans"
  exit 0
fi

TS=$(date +%Y%m%dT%H%M%SZ)
LOG_FILE="${WORKDIR}/logs/auditor-${TS}.jsonl"
mkdir -p "${WORKDIR}/logs"

# Build prompt via python to avoid shell quoting issues
PROMPT_FILE=$(mktemp)
DECISIONS_FILE=$(mktemp)
trap 'rm -f "$PROMPT_FILE" "$DECISIONS_FILE" ${RAWR_AUDITOR_SNAPSHOT:+"$RAWR_AUDITOR_SNAPSHOT"}' EXIT

python3 - "$WORKDIR" "$TODAY" "$MEMORY_FILE" "$STAGED_COUNT" "$PROMPT_FILE" "$PREAPPROVED" "$PRECANCELLED" "$DECISIONS_FILE" <<'PYEOF'
import sys, os, glob, json

workdir = sys.argv[1]
today = sys.argv[2]
memory_file = sys.argv[3]
staged_count = sys.argv[4]
prompt_file = sys.argv[5]
preapproved = sys.argv[6] if len(sys.argv) > 6 else ""
precancelled = sys.argv[7] if len(sys.argv) > 7 else ""
decisions_file = sys.argv[8] if len(sys.argv) > 8 else "/tmp/auditor-decisions.json"

def read_file(path, default="(empty)"):
    try:
        with open(path) as f:
            return f.read().strip() or default
    except FileNotFoundError:
        return default

plans_dir = os.path.join(workdir, "plans")
plan_files = sorted(glob.glob(os.path.join(plans_dir, "*.md")))
plans_sections = []
for path in plan_files:
    slug = os.path.splitext(os.path.basename(path))[0]
    content = open(path).read()
    plans_sections.append(f"### plans/{slug}.md\n\n{content}")
plans_content = "\n\n---\n\n".join(plans_sections) if plans_sections else "(none)"

goals_md = read_file(os.path.join(workdir, "goals.md"))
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

if preapproved or precancelled:
    step1 = f"""STEP 1 - DECISIONS ARE PRE-SUPPLIED (skip evaluation)
The user has already reviewed the plans and made these decisions:
- APPROVE: {preapproved or "(none)"}
- CANCEL: {precancelled or "(none)"}
- HOLD: any remaining staged plans not listed above

Proceed directly to STEP 2."""
else:
    step1 = """STEP 1 - EVALUATE EACH PLAN
For each staged plan, assess these criteria:
- **Alignment**: Does it clearly fit goals.md priorities and stack preferences?
- **Duplication**: Is it substantially the same as a task already in tasks.json, an archived completed task in the archived_task_index, or a near-duplicate of another staged plan?
- **Clarity**: Does it have specific steps and a realistic scope for the execution agent?
- **Quality**: Is the description concrete enough to act on, or too vague?

Assign each plan ONE decision:
- APPROVE - clearly aligns with goals, not a duplicate, quality is sufficient
- CANCEL - duplicate of existing task/plan, out of scope, or too vague to be actionable
- HOLD - genuinely unclear; a human should decide before it is acted on

Be conservative: when in doubt prefer HOLD over APPROVE or CANCEL."""

with open(os.path.join(workdir, 'prompts', 'auditor.md')) as f:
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
    '<<TASKS_JSON>>': tasks_json,
    '<<ARCHIVE_SECTION>>': archive_section,
    '<<CATALOG_SECTION>>': catalog_section,
    '<<STAGED_COUNT>>': staged_count,
    '<<PLANS_CONTENT>>': plans_content,
    '<<DECISIONS_FILE>>': decisions_file,
    '<<STEP1>>': step1,
}
for placeholder, value in replacements.items():
    template = template.replace(placeholder, value)

with open(prompt_file, 'w') as f:
    f.write(template)
PYEOF

cd "${WORKDIR}"
echo "run-auditor: starting ($(date '+%Y-%m-%d %H:%M')) - ${STAGED_COUNT} staged plan(s)"
echo "run-auditor: calling claude to evaluate plans (may take 2-3 minutes)..."
log_event "auditor" "start" "$STAGED_COUNT staged plan(s)"
RC=0
run_claude "$PROMPT_FILE" "$LOG_FILE" || RC=$?
if [ "$RC" != "0" ]; then
  # set -e used to kill the script here with no event; record why, keep the rc
  # so launchd/check-agents still see the failure.
  FAIL_EVENT=$(claude_failure_event "$RC")
  log_event "auditor" "$FAIL_EVENT" "$(claude_failure_detail "$LOG_FILE" "$RC")"
  echo "run-auditor: $FAIL_EVENT: $(claude_failure_detail "$LOG_FILE" "$RC") (log: $LOG_FILE)" >&2
  exit "$RC"
fi
echo "run-auditor: claude finished (log: $LOG_FILE), processing decisions..."

if [ ! -s "$DECISIONS_FILE" ]; then
  log_event "auditor" "error" "decisions file not written or empty"
  echo "run-auditor: ERROR: decisions file was not written or is empty" >&2
  exit 1
fi

# Shell handles extraction and archiving from Claude's decisions JSON
python3 - "$DECISIONS_FILE" "$WORKDIR" <<'PYEOF2'
import sys, json, os, subprocess, shutil

decisions_file = sys.argv[1]
workdir = sys.argv[2]

try:
    with open(decisions_file) as f:
        decisions = json.load(f)
except (FileNotFoundError, json.JSONDecodeError) as e:
    print(f"run-auditor: could not read decisions file: {e}", flush=True)
    sys.exit(1)

approved = decisions.get("approve", [])
cancelled = decisions.get("cancel", [])

if approved:
    subprocess.run(["bash", "scripts/extract-plans.sh"] + approved, check=True, cwd=workdir)

for slug in cancelled:
    src = os.path.join(workdir, "plans", f"{slug}.md")
    dst_dir = os.path.join(workdir, "plans", "cancelled")
    os.makedirs(dst_dir, exist_ok=True)
    if os.path.exists(src):
        shutil.move(src, os.path.join(dst_dir, f"{slug}.md"))

print(f"run-auditor: extracted {len(approved)} plan(s), archived {len(cancelled)} cancelled", flush=True)
PYEOF2

APPROVED_COUNT=$(python3 -c "
import json, sys
try:
    d = json.load(open('$DECISIONS_FILE'))
    print(len(d.get('approve', [])))
except Exception:
    print('?')
" 2>/dev/null || echo "?")
log_event "auditor" "success" "approved=$APPROVED_COUNT of $STAGED_COUNT plans"

echo "run-auditor: done"

if [ -n "${TELEGRAM_BOT_TOKEN}" ] && [ -n "${TELEGRAM_CHAT_ID}" ]; then
  MSG=$(grep '^auditor:' "${WORKDIR}/memory/progress.txt" 2>/dev/null | tail -1 || echo "auditor: completed")
  curl -s -X POST "https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/sendMessage" \
    --data-urlencode "chat_id=${TELEGRAM_CHAT_ID}" \
    --data-urlencode "text=${MSG}" > /dev/null || true
fi
