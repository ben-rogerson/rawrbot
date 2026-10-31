#!/bin/bash
# slim-memory-index.sh
#
# Archives non-active-tier / uncatalogued `- \`projects/<slug>/\`` bullets from
# the `## Projects` section of memory/index.md verbatim into the append-only
# memory/index-projects-archive.md, leaving active-tier project bullets, the
# `- \`scripts/*\`` bullets and every non-bullet dated entry in place, plus a
# pointer stub directly under the heading. memory/index.md is embedded whole in
# every worker/planner prompt, so retired fleet history must not live there.
#
# Tier source of truth: fleetStatus in memory/project-catalog.json. A slug
# absent from the catalog counts as uncatalogued and is archived.
#
# Idempotent: re-runs append nothing (byte-for-byte line dedupe against the
# archive) and leave index.md untouched when nothing is left to move.
# Fail-safe: any error exits non-zero with index.md untouched (tmp write +
# re-read sanity check + mv -f). DRY_RUN=1 prints the census only.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="${WORKDIR:-$(cd "${SCRIPT_DIR}/.." && pwd)}"
DRY_RUN="${DRY_RUN:-0}"

python3 - "$ROOT" "$DRY_RUN" <<'PYEOF'
import json, os, re, sys, datetime, tempfile, shutil

root, dry_run = sys.argv[1], sys.argv[2] == "1"
index_path = os.path.join(root, "memory", "index.md")
catalog_path = os.path.join(root, "memory", "project-catalog.json")
archive_path = os.path.join(root, "memory", "index-projects-archive.md")

GUARD = "archived to memory/index-projects-archive.md"
HEADING = "## Projects"
BULLET_RE = re.compile(r"^- `projects/([^/`]+)/`")
today = datetime.date.today().isoformat()

# --- load inputs ----------------------------------------------------------
catalog = json.load(open(catalog_path))
rows = catalog.get("projects", catalog) if isinstance(catalog, dict) else catalog
if isinstance(rows, dict):
    rows = list(rows.values())
status = {}
for r in rows:
    slug = r.get("slug")
    if slug:
        status[slug] = r.get("fleetStatus") or "uncatalogued"
if not any(v == "active" for v in status.values()):
    print("slim-memory-index: catalog has no active rows, refusing to classify", file=sys.stderr)
    sys.exit(1)

text = open(index_path, encoding="utf-8").read()
lines = text.split("\n")
try:
    h = lines.index(HEADING)
except ValueError:
    print(f"slim-memory-index: '{HEADING}' heading not found in index.md", file=sys.stderr)
    sys.exit(1)
# section runs to the next '## ' heading or EOF
end = len(lines)
for i in range(h + 1, len(lines)):
    if lines[i].startswith("## "):
        end = i
        break
head, section, tail = lines[:h + 1], lines[h + 1:end], lines[end:]

archive_existing = set()
if os.path.exists(archive_path):
    archive_existing = set(open(archive_path, encoding="utf-8").read().split("\n"))

# --- classify --------------------------------------------------------------
keep, move = [], []
census = {"active": 0, "favourite": 0, "archived": 0, "uncatalogued": 0, "scripts": 0, "other": 0}
for line in section:
    m = BULLET_RE.match(line)
    if m:
        tier = status.get(m.group(1), "uncatalogued")
        census[tier if tier in census else "other"] += 1
        if tier == "active":
            keep.append(line)
        else:
            move.append(line)
    else:
        if line.startswith("- `scripts/"):
            census["scripts"] += 1
        elif line.strip():
            census["other"] += 1
        keep.append(line)

# dedupe (preserve order) within this run and against the archive
seen, to_append = set(), []
for line in move:
    if line in archive_existing or line in seen:
        continue
    seen.add(line)
    to_append.append(line)

has_guard = any(GUARD in l for l in keep)
print(f"slim-memory-index: census active={census['active']} favourite={census['favourite']} "
      f"archived={census['archived']} uncatalogued={census['uncatalogued']} scripts={census['scripts']} "
      f"non-bullet={census['other']} -> archive {len(move)} bullets ({len(to_append)} new unique), "
      f"pointer {'present' if has_guard else 'missing'}")

if dry_run:
    sys.exit(0)
if not move and has_guard:
    print("slim-memory-index: nothing to do")
    sys.exit(0)

# --- build new section -----------------------------------------------------
new_section = list(keep)
if not has_guard:
    # strip leading blank lines so the pointer sits directly under the heading
    while new_section and not new_section[0].strip():
        new_section.pop(0)
    pointer = (f"_Non-active-tier project lines {GUARD} {today} ({len(to_append)} entries); "
               "active-tier projects listed below, see memory/project-catalog.json for the full fleet._")
    new_section = ["", pointer, ""] + new_section
new_text = "\n".join(head + new_section + tail)

# --- sanity checks before touching disk ------------------------------------
new_lines = new_text.split("\n")
old_headings = [l for l in lines if l.startswith("## ")]
new_headings = [l for l in new_lines if l.startswith("## ")]
if old_headings != new_headings:
    print("slim-memory-index: heading set changed, aborting", file=sys.stderr)
    sys.exit(1)
kept_bullets = [l for l in new_lines[h + 1:] if BULLET_RE.match(l)]
if len(kept_bullets) != census["active"]:
    print("slim-memory-index: kept bullet count mismatch, aborting", file=sys.stderr)
    sys.exit(1)
non_bullet_old = [l for l in section if not BULLET_RE.match(l) and l.strip()]
non_bullet_new = [l for l in new_lines[h + 1:] if not BULLET_RE.match(l) and l.strip() and GUARD not in l]
if non_bullet_old != non_bullet_new:
    print("slim-memory-index: non-bullet content changed, aborting", file=sys.stderr)
    sys.exit(1)
if "\n".join(head) != "\n".join(new_lines[:h + 1]):
    print("slim-memory-index: content above the section changed, aborting", file=sys.stderr)
    sys.exit(1)

# --- write archive (append-only) then index.md (tmp + mv) --------------------
if to_append:
    prefix = ""
    if os.path.exists(archive_path):
        existing = open(archive_path, encoding="utf-8").read()
        prefix = "" if existing.endswith("\n\n") else ("\n" if existing.endswith("\n") else "\n\n")
    else:
        prefix = ("# memory/index.md project-line archive\n\n"
                  "Append-only. Lines moved here verbatim from the `## Projects` section of memory/index.md "
                  "because their project is favourite/archived tier or absent from memory/project-catalog.json. "
                  "Do not edit; active-tier detail lives in memory/index.md, fleet detail in the catalog.\n\n")
    with open(archive_path, "a", encoding="utf-8") as f:
        f.write(prefix + f"## Archived from memory/index.md {today}\n\n" + "\n".join(to_append) + "\n")

fd, tmp = tempfile.mkstemp(prefix="index.md.", dir=os.path.dirname(index_path))
with os.fdopen(fd, "w", encoding="utf-8") as f:
    f.write(new_text)
check = open(tmp, encoding="utf-8").read()
if check != new_text:
    os.unlink(tmp)
    print("slim-memory-index: tmp re-read mismatch, aborting", file=sys.stderr)
    sys.exit(1)
shutil.move(tmp, index_path)
print(f"slim-memory-index: index.md {len(text)} -> {len(new_text)} bytes; "
      f"archived {len(to_append)} line(s) to memory/index-projects-archive.md")
PYEOF
