import os
import subprocess

from fixture import Fixture

# B-6073: post and list must derive one address from one cwd whether or not git answers.
# GIT_DIR=/nonexistent makes `git rev-parse --show-toplevel` fail like a timeout would.
BROKEN_GIT = {"GIT_DIR": "/nonexistent"}


class InboxAddressChecks(Fixture):
    def git(self, *args, cwd):
        subprocess.run(["git", *args], cwd=cwd, check=True, capture_output=True,
                       env={k: v for k, v in os.environ.items() if not k.startswith("GIT_")})

    def post_then_list(self, post_from, list_from, *, broken=False):
        body = self.root / "body.txt"
        body.write_text("hello")
        self.inbox("post", "--file", body, project=post_from)
        saved = self.env
        self.env = dict(saved, **BROKEN_GIT) if broken else saved
        try:
            return self.inbox("list", project=list_from)
        finally:
            self.env = saved

    def test_checkout_subdirectory_reads_root_mail_without_git(self):
        self.git("init", "-q", cwd=self.project)
        sub = self.project / "server"
        sub.mkdir()
        self.assertEqual(len(self.post_then_list(self.project, sub, broken=True)), 1)

    def test_subdirectory_post_and_list_agree_without_git(self):
        self.git("init", "-q", cwd=self.project)
        sub = self.project / "server"
        sub.mkdir()
        self.assertEqual(len(self.post_then_list(sub, self.project, broken=True)), 1)

    def test_worktree_dot_git_file_is_a_root(self):
        self.git("init", "-q", cwd=self.project)
        self.git("-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "x", cwd=self.project)
        tree = self.root / "tree"
        self.git("worktree", "add", "-q", tree, cwd=self.project)
        self.assertTrue((tree / ".git").is_file())
        sub = tree / "pkg"
        sub.mkdir()
        self.assertEqual(len(self.post_then_list(tree, sub, broken=True)), 1)
        # Worktree and main checkout are different projects: they must not share a box.
        self.assertEqual(self.inbox("list", project=self.project), [])

    def test_repo_root_and_non_repo_agree_without_git(self):
        self.git("init", "-q", cwd=self.project)
        self.assertEqual(len(self.post_then_list(self.project, self.project, broken=True)), 1)

    def test_non_repo_directory_is_its_own_project(self):
        plain = self.root / "plain"
        plain.mkdir()
        self.assertEqual(len(self.post_then_list(plain, plain, broken=True)), 1)

    def test_key_matches_git_toplevel_when_git_succeeds(self):
        self.git("init", "-q", cwd=self.project)
        sub = self.project / "server"
        sub.mkdir()
        body = self.root / "body.txt"
        body.write_text("hello")
        self.inbox("post", "--file", body, project=sub)
        # Same box as a root-addressed reader with working git: the key did not change.
        self.assertEqual(len(self.inbox("list", project=self.project)), 1)
