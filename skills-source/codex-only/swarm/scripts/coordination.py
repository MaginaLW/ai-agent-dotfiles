#!/usr/bin/env python3
"""A small, read-only coordination board for local subagent development.

Actors publish append-only JSON event files in their own directories.  This
program never changes those directories: every API request replays the selected
directories and derives the current task state from the event stream.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import shutil
import stat
import sys

sys.dont_write_bytecode = True
import tempfile
import threading
import urllib.error
import urllib.request
from collections import Counter, defaultdict
from dataclasses import dataclass, field
from datetime import datetime, timezone
from graphlib import CycleError, TopologicalSorter
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from itertools import combinations
from pathlib import Path, PureWindowsPath
from typing import Any, Iterable
from urllib.parse import urlsplit


EVENT_TYPES = frozenset(
    {
        "assign",
        "message",
        "reply",
        "ack",
        "submit",
        "changes",
        "approve",
        "release",
        "depends",
    }
)
COMMUNICATION_TYPES = frozenset({"message", "reply", "ack"})
WORKFLOW_TYPES = frozenset({"assign", "submit", "changes", "approve", "release"})
MAX_EVENT_BYTES = 2 * 1024 * 1024
ACTOR_NAME_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_.-]*$")
SHA256_RE = re.compile(r"^[0-9a-fA-F]{64}$")
LEAD = "Lead"
SERVER_INFO_FILENAME = "board-server.json"
LOOPBACK_URL_RE = re.compile(r"^http://127\.0\.0\.1:([1-9][0-9]{0,4})/$")


class BoardError(Exception):
    """An expected board or manifest error."""


@dataclass(frozen=True)
class Manifest:
    """A validated manifest and its explicitly selected event directories."""

    path: Path
    run: str
    actors: dict[str, Path]


@dataclass
class TaskState:
    owner: str
    reviewer: str | None
    version: str | None = None
    status: str = "assigned"
    approved_version: str | None = None
    submission_id: str | None = None
    release_id: str | None = None
    inputs_by_version: dict[str, set[tuple[tuple[str, str], ...]]] = field(default_factory=dict)
    current_inputs: tuple[tuple[str, str], ...] = ()
    alerts: set[str] = field(default_factory=set)


def _plain_string(value: Any, field: str) -> str:
    if not isinstance(value, str) or not value or value != value.strip():
        raise ValueError(f"{field} must be a non-empty, trimmed string")
    if any(ord(char) < 0x20 for char in value):
        raise ValueError(f"{field} contains a control character")
    return value


def _absolute_directory(value: Any) -> Path:
    if not isinstance(value, str) or not value:
        raise ValueError("actor directory must be a non-empty string")
    path = Path(value)
    if not path.is_absolute():
        raise ValueError(f"actor directory is not absolute: {value}")
    return Path(os.path.abspath(os.path.normpath(os.fspath(path))))


def _same_path(left: Path, right: Path) -> bool:
    return os.path.normcase(os.fspath(left)) == os.path.normcase(os.fspath(right))


def _is_directory_no_symlink(path: Path) -> bool:
    try:
        chain = (path, *path.parents)
        for component in chain:
            info = component.lstat()
            if stat.S_ISLNK(info.st_mode) or getattr(info, "st_file_attributes", 0) & stat.FILE_ATTRIBUTE_REPARSE_POINT:
                return False
        mode = path.lstat().st_mode
    except OSError:
        return False
    return stat.S_ISDIR(mode) and not stat.S_ISLNK(mode)


def _normalize_path(path: Path | str) -> Path:
    raw = os.fspath(Path(path))
    if not raw or not raw.strip():
        raise BoardError("plan path must not be empty")
    return Path(os.path.abspath(os.path.normpath(raw)))


def _is_regular_file_no_symlink(path: Path) -> bool:
    try:
        chain = (path, *path.parents)
        for component in chain:
            info = component.lstat()
            if stat.S_ISLNK(info.st_mode) or getattr(info, "st_file_attributes", 0) & stat.FILE_ATTRIBUTE_REPARSE_POINT:
                return False
        mode = path.lstat().st_mode
    except OSError:
        return False
    return stat.S_ISREG(mode) and not stat.S_ISLNK(mode)


def _prepare_plan_path(path: Path | str, *, require_exists: bool) -> Path:
    normalized = _normalize_path(path)
    if require_exists:
        if not _is_regular_file_no_symlink(normalized):
            raise BoardError(f"plan is not a real regular file: {normalized}")
        return normalized
    for component in (normalized, *normalized.parents):
        try:
            info = component.lstat()
        except FileNotFoundError:
            continue
        except OSError as exc:
            raise BoardError(f"cannot inspect plan path {normalized}: {exc}") from exc
        if stat.S_ISLNK(info.st_mode) or getattr(info, "st_file_attributes", 0) & stat.FILE_ATTRIBUTE_REPARSE_POINT:
            raise BoardError(f"plan path must not traverse symlinks: {normalized}")
    try:
        mode = normalized.lstat().st_mode
        if not stat.S_ISREG(mode):
            raise BoardError(f"plan is not a regular file: {normalized}")
    except FileNotFoundError:
        pass
    return normalized


def load_manifest(path: Path | str) -> Manifest:
    """Load and validate a manifest without following actor-directory symlinks."""

    manifest_path = Path(path)
    try:
        data = json.loads(manifest_path.read_text(encoding="utf-8-sig"))
    except (OSError, UnicodeError, json.JSONDecodeError) as exc:
        raise BoardError(f"cannot read manifest {manifest_path}: {exc}") from exc

    if not isinstance(data, dict):
        raise BoardError("manifest must be a JSON object")
    run = data.get("run")
    try:
        run = _plain_string(run, "run")
    except ValueError as exc:
        raise BoardError(str(exc)) from exc

    raw_actors = data.get("actors")
    if not isinstance(raw_actors, dict) or not raw_actors:
        raise BoardError("manifest actors must be a non-empty object")
    if LEAD not in raw_actors:
        raise BoardError(f"manifest actors must include {LEAD}")

    actors: dict[str, Path] = {}
    seen_paths: list[Path] = []
    for name, value in raw_actors.items():
        try:
            plain_name = _plain_string(name, "actor name")
        except ValueError as exc:
            raise BoardError(str(exc)) from exc
        if not ACTOR_NAME_RE.fullmatch(plain_name):
            raise BoardError(f"invalid actor name: {name!r}")
        try:
            directory = _absolute_directory(value)
        except ValueError as exc:
            raise BoardError(str(exc)) from exc
        if not _is_directory_no_symlink(directory):
            raise BoardError(f"actor directory is not a real directory: {directory}")
        if any(_same_path(directory, old) for old in seen_paths):
            raise BoardError(f"actor directories must be unique: {directory}")
        # Nested selected directories would make one event observable under two
        # actor identities.  Sibling event directories are the supported layout.
        for old in seen_paths:
            if directory in old.parents or old in directory.parents:
                raise BoardError(
                    "actor directories must not contain another actor directory: "
                    f"{old} and {directory}"
                )
        actors[plain_name] = directory
        seen_paths.append(directory)

    return Manifest(manifest_path.absolute(), run, actors)


def _parse_utc(value: Any) -> datetime:
    if not isinstance(value, str) or not value:
        raise ValueError("at must be a UTC ISO-8601 string")
    try:
        parsed = datetime.fromisoformat(value[:-1] + "+00:00" if value.endswith("Z") else value)
    except ValueError as exc:
        raise ValueError("at must be a UTC ISO-8601 string") from exc
    if parsed.tzinfo is None or parsed.utcoffset() != timezone.utc.utcoffset(parsed):
        raise ValueError("at must be in UTC")
    return parsed.astimezone(timezone.utc)


def _actor_reference(value: Any, actors: dict[str, Path], field: str) -> str:
    plain = _plain_string(value, field)
    if plain.startswith("@"):
        plain = plain[1:]
    if plain not in actors:
        raise ValueError(f"{field} names an unknown actor")
    return plain


def _digest(value: Any) -> str:
    plain = _plain_string(value, "version")
    if not SHA256_RE.fullmatch(plain):
        raise ValueError("version must be a 64-character SHA-256 digest")
    return plain.lower()


def _dependencies(value: Any) -> list[str]:
    if isinstance(value, str):
        values: list[Any] = [value]
    elif isinstance(value, list):
        values = value
    else:
        raise ValueError("dependsOn must be a task id or list of task ids")
    if not values:
        raise ValueError("dependsOn must not be empty")
    return [_plain_string(item, "dependsOn item") for item in values]


def _validate_event(
    value: Any,
    *,
    run: str,
    actor: str,
    actors: dict[str, Path],
) -> dict[str, Any]:
    if not isinstance(value, dict):
        raise ValueError("event must be a JSON object")
    event = value
    _plain_string(event.get("id"), "id")
    if event.get("run") != run:
        raise ValueError("event run does not match the manifest")
    if event.get("from") != actor:
        raise ValueError("event from does not match its actor directory")
    event_type = _plain_string(event.get("type"), "type")
    if event_type == "question":
        event_type = "message"
        event = {**event, "type": event_type, "sourceType": "question"}
    if event_type not in EVENT_TYPES:
        raise ValueError(f"unsupported event type: {event_type}")
    _plain_string(event.get("task"), "task")
    _parse_utc(event.get("at"))

    if event.get("replyTo") is not None:
        _plain_string(event["replyTo"], "replyTo")
    if event.get("text") is not None and not isinstance(event["text"], str):
        raise ValueError("text must be a string")
    if "requiresReview" in event and not isinstance(event["requiresReview"], bool):
        raise ValueError("requiresReview must be boolean")

    version: str | None = None
    if "version" in event and event["version"] is not None:
        version = _digest(event["version"])

    if "to" in event and event["to"] is not None:
        _actor_reference(event.get("to"), actors, "to")

    if event_type == "assign":
        if actor != LEAD:
            raise ValueError("only Lead can assign")
        owner = _actor_reference(event.get("to"), actors, "to")
        reviewer = event.get("reviewer")
        if reviewer is None and event.get("requiresReview", False):
            raise ValueError("reviewer must be named when review is required")
        if reviewer is not None and (not isinstance(reviewer, str) or reviewer not in actors):
            raise ValueError("reviewer must be a plain known actor name")
        if owner == LEAD or reviewer == LEAD:
            raise ValueError(
                "Lead is the coordinator and cannot be assigned as owner or reviewer "
                "(owner and reviewer must be plain executors)"
            )
        if reviewer == owner:
            raise ValueError("reviewer must be independent of the owner")
    elif event_type in COMMUNICATION_TYPES:
        _actor_reference(event.get("to"), actors, "to")
    elif event_type == "depends":
        if actor != LEAD:
            raise ValueError("only Lead can register a task dependency")
        _dependencies(event.get("dependsOn"))
    elif event_type in {"submit", "changes", "approve", "release"}:
        if version is None:
            raise ValueError(f"{event_type} requires version")
        if event_type == "submit" and "inputs" in event:
            if not isinstance(event["inputs"], dict):
                raise ValueError("submit inputs must map task ids to SHA-256 digests")
            for dependency, input_version in event["inputs"].items():
                _plain_string(dependency, "input task id")
                _digest(input_version)
        if event_type == "release" and actor != LEAD:
            raise ValueError("only Lead can release")
        if event_type == "submit" and actor == LEAD:
            raise ValueError("Lead cannot submit an implementation")
    else:  # pragma: no cover - the type set above makes this unreachable.
        raise ValueError(f"unsupported event type: {event_type}")

    if "reviewer" in event and event["reviewer"] is not None and event_type != "assign":
        raise ValueError("reviewer is only valid on assign events")
    if "dependsOn" in event and event["dependsOn"] is not None and event_type != "depends":
        raise ValueError("dependsOn is only valid on depends events")
    return event


def _read_regular_file(path: Path) -> bytes:
    """Read a direct regular file without accepting a symlink substitute."""

    flags = os.O_RDONLY | getattr(os, "O_BINARY", 0)
    nofollow = getattr(os, "O_NOFOLLOW", 0)
    if nofollow:
        flags |= nofollow
    try:
        fd = os.open(path, flags)
        try:
            info = os.fstat(fd)
            if not stat.S_ISREG(info.st_mode):
                raise OSError("not a regular file")
            if info.st_size > MAX_EVENT_BYTES:
                raise OSError("event file is too large")
            chunks: list[bytes] = []
            remaining = MAX_EVENT_BYTES
            while True:
                chunk = os.read(fd, min(65536, remaining + 1))
                if not chunk:
                    break
                chunks.append(chunk)
                remaining -= len(chunk)
                if remaining < 0:
                    raise OSError("event file is too large")
            return b"".join(chunks)
        finally:
            os.close(fd)
    except OSError as exc:
        raise OSError(f"cannot read regular file {path}: {exc}") from exc


def _event_sort_key(event: dict[str, Any]) -> tuple[Any, ...]:
    return (
        _parse_utc(event["at"]).timestamp(),
        event["id"],
        event["from"],
        event["type"],
        event["task"],
        json.dumps(event, sort_keys=True, separators=(",", ":")),
    )


def collect_events(manifest: Manifest) -> list[dict[str, Any]]:
    """Collect valid events from direct files in the selected actor dirs."""

    events: list[dict[str, Any]] = []
    for actor, directory in manifest.actors.items():
        if not _is_directory_no_symlink(directory):
            raise BoardError(f"actor directory is unavailable: {actor}")
        try:
            entries = list(os.scandir(directory))
        except OSError as exc:
            raise BoardError(f"cannot scan actor directory {directory}: {exc}") from exc
        for entry in sorted(entries, key=lambda item: item.name):
            try:
                if not entry.name.endswith(".json") or entry.is_symlink() or not entry.is_file(follow_symlinks=False):
                    continue
                raw = _read_regular_file(Path(entry.path))
                value = json.loads(raw.decode("utf-8-sig"))
                event = _validate_event(
                    value, run=manifest.run, actor=actor, actors=manifest.actors
                )
            except (OSError, UnicodeError, json.JSONDecodeError, ValueError):
                # A partially written or invalid file is not an event.  The
                # publishers' atomic final names make this race very small.
                continue
            events.append(event)
    events.sort(key=_event_sort_key)
    return events


def _task_node(task: str) -> str:
    return f"task:{task}"


def _addressed_mail(event: dict, reader: str) -> bool:
    """Adapted from herdr_team/store.py:is_member_mail (Apache-2.0)."""
    if event["type"] not in {"message", "reply"} or event["from"] == reader:
        return False
    # The coordination board names exactly one recipient and accepts @Name.
    return event["to"].removeprefix("@") == reader


def _unique_events(events: list[dict]) -> dict[str, dict]:
    counts = Counter(event["id"] for event in events)
    return {event["id"]: event for event in events if counts[event["id"]] == 1}


def _matches_receipt(receipt: dict, original: dict) -> bool:
    return (
        receipt["type"] in {"ack", "reply"}
        and _addressed_mail(original, receipt["from"])
        and receipt["to"].removeprefix("@") == original["from"]
        and receipt["task"] == original["task"]
    )


def delivery_receipts(events: list[dict]) -> dict[str, str]:
    """Derive receipt state for each unambiguous, addressed message or reply."""
    unique = _unique_events(events)
    states = {
        event_id: "pending"
        for event_id, event in unique.items()
        if event["type"] in {"message", "reply"} and event["to"].removeprefix("@") != event["from"]
    }
    for receipt in unique.values():
        target = receipt.get("replyTo")
        if target not in states or not _matches_receipt(receipt, unique[target]):
            continue
        if receipt["type"] == "reply":
            states[target] = "replied"
        elif states[target] == "pending":
            states[target] = "acknowledged"
    return states


def _edges(events: Iterable[dict[str, Any]]) -> list[dict[str, str]]:
    edges: list[dict[str, str]] = []
    for event in events:
        event_type = event["type"]
        if event_type in COMMUNICATION_TYPES:
            to = event["to"]
            target = to[1:] if isinstance(to, str) and to.startswith("@") else to
            edges.append(
                {
                    "from": event["from"],
                    "to": target,
                    "type": event_type,
                    "eventId": event["id"],
                }
            )
        elif event_type in WORKFLOW_TYPES:
            edges.append(
                {
                    "from": event["from"],
                    "to": _task_node(event["task"]),
                    "type": event_type,
                    "eventId": event["id"],
                }
            )
        elif event_type == "depends":
            for dependency in _dependencies(event.get("dependsOn")):
                edges.append(
                    {
                        "from": _task_node(event["task"]),
                        "to": _task_node(dependency),
                        "type": event_type,
                        "eventId": event["id"],
                    }
                )
    return edges


def _connections(events: list[dict[str, Any]]) -> list[dict[str, Any]]:
    """Aggregate unambiguous receipts in replay order, one link per direction.

    The five Connection fields are compatible with jlee056/agent-mission-control
    (packages/simulation-engine/src/state/world-state.ts). Its visual reducer
    fades activity over 30 seconds of event time. Keep faded links for history.
    """
    pairs: dict[tuple[str, str], list[dict[str, Any]]] = defaultdict(list)
    for event in events:
        if event["type"] in COMMUNICATION_TYPES:
            pairs[(event["from"], event["to"].removeprefix("@"))].append(event)
    connections = []
    for (sender, recipient), messages in pairs.items():
        last = messages[-1]["at"]
        age = (_parse_utc(events[-1]["at"]) - _parse_utc(last)).total_seconds()
        connections.append({
            "id": f"{sender}->{recipient}",
            "fromAgentId": sender,
            "toAgentId": recipient,
            "timestamp": last,
            "decay": max(0.0, 1.0 - age / 30.0),
            "count": len(messages),
            "eventIds": [message["id"] for message in messages],
        })
    return connections


def _apply_effective_event(task: TaskState, event: dict[str, Any]) -> None:
    event_type = event["type"]
    actor = event["from"]
    version = _digest(event["version"]) if event.get("version") is not None else None

    if event_type == "submit":
        inputs = tuple(sorted((key, value.lower()) for key, value in event.get("inputs", {}).items()))
        if actor == task.owner and (version != task.version or inputs != task.current_inputs):
            task.inputs_by_version.setdefault(version, set()).add(inputs)
            task.current_inputs = inputs
            task.version = version
            task.status = "submitted"
            task.approved_version = None
            task.submission_id = event["id"]
            task.release_id = None
        return

    if event_type not in {"changes", "approve", "release"}:
        return

    # A digest used for different prerequisite versions no longer identifies
    # the reviewed submission. Bind both review and release to its event ID.
    if len(task.inputs_by_version.get(version, ())) > 1 and event.get("replyTo") != task.submission_id:
        if actor == task.reviewer and event_type in {"changes", "approve"} and task.status not in {"approved", "released"}:
            task.alerts.add("stale review")
        return

    if event_type == "release":
        if (
            actor == LEAD
            and version == task.version
            and ((task.status == "approved" and task.approved_version == version)
                 or (task.reviewer is None and task.status == "submitted"))
        ):
            task.status = "released"
            task.release_id = event["id"]
        return

    if actor != task.reviewer or task.status != "submitted":
        if actor == task.reviewer and version != task.version and task.status not in {"approved", "released"}:
            task.alerts.add("stale review")
        return

    if version != task.version:
        task.alerts.add("stale review")
        return

    if event_type == "changes":
        task.alerts.discard("stale review")
        task.status = "returned"
    else:
        task.alerts.discard("stale review")
        task.status = "approved"
        task.approved_version = version


def is_blocking_alert(alert: str) -> bool:
    return alert == "conflicting task id" or alert.startswith("duplicate event id:")


def blocking_alerts(alerts: Iterable[str]) -> list[str]:
    return [alert for alert in alerts if is_blocking_alert(alert)]


def derive_state(manifest: Manifest) -> dict[str, Any]:
    """Replay all events and produce the complete Board API state."""

    events = collect_events(manifest)
    id_counts = Counter(event["id"] for event in events)
    duplicate_ids = {event_id for event_id, count in id_counts.items() if count > 1}
    effective_events = [event for event in events if event["id"] not in duplicate_ids]

    tasks: dict[str, TaskState] = {}
    assignments: dict[str, tuple[str, str | None]] = {}
    conflicting_tasks: set[str] = set()
    duplicate_alert_tasks: defaultdict[str, set[str]] = defaultdict(set)
    for event in events:
        if event["id"] in duplicate_ids:
            duplicate_alert_tasks[event["task"]].add(event["id"])

    for event in effective_events:
        task_id = event["task"]
        if event["type"] != "assign":
            if task_id in tasks:
                _apply_effective_event(tasks[task_id], event)
            continue
        to = event["to"]
        owner = to[1:] if isinstance(to, str) and to.startswith("@") else to
        assignment = (owner, event.get("reviewer"))
        previous = assignments.get(task_id)
        if previous is None:
            assignments[task_id] = assignment
            tasks[task_id] = TaskState(owner=assignment[0], reviewer=assignment[1])
        elif previous != assignment:
            conflicting_tasks.add(task_id)

    result_tasks: list[dict[str, Any]] = []
    for task_id in sorted(tasks):
        task = tasks[task_id]
        alerts = set(task.alerts)
        if task_id in conflicting_tasks:
            alerts.add("conflicting task id")
        for event_id in sorted(duplicate_alert_tasks.get(task_id, ())):
            alerts.add(f"duplicate event id: {event_id}")
        if task.status == "submitted" and task.reviewer:
            alerts.add("missing review")
        elif task.status == "returned":
            alerts.add("returned review")

        blocked = task_id in conflicting_tasks or bool(duplicate_alert_tasks.get(task_id))
        if task.status == "released" and blocked:
            # A conflict cannot be unobserved by a later event.  If state was
            # released before replay reached the conflicting event, expose the
            # release as blocked rather than reporting it as clean.
            task.status = "approved" if task.approved_version == task.version else "submitted"
            task.release_id = None
        result_tasks.append(
            {
                "id": task_id,
                "owner": task.owner,
                "reviewer": task.reviewer,
                "version": task.version,
                "submissionId": task.submission_id,
                "releaseId": task.release_id,
                "status": task.status,
                "alerts": sorted(alerts),
            }
        )

    return {
        "run": manifest.run,
        "actors": sorted(manifest.actors),
        "tasks": result_tasks,
        "events": events,
        "edges": _edges(events),
        "connections": _connections(effective_events),
        "receipts": delivery_receipts(effective_events),
    }


def _unique_json_fields(pairs: list[tuple[str, Any]]) -> dict[str, Any]:
    result: dict[str, Any] = {}
    for key, value in pairs:
        if key in result:
            raise ValueError(f"duplicate JSON key {key!r}")
        result[key] = value
    return result


def _plan_text_list(task: dict[str, Any], field: str) -> list[str]:
    values = task.get(field, [])
    if not isinstance(values, list):
        raise ValueError(f"{field} must be an array")
    items = [_plain_string(value, field) for value in values]
    if len(items) != len(set(items)):
        raise ValueError(f"{field} contains a duplicate")
    return items


def _plan_write_path(value: str) -> PureWindowsPath:
    path = PureWindowsPath(value)
    if path.anchor or not path.parts or ".." in path.parts or any(c in value for c in '*?[]:"<>|'):
        raise ValueError(f"files_modified needs a repository-relative literal path, got {value!r}")
    return path


def _plan_warnings(
    plan_tasks: dict[str, dict[str, Any]],
    waves: list[list[str]],
    ancestors: dict[str, set[str]],
    state: dict[str, Any],
) -> list[str]:
    warnings: list[str] = []
    unordered_pairs = [
        (a, b)
        for a, b in combinations(sorted(plan_tasks), 2)
        if a not in ancestors[b] and b not in ancestors[a]
    ]
    empty_pairs = [
        (a, b)
        for a, b in unordered_pairs
        if not plan_tasks[a]["file_paths"] and not plan_tasks[b]["file_paths"]
    ]
    if empty_pairs:
        involved = sorted({key for pair in empty_pairs for key in pair})
        if len(empty_pairs) == 1:
            a, b = empty_pairs[0]
            warnings.append(
                f"unordered tasks {a!r} and {b!r} both have empty files_modified; "
                "declare files_modified or depends_on to guard against concurrent writes"
            )
        else:
            warnings.append(
                f"unordered tasks {', '.join(repr(t) for t in involved)} have empty files_modified "
                f"across {len(empty_pairs)} unordered pairs; declare files_modified or depends_on "
                "to guard against concurrent writes"
            )

    for key in sorted(plan_tasks):
        if plan_tasks[key]["review_mode"] == "peer" and not plan_tasks[key]["requires_review"]:
            warnings.append(
                f"task {key!r} sets review_mode: 'peer' without requires_review: true"
            )

    if len(waves) >= 2:
        join_tasks = [key for key in sorted(plan_tasks) if len(plan_tasks[key]["depends_on"]) >= 2]
        if (
            join_tasks
            and not any(spec["requires_review"] for spec in plan_tasks.values())
            and not any(plan_tasks[key]["review_mode"] is not None for key in join_tasks)
        ):
            warnings.append(
                f"multi-wave plan has fan-in join task(s) {join_tasks} with no review configured; "
                "set requires_review: true or review_mode ('readonly' | 'self')"
            )

    events = state["events"]
    id_counts = Counter(event["id"] for event in events)
    existing = {task["id"]: task for task in state["tasks"]}
    assign_idx: dict[str, int] = {}
    event_pos: dict[str, int] = {}
    board_deps: defaultdict[str, set[str]] = defaultdict(set)
    for idx, event in enumerate(events):
        if id_counts[event["id"]] != 1:
            continue
        event_pos[event["id"]] = idx
        key = event["task"]
        if event["type"] == "assign" and key not in assign_idx:
            assign_idx[key] = idx
        elif event["type"] == "depends":
            board_deps[key].update(_dependencies(event.get("dependsOn")))

    for a, b in unordered_pairs:
        board_a = existing.get(a, {})
        board_b = existing.get(b, {})
        owner_a = board_a.get("owner")
        owner_b = board_b.get("owner")
        if not owner_a or owner_a != owner_b:
            continue
        if a in assign_idx and b in assign_idx:
            rel_a = event_pos.get(board_a["releaseId"]) if board_a.get("releaseId") else None
            rel_b = event_pos.get(board_b["releaseId"]) if board_b.get("releaseId") else None
            if (rel_b is None or assign_idx[a] < rel_b) and (rel_a is None or assign_idx[b] < rel_a):
                warnings.append(
                    f"unordered tasks {a!r} and {b!r} share owner {owner_a!r} concurrently; "
                    "use distinct actors for parallel wave tasks or serialize after release"
                )

    missing_depends = []
    for key in sorted(plan_tasks):
        missing = sorted(set(plan_tasks[key]["depends_on"]) - board_deps[key])
        if missing:
            missing_depends.append(f"{key}: {missing}")
    if missing_depends:
        warnings.append(
            f"plan depends_on edges missing from board depends events ({'; '.join(missing_depends)})"
        )

    for key in sorted(plan_tasks):
        current = existing.get(key)
        if current and current.get("reviewer") and not plan_tasks[key]["requires_review"]:
            warnings.append(
                f"task {key!r} assigns board reviewer {current['reviewer']!r} while plan omits requires_review: true"
            )

    extra_tasks = sorted(set(existing) - set(plan_tasks))
    if extra_tasks:
        warnings.append(f"board contains task(s) absent from plan: {extra_tasks}")

    return warnings


def _derive_plan_snapshot(
    plan_path: Path | str, manifest: Manifest, state: dict[str, Any]
) -> dict[str, Any]:
    normalized = _normalize_path(plan_path)
    try:
        if not _is_regular_file_no_symlink(normalized):
            raise ValueError(f"plan is not a real regular file: {normalized}")
        raw = _read_regular_file(normalized)
        plan_sha256 = hashlib.sha256(raw).hexdigest()
        data = json.loads(raw.decode("utf-8-sig"), object_pairs_hook=_unique_json_fields)
        if not isinstance(data, dict) or data.keys() - {"run", "tasks", "plan_review"}:
            raise ValueError("plan must be a JSON object with run, tasks and optional plan_review")
        plan_run = _plain_string(data.get("run"), "run")
        if plan_run != manifest.run:
            raise ValueError(f"plan run {plan_run!r} does not match board run {manifest.run!r}")
        raw_tasks = data.get("tasks")
        if not isinstance(raw_tasks, list) or not raw_tasks:
            raise ValueError("tasks must be a nonempty array")

        plan_tasks: dict[str, dict[str, Any]] = {}
        allowed_task_keys = {"id", "verify", "depends_on", "files_modified", "requires_review", "review_mode"}
        for item in raw_tasks:
            if not isinstance(item, dict) or item.keys() - allowed_task_keys:
                raise ValueError("unexpected task field or invalid task object")
            task_id = _plain_string(item.get("id"), "task id")
            if task_id in plan_tasks:
                raise ValueError(f"duplicate task {task_id!r}")
            verify = _plain_string(item.get("verify"), f"{task_id}.verify")
            requires_review = item.get("requires_review", False)
            if not isinstance(requires_review, bool):
                raise ValueError(f"{task_id}.requires_review must be boolean")
            review_mode = item.get("review_mode")
            if "review_mode" in item:
                if not isinstance(review_mode, str) or review_mode not in {"peer", "readonly", "self"}:
                    raise ValueError(f"{task_id}.review_mode must be 'peer', 'readonly', or 'self'")
                if review_mode in {"readonly", "self"} and requires_review:
                    raise ValueError(
                        f"{task_id}.review_mode {review_mode!r} cannot be combined with requires_review: true"
                    )
            else:
                review_mode = None
            depends_on = sorted(_plan_text_list(item, "depends_on"))
            if task_id in depends_on:
                raise ValueError(f"{task_id} cannot depend on itself")
            files_modified = _plan_text_list(item, "files_modified")
            file_paths = [_plan_write_path(value) for value in files_modified]
            plan_tasks[task_id] = {
                "verify": verify,
                "depends_on": depends_on,
                "files_modified": files_modified,
                "file_paths": file_paths,
                "requires_review": requires_review,
                "review_mode": review_mode,
            }

        gate = _plain_string(data["plan_review"], "plan_review") if "plan_review" in data else None
        if gate is not None and (
            gate not in plan_tasks
            or not plan_tasks[gate]["requires_review"]
            or plan_tasks[gate]["depends_on"]
        ):
            raise ValueError("plan_review must name an independent root task with requires_review set")

        graph = {key: spec["depends_on"] for key, spec in plan_tasks.items()}
        for key, deps in graph.items():
            unknown = set(deps) - plan_tasks.keys()
            if unknown:
                raise ValueError(f"{key} depends on unknown tasks {sorted(unknown)}")
        sorter = TopologicalSorter(graph)
        try:
            sorter.prepare()
        except CycleError as exc:
            raise ValueError("dependency cycle: " + " -> ".join(exc.args[1])) from exc

        ancestors: dict[str, set[str]] = {}
        waves: list[list[str]] = []
        while sorter.is_active():
            wave = sorted(sorter.get_ready())
            for key in wave:
                ancestors[key] = set(graph[key]).union(*(ancestors[dep] for dep in graph[key]))
                if gate and key != gate and gate not in ancestors[key]:
                    raise ValueError(f"{key} must depend on plan_review task {gate}")
            waves.append(wave)
            sorter.done(*wave)

        for a, b in combinations(plan_tasks, 2):
            if a in ancestors[b] or b in ancestors[a]:
                continue
            for left in plan_tasks[a]["file_paths"]:
                for right in plan_tasks[b]["file_paths"]:
                    if left == right or left in right.parents or right in left.parents:
                        raise ValueError(f"unordered writers {a} and {b} overlap at {left} / {right}")

        board_tasks_by_id = {task["id"]: task for task in state["tasks"]}
        released_ids = {task["id"] for task in state["tasks"] if task["status"] == "released"}
        plan_task_rows: list[dict[str, Any]] = []
        for wave_num, wave in enumerate(waves, start=1):
            for task_id in wave:
                spec = plan_tasks[task_id]
                waiting_for = [dep for dep in spec["depends_on"] if dep not in released_ids]
                board_task = board_tasks_by_id.get(task_id)
                if board_task is not None:
                    task_status = board_task["status"]
                else:
                    task_status = "blocked" if waiting_for else "ready"
                plan_task_rows.append(
                    {
                        "id": task_id,
                        "wave": wave_num,
                        "dependsOn": spec["depends_on"],
                        "filesModified": spec["files_modified"],
                        "verify": spec["verify"],
                        "requiresReview": spec["requires_review"],
                        "reviewMode": spec["review_mode"],
                        "status": task_status,
                        "waitingFor": waiting_for,
                    }
                )

        released_count = sum(1 for row in plan_task_rows if row["status"] == "released")
        warnings = _plan_warnings(plan_tasks, waves, ancestors, state)
        return {
            "path": os.fspath(normalized),
            "run": plan_run,
            "planSha256": plan_sha256,
            "waves": waves,
            "tasks": plan_task_rows,
            "progress": {"released": released_count, "total": len(plan_task_rows)},
            "warnings": warnings,
        }
    except (OSError, UnicodeError, json.JSONDecodeError, ValueError, BoardError) as exc:
        return {"path": os.fspath(normalized), "error": str(exc)}


def derive_board_state(manifest: Manifest, plan_path: Path | str | None = None) -> dict[str, Any]:
    """Derive Board HTTP API state with unassigned dependency tasks and optional plan overlay."""

    state = derive_state(manifest)
    assigned_ids = {task["id"] for task in state["tasks"]}
    id_counts = Counter(event["id"] for event in state["events"])
    unassigned_deps: defaultdict[str, set[str]] = defaultdict(set)
    for event in state["events"]:
        if id_counts[event["id"]] != 1 or event["type"] != "depends":
            continue
        task_id = event["task"]
        if task_id in assigned_ids:
            continue
        unassigned_deps[task_id].update(_dependencies(event.get("dependsOn")))

    board_state: dict[str, Any] = {
        **state,
        "unassignedTasks": [
            {"id": task_id, "dependsOn": sorted(unassigned_deps[task_id])}
            for task_id in sorted(unassigned_deps)
        ],
    }
    if plan_path is not None:
        board_state["plan"] = _derive_plan_snapshot(plan_path, manifest, board_state)
    return board_state


def _write_atomic(path: Path, data: bytes) -> None:
    fd, temporary_name = tempfile.mkstemp(prefix=f".{path.name}.", dir=path.parent)
    temporary = Path(temporary_name)
    try:
        with os.fdopen(fd, "wb") as stream:
            stream.write(data)
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(temporary, path)
        _fsync_directory(path.parent)
    finally:
        try:
            temporary.unlink()
        except FileNotFoundError:
            pass


def _fsync_directory(path: Path) -> None:
    # Directory fsync is not available on every Python/Windows combination;
    # durability is best-effort at that boundary and event files are still fsynced.
    try:
        fd = os.open(path, os.O_RDONLY | getattr(os, "O_DIRECTORY", 0))
    except OSError:
        return
    try:
        os.fsync(fd)
    except OSError:
        pass
    finally:
        os.close(fd)


def archive_manifest(manifest_path: Path | str, archive_path: Path | str) -> Path:
    """Create an atomically renamed, self-contained archive of current events."""

    manifest = load_manifest(manifest_path)
    target = Path(archive_path)
    if not target.is_absolute():
        target = Path(os.path.abspath(os.fspath(target)))
    if target.exists() or target.is_symlink():
        raise BoardError(f"archive target already exists: {target}")
    if any(target == directory or directory in target.parents for directory in manifest.actors.values()):
        raise BoardError("archive target must be outside the selected actor directories")
    parent = target.parent
    try:
        parent.mkdir(parents=True, exist_ok=True)
    except OSError as exc:
        raise BoardError(f"cannot create archive parent {parent}: {exc}") from exc
    if not _is_directory_no_symlink(parent):
        raise BoardError(f"archive parent is not a real directory: {parent}")
    if target.parent != Path(os.path.abspath(os.fspath(parent))):
        raise BoardError("archive target changed unexpectedly")

    stage = Path(tempfile.mkdtemp(prefix=f".{target.name}.tmp-", dir=parent))
    try:
        events_root = stage / "events"
        events_root.mkdir()
        archive_actors: dict[str, str] = {}
        saved = 0
        for actor, source_directory in manifest.actors.items():
            actor_directory = events_root / actor
            actor_directory.mkdir()
            archive_actors[actor] = os.fspath(target / "events" / actor)
            entries = sorted(os.scandir(source_directory), key=lambda item: item.name)
            for entry in entries:
                try:
                    if not entry.name.endswith(".json") or entry.is_symlink() or not entry.is_file(follow_symlinks=False):
                        continue
                    raw = _read_regular_file(Path(entry.path))
                    value = json.loads(raw.decode("utf-8-sig"))
                    event = _validate_event(
                        value, run=manifest.run, actor=actor, actors=manifest.actors
                    )
                except (OSError, UnicodeError, json.JSONDecodeError, ValueError):
                    continue
                destination = actor_directory / entry.name
                if destination.parent != actor_directory:
                    raise BoardError("unsafe archive filename")
                _write_atomic(destination, raw)
                saved += 1
            _fsync_directory(actor_directory)
        _fsync_directory(events_root)

        standalone = {
            "run": manifest.run,
            "actors": archive_actors,
        }
        manifest_bytes = (
            json.dumps(standalone, sort_keys=True, indent=2, ensure_ascii=False) + "\n"
        ).encode("utf-8")
        _write_atomic(stage / "manifest.json", manifest_bytes)
        _fsync_directory(stage)
        os.replace(stage, target)
        _fsync_directory(parent)
        print(f"archived {saved} events to {target}", flush=True)
        return target
    except Exception as exc:
        # Only remove the private staging directory created above.
        if stage.exists() and stage.parent == parent and stage.name.startswith(
            f".{target.name}.tmp-"
        ):
            shutil.rmtree(stage, ignore_errors=True)
        if isinstance(exc, BoardError):
            raise
        raise BoardError(f"cannot create archive {target}: {exc}") from exc


def server_info_path(manifest_path: Path | str) -> Path:
    return Path(os.path.abspath(os.fspath(Path(manifest_path)))).with_name(SERVER_INFO_FILENAME)


def _is_safe_server_info_location(manifest: Manifest, info_path: Path) -> bool:
    if not _is_directory_no_symlink(info_path.parent):
        return False
    try:
        info = info_path.lstat()
        if (
            stat.S_ISLNK(info.st_mode)
            or getattr(info, "st_file_attributes", 0) & stat.FILE_ATTRIBUTE_REPARSE_POINT
            or not stat.S_ISREG(info.st_mode)
        ):
            return False
    except FileNotFoundError:
        pass
    except OSError:
        return False
    for directory in manifest.actors.values():
        if _same_path(info_path, directory) or _same_path(info_path.parent, directory) or directory in info_path.parents:
            return False
    return True


def probe_server(manifest: Manifest, info_path: Path | None = None, timeout: float = 1.0) -> dict[str, Any] | None:
    """Return live health JSON if a running board server matches this manifest."""

    target = server_info_path(manifest.path) if info_path is None else Path(info_path)
    try:
        data = json.loads(_read_regular_file(target).decode("utf-8-sig"))
    except (OSError, UnicodeError, json.JSONDecodeError):
        return None
    if not isinstance(data, dict):
        return None
    url = data.get("url")
    if not isinstance(url, str):
        return None
    matched = LOOPBACK_URL_RE.fullmatch(url)
    if not matched or not 1 <= int(matched.group(1)) <= 65535:
        return None
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    try:
        with opener.open(f"{url}api/health", timeout=timeout) as response:
            if response.status != 200:
                return None
            payload = json.loads(response.read().decode("utf-8"))
    except (OSError, UnicodeError, json.JSONDecodeError, ValueError, urllib.error.URLError, TimeoutError):
        return None
    if not isinstance(payload, dict) or payload.get("ok") is not True or payload.get("run") != manifest.run:
        return None
    payload_manifest = payload.get("manifest")
    if not isinstance(payload_manifest, str) or not payload_manifest:
        return None
    expected_manifest = Path(os.path.abspath(os.fspath(manifest.path)))
    actual_manifest = Path(os.path.abspath(os.fspath(Path(payload_manifest))))
    if not _same_path(actual_manifest, expected_manifest):
        return None
    return payload


def _write_server_info(
    manifest: Manifest,
    url: str,
    started_at: str,
    info_path: Path,
    plan_path: Path | None = None,
) -> bool:
    if not _is_safe_server_info_location(manifest, info_path):
        return False
    payload: dict[str, Any] = {
        "run": manifest.run,
        "manifest": os.fspath(manifest.path),
        "url": url,
        "pid": os.getpid(),
        "startedAt": started_at,
    }
    if plan_path is not None:
        payload["plan"] = os.fspath(plan_path)
    data = (json.dumps(payload, sort_keys=True, indent=2, ensure_ascii=False) + "\n").encode("utf-8")
    try:
        _write_atomic(info_path, data)
    except OSError:
        return False
    return True


def _cleanup_server_info(info_path: Path, url: str, pid: int) -> None:
    try:
        data = json.loads(_read_regular_file(info_path).decode("utf-8-sig"))
        if isinstance(data, dict) and data.get("pid") == pid and data.get("url") == url:
            info_path.unlink(missing_ok=True)
    except (OSError, UnicodeError, json.JSONDecodeError, ValueError):
        pass


class BoardHTTPServer(ThreadingHTTPServer):
    allow_reuse_address = False
    daemon_threads = True

    def __init__(
        self,
        address: tuple[str, int],
        manifest: Manifest,
        plan_path: Path | str | None = None,
    ) -> None:
        self.manifest = manifest
        self.plan_path: Path | None = (
            _prepare_plan_path(plan_path, require_exists=False)
            if plan_path is not None
            else None
        )
        self._metrics_lock = threading.Lock()
        self.started_at = datetime.now(timezone.utc).isoformat()
        self.ui_gets = 0
        self.state_polls = 0
        self.last_ui_at: str | None = None
        self.last_state_at: str | None = None
        self.last_event_count: int | None = None
        super().__init__(address, BoardRequestHandler)

    def record_ui_get(self) -> None:
        now = datetime.now(timezone.utc).isoformat()
        with self._metrics_lock:
            self.ui_gets += 1
            self.last_ui_at = now

    def record_state_poll(self, event_count: int) -> None:
        now = datetime.now(timezone.utc).isoformat()
        with self._metrics_lock:
            self.state_polls += 1
            self.last_state_at = now
            self.last_event_count = event_count

    def health_snapshot(self) -> dict[str, Any]:
        manifest = load_manifest(self.manifest.path)
        event_count = len(collect_events(manifest))
        host, port = self.server_address[:2]
        with self._metrics_lock:
            snapshot: dict[str, Any] = {
                "ok": True,
                "run": manifest.run,
                "manifest": os.fspath(manifest.path),
                "pid": os.getpid(),
                "url": f"http://{host}:{port}/",
                "startedAt": self.started_at,
                "uiGets": self.ui_gets,
                "statePolls": self.state_polls,
                "lastUiAt": self.last_ui_at,
                "lastStateAt": self.last_state_at,
                "lastEventCount": self.last_event_count,
                "eventCount": event_count,
            }
            if self.plan_path is not None:
                snapshot["plan"] = os.fspath(self.plan_path)
            return snapshot


class BoardRequestHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "SubagentCoordination/1.0"
    sys_version = ""

    @property
    def board(self) -> BoardHTTPServer:
        return self.server  # type: ignore[return-value]

    def log_message(self, format: str, *args: Any) -> None:
        return

    def _reject(self, status: int, reason: str) -> None:
        body = (json.dumps({"error": reason}, sort_keys=True) + "\n").encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("Connection", "close")
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def _allowed_host(self) -> bool:
        host = self.headers.get("Host", "")
        try:
            parsed = urlsplit(f"//{host}")
            port = parsed.port
        except ValueError:
            return False
        if parsed.username is not None or parsed.password is not None:
            return False
        if parsed.path or parsed.query or parsed.fragment:
            return False
        if port is not None and not 1 <= port <= 65535:
            return False
        hostname = (parsed.hostname or "").lower()
        return hostname in {"127.0.0.1", "localhost", "::1"}

    def _allowed_origin(self) -> bool:
        origin = self.headers.get("Origin")
        if origin is None:
            return True
        try:
            parsed = urlsplit(origin)
            port = parsed.port
        except ValueError:
            return False
        if parsed.scheme.lower() != "http":
            return False
        if parsed.username is not None or parsed.password is not None:
            return False
        if parsed.path or parsed.query or parsed.fragment:
            return False
        hostname = (parsed.hostname or "").lower()
        if hostname not in {"127.0.0.1", "localhost", "::1"}:
            return False
        return port == self.server.server_address[1]

    def _send_bytes(self, status: int, content_type: str, body: bytes) -> None:
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Connection", "close")
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def do_GET(self) -> None:  # noqa: N802 - BaseHTTPRequestHandler API
        if not self._allowed_host() or not self._allowed_origin():
            self._reject(403, "forbidden host or origin")
            return
        path = urlsplit(self.path).path
        if path == "/api/health":
            try:
                health = self.board.health_snapshot()
                body = (
                    json.dumps(health, sort_keys=True, separators=(",", ":"), ensure_ascii=False)
                    + "\n"
                ).encode("utf-8")
            except BoardError as exc:
                self._reject(500, str(exc))
                return
            self._send_bytes(200, "application/json; charset=utf-8", body)
            return

        if path == "/api/state":
            try:
                # The lead publishes a replacement manifest when actors join or
                # their finalized outboxes move to the verified archive.
                state = derive_board_state(load_manifest(self.board.manifest.path), self.board.plan_path)
                body = (
                    json.dumps(state, sort_keys=True, separators=(",", ":"), ensure_ascii=False)
                    + "\n"
                ).encode("utf-8")
            except BoardError as exc:
                self._reject(500, str(exc))
                return
            if self.command == "GET":
                self.board.record_state_poll(len(state["events"]))
            self._send_bytes(200, "application/json; charset=utf-8", body)
            return

        if path == "/":
            html_path = Path(__file__).with_name("coordination.html")
            try:
                if html_path.is_symlink():
                    raise OSError("coordination.html is a symlink")
                body = _read_regular_file(html_path)
            except OSError:
                self._reject(404, "board UI unavailable")
                return
            if self.command == "GET":
                self.board.record_ui_get()
            self._send_bytes(200, "text/html; charset=utf-8", body)
            return

        self._reject(404, "not found")

    def do_HEAD(self) -> None:  # noqa: N802 - BaseHTTPRequestHandler API
        self.do_GET()

    def do_POST(self) -> None:  # noqa: N802 - BaseHTTPRequestHandler API
        self._reject(405, "method not allowed")


def serve(manifest: Manifest, port: int = 0, plan_path: Path | str | None = None) -> BoardHTTPServer:
    if not isinstance(port, int) or not 0 <= port <= 65535:
        raise BoardError("port must be between 0 and 65535")
    normalized_plan = (
        _prepare_plan_path(plan_path, require_exists=False)
        if plan_path is not None
        else None
    )
    try:
        return BoardHTTPServer(("127.0.0.1", port), manifest, plan_path=normalized_plan)
    except OSError as exc:
        raise BoardError(f"cannot bind 127.0.0.1:{port}: {exc}") from exc


def _parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="Local read-only subagent coordination board")
    parser.add_argument("--manifest", required=True, type=Path, help="path to manifest.json")
    parser.add_argument("--plan", type=Path, help="optional path to plan.json for wave/progress overlay")
    parser.add_argument("--port", type=int, default=0, help="local port (default: 0)")
    parser.add_argument(
        "--reuse",
        action="store_true",
        help="print the URL of an already running board server for this manifest and exit",
    )
    parser.add_argument(
        "--no-server-info",
        action="store_true",
        help="do not write sibling board-server.json",
    )
    parser.add_argument(
        "--archive",
        type=Path,
        help="create an offline standalone archive at a new directory, then exit",
    )
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = _parse_args(sys.argv[1:] if argv is None else argv)
    try:
        if args.archive is not None:
            archive_manifest(args.manifest, args.archive)
            return 0
        manifest = load_manifest(args.manifest)
        plan_path = _prepare_plan_path(args.plan, require_exists=True) if args.plan is not None else None
        if args.reuse:
            existing = probe_server(manifest)
            if existing is not None:
                print(existing["url"], flush=True)
                return 0
        server = serve(manifest, args.port, plan_path=plan_path)
    except BoardError as exc:
        print(f"coordination: {exc}", file=sys.stderr, flush=True)
        return 2

    host, actual_port = server.server_address[:2]
    url = f"http://{host}:{actual_port}/"
    info_path = server_info_path(manifest.path)
    wrote_info = (
        False
        if args.no_server_info
        else _write_server_info(manifest, url, server.started_at, info_path, plan_path=plan_path)
    )
    print(url, flush=True)
    try:
        server.serve_forever(poll_interval=0.2)
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()
        if wrote_info:
            _cleanup_server_info(info_path, url, os.getpid())
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
