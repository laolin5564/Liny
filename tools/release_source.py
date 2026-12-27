"""Freeze the working tree used by the native release build and its regression suite."""

import argparse
import hashlib
import os
import re
import shutil
from pathlib import Path


# Include untracked code and local resources. The public source export is a different product.
TREES = ("Android", "Backend", "Client", "Desktop", "Mobile", "Relay", "Resources",
         "Tests", "docs", "examples", "iOS", "tools")
SKIP = {".git", ".build", ".dist", ".gradle", ".venv", "__pycache__", "node_modules",
        ".pytest_cache", ".ruff_cache", "xcuserdata", "build", "dist"}


def inputs(root):
    def unreadable(error):
        raise error

    for item in root.iterdir():
        if item.is_file() and (item.name in {"LICENSE", ".gitignore", ".swift-format"} or item.suffix == ".md"):
            yield item
    for tree in TREES:
        if not (root / tree).is_dir():
            continue
        for parent, dirs, files in os.walk(root / tree, onerror=unreadable):
            dirs[:] = [name for name in dirs if name not in SKIP]
            for name in files:
                path = Path(parent) / name
                if (name == ".DS_Store" or name.startswith(".env") or
                        path.suffix in {".pyc", ".pyo", ".key", ".pem", ".p12", ".pfx", ".keystore", ".jks", ".mobileprovision"}):
                    continue
                if path.relative_to(root).as_posix() in {"Desktop/renderer/ui.js", "Desktop/renderer/ui.js.LEGAL.txt"}:
                    continue
                # Ignore Finder's numbered copies only when the original also exists.
                original = re.sub(r" [0-9]+$", "", path.stem)
                if original != path.stem and path.with_name(original + path.suffix).is_file():
                    continue
                yield path


def inventory(root, copy_to=None):
    lines = []
    for path in sorted(inputs(root)):
        name = path.relative_to(root).as_posix()
        if path.is_symlink() and root not in path.resolve(strict=True).parents:
            raise ValueError(f"源码链接指向工作区之外，无法生成独立快照：{name}")
        data = path.read_bytes()
        lines.append(f"{hashlib.sha256(data).hexdigest()}  {name}\n")
        if copy_to is not None:
            dest = copy_to / name
            dest.parent.mkdir(parents=True, exist_ok=True)
            dest.write_bytes(data)
            shutil.copymode(path, dest)
    return "".join(lines).encode("utf-8")


def verify(root, stamp):
    if hashlib.sha256(inventory(root)).hexdigest() != stamp:
        raise ValueError(f"源码、资源或测试已有变化，请从当前工作区重新构建。检查目录 {root}")


def capture(root, snapshot, manifest):
    snapshot.mkdir()
    records = inventory(root, snapshot)
    stamp = hashlib.sha256(records).hexdigest()
    verify(snapshot, stamp)
    verify(root, stamp)
    manifest.write_bytes(records)
    return stamp


def main():
    parser = argparse.ArgumentParser()
    commands = parser.add_subparsers(dest="operation", required=True)
    freeze = commands.add_parser("capture")
    freeze.add_argument("snapshot", type=Path)
    freeze.add_argument("manifest", type=Path)
    check = commands.add_parser("verify")
    check.add_argument("stamp", type=Path)
    check.add_argument("roots", type=Path, nargs="+")
    args = parser.parse_args()
    try:
        if args.operation == "capture":
            print(capture(Path.cwd(), args.snapshot, args.manifest))
        else:
            stamp = args.stamp.read_text().strip()
            for root in args.roots:
                verify(root.resolve(), stamp)
    except (OSError, ValueError) as exc:
        parser.exit(1, f"发布源码核对失败。{exc}\n")


if __name__ == "__main__":
    main()
