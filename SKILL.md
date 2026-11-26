---
name: mac-photo-workflow
description: Organize, analyze, and naturally enhance landscape photos on macOS. Use for Apple Photos and iCloud Photo Library, local image files or Alfred, screenshot and WeChat album archiving, adaptive editing templates, and reviewing, applying, or reverting photo edits.
---

# macOS 照片整理与修图

Use `scripts/photo` relative to this skill directory. It compiles one native helper and reuses it for Codex and Alfred. The first operation against Photos can require the user to allow **Mac Photo Workflow** in macOS. Use the JSON response as the source of truth.

## Plan and preview

1. Use `photo plan --days 3 --limit 12 --allow-download` for recent iCloud Photos; use `--album "相簿名"` for an entire ordinary album or combine it with an explicit date window. Use `photo plan FILE [FILE ...]` for Finder files. If the user has chosen a single photo for a preview or confirms the scene, `--include-balanced` and `--force-landscape` can override the candidate and landscape heuristics. Quote paths. Pass actual filenames as arguments, not shell expressions.
2. Report the number of previews, skipped photos and any failures. Include the job ID and selected preview links. A plan creates local previews and a job report. Screenshots are excluded from library repair; ordinary photos with balanced tones can be skipped. The report contains local lighting metrics and classification for each image.
3. The engine tries matching recipes first. If there is no usable recipe, or if the user wants a new style, read [Adaptive templates](references/templates.md). Use local reports and a few representative metrics for a proposed rule. Read representative photo pixels only if the user asks for visual judgment or agrees to selected images. Use `template check` for a test recipe, `template add` for a reusable version, and `replan JOB --item N --template NAME` to render a revised preview. If a recipe is only being explored, try it as described in the reference before saving it for general use.

## Review and write back

- Local previews are available in the plan response. If the user requests iPhone or Photos album review, run `photo publish JOB` to list candidates, then `photo publish JOB --commit` to add the selected SDR previews to **修图 · 待审核**. Tell the user to add satisfactory previews to **修图 · 通过** or the others to **修图 · 重修**. Use repeated `--item N` to target a subset. The review preview for a Live Photo is a still JPEG.
- `photo review JOB` reads album membership. A preview in both decision albums is a conflict. `photo apply JOB` lists ready items. If the user asks to apply approved edits, or has already instructed the system to apply them after album approval, use `photo apply JOB --commit`. The helper rechecks membership and the original version, protects existing adjustments, and records the writeback. HDR and RAW are preview-only. Mac and iPhone Photos sync through the user's existing iCloud setup.
- Use `photo replan JOB` for redo/template-needed items after refreshing review. The new job has its own approval. If the user requests a rollback, use `photo revert JOB --item N --commit`. This only reverts a current edit that belongs to that job.
- Use `photo cleanup JOB` to list disposable managed previews, and add `--commit` when the user requests cleanup. Photos may ask them to confirm deletion. Only job-created preview assets are eligible.

## Archive, permissions, and repeat runs

- `photo archive --days 7` previews how screenshots would be filed into **截图归档**. Add `--wechat` to match existing WeChat source metadata; add `--library "/path/Photos Library.photoslibrary"` if the library uses a custom path. Only use `--commit` for a requested archive change. Missing source labels remain unknown; report database access errors without asking for broad disk access.
- Use `photo plan --incremental --days 7 --allow-download` for repeat scans. The first call seeds a date window. Later calls follow the macOS Photos change history and leave unread items queued. Use `--reset-incremental` for a new seed if the token cannot resume. Running this command does not create a recurring schedule.
- For command options, storage locations, Alfred, packaging limits, or unusual outcomes, read [Operations](references/operations.md).
