#!/bin/bash
set -e

# Self-edit guard. launchd runs this script path directly and bash reads a
# script lazily by byte offset, so a `_meta` task that rewrites scripts/run-worker.sh
# mid-run makes bash resume at a stale offset - silently destroying the post-run
# phase (observed 2026-09-01: a run with subtype `success` logged no terminal
# event at all). Re-exec from an immutable snapshot so on-disk edits cannot reach
# the running process. SCRIPT_DIR is passed through because ${BASH_SOURCE[0]} in
# the re-exec is the temp copy, not scripts/.
if [ -z "${RAWR_WORKER_SNAPSHOT:-}" ]; then
  if RAWR_WORKER_SNAPSHOT="$(mktemp -t run-worker.XXXXXX 2>/dev/null)" \
     && cat "${BASH_SOURCE[0]}" > "$RAWR_WORKER_SNAPSHOT" 2>/dev/null; then
    RAWR_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    export RAWR_WORKER_SNAPSHOT RAWR_SCRIPT_DIR
    exec bash "$RAWR_WORKER_SNAPSHOT" "$@"
  fi
  # Snapshot unavailable: degrade to running in place rather than losing the slot.
  unset RAWR_WORKER_SNAPSHOT
  echo "run-worker: WARNING: could not snapshot script, running in place (self-edit unsafe)" >&2
fi
trap 'rm -f ${RAWR_WORKER_SNAPSHOT:+"$RAWR_WORKER_SNAPSHOT"}' EXIT

SCRIPT_DIR="${RAWR_SCRIPT_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
[ -f "${SCRIPT_DIR}/../.env" ] && source "${SCRIPT_DIR}/../.env"
source "${SCRIPT_DIR}/claude-run.sh"
WORKDIR="${WORKDIR:?WORKDIR must be set in .env}"
TASK_ID="${1:-}"
TODAY=$(date +%Y-%m-%d)
MEMORY_FILE="memory/${TODAY}.md"

# Enforce the rolling tasks.json archive window before any prompt assembly.
# Non-fatal: an un-trimmed prompt is degraded, a lost slot is worse.
bash "${SCRIPT_DIR}/trim-tasks.sh" || echo "run-worker: WARNING: trim-tasks failed, continuing with un-trimmed tasks.json" >&2

# Enforce the goals.md WHOLE-FILE byte budget before any prompt assembly.
# Non-fatal for the same reason as above. Exit 3 = over cap at the dated floor;
# the Live rules need a planner distil pass (run-planner.sh embeds the report).
bash "${SCRIPT_DIR}/trim-goals.sh" || { [ $? -eq 3 ] && echo "run-worker: goals.md over byte budget at its floor - planner distil pending" >&2 || echo "run-worker: WARNING: trim-goals failed, continuing with un-trimmed goals.md" >&2; }

# Enforce the memory/index.md WHOLE-FILE byte budget before any prompt assembly.
# Non-fatal for the same reason as above. Exit 3 = over cap at the dated floor;
# the undated bullets need a planner distil pass (run-planner.sh embeds the report).
bash "${SCRIPT_DIR}/trim-memory-index.sh" || { [ $? -eq 3 ] && echo "run-worker: memory/index.md over byte budget at its floor - planner distil pending" >&2 || echo "run-worker: WARNING: trim-memory-index failed, continuing with un-trimmed memory/index.md" >&2; }

# launchd agent health (read-only). The worker is the only daily-every-day slot,
# so this is where detection lives; once per local day, before the idle precheck
# so an idle queue still checks. Change-only Telegram. Never blocks the slot.
AGENT_CHECK_ONCE_PER_DAY="${AGENT_CHECK_ONCE_PER_DAY:-1}" bash "${SCRIPT_DIR}/check-agents.sh" \
  || echo "run-worker: agent check reported unacked errors or failed" >&2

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

# Idle-slot precheck: when no explicit task id was passed and tasks.json has
# zero pending tasks, skip the ~110KB prompt + claude turn entirely. Fail
# OPEN: any error counting (missing/unparseable tasks.json) falls through to
# the normal path - the precheck only skips on a confident zero. An explicit
# TASK_ID always bypasses it so NOT_FOUND/COMPLETE promise semantics survive.
if [ -z "$TASK_ID" ]; then
  PENDING_COUNT=$(python3 -c "
import json, sys
try:
    data = json.load(open('${WORKDIR}/tasks.json'))
    tasks = data.get('tasks', data) if isinstance(data, dict) else data
    if not isinstance(tasks, list):
        raise ValueError('unexpected shape')
    print(sum(1 for t in tasks if isinstance(t, dict) and not t.get('completedAt')))
except Exception:
    print('unknown')
" 2>/dev/null || echo "unknown")
  if [ "$PENDING_COUNT" = "0" ]; then
    echo "run-worker: no pending tasks, skipping claude"
    log_event "worker" "skip" "no pending tasks (precheck)"
    exit 0
  fi
fi

# Snapshot the SET of already-completed task ids, not their count. A count over
# a rolling window is cancelled out by a concurrent archive: on 2026-08-31 a run
# completed its task while its own verify step re-ran trim-tasks.sh, one row was
# archived, the count was unchanged, and the run logged
# `error: no promise tag and no task marked complete` about work it had just done.
# `__UNREADABLE__` means "cannot disprove completion" - validation is skipped
# rather than failing a good run, matching the old `except: print(0)` intent.
COMPLETED_IDS_SNAPSHOT=$(python3 -c "
import json
def key(t):
    d = t.get('draft') or {}
    return (t.get('id') or d.get('id')
            or 'desc:' + (t.get('summary') or t.get('description') or d.get('description') or '')[:80])
try:
    data = json.load(open('${WORKDIR}/tasks.json'))
    tasks = data.get('tasks', data) if isinstance(data, dict) else data
    if not isinstance(tasks, list):
        raise ValueError('unexpected shape')
    for t in tasks:
        if isinstance(t, dict) and t.get('completedAt'):
            print(key(t))
except Exception:
    print('__UNREADABLE__')
" 2>/dev/null || echo "__UNREADABLE__")

# Bootstrap daily memory file if it doesn't exist
mkdir -p "${WORKDIR}/memory"
touch "${WORKDIR}/${MEMORY_FILE}"

TS=$(date +%Y%m%dT%H%M%SZ)
LOG_FILE="${WORKDIR}/logs/worker-${TS}.jsonl"
mkdir -p "${WORKDIR}/logs"

# Build prompt via python to avoid shell quoting issues with file contents
PROMPT_FILE=$(mktemp)
trap 'rm -f "$PROMPT_FILE" ${RAWR_WORKER_SNAPSHOT:+"$RAWR_WORKER_SNAPSHOT"}' EXIT

python3 - "$WORKDIR" "$MEMORY_FILE" "$PROMPT_FILE" "$TASK_ID" <<'PYEOF'
import sys, os, json

workdir = sys.argv[1]
memory_file = sys.argv[2]
prompt_file = sys.argv[3]
task_id = sys.argv[4] if len(sys.argv) > 4 else ""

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
PROGRESS_WINDOW = 50
PROGRESS_MAX_KB = 10
PROGRESS_KEEP_MIN = 8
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

memory_md = read_file(os.path.join(workdir, "memory/index.md"))
daily_memory = read_file(os.path.join(workdir, memory_file))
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
progress = tail_file(os.path.join(workdir, "memory/progress.txt"))

if task_id:
    task_selection = (
        f"Execute the task with id '{task_id}'. "
        f"If that id is not present in tasks.json, output <promise>NOT_FOUND</promise> and stop. "
        f"If found but already complete (completedAt is non-null), output <promise>COMPLETE</promise> and stop. "
        f"Otherwise execute it."
    )
else:
    task_selection = (
        "Pick the highest-priority task from tasks.json where completedAt is null. "
        "Priority is array order - first incomplete task wins."
    )

with open(os.path.join(workdir, 'prompts', 'worker.md')) as f:
    template = f.read()

if template.startswith('---'):
    parts = template.split('---', 2)
    if len(parts) >= 3:
        template = parts[2].lstrip('\n')

replacements = {
    '<<WORKDIR>>': workdir,
    '<<MEMORY_FILE>>': memory_file,
    '<<MEMORY_MD>>': memory_md,
    '<<DAILY_MEMORY>>': daily_memory,
    '<<TASKS_JSON>>': tasks_json,
    '<<PROGRESS>>': progress,
    '<<TASK_SELECTION>>': task_selection,
}
for placeholder, value in replacements.items():
    template = template.replace(placeholder, value)

with open(prompt_file, 'w') as f:
    f.write(template)
PYEOF

cd "${WORKDIR}"
echo "run-worker: starting ($(date '+%Y-%m-%d %H:%M'))"
[ -n "$TASK_ID" ] && echo "run-worker: targeting task '$TASK_ID'"
echo "run-worker: calling claude (task execution may take several minutes)..."
TARGET="${TASK_ID:-auto}"
# Tasks with draft.repo work in another repo; give claude access to those dirs.
CLAUDE_ADD_DIRS=$(python3 -c "
import json, os
try:
    data = json.load(open('${WORKDIR}/tasks.json'))
    tasks = data.get('tasks', data) if isinstance(data, dict) else data
    for t in tasks:
        r = (t.get('draft') or {}).get('repo') if isinstance(t, dict) and not t.get('completedAt') else None
        if r and os.path.isdir(os.path.expanduser(r)):
            print(os.path.expanduser(r))
except Exception:
    pass
" 2>/dev/null | sort -u | paste -sd' ' -) || CLAUDE_ADD_DIRS=""
export CLAUDE_ADD_DIRS
[ -n "$CLAUDE_ADD_DIRS" ] && echo "run-worker: extra repo dirs: $CLAUDE_ADD_DIRS"
log_event "worker" "start" "targeting task $TARGET"
CLAUDE_RC=0
REPO_GUARD_SNAP=""
if [ -n "$CLAUDE_ADD_DIRS" ]; then
  REPO_GUARD_SNAP="${LOG_FILE%.jsonl}.repo-guard.json"
  python3 "${SCRIPT_DIR}/repo-guard.py" snapshot "$REPO_GUARD_SNAP" $CLAUDE_ADD_DIRS || REPO_GUARD_SNAP=""
fi
run_claude "$PROMPT_FILE" "$LOG_FILE" || CLAUDE_RC=$?
# Repo guard: Ben's pre-existing uncommitted files in a target repo must be untouched. Alert only, never revert.
if [ -n "$REPO_GUARD_SNAP" ]; then
  CLOBBERED=$(python3 "${SCRIPT_DIR}/repo-guard.py" check "$REPO_GUARD_SNAP" 2>&1 || echo "repo-guard check failed")
  if [ -n "$CLOBBERED" ]; then
    log_event "worker" "warning" "repo guard: pre-existing uncommitted files changed: $(echo "$CLOBBERED" | paste -sd, -)"
    echo "run-worker: WARNING: worker changed files that were already uncommitted:" >&2
    echo "$CLOBBERED" | sed 's/^/  /' >&2
    if [ -n "${TELEGRAM_BOT_TOKEN}" ] && [ -n "${TELEGRAM_CHAT_ID}" ]; then
      curl -s -X POST "https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/sendMessage" \
        --data-urlencode "chat_id=${TELEGRAM_CHAT_ID}" \
        --data-urlencode "text=rawr worker touched your uncommitted files: ${CLOBBERED}" > /dev/null || true
    fi
  fi
fi
if [ "$CLAUDE_RC" != "0" ]; then
  # Same shape as run-planner/run-auditor: every non-zero rc (124 timeout,
  # 75 host never online, claude's own error exit) gets an error event and
  # keeps its rc. Only 124 used to be caught; the rest fell through to result
  # parsing of an empty/partial log and left no event.
  FAIL_EVENT=$(claude_failure_event "$CLAUDE_RC")
  log_event "worker" "$FAIL_EVENT" "$(claude_failure_detail "$LOG_FILE" "$CLAUDE_RC")"
  echo "run-worker: $FAIL_EVENT: $(claude_failure_detail "$LOG_FILE" "$CLAUDE_RC") (log: $LOG_FILE)" >&2
  exit "$CLAUDE_RC"
fi
echo "run-worker: claude finished (log: $LOG_FILE), processing result..."

OUTPUT=$(python3 - "$LOG_FILE" <<'PYEOF'
import json, sys
log_file = sys.argv[1]
result_text = ''
asst_text = ''
try:
    for line in open(log_file):
        try:
            e = json.loads(line)
        except Exception:
            continue
        if e.get('type') == 'result':
            result_text = e.get('result', '') or ''
        elif e.get('type') == 'assistant':
            for block in (e.get('message', {}) or {}).get('content', []) or []:
                if block.get('type') == 'text':
                    asst_text += block.get('text', '')
except FileNotFoundError:
    pass
print(result_text or asst_text)
PYEOF
)

# Task ID not found - list pending tasks as a hint
if echo "$OUTPUT" | grep -q '<promise>NOT_FOUND</promise>'; then
  PENDING=$(python3 -c "import json; data=json.load(open('tasks.json')); tasks=data.get('tasks',data) if isinstance(data,dict) else data; [print(t['id']) for t in tasks if not t.get('completedAt')]" 2>/dev/null)
  echo "run-worker: task '$TASK_ID' not found. Pending tasks:"
  echo "$PENDING" | sed 's/^/  /'
  exit 1
fi


# Which task ids newly gained a completedAt during this run? Set difference
# against the pre-run snapshot, so a concurrent archive removing an old
# completed row cannot mask a real completion.
NEWLY_COMPLETED=$(RAWR_INITIAL_IDS="$COMPLETED_IDS_SNAPSHOT" python3 -c "
import json, os
def key(t):
    d = t.get('draft') or {}
    return (t.get('id') or d.get('id')
            or 'desc:' + (t.get('summary') or t.get('description') or d.get('description') or '')[:80])
initial = os.environ['RAWR_INITIAL_IDS'].splitlines()
if '__UNREADABLE__' in initial:
    print('__UNREADABLE__')
    raise SystemExit
try:
    data = json.load(open('${WORKDIR}/tasks.json'))
    tasks = data.get('tasks', data) if isinstance(data, dict) else data
    if not isinstance(tasks, list):
        raise ValueError('unexpected shape')
    before = set(initial)
    for t in tasks:
        if isinstance(t, dict) and t.get('completedAt') and key(t) not in before:
            print(key(t))
except Exception:
    print('__UNREADABLE__')
" 2>/dev/null || echo "__UNREADABLE__")

# Mark state "done" on exactly the ids that gained completedAt this run (the
# agent sets completedAt only, so 5 of 11 live completions still read "draft"
# on 2026-10-17). Identity, not count; failed/split are left alone. Non-fatal.
if [ "$NEWLY_COMPLETED" != "__UNREADABLE__" ] && [ -n "$NEWLY_COMPLETED" ]; then
  RAWR_IDS="$NEWLY_COMPLETED" python3 -c "
import json, os
path = '${WORKDIR}/tasks.json'
ids = {i for i in os.environ['RAWR_IDS'].splitlines() if i and not i.startswith('desc:')}
data = json.load(open(path))
tasks = data.get('tasks', data) if isinstance(data, dict) else data
changed = []
for t in tasks:
    if not isinstance(t, dict) or not t.get('completedAt'):
        continue
    tid = t.get('id') or (t.get('draft') or {}).get('id')
    if tid in ids and t.get('state') not in ('done', 'failed', 'split'):
        t['state'] = 'done'
        changed.append(tid)
if changed:
    tmp = path + '.tmp'
    with open(tmp, 'w') as f:
        json.dump(data, f, indent=2)
        f.write('\\n')
    json.load(open(tmp))
    os.replace(tmp, path)
    print('run-worker: state=done on ' + ','.join(changed))
" || echo "run-worker: WARNING: could not set state=done on completed tasks" >&2
fi

# COMPLETE means "nothing to do" only if this run completed nothing - the agent
# also prints it after finishing the last pending task.
if echo "$OUTPUT" | grep -q '<promise>COMPLETE</promise>' && [ -z "$NEWLY_COMPLETED" ]; then
  echo "run-worker: all tasks already complete, nothing to do"
  log_event "worker" "skip" "all tasks already complete"
  exit 0
fi
echo "run-worker: task executed"

# Handoff validation: if no promise tag, verify a task was actually marked complete
if ! echo "$OUTPUT" | grep -qE '<promise>(COMPLETE|NOT_FOUND)</promise>'; then
  if [ "$NEWLY_COMPLETED" != "__UNREADABLE__" ] && [ -z "$NEWLY_COMPLETED" ]; then
    log_event "worker" "error" "no promise tag and no task marked complete"
    echo "run-worker: ERROR: Claude produced no promise tag and did not mark any task complete" >&2
    exit 1
  fi
fi

if [ "$NEWLY_COMPLETED" = "__UNREADABLE__" ]; then
  COMPLETED_DETAIL="completion unverified (tasks.json unreadable)"
else
  COMPLETED_DETAIL="completed $(echo "$NEWLY_COMPLETED" | paste -sd, -)"
fi
log_event "worker" "success" "task $TARGET executed; $COMPLETED_DETAIL"

# Progress-line guard. worker.md once said a bare "progress.txt", so the agent
# appended to a repo-root file nothing reads on 64 runs (2026-04..09-21) while
# every exit stayed 0. Notice only - tasks.json completedAt + the artefact are
# the truth, and a real completion must never be re-run over its bookkeeping.
if [ -f "${WORKDIR}/progress.txt" ]; then
  log_event "worker" "warning" "repo-root progress.txt exists - progress lines belong in memory/progress.txt (nothing reads the root file)"
  echo "run-worker: WARNING: repo-root progress.txt exists; progress lines belong in memory/progress.txt" >&2
fi
if [ "$NEWLY_COMPLETED" != "__UNREADABLE__" ]; then
  MISSING_PROGRESS=$(RAWR_IDS="$NEWLY_COMPLETED" python3 -c "
import os
try:
    lines = open('${WORKDIR}/memory/progress.txt').read().splitlines()
except OSError:
    lines = []
for i in os.environ['RAWR_IDS'].split():
    if not i.startswith('desc:') and not any(l.startswith('worker: ' + i + ' ') for l in lines):
        print(i)
" 2>/dev/null || true)
  if [ -n "$MISSING_PROGRESS" ]; then
    log_event "worker" "warning" "no 'worker: <id>' line in memory/progress.txt for $(echo "$MISSING_PROGRESS" | paste -sd, -)"
    echo "run-worker: WARNING: no progress line in memory/progress.txt for: $MISSING_PROGRESS" >&2
  fi
fi

SCANNER_SLUGS=$(python3 -c "
import sys, re
seen = set()
for m in re.findall(r'<scanner>PROJECT:([^<]+)</scanner>', sys.stdin.read()):
    s = m.strip()
    if s and s not in seen:
        seen.add(s)
        print(s)
" <<< "$OUTPUT" || true)
while IFS= read -r SCANNER_SLUG; do
  [ -z "$SCANNER_SLUG" ] && continue
  echo "run-worker: project change detected ($SCANNER_SLUG), running scanner..."
  bash "${SCRIPT_DIR}/run-scanner.sh" "$SCANNER_SLUG" || echo "run-worker: scanner failed (non-fatal)"
done <<< "$SCANNER_SLUGS"

if [ -n "${TELEGRAM_BOT_TOKEN}" ] && [ -n "${TELEGRAM_CHAT_ID}" ]; then
  MSG=$(grep -v '^$' "${WORKDIR}/memory/progress.txt" | tail -1)
  curl -s -X POST "https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/sendMessage" \
    --data-urlencode "chat_id=${TELEGRAM_CHAT_ID}" \
    --data-urlencode "text=${MSG}" > /dev/null || true
fi
