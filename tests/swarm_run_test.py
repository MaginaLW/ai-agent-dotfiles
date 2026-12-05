import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import threading
import unittest
import urllib.request


SCRIPT = (Path(__file__).resolve().parents[1] / "skills-source/codex-only/swarm/scripts/run.py")
MAILBOX = SCRIPT.with_name("member_mailbox.py")
sys.dont_write_bytecode = True
sys.path.insert(0, str(SCRIPT.parent))
import coordination  # noqa: E402


class WorkflowCLI(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.board = self.root / "board"
        self.manifest = self.board / "manifest.json"
        self.cli(self.root, "init", str(self.board), "--name", "review", "--member", "A", "--member", "B")
        self.artifact = self.root / "result.txt"
        self.artifact.write_text("draft", encoding="utf-8")

    def cli(self, cwd, *args, ok=True):
        p = subprocess.run([sys.executable, "-B", str(SCRIPT), *args], cwd=cwd,
                           capture_output=True, text=True, timeout=5)
        if ok:
            self.assertEqual(0, p.returncode, p.stderr)
            return json.loads(p.stdout)
        self.assertNotEqual(0, p.returncode, p.stdout)
        return p.stderr

    def publish(self, actor, kind, key, *args, ok=True):
        return self.cli(self.board / "members" / actor, "publish", "--manifest", str(self.manifest),
                        kind, "--task", "build", "--id", key, *args, ok=ok)

    def test_return_fix_recheck_and_release(self):
        self.publish("Lead", "assign", "start", "--to", "A", "--reviewer", "B")
        proof = ("--artifact", str(self.artifact), "--text", "checked result.txt")
        first = self.publish("A", "submit", "v1", *proof)["id"]
        self.publish("Lead", "release", "early", *proof, ok=False)
        self.publish("B", "changes", "missing-line", "--submission", first, *proof)
        self.artifact.write_text("corrected", encoding="utf-8")
        second = self.publish("A", "submit", "v2", *proof)["id"]
        self.publish("B", "approve", "stale", "--submission", first, *proof, ok=False)
        self.publish("B", "approve", "passed", "--submission", second, *proof)
        released = self.publish("Lead", "release", "accepted", *proof)
        self.assertEqual(released["version"], hashlib.sha256(self.artifact.read_bytes()).hexdigest())
        self.assertEqual(released, self.publish("Lead", "release", "accepted", *proof))

    def test_preserves_existing_run_and_rejects_aliases(self):
        before = self.manifest.read_bytes()
        self.cli(self.root, "init", str(self.board), "--name", "another", ok=False)
        self.assertEqual(before, self.manifest.read_bytes())
        new = self.root / "new"
        self.cli(self.root, "init", str(new), "--name", "team", "--member", "a", "--member", "A", ok=False)
        self.assertFalse(new.exists())

    def test_status_reports_tasks_alerts_pending_mail_and_server_health(self):
        self.publish("Lead", "assign", "start", "--to", "A", "--reviewer", "B")
        self.publish("A", "submit", "v1", "--artifact", str(self.artifact), "--text", "checked result.txt")
        long_text = "x" * 150
        mail = subprocess.run(
            [sys.executable, "-B", str(MAILBOX), "--manifest", str(self.manifest),
             "send", "--to", "B", "--task", "build", "--id", "q1", "--text", long_text],
            cwd=self.board / "members" / "A",
            capture_output=True,
            text=True,
            timeout=5,
            check=True,
        )
        mail_id = json.loads(mail.stdout)["id"]

        # Works from a non-actor directory (self.root).
        status = self.cli(self.root, "status", "--manifest", str(self.manifest))
        self.assertFalse(status["server"]["running"])
        self.assertEqual(status["tasks"][0]["status"], "submitted")
        self.assertEqual(status["alerts"], [{"task": "build", "status": "submitted", "alerts": ["missing review"]}])
        self.assertEqual([m["id"] for m in status["pendingMessages"]], [mail_id])
        self.assertTrue(status["recentEvents"][-1]["textPreview"].endswith("..."))
        self.assertNotIn("text", status["recentEvents"][-1])

        filtered = self.cli(self.root, "status", "--manifest", str(self.manifest),
                            "--task", "build", "--actor", "B", "--include-text")
        self.assertEqual(filtered["pendingMessages"][0]["text"], long_text)
        self.assertEqual(filtered["recentEvents"][-1]["text"], long_text)

        manifest_obj = coordination.load_manifest(self.manifest)
        server = coordination.serve(manifest_obj, 0)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            host, port = server.server_address[:2]
            url = f"http://{host}:{port}/"
            coordination._write_server_info(manifest_obj, url, server.started_at,
                                            coordination.server_info_path(self.manifest))
            for path in ("", "api/state"):
                with urllib.request.urlopen(f"{url}{path}", timeout=3) as resp:
                    self.assertEqual(resp.status, 200)
            live = self.cli(self.root, "status", "--manifest", str(self.manifest))
            self.assertTrue(live["server"]["running"])
            self.assertEqual((live["server"]["uiGets"], live["server"]["statePolls"]), (1, 1))
            self.assertTrue(live["server"]["panelLoaded"])
        finally:
            coordination._cleanup_server_info(coordination.server_info_path(self.manifest), url,
                                              coordination.os.getpid())
            server.shutdown()
            server.server_close()
            thread.join(timeout=3)

    def test_status_task_filters_connections(self):
        for task, key in (("t1", "m1"), ("t2", "m2")):
            subprocess.run(
                [sys.executable, "-B", str(MAILBOX), "--manifest", str(self.manifest),
                 "send", "--to", "B", "--task", task, "--id", key, "--text", f"msg-{task}"],
                cwd=self.board / "members" / "A",
                capture_output=True, text=True, timeout=5, check=True,
            )
        subprocess.run(
            [sys.executable, "-B", str(MAILBOX), "--manifest", str(self.manifest),
             "send", "--to", "A", "--task", "t2", "--id", "m3", "--text", "other-pair"],
            cwd=self.board / "members" / "Lead",
            capture_output=True, text=True, timeout=5, check=True,
        )
        filtered = self.cli(self.root, "status", "--manifest", str(self.manifest), "--task", "t1")
        self.assertEqual(len(filtered["connections"]), 1)
        self.assertEqual(filtered["connections"][0]["id"], "A->B")
        self.assertEqual(filtered["connections"][0]["count"], 1)
        self.assertEqual(filtered["connections"][0]["eventIds"], ["A/message/m1"])

    def test_init_rejects_dotdot_overlapping_outbox_and_reserved_names(self):
        shared = self.root / "shared"
        sub = shared / "sub"
        sub.mkdir(parents=True)
        other = self.root / "other"
        other.mkdir()
        self.cli(
            self.root, "init", str(self.root / "dotdot-board"), "--name", "dotdot",
            "--member", f"A={sub / '..'}", "--member", f"B={sub}", ok=False,
        )
        self.cli(
            self.root, "init", str(self.root / "reserved-board"), "--name", "res",
            "--member", "CON", ok=False,
        )

    def test_late_stale_review_does_not_block_cli_release_and_no_pycache(self):
        self.publish("Lead", "assign", "start", "--to", "A", "--reviewer", "B")
        proof = ("--artifact", str(self.artifact), "--text", "v1")
        self.publish("A", "submit", "v1", *proof)
        self.artifact.write_text("v2", encoding="utf-8")
        proof2 = ("--artifact", str(self.artifact), "--text", "v2")
        s2 = self.publish("A", "submit", "v2", *proof2)["id"]
        self.publish("B", "approve", "ok2", "--submission", s2, *proof2)
        # Write a late stale review referencing v1 after v2 is approved.
        late = {
            "id": "B/approve/late-v1", "run": "review", "from": "B", "type": "approve",
            "task": "build", "at": "2099-01-01T00:00:00Z",
            "version": hashlib.sha256(b"draft").hexdigest(), "replyTo": "A/submit/v1", "text": "late",
        }
        (self.board / "members" / "B" / "late.json").write_text(json.dumps(late), encoding="utf-8")
        released = self.publish("Lead", "release", "done", "--submission", s2, *proof2)
        self.assertEqual(released["type"], "release")

        # Invoking run.py without -B must not write __pycache__ alongside scripts.
        scripts_copy = self.root / "swarm_scripts"
        shutil.copytree(SCRIPT.parent, scripts_copy, ignore=shutil.ignore_patterns("__pycache__"))
        env = {k: v for k, v in os.environ.items() if k != "PYTHONDONTWRITEBYTECODE"}
        proc = subprocess.run(
            [sys.executable, str(scripts_copy / "run.py"), "status", "--manifest", str(self.manifest)],
            cwd=self.root, env=env, capture_output=True, text=True, timeout=5, check=False,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertFalse((scripts_copy / "__pycache__").exists())

    def test_init_auto_creates_missing_parent_rejects_lead_and_appcontainer_temp(self):
        # Auto-create nested missing parent when ancestor is a real directory.
        nested = self.root / "nested" / "runs" / "sprint-1"
        init_res = self.cli(self.root, "init", str(nested), "--name", "nested-run", "--member", "A")
        self.assertTrue(Path(init_res["manifest"]).is_file())

        # Reject explicit --member Lead (create nothing on error).
        lead_board = self.root / "missing-parent-lead" / "board"
        err = self.cli(self.root, "init", str(lead_board), "--name", "lead-err", "--member", "Lead", ok=False)
        self.assertIn("Lead is added automatically as the coordinator; omit --member Lead", err)
        self.assertFalse(lead_board.parent.exists())

        # Reject regular file as ancestor without creating anything.
        blocking_file = self.root / "not-a-dir"
        blocking_file.write_text("file", encoding="utf-8")
        err_ancestor = self.cli(self.root, "init", str(blocking_file / "sub" / "board"), "--name", "bad-parent", ok=False)
        self.assertIn("existing parent directory", err_ancestor)

        # AppContainer temp detection & rejection (without rejecting standard AppData\Local\Temp).
        import run as run_mod
        self.assertTrue(run_mod._is_appcontainer_temp(Path(r"C:\Users\sample\AppData\Local\Packages\sandbox.123\AC\Temp\run")))
        self.assertTrue(run_mod._is_appcontainer_temp(Path(r"C:\Users\sample\AppData\Local\packages\SANDBOX.abc\ac\temp")))
        self.assertFalse(run_mod._is_appcontainer_temp(Path(r"C:\Users\sample\AppData\Local\Temp\run")))
        self.assertFalse(run_mod._is_appcontainer_temp(Path(r"C:\Users\sample\AppData\Local\Packages\Other.Pkg\AC\Temp\run")))

        ac_dest = self.root / "Packages" / "sandbox.test" / "AC" / "Temp" / "run"
        self.cli(self.root, "init", str(ac_dest), "--name", "ac-dest", "--member", "A", ok=False)
        self.assertFalse(ac_dest.parent.exists())

        ac_outbox = self.root / "Packages" / "sandbox.test" / "AC" / "Temp" / "outbox-a"
        ac_outbox.mkdir(parents=True)
        ac_board = self.root / "ac-outbox-board" / "board"
        self.cli(self.root, "init", str(ac_board), "--name", "ac-outbox",
                 "--member", f"A={ac_outbox}", ok=False)
        self.assertFalse(ac_board.parent.exists())

        if os.name == "nt":
            target = self.root / "junc-target"
            target.mkdir()
            broken = self.root / "broken-junc"
            subprocess.run(["cmd", "/c", "mklink", "/J", str(broken), str(target)],
                           check=True, capture_output=True)
            target.rmdir()
            dest_err = self.cli(self.root, "init", str(broken), "--name", "broken-dest", ok=False)
            self.assertIn("choose a new run directory", dest_err)
            anc_err = self.cli(self.root, "init", str(broken / "sub" / "board"), "--name", "broken-anc", ok=False)
            self.assertIn("filesystem links", anc_err)

    def test_assign_rejects_lead_and_sync_depends_lifecycle(self):
        for bad_args in (
            ("--to", "Lead"),
            ("--to", "@Lead"),
            ("--to", "A", "--reviewer", "Lead"),
            ("--to", "A", "--reviewer", "@Lead"),
        ):
            err = self.publish("Lead", "assign", f"bad-{bad_args[-1]}", *bad_args, ok=False)
            self.assertIn("Lead is the coordinator and cannot be assigned as owner or reviewer", err)

        plan_path = self.root / "plan.json"
        plan_path.write_text(json.dumps({
            "run": "review",
            "tasks": [
                {"id": "plan", "verify": "check plan"},
                {"id": "task:alpha", "depends_on": ["plan"], "verify": "check alpha"},
                {"id": "beta", "depends_on": ["plan", "task:alpha"], "verify": "check beta"},
            ],
        }), encoding="utf-8")

        # Non-Lead cannot run sync-depends.
        non_lead_err = self.cli(self.board / "members" / "A", "publish", "--manifest", str(self.manifest),
                                "sync-depends", "--plan", str(plan_path), ok=False)
        self.assertIn("Lead", non_lead_err)

        # Pre-seed partial board dependency on beta (["plan"]) and verify only missing dep is published.
        self.cli(self.board / "members" / "Lead", "publish", "--manifest", str(self.manifest),
                 "depends", "--task", "beta", "--id", "seed-beta", "--on", "plan")
        first = self.cli(self.board / "members" / "Lead", "publish", "--manifest", str(self.manifest),
                         "sync-depends", "--plan", str(plan_path))
        self.assertEqual(first["run"], "review")
        self.assertEqual(first["skipped"], ["plan"])
        self.assertEqual([e["task"] for e in first["published"]], ["task:alpha", "beta"])
        self.assertEqual(first["published"][1]["dependsOn"], ["task:alpha"])
        for event in first["published"]:
            key = event["id"].split("/")[-1]
            self.assertRegex(key, coordination.ACTOR_NAME_RE)
            self.assertTrue(key.startswith("sync-"))

        # Second sync-depends skips all tasks idempotently, including when --manifest follows sync-depends.
        second = self.cli(self.board / "members" / "Lead", "publish", "--manifest", str(self.manifest),
                          "sync-depends", "--plan", str(plan_path))
        self.assertEqual(second["published"], [])
        self.assertEqual(second["skipped"], ["plan", "task:alpha", "beta"])
        after_sub = self.cli(self.board / "members" / "Lead", "publish", "sync-depends",
                             "--manifest", str(self.manifest), "--plan", str(plan_path))
        self.assertEqual(after_sub["published"], [])
        self.assertEqual(after_sub["skipped"], ["plan", "task:alpha", "beta"])
        missing_manifest_err = self.cli(self.board / "members" / "Lead", "publish", "sync-depends",
                                        "--plan", str(plan_path), ok=False)
        self.assertIn("--manifest", missing_manifest_err)

        # Reject conflicting extra board dependency without writing partial updates.
        plan_path.write_text(json.dumps({
            "run": "review",
            "tasks": [
                {"id": "plan", "verify": "check plan"},
                {"id": "task:alpha", "depends_on": ["plan"], "verify": "check alpha"},
                {"id": "beta", "depends_on": ["plan"], "verify": "check beta"},
                {"id": "gamma", "depends_on": ["plan"], "verify": "check gamma"},
            ],
        }), encoding="utf-8")
        before_events = len(self.cli(self.root, "status", "--manifest", str(self.manifest))["recentEvents"])
        conflict_err = self.cli(self.board / "members" / "Lead", "publish", "--manifest", str(self.manifest),
                                "sync-depends", "--plan", str(plan_path), ok=False)
        self.assertIn("absent from plan", conflict_err)
        after_events = len(self.cli(self.root, "status", "--manifest", str(self.manifest))["recentEvents"])
        self.assertEqual(before_events, after_events)

        # Reject mismatched run name and cyclic/unknown plan dependencies.
        for bad_plan in (
            {"run": "other", "tasks": [{"id": "a", "verify": "v"}]},
            {"run": "review", "tasks": [{"id": "a", "depends_on": ["missing"], "verify": "v"}]},
            {"run": "review", "tasks": [
                {"id": "a", "depends_on": ["b"], "verify": "v"},
                {"id": "b", "depends_on": ["a"], "verify": "v"},
            ]},
        ):
            plan_path.write_text(json.dumps(bad_plan), encoding="utf-8")
            self.cli(self.board / "members" / "Lead", "publish", "--manifest", str(self.manifest),
                     "sync-depends", "--plan", str(plan_path), ok=False)

    def test_sync_depends_returns_plan_sha256_and_publishes_incremental_edge(self):
        plan_path = self.root / "plan.json"
        plan_path.write_text(json.dumps({
            "run": "review",
            "tasks": [
                {"id": "plan", "verify": "check plan"},
                {"id": "alpha", "depends_on": ["plan"], "verify": "check alpha"},
                {"id": "beta", "depends_on": ["plan"], "verify": "check beta"},
            ],
        }), encoding="utf-8-sig")
        sha_v1 = hashlib.sha256(plan_path.read_bytes()).hexdigest()

        first = self.cli(self.board / "members" / "Lead", "publish", "--manifest", str(self.manifest),
                         "sync-depends", "--plan", str(plan_path))
        self.assertEqual(first["run"], "review")
        self.assertEqual(first["plan_sha256"], sha_v1)
        self.assertEqual(first["skipped"], ["plan"])
        self.assertEqual([e["task"] for e in first["published"]], ["alpha", "beta"])

        plan_path.write_text(json.dumps({
            "run": "review",
            "tasks": [
                {"id": "plan", "verify": "check plan"},
                {"id": "alpha", "depends_on": ["plan"], "verify": "check alpha"},
                {"id": "beta", "depends_on": ["plan", "alpha"], "verify": "check beta"},
            ],
        }), encoding="utf-8")
        sha_v2 = hashlib.sha256(plan_path.read_bytes()).hexdigest()
        self.assertNotEqual(sha_v1, sha_v2)

        second = self.cli(self.board / "members" / "Lead", "publish", "--manifest", str(self.manifest),
                          "sync-depends", "--plan", str(plan_path))
        self.assertEqual(second["run"], "review")
        self.assertEqual(second["plan_sha256"], sha_v2)
        self.assertEqual(second["skipped"], ["plan", "alpha"])
        self.assertEqual(len(second["published"]), 1)
        self.assertEqual(second["published"][0]["task"], "beta")
        self.assertEqual(second["published"][0]["dependsOn"], ["alpha"])

        third = self.cli(self.board / "members" / "Lead", "publish", "--manifest", str(self.manifest),
                         "sync-depends", "--plan", str(plan_path))
        self.assertEqual(third["plan_sha256"], sha_v2)
        self.assertEqual(third["published"], [])
        self.assertEqual(third["skipped"], ["plan", "alpha", "beta"])

    def test_status_panel_loaded_requires_both_ui_and_state_poll(self):
        manifest_obj = coordination.load_manifest(self.manifest)
        server = coordination.serve(manifest_obj, 0)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            host, port = server.server_address[:2]
            url = f"http://{host}:{port}/"
            coordination._write_server_info(manifest_obj, url, server.started_at,
                                            coordination.server_info_path(self.manifest))
            before = self.cli(self.root, "status", "--manifest", str(self.manifest))
            self.assertTrue(before["server"]["running"])
            self.assertFalse(before["server"]["panelLoaded"])
            with urllib.request.urlopen(url, timeout=3) as resp:
                self.assertEqual(resp.status, 200)
            ui_only = self.cli(self.root, "status", "--manifest", str(self.manifest))
            self.assertFalse(ui_only["server"]["panelLoaded"])
            with urllib.request.urlopen(f"{url}api/state", timeout=3) as resp:
                self.assertEqual(resp.status, 200)
            ready = self.cli(self.root, "status", "--manifest", str(self.manifest))
            self.assertTrue(ready["server"]["panelLoaded"])
        finally:
            coordination._cleanup_server_info(coordination.server_info_path(self.manifest), url,
                                              coordination.os.getpid())
            server.shutdown()
            server.server_close()
            thread.join(timeout=3)


class WorkflowExtensionsCLI(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.repo = self.root / "repo"
        self.repo.mkdir()
        self.board = self.root / "board"
        self.manifest = self.board / "manifest.json"
        self.cli(self.root, "init", str(self.board), "--name", "ext",
                 "--member", "A", "--member", "B", "--member", "t1")

    def cli(self, cwd, *args, ok=True, raw=False, extra_flags=("-B",)):
        p = subprocess.run([sys.executable, *extra_flags, str(SCRIPT), *args], cwd=cwd,
                           capture_output=True, text=True, timeout=10)
        if ok:
            self.assertEqual(0, p.returncode, p.stderr)
            return p.stdout if raw else json.loads(p.stdout)
        self.assertNotEqual(0, p.returncode, p.stdout)
        return p.stderr

    def test_isolated_mode_imports_work_for_run_mailbox_and_upstream(self):
        env = {k: v for k, v in os.environ.items() if k != "PYTHONPATH"}
        for target_script, args in (
            (SCRIPT, ["status", "--manifest", str(self.manifest)]),
            (MAILBOX, ["--manifest", str(self.manifest), "inbox"]),
            (SCRIPT.with_name("upstream.py"), ["amc-export", "--manifest", str(self.manifest)]),
        ):
            cwd = self.board / "members" / "A" if target_script == MAILBOX else self.root
            proc = subprocess.run(
                [sys.executable, "-IB", str(target_script), *args],
                cwd=cwd, env=env, capture_output=True, text=True, timeout=10,
            )
            self.assertEqual(proc.returncode, 0, proc.stderr)

    def test_wrong_cwd_outbox_hint_and_manifest_placement(self):
        plan_path = self.root / "plan.json"
        plan_path.write_text(json.dumps({
            "run": "ext",
            "tasks": [{"id": "t1", "files_modified": ["a.txt"], "verify": "check a"}],
        }), encoding="utf-8")
        lead_outbox = str(self.board / "members" / "Lead")
        a_outbox = str(self.board / "members" / "A")
        b_outbox = str(self.board / "members" / "B")

        err_sync = self.cli(self.root, "publish", "--manifest", str(self.manifest),
                            "sync-depends", "--plan", str(plan_path), ok=False)
        self.assertIn("Lead", err_sync)
        self.assertIn(lead_outbox, err_sync)

        err_wave = self.cli(self.root, "publish", "assign-wave",
                            "--manifest", str(self.manifest), "--plan", str(plan_path), ok=False)
        self.assertIn("Lead", err_wave)
        self.assertIn(lead_outbox, err_wave)

        err_wave_actor = self.cli(self.board / "members" / "A", "publish", "assign-wave",
                                  "--manifest", str(self.manifest), "--plan", str(plan_path), ok=False)
        self.assertIn("Lead", err_wave_actor)
        self.assertIn(lead_outbox, err_wave_actor)

        # Assign t1 with owner A and reviewer B (testing --manifest after assign).
        self.cli(self.board / "members" / "Lead", "publish", "assign",
                 "--manifest", str(self.manifest), "--task", "t1", "--id", "t1-assign",
                 "--to", "A", "--reviewer", "B")

        artifact = self.root / "art.txt"
        artifact.write_text("ok", encoding="utf-8")
        err_submit = self.cli(self.root, "publish", "submit", "--manifest", str(self.manifest),
                              "--task", "t1", "--id", "t1-v1", "--artifact", str(artifact), "--text", "sub", ok=False)
        self.assertIn("'A'", err_submit)
        self.assertIn(a_outbox, err_submit)

        sub = self.cli(self.board / "members" / "A", "publish", "submit", "--manifest", str(self.manifest),
                       "--task", "t1", "--id", "t1-v1", "--artifact", str(artifact), "--text", "sub")
        err_approve = self.cli(self.root, "publish", "approve",
                               "--manifest", str(self.manifest), "--task", "t1", "--id", "t1-r1",
                               "--submission", sub["id"], "--artifact", str(artifact), "--text", "ok", ok=False)
        self.assertIn("'B'", err_approve)
        self.assertIn(b_outbox, err_approve)

        err_changes = self.cli(self.root, "publish", "changes", "--manifest", str(self.manifest),
                               "--task", "t1", "--id", "t1-r1", "--submission", sub["id"],
                               "--artifact", str(artifact), "--text", "fix", ok=False)
        self.assertIn("'B'", err_changes)
        self.assertIn(b_outbox, err_changes)

        self.cli(self.board / "members" / "B", "publish", "approve", "--manifest", str(self.manifest),
                 "--task", "t1", "--id", "t1-r1", "--submission", sub["id"],
                 "--artifact", str(artifact), "--text", "ok")
        err_rel = self.cli(self.root, "publish", "release", "--manifest", str(self.manifest),
                           "--task", "t1", "--id", "t1-rel", "--artifact", str(artifact), "--text", "rel", ok=False)
        self.assertIn("Lead", err_rel)
        self.assertIn(lead_outbox, err_rel)

        # --manifest after depends and release also works.
        self.cli(self.board / "members" / "Lead", "publish", "depends", "--manifest", str(self.manifest),
                 "--task", "t2", "--id", "t2-dep", "--on", "t1")
        rel = self.cli(self.board / "members" / "Lead", "publish", "release", "--manifest", str(self.manifest),
                       "--task", "t1", "--id", "t1-rel", "--artifact", str(artifact), "--text", "rel")
        self.assertEqual(rel["type"], "release")

    def test_pack_receipt_scope_check_and_security_rejections(self):
        (self.repo / "src" / "Api").mkdir(parents=True)
        f_api = self.repo / "src" / "Api" / "handler.py"
        f_api.write_text("def handle(): return 1\n", encoding="utf-8")
        f_extra = self.repo / "extra.py"
        f_extra.write_text("x = 2\n", encoding="utf-8")

        plan_path = self.root / "plan.json"
        plan_path.write_text(json.dumps({
            "run": "ext",
            "review_mode": "writable",
            "tasks": [{
                "id": "t1",
                "files_modified": ["SRC/api", "missing.py"],
                "verify": "python -m unittest",
                "review_mode": "writable",
            }],
        }), encoding="utf-8")
        plan_sha = hashlib.sha256(plan_path.read_bytes()).hexdigest()

        receipt_path = self.root / "receipts" / "t1.json"
        res = self.cli(
            self.root, "pack", "--task", "t1", "--root", str(self.repo), "--out", str(receipt_path),
            "--file", "extra.py", "--file", r"src\Api\handler.py",
            "--plan", str(plan_path), "--check", "unittest -> pass", "--note", "packed ok",
        )
        self.assertEqual(res["fileCount"], 2)
        self.assertEqual(res["outOfScope"], ["extra.py"])
        self.assertEqual(res["missingDeclared"], ["missing.py"])
        self.assertTrue(res["warnings"])

        receipt_data = json.loads(receipt_path.read_text(encoding="utf-8"))
        self.assertEqual(receipt_data["schema"], "swarm-delivery-manifest/v1")
        self.assertEqual(receipt_data["task"], "t1")
        self.assertEqual([f["path"] for f in receipt_data["files"]], ["extra.py", "src/Api/handler.py"])
        self.assertEqual(receipt_data["checks"], ["unittest -> pass"])
        self.assertEqual(receipt_data["note"], "packed ok")
        self.assertEqual(receipt_data["scopeCheck"], {
            "planSha256": plan_sha,
            "declared": ["SRC/api", "missing.py"],
            "outOfScope": ["extra.py"],
            "missingDeclared": ["missing.py"],
        })

        # Reject '..' escape, absolute escape, and AppContainer Temp output.
        outside = self.root / "outside.txt"
        outside.write_text("secret", encoding="utf-8")
        self.cli(self.root, "pack", "--task", "t1", "--root", str(self.repo),
                 "--out", str(self.root / "r1.json"), "--file", "../outside.txt", ok=False)
        self.cli(self.root, "pack", "--task", "t1", "--root", str(self.repo),
                 "--out", str(self.root / "r2.json"), "--file", str(outside), ok=False)
        ac_out = self.root / "Packages" / "sandbox.1" / "AC" / "Temp" / "r.json"
        self.cli(self.root, "pack", "--task", "t1", "--root", str(self.repo),
                 "--out", str(ac_out), "--file", "extra.py", ok=False)
        self.assertFalse(ac_out.parent.exists())

        if os.name == "nt":
            junc_target = self.root / "junc-dir"
            junc_target.mkdir()
            (junc_target / "linked.py").write_text("linked", encoding="utf-8")
            junc = self.repo / "junc-sub"
            subprocess.run(["cmd", "/c", "mklink", "/J", str(junc), str(junc_target)],
                           check=True, capture_output=True)
            self.cli(self.root, "pack", "--task", "t1", "--root", str(self.repo),
                     "--out", str(self.root / "r3.json"), "--file", "junc-sub/linked.py", ok=False)

    def test_submit_files_and_release_verify_root(self):
        f1 = self.repo / "mod.py"
        f1.write_text("v1\n", encoding="utf-8")
        plan_path = self.root / "plan.json"
        plan_path.write_text(json.dumps({
            "run": "ext",
            "tasks": [{"id": "t1", "files_modified": ["mod.py"], "verify": "check mod"}],
        }), encoding="utf-8")

        self.cli(self.board / "members" / "Lead", "publish", "assign", "--manifest", str(self.manifest),
                 "--task", "t1", "--id", "t1-assign", "--to", "A")
        receipt_out = self.root / "t1-receipt.json"
        sub = self.cli(
            self.board / "members" / "A", "publish", "submit", "--manifest", str(self.manifest),
            "--task", "t1", "--id", "t1-v1", "--files", "mod.py", "--root", str(self.repo),
            "--receipt-out", str(receipt_out), "--plan", str(plan_path),
            "--check", "pytest -> ok", "--text", "submitted mod.py",
        )
        self.assertEqual(sub["version"], sub["receipt"]["sha256"])
        self.assertEqual(sub["scopeWarnings"], [])

        # Clean verify-root succeeds.
        rel_clean = self.cli(
            self.board / "members" / "Lead", "publish", "--manifest", str(self.manifest),
            "release", "--task", "t1", "--id", "t1-rel1", "--artifact", str(receipt_out),
            "--text", "accepted", "--verify-root", str(self.repo), "--strict-verify",
        )
        self.assertEqual(rel_clean["verification"], {"ok": True, "checked": 1, "drifted": [], "missing": []})

        # Now modify file on disk after submit; strict-verify blocks new release, non-strict warns.
        self.cli(self.board / "members" / "Lead", "publish", "assign", "--manifest", str(self.manifest),
                 "--task", "t2", "--id", "t2-assign", "--to", "A")
        f2 = self.repo / "mod2.py"
        f2.write_text("clean\n", encoding="utf-8")
        r2 = self.root / "t2-receipt.json"
        self.cli(
            self.board / "members" / "A", "publish", "submit", "--manifest", str(self.manifest),
            "--task", "t2", "--id", "t2-v1", "--files", "mod2.py", "--root", str(self.repo),
            "--receipt-out", str(r2), "--text", "submitted mod2.py",
        )
        f2.write_text("drifted\n", encoding="utf-8")

        strict_err = self.cli(
            self.board / "members" / "Lead", "publish", "release", "--manifest", str(self.manifest),
            "--task", "t2", "--id", "t2-rel-strict", "--artifact", str(r2),
            "--text", "check", "--verify-root", str(self.repo), "--strict-verify", ok=False,
        )
        self.assertIn("drifted", strict_err)

        rel_warn = self.cli(
            self.board / "members" / "Lead", "publish", "release", "--manifest", str(self.manifest),
            "--task", "t2", "--id", "t2-rel-warn", "--artifact", str(r2),
            "--text", "warned", "--verify-root", str(self.repo),
        )
        self.assertEqual(rel_warn["verification"], {"ok": False, "checked": 1, "drifted": ["mod2.py"], "missing": []})
        self.assertTrue(rel_warn["warnings"])

    def test_assign_wave_dispatch_and_idempotency(self):
        plan_path = self.root / "plan.json"
        plan_path.write_text(json.dumps({
            "run": "ext",
            "tasks": [
                {"id": "t1", "files_modified": ["a.py"], "verify": "v1"},
                {"id": "rev", "files_modified": ["r.py"], "verify": "vr", "requires_review": True},
                {"id": "t2", "depends_on": ["t1"], "files_modified": ["b.py"], "verify": "v2"},
            ],
        }), encoding="utf-8")

        # Missing reviewer for requires_review task fails cleanly without partial writes.
        err = self.cli(
            self.board / "members" / "Lead", "publish", "assign-wave", "--manifest", str(self.manifest),
            "--plan", str(plan_path), "--wave", "1", "--actor", "rev=A", ok=False,
        )
        self.assertIn("requires_review", err)
        self.assertEqual(self.cli(self.root, "status", "--manifest", str(self.manifest))["tasks"], [])

        # Reject Lead as actor or reviewer.
        self.cli(
            self.board / "members" / "Lead", "publish", "assign-wave", "--manifest", str(self.manifest),
            "--plan", str(plan_path), "--wave", "1", "--actor", "rev=Lead", "--reviewer", "rev=B", ok=False,
        )

        first = self.cli(
            self.board / "members" / "Lead", "publish", "assign-wave", "--manifest", str(self.manifest),
            "--plan", str(plan_path), "--wave", "1", "--actor", "rev=A", "--reviewer", "rev=B",
        )
        self.assertEqual(first["run"], "ext")
        self.assertEqual([e["task"] for e in first["assigned"]], ["rev", "t1"])
        self.assertEqual(first["assigned"][0]["id"], "Lead/assign/rev-assign")
        self.assertEqual(first["assigned"][1]["to"], "t1")
        self.assertEqual(first["skipped"], [])
        self.assertEqual(len(first["syncedDepends"]["published"]), 1)

        # Retry is idempotent.
        retry = self.cli(
            self.board / "members" / "Lead", "publish", "assign-wave", "--manifest", str(self.manifest),
            "--plan", str(plan_path), "--wave", "1", "--actor", "rev=A", "--reviewer", "rev=B",
        )
        self.assertEqual(retry["assigned"], [])
        self.assertEqual(retry["skipped"], ["rev", "t1"])

    def test_audit_git_repo_classifications_renames_and_receipt_drift(self):
        subprocess.run(["git", "init"], cwd=self.repo, check=True, capture_output=True)
        (self.repo / "src").mkdir()
        (self.repo / "src" / "Rel.py").write_text("rel\n", encoding="utf-8")
        (self.repo / "old.py").write_text("old\n", encoding="utf-8")
        subprocess.run(["git", "add", "."], cwd=self.repo, check=True, capture_output=True)
        subprocess.run(
            ["git", "-c", "user.name=Test", "-c", "user.email=t@example.com", "commit", "-m", "init"],
            cwd=self.repo, check=True, capture_output=True,
        )

        plan_path = self.root / "plan.json"
        plan_path.write_text(json.dumps({
            "run": "ext",
            "tasks": [
                {"id": "rel_task", "files_modified": ["SRC"], "verify": "v_rel"},
                {"id": "act_task", "files_modified": ["new.py", "old.py"], "verify": "v_act"},
                {"id": "blk_task", "depends_on": ["act_task"], "files_modified": ["blocked.py"], "verify": "v_blk"},
            ],
        }), encoding="utf-8")

        # Release rel_task, assign act_task, leave blk_task blocked.
        self.cli(self.board / "members" / "Lead", "publish", "assign", "--manifest", str(self.manifest),
                 "--task", "rel_task", "--id", "rel-a", "--to", "A")
        rel_receipt = self.root / "rel-receipt.json"
        self.cli(
            self.board / "members" / "A", "publish", "submit", "--manifest", str(self.manifest),
            "--task", "rel_task", "--id", "rel-s", "--files", "src/Rel.py", "--root", str(self.repo),
            "--receipt-out", str(rel_receipt), "--text", "ok",
        )
        self.cli(self.board / "members" / "Lead", "publish", "release", "--manifest", str(self.manifest),
                 "--task", "rel_task", "--id", "rel-r", "--artifact", str(rel_receipt), "--text", "ok")
        self.cli(self.board / "members" / "Lead", "publish", "assign", "--manifest", str(self.manifest),
                 "--task", "act_task", "--id", "act-a", "--to", "B")

        # Dirty workspace: modify released file (with drift), rename old.py -> new.py, add blocked.py & undeclared.txt.
        (self.repo / "src" / "Rel.py").write_text("rel-drifted\n", encoding="utf-8")
        (self.repo / "old.py").rename(self.repo / "new.py")
        subprocess.run(["git", "add", "-A"], cwd=self.repo, check=True, capture_output=True)
        (self.repo / "blocked.py").write_text("early\n", encoding="utf-8")
        (self.repo / "undeclared.txt").write_text("extra\n", encoding="utf-8")

        audited = self.cli(
            self.root, "audit", "--plan", str(plan_path), "--manifest", str(self.manifest),
            "--root", str(self.repo), "--receipt", f"rel_task={rel_receipt}",
        )
        self.assertEqual(sorted(audited["activeTasks"]["act_task"]["files"]), ["new.py", "old.py"])
        self.assertEqual(audited["releasedTasks"]["rel_task"]["files"], ["src/Rel.py"])
        self.assertEqual(audited["blockedOrUnstarted"]["blk_task"]["files"], ["blocked.py"])
        self.assertEqual(audited["undeclared"], ["undeclared.txt"])
        self.assertFalse(audited["receipts"]["rel_task"]["ok"])
        self.assertEqual(audited["receipts"]["rel_task"]["drifted"], ["src/Rel.py"])
        self.assertGreaterEqual(len(audited["warnings"]), 3)

    def test_brief_generator_and_compact_status(self):
        (self.repo / "up.py").write_text("up\n", encoding="utf-8")
        (self.repo / "down.py").write_text("down\n", encoding="utf-8")
        contracts = self.repo / "CONTRACTS.md"
        contracts.write_text("# contracts\n", encoding="utf-8")
        plan_path = self.root / "plan.json"
        plan_path.write_text(json.dumps({
            "run": "ext",
            "tasks": [
                {"id": "up", "files_modified": ["up.py"], "verify": "check up"},
                {"id": "down", "depends_on": ["up"], "files_modified": ["down.py"], "verify": "check down", "requires_review": True},
            ],
        }), encoding="utf-8")

        self.cli(self.board / "members" / "Lead", "publish", "assign", "--manifest", str(self.manifest),
                 "--task", "up", "--id", "up-a", "--to", "A")
        up_receipt = self.root / "up-receipt.json"
        up_sub = self.cli(
            self.board / "members" / "A", "publish", "submit", "--manifest", str(self.manifest),
            "--task", "up", "--id", "up-s", "--files", "up.py", "--root", str(self.repo),
            "--receipt-out", str(up_receipt), "--text", "x" * 110,
        )
        self.cli(self.board / "members" / "Lead", "publish", "release", "--manifest", str(self.manifest),
                 "--task", "up", "--id", "up-r", "--artifact", str(up_receipt), "--text", "ok")
        self.cli(self.board / "members" / "Lead", "publish", "assign", "--manifest", str(self.manifest),
                 "--task", "down", "--id", "down-a", "--to", "A", "--reviewer", "B")

        # --ready implementer brief includes down with up's released SHA-256 input pin.
        brief_text = self.cli(
            self.root, "brief", "--manifest", str(self.manifest), "--plan", str(plan_path),
            "--ready", "--root", str(self.repo), "--contracts", str(contracts), "--format", "text", raw=True,
        )
        self.assertIn("Task: down | Actor: A | Role: implementer", brief_text)
        self.assertIn(str(self.board / "members" / "A"), brief_text)
        self.assertIn(f'--input "up={up_sub["version"]}"', brief_text)
        self.assertIn("submit --task \"down\"", brief_text)
        self.assertIn(str(contracts), brief_text)
        self.assertIn("AGENTS.md is already in context -- do not re-read it", brief_text)
        self.assertNotIn("\u2014", brief_text)
        self.assertTrue(brief_text.isascii())

        brief_json = self.cli(
            self.root, "brief", "--manifest", str(self.manifest), "--plan", str(plan_path),
            "--task", "down", "--root", str(self.repo), "--format", "json",
        )
        self.assertEqual(brief_json["briefs"][0]["inputs"], {"up": up_sub["version"]})

        # Reviewer brief after down submits.
        down_receipt = self.root / "down-receipt.json"
        down_sub = self.cli(
            self.board / "members" / "A", "publish", "submit", "--manifest", str(self.manifest),
            "--task", "down", "--id", "down-s", "--files", "down.py", "--root", str(self.repo),
            "--receipt-out", str(down_receipt), "--input", f"up={up_sub['version']}", "--text", "done",
        )
        rev_text = self.cli(
            self.root, "brief", "--manifest", str(self.manifest), "--plan", str(plan_path),
            "--ready", "--role", "reviewer", "--format", "text", raw=True,
        )
        self.assertIn("Task: down | Actor: B | Role: reviewer", rev_text)
        self.assertIn(down_sub["id"], rev_text)
        self.assertIn("approve", rev_text)
        self.assertIn("changes", rev_text)
        self.assertTrue(rev_text.isascii())

        # Default status vs --compact status.
        default_st = self.cli(self.root, "status", "--manifest", str(self.manifest))
        self.assertIn("pendingMessages", default_st)
        self.assertIn("connections", default_st)
        self.assertEqual(len(default_st["recentEvents"]), 5)
        submit_ev = next(e for e in default_st["recentEvents"] if e["id"] == up_sub["id"])
        self.assertEqual(len(submit_ev["textPreview"]), 110)

        compact_st = self.cli(
            self.root, "status", "--manifest", str(self.manifest),
            "--compact", "--plan", str(plan_path), "--recent", "3",
        )
        self.assertNotIn("pendingMessages", compact_st)
        self.assertNotIn("connections", compact_st)
        self.assertEqual(compact_st["server"], {"running": False})
        self.assertEqual(compact_st["progress"], {"released": 1, "total": 2})
        self.assertEqual(len(compact_st["recentEvents"]), 3)
        self.assertNotIn("releaseId", compact_st["tasks"][0])
        self.assertNotIn("reviewer", compact_st["tasks"][1])

        compact_with_long = self.cli(
            self.root, "status", "--manifest", str(self.manifest), "--compact", "--recent", "10",
        )
        compact_up_sub = next(e for e in compact_with_long["recentEvents"] if e["id"] == up_sub["id"])
        self.assertEqual(len(compact_up_sub["textPreview"]), 83)
        self.assertTrue(compact_up_sub["textPreview"].endswith("..."))

        # Default compact recent limit is 5, and --recent 0 returns [].
        compact_zero = self.cli(
            self.root, "status", "--manifest", str(self.manifest), "--compact", "--recent", "0",
        )
        self.assertEqual(compact_zero["recentEvents"], [])

        # Live probe_server trimming and server.plan fallback in --compact mode.
        import run as run_mod
        from unittest import mock
        fake_live = {
            "ok": True,
            "run": "ext",
            "manifest": str(self.manifest),
            "pid": 123,
            "url": "http://127.0.0.1:9999/",
            "startedAt": "2026-01-01T00:00:00Z",
            "uiGets": 1,
            "statePolls": 2,
            "eventCount": 5,
            "plan": {"released": 1, "total": 3},
        }
        with mock.patch.object(run_mod.coordination, "probe_server", return_value=fake_live):
            ns = type("Args", (), {
                "manifest": self.manifest, "task": None, "actor": None,
                "include_text": False, "compact": True, "recent": None, "plan": None,
            })()
            st_live = run_mod.board_status(ns)
        self.assertEqual(st_live["server"], {
            "running": True,
            "panelLoaded": True,
            "url": "http://127.0.0.1:9999/",
            "eventCount": 5,
            "plan": {"released": 1, "total": 3},
        })
        self.assertEqual(st_live["progress"], {"released": 1, "total": 3})
        self.assertEqual(len(st_live["recentEvents"]), 5)

        fake_live_path = {**fake_live, "plan": str(plan_path)}
        with mock.patch.object(run_mod.coordination, "probe_server", return_value=fake_live_path):
            ns_path = type("Args", (), {
                "manifest": self.manifest, "task": None, "actor": None,
                "include_text": False, "compact": True, "recent": None, "plan": None,
            })()
            st_live_path = run_mod.board_status(ns_path)
        self.assertEqual(st_live_path["server"]["plan"], str(plan_path))
        self.assertEqual(st_live_path["progress"], {"released": 1, "total": 2})

    def test_reviewer_brief_resolves_submitted_artifact_and_fallback(self):
        (self.repo / "work.py").write_text("v1\n", encoding="utf-8")
        plan_path = self.root / "plan.json"
        plan_path.write_text(json.dumps({
            "run": "ext",
            "tasks": [
                {"id": "t1", "files_modified": ["work.py"], "verify": "check work", "requires_review": True},
            ],
        }), encoding="utf-8")
        self.cli(self.board / "members" / "Lead", "publish", "assign", "--manifest", str(self.manifest),
                 "--task", "t1", "--id", "t1-a", "--to", "A", "--reviewer", "B")

        reviewer_outbox = self.board / "members" / "B"
        owner_outbox = self.board / "members" / "A"
        default_receipts = self.board / "receipts"

        # Before submission, --receipt-dir pointing to reviewer outbox must fall back to run/receipts/<task>.json.
        pre_json = self.cli(
            self.root, "brief", "--manifest", str(self.manifest), "--plan", str(plan_path),
            "--task", "t1", "--role", "reviewer", "--receipt-dir", str(reviewer_outbox), "--format", "json",
        )
        self.assertEqual(pre_json["briefs"][0]["submittedArtifact"], str(default_receipts / "t1.json"))
        self.assertIsNone(pre_json["briefs"][0]["version"])

        outside_dir = self.root / "outside"
        outside_dir.mkdir()
        outside_receipt = outside_dir / "custom-receipt.json"
        sub = self.cli(
            owner_outbox, "publish", "submit", "--manifest", str(self.manifest),
            "--task", "t1", "--id", "t1-v1", "--files", "work.py", "--root", str(self.repo),
            "--receipt-out", str(outside_receipt), "--text", "submitted outside",
        )

        # Outside searched dirs and --receipt-dir omitted -> "<SUBMITTED_ARTIFACT>" (never reviewer outbox).
        omitted_json = self.cli(
            self.root, "brief", "--manifest", str(self.manifest), "--plan", str(plan_path),
            "--ready", "--role", "reviewer", "--format", "json",
        )
        omitted_brief = omitted_json["briefs"][0]
        self.assertEqual(omitted_brief["submittedArtifact"], "<SUBMITTED_ARTIFACT>")
        self.assertEqual(omitted_brief["version"], sub["version"])
        self.assertIn('Submitted artifact (--artifact): <SUBMITTED_ARTIFACT>', omitted_brief["text"])
        self.assertIn("Review artifact note: pass the submitted artifact/receipt above to --artifact", omitted_brief["text"])
        self.assertNotIn(str(reviewer_outbox / "t1.json"), omitted_brief["text"])
        self.assertTrue(omitted_brief["text"].isascii())

        # --receipt-dir pointing to outside_dir locates custom-receipt.json by SHA-256 scan.
        found_outside = self.cli(
            self.root, "brief", "--manifest", str(self.manifest), "--plan", str(plan_path),
            "--ready", "--role", "reviewer", "--receipt-dir", str(outside_dir), "--format", "json",
        )
        self.assertEqual(found_outside["briefs"][0]["submittedArtifact"], str(outside_receipt))

        # Place matching receipt in owner outbox and a mismatched file in reviewer outbox.
        receipt_bytes = outside_receipt.read_bytes()
        (reviewer_outbox / "t1.json").write_text('{"wrong": true}', encoding="utf-8")
        owner_receipt = owner_outbox / "t1.json"
        owner_receipt.write_bytes(receipt_bytes)

        owner_resolved = self.cli(
            self.root, "brief", "--manifest", str(self.manifest), "--plan", str(plan_path),
            "--ready", "--role", "reviewer", "--receipt-dir", str(reviewer_outbox), "--format", "json",
        )
        self.assertEqual(owner_resolved["briefs"][0]["submittedArtifact"], str(owner_receipt))

        # run/receipts/<task>.json takes priority over owner outbox even when --receipt-dir is reviewer outbox.
        default_receipts.mkdir(exist_ok=True)
        run_receipt = default_receipts / "t1.json"
        run_receipt.write_bytes(receipt_bytes)

        run_resolved = self.cli(
            self.root, "brief", "--manifest", str(self.manifest), "--plan", str(plan_path),
            "--ready", "--role", "reviewer", "--receipt-dir", str(reviewer_outbox), "--format", "json",
        )
        self.assertEqual(run_resolved["briefs"][0]["submittedArtifact"], str(run_receipt))

    def test_brief_key_hints_increment_and_artifact_mismatch_hint(self):
        work_file = self.repo / "work.py"
        work_file.write_text("v1\n", encoding="utf-8")
        plan_path = self.root / "plan.json"
        plan_path.write_text(json.dumps({
            "run": "ext",
            "tasks": [
                {"id": "t1", "files_modified": ["work.py"], "verify": "check work", "requires_review": True},
            ],
        }), encoding="utf-8")
        self.cli(self.board / "members" / "Lead", "publish", "assign", "--manifest", str(self.manifest),
                 "--task", "t1", "--id", "t1-a", "--to", "A", "--reviewer", "B")

        receipt_path = self.board / "receipts" / "t1.json"
        receipt_path.parent.mkdir(exist_ok=True)
        review_report = self.root / "review-report.json"
        review_report.write_text('{"verdict": "changes"}', encoding="utf-8")

        for round_idx in (1, 2, 3):
            work_file.write_text(f"v{round_idx}\n", encoding="utf-8")
            imp_text = self.cli(
                self.root, "brief", "--manifest", str(self.manifest), "--plan", str(plan_path),
                "--task", "t1", "--role", "implementer", "--root", str(self.repo), "--format", "text", raw=True,
            )
            self.assertIn(f'--id "t1-v{round_idx}"', imp_text)
            self.assertIn("on Windows keep default PowerShell (never pass shell='bash')", imp_text)
            self.assertTrue(imp_text.isascii())

            sub = self.cli(
                self.board / "members" / "A", "publish", "submit", "--manifest", str(self.manifest),
                "--task", "t1", "--id", f"t1-v{round_idx}", "--files", "work.py",
                "--root", str(self.repo), "--receipt-out", str(receipt_path), "--text", f"round {round_idx}",
            )

            rev_text = self.cli(
                self.root, "brief", "--manifest", str(self.manifest), "--plan", str(plan_path),
                "--ready", "--role", "reviewer", "--format", "text", raw=True,
            )
            self.assertIn(f'--id "t1-r{round_idx}"', rev_text)
            self.assertIn(f'--artifact "{receipt_path}"', rev_text)
            self.assertIn("on Windows keep default PowerShell (never pass shell='bash')", rev_text)
            self.assertTrue(rev_text.isascii())

            if round_idx == 1:
                err = self.cli(
                    self.board / "members" / "B", "publish", "changes", "--manifest", str(self.manifest),
                    "--task", "t1", "--id", "t1-r1", "--submission", sub["id"],
                    "--artifact", str(review_report), "--text", "wrong artifact", ok=False,
                )
                self.assertIn("review must address the current submission, artifact and assigned reviewer", err)
                self.assertIn("--artifact SHA-256 mismatch", err)

            if round_idx < 3:
                self.cli(
                    self.board / "members" / "B", "publish", "changes", "--manifest", str(self.manifest),
                    "--task", "t1", "--id", f"t1-r{round_idx}", "--submission", sub["id"],
                    "--artifact", str(receipt_path), "--text", f"fix {round_idx}",
                )


if __name__ == "__main__":
    unittest.main()
