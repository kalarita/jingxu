#!/usr/bin/env python3
"""Build an importable Alfred workflow from the repository's source plist and icon."""

import argparse
from pathlib import Path
import plistlib
from zipfile import ZIP_DEFLATED, ZipFile


def main():
    root = Path(__file__).resolve().parent.parent
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--output", type=Path, default=root / "dist" / "jingxu-photos.alfredworkflow"
    )
    args = parser.parse_args()
    data = (root / "alfred" / "info.plist").read_bytes()
    plistlib.loads(data)
    icon_path = root / "assets" / "jingxu-icon.png"
    args.output.parent.mkdir(parents=True, exist_ok=True)
    with ZipFile(args.output, "w", compression=ZIP_DEFLATED) as workflow:
        workflow.writestr("info.plist", data)
        if icon_path.is_file():
            workflow.writestr("icon.png", icon_path.read_bytes())
    print(args.output)


if __name__ == "__main__":
    main()
