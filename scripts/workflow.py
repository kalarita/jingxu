#!/usr/bin/env python3
"""Local command and job-state interface for Mac Photo Workflow."""

import argparse
from collections import Counter
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
from uuid import uuid4

SKILL = Path(__file__).resolve().parent.parent
NATIVE = SKILL / "scripts" / "native"
BINARY_NAME = "MacPhotoWorkflow"
STATE = Path(os.environ.get(
    "MAC_PHOTO_WORKFLOW_STATE",
    str(Path.home() / "Library" / "Application Support" / "Mac Photo Workflow"),
)).expanduser().resolve()
APP = STATE / "Mac Photo Workflow.app"
EXECUTABLE = APP / "Contents" / "MacOS" / BINARY_NAME
SOURCE_STAMP = APP / "Contents" / "Resources" / "source.sha256"
BUILTIN_TEMPLATES = SKILL / "assets" / "templates.json"
CUSTOM_TEMPLATES = STATE / "templates.json"
JOB_PATTERN = re.compile(r"[0-9a-f]{12}")
TEMPLATE_FIELDS = {
    "id", "terrain", "light", "targetMedian", "maxExposureEV", "maxShadowLift",
    "maxHighlightReduction", "vibrance", "maxAddedHighlightClipping",
}


class WorkflowError(Exception):
    pass


def read_json(path):
    with path.open(encoding="utf-8") as source:
        return json.load(source)


def write_json(path, obj):
    with tempfile.NamedTemporaryFile(
        mode="w", dir=path.parent, encoding="utf-8", delete=False, prefix=".write-"
    ) as output:
        staged = Path(output.name)
        try:
            json.dump(obj, output, ensure_ascii=False, indent=2, allow_nan=False)
            output.write("\n")
            output.flush()
            os.fsync(output.fileno())
        except BaseException:
            staged.unlink(missing_ok=True)
            raise
    try:
        staged.replace(path)
    finally:
        staged.unlink(missing_ok=True)


def shell(command, timeout=180):
    result = subprocess.run(command, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, timeout=timeout)
    if result.returncode:
        raise WorkflowError((result.stderr or result.stdout).strip() or f"{command[0]} exited {result.returncode}")
    return result.stdout


def engine():
    if sys.platform != "darwin":
        raise WorkflowError("Mac Photo Workflow requires macOS and Apple Command Line Tools")
    sources = sorted(NATIVE.glob("*.swift"))
    fingerprint = hashlib.sha256()
    for path in [*sources, NATIVE / "Info.plist"]:
        fingerprint.update(path.read_bytes())
    signature = fingerprint.hexdigest()
    if EXECUTABLE.is_file() and SOURCE_STAMP.is_file() and SOURCE_STAMP.read_text().strip() == signature:
        return EXECUTABLE

    with tempfile.TemporaryDirectory(prefix=".build-", dir=STATE) as tmp:
        bundle = Path(tmp) / APP.name
        bin_dir = bundle / "Contents" / "MacOS"
        bin_dir.mkdir(parents=True)
        resources = bundle / "Contents" / "Resources"
        resources.mkdir()
        shutil.copyfile(NATIVE / "Info.plist", bundle / "Contents" / "Info.plist")
        (resources / "source.sha256").write_text(signature + "\n")
        shell([
            "/usr/bin/xcrun", "swiftc", "-O", "-suppress-warnings", "-module-cache-path", str(STATE / "swift-cache"),
            *(str(path) for path in sources), "-o", str(bin_dir / BINARY_NAME),
        ])
        shell(["/usr/bin/xattr", "-cr", str(bundle)])
        shell(["/usr/bin/codesign", "--force", "--sign", "-", str(bundle)])
        shell(["/usr/bin/codesign", "--verify", str(bundle)])
        previous = Path(tmp) / "previous.app"
        if APP.exists():
            APP.rename(previous)
        try:
            bundle.rename(APP)
        except BaseException:
            if previous.exists():
                previous.rename(APP)
            raise
    return EXECUTABLE


def native(action, **data):
    exe = engine()
    with tempfile.TemporaryDirectory(prefix="request-", dir=STATE) as tmp:
        request, response = Path(tmp) / "request.json", Path(tmp) / "result.json"
        write_json(request, {"action": action, **data})
        if action in {"file", "validate"}:
            shell([str(exe), str(request), str(response)], timeout=600)
        else:
            shell(["/usr/bin/open", "-n", "-W", "-a", str(APP), "--args", str(request), str(response)], timeout=1800)
        if not response.is_file():
            raise WorkflowError("The native Photos helper exited before writing a response")
        message = read_json(response)
        if "error" in message:
            raise WorkflowError(message["error"])
        return message["result"]


def templates():
    bundled = read_json(BUILTIN_TEMPLATES)
    custom = read_json(CUSTOM_TEMPLATES) if CUSTOM_TEMPLATES.exists() else []
    return [*reversed(custom), *bundled]


def template_candidate(path):
    absolute = Path(path).expanduser().resolve(strict=True)
    candidate = read_json(absolute)
    if not isinstance(candidate, dict) or set(candidate) != TEMPLATE_FIELDS:
        raise WorkflowError("Template must be a JSON object with exactly the fields in references/templates.md")
    return candidate


def require_template(name):
    selected = [entry for entry in templates() if name is None or entry["id"] == name]
    if not selected:
        raise WorkflowError(f"Unknown template: {name}")
    return selected


def scope_args(args):
    values = {"limit": args.limit}
    if args.days is not None:
        values["days"] = args.days
    elif not getattr(args, "album", None):
        values["days"] = 7
    if getattr(args, "album", None):
        values["album"] = args.album
    return values


def job_directory(job):
    if not JOB_PATTERN.fullmatch(job):
        raise WorkflowError("Job IDs contain 12 lowercase hexadecimal characters")
    return STATE / "jobs" / job


def open_job(job):
    directory = job_directory(job)
    manifest = directory / "job.json"
    if not manifest.is_file():
        raise WorkflowError(f"No job: {job}")
    return manifest, read_json(manifest)


def summarize(manifest, job):
    entries = []
    for row in job["items"]:
        analysis = row["analysis"]
        entries.append({
            "item": row["number"], "name": row["name"], "source": row["source"],
            "decision": analysis["decision"], "reason": analysis["reason"],
            "terrain": analysis.get("terrain"), "light": analysis.get("light"), "template": analysis.get("template"),
            "preview": analysis.get("preview"), "review": row.get("review"), "status": row.get("status"),
            "blocked": row.get("blocked"),
            "previewOnly": bool(analysis.get("hdr") or analysis.get("raw") or row.get("existingEdit") or row["source"] != "photos"),
        })
    return {
        "job": job["id"], "report": str(manifest), "counts": dict(Counter(row["decision"] for row in entries)),
        "skippedScreenshots": job.get("skippedScreenshots", 0), "skippedWeChat": job.get("skippedWeChat", 0),
        "sourceWarning": job.get("sourceWarning"), "items": entries,
    }


def create_plan(options, *, files=None, ids=None, scope=None):
    trial = getattr(options, "template_file", None)
    selected = [template_candidate(trial)] if trial else require_template(options.template)
    caps = {entry["id"]: entry["maxAddedHighlightClipping"] for entry in selected}
    job_id = uuid4().hex[:12]
    directory = job_directory(job_id)
    directory.mkdir(parents=True, mode=0o700)
    manifest = directory / "job.json"
    payload = {
        "templates": selected, "previewDir": str(directory), "network": options.allow_download,
        "includeBalanced": options.include_balanced, "forceLandscape": options.force_landscape,
    }
    if files is not None:
        payload["files"] = files
    else:
        payload.update(scope or {})
        if not getattr(options, "include_wechat", False):
            payload["db"] = source_database(getattr(options, "library", None))
        if ids is not None:
            payload["assetIDs"] = ids
    try:
        result = native("file" if files is not None else "photos", **payload)
        for number, row in enumerate(result["items"], 1):
            key = f"{job_id}-{uuid4().hex[:12]}"
            row.update({
                "number": number, "key": key, "filename": f"MacPhotoWorkflow-Preview-{key}.jpg",
                "clippingCap": caps.get(row["analysis"].get("template"), 0),
            })
            if row["analysis"].get("preview"):
                path = Path(row["analysis"]["preview"])
                row["previewSHA256"] = hashlib.sha256(path.read_bytes()).hexdigest()
        job = {
            "id": job_id, "network": options.allow_download, "scope": scope or {},
            "includeBalanced": options.include_balanced, "forceLandscape": options.force_landscape,
            **result,
        }
        write_json(manifest, job)
    except BaseException:
        shutil.rmtree(directory)
        raise
    return manifest, job


def incremental_plan(args):
    cursor_path = STATE / "incremental.json"
    current = read_json(cursor_path) if cursor_path.exists() and not args.reset_incremental else {}
    scope = scope_args(args)
    try:
        update = native("incremental", **scope, **({"cursor": current["cursor"]} if current else {}))
    except WorkflowError as error:
        if current:
            raise WorkflowError(f"Photos history could not resume: {error}. Use --reset-incremental for a new date-window scan.") from error
        raise
    added = [*current.get("pending", []), *update["changed"]]
    removed = set(update["removed"])
    pending = list(dict.fromkeys(asset for asset in added if asset not in removed))
    queue = {"cursor": update["cursor"], "pending": pending}
    write_json(cursor_path, queue)
    if not pending:
        return {"job": None, "remaining": 0, "message": "No changed photo records"}
    selected = pending[:args.limit]
    manifest, job = create_plan(args, ids=selected)
    retry = {row["id"] for row in job["items"] if row["analysis"]["decision"] == "error"}
    queue["pending"] = pending[args.limit:] + [item for item in selected if item in retry]
    write_json(cursor_path, queue)
    return {**summarize(manifest, job), "remaining": len(queue["pending"])}


def plan_command(args):
    if getattr(args, "incremental", False) or getattr(args, "reset_incremental", False):
        if args.files or args.album:
            raise WorkflowError("Incremental planning uses the system library. Use a normal plan for particular files or albums.")
        return incremental_plan(args)
    if args.files and args.album:
        raise WorkflowError("Select Finder files or one Photos album")
    paths = [str(Path(p).expanduser().resolve(strict=True)) for p in args.files]
    if any(not Path(path).is_file() for path in paths):
        raise WorkflowError("Pass image files, one path per argument")
    files = list(dict.fromkeys(paths)) if paths else None
    return summarize(*create_plan(args, files=files, scope=scope_args(args)))


def selected_rows(job, item_numbers):
    rows = job["items"] if not item_numbers else [row for row in job["items"] if row["number"] in item_numbers]
    if item_numbers and len(rows) != len(set(item_numbers)):
        raise WorkflowError("An item number does not exist in this job")
    return rows


def photo_payload(row):
    return {name: row[name] for name in ["key", "id", "filename", "previewID"]}


def prepare_apply(row):
    payload = photo_payload(row)
    for field in ["parameters", "hdr", "raw"]:
        payload[field] = row["analysis"].get(field)
    payload["clippingCap"] = row["clippingCap"]
    payload["version"] = row["version"]
    return payload


def publishable(row):
    analysis = row["analysis"]
    return row["source"] == "photos" and bool(analysis.get("preview")) and not (
        analysis.get("hdr") or analysis.get("raw") or row.get("existingEdit") or row.get("cleaned")
    )


def refresh_review(manifest, job):
    chosen = [row for row in job["items"] if row.get("previewID") and not row.get("cleaned")]
    if not chosen:
        return
    response = native("review", previewIDs=[row["previewID"] for row in chosen])
    decisions = {entry["previewID"]: entry["decision"] for entry in response["items"]}
    for row in chosen:
        row["review"] = decisions[row["previewID"]]
    write_json(manifest, job)


def publish_command(args):
    manifest, job = open_job(args.job)
    rows = [row for row in selected_rows(job, args.item) if publishable(row)]
    if not args.commit:
        return {"job": job["id"], "publishable": [row["number"] for row in rows], "committed": False}
    payload = []
    for row in rows:
        record = {field: row[field] for field in ["key", "filename"]}
        path = Path(row["analysis"]["preview"])
        record["path"] = str(path)
        if row.get("previewID"):
            record["previewID"] = row["previewID"]
        elif hashlib.sha256(path.read_bytes()).hexdigest() != row["previewSHA256"]:
            raise WorkflowError(f"Preview for item {row['number']} changed. Replan it before publishing.")
        payload.append(record)
    if not payload:
        return {"job": job["id"], "published": [], "committed": True}
    result = native("publish", items=payload)
    ids = {item["key"]: item["previewID"] for item in result["items"]}
    for row in rows:
        if row["key"] in ids:
            row["previewID"] = ids[row["key"]]
            row.setdefault("review", "pending")
    write_json(manifest, job)
    return {
        "job": job["id"], "published": [row["number"] for row in rows if row["key"] in ids],
        "albums": result.get("albums"), "committed": True,
    }


def review_command(args):
    manifest, job = open_job(args.job)
    refresh_review(manifest, job)
    return summarize(manifest, job)


def apply_command(args):
    manifest, job = open_job(args.job)
    refresh_review(manifest, job)
    rows = [
        row for row in selected_rows(job, args.item) if row.get("review") == "approved" and publishable(row)
        and row.get("status") not in {"applied", "reverted"}
    ]
    if not args.commit:
        return {"job": job["id"], "ready": [row["number"] for row in rows], "committed": False}
    if not rows:
        return {"job": job["id"], "items": [], "committed": True}
    result = native("apply", items=[prepare_apply(row) for row in rows], network=job["network"])
    by_key = {item["key"]: item for item in result["items"]}
    outcomes = []
    for row in rows:
        outcome = by_key[row["key"]]
        row["status"] = outcome["status"]
        row["blocked"] = outcome.get("reason")
        visible = {key: value for key, value in outcome.items() if key != "key"}
        outcomes.append({"item": row["number"], **visible})
    write_json(manifest, job)
    return {"job": job["id"], "items": outcomes, "committed": True}


def revert_command(args):
    manifest, job = open_job(args.job)
    row = selected_rows(job, [args.item])[0]
    if row.get("status") == "reverted":
        return {"job": job["id"], "item": args.item, "status": "already reverted"}
    if row.get("status") != "applied":
        raise WorkflowError("Only a documented writeback from this job can be reverted")
    if not args.commit:
        return {"job": job["id"], "item": args.item, "canRevert": True, "committed": False}
    native("revert", id=row["id"], key=row["key"])
    row["status"] = "reverted"
    write_json(manifest, job)
    return {"job": job["id"], "item": args.item, "status": "reverted", "committed": True}


def cleanup_command(args):
    manifest, job = open_job(args.job)
    refresh_review(manifest, job)
    rows = [
        row for row in selected_rows(job, args.item) if row.get("previewID") and not row.get("cleaned")
        and (args.include_pending or row.get("status") in {"applied", "reverted"} or row.get("review") == "redo")
    ]
    if not args.commit or not rows:
        return {"job": job["id"], "eligible": [row["number"] for row in rows], "removed": 0, "committed": args.commit}
    result = native("cleanup", items=[photo_payload(row) for row in rows])
    for row in rows:
        row["cleaned"] = True
    write_json(manifest, job)
    return {"job": job["id"], "removed": result["removed"], "committed": True}


def replan_command(args):
    _, old = open_job(args.job)
    rows = selected_rows(old, args.item)
    if not args.item:
        rows = [row for row in rows if row.get("review") == "redo" or row["analysis"]["decision"] == "needs-template"]
    if not rows:
        raise WorkflowError("Select item numbers or refresh review first to find redo items")
    args.allow_download |= old["network"]
    args.include_balanced = True
    args.force_landscape |= old["forceLandscape"]
    if rows[0]["source"] == "file":
        return summarize(*create_plan(args, files=[row["id"] for row in rows]))
    return summarize(*create_plan(args, ids=[row["id"] for row in rows]))


def source_database(location):
    library = Path(location).expanduser() if location else Path.home() / "Pictures" / "Photos Library.photoslibrary"
    return str(library.resolve() / "database" / "Photos.sqlite")


def archive_command(args):
    payload = scope_args(args)
    payload["commit"] = args.commit
    if args.wechat:
        payload["db"] = source_database(args.library)
    return native("archive", **payload)


def template_command(args):
    if args.template_action == "list":
        return {"templates": templates()}
    new = template_candidate(args.path)
    existing = templates()
    if args.template_action == "add" and any(item["id"] == new["id"] for item in existing):
        raise WorkflowError("Template ID already exists. Give the new version a unique ID.")
    native("validate", templates=[new])
    if args.template_action == "add":
        current = read_json(CUSTOM_TEMPLATES) if CUSTOM_TEMPLATES.exists() else []
        write_json(CUSTOM_TEMPLATES, [*current, new])
    return {"id": new["id"], "valid": True, "saved": args.template_action == "add"}


def doctor_command(args):
    exe = engine()
    result = {"runtime": str(exe), "state": str(STATE), "templates": native("validate", templates=templates())["templates"]}
    if args.photos:
        result.update(native("doctor"))
    return result


def alfred_command(args):
    args.files = [args.file]
    args.album = None
    args.days = None
    args.include_balanced = True
    args.force_landscape = True
    args.allow_download = False
    args.template = None
    args.limit = 1
    output = plan_command(args)
    row = output["items"][0]
    if not row["preview"]:
        raise WorkflowError(row["reason"])
    return row["preview"]


def in_range(low, high):
    def parse(value):
        number = int(value)
        if not low <= number <= high:
            raise argparse.ArgumentTypeError(f"Expected {low} to {high}")
        return number
    return parse


def options_for_scope(command, limit=12):
    command.add_argument("--days", type=in_range(1, 3650))
    command.add_argument("--album")
    command.add_argument("--limit", type=in_range(1, 2000 if limit == 100 else 40), default=limit)


def options_for_plan(command):
    template = command.add_mutually_exclusive_group()
    template.add_argument("--template")
    template.add_argument("--template-file")
    command.add_argument("--library")
    command.add_argument("--include-wechat", action="store_true")
    command.add_argument("--allow-download", action="store_true")
    command.add_argument("--include-balanced", action="store_true")
    command.add_argument("--force-landscape", action="store_true")


def options_for_job(command, *, multiple=False, commit=False):
    command.add_argument("job")
    if multiple:
        command.add_argument("--item", action="append", type=int)
    if commit:
        command.add_argument("--commit", action="store_true")


def parse_args():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)

    doctor = commands.add_parser("doctor", help="Build and check the local helper")
    doctor.add_argument("--photos", action="store_true")
    doctor.set_defaults(handler=doctor_command)

    plan = commands.add_parser("plan", help="Analyze locally and render eligible previews")
    plan.add_argument("files", nargs="*")
    options_for_scope(plan)
    options_for_plan(plan)
    plan.add_argument("--incremental", action="store_true")
    plan.add_argument("--reset-incremental", action="store_true")
    plan.set_defaults(handler=plan_command)

    replan = commands.add_parser("replan", help="Render a new job from selected or redo items")
    options_for_job(replan, multiple=True)
    options_for_plan(replan)
    replan.set_defaults(handler=replan_command)

    for name, handler in (
        ("publish", publish_command), ("review", review_command), ("apply", apply_command), ("cleanup", cleanup_command),
    ):
        command = commands.add_parser(name)
        options_for_job(command, multiple=name != "review", commit=name != "review")
        if name == "cleanup":
            command.add_argument("--include-pending", action="store_true")
        command.set_defaults(handler=handler)

    revert = commands.add_parser("revert")
    options_for_job(revert, commit=True)
    revert.add_argument("--item", type=int, required=True)
    revert.set_defaults(handler=revert_command)

    archive = commands.add_parser("archive")
    options_for_scope(archive, limit=100)
    archive.add_argument("--wechat", action="store_true")
    archive.add_argument("--library")
    archive.add_argument("--commit", action="store_true")
    archive.set_defaults(handler=archive_command)

    template = commands.add_parser("template")
    template_modes = template.add_subparsers(dest="template_action", required=True)
    for name in ["list", "check", "add"]:
        command = template_modes.add_parser(name)
        if name != "list":
            command.add_argument("path")
    template.set_defaults(handler=template_command)

    alfred = commands.add_parser("alfred-preview")
    alfred.add_argument("file")
    alfred.set_defaults(handler=alfred_command)
    return parser.parse_args()


def main():
    args = parse_args()
    STATE.mkdir(parents=True, mode=0o700, exist_ok=True)
    with (STATE / "workflow.lock").open("a") as lock:
        fcntl.flock(lock.fileno(), fcntl.LOCK_EX)
        result = args.handler(args)
    if isinstance(result, str):
        print(result)
    else:
        print(json.dumps(result, ensure_ascii=False, indent=2, allow_nan=False))


if __name__ == "__main__":
    try:
        main()
    except (WorkflowError, OSError, ValueError, subprocess.SubprocessError) as error:
        print(json.dumps({"error": str(error)}, ensure_ascii=False), file=sys.stderr)
        sys.exit(1)
