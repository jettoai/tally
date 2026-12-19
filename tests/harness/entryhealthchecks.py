import json
import os
from pathlib import Path
import shutil
import subprocess

from fixture import BIN, Fixture


class EntryHealthChecks(Fixture):
    """The helper a registration starts must be a runnable file. A checkout folder named `Tally`
    (B-6034) passed the old isExecutableFile check, and every hook then failed with exit 126."""

    def setUp(self):
        super().setUp()
        # A quote and a space in the path exercise the quoted first-word parser.
        self.helper = self.root / "it's helper" / "tally"
        self.helper.parent.mkdir()
        shutil.copy2(BIN, self.helper)

    def run_with(self, binary, *args, input=None, code=0):
        result = subprocess.run([str(binary), *map(str, args)], input=json.dumps(input) if input is not None else None,
                                capture_output=True, text=True, cwd=self.project, env=self.env, timeout=15)
        self.assertEqual(result.returncode, code, (args, result.stdout, result.stderr))
        return json.loads(result.stdout)

    def install_with_helper(self):
        self.hook_source(command="true", matcher="Bash")
        plan = self.harness("plan")
        ids = [row["id"] for row in plan["hooks"] if row["disposition"] == "protocol-candidate"]
        result = self.run_with(self.helper, "harness", "install", *self.options, *[p for i in ids for p in ("--hook", i)])
        self.manifest_path = Path(result["manifest"])
        return ids

    def commands(self):
        return [h["command"] for groups in json.loads((self.target / "hooks.json").read_text())["hooks"].values()
                for g in groups for h in g["hooks"]]

    def break_helper(self, kind):
        self.helper.unlink()
        if kind == "not-regular-file":
            self.helper.mkdir()
            os.chmod(self.helper, 0o755)
        elif kind == "not-executable":
            self.helper.write_text("#!/bin/sh\n")
            os.chmod(self.helper, 0o644)

    def test_healthy_install_reports_ok_entry_and_current_definition(self):
        self.install_with_helper()
        status = self.harness("status")
        self.assertEqual(status["state"], "installed")
        self.assertEqual(status["health"]["entry"]["state"], "ok")
        self.assertEqual(status["health"]["entry"]["executables"], [str(self.helper)])
        self.assertEqual(status["health"]["definition"], {"state": "current", "driftedHookIDs": []})
        self.assertNotIn("entryAction", status)

    def test_each_broken_helper_kind_is_reported_as_drift(self):
        for kind in ("not-regular-file", "missing", "not-executable"):
            with self.subTest(kind=kind):
                self.install_with_helper()
                self.break_helper(kind)
                status = self.harness("status")
                entry = status["health"]["entry"]
                self.assertEqual((entry["state"], entry["problem"]), ("broken", kind))
                self.assertEqual(entry["brokenRegistrations"], len(self.commands()))
                self.assertEqual(status["state"], "drift")
                self.assertEqual(status["changes"], [])
                self.assertIn(kind, status["entryAction"])
                self.harness("remove")
                if self.helper.is_dir():
                    self.helper.rmdir()
                elif self.helper.exists():
                    self.helper.unlink()
                shutil.copy2(BIN, self.helper)

    def test_definition_state_is_separate_from_entry_state(self):
        ids = self.install_with_helper()
        self.hook_source(command="false", matcher="Bash")
        status = self.harness("status")
        self.assertEqual(status["health"]["entry"]["state"], "ok")
        self.assertEqual(status["health"]["definition"], {"state": "drifted", "driftedHookIDs": ids})

    def test_migrate_inventory_lists_entry_and_definition_per_row(self):
        self.install_with_helper()
        rows = self.harness("migrate")["hooks"]
        self.assertTrue(rows)
        self.assertEqual({(r["entry"], r["definition"]) for r in rows if r["id"] != "lifecycle"}, {("ok", "current")})
        self.break_helper("not-regular-file")
        self.hook_source(command="false", matcher="Bash")
        rows = self.harness("migrate")["hooks"]
        self.assertEqual({(r["entry"], r["definition"]) for r in rows if r["id"] != "lifecycle"},
                         {("not-regular-file", "drifted")})
        self.write(self.config, {"hooks": {}})
        rows = self.harness("migrate")["hooks"]
        self.assertEqual({r["definition"] for r in rows if r["id"] != "lifecycle"}, {"removed"})

    def test_broken_entry_bridge_call_is_diagnosable(self):
        self.install_with_helper()
        self.break_helper("not-regular-file")
        command = next(c for c in self.commands() if "'codex-hook'" in c)
        event = json.dumps({"hook_event_name": "PreToolUse", "cwd": str(self.project), "tool_name": "Bash",
                            "tool_input": {"command": "true"}})
        result = subprocess.run(["/bin/bash", "-c", command], input=event, capture_output=True, text=True, timeout=15)
        self.assertEqual(result.returncode, 126)
        self.assertIn(str(self.helper), result.stderr)
        missing = self.run_cli("codex-hook", "--manifest", self.root / "absent/manifest.json", "--entry", "x",
                               input=json.loads(event), code=2)
        self.assertTrue(missing.startswith("Tally harness:"), missing)

    def test_reinstall_after_remove_points_to_valid_helper(self):
        ids = self.install_with_helper()
        self.break_helper("not-regular-file")
        self.harness("remove")
        self.harness("install", *[p for i in ids for p in ("--hook", i)])
        status = self.harness("status")
        self.assertEqual((status["state"], status["health"]["entry"]["state"]), ("installed", "ok"))
        self.assertEqual(status["health"]["entry"]["executables"], [str(Path(BIN).resolve())])

    def test_tools_status_reports_broken_entry(self):
        config = {"claudeHomes": [str(self.source)], "codexHomes": [str(self.target)],
                  "skillsRoot": str(self.skills), "stateRoot": str(self.state)}
        self.assertEqual(self.run_with(self.helper, "probe-tools", "install", input=config)["health"]["entry"]["state"], "ok")
        self.break_helper("not-regular-file")
        entry = self.run_cli("probe-tools", "status", input=config)["health"]["entry"]
        self.assertEqual((entry["state"], entry["problem"]), ("broken", "not-regular-file"))
        self.run_cli("probe-tools", "remove", input=config)
