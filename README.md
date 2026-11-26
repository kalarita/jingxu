# 景序 · Jingxu Photos

<img src="assets/jingxu-icon.png" alt="景序图标：两张叠放的山景照片" width="128" height="128">

一个面向 macOS 的照片整理与修图工具。可以通过 Codex Skill、命令行或 Alfred 使用。它用 Apple Vision 在本地识别风景场景，结合每张照片的光线选择修图模板，再用 Core Image 生成供审核的预览。

## 快速开始

需要 macOS 15 或更新版本，以及可用的 Xcode Command Line Tools。工具会在首次运行时用本机 Swift 编译照片助手。

```sh
./scripts/photo doctor
./scripts/photo plan "/path/to/landscape.jpg"
```

`plan` 会返回任务 ID、预览路径和处理报告。光线已经均衡的照片可能跳过，可以用 `--include-balanced` 主动生成预览。文件模式适合验证分类和修图，运行时保留源文件。

要在 Codex 使用，将仓库中受 Git 跟踪的文件放到 Codex 的 `skills/mac-photo-workflow` 目录。以下命令从仓库根目录运行，目标目录已存在时会停止。

```sh
skill_dir="${CODEX_HOME:-$HOME/.codex}/skills/mac-photo-workflow"
mkdir -p "$(dirname "$skill_dir")"
mkdir "$skill_dir" && git archive HEAD | tar -x -C "$skill_dir"
```

安装后可调用 `$mac-photo-workflow`，例如「分析最近三天的风景照，先生成本地预览」。

## Apple Photos 工作流

```sh
./scripts/photo doctor --photos
./scripts/photo plan --days 3 --allow-download
./scripts/photo publish JOB
./scripts/photo publish JOB --commit
```

首次访问图库时，macOS 可能要求授权 **Mac Photo Workflow**。用返回的任务 ID 替换 `JOB`。发布后的预览会进入 **修图 · 待审核**。开启 iCloud 照片时，可以在 iPhone 上查看。把满意的预览加入 **修图 · 通过**，把需要调整的加入 **修图 · 重修**。

```sh
./scripts/photo review JOB
./scripts/photo apply JOB
./scripts/photo apply JOB --commit
```

提交时会检查审核相簿、原照版本和已有编辑。已提交的编辑可以用 `revert JOB --item N --commit` 撤销。HDR 和 RAW 目前只生成预览；Live Photo 在相簿中用静态预览审核。工具支持对通过检查的 SDR Live Photo 写回。

`archive --days 7 --wechat` 可以预演截图和有明确微信来源标记的图片归档，传入 `--commit` 后才会添加到相簿。微信来源依赖系统照片数据库中的可用字段。

## Alfred

```sh
/usr/bin/python3 scripts/build-alfred-workflow.py
open dist/mac-photo-workflow.alfredworkflow
```

导入工作流后，在 Finder 选中一张图片并运行 Universal Action **Mac Photo Workflow — 查看修图预览**。需要 Alfred Powerpack。工作流默认查找安装在 `~/.codex/skills/mac-photo-workflow` 下的 Skill。使用其他位置时，可把工作流环境变量 `PHOTO_SKILL_COMMAND` 设为 `scripts/photo` 的绝对路径。

## 目录

| 路径 | 用途 |
| --- | --- |
| [SKILL.md](SKILL.md) | Codex Skill 入口 |
| [scripts/workflow.py](scripts/workflow.py) | 命令行入口、任务状态和审核流转 |
| [scripts/native/](scripts/native/) | Swift 照片助手，包含 PhotoKit、Vision 和 Core Image 实现 |
| [assets/templates.json](assets/templates.json) | 内置修图模板 |
| [alfred/info.plist](alfred/info.plist) | Alfred 工作流源码 |
| [references/](references/) | 运行说明和模板格式 |

图库助手、任务记录和预览默认存放在 `~/Library/Application Support/Mac Photo Workflow/`，可通过 `MAC_PHOTO_WORKFLOW_STATE` 指向独立目录。分类和渲染在本地执行。只有显式发布的审核预览才会进入系统图库，并随已有的 iCloud 照片配置同步。

## 验证

```sh
/usr/bin/python3 tests/smoke_review.py
```

该命令在临时目录中模拟图库操作，检查预览被替换时拒绝发布、审核冲突时拒绝写回、重复运行只写回一次，以及撤销和清理。真实图库联调需要 macOS 和照片访问权限。用 `doctor` 和本地文件模式可以先验证 Swift 构建、Vision 分类和预览渲染。
