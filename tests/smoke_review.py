"""Exercise review state, HDR/RAW gating, replan, incremental queue, templates, and pruning."""

import argparse
import importlib.util
import os
from pathlib import Path
import sys
import tempfile
import time

sys.dont_write_bytecode = True
module = Path(__file__).resolve().parents[1] / "scripts" / "workflow.py"

with tempfile.TemporaryDirectory(prefix="jingxu-state-check-") as temp:
    os.environ["JINGXU_PHOTOS_STATE"] = temp
    os.environ.pop("MAC_PHOTO_WORKFLOW_STATE", None)
    spec = importlib.util.spec_from_file_location("photo_workflow", module)
    workflow = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(workflow)

    # 1. Core review lifecycle + HDR Gain Map allowed + non-gain-map HDR & RAW blocked
    path = workflow.job_directory("123456abcdef")
    path.mkdir(parents=True)
    preview = path / "fixture.jpg"
    preview.write_bytes(b"synthetic-test-only")
    sha = workflow.hashlib.sha256(preview.read_bytes()).hexdigest()

    row_hdr_gm = {
        "id": "original-hdr-gm", "source": "photos", "name": "hdr_gm.heic", "key": "123456abcdef-0001", "number": 1,
        "filename": "JingxuPhotos-Preview-123456abcdef-0001.jpg", "clippingCap": 0.002,
        "previewSHA256": sha, "version": "current",
        "analysis": {
            "preview": str(preview), "parameters": {"exposureEV": 0.1}, "decision": "preview", "reason": "",
            "hdr": True, "hdrGainMap": True, "raw": False,
        },
    }
    row_hdr_nogm = {
        "id": "original-hdr-nogm", "source": "photos", "name": "hdr_nogm.heic", "key": "123456abcdef-0002", "number": 2,
        "filename": "JingxuPhotos-Preview-123456abcdef-0002.jpg", "clippingCap": 0.002,
        "previewSHA256": sha, "version": "current",
        "analysis": {
            "preview": str(preview), "parameters": {"exposureEV": 0.1}, "decision": "preview", "reason": "",
            "hdr": True, "hdrGainMap": False, "raw": False,
        },
    }
    row_raw = {
        "id": "original-raw", "source": "photos", "name": "photo.dng", "key": "123456abcdef-0003", "number": 3,
        "filename": "JingxuPhotos-Preview-123456abcdef-0003.jpg", "clippingCap": 0.002,
        "previewSHA256": sha, "version": "current",
        "analysis": {
            "preview": str(preview), "parameters": {"exposureEV": 0.1}, "decision": "preview", "reason": "",
            "hdr": True, "hdrGainMap": False, "raw": True,
        },
    }
    manifest = path / "job.json"
    workflow.write_json(
        manifest,
        {"id": path.name, "items": [row_hdr_gm, row_hdr_nogm, row_raw], "network": False, "forceLandscape": False, "includeWeChat": True},
    )

    decision = "pending"
    calls = []
    last_photos_payload = {}

    def native(action, **data):
        calls.append((action, data))
        if action == "publish":
            assert data["items"][0]["originalID"] == "original-hdr-gm"
            return {"items": [{"key": row_hdr_gm["key"], "previewID": "generated-preview"}], "pairedOriginalsAdded": 1}
        if action == "review":
            pid = data["items"][0]["previewID"] if "items" in data else data["previewIDs"][0]
            return {
                "items": [{
                    "previewID": pid,
                    "decision": decision,
                    "systemKeywords": ["jx:预览", "jx:曝光+12"],
                    "userKeywords": ["偏暖一点"] if decision == "redo" else [],
                    "userNote": "天空压暗" if decision == "redo" else "",
                    "needsLLM": decision == "redo",
                }],
                "removedFromPending": 2 if decision in {"approved", "redo"} else 0,
            }
        if action == "validate-params":
            return {"valid": True, "parameters": data["parameters"]}
        if action == "apply":
            assert data["items"][0]["version"] == "current"
            assert data["items"][0]["hdr"] is True
            assert data["items"][0]["hdrGainMap"] is True
            assert data["deletePreviews"] is True
            return {"items": [{"key": row_hdr_gm["key"], "status": "applied", "hdrPreserved": True}], "previewsDeleted": 0}
        if action == "revert":
            assert data == {"id": "original-hdr-gm", "key": row_hdr_gm["key"]}
            return {"status": "reverted"}
        if action == "cleanup":
            assert data["items"][0]["previewID"] == "generated-preview"
            return {"removed": 1}
        if action == "photos":
            last_photos_payload.clear()
            last_photos_payload.update(data)
            ids = data.get("assetIDs", [])
            items = []
            for idx, aid in enumerate(ids):
                items.append({
                    "id": aid, "name": f"img_{idx}.heic", "source": "photos", "version": "v1",
                    "analysis": {
                        "decision": "error" if aid == "broken-asset" else "preview",
                        "reason": "broken" if aid == "broken-asset" else "ok",
                        "preview": None if aid == "broken-asset" else str(preview),
                        "hdr": False, "hdrGainMap": False, "raw": False,
                    },
                })
            return {"items": items, "skippedScreenshots": 0, "skippedManagedPreviews": 0, "skippedWeChat": 0}
        if action == "incremental":
            return {"cursor": "tok-2", "changed": ["original-hdr-gm", "broken-asset", "good-asset"], "removed": []}
        if action == "validate":
            return {"templates": [t["id"] for t in data["templates"]]}
        raise AssertionError(action)

    workflow.native = native

    # Only Gain Map HDR item #1 should be publishable; non-gain-map HDR (#2) and RAW (#3) are preview-only
    args = argparse.Namespace(job=path.name, item=None, commit=False, include_pending=False)
    assert workflow.publish_command(args)["publishable"] == [1]
    assert calls == []
    summary = workflow.summarize(manifest, workflow.read_json(manifest))
    assert summary["items"][0]["previewOnly"] is False and summary["items"][0]["hdrGainMap"] is True
    assert summary["items"][1]["previewOnly"] is True
    assert summary["items"][2]["previewOnly"] is True and summary["items"][2]["raw"] is True

    # Modified preview rejection
    args.commit = True
    preview.write_bytes(b"changed")
    try:
        workflow.publish_command(args)
    except workflow.WorkflowError as error:
        assert "changed" in str(error)
    else:
        raise AssertionError("Altered preview accepted")
    assert calls == []

    # Publish, conflict rejection, one-time apply, revert, cleanup
    preview.write_bytes(b"synthetic-test-only")
    assert workflow.publish_command(args)["published"] == [1]
    assert workflow.apply_command(args)["items"] == []
    decision = "conflict"
    assert workflow.apply_command(args)["items"] == []
    decision = "approved"
    args.commit = False
    assert workflow.apply_command(args)["ready"] == [1]
    args.commit = True
    # Seed incremental.json before apply so record_applied_for_incremental tracks applied IDs
    workflow.write_json(workflow.STATE / "incremental.json", {"cursor": "tok-1", "pending": [], "retries": {}, "ignoredApplied": []})
    applied = workflow.apply_command(args)["items"]
    assert applied == [{"item": 1, "status": "applied", "hdrPreserved": True}]
    assert workflow.apply_command(args)["items"] == []
    assert [name for name, _ in calls].count("apply") == 1

    # Incremental skips just-applied ID ("original-hdr-gm") and caps retries for "broken-asset"
    inc_args = argparse.Namespace(
        files=[], album=None, days=7, limit=12, template=None, template_file=None,
        library=None, include_wechat=False, allow_download=False, include_balanced=False,
        force_landscape=False, incremental=True, reset_incremental=False,
    )
    inc1 = workflow.plan_command(inc_args)
    assert [it["name"] for it in inc1["items"]] == ["img_0.heic", "img_1.heic"]  # broken-asset & good-asset only
    assert inc1["remaining"] == 1  # broken-asset requeued (attempt 1)
    inc2 = workflow.plan_command(inc_args)
    assert inc2["remaining"] == 1  # attempt 2
    inc3 = workflow.plan_command(inc_args)
    assert inc3["remaining"] == 0 and inc3.get("droppedErrors") == ["broken-asset"]  # dropped at attempt 3

    # Replan with >12 items does NOT truncate at 12 and inherits includeWeChat=True
    big_job_dir = workflow.job_directory("abcdef123456")
    big_job_dir.mkdir(parents=True)
    big_items = [
        {
            "id": f"asset-{i}", "source": "photos", "name": f"p{i}.heic", "key": f"abcdef123456-{i:04d}",
            "number": i, "filename": f"JingxuPhotos-Preview-abcdef123456-{i:04d}.jpg", "clippingCap": 0.002,
            "version": "v1", "review": "redo",
            "analysis": {"decision": "preview", "reason": "", "preview": str(preview), "hdr": False, "hdrGainMap": False, "raw": False},
        }
        for i in range(1, 16)
    ]
    workflow.write_json(
        big_job_dir / "job.json",
        {"id": "abcdef123456", "items": big_items, "network": False, "forceLandscape": False, "includeWeChat": True},
    )
    replan_args = argparse.Namespace(
        job="abcdef123456", item=None, template=None, template_file=None, library=None,
        include_wechat=False, allow_download=False, include_balanced=False, force_landscape=False,
    )
    replanned = workflow.replan_command(replan_args)
    assert len(replanned["items"]) == 15
    assert last_photos_payload["limit"] == 15
    assert "db" not in last_photos_payload  # inherited includeWeChat=True

    # Revert & cleanup
    args.item = 1
    assert workflow.revert_command(args)["status"] == "reverted"
    assert workflow.revert_command(args)["status"] == "already reverted"
    args.item = None
    assert workflow.cleanup_command(args)["removed"] == 1
    assert workflow.cleanup_command(args)["removed"] == 0

    # Template add + remove + builtin protection
    tpl_path = Path(temp) / "custom-tpl.json"
    workflow.write_json(tpl_path, {
        "id": "test-custom-v1", "terrain": ["mountain"], "light": ["dim"],
        "targetMedian": 0.43, "maxExposureEV": 0.25, "maxShadowLift": 0.12,
        "maxHighlightReduction": 0.12, "vibrance": 0.02, "maxAddedHighlightClipping": 0.002,
    })
    assert workflow.template_command(argparse.Namespace(template_action="add", path=str(tpl_path)))["saved"] is True
    assert workflow.template_command(argparse.Namespace(template_action="remove", name="test-custom-v1"))["removed"] is True
    try:
        workflow.template_command(argparse.Namespace(template_action="remove", name="natural-dim"))
    except workflow.WorkflowError as error:
        assert "Built-in" in str(error)
    else:
        raise AssertionError("Built-in template removed")

    # Jobs & prune
    jobs_out = workflow.jobs_command(argparse.Namespace(limit=20))
    assert jobs_out["totalJobs"] >= 2
    old_time = time.time() - 30 * 86_400
    os.utime(manifest, (old_time, old_time))
    prune_dry = workflow.prune_command(argparse.Namespace(days=14, force=False, commit=False))
    assert "123456abcdef" in prune_dry["eligible"] and prune_dry["removed"] == 0
    prune_real = workflow.prune_command(argparse.Namespace(days=14, force=False, commit=True))
    assert prune_real["removed"] >= 1 and not path.exists()

    # Shared album lifecycle: list -> plan -> publish -> partial-fail apply keeps importedAssetID -> retry apply -> replan -> revert -> cleanup
    shared_state = {"attempt": 0}
    reverted_ids = []
    shared_preview = Path(temp) / "shared_preview.jpg"
    shared_preview.write_bytes(b"shared-preview-bytes")

    def shared_native(action, **data):
        if action == "shared-albums":
            return {"albums": [{"title": "家庭旅行", "images": 3}]}
        if action == "photos":
            last_photos_payload.clear()
            last_photos_payload.update(data)
            assert data.get("sharedAlbum") == "家庭旅行"
            assert "db" not in data
            return {
                "items": [{
                    "id": "shared-asset-1", "name": "IMG_SHARED.JPG", "source": "shared-album",
                    "sharedAlbum": "家庭旅行", "version": "sv1",
                    "analysis": {
                        "decision": "preview", "reason": "ok", "preview": str(shared_preview),
                        "parameters": {"exposureEV": 0.15, "shadowLift": 0.08, "highlightReduction": 0.05, "vibrance": 0.02},
                        "hdr": False, "hdrGainMap": False, "raw": False,
                    },
                }],
                "skippedScreenshots": 0, "skippedManagedPreviews": 0, "skippedWeChat": 0,
            }
        if action == "publish":
            return {"items": [{"key": data["items"][0]["key"], "previewID": "shared-preview-id"}]}
        if action == "review":
            pid = data["items"][0]["previewID"] if "items" in data else data["previewIDs"][0]
            return {"items": [{"previewID": pid, "decision": "approved", "systemKeywords": [], "userKeywords": [], "userNote": "", "needsLLM": False}], "removedFromPending": 1}
        if action == "validate-params":
            return {"valid": True, "parameters": data["parameters"]}
        if action == "apply":
            shared_state["attempt"] += 1
            item = data["items"][0]
            assert item["source"] == "shared-album"
            assert item["sharedAlbum"] == "家庭旅行"
            if shared_state["attempt"] == 1:
                assert "importedAssetID" not in item
                return {"items": [{"key": item["key"], "status": "blocked", "reason": "transient", "importedAssetID": "personal-clone-99"}]}
            assert item["importedAssetID"] == "personal-clone-99"
            return {"items": [{"key": item["key"], "status": "applied", "importedAssetID": "personal-clone-99", "targetAlbum": "共享修图 · 家庭旅行"}]}
        if action == "revert":
            reverted_ids.append(data["id"])
            return {"status": "reverted"}
        if action == "cleanup":
            return {"removed": 1}
        if action == "cleanup-albums":
            return {"eligiblePreviews": 2, "eligibleUnlinkedOriginals": 1, "removed": 2 if data["commit"] else 0, "unlinkedOriginals": 1 if data["commit"] else 0, "committed": data["commit"]}
        if action == "archive":
            last_photos_payload.clear()
            last_photos_payload.update(data)
            return {"scanned": 10, "groups": [{"album": data.get("wechatAlbum", "微信图片"), "matched": 2, "toAdd": 2}], "committed": data["commit"]}
        if action == "trips":
            last_photos_payload.clear()
            last_photos_payload.update(data)
            return {
                "scanned": 20, "withLocation": 12, "withoutLocation": 8,
                "groups": [
                    {"album": "2026.7·南京", "year": 2026, "month": 7, "place": "南京", "matched": 5, "toAdd": 5},
                    {"album": "2026.8·南京", "year": 2026, "month": 8, "place": "南京", "matched": 7, "toAdd": 7},
                ],
                "folder": data.get("folder"),
                "committed": data["commit"],
            }
        raise AssertionError(action)

    workflow.native = shared_native
    assert workflow.shared_albums_command(argparse.Namespace())["albums"][0]["title"] == "家庭旅行"
    sh_plan = workflow.plan_command(argparse.Namespace(
        files=[], album=None, shared_album="家庭旅行", days=None, limit=12, template=None, template_file=None,
        library=None, include_wechat=False, allow_download=True, include_balanced=False, force_landscape=False,
        incremental=False, reset_incremental=False,
    ))
    sh_job_id = sh_plan["job"]
    assert sh_plan["items"][0]["source"] == "shared-album" and sh_plan["items"][0]["previewOnly"] is False
    sh_args = argparse.Namespace(job=sh_job_id, item=None, commit=True, include_pending=False)
    assert workflow.publish_command(sh_args)["published"] == [1]
    # Attempt 1 fails after clone, saving importedAssetID; Attempt 2 reuses importedAssetID without duplicating
    first_apply = workflow.apply_command(sh_args)
    assert first_apply["items"][0]["status"] == "blocked"
    second_apply = workflow.apply_command(sh_args)
    assert second_apply["items"][0]["status"] == "applied"
    assert second_apply["items"][0]["importedAssetID"] == "personal-clone-99"
    assert second_apply["items"][0]["targetAlbum"] == "共享修图 · 家庭旅行"
    # Replan preserves shared-album source and sharedAlbum name
    sh_replan = workflow.replan_command(argparse.Namespace(
        job=sh_job_id, item=[1], template=None, template_file=None, library=None,
        include_wechat=False, allow_download=False, include_balanced=False, force_landscape=False,
    ))
    assert sh_replan["items"][0]["source"] == "shared-album"
    assert last_photos_payload["source"] == "shared-album" and last_photos_payload["sharedAlbum"] == "家庭旅行"
    # Revert targets importedAssetID (personal library clone), NOT the read-only shared asset ID
    sh_args.item = 1
    assert workflow.revert_command(sh_args)["status"] == "reverted"
    assert reverted_ids == ["personal-clone-99"]
    sh_args.item = None
    assert workflow.cleanup_command(sh_args)["removed"] == 1
    assert workflow.cleanup_command(argparse.Namespace(job=None, item=None, commit=True, include_pending=False, all_review_albums=True))["removed"] == 2

    # WeChat-only archive passes screenshots=False and optional custom album title
    arch = workflow.archive_command(argparse.Namespace(
        days=30, album=None, limit=100, wechat=False, wechat_only=True, wechat_album="微信", library=None, commit=False,
    ))
    assert arch["groups"][0]["album"] == "微信"
    assert last_photos_payload["screenshots"] is False
    assert last_photos_payload["wechatAlbum"] == "微信"
    assert "db" in last_photos_payload

    # Trips automatic GPS location-by-month grouping (zero place args + optional filter)
    trip_auto = workflow.trips_command(argparse.Namespace(
        days=180, from_date=None, to_date=None, place=None, exclude_place=None, include_home=False,
        folder="旅行足迹", min_photos=None, include_screenshots=False, include_videos=False, limit=1000, commit=False,
    ))
    assert [g["album"] for g in trip_auto["groups"]] == ["2026.7·南京", "2026.8·南京"]
    assert "places" not in last_photos_payload
    assert last_photos_payload["includeHome"] is False
    assert last_photos_payload["folder"] == "旅行足迹"
    assert last_photos_payload["cachePath"].endswith("geocode-cache.json")

    trip_out = workflow.trips_command(argparse.Namespace(
        days=None, from_date="2026-07-01", to_date="2026-08-31", place=["南京"], exclude_place=None, include_home=True,
        folder="南京", min_photos=None, include_screenshots=False, include_videos=True, limit=1000, commit=False,
    ))
    assert last_photos_payload["places"] == ["南京"]
    assert last_photos_payload["includeHome"] is True
    assert last_photos_payload["includeVideos"] is True
    assert "fromTimestamp" in last_photos_payload and "toTimestamp" in last_photos_payload

    # LLM iPhone-slider recipe save / list / show / replan --params-file --save-recipe / reuse --recipe / remove
    params_path = Path(temp) / "llm-params.json"
    workflow.write_json(params_path, {
        "exposure": 12, "brilliance": 18, "highlights": -25, "shadows": 20, "warmth": 10, "definition": 12,
    })
    replan_llm = workflow.replan_command(argparse.Namespace(
        job=sh_job_id, item=[1], template=None, template_file=None,
        recipe=None, params_file=str(params_path), save_recipe="nanjing-warm-v1",
        recipe_title="南京暖调通透", recipe_prompt="偏暖一点 天空压暗", overwrite_recipe=False,
        library=None, include_wechat=False, allow_download=False, include_balanced=False, force_landscape=False,
    ))
    assert replan_llm["items"][0]["source"] == "shared-album"
    assert last_photos_payload["recipe"] == "nanjing-warm-v1"
    assert last_photos_payload["parameters"]["warmth"] == 10
    listed = workflow.recipe_command(argparse.Namespace(recipe_action="list"))["recipes"]
    assert len(listed) == 1 and listed[0]["id"] == "nanjing-warm-v1" and listed[0]["title"] == "南京暖调通透"
    shown = workflow.recipe_command(argparse.Namespace(recipe_action="show", name="nanjing-warm-v1"))
    assert shown["adjustments"]["highlights"] == -25
    replan_reuse = workflow.replan_command(argparse.Namespace(
        job=sh_job_id, item=[1], template=None, template_file=None,
        recipe="nanjing-warm-v1", params_file=None, save_recipe=None,
        recipe_title=None, recipe_prompt=None, overwrite_recipe=False,
        library=None, include_wechat=False, allow_download=False, include_balanced=False, force_landscape=False,
    ))
    assert replan_reuse["items"][0]["source"] == "shared-album"
    assert last_photos_payload["recipe"] == "nanjing-warm-v1"
    assert workflow.recipe_command(argparse.Namespace(recipe_action="remove", name="nanjing-warm-v1"))["removed"] is True

    print("All smoke tests passed (HDR Gain Map, iPhone sliders & LLM recipes, paired pending/review sync, Shared Album, WeChat-only, Trips)")
