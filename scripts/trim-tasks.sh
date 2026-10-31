#!/bin/bash
# trim-tasks.sh
#
# Rolling archive window for tasks.json: moves completed tasks older than
# TRIM_DAYS (default 14) into memory/tasks-archive.json (append-only) and
# keeps the dedupe index memory/tasks-archive-index.txt current, so every
# agent prompt stays small without manual re-trims.
#
# Fail-safe: any error exits non-zero with tasks.json untouched. A run with
# nothing to archive (and nothing to strip) is a fast no-op.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="${WORKDIR:-$(cd "${SCRIPT_DIR}/.." && pwd)}"
TRIM_DAYS="${TRIM_DAYS:-14}"

python3 - "$ROOT" "$TRIM_DAYS" <<'PYEOF'
import json, os, sys, datetime

root, trim_days = sys.argv[1], int(sys.argv[2])
tasks_path = os.path.join(root, "tasks.json")
archive_path = os.path.join(root, "memory", "tasks-archive.json")
index_path = os.path.join(root, "memory", "tasks-archive-index.txt")

data = json.load(open(tasks_path))
tasks = data.get("tasks", data) if isinstance(data, dict) else data
if not isinstance(tasks, list):
    print("trim-tasks: unexpected tasks.json shape, aborting", file=sys.stderr)
    sys.exit(1)

cutoff = datetime.datetime.now(datetime.timezone.utc) - datetime.timedelta(days=trim_days)

def completed_at(task):
    ts = task.get("completedAt")
    if not ts:
        return None
    try:
        dt = datetime.datetime.fromisoformat(ts.replace("Z", "+00:00"))
    except ValueError:
        return None  # unparseable timestamp: treat as recent, never archive blind
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=datetime.timezone.utc)
    return dt

keep, archive_out = [], []
for t in tasks:
    done = completed_at(t)
    if done is not None and done < cutoff:
        archive_out.append(t)
    else:
        keep.append(t)

def strip_heavy(task):
    stripped = False
    for attempt in task.get("attempts") or []:
        for field in ("agentResult", "verification"):
            if isinstance(attempt, dict) and field in attempt:
                del attempt[field]
                stripped = True
    return stripped

stripped_count = sum(1 for t in keep if t.get("completedAt") and strip_heavy(t))

if not archive_out and not stripped_count:
    print(f"trim-tasks: no-op ({len(keep)} tasks, none outside the {trim_days}-day window)")
    sys.exit(0)

# Load archive (create-if-missing), append only ids not already present.
if os.path.exists(archive_path):
    archive = json.load(open(archive_path))
else:
    archive = {"tasks": []}
existing_ids = {t.get("id") for t in archive.get("tasks", [])}
new_rows = [t for t in archive_out if t.get("id") not in existing_ids]
archive["tasks"].extend(new_rows)

# Index lines for newly archived ids (skip ids already indexed).
indexed_ids = set()
if os.path.exists(index_path):
    for line in open(index_path):
        if ":" in line:
            indexed_ids.add(line.split(":", 1)[0].strip())
index_lines = []
for t in archive_out:
    tid = t.get("id", "")
    if not tid or tid in indexed_ids:
        continue
    desc = (t.get("draft") or {}).get("description") or t.get("description") or ""
    summary = " ".join(desc.split())[:150]
    index_lines.append(f"{tid}: {summary}\n")

# Write tmps, validate, then swap - tasks.json last so a partial failure
# leaves rows present in both files (deduped next run) rather than lost.
new_data = {"tasks": keep} if isinstance(data, dict) else keep
with open(archive_path + ".tmp", "w") as f:
    json.dump(archive, f, indent=2)
with open(tasks_path + ".tmp", "w") as f:
    json.dump(new_data, f, indent=2)
json.load(open(archive_path + ".tmp"))
json.load(open(tasks_path + ".tmp"))

os.replace(archive_path + ".tmp", archive_path)
if index_lines:
    with open(index_path, "a") as f:
        f.writelines(index_lines)
os.replace(tasks_path + ".tmp", tasks_path)

print(f"trim-tasks: archived {len(archive_out)} task(s) past the {trim_days}-day window "
      f"({len(new_rows)} new archive rows, {len(index_lines)} index lines), "
      f"stripped heavy fields on {stripped_count}, {len(keep)} tasks retained")
PYEOF
