---
agent: scanner
injected_by: scripts/run-scanner.sh
variables:
  WORKDIR: absolute path to working directory
  PROJECT_SLUG: folder name of the project being scanned (under projects/)
  README: contents of the project's README.md, capped at SCANNER_README_MAX_BYTES (default 24576) with a truncation marker
  PKG: contents of the project's package.json
  SRC_LISTING: newline-separated directory listing of the project's src/
  CATALOG_CONTEXT: index built from memory/project-catalog.json - this project's full row plus one line per other project (or "(not yet created)")
  MODE: "NEW PROJECT" or "EXISTING PROJECT UPDATE"
  ACTION: "added" (new project) or "updated" (existing) - used in the progress log line
  TASK_INSTRUCTIONS: conditional block - "SPAWN FOLLOW-UP TASKS" (new project) or "NO TASK SPAWNING" (existing project update)
---

You are an autonomous project scanner working in <<WORKDIR>>.

MODE: <<MODE>>
PROJECT: <<PROJECT_SLUG>>

<project_readme>
<<README>>
</project_readme>

<project_package_json>
<<PKG>>
</project_package_json>

<project_src_listing>
<<SRC_LISTING>>
</project_src_listing>

<existing_catalog>
<<CATALOG_CONTEXT>>
</existing_catalog>

---

Follow these steps exactly:

STEP 1 - BUILD FINGERPRINT
Create a fingerprint for <<PROJECT_SLUG>>:
- slug: "<<PROJECT_SLUG>>"
- domain: <primary domain, e.g. "personal productivity / journaling">
- purpose: <one sentence describing what it does>
- keyFeatures: [<3-5 key features as strings>]
- techPatterns: [<framework, router, db, styling, etc. as strings>]
- aiIntegration: <AI model/SDK used, or "none">
- deployed: <true if a live URL is evident from the README, else false>
- deployedUrl: <URL string if deployed, else null>

STEP 2 - UPDATE CATALOG FILES
<existing_catalog> above is an index, not the catalog. Do not Read the whole of memory/project-catalog.json into context (160KB); update the file on disk with a short python3 script that:
- If it exists: loads the JSON, replaces the "<<PROJECT_SLUG>>" row (appends it if new), keeps fields of that row STEP 1 does not produce (fleetStatus, deploymentNote), and for a NEW row (no existing row for the slug) sets "fleetStatus" from the project path <<PROJECT_PATH>>: contains "/projects/_favourites/" = "favourite", contains "/projects/_archived/" = "archived", else "active", sets "updatedAt" to the current ISO8601 timestamp, and keeps every other row and top-level key (version, reconciledAt, reconciliationNote) unchanged.
- If it does not exist: creates {"version": 1, "updatedAt": "<current ISO8601 timestamp>", "projects": [<this project>]}.

Write the full updated catalog atomically to avoid corruption on partial writes:
1. Write to memory/project-catalog.json.tmp first
2. Validate it parses as JSON (e.g. run: python3 -c "import json; json.load(open('memory/project-catalog.json.tmp'))")
3. Only after validation succeeds, move it into place: mv memory/project-catalog.json.tmp memory/project-catalog.json

Then generate memory/project-catalog.md from the updated JSON, also by script, using the same atomic pattern (write to memory/project-catalog.md.tmp, then mv into place). Format as a compact Markdown table (all projects, sorted alphabetically by slug):

## Project Catalog (<YYYY-MM-DD>)

| Slug | Domain | Key Features | Tech Patterns | AI | Deployed |
|---|---|---|---|---|---|
| <slug> | <domain> | <comma-separated features> | <comma-separated tech> | <ai> | yes/no |

<!-- STEP 3 is injected here via <<TASK_INSTRUCTIONS>> - either "SPAWN FOLLOW-UP TASKS" (new project) or "NO TASK SPAWNING" (existing project update) -->
<<TASK_INSTRUCTIONS>>

STEP 4 - LOG TO PROGRESS
Append a single concise line to memory/progress.txt:
scanner: <<PROJECT_SLUG>> fingerprint <<ACTION>> — <brief summary>
