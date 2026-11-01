#!/usr/bin/env python3
"""Write a one-table index of Ben's repos so Claude can answer cross-project questions.

  python3 repo-index.py [out.md]    default out: ~/Projects/REPOS.md

Scans ~/Projects/* and ~/Projects/work/projects/{*,_favourites/*}; skips _archived,
worktree dirs and non-directories. Read-only apart from writing the index.
"""
import json, os, re, subprocess, sys, time

HOME = os.path.expanduser("~")
ROOTS = [f"{HOME}/Projects", f"{HOME}/Projects/work/projects", f"{HOME}/Projects/work/projects/_favourites"]
SKIP = {"node_modules", "worktrees", "projects", "_archived"}  # work/projects is indexed per project

# package name -> label; first match per group wins, order is display order
DEP_LABELS = [
    ("astro", "Astro"), ("next", "Next.js"), ("vite", "Vite"), ("react", "React"),
    ("@react-three/fiber", "R3F"), ("three", "three.js"), ("@tanstack/react-router", "TanStack Router"),
    ("hono", "Hono"), ("wrangler", "Wrangler"), ("drizzle-orm", "Drizzle"), ("ai", "AI SDK"),
    ("@ai-sdk/google", "Gemini"), ("@anthropic-ai/sdk", "Anthropic"), ("@mastra/core", "Mastra"),
    ("tailwindcss", "Tailwind"), ("playwright", "Playwright"), ("@playwright/test", "Playwright"),
    ("vitest", "Vitest"), ("electron", "Electron"), ("ink", "Ink"),
]
CF_BINDINGS = ["d1_databases", "kv_namespaces", "r2_buckets", "durable_objects", "vectorize", "queues", "ai", "browser"]


def git(repo, *args):
    r = subprocess.run(["git", "-C", repo, *args], capture_output=True, text=True)
    return r.stdout.strip() if r.returncode == 0 else ""


def package_jsons(d):
    """Root package.json plus one level of workspace packages (apps/*, packages/*)."""
    found = []
    for sub in ["", "apps", "packages"]:
        base = os.path.join(d, sub)
        cands = [base] if not sub else [os.path.join(base, x) for x in sorted(os.listdir(base))] if os.path.isdir(base) else []
        for c in cands:
            p = os.path.join(c, "package.json")
            if os.path.isfile(p):
                found.append(p)
    return found


def stack(d):
    deps = set()
    for p in package_jsons(d):
        try:
            j = json.load(open(p))
            for k in ("dependencies", "devDependencies"):
                deps |= set((j.get(k) or {}).keys())
        except (OSError, ValueError):
            pass
    labels = []
    for pkg, label in DEP_LABELS:
        if pkg in deps and label not in labels:
            labels.append(label)
    for f, label in [("Cargo.toml", "Rust"), ("pyproject.toml", "Python"), ("requirements.txt", "Python"), ("go.mod", "Go")]:
        if os.path.isfile(os.path.join(d, f)) and label not in labels:
            labels.append(label)
    return labels


def cloudflare(d):
    """Binding types from any wrangler.jsonc/json/toml within two levels."""
    hits = set()
    for root, dirs, files in os.walk(d):
        dirs[:] = [x for x in dirs if x not in SKIP and not x.startswith(".")]
        if root.count(os.sep) - d.count(os.sep) >= 2:
            dirs[:] = []
        for f in files:
            if f.startswith("wrangler.") and f.split(".")[-1] in ("jsonc", "json", "toml"):
                text = open(os.path.join(root, f), errors="ignore").read()
                hits.add("Workers")
                # binding key as JSON key ("d1_databases":) or TOML table/key ([[d1_databases]], ai =)
                for b in CF_BINDINGS:
                    if re.search(rf'"{b}"\s*:|^\s*\[\[?{b}\]|^\s*{b}\s*=', text, re.M):
                        hits.add({"durable_objects": "DO", "d1_databases": "D1", "kv_namespaces": "KV", "r2_buckets": "R2"}.get(b, b.upper()))
    return sorted(hits, key=lambda x: (x != "Workers", x))


def scan(d):
    name = os.path.relpath(d, f"{HOME}/Projects")
    last = git(d, "log", "-1", "--format=%cs")
    dirty = git(d, "status", "--porcelain")
    return {
        "name": name,
        "stack": ", ".join(stack(d) + cloudflare(d)) or "-",
        "last": last or ("no git" if not os.path.isdir(os.path.join(d, ".git")) else "-"),
        "dirty": str(len(dirty.splitlines())) if dirty else "0" if last else "-",
        "claude": "yes" if os.path.isfile(os.path.join(d, "CLAUDE.md")) else "",
        "remote": git(d, "remote", "get-url", "origin").replace("https://github.com/", "").replace("git@github.com:", "").removesuffix(".git") or "",
    }


def dirs():
    for root in ROOTS:
        if not os.path.isdir(root):
            continue
        for x in sorted(os.listdir(root), key=str.lower):
            p = os.path.join(root, x)
            if os.path.isdir(p) and not x.startswith((".", "_")) and "worktree" not in x and x not in SKIP:
                if p not in ROOTS:
                    yield p


def main():
    out = sys.argv[1] if len(sys.argv) > 1 else f"{HOME}/Projects/REPOS.md"
    targets = list(dirs())
    rows = []
    for i, d in enumerate(targets, 1):
        print(f"repo-index: [{i}/{len(targets)}] {os.path.relpath(d, HOME + '/Projects')}", file=sys.stderr, flush=True)
        rows.append(scan(d))
    rows.sort(key=lambda r: r["last"] if r["last"][:1].isdigit() else "0", reverse=True)
    lines = [f"# Repo index\n\nGenerated {time.strftime('%Y-%m-%d %H:%M')} by ~/Projects/work/scripts/repo-index.py - "
             f"{len(rows)} repos, newest commit first. Regenerate rather than trusting stale rows.\n",
             "| Repo | Stack | Last commit | Dirty files | CLAUDE.md | GitHub |", "|---|---|---|---|---|---|"]
    lines += [f"| {r['name']} | {r['stack']} | {r['last']} | {r['dirty']} | {r['claude']} | {r['remote']} |" for r in rows]
    open(out, "w").write("\n".join(lines) + "\n")
    print(f"repo-index: wrote {len(rows)} repos to {out}", file=sys.stderr)


if __name__ == "__main__":
    main()
