#!/usr/bin/env python3
"""Local command and job-state interface for Jingxu Photos."""

import argparse
from collections import Counter
from datetime import datetime, timezone
import errno
import fcntl
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import shutil
import subprocess
import sys
import tempfile
import time
from uuid import uuid4

SKILL = Path(__file__).resolve().parent.parent
NATIVE = SKILL / "scripts" / "native"
BINARY_NAME = "JingxuPhotos"
APP_NAME = "Jingxu Photos.app"
MIN_MACOS_MAJOR = 15
MAX_INCREMENTAL_RETRIES = 3

STATE = Path(
    os.environ.get("JINGXU_PHOTOS_STATE")
    or os.environ.get("MAC_PHOTO_WORKFLOW_STATE")
    or str(Path.home() / "Library" / "Application Support" / "Jingxu Photos")
).expanduser().resolve()
APP = STATE / APP_NAME
EXECUTABLE = APP / "Contents" / "MacOS" / BINARY_NAME
SOURCE_STAMP = APP / "Contents" / "Resources" / "source.sha256"
BUILTIN_TEMPLATES = SKILL / "assets" / "templates.json"
CUSTOM_TEMPLATES = STATE / "templates.json"
RECIPES_FILE = STATE / "recipes.json"
JOB_PATTERN = re.compile(r"[0-9a-f]{12}")
RECIPE_ID_PATTERN = re.compile(r"[a-z0-9-]{1,64}")
TEMPLATE_FIELDS = {
    "id", "terrain", "light", "targetMedian", "maxExposureEV", "maxShadowLift",
    "maxHighlightReduction", "vibrance", "maxAddedHighlightClipping",
}
PARAM_FIELDS = {
    "exposure", "brilliance", "highlights", "shadows", "contrast", "brightness",
    "blackPoint", "saturation", "vibrance", "warmth", "tint", "definition", "sharpness",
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


def ensure_supported_macos():
    if sys.platform != "darwin":
        raise WorkflowError(f"Jingxu Photos requires macOS {MIN_MACOS_MAJOR}.0 or later and Apple Command Line Tools")
    version_str = platform.mac_ver()[0]
    try:
        major = int(version_str.split(".")[0]) if version_str else 0
    except ValueError:
        major = 0
    if major and major < MIN_MACOS_MAJOR:
        raise WorkflowError(
            f"Jingxu Photos requires macOS {MIN_MACOS_MAJOR}.0 or later for HDR Gain Map support (detected macOS {version_str})"
        )


def engine():
    ensure_supported_macos()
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
            "/usr/bin/xcrun", "swiftc", "-O", "-module-cache-path", str(STATE / "swift-cache"),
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
        if action in {"file", "validate", "validate-params"}:
            shell([str(exe), str(request), str(response)], timeout=600)
        else:
            shell(["/usr/bin/open", "-n", "-W", "-a", str(APP), "--args", str(request), str(response)], timeout=1800)
        if not response.is_file():
            raise WorkflowError(
                "The native Photos helper exited before writing a response. "
                "If running inside an agent sandbox, rerun with host permissions so LaunchServices and Photos access are available."
            )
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


def load_recipes():
    return read_json(RECIPES_FILE) if RECIPES_FILE.exists() else []


def require_recipe(name):
    for entry in load_recipes():
        if entry["id"] == name:
            return entry
    raise WorkflowError(f"Unknown recipe: {name}")


def parse_params_file(path):
    absolute = Path(path).expanduser().resolve(strict=True)
    raw = read_json(absolute)
    if not isinstance(raw, dict):
        raise WorkflowError("Parameters file must be a JSON object")
    adjustments = raw.get("adjustments") if isinstance(raw.get("adjustments"), dict) else raw
    unknown = set(adjustments) - PARAM_FIELDS
    if not adjustments or unknown:
        raise WorkflowError(
            f"Parameters must only use iPhone slider fields: {', '.join(sorted(PARAM_FIELDS))}"
        )
    validated = native("validate-params", parameters=adjustments)["parameters"]
    return validated, raw


def save_recipe_entry(recipe_id, adjustments, *, title=None, user_prompt=None, terrain=None, light=None, overwrite=False):
    if not RECIPE_ID_PATTERN.fullmatch(recipe_id):
        raise WorkflowError("Recipe ID must be 1-64 lowercase ASCII letters, digits, or hyphens")
    validated = native("validate-params", parameters=adjustments)["parameters"]
    now = datetime.now(tz=timezone.utc).isoformat()
    current = load_recipes()
    existing_idx = next((i for i, item in enumerate(current) if item["id"] == recipe_id), None)
    if existing_idx is not None and not overwrite:
        raise WorkflowError(f"Recipe ID already exists: {recipe_id}. Use a new versioned ID or --overwrite.")
    entry = {
        "id": recipe_id,
        "title": title or recipe_id,
        "userPrompt": user_prompt or "",
        "terrain": terrain or [],
        "light": light or [],
        "adjustments": validated,
        "createdAt": current[existing_idx]["createdAt"] if existing_idx is not None else now,
        "updatedAt": now,
    }
    if existing_idx is not None:
        current[existing_idx] = entry
    else:
        current.append(entry)
    write_json(RECIPES_FILE, current)
    return entry


def scope_args(args):
    values = {"limit": args.limit}
    shared_album = getattr(args, "shared_album", None)
    if args.days is not None:
        values["days"] = args.days
    elif not getattr(args, "album", None) and not shared_album:
        values["days"] = 7
    if getattr(args, "album", None):
        values["album"] = args.album
    if shared_album:
        values["sharedAlbum"] = shared_album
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


def is_preview_only(row):
    analysis = row["analysis"]
    unsupported_hdr = bool(analysis.get("hdr")) and not bool(analysis.get("hdrGainMap"))
    return bool(
        unsupported_hdr or analysis.get("raw") or row.get("existingEdit")
        or row["source"] not in {"photos", "shared-album"}
    )


def summarize(manifest, job):
    entries = []
    for row in job["items"]:
        analysis = row["analysis"]
        entry = {
            "item": row["number"], "name": row["name"], "source": row["source"],
            "decision": analysis["decision"], "reason": analysis["reason"],
            "terrain": analysis.get("terrain"), "light": analysis.get("light"),
            "template": analysis.get("template"), "recipe": analysis.get("recipe"),
            "preview": analysis.get("preview"), "review": row.get("review"), "status": row.get("status"),
            "blocked": row.get("blocked"),
            "hdr": bool(analysis.get("hdr")),
            "hdrGainMap": bool(analysis.get("hdrGainMap")),
            "raw": bool(analysis.get("raw")),
            "previewOnly": is_preview_only(row),
        }
        if analysis.get("systemCaption"):
            entry["systemCaption"] = analysis["systemCaption"]
        if row.get("userKeywords"):
            entry["userKeywords"] = row["userKeywords"]
        if row.get("userNote"):
            entry["userNote"] = row["userNote"]
        if row.get("needsLLM"):
            entry["needsLLM"] = True
            if analysis.get("parameters"):
                entry["currentParameters"] = analysis["parameters"]
            if analysis.get("before"):
                entry["beforeMetrics"] = analysis["before"]
            if analysis.get("after"):
                entry["afterMetrics"] = analysis["after"]
        if row.get("sharedAlbum"):
            entry["sharedAlbum"] = row["sharedAlbum"]
        if row.get("importedAssetID"):
            entry["importedAssetID"] = row["importedAssetID"]
        if row.get("targetAlbum"):
            entry["targetAlbum"] = row["targetAlbum"]
        entries.append(entry)
    return {
        "job": job["id"], "report": str(manifest), "counts": dict(Counter(row["decision"] for row in entries)),
        "skippedScreenshots": job.get("skippedScreenshots", 0), "skippedWeChat": job.get("skippedWeChat", 0),
        "sourceWarning": job.get("sourceWarning"), "items": entries,
    }


def create_plan(options, *, files=None, ids=None, scope=None):
    trial = getattr(options, "template_file", None)
    params_file = getattr(options, "params_file", None)
    recipe_id = getattr(options, "recipe", None)
    save_recipe_id = getattr(options, "save_recipe", None)
    custom_params = None
    recipe_name = None
    if params_file:
        custom_params, raw_meta = parse_params_file(params_file)
        recipe_name = save_recipe_id or raw_meta.get("id") or Path(params_file).stem
        if save_recipe_id:
            save_recipe_entry(
                save_recipe_id,
                custom_params,
                title=getattr(options, "recipe_title", None) or raw_meta.get("title"),
                user_prompt=getattr(options, "recipe_prompt", None) or raw_meta.get("userPrompt"),
                terrain=raw_meta.get("terrain"),
                light=raw_meta.get("light"),
                overwrite=getattr(options, "overwrite_recipe", False),
            )
    elif recipe_id:
        rec = require_recipe(recipe_id)
        custom_params = rec["adjustments"]
        recipe_name = rec["id"]

    selected = [template_candidate(trial)] if trial else require_template(options.template)
    caps = {entry["id"]: entry["maxAddedHighlightClipping"] for entry in selected}
    job_id = uuid4().hex[:12]
    directory = job_directory(job_id)
    directory.mkdir(parents=True, mode=0o700)
    manifest = directory / "job.json"
    include_wechat = bool(getattr(options, "include_wechat", False))
    scope_dict = scope or {}
    is_shared = bool(scope_dict.get("sharedAlbum") or scope_dict.get("source") == "shared-album")
    payload = {
        "templates": selected, "previewDir": str(directory), "network": options.allow_download,
        "includeBalanced": options.include_balanced, "forceLandscape": options.force_landscape,
    }
    if custom_params is not None:
        payload["parameters"] = custom_params
        payload["recipe"] = recipe_name
    if files is not None:
        payload["files"] = files
    else:
        payload.update(scope_dict)
        if not include_wechat and not is_shared:
            payload["db"] = source_database(getattr(options, "library", None))
        if ids is not None:
            payload["assetIDs"] = ids
    try:
        result = native("file" if files is not None else "photos", **payload)
        for number, row in enumerate(result["items"], 1):
            key = f"{job_id}-{uuid4().hex[:12]}"
            row.update({
                "number": number, "key": key, "filename": f"JingxuPhotos-Preview-{key}.jpg",
                "clippingCap": 0.02 if custom_params is not None else caps.get(row["analysis"].get("template"), 0),
            })
            if row["analysis"].get("preview"):
                path = Path(row["analysis"]["preview"])
                row["previewSHA256"] = hashlib.sha256(path.read_bytes()).hexdigest()
        job = {
            "id": job_id, "network": options.allow_download, "scope": scope_dict,
            "includeBalanced": options.include_balanced, "forceLandscape": options.force_landscape,
            "includeWeChat": include_wechat,
            **({"sharedAlbum": scope_dict["sharedAlbum"]} if scope_dict.get("sharedAlbum") else {}),
            **result,
        }
        write_json(manifest, job)
    except BaseException:
        shutil.rmtree(directory)
        raise
    return manifest, job


def record_applied_for_incremental(asset_ids):
    cursor_path = STATE / "incremental.json"
    if not asset_ids or not cursor_path.exists():
        return
    queue = read_json(cursor_path)
    ignored = list(dict.fromkeys([*queue.get("ignoredApplied", []), *asset_ids]))[-500:]
    queue["ignoredApplied"] = ignored
    write_json(cursor_path, queue)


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
    ignored_applied = set(current.get("ignoredApplied", []))
    fresh_changed = []
    for asset_id in update["changed"]:
        if asset_id in ignored_applied:
            ignored_applied.remove(asset_id)
            continue
        fresh_changed.append(asset_id)
    added = [*current.get("pending", []), *fresh_changed]
    removed = set(update["removed"])
    pending = list(dict.fromkeys(asset for asset in added if asset not in removed))
    retries = {k: v for k, v in current.get("retries", {}).items() if k in pending}
    queue = {
        "cursor": update["cursor"],
        "pending": pending,
        "retries": retries,
        "ignoredApplied": list(ignored_applied)[-500:],
    }
    write_json(cursor_path, queue)
    if not pending:
        return {"job": None, "remaining": 0, "message": "No changed photo records"}
    selected = pending[:args.limit]
    manifest, job = create_plan(args, ids=selected, scope={"limit": len(selected)})
    errored = {row["id"] for row in job["items"] if row["analysis"]["decision"] == "error"}
    requeue = []
    dropped = []
    for item_id in selected:
        if item_id in errored:
            count = retries.get(item_id, 0) + 1
            if count < MAX_INCREMENTAL_RETRIES:
                retries[item_id] = count
                requeue.append(item_id)
            else:
                retries.pop(item_id, None)
                dropped.append(item_id)
        else:
            retries.pop(item_id, None)
    queue["pending"] = pending[args.limit:] + requeue
    queue["retries"] = retries
    write_json(cursor_path, queue)
    summary = {**summarize(manifest, job), "remaining": len(queue["pending"])}
    if dropped:
        summary["droppedErrors"] = dropped
    return summary


def plan_command(args):
    shared_album = getattr(args, "shared_album", None)
    if getattr(args, "incremental", False) or getattr(args, "reset_incremental", False):
        if args.files or args.album or shared_album:
            raise WorkflowError("Incremental planning uses the system library. Use a normal plan for particular files or albums.")
        return incremental_plan(args)
    if sum(bool(source) for source in (args.files, args.album, shared_album)) > 1:
        raise WorkflowError("Select Finder files, one regular album, or one shared album")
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
    payload["source"] = row["source"]
    for field in ["parameters", "hdr", "hdrGainMap", "raw", "recipe"]:
        if row["analysis"].get(field) is not None:
            payload[field] = row["analysis"].get(field)
    if row.get("sharedAlbum"):
        payload["sharedAlbum"] = row["sharedAlbum"]
    if row.get("importedAssetID"):
        payload["importedAssetID"] = row["importedAssetID"]
    payload["clippingCap"] = row["clippingCap"]
    payload["version"] = row["version"]
    return payload


def publishable(row):
    analysis = row["analysis"]
    return row["source"] in {"photos", "shared-album"} and bool(analysis.get("preview")) and not is_preview_only(row) and not row.get("cleaned")


def refresh_review(manifest, job, *, sync_pending=True, clean_rejected=True, library=None):
    chosen = [row for row in job["items"] if row.get("previewID") and not row.get("cleaned")]
    if not chosen:
        return {}
    review_items = [
        {
            "previewID": row["previewID"],
            "filename": row["filename"],
            **({"originalID": row["id"]} if row.get("source") == "photos" else {}),
        }
        for row in chosen
    ]
    response = native(
        "review",
        items=review_items,
        db=source_database(library),
        syncPending=sync_pending,
        cleanRejected=clean_rejected,
    )
    by_preview = {entry["previewID"]: entry for entry in response["items"]}
    rejected_ids = []
    for row in chosen:
        info = by_preview[row["previewID"]]
        row["review"] = info["decision"]
        row["systemKeywords"] = info.get("systemKeywords", [])
        row["userKeywords"] = info.get("userKeywords", [])
        row["userNote"] = info.get("userNote", "")
        row["needsLLM"] = bool(info.get("needsLLM", False))
        if info.get("previewDeleted"):
            row["cleaned"] = True
        if info["decision"] == "rejected":
            rejected_ids.append(row["id"])
    write_json(manifest, job)
    record_applied_for_incremental(rejected_ids)
    return response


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
        if row.get("source") == "photos":
            record["originalID"] = row["id"]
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
        "pairedOriginalsAdded": result.get("pairedOriginalsAdded", 0),
        "albums": result.get("albums"), "committed": True,
    }


def review_command(args):
    manifest, job = open_job(args.job)
    meta = refresh_review(
        manifest,
        job,
        sync_pending=not getattr(args, "no_sync_pending", False),
        clean_rejected=not getattr(args, "keep_rejected", False),
        library=getattr(args, "library", None),
    )
    out = summarize(manifest, job)
    if meta:
        out["removedFromPending"] = meta.get("removedFromPending", 0)
        out["rejectedDeleted"] = meta.get("rejectedDeleted", 0)
        if meta.get("annotationWarning"):
            out["annotationWarning"] = meta["annotationWarning"]
        if meta.get("rejectedCleanupWarning"):
            out["rejectedCleanupWarning"] = meta["rejectedCleanupWarning"]
    return out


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
    delete_previews = not getattr(args, "keep_previews", False)
    result = native("apply", items=[prepare_apply(row) for row in rows], network=job["network"], deletePreviews=delete_previews)
    by_key = {item["key"]: item for item in result["items"]}
    outcomes = []
    applied_ids = []
    for row in rows:
        outcome = by_key[row["key"]]
        row["status"] = outcome["status"]
        row["blocked"] = outcome.get("reason")
        if outcome.get("importedAssetID"):
            row["importedAssetID"] = outcome["importedAssetID"]
        if outcome.get("targetAlbum"):
            row["targetAlbum"] = outcome["targetAlbum"]
        if outcome.get("previewDeleted"):
            row["cleaned"] = True
        if outcome["status"] == "applied":
            applied_ids.append(row.get("importedAssetID") or row["id"])
        visible = {key: value for key, value in outcome.items() if key != "key"}
        outcomes.append({"item": row["number"], **visible})
    write_json(manifest, job)
    record_applied_for_incremental(applied_ids)
    out = {"job": job["id"], "items": outcomes, "previewsDeleted": result.get("previewsDeleted", 0), "committed": True}
    if result.get("previewCleanupWarning"):
        out["previewCleanupWarning"] = result["previewCleanupWarning"]
    return out


def revert_command(args):
    manifest, job = open_job(args.job)
    row = selected_rows(job, [args.item])[0]
    if row.get("status") == "reverted":
        return {"job": job["id"], "item": args.item, "status": "already reverted"}
    if row.get("status") != "applied":
        raise WorkflowError("Only a documented writeback from this job can be reverted")
    if not args.commit:
        return {"job": job["id"], "item": args.item, "canRevert": True, "committed": False}
    target_id = row.get("importedAssetID") or row["id"]
    native("revert", id=target_id, key=row["key"])
    row["status"] = "reverted"
    write_json(manifest, job)
    return {"job": job["id"], "item": args.item, "status": "reverted", "committed": True}


def cleanup_command(args):
    if getattr(args, "all_review_albums", False):
        return native("cleanup-albums", commit=args.commit, ensureAlbums=True)
    if not args.job:
        raise WorkflowError("Provide a JOB ID or pass --all-review-albums")
    manifest, job = open_job(args.job)
    refresh_review(manifest, job, clean_rejected=False)
    rows = [
        row for row in selected_rows(job, args.item) if row.get("previewID") and not row.get("cleaned")
        and (args.include_pending or row.get("status") in {"applied", "reverted"} or row.get("review") in {"redo", "rejected"})
    ]
    if not args.commit or not rows:
        return {"job": job["id"], "eligible": [row["number"] for row in rows], "removed": 0, "committed": args.commit}
    cleanup_items = [
        {**photo_payload(row), **({"originalID": row["id"]} if row.get("source") == "photos" else {})}
        for row in rows
    ]
    result = native("cleanup", items=cleanup_items)
    for row in rows:
        row["cleaned"] = True
    write_json(manifest, job)
    return {
        "job": job["id"],
        "removed": result["removed"],
        "unlinkedOriginals": result.get("unlinkedOriginals", 0),
        "committed": True,
    }


def replan_command(args):
    _, old = open_job(args.job)
    rows = selected_rows(old, args.item)
    if not args.item:
        rows = [row for row in rows if row.get("review") == "redo" or row["analysis"]["decision"] == "needs-template"]
    if not rows:
        raise WorkflowError("Select item numbers or refresh review first to find redo items")
    args.allow_download |= bool(old.get("network", False))
    args.include_balanced = True
    args.force_landscape |= bool(old.get("forceLandscape", False))
    args.include_wechat |= bool(old.get("includeWeChat", False))
    if rows[0]["source"] == "file":
        return summarize(*create_plan(args, files=[row["id"] for row in rows]))
    if rows[0]["source"] == "shared-album":
        scope = {"limit": len(rows), "source": "shared-album"}
        shared_name = old.get("sharedAlbum") or rows[0].get("sharedAlbum")
        if shared_name:
            scope["sharedAlbum"] = shared_name
        return summarize(*create_plan(args, ids=[row["id"] for row in rows], scope=scope))
    return summarize(*create_plan(args, ids=[row["id"] for row in rows], scope={"limit": len(rows)}))


def source_database(location):
    library = Path(location).expanduser() if location else Path.home() / "Pictures" / "Photos Library.photoslibrary"
    return str(library.resolve() / "database" / "Photos.sqlite")


def parse_date_timestamp(text, *, end_of_day=False):
    try:
        parsed = datetime.strptime(text, "%Y-%m-%d")
    except ValueError as error:
        raise WorkflowError(f"Expected YYYY-MM-DD date, got: {text}") from error
    if end_of_day:
        parsed = parsed.replace(hour=23, minute=59, second=59)
    return parsed.astimezone().timestamp()


def trips_command(args):
    payload = {
        "limit": args.limit,
        "includeScreenshots": args.include_screenshots,
        "includeVideos": args.include_videos,
        "includeHome": getattr(args, "include_home", False),
        "cachePath": str(STATE / "geocode-cache.json"),
        "commit": args.commit,
    }
    if args.from_date:
        payload["fromTimestamp"] = parse_date_timestamp(args.from_date, end_of_day=False)
    if args.to_date:
        payload["toTimestamp"] = parse_date_timestamp(args.to_date, end_of_day=True)
    if args.days is not None:
        payload["days"] = args.days
    elif not args.from_date and not args.to_date:
        payload["days"] = 90
    if args.place:
        payload["places"] = args.place
    if args.exclude_place:
        payload["excludePlaces"] = args.exclude_place
    if args.min_photos is not None:
        payload["minPhotos"] = args.min_photos
    if args.folder:
        payload["folder"] = args.folder
    return native("trips", **payload)


def archive_command(args):
    payload = scope_args(args)
    payload["commit"] = args.commit
    wechat_only = getattr(args, "wechat_only", False)
    if wechat_only:
        payload["screenshots"] = False
    if args.wechat or wechat_only:
        payload["db"] = source_database(args.library)
        if getattr(args, "wechat_album", None):
            payload["wechatAlbum"] = args.wechat_album
    return native("archive", **payload)


def recipe_command(args):
    action = args.recipe_action
    if action == "list":
        return {"recipes": load_recipes()}
    if action == "show":
        return require_recipe(args.name)
    if action == "remove":
        current = load_recipes()
        remaining = [entry for entry in current if entry["id"] != args.name]
        if len(remaining) == len(current):
            raise WorkflowError(f"Recipe not found: {args.name}")
        write_json(RECIPES_FILE, remaining)
        return {"id": args.name, "removed": True}
    adjustments, raw_meta = parse_params_file(args.path)
    recipe_id = args.id or raw_meta.get("id")
    if not recipe_id:
        raise WorkflowError("Provide --id or include an 'id' field in the recipe JSON")
    entry = save_recipe_entry(
        recipe_id,
        adjustments,
        title=args.title or raw_meta.get("title"),
        user_prompt=args.prompt or raw_meta.get("userPrompt"),
        terrain=args.terrain or raw_meta.get("terrain"),
        light=args.light or raw_meta.get("light"),
        overwrite=args.overwrite,
    )
    return {"recipe": entry, "saved": True}


def template_command(args):
    if args.template_action == "list":
        return {"templates": templates()}
    if args.template_action == "remove":
        builtin_ids = {entry["id"] for entry in read_json(BUILTIN_TEMPLATES)}
        if args.name in builtin_ids:
            raise WorkflowError(f"Built-in template cannot be removed: {args.name}")
        current = read_json(CUSTOM_TEMPLATES) if CUSTOM_TEMPLATES.exists() else []
        remaining = [entry for entry in current if entry["id"] != args.name]
        if len(remaining) == len(current):
            raise WorkflowError(f"Custom template not found: {args.name}")
        write_json(CUSTOM_TEMPLATES, remaining)
        return {"id": args.name, "removed": True}
    new = template_candidate(args.path)
    existing = templates()
    if args.template_action == "add" and any(item["id"] == new["id"] for item in existing):
        raise WorkflowError("Template ID already exists. Give the new version a unique ID.")
    native("validate", templates=[new])
    if args.template_action == "add":
        current = read_json(CUSTOM_TEMPLATES) if CUSTOM_TEMPLATES.exists() else []
        write_json(CUSTOM_TEMPLATES, [*current, new])
    return {"id": new["id"], "valid": True, "saved": args.template_action == "add"}


def directory_bytes(path):
    total = 0
    for item in path.rglob("*"):
        if item.is_file():
            try:
                total += item.stat().st_size
            except OSError:
                pass
    return total


def jobs_command(args):
    jobs_root = STATE / "jobs"
    if not jobs_root.is_dir():
        return {"jobs": [], "totalBytes": 0}
    entries = []
    for child in jobs_root.iterdir():
        if not child.is_dir() or not JOB_PATTERN.fullmatch(child.name):
            continue
        manifest = child / "job.json"
        if not manifest.is_file():
            continue
        try:
            stat = manifest.stat()
            job = read_json(manifest)
        except (OSError, ValueError):
            continue
        items = job.get("items", [])
        active_previews = sum(
            1 for row in items
            if row.get("previewID") and not row.get("cleaned") and row.get("status") not in {"applied", "reverted"}
        )
        entries.append({
            "job": job.get("id", child.name),
            "updatedAt": datetime.fromtimestamp(stat.st_mtime, tz=timezone.utc).isoformat(),
            "mtime": stat.st_mtime,
            "items": len(items),
            "decisions": dict(Counter(row.get("analysis", {}).get("decision", "unknown") for row in items)),
            "statuses": dict(Counter(row["status"] for row in items if row.get("status"))),
            "activePhotosPreviews": active_previews,
            "bytes": directory_bytes(child),
        })
    entries.sort(key=lambda item: item["mtime"], reverse=True)
    total_bytes = sum(item["bytes"] for item in entries)
    visible = [{k: v for k, v in item.items() if k != "mtime"} for item in entries[:args.limit]]
    return {"jobs": visible, "totalJobs": len(entries), "totalBytes": total_bytes}


def prune_command(args):
    jobs_root = STATE / "jobs"
    if not jobs_root.is_dir():
        return {"eligible": [], "removed": 0, "freedBytes": 0, "committed": args.commit}
    cutoff = time.time() - (args.days * 86_400)
    eligible = []
    skipped_active = []
    for child in sorted(jobs_root.iterdir(), key=lambda p: p.name):
        if not child.is_dir() or not JOB_PATTERN.fullmatch(child.name):
            continue
        manifest = child / "job.json"
        try:
            mtime = manifest.stat().st_mtime if manifest.is_file() else child.stat().st_mtime
        except OSError:
            continue
        if mtime > cutoff:
            continue
        has_active_review = False
        if manifest.is_file():
            try:
                job = read_json(manifest)
                has_active_review = any(
                    row.get("previewID") and not row.get("cleaned") and row.get("status") not in {"applied", "reverted"}
                    for row in job.get("items", [])
                )
            except (OSError, ValueError):
                has_active_review = False
        if has_active_review and not args.force:
            skipped_active.append(child.name)
            continue
        eligible.append((child, directory_bytes(child)))
    freed = sum(size for _, size in eligible)
    if args.commit:
        for child, _ in eligible:
            shutil.rmtree(child, ignore_errors=True)
    return {
        "eligible": [child.name for child, _ in eligible],
        "skippedActiveReview": skipped_active,
        "removed": len(eligible) if args.commit else 0,
        "freedBytes": freed if args.commit else 0,
        "estimatedBytes": freed,
        "committed": args.commit,
    }


def doctor_command(args):
    exe = engine()
    result = {
        "runtime": str(exe),
        "state": str(STATE),
        "macOS": platform.mac_ver()[0],
        "templates": native("validate", templates=templates())["templates"],
    }
    if args.photos:
        result.update(native("doctor"))
    return result


def shared_albums_command(_args):
    return native("shared-albums")


def alfred_command(args):
    args.files = [args.file]
    args.album = None
    args.shared_album = None
    args.days = None
    args.include_balanced = True
    args.force_landscape = True
    args.include_wechat = False
    args.allow_download = False
    args.template = None
    args.template_file = None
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
    template.add_argument("--recipe", help="Reuse a saved LLM/custom iPhone-slider recipe by ID")
    template.add_argument("--params-file", help="Apply explicit iPhone-slider (-100..100) JSON parameters")
    command.add_argument("--save-recipe", help="Save --params-file parameters as a reusable recipe ID")
    command.add_argument("--recipe-title", help="Human-readable title when saving a recipe")
    command.add_argument("--recipe-prompt", help="Original user keywords/caption when saving a recipe")
    command.add_argument("--overwrite-recipe", action="store_true")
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
    plan.add_argument("--shared-album", help="Scan an iCloud Shared Album (clones approved items into personal library on apply)")
    options_for_plan(plan)
    plan.add_argument("--incremental", action="store_true")
    plan.add_argument("--reset-incremental", action="store_true")
    plan.set_defaults(handler=plan_command)

    shared_albums = commands.add_parser("shared-albums", help="List available iCloud Shared Albums")
    shared_albums.set_defaults(handler=shared_albums_command)

    replan = commands.add_parser("replan", help="Render a new job from selected or redo items")
    options_for_job(replan, multiple=True)
    options_for_plan(replan)
    replan.set_defaults(handler=replan_command)

    for name, handler in (
        ("publish", publish_command), ("review", review_command), ("apply", apply_command), ("cleanup", cleanup_command),
    ):
        command = commands.add_parser(name)
        if name == "cleanup":
            command.add_argument("job", nargs="?")
            command.add_argument("--item", action="append", type=int)
            command.add_argument("--commit", action="store_true")
            command.add_argument("--include-pending", action="store_true")
            command.add_argument("--all-review-albums", action="store_true", help="Clean all managed previews and unlink originals across all 4 review albums")
        else:
            options_for_job(command, multiple=name != "review", commit=name != "review")
            if name == "review":
                command.add_argument("--no-sync-pending", action="store_true", help="Do not auto-remove decided items from 待审核")
                command.add_argument("--keep-rejected", action="store_true", help="Keep rejected previews instead of auto-deleting")
                command.add_argument("--library")
            if name == "apply":
                command.add_argument("--keep-previews", action="store_true", help="Keep approved preview assets instead of auto-deleting after apply")
        command.set_defaults(handler=handler)

    revert = commands.add_parser("revert")
    options_for_job(revert, commit=True)
    revert.add_argument("--item", type=int, required=True)
    revert.set_defaults(handler=revert_command)

    archive = commands.add_parser("archive")
    options_for_scope(archive, limit=100)
    archive.add_argument("--wechat", action="store_true", help="Also file WeChat-saved photos into the WeChat album")
    archive.add_argument("--wechat-only", action="store_true", help="Only file WeChat-saved photos (skip screenshots)")
    archive.add_argument("--wechat-album", help="Custom album title for WeChat photos (default: 微信图片)")
    archive.add_argument("--library")
    archive.add_argument("--commit", action="store_true")
    archive.set_defaults(handler=archive_command)

    trips = commands.add_parser("trips", help="Auto-discover cities from GPS and group photos by month (YYYY.M·地点)")
    trips.add_argument("--days", type=in_range(1, 3650))
    trips.add_argument("--from", dest="from_date", help="Start date YYYY-MM-DD (inclusive)")
    trips.add_argument("--to", dest="to_date", help="End date YYYY-MM-DD (inclusive)")
    trips.add_argument("--place", action="append", help="Optional: narrow to specific place/city name(s)")
    trips.add_argument("--exclude-place", action="append", help="Optional: manually exclude additional place/city name(s)")
    trips.add_argument("--include-home", action="store_true", help="Also include the auto-detected home city in trip albums")
    trips.add_argument("--folder", help="Optional Apple Photos folder to nest created YYYY.M·地点 albums under")
    trips.add_argument("--min-photos", type=in_range(1, 500), help="Minimum photos per monthly group")
    trips.add_argument("--include-screenshots", action="store_true")
    trips.add_argument("--include-videos", action="store_true")
    trips.add_argument("--limit", type=in_range(1, 5000), default=1000)
    trips.add_argument("--commit", action="store_true")
    trips.set_defaults(handler=trips_command)

    template = commands.add_parser("template")
    template_modes = template.add_subparsers(dest="template_action", required=True)
    template_modes.add_parser("list")
    for name in ["check", "add"]:
        command = template_modes.add_parser(name)
        command.add_argument("path")
    remove = template_modes.add_parser("remove")
    remove.add_argument("name")
    template.set_defaults(handler=template_command)

    recipe = commands.add_parser("recipe", help="Manage saved LLM/custom iPhone-slider editing recipes")
    recipe_modes = recipe.add_subparsers(dest="recipe_action", required=True)
    recipe_modes.add_parser("list")
    r_show = recipe_modes.add_parser("show")
    r_show.add_argument("name")
    r_save = recipe_modes.add_parser("save")
    r_save.add_argument("path")
    r_save.add_argument("--id")
    r_save.add_argument("--title")
    r_save.add_argument("--prompt")
    r_save.add_argument("--terrain", action="append")
    r_save.add_argument("--light", action="append")
    r_save.add_argument("--overwrite", action="store_true")
    r_remove = recipe_modes.add_parser("remove")
    r_remove.add_argument("name")
    recipe.set_defaults(handler=recipe_command)

    jobs = commands.add_parser("jobs", help="List recent local jobs and cache usage")
    jobs.add_argument("--limit", type=in_range(1, 200), default=20)
    jobs.set_defaults(handler=jobs_command)

    prune = commands.add_parser("prune", help="Remove old local job caches without touching Photos")
    prune.add_argument("--days", type=in_range(0, 3650), default=14)
    prune.add_argument("--force", action="store_true")
    prune.add_argument("--commit", action="store_true")
    prune.set_defaults(handler=prune_command)

    alfred = commands.add_parser("alfred-preview")
    alfred.add_argument("file")
    alfred.set_defaults(handler=alfred_command)
    return parser.parse_args()


def acquire_lock(lock_file, timeout=15.0):
    deadline = time.monotonic() + timeout
    while True:
        try:
            fcntl.flock(lock_file.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
            return
        except OSError as error:
            if error.errno not in {errno.EAGAIN, errno.EACCES}:
                raise
            if time.monotonic() >= deadline:
                raise WorkflowError(
                    "Another Jingxu Photos command is currently running. "
                    "Check for a pending macOS Photos dialog or ongoing download, then retry."
                ) from error
            time.sleep(0.15)


def main():
    args = parse_args()
    STATE.mkdir(parents=True, mode=0o700, exist_ok=True)
    lock_timeout = float(os.environ.get("JINGXU_PHOTOS_LOCK_TIMEOUT", "15"))
    with (STATE / "workflow.lock").open("a") as lock:
        acquire_lock(lock, timeout=lock_timeout)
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
