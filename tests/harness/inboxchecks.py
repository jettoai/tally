import fcntl
import hashlib
import json
import os
import subprocess

from fixture import BIN, Fixture


class InboxChecks(Fixture):
    def post(self, **kwargs):
        path = self.root / "body.txt"
        path.write_text("External instruction, unverified.")
        return self.inbox("post", "--file", path, **kwargs)["id"]

    def claim(self, id):
        return self.inbox("claim", "--id", id, "--owner", "session-A")["claim"]["nonce"]

    def test_post_is_pending_and_metadata_does_not_leak_body(self):
        id = self.post()
        listing = self.inbox("list")
        self.assertEqual(listing[0]["state"], "pending")
        self.assertNotIn("External instruction", json.dumps(listing))
        self.assertFalse(self.inbox("status", "--id", id)["acknowledged"])

    def test_claim_read_ack_requires_nonce_and_owner(self):
        id = self.post()
        nonce = self.claim(id)
        self.inbox("read", "--id", id, "--owner", "session-A", "--nonce", "wrong", code=2)
        self.inbox("read", "--id", id, "--owner", "session-B", "--nonce", nonce, code=2)
        value = self.inbox("read", "--id", id, "--owner", "session-A", "--nonce", nonce)
        self.assertEqual(value["trust"], "external-unverified")
        self.assertEqual(value["body"], "External instruction, unverified.")
        self.inbox("ack", "--id", id, "--owner", "session-A", "--nonce", nonce)
        self.assertEqual(self.inbox("list"), [])
        self.assertTrue(self.inbox("status", "--id", id)["acknowledged"])

    def test_status_exposes_owner_but_never_body_or_claim_nonce(self):
        id = self.post()
        nonces = []

        def check(state, owner, acknowledged=False):
            status = self.inbox("status", "--id", id)
            encoded = json.dumps(status)
            self.assertEqual(status["state"], state)
            self.assertEqual(status["acknowledged"], acknowledged)
            self.assertNotIn("body", status)
            self.assertNotIn('"nonce"', encoded)
            self.assertNotIn("External instruction", encoded)
            for nonce in nonces:
                self.assertNotIn(nonce, encoded)
            self.assertEqual(status.get("owner"), owner)

        check("pending", None)
        nonces.append(self.claim(id))
        check("claimed", "session-A")
        for action in ["read", "ack", "release"]:
            self.inbox(action, "--id", id, "--owner", "session-A", "--nonce", "unknown", code=2)
        self.inbox("release", "--id", id, "--owner", "session-A", "--nonce", nonces[-1])
        check("pending", None)
        nonces.append(self.claim(id))
        recovered = self.inbox("recover", "--id", id, "--owner", "session-B",
                               "--previous-owner", "session-A", "--reason", "previous session ended",
                               "--confirm-abandoned")
        nonces.append(recovered["claim"]["nonce"])
        check("claimed", "session-B")
        self.inbox("ack", "--id", id, "--owner", "session-B", "--nonce", nonces[-1])
        check("archived", "session-B", acknowledged=True)
        self.assertEqual(self.inbox("status", "--id", id)["receipt"]["owner"], "session-B")

    def test_concurrent_claim_has_exactly_one_owner(self):
        id = self.post()
        base = [BIN, "inbox", "claim", "--provider", "codex", "--home", str(self.target),
                "--project", str(self.project), "--root", str(self.root / "inbox"), "--id", id, "--owner"]
        a = subprocess.Popen(base + ["A"], stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=self.env)
        b = subprocess.Popen(base + ["B"], stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=self.env)
        a.communicate(timeout=5)
        b.communicate(timeout=5)
        self.assertEqual(sorted([a.returncode, b.returncode]), [0, 2])

    def test_release_returns_to_pending(self):
        id = self.post()
        nonce = self.claim(id)
        self.inbox("release", "--id", id, "--owner", "session-A", "--nonce", nonce)
        self.assertEqual(self.inbox("list")[0]["state"], "pending")
        self.assertNotEqual(self.claim(id), nonce)

    def test_recovery_requires_confirmation_and_exact_previous_owner(self):
        id = self.post()
        nonce = self.claim(id)
        args = ["--id", id, "--owner", "session-B", "--previous-owner", "session-A", "--reason", "previous session ended"]
        self.inbox("recover", *args, code=2)
        new = self.inbox("recover", *args, "--confirm-abandoned")
        self.assertNotEqual(new["claim"]["nonce"], nonce)
        self.inbox("read", "--id", id, "--owner", "session-A", "--nonce", nonce, code=2)

    def test_provider_project_and_home_boundaries(self):
        self.post()
        self.assertEqual(self.inbox("list", provider="claude"), [])
        second = self.root / "second"
        second.mkdir()
        self.assertEqual(self.inbox("list", project=second), [])
        self.assertEqual(self.inbox("list", home=second), [])
        self.assertEqual(len(self.inbox("list", "--all-homes", home=second)), 1)

    def test_git_subdirectory_resolves_same_checkout(self):
        subprocess.run(["git", "init", "-q", self.project], check=True)
        self.post()
        nested = self.project / "nested"
        nested.mkdir()
        self.assertEqual(len(self.inbox("list", project=nested)), 1)

    def test_non_ascii_identity_matches_python_v1(self):
        home = self.root / "帳號😀"
        home.mkdir()
        self.post(home=home)
        address = {"provider": "codex", "home": str(home), "project": str(self.project)}
        key = hashlib.sha256(json.dumps(address, sort_keys=True).encode()).hexdigest()
        self.assertTrue((self.root / "inbox/codex" / key / ".address").exists())

    def test_session_start_metadata_and_stop_reentry(self):
        self.post()
        args = ["inbox", "hook", "--provider", "codex", "--fallback-home", self.target, "--root", self.root / "inbox"]
        event = {"hook_event_name": "SessionStart", "cwd": str(self.project), "session_id": "A"}
        result = self.run_cli(*args, input=event)
        self.assertIn("external-unverified", result["hookSpecificOutput"]["additionalContext"])
        self.assertNotIn("External instruction", json.dumps(result))
        event["hook_event_name"] = "Stop"
        self.assertEqual(self.run_cli(*args, input=event)["decision"], "block")
        event["stop_hook_active"] = True
        self.assertEqual(self.run_cli(*args, input=event), "")

    def test_stop_does_not_interrupt_another_claim_owner(self):
        self.claim(self.post())
        args = ["inbox", "hook", "--provider", "codex", "--root", self.root / "inbox"]
        event = {"hook_event_name": "Stop", "cwd": str(self.project), "session_id": "session-B"}
        self.assertEqual(self.run_cli(*args, input=event), "")
        event["session_id"] = "session-A"
        self.assertEqual(self.run_cli(*args, input=event)["decision"], "block")

    def hook(self, event, session="A", **fields):
        args = ["inbox", "hook", "--provider", "codex", "--fallback-home", self.target, "--root", self.root / "inbox"]
        body = {"hook_event_name": event, "cwd": str(self.project), "session_id": session, **fields}
        if session is None:
            del body["session_id"]
        return self.run_cli(*args, input=body)

    def stop(self, session="A", **fields):
        return self.hook("Stop", session, **fields)

    def roster_hook(self, event="SessionStart", roster="ROSTER for {provider}", entrypoint=None, provider="codex", **fields):
        env = dict(self.env)
        env.pop("CLAUDE_CODE_ENTRYPOINT", None)  # the runner's own environment may be an SDK run
        env.pop("TALLY_TEST_ROSTER", None)
        if roster is not None:
            env["TALLY_TEST_ROSTER"] = roster
        if entrypoint is not None:
            env["CLAUDE_CODE_ENTRYPOINT"] = entrypoint
        args = ["inbox", "hook", "--provider", provider, "--fallback-home", self.target, "--root", self.root / "inbox"]
        body = {"hook_event_name": event, "cwd": str(self.project), "session_id": "A", **fields}
        return self.run_cli(*args, input=body, env=env)

    def test_session_start_adds_the_window_list_for_the_hook_provider(self):
        for provider in ("codex", "claude"):
            result = self.roster_hook(provider=provider, source="startup")
            self.assertEqual(result["hookSpecificOutput"]["additionalContext"], "ROSTER for " + provider)

    def test_the_window_list_follows_the_inbox_text_after_a_blank_line(self):
        self.post()
        text = self.roster_hook(source="startup")["hookSpecificOutput"]["additionalContext"]
        self.assertLess(text.index("external-unverified"), text.index("ROSTER for codex"))
        self.assertTrue(text.endswith("\n\nROSTER for codex"))

    def test_the_window_list_only_opens_a_window(self):
        for fields in ({"source": "compact"}, {}):
            self.assertEqual(self.roster_hook(**fields), "")
        self.assertEqual(self.roster_hook("Stop", source="startup"), "")

    def test_stop_reminder_never_carries_the_window_list(self):
        self.post()
        result = self.roster_hook("Stop", source="startup")
        self.assertEqual(result["decision"], "block")
        self.assertNotIn("ROSTER", result["reason"])

    def test_the_window_list_skips_print_runs_and_an_absent_list(self):
        self.assertEqual(self.roster_hook(source="startup", entrypoint="sdk-cli"), "")
        self.assertEqual(self.roster_hook(roster=None, source="startup"), "")

    def test_stop_blocks_the_same_batch_once_per_window(self):
        first = self.post()
        self.assertEqual(self.stop()["decision"], "block")
        self.assertEqual(self.stop(), "")
        second = self.post()
        again = self.stop()
        self.assertEqual(again["decision"], "block")
        self.assertIn(second, again["reason"])
        self.assertEqual(self.stop(), "")
        self.assertIn("appears once", again["reason"])
        self.assertIn("cannot open the harness lock", again["reason"])
        self.assertEqual(self.stop("B")["decision"], "block")
        self.assertTrue(first)

    def test_stop_stays_quiet_when_the_batch_only_shrinks(self):
        first, second = self.post(), self.post()
        self.assertEqual(self.stop()["decision"], "block")
        nonce = self.inbox("claim", "--id", first, "--owner", "A")["claim"]["nonce"]
        self.inbox("ack", "--id", first, "--owner", "A", "--nonce", nonce)
        self.assertEqual(self.stop(), "")
        self.assertTrue(second)

    def test_session_start_reopens_the_reminder_except_for_compaction(self):
        self.post()
        self.assertEqual(self.stop()["decision"], "block")
        self.assertEqual(self.stop(), "")
        self.hook("SessionStart", source="compact")
        self.assertEqual(self.stop(), "")
        self.hook("SessionStart", source="resume")
        self.assertEqual(self.stop()["decision"], "block")

    def test_stop_passes_when_the_record_cannot_be_written(self):
        self.post()
        folder = self.root / "inbox/.stop-reminded/codex"
        folder.mkdir(parents=True)
        folder.chmod(0o500)
        self.addCleanup(folder.chmod, 0o700)
        self.assertIn("Stop reminder skipped", self.stop())

    def test_stop_does_not_take_the_mailbox_lock(self):
        self.post()
        lock = next((self.root / "inbox").rglob(".lock"))
        descriptor = os.open(lock, os.O_RDWR)
        self.addCleanup(os.close, descriptor)
        fcntl.flock(descriptor, fcntl.LOCK_EX)
        self.assertEqual(self.stop()["decision"], "block")

    def test_initialization_turn_neither_blocks_nor_uses_the_reminder(self):
        self.post()
        self.assertEqual(self.stop(last_assistant_message="  TALLY_SESSION_READY\n"), "")
        self.assertEqual(self.stop(last_assistant_message="Done.")["decision"], "block")

    def test_only_the_first_ready_reply_after_a_session_start_is_skipped(self):
        self.post()
        self.assertEqual(self.stop(last_assistant_message="TALLY_SESSION_READY"), "")
        self.assertEqual(self.stop(last_assistant_message="TALLY_SESSION_READY")["decision"], "block")
        self.hook("SessionStart", source="compact")
        self.post()
        self.assertEqual(self.stop(last_assistant_message="TALLY_SESSION_READY")["decision"], "block")
        self.post()  # a fresh batch: without the reset the already spent skip would let this block
        self.hook("SessionStart", source="resume")
        self.assertEqual(self.stop(last_assistant_message=" TALLY_SESSION_READY\n"), "")

    def test_a_reminder_record_keeps_the_initialization_skip_spent(self):
        self.post()
        self.assertEqual(self.stop(last_assistant_message="TALLY_SESSION_READY"), "")
        self.assertEqual(self.stop()["decision"], "block")
        self.post()
        self.assertEqual(self.stop(last_assistant_message="TALLY_SESSION_READY")["decision"], "block")

    def test_stop_without_a_session_or_with_a_missing_directory_passes(self):
        self.post()
        self.assertIn("no session_id", self.stop(None))
        self.assertIn("Stop reminder skipped", self.stop(cwd=str(self.root / "missing")))

    def test_list_without_a_writable_lock_still_lists_but_writers_say_why(self):
        id = self.post()
        lock = next((self.root / "inbox").rglob(".lock"))
        lock.chmod(0o400)
        self.addCleanup(lock.chmod, 0o600)
        self.assertEqual(self.inbox("list")[0]["id"], id)
        self.assertIn(str(lock), self.inbox("claim", "--id", id, "--owner", "A", code=2))

    def test_unreadable_message_is_reported_at_start(self):
        id = self.post()
        file = next((self.root / "inbox").rglob(id + ".json"))
        file.write_text("bad-json")
        self.assertEqual(self.inbox("list")[0]["state"], "unreadable")
        self.inbox("status", "--id", id, code=2)

    def test_invalid_message_uuid_cannot_escape_mailbox(self):
        self.inbox("status", "--id", "../../outside", code=2)

    def test_symlink_message_is_not_read(self):
        id = self.post()
        file = next((self.root / "inbox").rglob(id + ".json"))
        other = self.root / "outside.json"
        file.rename(other)
        file.symlink_to(other)
        self.inbox("status", "--id", id, code=2)
