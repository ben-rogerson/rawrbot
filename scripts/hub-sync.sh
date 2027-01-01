#!/bin/bash
# Copies the agent's state into data-hub (the central store): events, tasks, the newest daily note and the staged plans.
# Safe to run at any time: the hub skips rows that did not change. A hub failure never fails the caller.
WORKDIR="$(cd "$(dirname "$0")/.." && pwd)"
HUB="$HOME/Projects/data-hub/bin/hub"
[ -x "$HUB" ] || exit 0

WORKDIR="$WORKDIR" HUB="$HUB" python3 - <<'PY' || true
import glob, hashlib, json, os, subprocess, time, calendar

root, hub = os.environ["WORKDIR"], os.environ["HUB"]

def unix(iso):
    try:
        return calendar.timegm(time.strptime(iso[:19], "%Y-%m-%dT%H:%M:%S"))
    except (ValueError, TypeError):
        return None

def put(kind, records):
    if records:
        subprocess.run([hub, "put", "rawrbot", kind], input=json.dumps(records), text=True, timeout=60)

def read(path):
    with open(os.path.join(root, path)) as f:
        return f.read()

# Events: the last 300 lines cover well over a week, and every line has been sent before it rotates out.
events = []
for line in read("rawr-events.log").splitlines()[-300:]:
    try:
        e = json.loads(line)
    except ValueError:
        continue
    digest = hashlib.sha1(e.get("detail", "").encode()).hexdigest()[:8]
    events.append({"key": f"{e['ts']}|{e['agent']}|{e['event']}|{digest}", "ts": unix(e["ts"]), "data": e})
put("event", events)

tasks = []
for t in json.loads(read("tasks.json")).get("tasks", []):
    draft = t.get("draft", {})
    tasks.append({"key": t["id"], "ts": unix(t.get("createdAt")), "data": {
        "id": t["id"], "state": t.get("state"), "project": draft.get("project"), "priority": draft.get("priority"),
        "description": draft.get("description"), "createdAt": t.get("createdAt"), "completedAt": t.get("completedAt")}})
put("task", tasks)

notes = sorted(glob.glob(os.path.join(root, "memory", "[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9].md")))
if notes:
    date = os.path.basename(notes[-1])[:10]
    put("note", [{"key": date, "ts": unix(date + "T00:00:00"), "data": {"date": date, "text": open(notes[-1]).read()}}])

# One snapshot row: a plan that is approved or cancelled leaves plans/, so it must leave this list too.
plans = []
for path in sorted(glob.glob(os.path.join(root, "plans", "*.md"))):
    first = open(path).readline().lstrip("# ").strip()
    plans.append({"file": os.path.basename(path), "title": first or os.path.basename(path)})
put("state", [{"key": "staged-plans", "data": plans}])
PY
