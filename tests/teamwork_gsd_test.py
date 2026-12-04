"""Run the installed teamwork CLI against the actual swarm event reducer."""

import hashlib
import json
import os
from pathlib import Path
import runpy
import shutil
import subprocess
import sys
import tempfile
import unittest


SKILLS = Path(__file__).resolve().parents[1] / "skills-source" / "codex-only"
PLANNER = SKILLS / "teamwork" / "scripts" / "waves.py"
BOARD = SKILLS / "swarm" / "scripts" / "coordination.py"
GSD_IMPORT = SKILLS / "teamwork" / "scripts" / "import_gsd.py"


def sha(data):
    return hashlib.sha256(data.encode()).hexdigest()


def task(name, deps=(), **kwargs):
    return dict(id=name, depends_on=list(deps), verify=f"Exercise the {name} entry point", **kwargs)


class TeamworkCLI(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.run = "sample"
        self.manifest = self.root / "manifest.json"
        self.plan = self.root / "plan.json"
        self.counter = 0
        self.actors = {key: self.root / key for key in ("Lead", "Worker", "Reviewer")}
        for folder in self.actors.values():
            folder.mkdir()
        self.manifest.write_text(json.dumps({
            "run": self.run, "actors": {key: str(path) for key, path in self.actors.items()}
        }), encoding="utf-8")

    def write(self, *tasks, **fields):
        plan = {"run": self.run, "tasks": list(tasks), **fields}
        self.plan.write_text(json.dumps(plan), encoding="utf-8")
        return hashlib.sha256(self.plan.read_bytes()).hexdigest()

    def query(self, *, live=True, error=None, manifest=None):
        args = [sys.executable, "-B", str(PLANNER), str(self.plan)]
        if live:
            args.extend(["--manifest", str(manifest or self.manifest)])
        result = subprocess.run(args, capture_output=True, text=True, check=False)
        if error:
            self.assertEqual(result.returncode, 2, result.stderr)
            self.assertIn(error, result.stderr)
            return
        self.assertEqual(result.returncode, 0, result.stderr)
        return json.loads(result.stdout)

    def post(self, actor, kind, key, **fields):
        self.counter += 1
        event_id = f"{actor}/{kind}/{self.counter}"
        event = {"id": event_id, "run": self.run, "from": actor, "type": kind,
                 "task": key, "at": f"2026-01-01T00:00:{self.counter:02d}Z", **fields}
        path = self.actors[actor] / f"{self.counter}.json"
        temp = path.with_suffix(".tmp")
        temp.write_text(json.dumps(event), encoding="utf-8")
        temp.rename(path)
        return event_id

    def assign(self, key, reviewed=False):
        fields = {"reviewer": "Reviewer", "requiresReview": True} if reviewed else {}
        self.post("Lead", "assign", key, to="Worker", **fields)

    def accept(self, key, version, *, inputs=None, reviewed=False):
        fields = {} if inputs is None else {"inputs": inputs}
        receipt = self.post("Worker", "submit", key, version=version, **fields)
        if reviewed:
            self.post("Reviewer", "approve", key, version=version, replyTo=receipt)
        self.post("Lead", "release", key, version=version, replyTo=receipt)
        return receipt

    def test_gsd_waves_and_conflicts(self):
        self.write(task("join", ["b", "c"]), task("c", ["a"]), task("b"), task("a"))
        no_files = self.query(live=False)
        self.assertEqual(no_files["waves"], [["a", "b"], ["c"], ["join"]])
        self.assertTrue(any("files_modified" in w for w in no_files["warnings"]))
        self.write(
            task("join", ["b", "c"], files_modified=["out/join.txt"], review_mode="self"),
            task("c", ["a"], files_modified=["out/c.txt"]),
            task("b", files_modified=["out/b.txt"]),
            task("a", files_modified=["out/a.txt"]),
        )
        clean = self.query(live=False)
        self.assertEqual(clean["waves"], [["a", "b"], ["c"], ["join"]])
        self.assertEqual(clean["warnings"], [])
        for tasks, message in [
            ([task("root"), task("root")], "duplicate task"),
            ([task("join", ["missing"])], "unknown tasks"),
            ([task("a"), task("b", ["c", "a"]), task("c", ["b"])], "dependency cycle"),
            ([task("a"), task("b", ["a"], files_modified=["SRC/Api"]),
              task("c", files_modified=[r"src\api\get.py"])], "unordered writers"),
            ([task("a", files_modified=["../x"])], "repository-relative"),
            ([task("a"), task("b", ["a", "a"])], "duplicate"),
        ]:
            with self.subTest(tasks=tasks):
                self.write(*tasks)
                self.query(live=False, error=message)
        self.write(task("gate", requires_review=True), task("side"), plan_review="gate")
        self.query(live=False, error="must depend on plan_review")
        self.write(task("gate"), plan_review="gate")
        self.query(live=False, error="requires_review")
        self.write(task("a", files_modified=["src"]), task("b", ["a"], files_modified=["src/data"]))
        self.assertEqual(self.query(live=False)["waves"], [["a"], ["b"]])

    def test_resume_rework_and_release_after_real_review(self):
        tasks = [task("plan", requires_review=True), task("left", ["plan"]),
                 task("right", ["plan"]), task("join", ["left", "right"], requires_review=True)]
        plan_sha = self.write(*tasks, plan_review="plan")
        rows = self.query()["tasks"]
        self.assertEqual(rows["plan"]["status"], "ready")
        self.assertEqual(rows["join"]["waiting_for"], ["left", "right"])
        self.assign("plan", reviewed=True)
        self.accept("plan", sha("unreviewed draft"), reviewed=True)
        self.assertEqual(self.query()["tasks"]["plan"]["status"], "rework")
        self.accept("plan", plan_sha, reviewed=True)
        for key in ("left", "right"):
            self.assign(key)
            self.accept(key, sha(key), inputs={"plan": plan_sha})
        self.assertEqual(self.query()["tasks"]["join"]["status"], "ready")
        pins = {key: sha(key) for key in ("left", "right")}
        self.assign("join", reviewed=True)
        first = self.post("Worker", "submit", "join", version=sha("bad"), inputs=pins)
        self.post("Lead", "release", "join", version=sha("bad"), replyTo=first)
        self.assertEqual(self.query()["tasks"]["join"]["status"], "review")
        self.post("Reviewer", "changes", "join", version=sha("bad"), replyTo=first)
        self.assertEqual(self.query()["tasks"]["join"]["status"], "rework")
        old = self.accept("join", sha("good"), inputs=pins, reviewed=True)
        self.assertTrue(self.query()["complete"])

        self.accept("left", sha("revised"), inputs={"plan": plan_sha})
        state = self.query()
        self.assertFalse(state["complete"])
        self.assertEqual(state["tasks"]["join"]["status"], "rework")
        self.assertEqual(state["tasks"]["right"]["status"], "released")
        pins["left"] = sha("revised").upper()
        new = self.post("Worker", "submit", "join", version=sha("good"), inputs=pins)
        self.post("Reviewer", "approve", "join", version=sha("good"), replyTo=old)
        self.assertEqual(self.query()["tasks"]["join"]["status"], "review")
        self.post("Reviewer", "approve", "join", version=sha("good"), replyTo=new)
        self.post("Lead", "release", "join", version=sha("good"), replyTo=old)
        self.assertEqual(self.query()["tasks"]["join"]["status"], "release")
        self.post("Lead", "release", "join", version=sha("good"), replyTo=new)
        current = self.query()
        self.assertTrue(current["complete"])
        archive = self.root / "archive"
        subprocess.run([sys.executable, "-B", str(BOARD), "--manifest", str(self.manifest),
                        "--archive", str(archive)], check=True, capture_output=True)
        self.assertEqual(self.query(manifest=archive / "manifest.json"), current)
        tasks[1]["verify"] = "Review an expanded left-side contract"
        self.write(*tasks, plan_review="plan")
        self.assertEqual(self.query()["tasks"]["plan"]["status"], "rework")
        self.assertEqual(self.query()["tasks"]["right"]["status"], "blocked")

    def test_premature_and_missing_pins_cannot_release_a_successor(self):
        self.write(task("item"), task("audit", ["item"]), task("next", ["audit"]), task("independent"))
        for key in ("item", "audit"):
            self.assign(key)
        self.accept("audit", sha("early"), inputs={"item": sha("item")})
        self.accept("item", sha("item"))
        rows = self.query()["tasks"]
        self.assertEqual(rows["audit"]["status"], "rework")
        self.assertEqual(rows["next"]["status"], "blocked")
        self.assertEqual(rows["independent"]["status"], "ready")
        self.accept("audit", sha("no pins"))
        self.assertEqual(self.query()["tasks"]["audit"]["status"], "rework")
        self.accept("audit", sha("evidence"), inputs={"item": sha("item")})
        self.assertEqual(self.query()["tasks"]["next"]["status"], "ready")

    def test_assignment_and_plan_board_drift_are_visible(self):
        self.write(task("a", requires_review=True), task("b"))
        self.assign("a")
        self.assertEqual(self.query()["tasks"]["a"]["status"], "conflict")
        self.post("Lead", "depends", "b", dependsOn=["a"])
        self.assertEqual(self.query()["tasks"]["b"]["status"], "conflict")
        self.write(task("a"), run="different-run")
        self.query(error="run names differ")

    def test_late_stale_review_and_duplicate_id_parity_plus_no_pycache(self):
        self.write(task("a", requires_review=True), task("b"))
        self.assign("a", reviewed=True)
        self.post("Worker", "submit", "a", version=sha("v1"))
        s2 = self.post("Worker", "submit", "a", version=sha("v2"))
        self.post("Reviewer", "approve", "a", version=sha("v2"), replyTo=s2)
        # Late stale review for v1 after v2 approval must leave waves status at "release", not "conflict".
        self.post("Reviewer", "approve", "a", version=sha("v1"))
        self.assertEqual(self.query()["tasks"]["a"]["status"], "release")

        # Duplicate event id must be reported as "conflict" by waves.py (matching run.py blocking_alerts).
        self.assign("b")
        dup = {"id": "dup/1", "run": self.run, "from": "Worker", "type": "message", "to": "Lead",
               "task": "b", "at": "2026-01-01T00:01:00Z", "text": "hi"}
        (self.actors["Worker"] / "dup1.json").write_text(json.dumps(dup), encoding="utf-8")
        (self.actors["Worker"] / "dup2.json").write_text(json.dumps(dup), encoding="utf-8")
        self.assertEqual(self.query()["tasks"]["b"]["status"], "conflict")

        # Invoking waves.py without -B must not leave __pycache__ in teamwork or swarm scripts.
        skills_copy = self.root / "skills_copy"
        for sub in ("swarm/scripts", "teamwork/scripts"):
            shutil.copytree(SKILLS / sub, skills_copy / sub, ignore=shutil.ignore_patterns("__pycache__"))
        env = {k: v for k, v in os.environ.items() if k != "PYTHONDONTWRITEBYTECODE"}
        proc = subprocess.run(
            [sys.executable, str(skills_copy / "teamwork/scripts/waves.py"),
             str(self.plan), "--manifest", str(self.manifest)],
            env=env, capture_output=True, text=True, check=False,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertFalse((skills_copy / "teamwork/scripts/__pycache__").exists())
        self.assertFalse((skills_copy / "swarm/scripts/__pycache__").exists())

    def test_warnings_for_empty_files_concurrent_owners_missing_depends_and_reviewer_mismatch(self):
        # Ordered tasks with empty files_modified must not trigger empty files_modified warning.
        self.write(task("first"), task("second", ["first"]))
        ordered_out = self.query(live=False)
        self.assertEqual(ordered_out["warnings"], [])

        # Unordered tasks with empty files_modified warn (including >=3 tasks).
        self.write(task("u1"), task("u2"), task("u3"))
        multi_empty = self.query(live=False)
        self.assertEqual(len(multi_empty["warnings"]), 1)
        for name in ("u1", "u2", "u3", "files_modified"):
            self.assertIn(name, multi_empty["warnings"][0])

        # With manifest: missing depends, unplanned reviewer, and concurrent same owner.
        self.write(
            task("root", files_modified=["r.txt"]),
            task("left", ["root"], files_modified=["l.txt"]),
            task("right", ["root"], files_modified=["ri.txt"]),
        )
        self.assign("root")
        self.accept("root", sha("root"))
        self.assign("left", reviewed=True)  # plan omits requires_review: true -> warning (d)
        self.assign("right")  # same owner 'Worker' concurrently with 'left' -> warning (b)
        res = self.query()
        warnings = res["warnings"]
        self.assertTrue(any("share owner" in w and "left" in w and "right" in w for w in warnings), warnings)
        self.assertTrue(any("sync-depends --manifest" in w and "--plan" in w for w in warnings), warnings)
        self.assertTrue(any("requires_review: true" in w and "left" in w for w in warnings), warnings)

        # Even after both concurrent tasks are released, overlapping lifetimes in events still warn
        # deterministically across live and archived manifests.
        self.accept("left", sha("left"), inputs={"root": sha("root")}, reviewed=True)
        self.accept("right", sha("right"), inputs={"root": sha("root")})
        released_concurrent = self.query()
        self.assertTrue(
            any("share owner" in w and "left" in w and "right" in w for w in released_concurrent["warnings"]),
            released_concurrent["warnings"],
        )
        archive = self.root / "archive-warnings"
        subprocess.run([sys.executable, "-B", str(BOARD), "--manifest", str(self.manifest),
                        "--archive", str(archive)], check=True, capture_output=True)
        self.assertEqual(self.query(manifest=archive / "manifest.json"), released_concurrent)

    def test_serial_assign_release_assign_to_same_owner_does_not_warn(self):
        self.write(
            task("t1", files_modified=["a.txt"]),
            task("t2", files_modified=["b.txt"]),
        )
        self.assign("t1")
        self.accept("t1", sha("t1"))
        self.assign("t2")
        during_t2 = self.query()
        self.assertEqual(during_t2["warnings"], [])
        self.accept("t2", sha("t2"))
        after_t2 = self.query()
        self.assertEqual(after_t2["warnings"], [])

    def test_warning_when_board_task_absent_from_plan_and_archive_parity(self):
        self.write(
            task("kept", files_modified=["kept.txt"]),
            task("z-removed", files_modified=["z.txt"]),
            task("a-removed", files_modified=["a.txt"]),
        )
        self.assign("a-removed")
        self.accept("a-removed", sha("a-removed"))
        self.assign("z-removed")
        self.assign("kept")

        self.write(task("kept", files_modified=["kept.txt"]))
        res = self.query()
        self.assertEqual(list(res["tasks"].keys()), ["kept"])
        self.assertEqual(
            res["warnings"],
            [
                "board contains task(s) absent from plan.json: ['a-removed', 'z-removed']; "
                "avoid deleting or renaming started tasks mid-run"
            ],
        )

        archive = self.root / "archive-absent-task"
        subprocess.run([sys.executable, "-B", str(BOARD), "--manifest", str(self.manifest),
                        "--archive", str(archive)], check=True, capture_output=True)
        self.assertEqual(self.query(manifest=archive / "manifest.json"), res)

    def test_gsd_frontmatter_projection_preserves_multiline_checks(self):
        # A decoded frontmatter-get response; the upstream executable round trip is separate.
        metadata = {"phase": "02-export", "plan": "01", "autonomous": "true",
                    "depends_on": [], "files_modified": ["reader.py"],
                    "must_haves": {"truths": ["Quoted fields survive a round trip"]}}
        convert = runpy.run_path(str(GSD_IMPORT))["task_from_plan"]
        alias, item = convert("02-01-reader-PLAN.md", metadata,
                              "<verify>python check.py\npython verify.py</verify>")
        self.assertEqual((alias, item["id"]), ("02-01", "02-01-reader"))
        self.assertEqual(json.loads(item["verify"]), ["Quoted fields survive a round trip",
                                                      "python check.py\npython verify.py"])
        # Integer plan, omitted/None files_modified fallback, and prose/backtick <verify> mentions.
        alias_int, item_int = convert(
            "02-01-writer-PLAN.md",
            {"phase": "02-export", "plan": 1, "autonomous": True, "depends_on": [],
             "files_modified": None, "files-modified": ["writer.py"], "must_haves": {}},
            "Mention `<verify>` in backticks and unclosed <verify> in prose.\n"
            "```markdown\n<verification>ignored example</verification>\n```\n"
            "<verify>\n```bash\npython check.py\n```\n</verify>",
        )
        self.assertEqual((alias_int, item_int["id"]), ("02-01", "02-01-writer"))
        self.assertEqual(item_int["files_modified"], ["writer.py"])
        self.assertEqual(json.loads(item_int["verify"]), ["```bash\npython check.py\n```"])
        _, item_omitted = convert(
            "02-03-empty-PLAN.md",
            {"phase": "02-export", "plan": 3, "depends_on": [], "must_haves": {"truths": ["Ok"]}},
            "",
        )
        self.assertEqual(item_omitted["files_modified"], [])
        with self.assertRaisesRegex(ValueError, "checkpoint"):
            convert("PLAN.md", {**metadata, "autonomous": "false"}, "")
        with self.assertRaisesRegex(ValueError, "missing must_haves"):
            convert("PLAN.md", {**metadata, "must_haves": {}}, "")

    def test_standalone_import_gsd_ignores_subdirectories_and_resolves_int_plans(self):
        phase = self.root / ".planning" / "phases" / "02-export"
        phase.mkdir(parents=True)
        # Directory matching *-PLAN.md must be ignored by iterdir() filter.
        (phase / "ignored-PLAN.md").mkdir()
        (phase / "02-01-writer-PLAN.md").write_text(
            "---\nphase: 02-export\nplan: 1\ndepends_on: []\n---\n<verify>echo w</verify>\n",
            encoding="utf-8",
        )
        (phase / "02-02-reader-PLAN.md").write_text(
            '---\nphase: 02-export\nplan: 2\ndepends_on: ["02-01"]\n---\n'
            'Prose mentions `<verify>` and <verification> casually.\n'
            '<verification>echo r</verification>\n',
            encoding="utf-8",
        )
        stub_cli = self.root / "stub-gsd-tools.cjs"
        stub_cli.write_text(
            "const fs = require('fs');\n"
            "const text = fs.readFileSync(process.argv[4], 'utf8');\n"
            "const fm = text.split('---')[1] || '';\n"
            "const out = {};\n"
            "for (const line of fm.trim().split(/\\r?\\n/)) {\n"
            "  const idx = line.indexOf(':');\n"
            "  if (idx === -1) continue;\n"
            "  const k = line.slice(0, idx).trim();\n"
            "  const v = line.slice(idx + 1).trim();\n"
            "  out[k] = (v.startsWith('[') || /^\\d+$/.test(v)) ? JSON.parse(v) : v;\n"
            "}\n"
            "process.stdout.write(JSON.stringify(out));\n",
            encoding="utf-8",
        )
        proc = subprocess.run(
            [sys.executable, "-B", str(GSD_IMPORT), str(phase),
             "--gsd-tools", str(stub_cli), "--run", self.run],
            capture_output=True, text=True, check=False,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        data = json.loads(proc.stdout)
        self.assertEqual([t["id"] for t in data["tasks"]], ["02-01-writer", "02-02-reader"])
        self.assertEqual(data["tasks"][1]["depends_on"], ["02-01-writer"])
        self.assertEqual(data["tasks"][0]["files_modified"], [])

    def test_import_gsd_isolated_mode(self):
        help_proc = subprocess.run(
            [sys.executable, "-IB", str(GSD_IMPORT), "--help"],
            cwd=str(self.root), capture_output=True, text=True, check=False,
        )
        self.assertEqual(help_proc.returncode, 0, help_proc.stderr)
        self.assertIn("phase_directory", help_proc.stdout)

        phase = self.root / ".planning" / "phases" / "03-isolated"
        phase.mkdir(parents=True)
        (phase / "03-01-alpha-PLAN.md").write_text(
            "---\nphase: 03-isolated\nplan: 1\ndepends_on: []\n---\n<verify>echo alpha</verify>\n",
            encoding="utf-8",
        )
        stub_cli = self.root / "stub-gsd-tools.cjs"
        stub_cli.write_text(
            "const fs = require('fs');\n"
            "const text = fs.readFileSync(process.argv[4], 'utf8');\n"
            "const fm = text.split('---')[1] || '';\n"
            "const out = {};\n"
            "for (const line of fm.trim().split(/\\r?\\n/)) {\n"
            "  const idx = line.indexOf(':');\n"
            "  if (idx === -1) continue;\n"
            "  const k = line.slice(0, idx).trim();\n"
            "  const v = line.slice(idx + 1).trim();\n"
            "  out[k] = (v.startsWith('[') || /^\\d+$/.test(v)) ? JSON.parse(v) : v;\n"
            "}\n"
            "process.stdout.write(JSON.stringify(out));\n",
            encoding="utf-8",
        )
        proc = subprocess.run(
            [sys.executable, "-IB", str(GSD_IMPORT), str(phase),
             "--gsd-tools", str(stub_cli), "--run", self.run],
            cwd=str(self.root), capture_output=True, text=True, check=False,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        data = json.loads(proc.stdout)
        self.assertEqual([t["id"] for t in data["tasks"]], ["03-01-alpha"])

    def test_review_mode_validation_and_warnings(self):
        # Valid review_mode values pass validation.
        self.write(
            task("a", files_modified=["a.txt"], review_mode="readonly"),
            task("b", files_modified=["b.txt"], review_mode="self"),
            task("c", ["a", "b"], files_modified=["c.txt"], review_mode="peer", requires_review=True),
        )
        valid = self.query(live=False)
        self.assertEqual(valid["waves"], [["a", "b"], ["c"]])
        self.assertEqual(valid["warnings"], [])

        # Invalid type or value raises ValueError (exit 2).
        for bad_mode in ("invalid", "PEER", "", None, 123, True, ["self"]):
            with self.subTest(bad_mode=bad_mode):
                self.write(task("a", files_modified=["a.txt"], review_mode=bad_mode))
                self.query(live=False, error="review_mode")

        # review_mode readonly/self combined with requires_review=True raises ValueError (exit 2).
        for mode in ("readonly", "self"):
            with self.subTest(conflict_mode=mode):
                self.write(task("a", files_modified=["a.txt"], review_mode=mode, requires_review=True))
                self.query(live=False, error="requires_review")

        # review_mode="peer" without requires_review: true emits non-blocking warning naming the task.
        self.write(
            task("a", files_modified=["a.txt"]),
            task("b", files_modified=["b.txt"]),
            task("join", ["a", "b"], files_modified=["join.txt"], review_mode="peer"),
        )
        peer_warn = self.query(live=False)
        self.assertEqual(len(peer_warn["warnings"]), 1)
        self.assertIn("join", peer_warn["warnings"][0])
        self.assertIn("peer", peer_warn["warnings"][0])
        self.assertIn("requires_review: true", peer_warn["warnings"][0])

        # Fan-in join task in multi-wave plan without requires_review or join review_mode warns,
        # and produces identical deterministic warnings for live and archived manifests.
        self.write(
            task("a", files_modified=["a.txt"]),
            task("b", files_modified=["b.txt"]),
            task("join_b", ["a", "b"], files_modified=["jb.txt"]),
            task("join_a", ["a", "b"], files_modified=["ja.txt"]),
        )
        omitted = self.query(live=False)
        self.assertEqual(len(omitted["warnings"]), 1)
        for token in ("join_a", "join_b", "requires_review: true", "readonly", "self"):
            self.assertIn(token, omitted["warnings"][0])
        self.assertLess(omitted["warnings"][0].index("join_a"), omitted["warnings"][0].index("join_b"))

        self.assign("a")
        self.accept("a", sha("a"))
        self.assign("b")
        self.accept("b", sha("b"))
        live_res = self.query()
        self.assertTrue(
            any("join_a" in w and "join_b" in w and "requires_review: true" in w for w in live_res["warnings"]),
            live_res["warnings"],
        )
        archive = self.root / "archive-join-warnings"
        subprocess.run([sys.executable, "-B", str(BOARD), "--manifest", str(self.manifest),
                        "--archive", str(archive)], check=True, capture_output=True)
        self.assertEqual(self.query(manifest=archive / "manifest.json"), live_res)

        # Cleared when any task has requires_review=True or a join task sets review_mode="readonly" / "self".
        for extra in (
            {"requires_review": True},
            {"review_mode": "readonly"},
            {"review_mode": "self"},
        ):
            with self.subTest(cleared_by=extra):
                self.write(
                    task("a", files_modified=["a.txt"]),
                    task("b", files_modified=["b.txt"]),
                    task("join", ["a", "b"], files_modified=["join.txt"], **extra),
                )
                self.assertEqual(self.query(live=False)["warnings"], [])

        self.write(
            task("a", files_modified=["a.txt"], requires_review=True),
            task("b", files_modified=["b.txt"]),
            task("join", ["a", "b"], files_modified=["join.txt"]),
        )
        self.assertEqual(self.query(live=False)["warnings"], [])

        # Linear 2-task chain without len(depends_on) >= 2 must NOT warn.
        self.write(
            task("first", files_modified=["first.txt"]),
            task("second", ["first"], files_modified=["second.txt"]),
        )
        linear = self.query(live=False)
        self.assertEqual(linear["waves"], [["first"], ["second"]])
        self.assertEqual(linear["warnings"], [])

    @unittest.skipUnless(os.environ.get("TEAMWORK_GSD_TOOLS"), "set TEAMWORK_GSD_TOOLS to test a real GSD checkout")
    def test_official_gsd_import_then_waves_with_external_dependency_rejection(self):
        phase = self.root / ".planning" / "phases" / "02-export"
        phase.mkdir(parents=True)
        for number, label, dependency in [("01", "writer", "[]"), ("02", "reader", '["02-01"]')]:
            text = (f"---\nphase: 02-export\nplan: {number}\ntype: execute\nwave: {int(number)}\n"
                    f"depends_on: {dependency}\nfiles_modified: [{label}.py]\nautonomous: true\n"
                    f"must_haves:\n  truths:\n    - {label} handles quoted values\n---\n"
                    f"<tasks><task type=\"auto\"><verify>python check.py {label}</verify></task></tasks>\n"
                    "<verification>Round-trip a quoted comma.</verification>\n")
            (phase / f"02-{number}-{label}-PLAN.md").write_text(text, encoding="utf-8")
        before = {path.name: path.read_bytes() for path in phase.iterdir()}
        args = [sys.executable, "-B", str(GSD_IMPORT), str(phase), "--gsd-tools",
                os.environ["TEAMWORK_GSD_TOOLS"], "--run", self.run]
        process = subprocess.run(args, capture_output=True, check=False)
        self.assertEqual(process.returncode, 0, process.stderr)
        self.plan.write_bytes(process.stdout)
        self.assertEqual(self.query(live=False)["waves"], [["02-01-writer"], ["02-02-reader"]])
        second = json.loads(process.stdout)["tasks"][1]
        self.assertEqual(second["depends_on"], ["02-01-writer"])
        self.assertEqual(second["files_modified"], ["reader.py"])
        self.assertEqual(json.loads(second["verify"]), ["reader handles quoted values",
                                                       "python check.py reader", "Round-trip a quoted comma."])
        self.assertEqual({path.name: path.read_bytes() for path in phase.iterdir()}, before)
        reader = phase / "02-02-reader-PLAN.md"
        reader.write_bytes(reader.read_bytes().replace(b'["02-01"]', b'["01-external"]'))
        failed = subprocess.run(args, capture_output=True, check=False)
        self.assertEqual(failed.returncode, 2)
        self.assertIn(b"01-external", failed.stderr)
        self.assertEqual(failed.stdout, b"")


if __name__ == "__main__":
    unittest.main()
