#!/bin/bash
# check-agents.sh
#
# Read-only health check over every installed `com.rawrbot.*` / `com.ben.*`
# launchd agent. Built 2026-09-15 after the fourth launchd death mode: the pnpm
# 12 install (2026-09-11 23:50) moved ~/Library/pnpm/pnpm to ~/Library/pnpm/bin/,
# and the two plists pinning the old path (youtube-digest, subscription-manager)
# went `spawn failed` / exit 78 EX_CONFIG / penalty box. launchd never got as far
# as opening their log files, so the agents' own logs stayed silent for days.
#
# Death modes covered, per agent:
#   - dangling      LaunchAgents symlink does not resolve                 ERROR
#   - bad-plist     plist does not parse                                  ERROR
#   - missing-program  ProgramArguments[0]/Program absent or not executable ERROR
#   - missing-path  an absolute script/dir named in a /bin/bash|zsh|sh
#                   wrapper (script arg, or tokens of a `-c` string) absent ERROR
#   - spawn-failed  launchctl: job state spawn failed / penalty box / exit 78 ERROR
#   - not-loaded    plist installed but launchd has no such service       WARN
#   - nonzero-exit  last exit code non-zero (log path printed)            WARN
#                   (not for a keepalive agent whose job state is running:
#                   its last exit is the restart; printed as an ok note)
#                   (not for a SKIP_EXITS code: the agent chose not to run)
#
# ProgramArguments is PARSED (plutil -> json), never grepped: e2e-suite and
# fleet-probe mention the old pnpm path in XML comments and are fine.
#
# It NEVER edits, loads, unloads or kickstarts anything - fixing an agent is a
# human (or task) decision; retired agents from the 2026-07-14 triage are Ben's.
#
# Acknowledgements: scripts/check-agents.ack.json, a list of
# {label, kind, since, cause, owner}. An ack matches one (label, kind) pair, so
# acking e2e-suite's by-design exit 1 does not hide it going spawn-failed later.
# Acked findings still print, with their age, so a stale ack is visible.
#
# A `nonzero-exit` ack may also carry "exitCodes": [<int>, ...]. It then matches
# only when the agent's last exit code is in that list; any other code is
# reported UNACKED (WARN) with the scope named, and recorded as an
# `ackScopeMisses` entry in the state file - not as a stale ack, because the ack
# still names a live finding. Added 2026-10-06: e2e-suite's ack was written for
# its by-design findings exit (1) and was also hiding a crashed suite (3).
# Without exitCodes an ack covers every code, as before.
#
# Exit: 0 = no unacked ERROR, 1 = unacked ERROR(s), 2 = the check itself failed.
#
# Recording (skipped when RECORD=0, and by default when LAUNCH_AGENTS_DIR is
# overridden for fixtures): serialises runs on logs/agent-check.state.json.lock
# (flock, whole run), writes logs/agent-check.state.json (summary, each
# matched ack with age/owner/cause, acks that matched nothing with the date
# they first did so, and ack scope misses - all for the planner's <agent_health>), appends one agent-check event to rawr-events.log,
# and sends Telegram ONLY when the set of unacked ERROR labels changes.
#
# Env:
#   LAUNCH_AGENTS_DIR          default ~/Library/LaunchAgents
#   AGENT_CHECK_ACK            default scripts/check-agents.ack.json
#   AGENT_CHECK_STATE          default logs/agent-check.state.json
#   AGENT_CHECK_RECORD         1/0, default 1 (0 when LAUNCH_AGENTS_DIR is set)
#   AGENT_CHECK_ONCE_PER_DAY   1 = exit 0 quietly if the state file already has
#                              today's local date (callers: worker, planner, cleanup)
#   AGENT_CHECK_MAX_AGE_MIN    with ONCE_PER_DAY: still re-run when today's state
#                              is older than this many minutes (planner: 30). A
#                              same-day re-run appends an event only if the summary
#                              changed; Telegram is change-only already.
#   AGENT_CHECK_NOTIFY         1/0, default 1

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="${WORKDIR:-$(cd "${SCRIPT_DIR}/.." && pwd)}"
if [ -n "${LAUNCH_AGENTS_DIR:-}" ]; then
  DEFAULT_RECORD=0
else
  DEFAULT_RECORD=1
fi
export CA_ROOT="$ROOT"
export CA_AGENTS_DIR="${LAUNCH_AGENTS_DIR:-$HOME/Library/LaunchAgents}"
export CA_ACK="${AGENT_CHECK_ACK:-$SCRIPT_DIR/check-agents.ack.json}"
export CA_STATE="${AGENT_CHECK_STATE:-$ROOT/logs/agent-check.state.json}"
export CA_RECORD="${AGENT_CHECK_RECORD:-$DEFAULT_RECORD}"
export CA_ONCE="${AGENT_CHECK_ONCE_PER_DAY:-0}"
export CA_NOTIFY="${AGENT_CHECK_NOTIFY:-1}"
export CA_MAX_AGE_MIN="${AGENT_CHECK_MAX_AGE_MIN:-}"
export CA_UID="$(id -u)"

python3 - <<'PYEOF'
import datetime, fcntl, glob, json, os, re, shlex, subprocess, sys, urllib.parse, urllib.request

E = os.environ
root, agents_dir = E["CA_ROOT"], E["CA_AGENTS_DIR"]
ack_path, state_path = E["CA_ACK"], E["CA_STATE"]
record, once, notify = E["CA_RECORD"] == "1", E["CA_ONCE"] == "1", E["CA_NOTIFY"] == "1"
uid = E["CA_UID"]
now = datetime.datetime.now()
today = now.strftime("%Y-%m-%d")
SUMMARY_MAX = 600
CAUSE_MAX = 140  # per-ack cause kept in the state file; the planner embed re-caps the section
SHELLS = {"/bin/bash", "/bin/zsh", "/bin/sh", "/usr/bin/env"}

def out(msg):
    print(f"check-agents: {msg}", flush=True)

def load_json(path, default):
    try:
        with open(path) as f:
            return json.load(f)
    except FileNotFoundError:
        return default

# Planner and worker both start at 07:00:05 on planner days. Held until process
# exit, so the second caller reads the first's state and takes the same-day branch.
if record:
    try:
        os.makedirs(os.path.dirname(state_path), exist_ok=True)
        lock_file = open(state_path + ".lock", "w")
        fcntl.flock(lock_file, fcntl.LOCK_EX)
    except Exception as e:
        out(f"WARNING: running without lock: {e}")

try:
    prev_state = load_json(state_path, {}) if record or once else {}
except Exception:
    prev_state = {}
def state_age_min(st):
    try:
        return (datetime.datetime.now(datetime.timezone.utc)
                - datetime.datetime.fromisoformat(st["ranAt"])).total_seconds() / 60
    except Exception:
        return None  # unknown age counts as fresh: keep the once-per-day behaviour

same_day = prev_state.get("date") == today
max_age = float(E["CA_MAX_AGE_MIN"]) if E.get("CA_MAX_AGE_MIN") else None
age = state_age_min(prev_state) if same_day and max_age is not None else None
if once and same_day and age is not None and age > max_age:
    out(f"today's state is {age:.0f} min old (> {max_age:g}), re-running")
elif once and same_day:
    out(f"already ran today ({prev_state.get('ranAt', '?')}): {prev_state.get('summary', '')}")
    sys.exit(0)

try:
    acks = load_json(ack_path, [])
    if not isinstance(acks, list):
        raise ValueError("ack file must be a JSON list")
except Exception as e:
    out(f"ERROR: cannot read ack file {ack_path}: {e}")
    sys.exit(2)

def ack_codes(a):
    """The ack's exitCodes as a list of ints, or None when it is unscoped.
    A malformed value scopes the ack to nothing, so it fails loud, not open."""
    if "exitCodes" not in a:
        return None
    raw = a.get("exitCodes")
    if not isinstance(raw, list):
        return []
    return [c for c in raw if isinstance(c, int) and not isinstance(c, bool)]

def find_ack(label, kind, code=None):
    """(ack, scope_miss): the matching ack, or the ack that names this finding
    but whose exitCodes do not cover `code`."""
    for a in acks:
        if a.get("label") == label and a.get("kind") == kind:
            codes = ack_codes(a)
            if kind == "nonzero-exit" and codes is not None and code not in codes:
                return None, a
            return a, None
    return None, None

def ack_days(a):
    try:
        return (now.date() - datetime.date.fromisoformat(a['since'])).days
    except Exception:
        return None

def ack_age(a):
    d = ack_days(a)
    return "?d" if d is None else f"{d}d"

def launchctl_state(label):
    """Top-level `key = value` pairs of `launchctl print`, or None when not loaded."""
    try:
        r = subprocess.run(["launchctl", "print", f"gui/{uid}/{label}"],
                           capture_output=True, text=True, timeout=15)
    except Exception as e:
        return {"__error__": str(e)}
    if r.returncode != 0:
        return None
    info = {}
    for line in r.stdout.splitlines():
        m = re.match(r"^\t([a-z][a-z ]*?) = (.*)$", line)  # one tab = top level only
        if m and m.group(1) not in info:
            info[m.group(1)] = m.group(2).strip()
    return info

def check_exec(path):
    return os.path.isfile(path) and os.access(path, os.X_OK)

def wrapper_paths(args):
    """Absolute paths a shell wrapper depends on: its script arg, or tokens of `-c`."""
    paths = []
    rest = args[1:]
    if args[0] == "/usr/bin/env":
        return paths
    if "-c" in rest:
        i = rest.index("-c")
        cmd = rest[i + 1] if i + 1 < len(rest) else ""
        try:
            toks = shlex.split(cmd, comments=False)
        except ValueError:
            toks = cmd.split()
        for t in toks:
            t = t.rstrip(";&|")
            if t.startswith("/") and not t.startswith("/dev/"):
                paths.append(t)
    else:
        for a in rest:
            if a.startswith("-"):
                continue
            if a.startswith("/"):
                paths.append(a)
            break
    return paths

files = sorted(glob.glob(os.path.join(agents_dir, "com.rawrbot.*.plist"))
               + glob.glob(os.path.join(agents_dir, "com.ben.*.plist")))
out(f"scanning {len(files)} agent plist(s) in {agents_dir}")

# Exit codes that mean "skipped by design", per agent. Printed as an ok note.
SKIP_EXITS = {"com.rawrbot.e2e-suite": {4: "host asleep on battery"}}
for _runner in ("worker", "auditor", "planner"):
    SKIP_EXITS[f"com.rawrbot.{_runner}"] = {76: "host asleep on battery"}

results = []  # {label, findings:[{kind, severity, detail, ack}]}
for path in files:
    label = os.path.basename(path)[:-len(".plist")]
    findings = []
    note = ""

    def add(kind, severity, detail, code=None):
        ack, miss = find_ack(label, kind, code)
        if miss:
            detail += f"; NOT acked - exit {code} is outside the ack's exitCodes {ack_codes(miss)}"
        findings.append({"kind": kind, "severity": severity, "detail": detail, "ack": ack,
                         "scopeMiss": miss, "code": code})

    if not os.path.exists(path):
        add("dangling", "ERROR", f"symlink -> {os.readlink(path)} does not resolve")
    else:
        plist = None
        try:
            r = subprocess.run(["plutil", "-convert", "json", "-o", "-", path],
                               capture_output=True, text=True, timeout=15)
            if r.returncode != 0:
                raise ValueError(r.stderr.strip() or "plutil failed")
            plist = json.loads(r.stdout)
            label = plist.get("Label") or label
        except Exception as e:
            add("bad-plist", "ERROR", f"plist does not parse: {e}")
        if plist is not None:
            args = plist.get("ProgramArguments") or []
            program = plist.get("Program") or (args[0] if args else None)
            if not program:
                add("missing-program", "ERROR", "no Program or ProgramArguments")
            elif not program.startswith("/"):
                add("missing-program", "WARN", f"relative program '{program}' (resolved by launchd PATH, not checked)")
            elif not check_exec(program):
                add("missing-program", "ERROR", f"program {program} missing or not executable")
            elif program in SHELLS and args:
                for p in wrapper_paths([program] + args[1:]):
                    if not os.path.exists(p):
                        add("missing-path", "ERROR", f"wrapper names {p}, which does not exist")
            log_path = plist.get("StandardOutPath") or plist.get("StandardErrorPath") or "-"

            st = launchctl_state(label)
            if st is None:
                add("not-loaded", "WARN", "plist installed but not loaded in launchd")
            elif "__error__" in st:
                add("not-loaded", "WARN", f"launchctl print failed: {st['__error__']}")
            else:
                job = st.get("job state", "")
                props = st.get("properties", "")
                last = st.get("last exit code", "")
                code = re.match(r"^(-?\d+)", last)
                code = int(code.group(1)) if code else None
                if job == "spawn failed" or "penalty box" in props or code == 78:
                    add("spawn-failed", "ERROR",
                        f"job state={job or '?'}, last exit={last or '?'}, program={st.get('program', '?')}"
                        + (", penalty box" if "penalty box" in props else ""))
                elif "keepalive" in props and job == "running" and code not in (None, 0):
                    # A KeepAlive server's only recorded exit is the SIGTERM that restarted it.
                    note = f" (keepalive, restarted after exit={code})"
                elif code in SKIP_EXITS.get(label, {}):
                    note = f" (skipped, exit={code}: {SKIP_EXITS[label][code]})"
                elif code not in (None, 0):
                    add("nonzero-exit", "WARN", f"last exit={last}; log {log_path}", code)
    results.append({"label": label, "findings": findings})

    if not findings:
        out(f"  ok     {label}{note}")
    for f in findings:
        tag = f["severity"] if not f["ack"] else f"acked {f['severity'].lower()}"
        extra = f" [ack {ack_age(f['ack'])} old, owner {f['ack'].get('owner', '?')}: {f['ack'].get('cause', '')}]" if f["ack"] else ""
        out(f"  {tag:<12} {label} {f['kind']}: {f['detail']}{extra}")

all_f = [(r["label"], f) for r in results for f in r["findings"]]
errors = sorted({l for l, f in all_f if f["severity"] == "ERROR" and not f["ack"]})
warns = sorted({l for l, f in all_f if f["severity"] == "WARN" and not f["ack"]})
acked = [(l, f) for l, f in all_f if f["ack"]]
scope_misses = [(l, f) for l, f in all_f if f.get("scopeMiss")]
# A scope-missed ack is in use (it names a live finding), so it is never stale.
used = {(l, f["kind"]) for l, f in acked + scope_misses}
unused_acks = [a for a in acks if (a.get("label"), a.get("kind")) not in used]

summary = f"{len(results)} agents, {len(errors)} errors, {len(warns)} warnings, {len(acked)} acked"
detail = summary
if errors:
    detail += "; ERROR: " + ", ".join(
        f"{l} ({'/'.join(f['kind'] for ll, f in all_f if ll == l and f['severity'] == 'ERROR' and not f['ack'])})"
        for l in errors)
if warns:
    detail += "; WARN: " + ", ".join(warns)
if len(detail) > SUMMARY_MAX:
    detail = detail[:SUMMARY_MAX - 3].rstrip() + "..."
for a in unused_acks:
    out(f"  note: ack {a.get('label')}/{a.get('kind')} matched nothing - the problem may be gone, remove the ack")
# Appended AFTER the SUMMARY_MAX cut so it can never be clipped off.
if unused_acks:
    detail += f" ({len(unused_acks)} stale ack)"
if scope_misses:
    detail += f" ({len(scope_misses)} ack scope miss: " + ", ".join(
        f"{l} exit {f['code']}" for l, f in scope_misses)[:120] + ")"
out(detail)

if not record:
    sys.exit(1 if errors else 0)

# --- recording: state, event, change-only Telegram. Failures here never change the verdict.
prev_errors = sorted(prev_state.get("unackedErrors", []))

def short(text, limit):
    text = " ".join(str(text or "").split())
    if len(text) <= limit:
        return text
    # Clip the MIDDLE: an ack's open action usually sits at the end of its cause.
    head = (limit - 5) // 2
    return text[:head].rstrip() + " ... " + text[-(limit - 5 - head):].lstrip()

# What "N acked" stands for, and acks that matched nothing. unmatchedSince is
# carried forward from the previous state so it survives across days.
acked_state = [{"label": l, "kind": f["kind"], "ageDays": ack_days(f["ack"]),
                "owner": f["ack"].get("owner", "?"), "cause": short(f["ack"].get("cause"), CAUSE_MAX)}
               for l, f in acked]
prev_stale = {}
try:
    for s in prev_state.get("staleAcks") or []:
        prev_stale[(s.get("label"), s.get("kind"))] = s.get("unmatchedSince")
except Exception:
    prev_stale = {}
stale_state = [{"label": a.get("label"), "kind": a.get("kind"),
                "unmatchedSince": prev_stale.get((a.get("label"), a.get("kind"))) or today}
               for a in unused_acks]
miss_state = [{"label": l, "kind": f["kind"], "exitCode": f["code"],
               "covers": ack_codes(f["scopeMiss"]), "owner": f["scopeMiss"].get("owner", "?")}
              for l, f in scope_misses]
try:
    os.makedirs(os.path.dirname(state_path), exist_ok=True)
    tmp = state_path + ".tmp"
    with open(tmp, "w") as f:
        json.dump({"date": today, "ranAt": now.astimezone().isoformat(timespec="seconds"),
                   "summary": detail, "unackedErrors": errors, "warnings": warns,
                   "acked": acked_state, "staleAcks": stale_state,
                   "ackScopeMisses": miss_state}, f, indent=2)
    os.replace(tmp, state_path)
except Exception as e:
    out(f"WARNING: could not write state file: {e}")

# One event per change, not per run: a same-day re-run with the same summary adds nothing.
if not (same_day and prev_state.get("summary") == detail):
    try:
        entry = {"ts": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
                 "agent": "agent-check", "event": "error" if errors else "success", "detail": detail}
        with open(os.path.join(root, "rawr-events.log"), "a") as f:
            f.write(json.dumps(entry) + "\n")
    except Exception as e:
        out(f"WARNING: could not append rawr-events.log: {e}")

if errors != prev_errors:
    new, gone = sorted(set(errors) - set(prev_errors)), sorted(set(prev_errors) - set(errors))
    lines = ["launchd agent check"]
    if new:
        lines.append("New ERROR: " + ", ".join(new))
        for l in new:
            for ll, f in all_f:
                if ll == l and f["severity"] == "ERROR" and not f["ack"]:
                    lines.append(f"- {l} {f['kind']}: {f['detail'][:200]}")
    if gone:
        lines.append("Resolved: " + ", ".join(gone))
    lines.append(summary)
    lines.append("Run scripts/check-agents.sh for detail. Ack by-design cases in scripts/check-agents.ack.json.")
    text = "\n".join(lines)

    def env_keys():
        keys = {}
        for p in (os.path.expanduser("~/.config/keys.env"), os.path.join(root, ".env")):
            try:
                for raw in open(p):
                    m = re.match(r"^\s*(?:export\s+)?(TELEGRAM_BOT_TOKEN|TELEGRAM_CHAT_ID)=(.*)$", raw)
                    if m and m.group(1) not in keys:
                        keys[m.group(1)] = m.group(2).strip().strip("'\"")
            except FileNotFoundError:
                pass
        return keys
    keys = env_keys()
    token = E.get("TELEGRAM_BOT_TOKEN") or keys.get("TELEGRAM_BOT_TOKEN")
    chat = E.get("TELEGRAM_CHAT_ID") or keys.get("TELEGRAM_CHAT_ID")
    if notify and token and chat:
        try:
            data = urllib.parse.urlencode({"chat_id": chat, "text": text}).encode()
            with urllib.request.urlopen(f"https://api.telegram.org/bot{token}/sendMessage", data, timeout=15) as r:
                ok = json.load(r).get("ok")
            out("Telegram notice sent (error set changed)" if ok else "WARNING: Telegram returned ok=false")
        except Exception as e:
            out(f"WARNING: Telegram send failed ({type(e).__name__}); message follows")
            print(text)
    else:
        out("error set changed; Telegram " + ("disabled" if not notify else "keys missing") + ", message follows")
        print(text)

sys.exit(1 if errors else 0)
PYEOF
