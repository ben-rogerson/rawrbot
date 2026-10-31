#!/bin/bash
# trim-goals.sh
#
# Byte budget for goals.md - the WHOLE file, not one section. goals.md is
# embedded whole in every planner/auditor/worker prompt, so the thing that needs
# a bound is the file. Until 2026-09-13 this script capped only the dated-entry
# block of `### Observed Patterns` (14KB), and the growth simply moved next door:
# the planner-written Live rules above the block reached 11.6KB / 29 bullets
# with nothing watching them, while the dated block sat at its floor. Same
# half-a-file failure as memory/index.md's budget (fixed 2026-09-07).
#
# The file has three parts, handled asymmetrically:
#   - header (everything above `### Observed Patterns`, including generated
#     sections such as bens-tech-sync's "Recently Starred Repos" (<=1.5KB) and
#     its `> ⚠ STALE:` lines) - counted, never touched.
#   - Live rules (the section text down to `**Most recent entries:**`) -
#     counted, NEVER moved. They are active constraints the planner is obeying
#     right now; silently archiving one deletes a rule from the prompt. The one
#     line this script owns is the archive pointer ("Full archived doctrine ...").
#   - dated entries (below the marker) - the only thing the script may move.
#
# While the file exceeds GOALS_MAX_KB AND more than GOALS_KEEP_MIN dated entries
# remain, the oldest entry is moved verbatim into the append-only
# memory/goals-observed-patterns-archive.md under a `## Compacted <today>`
# header. An entry whose heading line is already in the archive is removed from
# goals.md but NOT duplicated (expect fewer appends than removals).
#
# If the file is STILL over cap once the dated block is at its floor, there is
# nothing left the script is allowed to move. It then prints an over-budget
# report naming the largest Live rules and exits 3 (distinct from 1 = error).
# The trim it could do is still written first. run-planner.sh embeds that report
# in the planner prompt, because distilling Live rules is the planner's job.
#
# Defaults from a census on 2026-09-13: header 4.1KB, Live rules 11.6KB, 4 dated
# entries 11.1KB (newest 3 = 8.2KB). 22KB = header + ~1.5KB generated-section
# headroom + ~8KB floor + ~8KB of Live rules, so today's file reports ~2KB over
# at the floor: that is the distil pass, not a bug. The floor is ~37% of the cap
# - a floor at or near its own cap turns a budget into a permanent no-op that
# still prints a plausible census, so the census states the ratio every run.
#
# GOALS_MAX_KB changed meaning on 2026-09-13 (was: dated block only, default 14).
# No caller sets it; anything that does must now pass a whole-file figure.
#
# Idempotent: a re-run with nothing to move is a no-op (and exits 3 again if
# still over budget). Fail-safe: any error exits 1 with goals.md untouched (tmp
# write + re-read sanity checks + atomic replace). DRY_RUN=1 prints the census
# and would-be report only, and always exits 0 unless the parse fails.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="${WORKDIR:-$(cd "${SCRIPT_DIR}/.." && pwd)}"
GOALS_MAX_KB="${GOALS_MAX_KB:-22}"
GOALS_KEEP_MIN="${GOALS_KEEP_MIN:-3}"
DRY_RUN="${DRY_RUN:-0}"

python3 - "$ROOT" "$GOALS_MAX_KB" "$GOALS_KEEP_MIN" "$DRY_RUN" <<'PYEOF'
import os, re, sys, datetime, tempfile, shutil

root, max_kb, keep_min, dry_run = sys.argv[1], float(sys.argv[2]), int(sys.argv[3]), sys.argv[4] == "1"
goals_path = os.path.join(root, "goals.md")
archive_rel = "memory/goals-observed-patterns-archive.md"
archive_path = os.path.join(root, archive_rel)

EXIT_OVER_BUDGET = 3
REPORT_TOP = 6
SECTION_RE = re.compile(r"^### Observed Patterns")
MARKER = "**Most recent entries:**"
# the date can carry a suffix ("2026-04-19 pm"), so tolerate trailing text in the parens
ENTRY_RE = re.compile(r"^- \*\*.*\(observed (\d{4}-\d{2}-\d{2})[^)]*\)\*\*:", re.M)
# older pointer wording carried a count + date range; rewritten when present
POINTER_COUNT_RE = re.compile(r"^(Full archived doctrine \()(\d+) dated entries, (\d{4}-\d{2}-\d{2}) -> (\d{4}-\d{2}-\d{2})(:)")
NOTE_GUARD = "scripts/trim-goals.sh"
OLD_NOTES = [
    (" Byte budget enforced automatically by `scripts/trim-goals.sh` "
     "(cap GOALS_MAX_KB, floor GOALS_KEEP_MIN most-recent entries) - do not re-run a manual "
     "entry-count split. Distilling an entry's durable doctrine into the Live rules above "
     "stays the planner's job; the script only moves prose."),
]
NOTE = (" Whole-file byte budget enforced by `scripts/trim-goals.sh` (cap GOALS_MAX_KB, floor "
        "GOALS_KEEP_MIN most-recent entries): it only moves dated entries, never Live rules - "
        "when the file is still over cap at the floor it exits 3 naming the largest rules, and "
        "the planner must distil them (merge, never drop a constraint).")
cap = int(max_kb * 1024)
today = datetime.date.today().isoformat()


def die(msg):
    print(f"trim-goals: {msg}, aborting", file=sys.stderr)
    sys.exit(1)


def nbytes(s):
    return len(s.encode("utf-8"))


def kb(n):
    return f"{n / 1024:.1f}KB"


def is_pointer(line):
    # the pointer is the one Live-block line this script authors; both sides of
    # every before/after comparison must exclude it, or rewording it reads as a
    # changed rule
    return line.startswith("Full archived doctrine") and archive_rel in line


# --- locate the section ----------------------------------------------------
if not os.path.exists(goals_path):
    die(f"{goals_path} does not exist")
text = open(goals_path, encoding="utf-8").read()
lines = text.split("\n")

h = next((i for i, l in enumerate(lines) if SECTION_RE.match(l)), None)
if h is None:
    die("'### Observed Patterns' heading not found in goals.md")
end = len(lines)
for i in range(h + 1, len(lines)):
    if lines[i].startswith("## ") or lines[i].startswith("### "):
        end = i
        break
try:
    m = h + 1 + lines[h + 1:end].index(MARKER)
except ValueError:
    die(f"'{MARKER}' marker not found inside the Observed Patterns section")

head, live, block, tail = lines[:h + 1], lines[h + 1:m + 1], lines[m + 1:end], lines[end:]

# --- split the dated block into entries ------------------------------------
preamble, entries = [], []          # entries: list of (date, [lines])
for line in block:
    if ENTRY_RE.match(line):
        entries.append((ENTRY_RE.match(line).group(1), [line]))
    elif entries:
        entries[-1][1].append(line)
    else:
        preamble.append(line)
if not entries:
    die("no dated entries found under the marker")

# --- Live rules as bullets (report only; never rewritten) -------------------
rules, cur = [], None
for line in live:
    if line.startswith("- "):
        cur = [line]
        rules.append(cur)
    elif cur is not None and line.strip() and not is_pointer(line) and line != MARKER:
        cur.append(line)
    else:
        cur = None


def render(head_, live_, kept_):
    return "\n".join(head_ + live_ + preamble + [l for _, ls in kept_ for l in ls] + tail)


def entries_bytes(es):
    return nbytes("\n".join("\n".join(ls) for _, ls in es))


if render(head, live, entries) != text:
    die("parse does not round-trip the file")

# --- pointer note (independent of which entries move) -----------------------
new_live, pointer_idx = list(live), None
for i, line in enumerate(new_live):
    if is_pointer(line):
        pointer_idx = i
        for old in OLD_NOTES:
            line = line.replace(old, "")
        if NOTE_GUARD not in line:
            line = line.rstrip() + NOTE
        new_live[i] = line
        break
note_changed = new_live != live

# --- select by whole-file bytes, oldest entry first ------------------------
file_bytes = nbytes(text)
header_bytes = nbytes("\n".join(head))
live_bytes = nbytes("\n".join(live))
rules_bytes = sum(nbytes("\n".join(r)) for r in rules)
dated_bytes = entries_bytes(entries)
floor_n = min(keep_min, len(entries))
floor_bytes = entries_bytes(entries[len(entries) - floor_n:])
non_archivable = file_bytes - dated_bytes

kept, moved = list(entries), []
while nbytes(render(head, new_live, kept)) > cap and len(kept) > keep_min:
    moved.append(kept.pop(0))

archive_text = open(archive_path, encoding="utf-8").read() if os.path.exists(archive_path) else ""
archive_lines = set(archive_text.split("\n"))
to_append = [e for e in moved if e[1][0] not in archive_lines]
already = len(moved) - len(to_append)

if moved and pointer_idx is not None:
    pm = POINTER_COUNT_RE.match(new_live[pointer_idx])
    if pm:
        archived = ENTRY_RE.findall(archive_text) if archive_text else []
        dates = sorted(archived + [d for d, _ in to_append])
        new_live[pointer_idx] = POINTER_COUNT_RE.sub(
            lambda _pm, c=len(dates), a=dates: f"{_pm.group(1)}{c} dated entries, {a[0]} -> {a[-1]}{_pm.group(5)}",
            new_live[pointer_idx])

new_head = list(head)
if moved:
    new_head[h] = re.sub(r"\(compacted \d{4}-\d{2}-\d{2}\)", f"(compacted {today})", new_head[h])

new_text = render(new_head, new_live, kept)
after_bytes = nbytes(new_text)
fixed_at_floor = non_archivable + floor_bytes

print(f"trim-goals: goals.md {kb(file_bytes)} = header {kb(header_bytes)} + Live rules {kb(live_bytes)} "
      f"({len(rules)} bullets) + dated {kb(dated_bytes)} ({len(entries)} entries); "
      f"cap {max_kb:g}KB whole file, floor {keep_min} -> move {len(moved)} "
      f"[{', '.join(d for d, _ in moved) or 'none'}]"
      f"{f', {already} already archived' if already else ''}, "
      f"keep {len(kept)}, file after {kb(after_bytes)}")
print(f"trim-goals: floor check - {floor_n} newest entries weigh {kb(floor_bytes)} "
      f"({100 * floor_bytes / cap:.0f}% of cap); non-archivable {kb(non_archivable)} + floor = "
      f"{kb(fixed_at_floor)} -> "
      + (f"{kb(cap - fixed_at_floor)} of trimmable headroom" if fixed_at_floor <= cap
         else f"over cap by {kb(fixed_at_floor - cap)} even at the floor"))
if floor_bytes > cap / 2:
    sys.stdout.flush()
    print(f"trim-goals: WARNING: the floor alone is over half the cap - a floor that approaches its cap "
          f"makes the budget a no-op; raise GOALS_MAX_KB or lower GOALS_KEEP_MIN", file=sys.stderr)
if pointer_idx is None:
    print("trim-goals: WARNING: archive pointer line not found in the Live rules block", file=sys.stderr)


def over_budget_report():
    over = after_bytes - cap
    largest = sorted(rules, key=lambda r: nbytes("\n".join(r)), reverse=True)[:REPORT_TOP]
    out = [f"trim-goals: OVER BUDGET - goals.md is {kb(after_bytes)} against a {max_kb:g}KB whole-file cap "
           f"with the dated block at its floor ({len(kept)} entries). Nothing left that this script may move: "
           f"Live rules are active constraints and are never archived automatically.",
           f"trim-goals: ACTION (planner): distil at least {kb(over)} out of goals.md's Live rules "
           f"({len(rules)} bullets, {kb(rules_bytes)}) - merge bullets that state one lesson from several "
           f"incidents; drop no constraint. Largest Live rules:"]
    for r in largest:
        first = r[0][2:].strip()
        out.append(f"  {nbytes(chr(10).join(r)):>5}B  {first[:100]}{'...' if len(first) > 100 else ''}")
    return "\n".join(out)


if dry_run:
    if note_changed:
        print("trim-goals: pointer line note is missing or outdated (would be rewritten)")
    if after_bytes > cap:
        print(over_budget_report())
        print(f"trim-goals: (DRY_RUN) a real run would exit {EXIT_OVER_BUDGET}")
    sys.exit(0)

if moved or note_changed:
    # --- sanity checks before touching disk --------------------------------
    new_lines = new_text.split("\n")
    if "\n".join(lines[:h]) != "\n".join(new_lines[:h]):
        die("content above the section changed")
    if tail and "\n".join(tail) != "\n".join(new_lines[len(new_lines) - len(tail):]):
        die("content below the section changed")
    nh = next((i for i, l in enumerate(new_lines) if SECTION_RE.match(l)), None)
    if nh != h:
        die("section heading moved")
    try:
        nm = h + 1 + new_lines[h + 1:].index(MARKER)
    except ValueError:
        die("marker lost")
    if [l for l in live if not is_pointer(l)] != [l for l in new_lines[h + 1:nm + 1] if not is_pointer(l)]:
        die("Live rules block changed")
    new_entries = [l for l in new_lines[nm + 1:] if ENTRY_RE.match(l)]
    if new_entries != [ls[0] for _, ls in kept]:
        die("kept entry set/order mismatch")
    if len(new_entries) < floor_n:
        die("kept fewer entries than the floor")

    # --- write archive (append-only) then goals.md (tmp + atomic replace) ---
    if to_append:
        if archive_text:
            prefix = "" if archive_text.endswith("\n\n") else ("\n" if archive_text.endswith("\n") else "\n\n")
        else:
            prefix = "# goals.md Observed Patterns archive\n\nAppend-only. Do not edit.\n\n"
        body = "\n\n".join("\n".join(ls).strip() for _, ls in to_append)
        header = (f"## Compacted {today}\n\n"
                  f"Appended by `scripts/trim-goals.sh` enforcing the {max_kb:g}KB whole-file byte budget on\n"
                  f"goals.md: the {len(to_append)} oldest dated entries "
                  f"({to_append[0][0]} through {to_append[-1][0]}), archived verbatim.\n"
                  + (f"{already} further entry/entries removed from goals.md in the same run were already\n"
                     "present above from an earlier compaction and were not duplicated.\n" if already else "")
                  + "Append-only; do not edit.\n\n")
        with open(archive_path, "a", encoding="utf-8") as f:
            f.write(prefix + header + body + "\n")
        check = open(archive_path, encoding="utf-8").read()
        if not all(e[1][0] in check for e in moved):
            die("archive is not a superset of the removed entries")

    fd, tmp = tempfile.mkstemp(prefix="goals.md.", dir=os.path.dirname(goals_path) or ".")
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        f.write(new_text)
    if open(tmp, encoding="utf-8").read() != new_text:
        os.unlink(tmp)
        die("tmp re-read mismatch")
    shutil.move(tmp, goals_path)
    print(f"trim-goals: goals.md {file_bytes} -> {after_bytes} bytes; "
          f"archived {len(to_append)} entry/entries to {archive_rel}"
          f"{'; pointer note rewritten' if note_changed else ''}")
else:
    print("trim-goals: nothing to move")

if after_bytes > cap:
    print(over_budget_report())
    sys.exit(EXIT_OVER_BUDGET)
PYEOF
