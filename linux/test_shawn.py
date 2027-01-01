#!/usr/bin/env python3
"""Checks for linux/shawn. Run from anywhere: python3 linux/test_shawn.py"""

from __future__ import annotations

import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from importlib.machinery import SourceFileLoader
from importlib.util import module_from_spec, spec_from_loader
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "linux" / "shawn"

loader = SourceFileLoader("shawn_linux", str(SCRIPT))
spec = spec_from_loader("shawn_linux", loader)
assert spec is not None
shawn = module_from_spec(spec)
loader.exec_module(shawn)

SAMPLE = """
{"cwd":"/current/working/directory","session_id":"abc123...","session_name":"my-session","prompt_id":"550e8400-e29b-41d4-a716-446655440000",
 "transcript_path":"/path/to/transcript.jsonl","model":{"id":"claude-opus-5-5","display_name":"Opus"},
 "workspace":{"current_dir":"/current/working/directory","project_dir":"/original/project/directory","added_dirs":[],"git_worktree":"feature-xyz",
   "repo":{"host":"github.com","owner":"anthropics","name":"claude-code"}},
 "version":"2.1.90","output_style":{"name":"default"},
 "cost":{"total_cost_usd":0.01234,"total_duration_ms":45000,"total_api_duration_ms":2300,"total_lines_added":156,"total_lines_removed":23},
 "context_window":{"total_input_tokens":15500,"total_output_tokens":1200,"context_window_size":200000,"used_percentage":8,"remaining_percentage":92,
   "current_usage":{"input_tokens":8500,"output_tokens":1200,"cache_creation_input_tokens":5000,"cache_read_input_tokens":2000}},
 "exceeds_200k_tokens":false,"effort":{"level":"high"},"thinking":{"enabled":true},
 "rate_limits":{"five_hour":{"used_percentage":23.5,"resets_at":1738425600}},"vim":{"mode":"NORMAL"},"agent":{"name":"security-reviewer"}}
"""

QUIPS = ["lumping along", "what the lump", "so lumpy rn"]
HOME = "/Users/lsp"
OFF = shawn.Style(enabled=False)


def render(payload: str, columns: int, root: str | None = None, git=None, directory: str | None = None) -> str:
    info = shawn.parse_status_input(payload)
    folder = directory or info["current"] or f"{HOME}/Desktop"
    return shawn.render_status(info, folder, root, git, columns, QUIPS, OFF, HOME)


class YAMLTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        text = (ROOT / "installer" / "config" / "cli.yaml").read_text(encoding="utf-8")
        cls.doc = shawn.parse_yaml(text)
        cls.commands, cls.quips = shawn.load_commands(ROOT / "installer" / "config")

    def test_real_cli_parses(self):
        names = [
            "claude", "codex", "grok", "ports", "killport", "ip", "keys", "clean",
            "brewfile", "serve", "path", "whatsup", "today", "awake",
        ]
        self.assertEqual(list(self.doc["commands"]), names)
        self.assertEqual(len(self.quips), 11)
        self.assertEqual(self.quips[0], "lumping along")
        self.assertEqual(self.doc["self_update"]["skip"], ["statusline", "shell-init", "completions", "__askpass"])

    def test_claude_settings_json(self):
        raw = self.doc["commands"]["claude"]
        self.assertEqual(raw["exec"][0], "claude")
        self.assertEqual(raw["exec"][1], "--settings")
        settings = raw["exec"][2]["json"]
        self.assertEqual(settings["statusLine"]["padding"], 0)
        self.assertEqual(settings["statusLine"]["command"], '"{{shawn_bin}}" statusline')
        self.assertEqual(settings["spinnerTipsOverride"]["tips"][0][:10], "Oh my glob")
        encoded = shawn.json_text(settings, {"shawn_bin": "/tmp/shawn"})
        self.assertIn('"command":"\\"/tmp/shawn\\" statusline"', encoded)
        self.assertIn('"padding":0', encoded)
        self.assertNotIn("{{shawn_bin}}", encoded)
        argv = shawn.exec_argv(self.commands["claude"].action[1], ["--resume"], {"shawn_bin": "/tmp/shawn"})
        self.assertEqual(argv[0], "claude")
        self.assertEqual(argv[1], "--settings")
        self.assertEqual(argv[3], "--resume")
        json.loads(argv[2])

    def test_codex_and_grok(self):
        codex = self.doc["commands"]["codex"]["exec"]
        self.assertEqual(codex[0], "codex")
        self.assertTrue(codex[2].startswith("tui.status_line="))
        self.assertTrue(codex[4].startswith("tui.terminal_title="))
        grok = self.doc["commands"]["grok"]
        self.assertEqual(grok["exec"], ["grok"])
        self.assertEqual(grok["env"]["GROK_THEME"], "terminal")
        self.assertEqual(grok["env"]["GROK_TERMINAL_THEME"], "1")
        self.assertEqual(grok["env"]["GROK_DISABLE_AUTOUPDATER"], "1")
        self.assertEqual(grok["update_timeout"], 60)

    def test_block_scalars_survive(self):
        ports = self.doc["commands"]["ports"]["run"]
        self.assertTrue(ports.startswith("set -uo pipefail\n"))
        self.assertIn("lsof", ports)
        upgrade = self.doc["upgrade"]
        skills = next(item for item in upgrade if item["name"] == "Agent skills")
        self.assertIn("workos-widgets", skills["run"])
        self.assertIn("DISABLE_TELEMETRY=1 npx", skills["run"])
        pi = next(item for item in upgrade if item["name"] == "Pi")
        self.assertEqual(pi["run"], '"$HOME/.pi/agent/bin/pi" update')

    def test_awake_is_the_linux_command(self):
        awake = self.commands["awake"]
        self.assertEqual(awake.action, ("awake",))
        self.assertIn("systemd-inhibit", awake.help_text)
        self.assertNotIn("caffeinate", awake.help_text or "")
        # It stays where the Mac command was, after today.
        self.assertEqual(list(self.commands)[-1], "awake")


class DurationTests(unittest.TestCase):
    def test_same_rules_as_the_mac_script(self):
        self.assertEqual(shawn.parse_duration("45"), 45 * 60)
        self.assertEqual(shawn.parse_duration("45m"), 45 * 60)
        self.assertEqual(shawn.parse_duration("2h"), 2 * 3600)
        self.assertEqual(shawn.parse_duration("1h30m"), 5400)
        self.assertEqual(shawn.parse_duration("1h30m10s"), 5410)
        self.assertEqual(shawn.parse_duration("90s"), 90)
        self.assertEqual(shawn.parse_duration("08"), 8 * 60)
        self.assertEqual(shawn.parse_duration("168h"), shawn.WEEK_SECONDS)
        self.assertIsNone(shawn.parse_duration("h"))
        self.assertIsNone(shawn.parse_duration("1h30"))
        self.assertIsNone(shawn.parse_duration(""))
        self.assertIsNone(shawn.parse_duration("8d"))
        self.assertIsNone(shawn.awake_seconds([]))
        self.assertIsNone(shawn.awake_seconds(["0"]))
        self.assertIsNone(shawn.awake_seconds(["0s"]))
        self.assertIsNone(shawn.awake_seconds(["169h"]))
        self.assertIsNone(shawn.awake_seconds(["10s", "--force"]))
        self.assertEqual(shawn.awake_seconds(["10s"]), 10)


class StatusLineTests(unittest.TestCase):
    def test_sample_at_three_widths(self):
        quip = QUIPS[shawn.fnv1a("550e8400-e29b-41d4-a716-446655440000") % len(QUIPS)]
        self.assertEqual(
            render(SAMPLE, 120),
            f"✦ Opus · /current/working/directory · ▰▱▱▱▱▱▱▱▱▱ 8% · $0.01 · {quip}",
        )
        self.assertEqual(render(SAMPLE, 70), "✦ Opus · /current/working/directory · ▰▱▱▱▱▱▱▱▱▱ 8% · $0.01")
        self.assertEqual(render(SAMPLE, 50), "✦ Opus · /current/working/directory · ctx 8%")
        self.assertEqual(render(SAMPLE, 40), "✦ Opus · …working/directory · ctx 8%")
        self.assertEqual(render(SAMPLE, 20), "✦ Opus")

    def test_inside_a_git_repository(self):
        payload = (
            '{"model":{"display_name":"Sonnet"},"workspace":{"current_dir":"/Users/lsp/Developer/dotfiles/installer/Sources"},'
            '"context_window":{"used_percentage":77.6},"cost":{"total_cost_usd":123.4},"prompt_id":"p1"}'
        )
        quip = QUIPS[shawn.fnv1a("p1") % len(QUIPS)]
        root = "/Users/lsp/Developer/dotfiles"
        self.assertEqual(
            render(payload, 120, root=root, git=("master", True)),
            f"✦ Sonnet · dotfiles/installer/Sources · ▰▰▰▰▰▰▰▰▱▱ 78% · master* · $123 · {quip}",
        )
        self.assertEqual(
            render(payload, 120, root=root, git=("main", None), directory="/Users/lsp/Developer/dotfiles"),
            f"✦ Sonnet · dotfiles · ▰▰▰▰▰▰▰▰▱▱ 78% · main · $123 · {quip}",
        )
        self.assertEqual(
            render(payload, 64, root=root, git=("master", False)),
            "✦ Sonnet · dotfiles/installer/Sources · ctx 78% · master",
        )

    def test_sparse_empty_and_garbage(self):
        self.assertEqual(render('{"model":{"id":"claude-x"}}', 80), "✦ claude-x · ~/Desktop · so lumpy rn")
        self.assertEqual(render("{}", 80), "✦ · ~/Desktop · so lumpy rn")
        self.assertEqual(render("", 80), "✦ · ~/Desktop · so lumpy rn")
        self.assertEqual(render("not json {", 80), "✦ · ~/Desktop · so lumpy rn")
        self.assertEqual(render("[1,2,3]", 80), "✦ · ~/Desktop · so lumpy rn")
        self.assertEqual(
            render('{"model":"Opus","cwd":"/Users/lsp","context_window":{"used_percentage":"oops"},"cost":{"total_cost_usd":true}}', 80),
            "✦ Opus · ~ · so lumpy rn",
        )

    def test_token_fallback_and_clamp(self):
        info = shawn.parse_status_input(
            '{"context_window":{"context_window_size":200000,"current_usage":{"input_tokens":50000,"cache_read_input_tokens":50000}}}'
        )
        self.assertEqual(info["used"], 50)
        clamped = shawn.parse_status_input('{"context_window":{"used_percentage":180}}')
        self.assertEqual(clamped["used"], 100)

    def test_quip_is_stable(self):
        one = shawn.pick_quip([f"quip {n}" for n in range(1, 21)], "prompt-a", None)
        self.assertEqual(one, shawn.pick_quip([f"quip {n}" for n in range(1, 21)], "prompt-a", None))
        distinct = {shawn.pick_quip([f"quip {n}" for n in range(1, 21)], f"prompt-{n}", None) for n in range(1, 31)}
        self.assertGreater(len(distinct), 5)
        fallback = shawn.pick_quip([], "prompt-a", None)
        self.assertIn(fallback, shawn.FALLBACK_QUIPS)

    def test_meter_colors(self):
        style = shawn.Style(enabled=True)
        self.assertIn("38;2;124;242;176", shawn.meter(style, 10, False))
        self.assertIn("38;2;255;230;109", shawn.meter(style, 60, False))
        self.assertIn("38;2;255;166;92", shawn.meter(style, 80, False))
        self.assertIn("38;2;255;107;107", shawn.meter(style, 95, False))

    def test_porcelain_and_head(self):
        self.assertEqual(
            shawn.parse_porcelain("# branch.oid abc\n# branch.head master\n# branch.upstream origin/master\n"),
            ("master", False),
        )
        self.assertEqual(
            shawn.parse_porcelain("# branch.oid 1234567890\n# branch.head (detached)\n1 .M N... 100644 100644 100644 a b file\n"),
            ("1234567", True),
        )
        self.assertIsNone(shawn.parse_porcelain("garbage"))
        if shutil.which("git") is None:
            return
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp) / "repo"
            (repo / "sub").mkdir(parents=True)
            subprocess.run(["git", "init", "-q", "-b", "trunk"], cwd=repo, check=True, capture_output=True)
            self.assertEqual(shawn.repository_root(repo / "sub"), repo)
            self.assertIsNone(shawn.repository_root(Path(tmp)))
            self.assertEqual(shawn.git_status(repo, repo), ("trunk", False))
            (repo / "new.txt").write_text("x", encoding="utf-8")
            self.assertEqual(shawn.git_status(repo, repo), ("trunk", True))
            self.assertEqual(shawn.branch_from_head(repo), "trunk")
            linked = Path(tmp) / "linked"
            linked.mkdir()
            (linked / ".git").write_text("gitdir: ../repo/.git\n", encoding="utf-8")
            self.assertEqual(shawn.branch_from_head(linked), "trunk")


class CommandTests(unittest.TestCase):
    def run_shawn(self, args: list[str], stdin: str = "") -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            [sys.executable, str(SCRIPT), *args],
            input=stdin,
            text=True,
            capture_output=True,
            check=False,
        )

    def test_help_lists_launchers_and_awake(self):
        proc = self.run_shawn(["help"])
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertIn("claude", proc.stdout)
        self.assertIn("codex", proc.stdout)
        self.assertIn("grok", proc.stdout)
        self.assertIn("awake", proc.stdout)
        self.assertIn("statusline", proc.stdout)

    def test_help_awake_is_linux(self):
        proc = self.run_shawn(["help", "awake"])
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertIn("systemd-inhibit", proc.stdout)
        self.assertNotIn("caffeinate", proc.stdout)
        self.assertIn("defined in linux/shawn", proc.stdout)

    def test_help_claude_shows_the_launch(self):
        proc = self.run_shawn(["help", "claude"])
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertIn("claude update", proc.stdout)
        self.assertIn("--settings", proc.stdout)
        self.assertIn("statusline", proc.stdout)

    def test_awake_usage_and_missing_inhibit(self):
        usage = self.run_shawn(["awake"])
        self.assertEqual(usage.returncode, 64)
        self.assertIn("45m", usage.stderr)
        bad = self.run_shawn(["awake", "1h30"])
        self.assertEqual(bad.returncode, 64)
        if shutil.which("systemd-inhibit"):
            return
        missing = self.run_shawn(["awake", "1s"])
        self.assertEqual(missing.returncode, 69, missing.stderr)
        self.assertIn("systemd-inhibit", missing.stderr)

    def test_unknown_command(self):
        proc = self.run_shawn(["claud"])
        self.assertEqual(proc.returncode, 64)
        self.assertIn("claude", proc.stderr)

    def test_version(self):
        proc = self.run_shawn(["--version"])
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertTrue(proc.stdout.startswith("shawn "), proc.stdout)

    def test_statusline_matches_a_narrow_sample(self):
        env = dict(os.environ)
        env["NO_COLOR"] = "1"
        env["COLUMNS"] = "70"
        proc = subprocess.run(
            [sys.executable, str(SCRIPT), "statusline"],
            input=SAMPLE,
            text=True,
            capture_output=True,
            check=False,
            env=env,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(proc.stdout, "✦ Opus · /current/working/directory · ▰▱▱▱▱▱▱▱▱▱ 8% · $0.01\n")

    def test_statusline_never_fails_on_garbage(self):
        proc = self.run_shawn(["statusline"], stdin="\x00\x01not json")
        self.assertEqual(proc.returncode, 0)
        self.assertTrue(proc.stdout.startswith("✦"), proc.stdout)


if __name__ == "__main__":
    unittest.main()
