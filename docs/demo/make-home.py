#!/usr/bin/env python3
"""Build a throwaway HOME full of placeholder projects for screenshots.

Usage: make-home.py DIR

Creates DIR/dev/<project> git repositories in assorted states (dirty,
unpushed, behind, stashed, no remote, idle for months, done), Claude Code
sessions in DIR/.claude/projects and agent-shell transcripts, all dated
relative to now.  Nothing outside DIR is read or written.
"""

import json
import os
import re
import subprocess
import sys
import time

HOME = os.path.abspath(sys.argv[1])
DEV = os.path.join(HOME, "dev")
REMOTES = os.path.join(HOME, ".remotes")
NOW = time.time()
DAY = 86400
HOUR = 3600

# name, days since last commit, extra git state, conversation, note/status
PROJECTS = [
    dict(name="pixel-forge", msg="Keep the last 50 canvas states", commit=0.1, branch="undo-history", dirty=3, untracked=1,
         talk=dict(ago=0.02, agent="Claude", topic="Add an undo history to the canvas",
                   last="Now make redo work with the keyboard too")),
    dict(name="weather-station", msg="Apply the sensor calibration offsets", commit=1, ahead=2,
         talk=dict(ago=0.05, agent="Claude", topic="Read the BME280 sensor over I2C",
                   last="Push the calibration fix",
                   waiting="I committed the calibration fix in two commits. Shall I push them?")),
    dict(name="trail-maps", msg="Draw the elevation profile under the map", commit=0.3, branch="tile-cache", dirty=1,
         talk=dict(ago=0.08, agent="Claude", topic="Render elevation profiles for GPX tracks",
                   last="Cache the tiles on disk")),
    dict(name="recipe-box", msg="Parse mixed fractions in quantities", commit=2, behind=3,
         talk=dict(ago=0.4, agent="Claude", topic="Scale ingredient quantities by servings",
                   last="Handle fractions like 1/3 cup")),
    dict(name="invoice-kit", msg="Add per-line VAT rates", commit=3, untracked=2,
         talk=dict(ago=1.2, agent="Claude", topic="Generate PDF invoices from a YAML file",
                   last="Add the VAT summary table",
                   waiting="The VAT table is in place. Do you want totals rounded per line or per invoice?")),
    dict(name="chess-lab", msg="Precompute knight and king attacks", commit=5, local=True,
         talk=dict(ago=2, agent="Claude", topic="Speed up move generation with bitboards",
                   last="Run the perft suite again")),
    dict(name="home-lights", msg="Turn the porch light off at midnight", commit=12, dirty=4, stash=1,
         talk=dict(ago=12, agent="Claude", topic="Schedule the hallway lights at sunset",
                   last="Try the new Zigbee bridge")),
    dict(name="budget-sheet", msg="Match payees case-insensitively", commit=20, ahead=1, dirty=2,
         resume=(19, "next: import the March bank export"),
         talk=dict(ago=21, agent="Claude", topic="Categorise transactions by payee",
                   last="Add a rule for the supermarket")),
    dict(name="dotfiles", msg="Bind C-c o to the Overmind dashboard", commit=4),
    dict(name="garden-planner", msg="Show frost dates per region", commit=45,
         talk=dict(ago=44, agent="Claude", topic="Companion planting suggestions",
                   last="Export the plan as SVG")),
    dict(name="photo-sorter", msg="Group photos by EXIF date", commit=120, local=True),
    dict(name="old-blog", msg="Redirect every page to the new site", commit=200, status=("done", "moved to the new site")),
]


def git(repo, *args, when=None, check=True):
    env = dict(os.environ, HOME=HOME, GIT_CONFIG_GLOBAL=os.path.join(HOME, ".gitconfig"),
               GIT_CONFIG_NOSYSTEM="1")
    if when is not None:
        stamp = f"@{int(when)} +0000"
        env.update(GIT_AUTHOR_DATE=stamp, GIT_COMMITTER_DATE=stamp)
    return subprocess.run(["git", "-C", repo, *args], env=env, check=check,
                          capture_output=True, text=True)


def write(path, text):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as fh:
        fh.write(text)


def touch(path, when):
    os.utime(path, (when, when))


def commit(repo, msg, when, fname=None):
    fname = fname or f"notes-{int(when * 1000) % 100000}.md"
    write(os.path.join(repo, fname), msg + "\n")
    git(repo, "add", "-A")
    git(repo, "commit", "-q", "-m", msg, when=when)


def mangle(path):
    return re.sub(r"[^A-Za-z0-9]", "-", path)


def claude_session(repo, talk):
    d = os.path.join(HOME, ".claude", "projects", mangle(os.path.realpath(repo)))
    lines = [
        {"type": "ai-title", "aiTitle": talk["topic"]},
        {"type": "user", "message": {"role": "user", "content": talk["last"]}},
    ]
    if talk.get("waiting"):
        lines.append({"type": "assistant", "message": {
            "role": "assistant", "stop_reason": "end_turn",
            "content": [{"type": "text", "text": talk["waiting"]}]}})
    else:
        lines.append({"type": "assistant", "message": {
            "role": "assistant", "stop_reason": "tool_use", "content": []}})
    lines.append({"type": "last-prompt", "lastPrompt": talk["last"]})
    f = os.path.join(d, "session.jsonl")
    write(f, "".join(json.dumps(x) + "\n" for x in lines))
    touch(f, NOW - talk["ago"] * DAY)


def transcript(repo, talk):
    when = NOW - talk["ago"] * DAY
    stamp = lambda t: time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(t))
    text = f"""---
agent: "{talk['agent']}"
started: "{time.strftime('%Y-%m-%dT%H:%M:%S', time.localtime(when - HOUR))}"
---

# Agent Shell Transcript

## User ({stamp(when - HOUR)})

{talk['topic']}

## Agent ({stamp(when - HOUR + 30)})

On it.

## User ({stamp(when)})

{talk['last']}

## Agent ({stamp(when + 20)})

{talk.get('waiting') or 'Working on it.'}
"""
    f = os.path.join(repo, ".agent-shell", "transcripts", "transcript.md")
    write(f, text)
    touch(f, when)


def build(p):
    repo = os.path.join(DEV, p["name"])
    os.makedirs(repo)
    git(repo, "init", "-q", "-b", "main")
    last = NOW - p["commit"] * DAY
    write(os.path.join(repo, ".gitignore"), ".agent-shell/\n")
    dirty = p.get("dirty", 0)
    for i in range(1, dirty):
        write(os.path.join(repo, f"notes-{i}.md"), "notes\n")
    commit(repo, "Initial commit", last - 30 * DAY, "README.md")
    ahead = p.get("ahead", 0)
    commit(repo, "First working version" if ahead else p["msg"],
           last - 10 * DAY if ahead else last)

    if not p.get("local"):
        bare = os.path.join(REMOTES, p["name"] + ".git")
        subprocess.run(["git", "init", "-q", "--bare", "-b", "main", bare], check=True)
        git(repo, "remote", "add", "origin", bare)
        git(repo, "push", "-q", "-u", "origin", "main")
        if p.get("behind"):
            other = os.path.join(REMOTES, p["name"] + "-clone")
            subprocess.run(["git", "clone", "-q", bare, other], check=True)
            for i in range(p["behind"]):
                commit(other, f"Upstream change {i + 1}", last - HOUR * (i + 2))
            git(other, "push", "-q")
            git(repo, "fetch", "-q")

    for i in range(ahead):
        commit(repo, p["msg"] if i == ahead - 1 else f"Work in progress {i + 1}",
               last - HOUR * (ahead - 1 - i))

    if p.get("branch"):
        git(repo, "checkout", "-q", "-b", p["branch"])
    if p.get("stash"):
        write(os.path.join(repo, "README.md"), "stashed edit\n")
        git(repo, "stash", "-q")
    for i in range(dirty):
        with open(os.path.join(repo, f"notes-{i}.md" if i else "README.md"), "a") as fh:
            fh.write("edited\n")
    for i in range(p.get("untracked", 0)):
        write(os.path.join(repo, f"draft-{i}.txt"), "draft\n")

    if p.get("talk"):
        claude_session(repo, p["talk"])
        transcript(repo, p["talk"])


def main():
    os.makedirs(HOME, exist_ok=True)
    write(os.path.join(HOME, ".gitconfig"),
          "[user]\n\tname = Demo\n\temail = demo@example.invalid\n"
          "[init]\n\tdefaultBranch = main\n[advice]\n\tdetachedHead = false\n")
    write(os.path.join(HOME, ".config", "overmind", "roots.txt"), "~/dev\n")
    state = {}
    for p in PROJECTS:
        build(p)
        real = os.path.realpath(os.path.join(DEV, p["name"]))
        if p.get("status"):
            state[real] = {"status": p["status"][0], "note": p["status"][1],
                           "since": int(NOW - 60 * DAY)}
        if p.get("resume"):
            ago, text = p["resume"]
            state.setdefault(real, {})["resume"] = {"text": text,
                                                    "time": int(NOW - ago * DAY + HOUR)}
    write(os.path.join(HOME, ".config", "overmind", "state.json"), json.dumps(state, indent=1))


if __name__ == "__main__":
    main()
