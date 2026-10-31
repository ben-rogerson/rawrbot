#!/usr/bin/env python3
"""Detect a worker run touching files Ben already had uncommitted in a target repo.

  repo-guard.py snapshot <out.json> <dir>...   record pre-existing dirty files + content hashes
  repo-guard.py check <out.json>               print "<repo>: <file>" for each one changed since

Never reverts anything - detection only. Non-git dirs are skipped.
"""
import hashlib, json, os, subprocess, sys


def dirty_files(repo):
    out = subprocess.run(["git", "-C", repo, "status", "--porcelain", "-z", "--untracked-files=all"],
                         capture_output=True, check=True).stdout.decode()
    files = []
    for entry in out.split("\0"):
        if len(entry) > 3:
            files.append(entry[3:])
    return files


def digest(path):
    try:
        with open(path, "rb") as f:
            return hashlib.sha256(f.read()).hexdigest()
    except FileNotFoundError:
        return "MISSING"
    except IsADirectoryError:
        return "DIR"


def snapshot(out, dirs):
    snap = {}
    for d in dirs:
        try:
            snap[d] = {f: digest(os.path.join(d, f)) for f in dirty_files(d)}
        except (subprocess.CalledProcessError, FileNotFoundError):
            continue  # not a git repo
    with open(out, "w") as f:
        json.dump(snap, f)
    return snap


def check(out):
    with open(out) as f:
        snap = json.load(f)
    return [f"{repo}: {name}" for repo, files in snap.items()
            for name, h in files.items() if digest(os.path.join(repo, name)) != h]


if __name__ == "__main__":
    mode = sys.argv[1] if len(sys.argv) > 1 else ""
    if mode == "snapshot":
        s = snapshot(sys.argv[2], sys.argv[3:])
        print(f"repo-guard: {sum(len(v) for v in s.values())} pre-existing dirty files across {len(s)} repo(s)")
    elif mode == "check":
        for line in check(sys.argv[2]):
            print(line)
    else:
        sys.exit(__doc__)
