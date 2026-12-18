# Overmind

A supervisor for all your ongoing projects. One view of every git repository
you care about — what's dirty, what's unpushed, what's been idle for months,
and which ones have recent **LLM task** activity — so nothing silently stales
and you always know where to point your attention next.

Built Emacs-first (where you already launch LLM tasks via `agent-shell`),
backed by a dependency-free JSON scanner that a web dashboard can reuse.

## Components

| File | Role |
|------|------|
| `bin/overmind-scan` | Scans monitored roots, emits project status as JSON (or a text table). Pure Python 3, no dependencies. |
| `bin/overmind-pull` | Safely fetches and updates the default branch of every repo with a remote. |
| `bin/overmind-web` | Serves (or exports) a mobile-friendly HTML dashboard from the same scan data. |
| `bin/overmind-claude-limits` | Asks Claude Code for your plan limits (5-hour, weekly), as JSON. Node, uses the Claude Agent SDK. |
| `overmind.el` | Emacs `tabulated-list` dashboard that renders the scan and lets you act on any project. |

## Monitored roots

Configure the directories to watch in `~/.config/overmind/roots.txt` — one
path per line, `#` for comments:

```
~/dev
~/work/clients
~/some path/with spaces
```

Paths may contain spaces — write them literally, no quoting.

With no config file, Overmind falls back to scanning `~/dev`. You can also add
roots ad-hoc with `--root` (CLI) or `overmind-extra-roots` (Emacs).

Rather than editing the file, from the dashboard press `+` to watch a folder
(`M-x overmind-add-root`) and `-` to stop watching one, or from a shell:

```sh
bin/overmind-scan --add-root ~/work     # start watching a folder
bin/overmind-scan --remove-root ~/work  # stop watching it
bin/overmind-scan --list-roots --text   # what is watched
```

Adding the first folder keeps `~/dev` watched if it exists, since it was
the default until then. Repositories are found up to 2 levels deep
(`~/work/repo`, `~/work/client/repo`); change it with `overmind-depth` or
`--depth`.

Repositories are found up to `--depth` levels deep (default 2); the scanner
never descends *into* a repo looking for more.

## What it tracks

For each repo:

- **Git health** — branch, uncommitted + untracked counts, ahead/behind
  upstream, stash count, last commit (hash, author, subject, time). A repo
  with no git remote shows `local` in the `↑↓` column (a "no remote" badge
  on the web): it exists only on this machine.
- **Idle time** — days since the most recent of {last commit, last LLM
  activity}, bucketed fresh (<7d) / warm (<30d) / stale (≥30d).
- **LLM tasks** — resolved from Claude Code's session store
  (`~/.claude/projects/<mangled-realpath>/*.jsonl`): session count, last
  activity time, the AI-generated session title, and the last prompt.
  Symlinked repos resolve correctly (sessions are keyed by *real* path).
- **Latest agent-shell transcript** (any agent): the newest
  `.agent-shell/transcripts/*.md` in the repo, giving the agent name, the
  first prompt (the conversation's topic), your last prompt, and its time.
- **Agent waiting for a reply**: whether the newest session's last turn is an
  assistant message that ended its turn (the ball is in your court). The
  agent's final message is captured so you can see what it's waiting on. Shown
  as `⏳ resume` in the Agent column when no shell is open.

In Emacs, the **Agent** column shows the *live* agent-shell state of each
project and updates by itself: `⚠ perm` (blocked on a permission prompt),
`● you` (agent finished, your move), `◌ busy`, `+N` more shells. Projects
waiting on you float to the top. The **Context** column shows when you last
exchanged with an agent there and what the conversation is about, so you can
pick up where you left off.
- **Attention tags** — `reply`, `uncommitted`, `unpushed`, `stash`, `stale`.

Scanning is fast (~0.2s for ~50 repos): repos are probed in parallel, and
session files and transcripts (append-only, often tens of MB) are parsed
incrementally, with the offset and parser state per file kept in
`~/.cache/overmind/scan-cache.json`. Deleting that file is always safe. In
Emacs the scan runs in the background, so the dashboard opens instantly.

Default ordering is built for context switching: active projects by most
recent agent conversation (the newest of the transcript and the Claude
session), then projects without any conversation, those with unfinished work
first. Completed/archived projects sink. In Emacs, projects where a live agent
is waiting on you come before everything else, and live shell activity counts
as recency.

### Forgotten work

A project whose tracked files are modified, or that has unpushed commits or
stashes, and that nobody touched for 7 days or more is tagged `forgotten`:
work left lying around, easy to lose or to forget the point of. Untracked
files alone don't count (they are often build leftovers). The dashboard
shows it as `⚑` in Status, counts it in the mode line (`⚑11`), and `F`
filters to those projects; the web view shows a badge. For each one: finish
it (`p commit and push`), or archive the project (`x`) if it's abandoned.

## Updating all repos safely

`bin/overmind-pull` brings every repo with a remote up to date — without ever
risking local work:

- a dirty working tree is **never** stashed, reset, or discarded;
- the default branch (main/master) is **fast-forwarded** when it isn't checked
  out (the working tree is never touched in that case);
- when the default branch **is** checked out and clean, it is **rebased** onto
  the remote; untracked files don't block this;
- a rebase that hits conflicts is **aborted**, leaving the repo exactly as
  found;
- local divergence (non-fast-forward) is **reported, not forced**;
- branches other than the default are left alone.

```sh
bin/overmind-pull             # update all active repos with a remote
bin/overmind-pull --dry-run   # fetch + report the plan, change nothing local
bin/overmind-pull --all       # include completed/archived projects
bin/overmind-pull ~/dev/foo   # only the given repo(s)
```

Repo discovery is delegated to `overmind-scan`, so it uses the same project
list; completed/archived projects are skipped unless `--all`. In Emacs, press
`P` (or `C-u P` for a dry run) — it runs asynchronously in `*overmind-pull*`
and refreshes the dashboard when done.

## Web dashboard (phone-friendly)

`bin/overmind-web` renders the same scan data as a responsive HTML page —
cards colour-coded by staleness, with filter chips for Active / Needs
attention / ⏳ Waiting / All, and the agent's pending message inline.

```sh
bin/overmind-web serve                 # live server, auto-refresh every 30s
bin/overmind-web serve --token SECRET  # require ?token=SECRET
bin/overmind-web export --out site.html  # static file, data baked in
```

`serve` listens on all interfaces and prints a `phone :` URL (your LAN IP) to
open on a handset; it re-scans on each load. `export` writes a self-contained
file you can sync or host anywhere (no server, data frozen at export time).

**Security:** the page reveals project names, paths, and LLM prompts/last
messages. Only `serve` on a trusted network, and/or pass `--token` (or set
`OVERMIND_TOKEN`). In Emacs, `W` starts the server (`C-u W` exports a file);
`M-x overmind-web-stop` stops it.

## Completing / archiving projects

A project that's finished isn't stale — it's done. Mark it so it stops
nagging: it's cleared from attention, sunk to the bottom, and hidden by
default (a toggle reveals it).

Status lives in `~/.config/overmind/state.json`, keyed by the repo's real
path, with three values: `active` (default), `done`, `archived`. `done` and
`archived` behave the same (both silence a project); the difference is
intent — finished vs set-aside.

From the CLI:

```sh
bin/overmind-scan --mark ~/dev/myproject --status done --note "shipped"
bin/overmind-scan --mark ~/dev/myproject --status active   # reactivate (clears it)
bin/overmind-scan --text --all                            # include done/archived
```

Your "where I left off" notes live in the same file (`resume`), set with
`bin/overmind-scan --mark PATH --resume "next: fix the validation"` (`""`
clears) or `N` in Emacs. Reactivating a project keeps its note.

From Emacs, on the project's line: `c` complete · `x` archive · `u`
reactivate · `A` show/hide completed+archived. Marking prompts for an
optional note shown in the Status column.

## Agent usage

How much of each agent you are using, so a context switch can also take
budget into account. `bin/overmind-scan --usage` (add `--text` for a
readable report) gathers, per agent:

- **Plan limits**: percent used of the 5-hour and weekly windows (and any
  per-model window) with reset times. Claude's are asked live through
  `bin/overmind-claude-limits`, which starts Claude Code via the Claude
  Agent SDK, sends no prompt, saves no session, and returns in about a
  second (`--no-limits` skips it). Codex logs its limits with every
  response, so they are read from its newest session (and shown as 0% once
  a window has reset since).
- **Tokens** over the last 5 hours, today, 7 days and 30 days, from the
  agents' own logs (`~/.claude/projects`, `~/.codex/sessions`), parsed
  incrementally into `~/.cache/overmind/usage-cache.json`. Cache reads are
  counted apart, since they dwarf everything else.
- **API value** for Claude: what those tokens would cost at API prices
  (prices from Claude Code's own cache in `~/.claude.json`). On a
  subscription nothing is billed; it is the most comparable measure of how
  hard each project and model works.
- The busiest projects and models of the last 7 days, and a 14-day trend.

Agents that are configured but never used (opencode here) are listed as such.

In Emacs the dashboard's mode line shows the plan limits of agents used in
the last week (`Claude 5h 28% · wk 25%`, amber from 75%, red from 90%), and
`U` opens the full report (`g` there asks for fresh limits). Limits are
asked at most every `overmind-usage-limits-interval` seconds (120).

## CLI

```sh
bin/overmind-scan --text          # human table
bin/overmind-scan --pretty        # pretty JSON
bin/overmind-scan --root ~/work   # add a root for this run
bin/overmind-scan --usage --text  # agent usage: plan limits, tokens, API value
```

## Emacs

Load it and run the dashboard:

```elisp
(add-to-list 'load-path "~/dev/overmind")
(require 'overmind)
(global-set-key (kbd "C-c o") #'overmind)   ; optional
```

Then `M-x overmind`. Keys in the dashboard:

| Key | Action |
|-----|--------|
| `?` | legend — explains every column, value, and key |
| `n` / `p` | next / previous project |
| `g` | refresh (re-scan) |
| `RET` | **jump to the project's agent-shell** (pick if several; offers a new one if none) |
| `o` | open project in Dired |
| `m` | `magit-status` |
| `t` | open a terminal in the project |
| `l` | **start / resume an LLM task** in this project |
| `v` | **see what the agent waits on and answer it**: a permission request (command, inputs) with `y` allow, `n` reject + interrupt, `!` always allow, `d` review the diff; otherwise where you left off (topic, your last prompt, the agent's last message) with `r` reply; `RET` goes to the shell |
| (move) | the echo area shows what the row's agent waits on, or its last message |
| `f` | toggle a details window that **follows the row at point** (same content as `v`, updates as you move) |
| `y` / `!` | allow / always allow the pending permission of a `⚠` row directly (Context shows what it is) |
| `r` | type a reply and send it to the project's agent without leaving the dashboard (queued if it is busy; offers a new agent if none) |
| `s` | **start a new task**: type a prompt, a new agent starts on it in the background |
| `a` | send a **preset** (commit, commit and push, push, pull, status, wrap up) to the project's agent; `C-u a` sends it to several projects at once |
| `TAB` | jump to the next project where an agent waits on you |
| `T` | open the latest agent-shell transcript |
| `N` | **note where you left off** (empty clears); shown as `✎` in Context while newer than the conversation, and in the row hint, `v` panel and web view |
| `c` | mark **completed** (prompts for a note) |
| `x` | **archive** (prompts for a note) |
| `u` | reactivate (clear completed/archived) |
| `P` | safely pull+rebase all repos (`C-u P` = dry run) |
| `W` | start web server (`C-u W` = export static HTML) |
| `U` | agent usage: plan limits, tokens and API value by project and model |
| `+` / `-` | watch another folder of repositories / stop watching one (edits `roots.txt`, rescans) |
| `S` | toggle attention-only ↔ all active |
| `w` | toggle showing only projects where an agent is waiting on you |
| `F` | toggle showing only **forgotten work** (`⚑`) |
| `A` | toggle showing completed/archived |
| click a column header | sort by it |

### Watching agents from anywhere

`overmind-watch-mode` (turned on when the dashboard first opens; put
`(overmind-watch-mode 1)` in your init to have it from startup) adds to every
mode line how many agents wait on you: `⚠N` blocked on a permission prompt or
question, `●N` finished a turn you have not looked at yet (a shell counts as
seen once it is shown in a window). Click it, or bind `overmind-jump`, to go
to the next one; repeating cycles through them, permission prompts first.
Mouse-3 opens the dashboard.

Each time an agent starts waiting on you while its shell is not on screen, a
desktop notification says so (clicking it opens the shell). Turn that off
with `overmind-watch-notify`.

```elisp
(overmind-watch-mode 1)
(global-set-key (kbd "C-c A j") #'overmind-jump)
```

### Sending work to agents

`s` starts a new agent in the project and gives it the prompt you type; the
shell starts in the background (`RET` on the row goes to it). The agent is
the one agent-shell would start by default, else agent-shell's picker asks.

`a` sends a preset prompt from `overmind-presets` to the project's agent: an
open shell gets it (a busy one after its current turn, via agent-shell's
prompt queue), otherwise a new agent starts on it. Anything typed that is
not a preset name is sent as is. The defaults cover git chores:

| Preset | Asks the agent to |
|--------|-------------------|
| commit | commit the uncommitted changes in logical commits, without pushing |
| commit and push | the same, then push the branch (never force; stop if rejected) |
| push | push the branch (never force; stop if rejected) |
| pull | pull with rebase, stopping on conflicts |
| status | summarize the repo's state and next step, changing nothing |
| wrap up | commit work in progress and say where things stand |

`C-u a` sends one preset to several projects: those shown with uncommitted
or unpushed work are proposed, and you edit the list before confirming. The
agent for new shells is asked once. Agents still ask permission before
running commands, so the pushes show up as `⚠ perm` rows to approve with `y`.

Customize the list with `M-x customize-option RET overmind-presets`, or:

```elisp
(add-to-list 'overmind-presets
             '("changelog" . "Update CHANGELOG.md from the commits since the last tag."))
```

### Starting an LLM task

`l` sets `default-directory` to the project and calls
`overmind-llm-function` (default: `agent-shell` if present, else a terminal so
you can launch your LLM manually). Point it at whatever you use:

```elisp
(setq overmind-llm-function
      (lambda (project) (agent-shell)))   ; default-directory is already set
```

## Development

```sh
make test          # byte-compile (warnings are errors) + Python + ERT tests
make test-python   # bin/overmind-scan: parsers, caches, usage, state, git
make test-elisp    # overmind.el, with agent-shell stubbed out
```

The tests run in temporary directories and never touch your real caches,
state or agent logs. The Emacs tests replace agent-shell's functions with
recording stubs, so they also pin down which agent-shell internals overmind
relies on (its state alist, `agent-shell--send-permission-response`,
`agent-shell--start`): when an agent-shell update breaks one, a test says so.

## License

GPL-3.0-or-later; see [LICENSE](LICENSE).
