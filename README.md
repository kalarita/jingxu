# 景序 · Jingxu Photos

<img src="assets/jingxu-icon.png" alt="景序图标：两张叠放的山景照片" width="128" height="128">

一个面向 macOS 15+ 的本地照片整理与自然修图工具。遵循开放 Agent Skills 规范，可通过 Codex、Claude Code、Antigravity、Cursor、Gemini CLI、命令行或 Alfred 使用。它用 Apple Vision 在本地识别风景场景，结合每张照片的光线选择修图模板，再用 Core Image 保留 **Display P3 广色域**与 **HDR Gain Map** 生成审核预览，并在你确认后非破坏性写回 Apple Photos。

## 快速开始

需要 **macOS 15.0 或更新版本**，以及可用的 Xcode Command Line Tools。工具会在首次运行时用本机 Swift 编译照片助手。

```sh
./scripts/photo doctor
./scripts/photo plan "/path/to/landscape.jpg"
```

`plan` 会返回任务 ID、预览路径和处理报告。光线已经均衡的照片可能跳过，可以用 `--include-balanced` 主动生成预览。文件模式适合验证分类和修图，运行时保留源文件。

## 多 Agent 安装（推荐软链接）

本仓库同时兼容主流 Agent 的 Skills 机制。如果你在 Mac 上同时使用多个 Agent，**强烈建议用软链接（`ln -s`）指向同一份源码目录**，避免多份副本版本漂移导致反复重编译并触发 macOS Photos 权限重新授权。

从仓库根目录运行：

```sh
repo_dir="$(pwd)"

# 通用开放标准（Antigravity / Gemini CLI / OpenCode 等）
mkdir -p "$HOME/.agents/skills"
ln -sfn "$repo_dir" "$HOME/.agents/skills/jingxu-photos"

# 按需链接到你使用的其他 Agent
# Codex
mkdir -p "${CODEX_HOME:-$HOME/.codex}/skills"
ln -sfn "$repo_dir" "${CODEX_HOME:-$HOME/.codex}/skills/jingxu-photos"

# Claude Code
mkdir -p "$HOME/.claude/skills"
ln -sfn "$repo_dir" "$HOME/.claude/skills/jingxu-photos"

# Cursor
mkdir -p "$HOME/.cursor/skills"
ln -sfn "$repo_dir" "$HOME/.cursor/skills/jingxu-photos"

# Antigravity 全局配置目录（可选）
mkdir -p "$HOME/.gemini/config/skills"
ln -sfn "$repo_dir" "$HOME/.gemini/config/skills/jingxu-photos"
```

安装后即可在对应 Agent 中触发（例如在 Codex 用 `$jingxu-photos`，或在各 Agent 中直接说「分析最近三天的风景照，先生成本地预览」）。如果 Agent 默认开启 OS 沙箱，首次编译及访问 Apple Photos 时需要在宿主权限下批准执行。

## Apple Photos 工作流

```sh
./scripts/photo doctor --photos
./scripts/photo plan --days 3 --allow-download
./scripts/photo publish JOB
./scripts/photo publish JOB --commit
```

首次访问图库时，macOS 可能要求授权 **Jingxu Photos**。用返回的任务 ID 替换 `JOB`。发布预览时，工具会为预览图加上右下角「**景序 · 预览**」小水印并写入 `jx:` 词头参数关键词与 `[景序]` 说明，同时把**原图与预览一起放进「修图 · 待审核」**（紧邻排列方便左右滑动对比）。你在 iPhone/Mac 上只需把满意的预览加入 **「修图 · 通过」**，把需要微调的加入 **「修图 · 重修」**（并在说明或关键词里直接写调整要求，如 `暗部提亮一点，天空压暗，偏暖`——不含 `jx:` 词头即可），把不想修、保留原图的加入 **「修图 · 不修」**。运行 `review` 时会自动把已分类条目从「待审核」移出，并自动删除「修图 · 不修」里的托管预览（绝不删除原图）。

当「修图 · 重修」里的预览带有你的关键词/说明时，大模型仅负责将其翻译为 **iPhone 照片同款 `-100 ~ +100` 调色参数**（曝光、鲜明度、高光、阴影、对比度、亮度、黑点、饱和度、自然饱和度、色温、色调、清晰度、锐度），交由本地 Core Image 引擎重新渲染（保留 P3 + HDR），并可自动保存为可复用方案（`recipes.json`）：

```sh
./scripts/photo review JOB
./scripts/photo replan JOB --item 1 --params-file adjust.json --save-recipe warm-sunset-v1 --recipe-title "暖调日落"
./scripts/photo recipe list
./scripts/photo plan --days 3 --recipe warm-sunset-v1 --allow-download
./scripts/photo apply JOB
./scripts/photo apply JOB --commit
```

最终写回原照时**不会有任何水印**，提交时会检查审核相簿、原照版本和已有编辑，写回完全非破坏性，随时可用 `revert JOB --item N --commit` 撤销：

- **静态 SDR / Gain Map HDR 照片**（iPhone Smart HDR HEIC/JPEG）：保留 Display P3 色域与 HDR Gain Map 写回（优先 HEIC，回退 JPEG）。
- **Live Photo**：支持 SDR 配对视频 + SDR/Gain Map HDR 静态帧保真写回（动图与 HDR 静态帧同时保留）；HLG / PQ / Dolby Vision HDR 配对视频仍受保护，不降级写回。
- **RAW / ProRAW 与非 Gain Map HDR**：保持只生成预览，不做自动修改写回。

日常整理与维护命令：

```sh
./scripts/photo shared-albums                                    # 列出可用的 iCloud 共享相簿
./scripts/photo plan --shared-album "家庭旅行" --allow-download   # 扫描共享相簿并按模板生成预览（审核通过后 apply 时自动复制到个人图库「共享修图 · 家庭旅行」并保留 HDR/P3 无损写回）
./scripts/photo trips --days 180 --folder "旅行足迹"              # 无需填地名：自动由 GPS 计算去过的城市、自动识别并排除常驻城市，按「2026.7·南京」「2026.8·南京」按月分组预演（加 --include-home 可含常驻地，加 --commit 执行）
./scripts/photo archive --days 30 --wechat-only                  # 仅预演将微信保存的图片归入「微信图片」相簿（可用 --wechat-album 自定义相簿名，加 --commit 执行）
./scripts/photo archive --days 7 --wechat                        # 预演截图与微信图片归档（加 --commit 执行）
./scripts/photo cleanup JOB --commit                             # 删除 Apple Photos 中本任务发布的审核预览
./scripts/photo jobs                                             # 查看本地历史任务与磁盘占用
./scripts/photo prune --days 14                                  # 预演清理 14 天前的本地缓存（加 --commit 执行）
./scripts/photo template remove TEMPLATE_ID                      # 删除自定义模板
```

## Alfred

需要 **Alfred 5.5+ Powerpack**（使用了 Image View 视图与 Universal Action）。

```sh
/usr/bin/python3 scripts/build-alfred-workflow.py
open dist/jingxu-photos.alfredworkflow
```

导入工作流后，在 Finder 选中一张图片并运行 Universal Action **景序 — 查看修图预览**。工作流会自动按优先级查找 `~/.agents/skills/jingxu-photos`、`~/.codex/skills/jingxu-photos`、`~/.claude/skills/jingxu-photos`、`~/.cursor/skills/jingxu-photos` 和 `~/.gemini/config/skills/jingxu-photos`（也兼容旧目录名 `mac-photo-workflow`）。如需指定自定义位置，可将环境变量 `JINGXU_PHOTOS_COMMAND` 设为 `scripts/photo` 的绝对路径。

## 目录

| 路径 | 用途 |
| --- | --- |
| [SKILL.md](SKILL.md) | 跨 Agent Skill 入口 |
| [scripts/workflow.py](scripts/workflow.py) | 命令行入口、任务状态、缓存清理与审核流转 |
| [scripts/native/](scripts/native/) | Swift 照片助手（PhotoKit、Vision、Core Image Display P3 & HDR Gain Map） |
| [assets/templates.json](assets/templates.json) | 内置修图模板 |
| [alfred/info.plist](alfred/info.plist) | Alfred 工作流源码 |
| [references/](references/) | 运行说明和模板格式 |

图库助手、任务记录和本地预览默认存放在 `~/Library/Application Support/Jingxu Photos/`，可通过 `JINGXU_PHOTOS_STATE`（兼容旧变量 `MAC_PHOTO_WORKFLOW_STATE`）指向独立目录。分类和渲染均在本地执行，只有显式发布的审核预览才会进入系统图库，并随已有的 iCloud 照片配置同步。

## 验证

```sh
/usr/bin/python3 tests/smoke_review.py
/usr/bin/python3 tests/test_hdr_pipeline.py
```

- `smoke_review.py` 在临时目录中模拟图库操作，检查预览篡改拦截、Gain Map HDR 放行、RAW/非 Gain Map HDR 拦截、审核冲突、`replan` 不截断、增量重试上限、一次性写回、撤销、图库清理与本地缓存清理。
- `test_hdr_pipeline.py` 编译真实原生助手，合成 Display P3 SDR 与 Display P3 + ISO Gain Map HDR 测试图，端到端验证预览保留 Display P3 色域与 HDR Gain Map（`contentHeadroom > 1.5`）。
