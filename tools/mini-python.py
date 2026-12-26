#!/usr/bin/env python3
"""Optional relocatable CPython for Bash on a selected remote Claude host."""

import argparse
import hashlib
import os
import subprocess
import sys
import tarfile
import tempfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Backend"))
from transport import for_target

parser = argparse.ArgumentParser()
parser.add_argument(
    "--host", default=os.getenv("LINY_CLAUDE_HOST"), help="SSH 主机别名或 用户名@主机"
)
parser.add_argument(
    "folder",
    type=Path,
    help="A clean standalone CPython install, produced with uv python install --no-bin",
)
args = parser.parse_args()
if not args.host:
    parser.error("请通过 --host 或 LINY_CLAUDE_HOST 指定目标 Mac")
try:
    transport = for_target(args.host)
except ValueError as exc:
    parser.error(str(exc))
p = args.folder.resolve(strict=True)
if (
    not (p / "bin/python3").is_file()
    or not p.name.startswith("cpython-")
    or "macos-aarch64" not in p.name
):
    raise SystemExit("请选择 uv 下载的 macOS arm64 独立解释器目录")
target = '"$HOME/.local/share/minicode/v1/python"'
if (
    transport._ssh(
        f"test -x {target}/bin/python3 && {target}/bin/python3 -B -V || echo absent"
    ).strip()
    != b"absent"
):
    print("MiniCode 已有专用解释器，保留现状。")
    sys.exit(0)
with tempfile.TemporaryFile() as bundle:
    with tarfile.open(fileobj=bundle, mode="w:gz", compresslevel=4) as z:
        for child in sorted(p.iterdir()):
            z.add(child, arcname=child.name)
    bundle.seek(0)
    sha = hashlib.file_digest(bundle, "sha256").hexdigest()
    bundle.seek(0)
    script = f"""set -eu
umask 077
dir="$HOME/.local/share/minicode/v1"
mkdir -p "$dir"
stage=$(mktemp -d "$dir/py.XXXXXXXX")
trap 'rm -rf "$stage"' EXIT
cat > "$stage/pack.tgz"
test "$(/usr/bin/shasum -a 256 <"$stage/pack.tgz" | cut -c 1-64)" = "{sha}"
mkdir "$stage/python"
/usr/bin/tar -xzf "$stage/pack.tgz" -C "$stage/python"
test ! -e "$dir/python"
"$stage/python/bin/python3" -B -c "import ssl, json, sqlite3, sys; print(sys.version.split()[0])"
mv "$stage/python" "$dir/python"
"$dir/python/bin/python3" -B -c "import sys, pathlib; assert pathlib.Path(sys.prefix).resolve() == pathlib.Path.home()/'.local/share/minicode/v1/python'; print('verified')"
"""
    subprocess.run([*transport._SSH, transport._HOST, script], stdin=bundle, check=True)
