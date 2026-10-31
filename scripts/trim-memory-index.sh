#!/bin/bash
# trim-memory-index.sh
#
# Byte budget for memory/index.md - the WHOLE file. index.md is embedded verbatim
# in every planner, auditor and worker prompt, so the thing that needs a bound is
# the file, and a budget over part of it just relocates the growth to the rest.
# That has now happened twice here. The 2026-08-30 budget watched `## Key
# Decisions` only and twelve dated records piled up under `## Projects`; the
# 2026-09-07 fix widened it to dated bullets under every heading, but still
# counted ONLY dated bytes - on 2026-09-21 the file was 29.7KB while the budget
# saw 13.0KB of it (44%) and sat below its own 14KB cap, so it never fired. Same
# half-a-file failure goals.md had until 2026-09-13; this mirrors trim-goals.sh.
#
# `scripts/slim-memory-index.sh` owns the other axis (non-active-tier project
# lines, selected by `^- ` + backtick-quoted `projects/<slug>/`). The two must
# stay disjoint: that script selects project-slug bullets, this one selects
# dated bullets, and neither may start matching the other's lines.
#
# What is COUNTED and what is MOVED are deliberately different:
#   - counted: every byte of the file (headings, pointers, undated, dated).
#   - moved: only bullets that OPEN with a `YYYY-MM-DD` date (optionally
#     bold-wrapped) - incident records whose durable rule already lives in
#     goals.md or the catalog. Undated bullets (reference gotchas, active-tier
#     project summaries) are NEVER moved automatically, whatever the budget.
#
# While the file exceeds MEMORY_INDEX_MAX_KB AND more than MEMORY_INDEX_KEEP_MIN
# dated bullets remain, the oldest BY DATE (file order is not date order) is
# moved verbatim into the append-only memory/index-key-decisions-archive.md.
# Kept bullets stay in their original position under their original heading -
# this filters, it never reorders and never migrates a bullet between sections.
#
# If the file is STILL over cap with the dated bullets at their floor, nothing
# is left that this script may move. The trim it could do is written first, then
# it prints an over-budget report naming the largest undated bullets and exits 3
# (distinct from 1 = error). run-planner.sh embeds that report as
# <memory_index_budget>: distilling an undated bullet (closed-rollout history to
# the archive verbatim, the still-reusable rule kept in index.md) is a judgement
# call for an agent, not a byte-count rule for a script. Worker treats 3 as a
# notice.
#
# Defaults from a census on 2026-09-21, after the one-time distil of the three
# largest closed-rollout bullets: undated ~11.4KB + headings/pointers ~1.4KB =
# ~12.8KB never movable; the 5 newest dated bullets weigh ~5.9KB. 22KB cap =
# that ~18.7KB fixed-at-floor + ~3.3KB of trimmable headroom, so the script trims
# routinely by bytes instead of pinning to its floor, and a new undated bullet
# or two still fits before exit 3 fires. The floor stays 5 (~27% of cap) - a
# floor at or near its own cap is a silent no-op that still prints a plausible
# census, so the census states the ratio every run. Per-bullet size keeps
# drifting up (newest dated bullets are 1.5-3KB), which is why this is bytes.
#
# MEMORY_INDEX_MAX_KB is new on 2026-09-21. The old MEMORY_INDEX_DATED_MAX_KB /
# KEY_DECISIONS_MAX_KB (dated-block-only cap) are deliberately NOT honoured: the
# figure changed meaning, and a stale 14 passed as a whole-file cap would archive
# almost every dated bullet. The script warns if either is still set. The floor
# keeps its meaning, so MEMORY_INDEX_DATED_KEEP_MIN / KEY_DECISIONS_KEEP_MIN are
# still read as fallbacks.
#
# The pointer lines are the only lines this script authors. Presence is matched
# loosely (any line naming the archive path), because the planner rewords this
# file and an exact-match predicate has broken on that once already (goals.md).
#
# Blank lines: a dropped bullet's trailing blank is re-emitted so paragraph
# spacing survives, which used to mean N adjacent drops left N blanks - by
# 2026-10-09 a 14-line gap sat before the first dated bullet, invisible to the
# sanity check (it compares non-blank lines only). Now any interior blank run
# that a dropped bullet touches collapses to one blank, any interior run of 3+
# collapses to one whatever made it (so an existing gap is cleaned even on a
# run that moves nothing), and the rebuilt file is asserted to hold no interior
# run of more than 2 blank lines. Hand-authored 2-blank runs are left alone;
# the run at end-of-file is never touched (it carries the final newline).
#
# Idempotent: a re-run with nothing to move is a no-op (and exits 3 again if
# still over budget). A bullet whose first line is already in the archive is
# removed without a second append (expect fewer appends than removals).
# Fail-safe: any error exits 1 with index.md untouched (tmp write + re-read
# sanity checks + atomic replace). DRY_RUN=1 prints the census and would-be
# report only, and exits 0 unless the parse fails.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="${WORKDIR:-$(cd "${SCRIPT_DIR}/.." && pwd)}"
MAX_KB="${MEMORY_INDEX_MAX_KB:-22}"
# the floor kept its meaning across the 2026-09-21 rework, so old names still count
KEEP_MIN="${MEMORY_INDEX_KEEP_MIN:-${MEMORY_INDEX_DATED_KEEP_MIN:-${KEY_DECISIONS_KEEP_MIN:-5}}}"
DRY_RUN="${DRY_RUN:-0}"
if [ -n "${MEMORY_INDEX_DATED_MAX_KB:-}${KEY_DECISIONS_MAX_KB:-}" ]; then
  echo "trim-memory-index: WARNING: MEMORY_INDEX_DATED_MAX_KB/KEY_DECISIONS_MAX_KB are ignored since 2026-09-21 (they capped the dated block only); set MEMORY_INDEX_MAX_KB to a WHOLE-FILE figure" >&2
fi

python3 - "$ROOT" "$MAX_KB" "$KEEP_MIN" "$DRY_RUN" <<'PYEOF'
import os, re, sys, datetime, tempfile, shutil

root, max_kb, keep_min, dry_run = sys.argv[1], float(sys.argv[2]), int(sys.argv[3]), sys.argv[4] == "1"
index_path = os.path.join(root, "memory", "index.md")
archive_path = os.path.join(root, "memory", "index-key-decisions-archive.md")

PRIMARY_HEADING = "## Key Decisions"
GUARD = "memory/index-key-decisions-archive.md"
# the date may be bold-wrapped: "- 2026-08-29 ..." or "- **2026-08-29 ..."
DATED_RE = re.compile(r"^- \*{0,2}(\d{4}-\d{2}-\d{2})")
EXIT_OVER_BUDGET = 3
REPORT_TOP = 6
cap = int(max_kb * 1024)
today = datetime.date.today().isoformat()

PRIMARY_POINTER = (
    "_Oldest dated decisions archived to " + GUARD + " by the WHOLE-FILE byte budget in "
    "`scripts/trim-memory-index.sh` (it moves only dated bullets; undated gotchas and project "
    "lines are distilled by the planner when it exits 3). Read the archive when a project's "
    "incident history matters._")
SECONDARY_POINTER = (
    "_Dated incident bullets in this section are subject to the whole-file byte budget in "
    "`scripts/trim-memory-index.sh`; the oldest are archived to " + GUARD + ". The "
    "undated project lines above/below are not eligible._")


def die(msg):
    print(f"trim-memory-index: {msg}, aborting", file=sys.stderr)
    sys.exit(1)


# --- parse the whole file into nodes ---------------------------------------
# node kinds: ["head", line] | ["raw", line] | ["bullet", date_or_None, [lines], heading]
if not os.path.exists(index_path):
    die(f"{index_path} does not exist")
text = open(index_path, encoding="utf-8").read()
lines = text.split("\n")
if PRIMARY_HEADING not in lines:
    die(f"'{PRIMARY_HEADING}' heading not found in index.md")

nodes, cur, heading = [], None, None
for line in lines:
    if line.startswith("## "):
        cur, heading = None, line
        nodes.append(["head", line])
    elif line.startswith("- "):
        m = DATED_RE.match(line)
        cur = ["bullet", m.group(1) if m else None, [line], heading]
        nodes.append(cur)
    elif cur is not None:
        cur[2].append(line)
    else:
        nodes.append(["raw", line])

bullets = [n for n in nodes if n[0] == "bullet"]
if not bullets:
    die("no bullets found in index.md")
dated = [b for b in bullets if b[1]]
undated = [b for b in bullets if not b[1]]
if not dated:
    die("no dated bullets found - nothing this script is allowed to archive")


def blank_runs(ls):
    """(start, length) of every INTERIOR run of blank lines - a run that reaches
    the end of the list carries the file's final newline and is never counted."""
    runs, i = [], 0
    while i < len(ls):
        if not ls[i].strip():
            j = i
            while j < len(ls) and not ls[j].strip():
                j += 1
            if j < len(ls):
                runs.append((i, j - i))
            i = j
        else:
            i += 1
    return runs


gaps = [r for r in blank_runs(lines) if r[1] >= 3]
gap_excess = sum(n - 1 for _, n in gaps)


def block_bytes(bs):
    return len("\n".join("\n".join(b[2]) for b in bs).encode("utf-8"))


# --- select by WHOLE-FILE bytes, oldest dated bullet first -----------------
# Each removal takes the bullet's bytes plus one joining newline (its trailing
# blank lines are kept by the rebuild below). Estimated here, then asserted
# against the real rebuilt file before anything touches disk.
def nbytes(s):
    return len(s.encode("utf-8"))


def kb(n):
    return f"{n / 1024:.1f}KB"


def bullet_cost(b):
    body = list(b[2])
    while body and not body[-1].strip():
        body.pop()
    return nbytes("\n".join(body)) + 1


file_bytes = nbytes(text)
dated_bytes = block_bytes(dated)
undated_bytes = block_bytes(undated)
# stable sort by date; ties keep file order, so the oldest of a tied date goes first
order = sorted(range(len(dated)), key=lambda i: dated[i][1])
kept_idx, moved, est = set(range(len(dated))), [], file_bytes
for i in order:
    if est <= cap or len(kept_idx) <= keep_min:
        break
    kept_idx.discard(i)
    moved.append(dated[i])
    est -= bullet_cost(dated[i])
kept = [dated[j] for j in sorted(kept_idx)]
floor_n = min(keep_min, len(dated))
floor_set = sorted(range(len(dated)), key=lambda i: dated[i][1])[len(dated) - floor_n:]
floor_bytes = sum(bullet_cost(dated[i]) for i in floor_set)
fixed_at_floor = file_bytes - sum(bullet_cost(b) for b in dated) + floor_bytes

archive_text = open(archive_path, encoding="utf-8").read() if os.path.exists(archive_path) else ""
archive_lines = set(archive_text.split("\n"))
to_append = [b for b in moved if b[2][0] not in archive_lines]
already = len(moved) - len(to_append)

# --- which headings hold dated bullets, and do they carry the pointer? -----
headings = [n[1] for n in nodes if n[0] == "head"]
dated_headings = []
for b in dated:
    if b[3] is not None and b[3] not in dated_headings:
        dated_headings.append(b[3])
if PRIMARY_HEADING not in dated_headings:
    dated_headings.insert(0, PRIMARY_HEADING)


def section_lines(h):
    """Every raw/head line under heading h, for pointer-presence checks."""
    out, active = [], False
    for n in nodes:
        if n[0] == "head":
            active = n[1] == h
        elif active and n[0] == "raw":
            out.append(n[1])
    return out


missing_pointer = [h for h in dated_headings if not any(GUARD in l for l in section_lines(h))]

by_head = {}
for b in dated:
    by_head[b[3]] = by_head.get(b[3], 0) + 1
spread = ", ".join(f"{h.lstrip('# ')}={n}" for h, n in by_head.items())
print(f"trim-memory-index: index.md {kb(file_bytes)} = {len(undated)} undated "
      f"({kb(undated_bytes)}, never moved) + {len(dated)} dated ({kb(dated_bytes)} across {spread}) "
      f"+ headings/pointers; cap {max_kb:g}KB whole file, floor {keep_min} -> move {len(moved)} "
      f"[{', '.join(b[1] for b in moved) or 'none'}]"
      f"{f', {already} already archived' if already else ''}, "
      f"keep {len(kept)} dated, file after ~{kb(est)}; "
      f"pointers {'all present' if not missing_pointer else 'missing in ' + ', '.join(missing_pointer)}; "
      f"blank gaps {'none' if not gaps else f'{len(gaps)} (longest {max(n for _, n in gaps)}, {gap_excess} line(s) to collapse)'}")
print(f"trim-memory-index: floor check - {floor_n} newest dated weigh {kb(floor_bytes)} "
      f"({100 * floor_bytes / cap:.0f}% of cap); never-movable + floor = {kb(fixed_at_floor)} -> "
      + (f"{kb(cap - fixed_at_floor)} of trimmable headroom" if fixed_at_floor <= cap
         else f"over cap by {kb(fixed_at_floor - cap)} even at the floor"))
if floor_bytes > cap / 2:
    sys.stdout.flush()
    print("trim-memory-index: WARNING: the floor alone is over half the cap - a floor that approaches "
          "its cap makes the budget a no-op; raise MEMORY_INDEX_MAX_KB or lower MEMORY_INDEX_KEEP_MIN",
          file=sys.stderr)


def over_budget_report(after):
    largest = sorted(undated, key=lambda b: bullet_cost(b), reverse=True)[:REPORT_TOP]
    out = [f"trim-memory-index: OVER BUDGET - memory/index.md is {kb(after)} against a {max_kb:g}KB "
           f"whole-file cap with the dated bullets at their floor ({len(kept)}). Nothing left that this "
           f"script may move: undated bullets are active reference and are never archived automatically.",
           f"trim-memory-index: ACTION (planner): distil at least {kb(after - cap)} out of memory/index.md's "
           f"undated bullets ({len(undated)}, {kb(undated_bytes)}) - move closed-rollout history verbatim to "
           f"{GUARD} under a dated `## Distilled <date>` heading and leave a short form that keeps every "
           f"still-reusable rule plus a pointer; drop no constraint. Largest undated bullets:"]
    for b in largest:
        first = b[2][0][2:].strip()
        out.append(f"  {bullet_cost(b):>5}B  [{(b[3] or '').lstrip('# ')}] {first[:90]}{'...' if len(first) > 90 else ''}")
    return "\n".join(out)


if dry_run:
    if est > cap:
        print(over_budget_report(est))
        print(f"trim-memory-index: (DRY_RUN) a real run would exit {EXIT_OVER_BUDGET}")
    sys.exit(0)
if not moved and not missing_pointer and not gaps:
    print("trim-memory-index: nothing to move")
    if file_bytes > cap:
        print(over_budget_report(file_bytes))
        sys.exit(EXIT_OVER_BUDGET)
    sys.exit(0)

# --- rebuild the file (filter in place, never reorder) ---------------------
# `out` holds (line, from_drop) so the blank collapse below knows which blanks a
# dropped bullet left behind
drop = {id(b) for b in moved}
out, pending_head = [], None
for n in nodes:
    if n[0] == "head":
        out.append((n[1], False))
        pending_head = n[1] if n[1] in missing_pointer else None
        continue
    if pending_head is not None:
        if n[0] == "raw" and not n[1].strip():
            continue  # swallow the heading's blank padding; we re-emit our own
        out.extend((l, False) for l in ["", PRIMARY_POINTER if pending_head == PRIMARY_HEADING else SECONDARY_POINTER, ""])
        pending_head = None
    if n[0] == "raw":
        out.append((n[1], False))
    elif id(n) not in drop:
        out.extend((l, False) for l in n[2])
    else:
        # a dropped bullet still contributes its trailing blank lines, so the
        # file keeps its paragraph spacing and its final newline; the collapse
        # below stops adjacent drops stacking them into a gap
        trailing = []
        for l in reversed(n[2]):
            if l.strip():
                break
            trailing.append(l)
        out.extend((l, True) for l in trailing)
if pending_head is not None:  # heading was the very last thing in the file
    out.extend((l, False) for l in ["", PRIMARY_POINTER if pending_head == PRIMARY_HEADING else SECONDARY_POINTER])

# collapse interior blank runs: to one blank if a dropped bullet touched the
# run (and it is 2+ long), or if it is 3+ long whatever made it
collapsed_bytes, skip = 0, set()
for start, length in blank_runs([l for l, _ in out]):
    run = out[start:start + length]
    if length >= 3 or (length >= 2 and any(d for _, d in run)):
        for k in range(start + 1, start + length):
            skip.add(k)
            collapsed_bytes += nbytes(out[k][0]) + 1
out = [l for k, (l, _) in enumerate(out) if k not in skip]
new_text = "\n".join(out)
if text.endswith("\n") and not new_text.endswith("\n"):
    new_text += "\n"

# --- sanity checks before touching disk ------------------------------------
# re-parse the rebuilt file with the same grammar, so continuation lines are
# compared as part of their bullet and never mistaken for standalone content
new_nodes, cur = [], None
for line in new_text.split("\n"):
    if line.startswith("## "):
        cur = None
        new_nodes.append(["head", line])
    elif line.startswith("- "):
        cur = ["bullet", None, [line], None]
        new_nodes.append(cur)
    elif cur is not None:
        cur[2].append(line)
    else:
        new_nodes.append(["raw", line])

if any(n > 2 for _, n in blank_runs(new_text.split("\n"))):
    die("rebuilt file still holds an interior run of more than 2 blank lines")
if [n[1] for n in new_nodes if n[0] == "head"] != headings:
    die("heading set changed")
# pointer lines are ours to add and to reword, so both sides exclude them;
# every other non-bullet line must survive verbatim and in order
old_raw = [n[1] for n in nodes if n[0] == "raw" and n[1].strip() and GUARD not in n[1]]
new_raw = [n[1] for n in new_nodes if n[0] == "raw" and n[1].strip() and GUARD not in n[1]]
if old_raw != new_raw:
    die("non-bullet content changed, reordered or introduced")
new_bullets = [n for n in new_nodes if n[0] == "bullet"]
expected = [b for b in bullets if id(b) not in drop]
if [n[2][0] for n in new_bullets] != [b[2][0] for b in expected]:
    die("kept bullet set/order mismatch")
if any("\n".join(n[2]).strip() != "\n".join(b[2]).strip() for n, b in zip(new_bullets, expected)):
    die("a kept bullet's body changed")
if any(b[2][0] not in {n[2][0] for n in new_bullets} for b in undated):
    die("an undated bullet was dropped")
if len(kept) < floor_n:
    die("kept fewer dated bullets than the floor")
# the estimate drove selection; the real file must agree once pointer
# insertions (a few hundred bytes, only when one was missing) are allowed for,
# less exactly the blank lines the collapse removed
if not missing_pointer and nbytes(new_text) != est - collapsed_bytes:
    die(f"rebuilt size {nbytes(new_text)} disagrees with the selection estimate {est} less {collapsed_bytes} collapsed")
for h in dated_headings:
    if h in missing_pointer:
        seen, active = False, False
        for n in new_nodes:
            if n[0] == "head":
                active = n[1] == h
            elif active and n[0] == "raw" and GUARD in n[1]:
                seen = True
        if not seen:
            die(f"pointer insertion did not land under {h}")

# --- write archive (append-only) then index.md (tmp + atomic replace) ------
if to_append:
    if archive_text:
        prefix = "" if archive_text.endswith("\n\n") else ("\n" if archive_text.endswith("\n") else "\n\n")
    else:
        prefix = ("# memory/index.md dated-decision archive\n\n"
                  "Append-only. Bullets moved here verbatim from memory/index.md by "
                  "`scripts/trim-memory-index.sh` enforcing its whole-file byte budget. "
                  "Do not edit. These are still true - they are simply too old to justify a slot in every "
                  "planner/worker prompt, so read this file when a project's incident history matters.\n\n")
    origin = ", ".join(sorted({b[3] or "(no heading)" for b in to_append}))
    header = (f"## Archived from memory/index.md {today}\n\n"
              f"The {len(to_append)} oldest dated bullet(s) ({to_append[0][1]} through "
              f"{to_append[-1][1]}), from {origin}, archived verbatim under the {max_kb:g}KB whole-file cap.\n"
              + (f"{already} further bullet(s) removed in the same run were already present above from an\n"
                 "earlier pass and were not duplicated.\n" if already else ""))
    body = "\n\n".join("\n".join(b[2]).strip() for b in to_append)
    with open(archive_path, "a", encoding="utf-8") as f:
        f.write(prefix + header + "\n" + body + "\n")
    check = open(archive_path, encoding="utf-8").read()
    if not all(b[2][0] in check for b in moved):
        die("archive is not a superset of the removed bullets")

fd, tmp = tempfile.mkstemp(prefix="index.md.", dir=os.path.dirname(index_path))
with os.fdopen(fd, "w", encoding="utf-8") as f:
    f.write(new_text)
if open(tmp, encoding="utf-8").read() != new_text:
    os.unlink(tmp)
    die("tmp re-read mismatch")
shutil.move(tmp, index_path)
after = nbytes(new_text)
print(f"trim-memory-index: index.md {file_bytes} -> {after} bytes; "
      f"archived {len(to_append)} bullet(s) to {GUARD}"
      f"{f'; collapsed {collapsed_bytes}B of blank lines' if collapsed_bytes else ''}")
if after > cap:
    print(over_budget_report(after))
    sys.exit(EXIT_OVER_BUDGET)
PYEOF
