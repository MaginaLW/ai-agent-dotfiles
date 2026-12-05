"""Create a Swarm run and publish versioned workflow events from a member's outbox."""

import argparse
from collections import Counter, defaultdict
from graphlib import CycleError, TopologicalSorter
import hashlib
import json
import os
from pathlib import Path, PureWindowsPath
import re
import stat
import subprocess
import sys

sys.dont_write_bytecode = True  # A live skills directory is managed by the deployer.
_SCRIPT_DIR = str(Path(__file__).resolve().parent)
if _SCRIPT_DIR not in sys.path:
    sys.path.insert(0, _SCRIPT_DIR)
from tempfile import TemporaryDirectory

import coordination
import member_mailbox

_WINDOWS_RESERVED_NAMES = frozenset(
    {"CON", "PRN", "AUX", "NUL"}
    | {f"COM{i}" for i in range(1, 10)}
    | {f"LPT{i}" for i in range(1, 10)}
)


def _is_reserved_name(name):
    return name.split(".", 1)[0].upper() in _WINDOWS_RESERVED_NAMES


def _normalize_abs(path):
    return Path(os.path.abspath(os.path.normpath(os.fspath(path))))


def _is_appcontainer_temp(path):
    parts = [part.casefold() for part in _normalize_abs(path).parts]
    for i in range(len(parts) - 3):
        if (
            parts[i] == "packages"
            and parts[i + 1].startswith("sandbox.")
            and parts[i + 2] == "ac"
            and parts[i + 3] == "temp"
        ):
            return True
    return False


def initialize(directory, name, members):
    destination = _normalize_abs(directory)
    name = coordination._plain_string(name, "run")
    if _is_appcontainer_temp(destination):
        raise ValueError("choose a non-AppContainer run directory (avoid Windows sandbox AC\\Temp)")
    if os.path.lexists(destination):
        raise ValueError("choose a new run directory")
    actors = {}
    local = []
    for member in ["Lead", *members]:
        actor, sep, external = member.partition("=")
        if actors and actor.casefold() == "lead":
            raise ValueError("Lead is added automatically as the coordinator; omit --member Lead")
        if (not coordination.ACTOR_NAME_RE.fullmatch(actor) or actor.endswith(".")
                or _is_reserved_name(actor) or actor.casefold() in {a.casefold() for a in actors}):
            raise ValueError(f"invalid or duplicate member: {actor}")
        if sep:
            raw_outbox = Path(external)
            if not raw_outbox.is_absolute():
                raise ValueError(f"{actor} needs an existing absolute outbox directory")
            outbox = _normalize_abs(raw_outbox)
            if _is_appcontainer_temp(outbox):
                raise ValueError(f"{actor} outbox cannot be inside Windows sandbox AC\\Temp: {outbox}")
            if not coordination._is_directory_no_symlink(outbox):
                raise ValueError(f"{actor} needs an existing absolute outbox directory")
        else:
            outbox = _normalize_abs(destination / "members" / actor)
            local.append(actor)
        actors[actor] = outbox
    # Validate all paths before creating anything, including worker-owned directories.
    for actor, outbox in actors.items():
        for key, other in actors.items():
            if key == actor:
                continue
            if (coordination._same_path(outbox, other)
                    or any(coordination._same_path(outbox, parent) for parent in other.parents)
                    or any(coordination._same_path(other, parent) for parent in outbox.parents)):
                raise ValueError("members need disjoint outboxes")
    ancestor = destination.parent
    while not os.path.lexists(ancestor):
        parent = ancestor.parent
        if parent == ancestor:
            break
        ancestor = parent
    if not coordination._is_directory_no_symlink(ancestor):
        raise ValueError("choose an existing parent directory without filesystem links")
    if not destination.parent.exists():
        destination.parent.mkdir(parents=True, exist_ok=True)
    if not coordination._is_directory_no_symlink(destination.parent):
        raise ValueError("choose an existing parent directory without filesystem links")
    with TemporaryDirectory(dir=destination.parent) as temporary:
        staged = Path(temporary) / "run"
        for actor in local:
            (staged / "members" / actor).mkdir(parents=True, exist_ok=True)
        manifest = {"run": name, "actors": {k: str(v) for k, v in actors.items()}}
        (staged / "manifest.json").write_text(json.dumps(manifest, indent=2), encoding="utf-8")
        staged.rename(destination)
    return {"manifest": str(destination / "manifest.json"), **manifest}


def digest(path):
    with path.open("rb") as source:
        h = hashlib.sha256()
        for part in iter(lambda: source.read(1024 * 1024), b""):
            h.update(part)
    return h.hexdigest()


def _digest_regular_file(path):
    flags = os.O_RDONLY | getattr(os, "O_BINARY", 0) | getattr(os, "O_NOFOLLOW", 0)
    fd = os.open(path, flags)
    try:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode):
            raise ValueError(f"file must be a regular file: {path}")
        h = hashlib.sha256()
        total = 0
        while True:
            chunk = os.read(fd, 1024 * 1024)
            if not chunk:
                break
            total += len(chunk)
            h.update(chunk)
        return total, h.hexdigest()
    finally:
        os.close(fd)


def _validate_declared_rel_path(value):
    plain = coordination._plain_string(value, "files_modified")
    path = PureWindowsPath(plain)
    if path.anchor or not path.parts or ".." in path.parts or any(c in plain for c in '*?[]:"<>|'):
        raise ValueError(f"files_modified needs a repository-relative literal path, got {value!r}")
    return path


def _is_within_declared(candidate, declared):
    return candidate == declared or declared in candidate.parents


def _match_declared_path(candidate, declared_paths):
    return any(_is_within_declared(candidate, decl) for decl in declared_paths)


def _load_plan(plan_path, *, require_verify=False):
    raw = plan_path.read_bytes()
    plan_sha256 = hashlib.sha256(raw).hexdigest()
    plan = json.loads(raw.decode("utf-8-sig"), object_pairs_hook=_unique_json_fields)
    if not isinstance(plan, dict) or (plan.keys() - {"run", "tasks", "plan_review", "review_mode"}):
        raise ValueError("plan must be an object with run, tasks and optional plan_review/review_mode")
    run = coordination._plain_string(plan.get("run"), "run")
    if "review_mode" in plan and plan["review_mode"] is not None:
        coordination._plain_string(plan["review_mode"], "review_mode")
    raw_tasks = plan.get("tasks")
    if not isinstance(raw_tasks, list) or not raw_tasks:
        raise ValueError("tasks must be a nonempty array")
    tasks = {}
    for item in raw_tasks:
        if not isinstance(item, dict) or (
            item.keys() - {"id", "verify", "depends_on", "files_modified", "requires_review", "review_mode"}
        ):
            raise ValueError("unexpected task field or invalid task object")
        task_id = coordination._plain_string(item.get("id"), "task id")
        if task_id in tasks:
            raise ValueError(f"duplicate task {task_id!r}")
        if require_verify or ("verify" in item and item["verify"] is not None):
            verify = coordination._plain_string(item.get("verify"), f"{task_id}.verify")
        else:
            verify = ""
        requires_review = item.get("requires_review", False)
        if not isinstance(requires_review, bool):
            raise ValueError(f"{task_id}.requires_review must be boolean")
        if "review_mode" in item and item["review_mode"] is not None:
            coordination._plain_string(item["review_mode"], f"{task_id}.review_mode")
        raw_deps = item.get("depends_on", [])
        if not isinstance(raw_deps, list):
            raise ValueError(f"{task_id}.depends_on must be an array")
        deps = [coordination._plain_string(dep, "depends_on") for dep in raw_deps]
        if len(deps) != len(set(deps)):
            raise ValueError(f"{task_id}.depends_on contains a duplicate")
        if task_id in deps:
            raise ValueError("a task cannot depend on itself")
        raw_files = item.get("files_modified", [])
        if not isinstance(raw_files, list):
            raise ValueError(f"{task_id}.files_modified must be an array")
        files_text = [coordination._plain_string(v, f"{task_id}.files_modified") for v in raw_files]
        if len(files_text) != len(set(files_text)):
            raise ValueError(f"{task_id}.files_modified contains a duplicate")
        declared_paths = [_validate_declared_rel_path(v) for v in files_text]
        tasks[task_id] = {
            "id": task_id,
            "verify": verify,
            "depends_on": sorted(deps),
            "requires_review": requires_review,
            "review_mode": item.get("review_mode"),
            "declared_paths": declared_paths,
            "declared": [p.as_posix() for p in declared_paths],
        }
    gate = coordination._plain_string(plan["plan_review"], "plan_review") if "plan_review" in plan else None
    if gate is not None and (gate not in tasks or not tasks[gate]["requires_review"] or tasks[gate]["depends_on"]):
        raise ValueError("plan_review must name an independent root task with requires_review set")
    graph = {tid: t["depends_on"] for tid, t in tasks.items()}
    for tid, deps in graph.items():
        unknown = set(deps) - set(tasks)
        if unknown:
            raise ValueError(f"{tid} depends on unknown tasks {sorted(unknown)}")
    sorter = TopologicalSorter(graph)
    try:
        sorter.prepare()
    except CycleError as exc:
        raise ValueError("dependency cycle: " + " -> ".join(exc.args[1])) from exc
    ancestors = {}
    waves = []
    while sorter.is_active():
        wave = sorted(sorter.get_ready())
        for tid in wave:
            ancestors[tid] = set(graph[tid]).union(*(ancestors[dep] for dep in graph[tid]))
            if gate and tid != gate and gate not in ancestors[tid]:
                raise ValueError(f"{tid} must depend on plan_review task {gate}")
        waves.append(wave)
        sorter.done(*wave)
    return {
        "run": run,
        "tasks": tasks,
        "gate": gate,
        "waves": waves,
        "plan_sha256": plan_sha256,
        "review_mode": plan.get("review_mode"),
    }


def _evaluate_plan_state(plan_info, state):
    plan_tasks = plan_info["tasks"]
    waves = plan_info["waves"]
    gate = plan_info["gate"]
    plan_sha256 = plan_info["plan_sha256"]
    existing = {task["id"]: task for task in state["tasks"]}
    events = state["events"]
    counts = Counter(event["id"] for event in events)
    index = {}
    problems = defaultdict(list)
    for i, event in enumerate(events):
        key = event["task"]
        if key not in plan_tasks:
            continue
        if counts[event["id"]] != 1:
            problems[key].append(f"duplicate event id {event['id']}")
            continue
        index[event["id"]] = (i, event)
        if event["type"] == "depends":
            deps = event["dependsOn"]
            declared = {deps} if isinstance(deps, str) else set(deps)
            extra = declared - set(plan_tasks[key]["depends_on"])
            if extra:
                problems[key].append(f"board dependency absent from plan: {sorted(extra)}")
    releases = {}
    rows = {}
    for wave in waves:
        for key in wave:
            spec = plan_tasks[key]
            current = existing.get(key)
            deps = spec["depends_on"]
            waiting = [dep for dep in deps if dep not in releases]
            if current:
                problems[key].extend(coordination.blocking_alerts(current["alerts"]))
                if spec.get("requires_review") and not current["reviewer"]:
                    problems[key].append("board assignment is missing the required independent reviewer")
            if problems[key]:
                rows[key] = {"status": "conflict", "reasons": sorted(set(problems[key]))}
                continue
            if waiting:
                rows[key] = {"status": "blocked", "waiting_for": waiting}
                continue
            inputs = {dep: releases[dep][0] for dep in deps}
            row = {"status": "ready", "inputs": inputs}
            rows[key] = row
            if not current:
                continue
            row.update(
                owner=current["owner"],
                reviewer=current["reviewer"],
                version=current["version"],
                submissionId=current.get("submissionId"),
            )
            status = current["status"]
            if status == "assigned":
                row["status"] = "assigned"
                continue
            submission = index.get(current.get("submissionId"))
            if not submission:
                raise ValueError(f"effective submission missing for {key}")
            submit_order, event = submission
            pinned = {dep: ver.lower() for dep, ver in event.get("inputs", {}).items()}
            if (
                pinned != inputs
                or any(releases[dep][1] >= submit_order for dep in deps)
                or (key == gate and current["version"] != plan_sha256)
            ):
                row.update(status="rework", reason="submit a version verified against the current plan and released inputs")
                continue
            if status == "released":
                release = index.get(current.get("releaseId"))
                if not release or release[0] <= submit_order:
                    raise ValueError(f"effective release missing for {key}")
                releases[key] = (current["version"], release[0])
                row["status"] = "released"
            elif status == "submitted":
                row["status"] = "review" if current["reviewer"] else "release"
            elif status == "approved":
                row["status"] = "release"
            elif status == "returned":
                row.update(status="rework", reason="reviewer requested changes")
            else:
                raise ValueError(f"unknown board status for {key}: {status}")
    return rows


def _resolve_repo_file(repo_root, raw_path):
    raw_str = os.fspath(raw_path)
    if not isinstance(raw_str, str) or not raw_str or raw_str != raw_str.strip() or any(ord(c) < 0x20 for c in raw_str):
        raise ValueError(f"invalid file path: {raw_path!r}")
    if ".." in Path(raw_str).parts or ".." in PureWindowsPath(raw_str).parts:
        raise ValueError(f"file path must not contain '..': {raw_str}")
    raw_obj = Path(raw_str)
    if PureWindowsPath(raw_str).drive and not raw_obj.is_absolute():
        raise ValueError(f"file path must not be drive-relative: {raw_str}")
    candidate = _normalize_abs(raw_obj) if raw_obj.is_absolute() else _normalize_abs(repo_root / raw_str)
    if coordination._same_path(candidate, repo_root) or not any(
        coordination._same_path(parent, repo_root) for parent in candidate.parents
    ):
        raise ValueError(f"file path escapes repository root: {raw_str}")
    if not coordination._is_directory_no_symlink(candidate.parent):
        raise ValueError(f"file parent must be an existing directory without filesystem links: {raw_str}")
    try:
        info = candidate.lstat()
    except OSError as exc:
        raise ValueError(f"file does not exist: {raw_str}") from exc
    if stat.S_ISLNK(info.st_mode) or (getattr(info, "st_file_attributes", 0) & stat.FILE_ATTRIBUTE_REPARSE_POINT):
        raise ValueError(f"file must not be a symlink or reparse point: {raw_str}")
    if not stat.S_ISREG(info.st_mode):
        raise ValueError(f"file must be a regular file: {raw_str}")
    rel_parts = []
    cur = candidate
    while not coordination._same_path(cur, repo_root):
        rel_parts.append(cur.name)
        cur = cur.parent
    return "/".join(reversed(rel_parts)), candidate


def _validate_safe_out_path(path):
    out_path = _normalize_abs(path)
    if _is_appcontainer_temp(out_path):
        raise ValueError("choose a non-AppContainer receipt output path (avoid Windows sandbox AC\\Temp)")
    if os.path.lexists(out_path):
        info = out_path.lstat()
        if (
            stat.S_ISLNK(info.st_mode)
            or (getattr(info, "st_file_attributes", 0) & stat.FILE_ATTRIBUTE_REPARSE_POINT)
            or not stat.S_ISREG(info.st_mode)
        ):
            raise ValueError("receipt output path must be a regular file without filesystem links")
    ancestor = out_path.parent
    while not os.path.lexists(ancestor):
        parent = ancestor.parent
        if parent == ancestor:
            break
        ancestor = parent
    if not coordination._is_directory_no_symlink(ancestor):
        raise ValueError("choose an existing receipt parent directory without filesystem links")
    return out_path


def pack_receipt(task_id, root_path, out_path, files, *, plan_path=None, expected_run=None, checks=None, note=None):
    task_id = coordination._plain_string(task_id, "task")
    repo_root = _normalize_abs(root_path)
    if not coordination._is_directory_no_symlink(repo_root):
        raise ValueError(f"root must be an existing directory without filesystem links: {root_path}")
    if not files:
        raise ValueError("at least one --file is required")
    dest = _validate_safe_out_path(out_path)

    seen_rel = set()
    entries = []
    for raw_file in files:
        rel_posix, candidate = _resolve_repo_file(repo_root, raw_file)
        norm_key = os.path.normcase(rel_posix)
        if norm_key in seen_rel:
            continue
        seen_rel.add(norm_key)
        size_bytes, file_sha = _digest_regular_file(candidate)
        entries.append({"path": rel_posix, "size_bytes": size_bytes, "sha256": file_sha})
    entries.sort(key=lambda item: item["path"])

    check_list = []
    for check in checks or []:
        if not isinstance(check, str) or not check.strip():
            raise ValueError("each --check must be a non-empty string")
        check_list.append(check.strip())

    scope_check = None
    out_of_scope = []
    missing_declared = []
    warnings = []
    if plan_path is not None:
        plan_info = _load_plan(plan_path)
        if expected_run is not None and plan_info["run"] != expected_run:
            raise ValueError("plan and board run names differ")
        if task_id not in plan_info["tasks"]:
            raise ValueError(f"task {task_id!r} not found in plan")
        spec = plan_info["tasks"][task_id]
        declared_paths = spec["declared_paths"]
        delivered_match = [PureWindowsPath(item["path"]) for item in entries]
        out_of_scope = sorted(
            item["path"] for item, mp in zip(entries, delivered_match) if not _match_declared_path(mp, declared_paths)
        )
        missing_declared = sorted(
            decl.as_posix() for decl in declared_paths if not any(_is_within_declared(mp, decl) for mp in delivered_match)
        )
        scope_check = {
            "planSha256": plan_info["plan_sha256"],
            "declared": spec["declared"],
            "outOfScope": out_of_scope,
            "missingDeclared": missing_declared,
        }
        if out_of_scope:
            warnings.append(f"delivered file(s) outside {task_id}.files_modified: {out_of_scope}")

    receipt = {
        "schema": "swarm-delivery-manifest/v1",
        "task": task_id,
        "files": entries,
        "checks": check_list,
    }
    if note is not None:
        receipt["note"] = note
    if scope_check is not None:
        receipt["scopeCheck"] = scope_check

    if not dest.parent.exists():
        dest.parent.mkdir(parents=True, exist_ok=True)
    if not coordination._is_directory_no_symlink(dest.parent):
        raise ValueError("choose an existing receipt parent directory without filesystem links")
    data = (json.dumps(receipt, sort_keys=True, indent=2, ensure_ascii=False) + "\n").encode("utf-8")
    coordination._write_atomic(dest, data)
    receipt_sha256 = hashlib.sha256(data).hexdigest()
    return {
        "artifact": str(dest),
        "sha256": receipt_sha256,
        "fileCount": len(entries),
        "outOfScope": out_of_scope,
        "missingDeclared": missing_declared,
        "warnings": warnings,
    }


def _load_delivery_manifest(path):
    try:
        raw = coordination._read_regular_file(Path(path))
        data = json.loads(raw.decode("utf-8-sig"))
    except (OSError, UnicodeError, json.JSONDecodeError):
        return None
    if not isinstance(data, dict) or data.get("schema") != "swarm-delivery-manifest/v1":
        return None
    return data


def _verify_receipt(receipt_data, repo_root):
    root = _normalize_abs(repo_root)
    if not coordination._is_directory_no_symlink(root):
        raise ValueError(f"verify root must be an existing directory without filesystem links: {repo_root}")
    if not isinstance(receipt_data, dict) or receipt_data.get("schema") != "swarm-delivery-manifest/v1":
        raise ValueError("receipt must have schema 'swarm-delivery-manifest/v1'")
    files = receipt_data.get("files")
    if not isinstance(files, list):
        raise ValueError("receipt files must be a list")
    drifted = []
    missing = []
    for entry in files:
        if not isinstance(entry, dict):
            raise ValueError("each receipt file entry must be an object")
        rel_path = coordination._plain_string(entry.get("path"), "file path")
        expected_sha = coordination._digest(entry.get("sha256"))
        rel_obj = Path(rel_path)
        if rel_obj.is_absolute() or ".." in rel_obj.parts or ".." in PureWindowsPath(rel_path).parts:
            raise ValueError(f"invalid receipt file path: {rel_path}")
        if PureWindowsPath(rel_path).drive:
            raise ValueError(f"invalid receipt file path: {rel_path}")
        target = _normalize_abs(root / rel_path)
        if coordination._same_path(target, root) or not any(
            coordination._same_path(p, root) for p in target.parents
        ):
            raise ValueError(f"receipt file path escapes root: {rel_path}")
        if not os.path.lexists(target):
            missing.append(rel_path)
            continue
        if not coordination._is_directory_no_symlink(target.parent):
            drifted.append(rel_path)
            continue
        try:
            info = target.lstat()
        except OSError:
            missing.append(rel_path)
            continue
        if (
            stat.S_ISLNK(info.st_mode)
            or (getattr(info, "st_file_attributes", 0) & stat.FILE_ATTRIBUTE_REPARSE_POINT)
            or not stat.S_ISREG(info.st_mode)
        ):
            drifted.append(rel_path)
            continue
        _, actual_sha = _digest_regular_file(target)
        if actual_sha.lower() != expected_sha:
            drifted.append(rel_path)
    return {
        "ok": not drifted and not missing,
        "checked": len(files),
        "drifted": drifted,
        "missing": missing,
    }


def event_fields(args, *, artifact_path=None):
    fields = {"type": args.kind, "task": args.task}
    if args.kind == "assign":
        fields["to"] = args.to
        if args.reviewer:
            fields.update(requiresReview=True, reviewer=args.reviewer)
    elif args.kind == "depends":
        if args.task in args.on:
            raise ValueError("a task cannot depend on itself")
        fields["dependsOn"] = args.on
    else:
        target_artifact = artifact_path if artifact_path is not None else args.artifact
        fields.update(version=digest(target_artifact), text=args.text)
        if args.kind in ("approve", "changes"):
            fields["replyTo"] = args.submission
        if args.kind == "submit" and args.input:
            inputs = {}
            for item in args.input:
                task, sep, version = item.partition("=")
                if (not sep or not task.strip() or task in inputs
                        or not coordination.SHA256_RE.fullmatch(version)):
                    raise ValueError("each --input must be a distinct TASK=SHA256")
                inputs[task] = version.lower()
            fields["inputs"] = inputs
    return fields


def _unique_json_fields(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError(f"duplicate JSON key {key!r}")
        result[key] = value
    return result


def _sync_depends(manifest, state, plan_path):
    raw = plan_path.read_bytes()
    plan_sha256 = hashlib.sha256(raw).hexdigest()
    plan = json.loads(raw.decode("utf-8-sig"), object_pairs_hook=_unique_json_fields)
    if not isinstance(plan, dict):
        raise ValueError("plan must be a JSON object")
    plan_run = coordination._plain_string(plan.get("run"), "run")
    if plan_run != manifest.run:
        raise ValueError("plan and board run names differ")
    raw_tasks = plan.get("tasks")
    if not isinstance(raw_tasks, list) or not raw_tasks:
        raise ValueError("tasks must be a nonempty array")
    plan_tasks = {}
    for item in raw_tasks:
        if not isinstance(item, dict):
            raise ValueError("each plan task must be an object")
        task_id = coordination._plain_string(item.get("id"), "task id")
        if task_id in plan_tasks:
            raise ValueError(f"duplicate task {task_id!r}")
        raw_deps = item.get("depends_on", [])
        if not isinstance(raw_deps, list):
            raise ValueError(f"{task_id}.depends_on must be an array")
        deps = [coordination._plain_string(dep, "depends_on") for dep in raw_deps]
        if len(deps) != len(set(deps)):
            raise ValueError(f"{task_id}.depends_on contains a duplicate")
        if task_id in deps:
            raise ValueError("a task cannot depend on itself")
        plan_tasks[task_id] = sorted(deps)
    for task_id, deps in plan_tasks.items():
        unknown = set(deps) - set(plan_tasks)
        if unknown:
            raise ValueError(f"{task_id} depends on unknown tasks {sorted(unknown)}")
    sorter = TopologicalSorter(plan_tasks)
    try:
        sorter.prepare()
    except CycleError as exc:
        raise ValueError("dependency cycle: " + " -> ".join(exc.args[1])) from exc

    events = state["events"]
    id_counts = Counter(event["id"] for event in events)
    board_deps = defaultdict(set)
    for event in events:
        if id_counts[event["id"]] != 1 or event["type"] != "depends":
            continue
        raw_on = event["dependsOn"]
        board_deps[event["task"]].update({raw_on} if isinstance(raw_on, str) else set(raw_on))

    for task_id, deps in plan_tasks.items():
        extra = board_deps[task_id] - set(deps)
        if extra:
            raise ValueError(f"board dependency for {task_id!r} absent from plan: {sorted(extra)}")

    published = []
    skipped = []
    for task_id, deps in plan_tasks.items():
        existing_set = board_deps[task_id]
        if existing_set == set(deps):
            skipped.append(task_id)
            continue
        missing = sorted(set(deps) - existing_set)
        digest_input = json.dumps([task_id, missing], separators=(",", ":"), ensure_ascii=True)
        short_hash = hashlib.sha256(digest_input.encode("utf-8")).hexdigest()[:8]
        sanitized = re.sub(r"[^A-Za-z0-9_.-]+", "-", task_id).strip(".-_") or "task"
        sanitized = sanitized[:40]
        key = f"sync-{sanitized}-{short_hash}"
        event = member_mailbox.publish(
            manifest,
            key,
            {"type": "depends", "task": task_id, "dependsOn": missing},
        )
        published.append(event)
    return {"run": manifest.run, "plan_sha256": plan_sha256, "published": published, "skipped": skipped}


def _current_actor_with_hint(manifest, args):
    try:
        return member_mailbox.current_actor(manifest)
    except coordination.BoardError as exc:
        expected = None
        if args.kind in ("sync-depends", "assign", "assign-wave", "depends", "release"):
            expected = coordination.LEAD
        elif args.kind in ("submit", "approve", "changes") and getattr(args, "task", None):
            try:
                state = coordination.derive_state(manifest)
                task = next((t for t in state["tasks"] if t["id"] == args.task), None)
                if task:
                    expected = task["owner"] if args.kind == "submit" else task["reviewer"]
            except coordination.BoardError:
                pass
        if expected and expected in manifest.actors:
            raise coordination.BoardError(
                f"{exc}; expected actor {expected!r} outbox: {manifest.actors[expected]}"
            ) from exc
        raise


def _parse_task_actor_map(items, valid_tasks, valid_actors, label):
    mapping = {}
    for raw in items or []:
        task_id, sep, actor_name = raw.partition("=")
        task_id = task_id.strip()
        actor_name = actor_name.strip().removeprefix("@")
        if not sep or not task_id or not actor_name:
            raise ValueError(f"each {label} must be TASK=ACTOR")
        if task_id in mapping:
            raise ValueError(f"duplicate {label} entry for task {task_id!r}")
        if task_id not in valid_tasks:
            raise ValueError(f"{label} names unknown plan task: {task_id!r}")
        if actor_name == coordination.LEAD:
            raise ValueError("Lead is the coordinator and cannot be assigned as owner or reviewer")
        if actor_name not in valid_actors:
            raise ValueError(f"{label} names unknown actor: {actor_name!r}")
        mapping[task_id] = actor_name
    return mapping


def _assign_key(task_id):
    raw_key = f"{task_id}-assign"
    if coordination.ACTOR_NAME_RE.fullmatch(raw_key):
        return raw_key
    sanitized = re.sub(r"[^A-Za-z0-9_.-]+", "-", task_id).strip(".-_") or "task"
    short_hash = hashlib.sha256(task_id.encode("utf-8")).hexdigest()[:8]
    return f"{sanitized[:40]}-{short_hash}-assign"


def _assign_wave(manifest, args):
    plan_info = _load_plan(args.plan)
    if plan_info["run"] != manifest.run:
        raise ValueError("plan and board run names differ")
    waves = plan_info["waves"]
    if args.wave is not None:
        if args.wave < 1 or args.wave > len(waves):
            raise ValueError(f"--wave must be between 1 and {len(waves)}")
    actor_map = _parse_task_actor_map(args.actor, plan_info["tasks"], manifest.actors, "--actor")
    reviewer_map = _parse_task_actor_map(args.reviewer, plan_info["tasks"], manifest.actors, "--reviewer")

    initial_state = coordination.derive_state(manifest)
    rows = _evaluate_plan_state(plan_info, initial_state)
    existing_tasks = {t["id"]: t for t in initial_state["tasks"]}
    target_tasks = waves[args.wave - 1] if args.wave is not None else [tid for wave in waves for tid in wave]

    to_assign = []
    skipped = []
    for tid in target_tasks:
        row = rows[tid]
        if row["status"] != "ready" or tid in existing_tasks:
            skipped.append(tid)
            continue
        owner = actor_map.get(tid, tid)
        if owner == coordination.LEAD or owner not in manifest.actors:
            raise ValueError(
                f"task {tid!r} requires a valid non-Lead actor in manifest (got {owner!r}); "
                f"pass --actor {tid}=ACTOR"
            )
        reviewer = reviewer_map.get(tid)
        if plan_info["tasks"][tid]["requires_review"] and not reviewer:
            raise ValueError(f"task {tid!r} has requires_review: true; supply --reviewer {tid}=ACTOR")
        if reviewer == owner:
            raise ValueError(f"task {tid!r} reviewer {reviewer!r} must be independent of owner {owner!r}")
        to_assign.append((tid, owner, reviewer))

    synced = _sync_depends(manifest, initial_state, args.plan)

    assigned = []
    for tid, owner, reviewer in to_assign:
        fields = {"type": "assign", "task": tid, "to": owner}
        if reviewer:
            fields.update(requiresReview=True, reviewer=reviewer)
        assigned.append(member_mailbox.publish(manifest, _assign_key(tid), fields))

    return {
        "run": manifest.run,
        "plan_sha256": plan_info["plan_sha256"],
        "syncedDepends": synced,
        "assigned": assigned,
        "skipped": skipped,
    }


def publish(args):
    manifest = coordination.load_manifest(args.manifest)
    actor = _current_actor_with_hint(manifest, args)
    if args.kind == "sync-depends":
        if actor != coordination.LEAD:
            raise ValueError(f"only Lead can sync plan dependencies (outbox: {manifest.actors[coordination.LEAD]})")
        state = coordination.derive_state(manifest)
        return _sync_depends(manifest, state, args.plan)
    if args.kind == "assign-wave":
        if actor != coordination.LEAD:
            raise ValueError(f"only Lead can assign waves (outbox: {manifest.actors[coordination.LEAD]})")
        return _assign_wave(manifest, args)

    use_files = args.kind == "submit" and bool(getattr(args, "files", None))
    if args.kind == "submit" and not use_files:
        if getattr(args, "root", None) is not None or getattr(args, "receipt_out", None) is not None:
            raise ValueError("--root and --receipt-out require --files")
    if args.kind == "release" and getattr(args, "strict_verify", False) and not getattr(args, "verify_root", None):
        raise ValueError("--strict-verify requires --verify-root")

    state = coordination.derive_state(manifest)
    event_id = f"{actor}/{args.kind}/{args.id}"
    existing = next((event for event in state["events"] if event["id"] == event_id), None)
    task = next((t for t in state["tasks"] if t["id"] == args.task), None)

    pack_res = None
    if use_files:
        if not args.root or not args.receipt_out:
            raise ValueError("--files requires --root and --receipt-out")
        if args.input:
            seen_inputs = set()
            for item in args.input:
                dep_task, sep, dep_ver = item.partition("=")
                if (not sep or not dep_task.strip() or dep_task in seen_inputs
                        or not coordination.SHA256_RE.fullmatch(dep_ver)):
                    raise ValueError("each --input must be a distinct TASK=SHA256")
                seen_inputs.add(dep_task)
        if not existing:
            if task is None:
                raise ValueError("assign the task before publishing workflow events")
            if task["owner"] != actor:
                raise ValueError("only the assigned owner can submit")
        pack_res = pack_receipt(
            args.task,
            args.root,
            args.receipt_out,
            args.files,
            plan_path=args.plan,
            expected_run=manifest.run,
            checks=args.check,
            note=args.note,
        )
        fields = event_fields(args, artifact_path=Path(pack_res["artifact"]))
    else:
        fields = event_fields(args)

    if args.kind == "release":
        submission = args.submission or (existing or {}).get("replyTo") or (task or {}).get("submissionId")
        if submission:
            fields["replyTo"] = submission

    verification = None
    verify_warnings = []
    if args.kind == "release" and getattr(args, "verify_root", None) is not None:
        receipt_data = _load_delivery_manifest(args.artifact)
        if receipt_data is not None:
            verification = _verify_receipt(receipt_data, args.verify_root)
            if not verification["ok"]:
                msg = f"delivery verification drift: drifted={verification['drifted']}, missing={verification['missing']}"
                if args.strict_verify:
                    raise ValueError(msg)
                verify_warnings.append(msg)

    if existing:
        published_event = member_mailbox.publish(manifest, args.id, fields)  # Checks identical payload on retries.
    else:
        if args.kind == "assign":
            target_owner = args.to.removeprefix("@")
            target_reviewer = args.reviewer.removeprefix("@") if args.reviewer is not None else None
            if target_owner == coordination.LEAD or target_reviewer == coordination.LEAD:
                raise ValueError("Lead is the coordinator and cannot be assigned as owner or reviewer")
            if task and (task["owner"], task["reviewer"]) != (target_owner, args.reviewer):
                raise ValueError("task already assigned to a different owner or reviewer")
        elif args.kind != "depends":
            if task is None:
                raise ValueError("assign the task before publishing workflow events")
            if args.kind == "submit" and task["owner"] != actor:
                raise ValueError("only the assigned owner can submit")
            if args.kind in ("approve", "changes"):
                if (task["reviewer"] != actor or task["status"] != "submitted"
                        or task["version"] != fields["version"] or task["submissionId"] != args.submission):
                    msg = "review must address the current submission, artifact and assigned reviewer"
                    if (task["reviewer"] == actor and task["status"] == "submitted"
                            and task["submissionId"] == args.submission
                            and task["version"] != fields["version"]):
                        expected_short = (task["version"] or "")[:12]
                        msg += (
                            f" (--artifact SHA-256 mismatch: pass the submitted deliverable/receipt "
                            f"matching {expected_short}, not a separate review report)"
                        )
                    raise ValueError(msg)
            if args.kind == "release":
                required = "approved" if task["reviewer"] else "submitted"
                if (task["status"] != required or coordination.blocking_alerts(task["alerts"])
                        or task["version"] != fields["version"]
                        or task["submissionId"] != fields.get("replyTo")):
                    raise ValueError("release requires the accepted artifact and resolved Sentinel alerts")
        published_event = member_mailbox.publish(manifest, args.id, fields)

    if use_files:
        return {**published_event, "receipt": pack_res, "scopeWarnings": pack_res["warnings"]}
    if verification is not None:
        result = {**published_event, "verification": verification}
        if verify_warnings:
            result["warnings"] = verify_warnings
        return result
    return published_event


def _plan_progress(manifest_run, state, plan_path=None, live=None):
    if plan_path is not None:
        plan_info = _load_plan(plan_path)
        if plan_info["run"] != manifest_run:
            raise ValueError("plan and board run names differ")
        status_by_id = {t["id"]: t["status"] for t in state["tasks"]}
        total = len(plan_info["tasks"])
        released = sum(1 for tid in plan_info["tasks"] if status_by_id.get(tid) == "released")
        return {"released": released, "total": total}
    if live is not None:
        live_plan = live.get("plan")
        if isinstance(live_plan, str) and live_plan:
            try:
                plan_info = _load_plan(Path(live_plan))
                if plan_info["run"] == manifest_run:
                    status_by_id = {t["id"]: t["status"] for t in state["tasks"]}
                    total = len(plan_info["tasks"])
                    released = sum(1 for tid in plan_info["tasks"] if status_by_id.get(tid) == "released")
                    return {"released": released, "total": total}
            except (OSError, ValueError):
                return None
        if isinstance(live_plan, dict):
            if isinstance(live_plan.get("released"), int) and isinstance(live_plan.get("total"), int):
                return {"released": live_plan["released"], "total": live_plan["total"]}
            if isinstance(live_plan.get("tasks"), list):
                status_by_id = {t["id"]: t["status"] for t in state["tasks"]}
                task_ids = [t["id"] if isinstance(t, dict) else t for t in live_plan["tasks"]]
                return {
                    "released": sum(1 for tid in task_ids if status_by_id.get(tid) == "released"),
                    "total": len(task_ids),
                }
            if isinstance(live_plan.get("total"), int):
                return {
                    "released": sum(1 for t in state["tasks"] if t["status"] == "released"),
                    "total": live_plan["total"],
                }
    return None


def board_status(args):
    manifest = coordination.load_manifest(args.manifest)
    state = coordination.derive_state(manifest)
    live = coordination.probe_server(manifest)
    compact = bool(getattr(args, "compact", False))
    recent_arg = getattr(args, "recent", None)
    recent_limit = (5 if compact else 10) if recent_arg is None else recent_arg
    if recent_limit < 0:
        raise ValueError("--recent must be >= 0")

    if live is not None:
        panel_loaded = bool((live.get("uiGets") or 0) >= 1 and (live.get("statePolls") or 0) >= 1)
        if compact:
            server_info = {
                "running": True,
                "panelLoaded": panel_loaded,
                "url": live.get("url"),
                "eventCount": live.get("eventCount"),
            }
            if live.get("plan") is not None:
                server_info["plan"] = live["plan"]
        else:
            server_info = {
                "running": True,
                **live,
                "panelLoaded": panel_loaded,
            }
    else:
        server_info = {"running": False}

    task_filter = args.task
    actor_filter = args.actor

    tasks = state["tasks"]
    if task_filter:
        tasks = [t for t in tasks if t["id"] == task_filter]
    if actor_filter:
        tasks = [t for t in tasks if t["owner"] == actor_filter or t["reviewer"] == actor_filter]
    alerts = [{"task": t["id"], "status": t["status"], "alerts": t["alerts"]} for t in tasks if t["alerts"]]
    if compact:
        tasks = [{k: v for k, v in t.items() if v is not None} for t in tasks]

    receipts = state["receipts"]
    pending_messages = []
    for event in state["events"]:
        if receipts.get(event["id"]) != "pending":
            continue
        recipient = (event.get("to") or "").removeprefix("@")
        if task_filter and event["task"] != task_filter:
            continue
        if actor_filter and event["from"] != actor_filter and recipient != actor_filter:
            continue
        entry = {
            "id": event["id"],
            "type": event["type"],
            "from": event["from"],
            "to": recipient,
            "task": event["task"],
            "at": event["at"],
        }
        if args.include_text and event.get("text") is not None:
            entry["text"] = event["text"]
        pending_messages.append(entry)

    connections = state["connections"]
    if task_filter:
        task_events = {e["id"]: e for e in state["events"] if e["task"] == task_filter}
        board_latest = coordination._parse_utc(state["events"][-1]["at"]) if state["events"] else None
        filtered_connections = []
        for conn in connections:
            matching_ids = [eid for eid in conn["eventIds"] if eid in task_events]
            if not matching_ids:
                continue
            if len(matching_ids) == len(conn["eventIds"]):
                filtered_connections.append(conn)
            else:
                last_at = task_events[matching_ids[-1]]["at"]
                age = (board_latest - coordination._parse_utc(last_at)).total_seconds() if board_latest else 0.0
                filtered_connections.append({
                    **conn,
                    "timestamp": last_at,
                    "decay": max(0.0, 1.0 - age / 30.0),
                    "count": len(matching_ids),
                    "eventIds": matching_ids,
                })
        connections = filtered_connections
    if actor_filter:
        connections = [
            c for c in connections if c["fromAgentId"] == actor_filter or c["toAgentId"] == actor_filter
        ]

    matched_events = []
    for event in state["events"]:
        recipient = (event.get("to") or "").removeprefix("@")
        if task_filter and event["task"] != task_filter:
            continue
        if actor_filter and (
            event["from"] != actor_filter and recipient != actor_filter and event.get("reviewer") != actor_filter
        ):
            continue
        matched_events.append(event)

    preview_limit = 80 if compact else 120
    sliced_events = [] if recent_limit == 0 else matched_events[-recent_limit:]
    recent_events = []
    for event in sliced_events:
        summary = {
            "id": event["id"],
            "type": event["type"],
            "from": event["from"],
            "task": event["task"],
            "at": event["at"],
        }
        if event.get("to") is not None:
            summary["to"] = event["to"].removeprefix("@")
        if event.get("reviewer") is not None:
            summary["reviewer"] = event["reviewer"]
        if event.get("version") is not None:
            summary["version"] = event["version"]
        if event.get("replyTo") is not None:
            summary["replyTo"] = event["replyTo"]
        text = event.get("text")
        if text is not None:
            if args.include_text:
                summary["text"] = text
            else:
                summary["textPreview"] = text[:preview_limit] + ("..." if len(text) > preview_limit else "")
        recent_events.append(summary)

    progress = _plan_progress(manifest.run, state, plan_path=getattr(args, "plan", None), live=live)

    result = {
        "run": state["run"],
        "actors": state["actors"],
        "eventCount": len(state["events"]),
        "server": server_info,
        "tasks": tasks,
    }
    if not compact or alerts:
        result["alerts"] = alerts
    if not compact or pending_messages:
        result["pendingMessages"] = pending_messages
    if not compact or connections:
        result["connections"] = connections
    result["recentEvents"] = recent_events
    if progress is not None:
        result["progress"] = progress
    return result


def _parse_git_status_z(raw_bytes):
    tokens = raw_bytes.split(b"\0")
    idx = 0
    paths = []
    seen = set()
    while idx < len(tokens):
        entry = tokens[idx]
        idx += 1
        if not entry:
            continue
        text = entry.decode("utf-8", errors="surrogateescape")
        if len(text) < 4 or text[2] != " ":
            continue
        xy = text[:2]
        path1 = text[3:]
        if path1 not in seen:
            seen.add(path1)
            paths.append(path1)
        if "R" in xy or "C" in xy:
            if idx < len(tokens) and tokens[idx]:
                path2 = tokens[idx].decode("utf-8", errors="surrogateescape")
                idx += 1
                if path2 not in seen:
                    seen.add(path2)
                    paths.append(path2)
    return paths


def workspace_audit(args):
    manifest = coordination.load_manifest(args.manifest)
    state = coordination.derive_state(manifest)
    plan_info = _load_plan(args.plan)
    if plan_info["run"] != manifest.run:
        raise ValueError("plan and board run names differ")
    repo_root = _normalize_abs(args.root)
    if not coordination._is_directory_no_symlink(repo_root):
        raise ValueError(f"root must be an existing directory without filesystem links: {args.root}")

    receipt_map = {}
    for raw in args.receipt or []:
        task_id, sep, file_str = raw.partition("=")
        task_id = task_id.strip()
        file_str = file_str.strip()
        if not sep or not task_id or not file_str:
            raise ValueError("each --receipt must be TASK=FILE")
        if task_id not in plan_info["tasks"]:
            raise ValueError(f"--receipt names unknown plan task: {task_id!r}")
        if task_id in receipt_map:
            raise ValueError(f"duplicate --receipt for task {task_id!r}")
        receipt_map[task_id] = Path(file_str)

    proc = subprocess.run(
        ["git", "-c", "core.quotepath=false", "--no-optional-locks", "status", "--porcelain=v1", "-uall", "-z"],
        cwd=repo_root,
        capture_output=True,
        check=False,
    )
    if proc.returncode != 0:
        err = proc.stderr.decode("utf-8", errors="replace").strip()
        raise ValueError(f"git status failed in {repo_root}: {err}")

    dirty_paths = sorted(_parse_git_status_z(proc.stdout))
    rows = _evaluate_plan_state(plan_info, state)
    active_statuses = {"assigned", "submitted", "review", "release", "rework"}
    released_statuses = {"released"}

    active_tasks = {}
    released_tasks = {}
    blocked_or_unstarted = {}
    undeclared = []

    def _record(bucket, tid, status, rel_path):
        entry = bucket.setdefault(tid, {"status": status, "files": []})
        entry["files"].append(rel_path)

    for rel_path in dirty_paths:
        match_path = PureWindowsPath(rel_path)
        matched_tids = [
            tid for tid, spec in plan_info["tasks"].items()
            if _match_declared_path(match_path, spec["declared_paths"])
        ]
        if not matched_tids:
            undeclared.append(rel_path)
            continue
        active_hits = [tid for tid in matched_tids if rows[tid]["status"] in active_statuses]
        if active_hits:
            for tid in active_hits:
                _record(active_tasks, tid, rows[tid]["status"], rel_path)
            continue
        released_hits = [tid for tid in matched_tids if rows[tid]["status"] in released_statuses]
        if released_hits:
            for tid in released_hits:
                _record(released_tasks, tid, rows[tid]["status"], rel_path)
            continue
        for tid in matched_tids:
            _record(blocked_or_unstarted, tid, rows[tid]["status"], rel_path)

    receipt_results = {}
    warnings = []
    if blocked_or_unstarted:
        warnings.append(
            f"dirty workspace files belong to blocked or unstarted tasks: {sorted(blocked_or_unstarted)}"
        )
    if undeclared:
        warnings.append(f"dirty workspace files not declared in any plan task: {undeclared}")

    for tid, rpath in sorted(receipt_map.items()):
        receipt_data = _load_delivery_manifest(rpath)
        if receipt_data is None:
            raise ValueError(f"receipt for {tid!r} must be a valid swarm-delivery-manifest/v1 JSON file: {rpath}")
        if receipt_data.get("task") != tid:
            raise ValueError(f"receipt task {receipt_data.get('task')!r} does not match --receipt task {tid!r}")
        verification = _verify_receipt(receipt_data, repo_root)
        receipt_results[tid] = verification
        if not verification["ok"]:
            warnings.append(
                f"receipt drift for task {tid!r}: drifted={verification['drifted']}, missing={verification['missing']}"
            )

    return {
        "run": manifest.run,
        "plan_sha256": plan_info["plan_sha256"],
        "root": str(repo_root),
        "dirtyFiles": dirty_paths,
        "activeTasks": active_tasks,
        "releasedTasks": released_tasks,
        "blockedOrUnstarted": blocked_or_unstarted,
        "undeclared": undeclared,
        "receipts": receipt_results,
        "warnings": warnings,
    }


def _matches_expected_digest(candidate, expected_version):
    if not coordination._is_regular_file_no_symlink(candidate):
        return False
    try:
        return digest(candidate).lower() == expected_version
    except (OSError, ValueError):
        return False


def _resolve_submitted_artifact(manifest, board_task, task_id, receipt_dir):
    expected_version = (board_task.get("version") or "").lower() if board_task else ""
    default_receipts_dir = _normalize_abs(manifest.path).parent / "receipts"
    receipt_dir_abs = _normalize_abs(receipt_dir) if receipt_dir is not None else None
    owner_dir = (
        _normalize_abs(manifest.actors[board_task["owner"]])
        if board_task and board_task.get("owner") in manifest.actors
        else None
    )

    if not expected_version:
        reviewer_dir = (
            _normalize_abs(manifest.actors[board_task["reviewer"]])
            if board_task and board_task.get("reviewer") in manifest.actors
            else None
        )
        if receipt_dir_abs is not None and (
            reviewer_dir is None or not coordination._same_path(receipt_dir_abs, reviewer_dir)
        ):
            return str(receipt_dir_abs / f"{task_id}.json")
        return str(default_receipts_dir / f"{task_id}.json")

    search_dirs = []
    seen_dirs = set()
    for d in (receipt_dir_abs, default_receipts_dir, owner_dir):
        if d is None:
            continue
        dir_key = os.path.normcase(os.fspath(d))
        if dir_key not in seen_dirs:
            seen_dirs.add(dir_key)
            search_dirs.append(d)

    checked_files = set()
    for d in search_dirs:
        cand = _normalize_abs(d / f"{task_id}.json")
        file_key = os.path.normcase(os.fspath(cand))
        if file_key in checked_files:
            continue
        checked_files.add(file_key)
        if _matches_expected_digest(cand, expected_version):
            return str(cand)

    for d in search_dirs:
        if not coordination._is_directory_no_symlink(d):
            continue
        try:
            entries = sorted(d.iterdir(), key=lambda p: p.name)
        except OSError:
            continue
        for entry in entries:
            lower_name = entry.name.lower()
            if not lower_name.endswith(".json") or lower_name.startswith("mail-"):
                continue
            cand = _normalize_abs(entry)
            file_key = os.path.normcase(os.fspath(cand))
            if file_key in checked_files:
                continue
            checked_files.add(file_key)
            if _matches_expected_digest(cand, expected_version):
                return str(cand)

    return "<SUBMITTED_ARTIFACT>"


def generate_brief(args):
    manifest = coordination.load_manifest(args.manifest)
    state = coordination.derive_state(manifest)
    plan_info = _load_plan(args.plan, require_verify=True)
    if plan_info["run"] != manifest.run:
        raise ValueError("plan and board run names differ")
    rows = _evaluate_plan_state(plan_info, state)
    existing_tasks = {t["id"]: t for t in state["tasks"]}
    existing_ids = {e["id"] for e in state["events"]}

    if args.task:
        if args.task not in plan_info["tasks"]:
            raise ValueError(f"task {args.task!r} not found in plan")
        selected = [args.task]
    elif args.role == "implementer":
        selected = [
            tid for wave in plan_info["waves"] for tid in wave
            if rows[tid]["status"] in ("ready", "assigned")
        ]
    else:
        selected = [
            tid for wave in plan_info["waves"] for tid in wave
            if rows[tid]["status"] == "review"
        ]

    run_py = _normalize_abs(Path(__file__))
    manifest_abs = _normalize_abs(manifest.path)
    plan_abs = _normalize_abs(args.plan)
    root_abs = _normalize_abs(args.root) if args.root else _normalize_abs(Path.cwd())
    cli_receipt_dir = _normalize_abs(args.receipt_dir) if args.receipt_dir else None
    receipt_dir = cli_receipt_dir if cli_receipt_dir is not None else (manifest_abs.parent / "receipts")
    contracts_abs = _normalize_abs(args.contracts) if args.contracts else None
    hygiene = (
        "AGENTS.md is already in context -- do not re-read it; "
        "do not read swarm SKILL/docs or poll empty member_mailbox.py inbox on native-messaging hosts; "
        "on Windows keep default PowerShell (never pass shell='bash'); "
        "read files in targeted slices, never raw-dump huge files or >32KB command lines."
    )

    briefs = []
    for tid in selected:
        spec = plan_info["tasks"][tid]
        board_task = existing_tasks.get(tid)
        inputs = {
            dep: rows[dep]["version"]
            for dep in spec["depends_on"]
            if rows[dep]["status"] == "released" and rows[dep].get("version")
        }
        inputs_flags = " ".join(f'--input "{dep}={sha}"' for dep, sha in sorted(inputs.items()))
        inputs_line = ", ".join(f"{dep}={sha}" for dep, sha in sorted(inputs.items())) or "none"
        files_list = spec["declared"]
        files_line = ", ".join(files_list) if files_list else "(none)"
        receipt_abs = receipt_dir / f"{tid}.json"

        if args.role == "implementer":
            actor_name = board_task["owner"] if board_task else tid
            workdir = str(manifest.actors[actor_name]) if actor_name in manifest.actors else "<outbox>"
            submit_count = sum(
                1 for e in state["events"]
                if e["task"] == tid and e["type"] == "submit"
            )
            n = submit_count + 1
            while f"{actor_name}/submit/{tid}-v{n}" in existing_ids:
                n += 1
            key_hint = f"{tid}-v{n}"
            files_arg = " ".join(f'"{f}"' for f in files_list) if files_list else '"<FILE>"'
            cmd_parts = [
                f'python -B "{run_py}" publish --manifest "{manifest_abs}" submit',
                f'--task "{tid}" --id "{key_hint}"',
                f'--files {files_arg} --root "{root_abs}" --receipt-out "{receipt_abs}" --plan "{plan_abs}"',
            ]
            if inputs_flags:
                cmd_parts.append(inputs_flags)
            cmd_parts.append('--text "<summary + verify evidence>"')
            command_str = " ".join(cmd_parts)
            lines = [
                f"Task: {tid} | Actor: {actor_name} | Role: implementer",
                f"Workdir (outbox cwd): {workdir}",
                f"Files: {files_line}",
                f"Verify: {spec['verify']}",
                f"Inputs: {inputs_line}",
            ]
            if contracts_abs is not None:
                lines.append(f"Contracts: {contracts_abs}")
            lines.extend([
                f"Submit command (run from workdir): {command_str}",
                f"Hygiene: {hygiene}",
            ])
        else:
            actor_name = (board_task["reviewer"] if board_task and board_task.get("reviewer") else "<reviewer>")
            workdir = str(manifest.actors[actor_name]) if actor_name in manifest.actors else "<outbox>"
            submission_id = (board_task.get("submissionId") if board_task else None) or "<SUBMISSION_ID>"
            expected_version = (board_task.get("version") if board_task else None) or "<none>"
            artifact_display = _resolve_submitted_artifact(manifest, board_task, tid, cli_receipt_dir)
            review_count = sum(
                1 for e in state["events"]
                if e["task"] == tid and e["type"] in ("approve", "changes")
            )
            n = review_count + 1
            while (f"{actor_name}/approve/{tid}-r{n}" in existing_ids
                   or f"{actor_name}/changes/{tid}-r{n}" in existing_ids):
                n += 1
            rev_key_hint = f"{tid}-r{n}"
            approve_cmd = (
                f'python -B "{run_py}" publish --manifest "{manifest_abs}" approve '
                f'--task "{tid}" --id "{rev_key_hint}" --submission "{submission_id}" '
                f'--artifact "{artifact_display}" --text "<verdict + check evidence>"'
            )
            changes_cmd = (
                f'python -B "{run_py}" publish --manifest "{manifest_abs}" changes '
                f'--task "{tid}" --id "{rev_key_hint}" --submission "{submission_id}" '
                f'--artifact "{artifact_display}" --text "<failed check + requested fix>"'
            )
            command_str = f"{approve_cmd}\n{changes_cmd}"
            lines = [
                f"Task: {tid} | Actor: {actor_name} | Role: reviewer",
                f"Workdir (outbox cwd): {workdir}",
                f"Files: {files_line}",
                f"Verify: {spec['verify']}",
                f"Inputs: {inputs_line}",
                f"Submission: {submission_id} | Version: {expected_version} | Submitted artifact (--artifact): {artifact_display}",
            ]
            if contracts_abs is not None:
                lines.append(f"Contracts: {contracts_abs}")
            lines.extend([
                "Review artifact note: pass the submitted artifact/receipt above to --artifact (must match Version SHA-256); do not pass a separate review report JSON to --artifact, and keep temporary probe scripts outside your outbox.",
                "Review commands (run from workdir):",
                approve_cmd,
                changes_cmd,
                f"Hygiene: {hygiene}",
            ])

        entry = {
            "task": tid,
            "actor": actor_name,
            "workdir": workdir,
            "files_modified": files_list,
            "verify": spec["verify"],
            "inputs": inputs,
            "command": command_str,
            "contracts": str(contracts_abs) if contracts_abs is not None else None,
            "text": "\n".join(lines),
        }
        if args.role == "reviewer":
            entry["version"] = board_task.get("version") if board_task else None
            entry["submittedArtifact"] = artifact_display
        briefs.append(entry)

    if args.format == "text":
        if not briefs:
            return f"No {args.role} tasks ready."
        return "\n\n---\n\n".join(item["text"] for item in briefs)
    return {
        "run": manifest.run,
        "plan_sha256": plan_info["plan_sha256"],
        "role": args.role,
        "briefs": briefs,
    }


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    init = commands.add_parser("init")
    init.add_argument("directory", type=Path)
    init.add_argument("--name", required=True)
    init.add_argument("--member", action="append", default=[], metavar="NAME[=EXISTING_OUTBOX]")

    status = commands.add_parser("status", help="inspect board state, alerts, pending mail and server health")
    status.add_argument("--manifest", type=Path, required=True)
    status.add_argument("--task", help="filter to one task id")
    status.add_argument("--actor", help="filter to one actor name")
    status.add_argument("--include-text", action="store_true", help="include full text on pending/recent events")
    status.add_argument("--compact", action="store_true", help="omit empty sections and trim verbose status fields")
    status.add_argument("--recent", type=int, help="number of recent events to include")
    status.add_argument("--plan", type=Path, help="plan.json for released/total progress summary")

    pack = commands.add_parser("pack", help="pack a deterministic swarm-delivery-manifest/v1 receipt")
    pack.add_argument("--task", required=True)
    pack.add_argument("--root", required=True, type=Path)
    pack.add_argument("--out", required=True, type=Path)
    pack.add_argument("--file", action="append", required=True, dest="files", metavar="PATH")
    pack.add_argument("--plan", type=Path)
    pack.add_argument("--check", action="append", default=[], metavar="CMD_RESULT")
    pack.add_argument("--note")

    audit = commands.add_parser("audit", help="read-only workspace dirty file and receipt audit")
    audit.add_argument("--plan", required=True, type=Path)
    audit.add_argument("--manifest", required=True, type=Path)
    audit.add_argument("--root", required=True, type=Path)
    audit.add_argument("--receipt", action="append", default=[], metavar="TASK=FILE")

    brief = commands.add_parser("brief", help="generate ultra-compact task briefs from plan and board state")
    brief.add_argument("--manifest", required=True, type=Path)
    brief.add_argument("--plan", required=True, type=Path)
    brief_target = brief.add_mutually_exclusive_group(required=True)
    brief_target.add_argument("--task")
    brief_target.add_argument("--ready", action="store_true")
    brief.add_argument("--root", type=Path)
    brief.add_argument("--receipt-dir", type=Path)
    brief.add_argument("--role", choices=("implementer", "reviewer"), default="implementer")
    brief.add_argument("--contracts", type=Path)
    brief.add_argument("--format", choices=("text", "json"), default="text")

    pub = commands.add_parser("publish")
    pub.add_argument("--manifest", type=Path)
    kinds = pub.add_subparsers(dest="kind", required=True)
    for kind in ("assign", "depends", "submit", "changes", "approve", "release"):
        item = kinds.add_parser(kind)
        item.add_argument("--manifest", type=Path, default=argparse.SUPPRESS)
        item.add_argument("--task", required=True)
        item.add_argument("--id", required=True, help="stable key for this occurrence and retries")
        if kind == "assign":
            item.add_argument("--to", required=True)
            item.add_argument("--reviewer")
        elif kind == "depends":
            item.add_argument("--on", nargs="+", required=True)
        else:
            if kind == "submit":
                source_group = item.add_mutually_exclusive_group(required=True)
                source_group.add_argument("--artifact", type=Path)
                source_group.add_argument("--files", nargs="+", metavar="PATH")
                item.add_argument("--root", type=Path)
                item.add_argument("--receipt-out", type=Path)
                item.add_argument("--plan", type=Path)
                item.add_argument("--check", action="append", default=[], metavar="CMD_RESULT")
                item.add_argument("--note")
                item.add_argument("--input", action="append", metavar="TASK=SHA256")
            else:
                item.add_argument("--artifact", required=True, type=Path)
            item.add_argument("--text", required=True, help="evidence, check result or requested fix")
            if kind in ("approve", "changes"):
                item.add_argument("--submission", required=True, help="exact submit event id")
            if kind == "release":
                item.add_argument("--submission", help="pin a specific effective submission")
                item.add_argument("--verify-root", type=Path)
                item.add_argument("--strict-verify", action="store_true")
    sync_depends = kinds.add_parser("sync-depends", help="mirror plan.json depends_on edges as Lead")
    sync_depends.add_argument("--plan", required=True, type=Path)
    sync_depends.add_argument("--manifest", type=Path, default=argparse.SUPPRESS)

    assign_wave = kinds.add_parser("assign-wave", help="sync depends and assign ready plan tasks as Lead")
    assign_wave.add_argument("--plan", required=True, type=Path)
    assign_wave.add_argument("--wave", type=int)
    assign_wave.add_argument("--actor", action="append", default=[], metavar="TASK=ACTOR")
    assign_wave.add_argument("--reviewer", action="append", default=[], metavar="TASK=REVIEWER")
    assign_wave.add_argument("--manifest", type=Path, default=argparse.SUPPRESS)

    args = parser.parse_args(argv)
    if args.command == "publish" and not getattr(args, "manifest", None):
        pub.error("the following arguments are required: --manifest")
    try:
        if args.command == "init":
            result = initialize(args.directory, args.name, args.member)
        elif args.command == "status":
            result = board_status(args)
        elif args.command == "pack":
            result = pack_receipt(
                args.task,
                args.root,
                args.out,
                args.files,
                plan_path=args.plan,
                checks=args.check,
                note=args.note,
            )
        elif args.command == "audit":
            result = workspace_audit(args)
        elif args.command == "brief":
            result = generate_brief(args)
            if args.format == "text":
                print(result)
                return
        else:
            result = publish(args)
    except (OSError, ValueError, coordination.BoardError) as error:
        parser.exit(1, f"{error}\n")
    print(json.dumps(result, ensure_ascii=True))


if __name__ == "__main__":
    main()
