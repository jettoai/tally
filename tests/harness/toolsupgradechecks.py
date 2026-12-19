import hashlib
import json
from pathlib import Path
import subprocess

from fixture import BIN, Fixture

NORTH_STAR = "'harness' 'tools' 'north-star-hook'"


class ToolsUpgradeChecks(Fixture):
    def configuration(self, extra_codex=()):
        return {"claudeHomes": [str(self.source)], "codexHomes": [str(self.target), *map(str, extra_codex)],
                "skillsRoot": str(self.skills), "stateRoot": str(self.state)}

    def tools(self, verb, configuration=None, code=0):
        return self.run_cli("probe-tools", verb, input=configuration or self.configuration(), code=code)

    @property
    def hooks_path(self):
        return self.target / "hooks.json"

    @property
    def receipt_path(self):
        return self.state / "tools/manifest.json"

    def commands(self, path, event="SessionStart"):
        groups = json.loads(path.read_text()).get("hooks", {}).get(event, [])
        return [handler["command"] for group in groups for handler in group["hooks"]]

    def north_stars(self, path):
        return [command for command in self.commands(path) if command.endswith(NORTH_STAR)]

    def install_previous_release(self, configuration=None):
        """An installation made before the north star existed: same files, no north star group."""
        self.tools("install", configuration)
        receipt = json.loads(self.receipt_path.read_text())
        receipt["registrations"] = [row for row in receipt["registrations"] if not row["command"].endswith(NORTH_STAR)]
        for row in receipt["files"]:
            if row["kind"] != "hooks" or not row["path"].endswith("hooks.json"):
                continue
            path = Path(row["path"])
            value = json.loads(path.read_text())
            value["hooks"]["SessionStart"] = [group for group in value["hooks"]["SessionStart"]
                                              if not group["hooks"][0]["command"].endswith(NORTH_STAR)]
            path.write_text(json.dumps(value))
            row["afterHash"] = hashlib.sha256(path.read_bytes()).hexdigest()
        self.write(self.receipt_path, receipt)
        status = self.tools("status", configuration)
        self.assertEqual((status["state"], status["northStarHook"]), ("installed", "not-registered"))
        return receipt

    def add_foreign(self):
        value = json.loads(self.hooks_path.read_text())
        start = {"matcher": "", "hooks": [{"type": "command", "command": "echo user-start"}]}
        gate = {"matcher": "Bash", "hooks": [{"type": "command", "command": "echo user-gate"}]}
        value["hooks"]["SessionStart"].append(start)
        value["hooks"]["PreToolUse"] = [gate]
        self.hooks_path.write_text(json.dumps(value))
        return start, gate

    def test_fresh_install_registers_north_star_once_for_codex_only(self):
        status = self.tools("install")
        self.assertEqual(status["northStarHook"], "registered")
        self.assertEqual(len(self.north_stars(self.hooks_path)), 1)
        self.assertEqual(self.north_stars(self.config), [])
        receipt = json.loads(self.receipt_path.read_text())
        self.assertEqual(sum(row["command"].endswith(NORTH_STAR) for row in receipt["registrations"]), 1)

    def test_upgrade_adds_one_registration_and_keeps_foreign_hooks(self):
        self.install_previous_release()
        start, gate = self.add_foreign()
        inbox = [command for command in self.commands(self.hooks_path) if "'inbox' 'hook'" in command]
        status = self.tools("install")
        self.assertEqual((status["state"], status["northStarHook"]), ("installed", "registered"))
        value = json.loads(self.hooks_path.read_text())["hooks"]
        self.assertEqual(len(self.north_stars(self.hooks_path)), 1)
        self.assertIn(start, value["SessionStart"])
        self.assertEqual(value["PreToolUse"], [gate])
        self.assertEqual([c for c in self.commands(self.hooks_path) if "'inbox' 'hook'" in c], inbox)
        self.assertEqual(len(self.commands(self.hooks_path, "Stop")), 1)
        receipt = json.loads(self.receipt_path.read_text())
        self.assertEqual(len(receipt["registrations"]), 5)
        saved = list((self.state / "tools/upgrades").glob("*/manifest.json"))
        self.assertEqual(len(saved), 1)
        self.assertEqual(len(json.loads(saved[0].read_text())["registrations"]), 4)

    def test_second_install_writes_nothing(self):
        self.install_previous_release()
        self.tools("install")
        before = (self.hooks_path.read_bytes(), self.receipt_path.read_bytes())
        self.tools("install")
        self.assertEqual((self.hooks_path.read_bytes(), self.receipt_path.read_bytes()), before)
        self.assertEqual(len(list((self.state / "tools/upgrades").iterdir())), 1)

    def test_shared_codex_hooks_file_gets_one_registration(self):
        second = self.root / "codex2"
        second.mkdir()
        (second / "hooks.json").symlink_to(self.hooks_path)
        configuration = self.configuration([second])
        self.install_previous_release(configuration)
        self.tools("install", configuration)
        self.assertEqual(len(self.north_stars(self.hooks_path)), 1)
        self.assertTrue((second / "hooks.json").is_symlink())

    def test_remove_after_upgrade_strips_north_star_and_keeps_foreign(self):
        self.install_previous_release()
        start, gate = self.add_foreign()
        self.tools("install")
        self.tools("remove")
        value = json.loads(self.hooks_path.read_text())["hooks"]
        self.assertEqual(self.commands(self.hooks_path), ["echo user-start"])
        self.assertIn(start, value["SessionStart"])
        self.assertEqual(value["PreToolUse"], [gate])
        self.assertEqual(value["Stop"], [{"matcher": "", "hooks": []}])

    def test_remove_after_upgrade_without_foreign_changes_restores_original_bytes(self):
        self.hooks_path.write_text('{"theme": "user"}\n')
        original = self.hooks_path.read_bytes()
        self.install_previous_release()
        self.tools("install")
        self.tools("remove")
        self.assertEqual(self.hooks_path.read_bytes(), original)

    def test_registered_command_runs(self):
        self.tools("install")
        command = self.north_stars(self.hooks_path)[0]
        subprocess.run(["git", "init", "-q"], cwd=self.project, check=True)
        (self.project / "NORTH_STAR.md").write_text("Milestone M-Gamma\n")
        event = json.dumps({"hook_event_name": "SessionStart", "cwd": str(self.project), "source": "startup"})
        result = subprocess.run(["/bin/bash", "-c", command], input=event, capture_output=True, text=True,
                                cwd=self.root, timeout=15)
        self.assertEqual(result.returncode, 0, result.stderr)
        output = json.loads(result.stdout)["hookSpecificOutput"]
        self.assertTrue(output["additionalContext"].endswith("Milestone M-Gamma\n"))

    def test_installed_directory_executable_is_rejected(self):
        # A bare `tally` from PATH used to resolve against the working directory, where a
        # checkout folder of the same name is a directory with an execute bit.
        (self.root / "tally").mkdir()
        options = [str(part) for part in self.options[2:]]
        result = subprocess.run(["tally", "harness", "tools", "install", *options], executable=BIN,
                                capture_output=True, text=True, cwd=self.root, env=self.env, timeout=15)
        self.assertEqual(result.returncode, 0, result.stderr)
        expected = str(Path(BIN).resolve())
        receipt = json.loads(self.receipt_path.read_text())
        for row in receipt["registrations"]:
            self.assertIn("TALLY_HARNESS_ENTRY=1 '" + expected + "' ", row["command"])
            self.assertNotIn(str(self.root / "tally") + "'", row["command"])

    def test_cli_install_without_home_options_upgrades_recorded_configuration(self):
        configuration = self.configuration([self.root / "codex2"])
        self.install_previous_release(configuration)
        status = self.run_cli("harness", "tools", "install", "--state-root", self.state)
        self.assertEqual((status["state"], status["northStarHook"]), ("installed", "registered"))
        self.assertEqual(len(self.north_stars(self.hooks_path)), 1)
        self.assertEqual(len(self.north_stars(self.root / "codex2/hooks.json")), 1)
