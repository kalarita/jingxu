"""Exercise review state with a mocked Photos backend and temporary files."""

import argparse
import importlib.util
import os
from pathlib import Path
import sys
import tempfile

sys.dont_write_bytecode = True
module = Path(__file__).resolve().parents[1] / "scripts" / "workflow.py"
with tempfile.TemporaryDirectory(prefix="photo-state-check-") as temp:
    os.environ["MAC_PHOTO_WORKFLOW_STATE"] = temp
    spec = importlib.util.spec_from_file_location("photo_workflow", module)
    workflow = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(workflow)
    path = workflow.job_directory("123456abcdef")
    path.mkdir(parents=True)
    preview = path / "fixture.jpg"
    preview.write_bytes(b"synthetic-test-only")
    row = {
        "id": "original", "source": "photos", "name": "test", "key": "123456abcdef-0001", "number": 1,
        "filename": "MacPhotoWorkflow-Preview-123456abcdef-0001.jpg", "clippingCap": 0.002,
        "previewSHA256": workflow.hashlib.sha256(preview.read_bytes()).hexdigest(), "version": "current",
        "analysis": {"preview": str(preview), "parameters": {"exposureEV": 0.1}, "decision": "preview", "reason": ""},
    }
    manifest = path / "job.json"
    workflow.write_json(manifest, {"id": path.name, "items": [row], "network": False})
    decision = "pending"
    calls = []

    def native(action, **data):
        calls.append((action, data))
        if action == "publish":
            return {"items": [{"key": row["key"], "previewID": "generated-preview"}]}
        if action == "review":
            return {"items": [{"previewID": "generated-preview", "decision": decision}]}
        if action == "apply":
            assert data["items"][0]["version"] == "current"
            return {"items": [{"key": row["key"], "status": "applied"}]}
        if action == "revert":
            assert data == {"id": "original", "key": row["key"]}
            return {"status": "reverted"}
        if action == "cleanup":
            assert data["items"][0]["previewID"] == "generated-preview"
            return {"removed": 1}
        raise AssertionError(action)

    workflow.native = native
    args = argparse.Namespace(job=path.name, item=None, commit=False, include_pending=False)
    assert workflow.publish_command(args)["publishable"] == [1]
    assert calls == []
    args.commit = True
    preview.write_bytes(b"changed")
    try:
        workflow.publish_command(args)
    except workflow.WorkflowError as error:
        assert "changed" in str(error)
    else:
        raise AssertionError("Altered preview accepted")
    assert calls == []
    preview.write_bytes(b"synthetic-test-only")
    assert workflow.publish_command(args)["published"] == [1]
    assert workflow.apply_command(args)["items"] == []
    decision = "conflict"
    assert workflow.apply_command(args)["items"] == []
    decision = "approved"
    args.commit = False
    assert workflow.apply_command(args)["ready"] == [1]
    args.commit = True
    assert workflow.apply_command(args)["items"] == [{"item": 1, "status": "applied"}]
    assert workflow.apply_command(args)["items"] == []
    args.item = 1
    assert workflow.revert_command(args)["status"] == "reverted"
    assert workflow.revert_command(args)["status"] == "already reverted"
    args.item = None
    assert workflow.cleanup_command(args)["removed"] == 1
    assert workflow.cleanup_command(args)["removed"] == 0
    assert [name for name, _ in calls].count("apply") == 1
    print("Job state, modified-preview rejection, approval conflicts, one-time apply, revert, and cleanup passed")
