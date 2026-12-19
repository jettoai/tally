import hashlib
import json
import os
import secrets
import subprocess

from fixture import BIN, Fixture


class NorthStarChecks(Fixture):
    def git(self, *args, cwd=None):
        subprocess.run(["git", *args], cwd=cwd or self.project, check=True, capture_output=True,
                       env=dict(self.env, GIT_AUTHOR_NAME="t", GIT_AUTHOR_EMAIL="t@t", GIT_COMMITTER_NAME="t",
                                GIT_COMMITTER_EMAIL="t@t"))

    def repo(self, path=None):
        path = path or self.project
        path.mkdir(exist_ok=True)
        self.git("init", "-q", cwd=path)
        self.git("commit", "-q", "--allow-empty", "-m", "init", cwd=path)
        return path

    def star(self, path, text=None):
        text = text or "# North star\nVerification code: " + secrets.token_hex(8) + "\n"
        (path / "NORTH_STAR.md").write_text(text)
        return text

    def hook(self, cwd, source="startup", event="SessionStart", args=()):
        payload = {"hook_event_name": event, "session_id": "s", "cwd": str(cwd), "source": source}
        return subprocess.run([BIN, "harness", "tools", "north-star-hook", *args], input=json.dumps(payload),
                              capture_output=True, text=True, cwd=self.root, env=self.env, timeout=15)

    def context(self, cwd, source="startup"):
        result = self.hook(cwd, source)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stderr, "")
        output = json.loads(result.stdout)["hookSpecificOutput"]
        self.assertEqual(output["hookEventName"], "SessionStart")
        return output["additionalContext"]

    def assert_silent(self, cwd):
        result = self.hook(cwd)
        self.assertEqual((result.returncode, result.stdout, result.stderr), (0, "", ""))

    def test_startup_in_repo_root_outputs_path_hash_and_body(self):
        text = self.star(self.repo())
        context = self.context(self.project)
        self.assertIn(str(self.project / "NORTH_STAR.md"), context)
        self.assertIn(hashlib.sha256(text.encode()).hexdigest(), context)
        self.assertTrue(context.endswith("\n\n" + text))

    def test_every_source_reads_the_same_file(self):
        self.star(self.repo())
        outputs = {self.context(self.project, source) for source in ["startup", "resume", "clear", "compact", "fork"]}
        self.assertEqual(len(outputs), 1)

    def test_subdirectory_resolves_to_checkout_root(self):
        text = self.star(self.repo())
        (self.project / "sub/deeper").mkdir(parents=True)
        self.assertTrue(self.context(self.project / "sub/deeper").endswith(text))

    def test_worktree_reads_its_own_file_not_the_main_checkout(self):
        main = self.star(self.repo())
        tree = self.root / "tree"
        self.git("worktree", "add", "-q", str(tree), "-b", "other")
        own = self.star(tree)
        self.assertTrue(self.context(self.project).endswith(main))
        context = self.context(tree)
        self.assertTrue(context.endswith(own))
        self.assertNotIn(main, context)
        self.assertIn(str(tree / "NORTH_STAR.md"), context)

    def test_symlinked_north_star_is_read(self):
        self.repo()
        outside = self.root / "outside.md"
        outside.write_text("Linked milestone\n")
        (self.project / "NORTH_STAR.md").symlink_to(outside)
        context = self.context(self.project)
        self.assertIn(str(self.project / "NORTH_STAR.md"), context)
        self.assertNotIn(str(outside), context)
        self.assertTrue(context.endswith("Linked milestone\n"))

    def test_non_git_directory_is_silent(self):
        self.star(self.project)
        self.assert_silent(self.project)

    def test_repo_without_north_star_is_silent(self):
        self.repo()
        self.assert_silent(self.project)

    def test_missing_cwd_directory_is_silent(self):
        self.assert_silent(self.root / "missing")

    def test_unreadable_file_is_diagnosed(self):
        cases = {"mode-000": lambda p: (p.write_text("x"), os.chmod(p, 0)),
                 "directory": lambda p: p.mkdir(),
                 "not-utf8": lambda p: p.write_bytes(b"\xff\xfe\xfa"),
                 "too-large": lambda p: p.write_text("x" * 262_145),
                 "broken-link": lambda p: p.symlink_to(self.root / "nowhere")}
        for name, make in cases.items():
            with self.subTest(name=name):
                checkout = self.repo(self.root / name)
                make(checkout / "NORTH_STAR.md")
                result = self.hook(checkout)
                if name == "mode-000":
                    (checkout / "NORTH_STAR.md").chmod(0o600)
                self.assertEqual((result.returncode, result.stdout), (1, ""), result.stderr)
                self.assertTrue(result.stderr.startswith("Tally north star: "), result.stderr)
                self.assertIn(str(checkout / "NORTH_STAR.md"), result.stderr)

    def test_wrong_event_and_relative_cwd_are_diagnosed(self):
        self.star(self.repo())
        for result in [self.hook(self.project, event="Stop"), self.hook("relative/path")]:
            self.assertEqual((result.returncode, result.stdout), (1, ""))
            self.assertTrue(result.stderr.startswith("Tally north star: "))

    def test_non_json_input_is_diagnosed(self):
        result = subprocess.run([BIN, "harness", "tools", "north-star-hook"], input="", capture_output=True,
                                text=True, env=self.env, timeout=15)
        self.assertEqual((result.returncode, result.stdout), (1, ""))
        self.assertTrue(result.stderr.startswith("Tally north star: "))

    def test_options_are_rejected(self):
        self.star(self.repo())
        self.assertEqual(self.hook(self.project, args=["--verbose"]).returncode, 2)
