"""Tests for bin/overmind-scan (run: python3 -m unittest discover tests).

Everything runs in temporary directories: the module's paths (cache, state,
Claude and Codex logs) are pointed there, so your real files are never read
or written.
"""

import importlib.machinery
import importlib.util
import json
import os
import subprocess
import tempfile
import time
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
SCAN = os.path.join(HERE, "..", "bin", "overmind-scan")


def load_scanner():
    loader = importlib.machinery.SourceFileLoader("overmind_scan", SCAN)
    spec = importlib.util.spec_from_loader("overmind_scan", loader)
    mod = importlib.util.module_from_spec(spec)
    loader.exec_module(mod)
    return mod


scan = load_scanner()


class TempHome(unittest.TestCase):
    """Point every path the scanner uses into a fresh temp directory."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = self.tmp.name
        self.saved = {k: getattr(scan, k) for k in (
            "CACHE_FILE", "USAGE_CACHE_FILE", "STATE_FILE", "CLAUDE_PROJECTS",
            "CODEX_SESSIONS", "CLAUDE_CONFIG", "OPENCODE_CONFIG", "OPENCODE_DATA")}
        scan.CACHE_FILE = self.path("cache", "scan.json")
        scan.USAGE_CACHE_FILE = self.path("cache", "usage.json")
        scan.STATE_FILE = self.path("config", "state.json")
        scan.CLAUDE_PROJECTS = self.path("claude", "projects")
        scan.CODEX_SESSIONS = self.path("codex", "sessions")
        scan.CLAUDE_CONFIG = self.path("claude.json")
        scan.OPENCODE_CONFIG = self.path("opencode-config")
        scan.OPENCODE_DATA = self.path("opencode-data")

    def tearDown(self):
        for k, v in self.saved.items():
            setattr(scan, k, v)
        self.tmp.cleanup()

    def path(self, *parts):
        return os.path.join(self.dir, *parts)

    def write(self, path, text, mode="w"):
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, mode) as fh:
            fh.write(text)
        return path


# ---------------------------------------------------------------------------

class IncrementalParsing(TempHome):

    def collect(self, cache, path):
        init = lambda: {"lines": []}
        step = lambda st, line: st["lines"].append(line)
        return scan.parse_incremental(cache, path, "test", init, step)

    def test_only_new_complete_lines_are_parsed(self):
        f = self.write(self.path("log"), "a\nb\npart")
        cache = scan.load_cache()
        st, rest = self.collect(cache, f)
        self.assertEqual(st["lines"], ["a", "b"])
        self.assertEqual(rest, b"part")
        self.write(f, "ial\nc\n", mode="a")
        st, rest = self.collect(cache, f)
        self.assertEqual(st["lines"], ["a", "b", "partial", "c"])
        self.assertEqual(rest, b"")

    def test_cache_survives_save_and_load(self):
        f = self.write(self.path("log"), "a\n")
        cache = scan.load_cache()
        self.collect(cache, f)
        scan.save_cache(cache)
        self.write(f, "b\n", mode="a")
        st, _ = self.collect(scan.load_cache(), f)
        self.assertEqual(st["lines"], ["a", "b"])

    def test_rewritten_file_is_parsed_again(self):
        f = self.write(self.path("log"), "old\nlines\n")
        cache = scan.load_cache()
        self.collect(cache, f)
        self.write(f, "new\n")
        st, _ = self.collect(cache, f)
        self.assertEqual(st["lines"], ["new"])

    def test_save_keeps_only_used_entries(self):
        a = self.write(self.path("a"), "x\n")
        b = self.write(self.path("b"), "y\n")
        cache = scan.load_cache()
        self.collect(cache, a)
        self.collect(cache, b)
        scan.save_cache(cache)
        cache = scan.load_cache()
        self.collect(cache, a)
        scan.save_cache(cache)
        self.assertEqual(list(scan.load_cache()["files"]), [a])


class Transcripts(TempHome):

    TRANSCRIPT = """---
agent: "Claude"
started: "2026-12-16T15:52:23+01:00"
---

# Agent Shell Transcript

## User (2026-12-16 15:52:23)

First question
on two lines

## Agent (2026-12-16 15:52:30)

Sure.

### Tool Call [completed]: cat other.md

````
```console
## User (quoted inside tool output)

must be ignored
```
````

## User (2026-12-16 16:00:00)

Second question
"""

    def test_prompts_agent_and_fenced_output(self):
        repo = self.path("repo")
        self.write(os.path.join(repo, ".agent-shell", "transcripts", "t.md"),
                   self.TRANSCRIPT)
        t = scan.transcript_status(repo, scan.load_cache())
        self.assertEqual(t["agent"], "Claude")
        self.assertEqual(t["first_prompt"], "First question on two lines")
        self.assertEqual(t["last_prompt"], "Second question")

    def test_no_transcript(self):
        self.assertIsNone(scan.transcript_status(self.path("none"), scan.load_cache()))


class Sessions(TempHome):

    def session(self, repo, lines):
        d = os.path.join(scan.CLAUDE_PROJECTS, scan.mangle(os.path.realpath(repo)))
        self.write(os.path.join(d, "s.jsonl"),
                   "".join(json.dumps(x) + "\n" for x in lines))

    def test_waiting_when_agent_ended_its_turn(self):
        repo = self.path("repo")
        os.makedirs(repo)
        self.session(repo, [
            {"type": "ai-title", "aiTitle": "Fix the parser"},
            {"type": "user", "message": {"role": "user", "content": "go"}},
            {"type": "assistant", "message": {
                "role": "assistant", "stop_reason": "end_turn",
                "content": [{"type": "text", "text": "Done, shall I push?"}]}},
            {"type": "last-prompt", "lastPrompt": "go"},
        ])
        llm = scan.llm_status(repo, scan.load_cache())
        self.assertEqual(llm["title"], "Fix the parser")
        self.assertTrue(llm["waiting"])
        self.assertEqual(llm["waiting_text"], "Done, shall I push?")

    def test_not_waiting_mid_turn(self):
        repo = self.path("repo")
        os.makedirs(repo)
        self.session(repo, [
            {"type": "assistant", "message": {
                "role": "assistant", "stop_reason": "tool_use", "content": []}},
        ])
        self.assertFalse(scan.llm_status(repo, scan.load_cache())["waiting"])


class Conversation(unittest.TestCase):

    def test_newest_source_wins_and_borrows_missing_topic(self):
        llm = {"last_active": 100, "title": "Session title", "last_prompt": "old"}
        transcript = {"last_active": 200, "first_prompt": None,
                      "last_prompt": "new", "agent": "Claude", "path": "/t.md"}
        c = scan.conversation(llm, transcript)
        self.assertEqual(c["time"], 200)
        self.assertEqual(c["last_prompt"], "new")
        self.assertEqual(c["topic"], "Session title")


class Attention(unittest.TestCase):

    def info(self, idle=10, status="active", **git):
        g = {"dirty": 0, "untracked": 0, "ahead": 0, "behind": 0, "stash": 0}
        g.update(git)
        return {"status": status, "git": g, "idle_days": idle,
                "staleness": scan.staleness(idle), "llm": {}}

    def test_forgotten_needs_unsaved_work_and_idle_days(self):
        self.assertIn("forgotten", scan.attention(self.info(idle=8, dirty=1)))
        self.assertIn("forgotten", scan.attention(self.info(idle=8, ahead=2)))
        self.assertIn("forgotten", scan.attention(self.info(idle=8, stash=1)))
        self.assertNotIn("forgotten", scan.attention(self.info(idle=3, dirty=1)))

    def test_untracked_files_alone_are_not_forgotten(self):
        tags = scan.attention(self.info(idle=40, untracked=5))
        self.assertIn("uncommitted", tags)
        self.assertNotIn("forgotten", tags)

    def test_done_projects_never_nag(self):
        self.assertEqual(scan.attention(self.info(idle=99, dirty=3, status="done")), [])


class State(TempHome):

    def test_note_survives_done_and_reactivate(self):
        repo = self.path("repo")
        scan.set_resume(repo, "next: fix the validation")
        scan.set_status(repo, "done", "shipped")
        entry = scan.load_state()[os.path.realpath(repo)]
        self.assertEqual(entry["status"], "done")
        self.assertEqual(entry["resume"]["text"], "next: fix the validation")
        scan.set_status(repo, "active", "")
        entry = scan.load_state()[os.path.realpath(repo)]
        self.assertNotIn("status", entry)
        self.assertIn("resume", entry)

    def test_clearing_the_last_field_drops_the_entry(self):
        repo = self.path("repo")
        scan.set_resume(repo, "x")
        scan.set_resume(repo, "  ")
        self.assertEqual(scan.load_state(), {})


class Git(TempHome):

    def run_git(self, repo, *args):
        subprocess.run(["git", "-C", repo, *args], check=True, capture_output=True,
                       env={**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t",
                            "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@t"})

    def test_status_of_a_small_repo(self):
        repo = self.path("repo")
        os.makedirs(repo)
        self.run_git(repo, "init", "-q", "-b", "main")
        self.assertEqual(scan.git_status(repo)["branch"], "?")   # no commit yet
        self.write(os.path.join(repo, "a"), "1\n")
        self.run_git(repo, "add", "a")
        self.run_git(repo, "commit", "-q", "-m", "first")
        self.write(os.path.join(repo, "a"), "2\n")
        self.write(os.path.join(repo, "new"), "x\n")
        g = scan.git_status(repo)
        self.assertEqual(g["branch"], "main")
        self.assertEqual((g["dirty"], g["untracked"]), (1, 1))
        self.assertEqual(g["commit"]["subject"], "first")


class Usage(TempHome):

    def claude_log(self, name, lines):
        return self.write(os.path.join(scan.CLAUDE_PROJECTS, "-p", name),
                          "".join(json.dumps(x) + "\n" for x in lines))

    def assistant(self, mid, ts, out, model="claude-test"):
        return {"type": "assistant", "timestamp": ts, "cwd": "/work/proj",
                "message": {"id": mid, "model": model, "usage": {
                    "input_tokens": 10, "output_tokens": out,
                    "cache_creation_input_tokens": 100,
                    "cache_creation": {"ephemeral_1h_input_tokens": 100},
                    "cache_read_input_tokens": 1000}}}

    def test_claude_message_counted_once_with_final_usage(self):
        now = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(time.time() - 60))
        # One message written as three content-block lines (usage repeated,
        # output growing), then a second message.
        self.claude_log("s.jsonl", [
            self.assistant("m1", now, 5), self.assistant("m1", now, 7),
            {"type": "user", "timestamp": now, "message": {"role": "user"}},
            self.assistant("m1", now, 7), self.assistant("m2", now, 3)])
        self.write(scan.CLAUDE_CONFIG, json.dumps({"additionalModelCostsCache": {
            "claude-test": {"inputTokens": 1, "outputTokens": 10,
                            "promptCacheWriteTokens": 2, "promptCacheWrite1hTokens": 4,
                            "promptCacheReadTokens": 0.1}}}))
        doc = scan.usage(limits=False)
        claude = next(a for a in doc["agents"] if a["id"] == "claude")
        w = claude["windows"]["5h"]
        # 2 messages x (10 input + 100 cache write) + outputs 7 + 3
        self.assertEqual(w["tokens"], 2 * 110 + 10)
        self.assertEqual(w["cache_read"], 2000)
        expected = (20 * 1 + 200 * 4 + 2000 * 0.1 + 10 * 10) / 1e6
        self.assertAlmostEqual(w["cost"], expected)
        self.assertEqual(claude["projects"][0]["name"], "proj")

    def test_old_usage_is_outside_short_windows(self):
        old = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(time.time() - 3 * 86400))
        self.claude_log("s.jsonl", [self.assistant("m1", old, 5)])
        claude = scan.usage(limits=False)["agents"][0]
        self.assertEqual(claude["windows"]["5h"]["tokens"], 0)
        self.assertEqual(claude["windows"]["7d"]["tokens"], 115)

    def test_codex_counts_deltas_and_resets_limits(self):
        now = time.time()
        ts = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(now - 60))

        def count(total, resets):
            return {"timestamp": ts, "type": "event_msg", "payload": {
                "type": "token_count",
                "info": {"total_token_usage": {"input_tokens": total, "cached_input_tokens": 0,
                                               "output_tokens": total // 10}},
                "rate_limits": {"plan_type": "plus",
                                "primary": {"used_percent": 40.0, "window_minutes": 300,
                                            "resets_at": resets},
                                "secondary": {"used_percent": 5.0, "window_minutes": 10080,
                                              "resets_at": int(now + 86400)}}}}
        lines = [{"timestamp": ts, "type": "session_meta", "payload": {"cwd": "/work/x"}},
                 count(1000, int(now - 10)),
                 count(1000, int(now - 10)),      # repeated event: no new tokens
                 count(3000, int(now - 10))]
        self.write(os.path.join(scan.CODEX_SESSIONS, "2026", "r.jsonl"),
                   "".join(json.dumps(x) + "\n" for x in lines))
        codex = next(a for a in scan.usage(limits=False)["agents"] if a["id"] == "codex")
        self.assertEqual(codex["windows"]["5h"]["tokens"], 3000 + 300)
        wins = {w["label"]: w for w in codex["limits"]["windows"]}
        self.assertEqual(wins["5h"]["percent"], 0)          # reset since logged
        self.assertEqual(wins["week"]["percent"], 5.0)
        self.assertEqual(codex["limits"]["subscription"], "plus")

    def test_configured_but_unused_agent_is_listed(self):
        os.makedirs(scan.OPENCODE_CONFIG)
        agents = {a["id"]: a for a in scan.usage(limits=False)["agents"]}
        self.assertEqual(agents["opencode"]["note"], "configured, never used")


class Roots(TempHome):
    def setUp(self):
        super().setUp()
        self.saved_roots = (scan.CONFIG_FILE, scan.DEFAULT_ROOTS)
        scan.CONFIG_FILE = self.path("config", "roots.txt")
        self.dev = self.path("dev")
        self.work = self.path("work")
        os.makedirs(self.dev)
        os.makedirs(self.work)
        scan.DEFAULT_ROOTS = [self.dev]

    def tearDown(self):
        scan.CONFIG_FILE, scan.DEFAULT_ROOTS = self.saved_roots
        super().tearDown()

    def roots(self):
        return [r["path"] for r in scan.list_roots()["roots"]]

    def test_default_until_configured(self):
        doc = scan.list_roots()
        self.assertTrue(doc["default"])
        self.assertEqual(self.roots(), [self.dev])

    def test_first_add_keeps_the_default(self):
        msg = scan.add_root(self.work + "/")
        self.assertIn("watching", msg)
        self.assertFalse(scan.list_roots()["default"])
        self.assertEqual(self.roots(), [self.dev, self.work])
        self.assertEqual(scan.load_roots([]), [self.dev, self.work])

    def test_first_add_skips_missing_default(self):
        os.rmdir(self.dev)
        scan.add_root(self.work)
        self.assertEqual(self.roots(), [self.work])

    def test_add_twice_and_not_a_directory(self):
        scan.add_root(self.work)
        self.assertIn("already", scan.add_root(self.work))
        self.assertEqual(self.roots(), [self.dev, self.work])
        with self.assertRaises(SystemExit):
            scan.add_root(self.path("nope"))

    def test_remove_keeps_comments_and_falls_back(self):
        self.write(scan.CONFIG_FILE, "# mine\n%s\n%s\n" % (self.work, self.dev))
        scan.remove_root(self.work)
        with open(scan.CONFIG_FILE) as fh:
            self.assertEqual(fh.read(), "# mine\n%s\n" % self.dev)
        msg = scan.remove_root(self.dev + "/")
        self.assertIn("default", msg)
        self.assertTrue(scan.list_roots()["default"])
        with self.assertRaises(SystemExit):
            scan.remove_root(self.work)

    def test_home_written_as_tilde(self):
        home = os.path.expanduser("~")
        self.assertEqual(scan._abbrev(os.path.join(home, "work")), "~/work")
        self.assertEqual(scan._abbrev("/srv/x"), "/srv/x")


if __name__ == "__main__":
    unittest.main()
