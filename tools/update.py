#!/usr/bin/env python3
"""Publish a signed Liny archive to the private update server, or describe one for GitHub.

The server address stays out of the source tree, next to the local signing pin:
~/.config/liny/update.json  {"url": "https://host/updates/", "ssh": "alias", "path": "/srv/liny-updates"}

Public builds read latest.json from whichever GitHub release is marked as the latest one,
so every such release needs this file. Installed copies find no updates without it.
"""

import argparse
import hashlib
import json
import plistlib
import re
import shlex
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
from pathlib import Path
from urllib.parse import quote

import signing

CONFIG = Path.home() / ".config/liny/update.json"
ROOT = Path(__file__).resolve().parents[1]
RELEASES = "https://github.com/laolin5564/Liny/releases/"
PUBLIC = RELEASES + "latest/download/"
BUILD = re.compile(r"\d{1,9}(\.\d{1,9})*")

# Runs on the server. The manifest is replaced last, in one rename, and only if
# nobody else has published since it was read.
STORE = """
import fcntl, hashlib, os, shutil, sys
from pathlib import Path
root, step, name, before, stamp = Path(sys.argv[1]), *sys.argv[2:6]
public = root / "public"
os.umask(0o022)
def digest(file):
    value = hashlib.sha256()
    with file.open("rb") as stream:
        while part := stream.read(1 << 20):
            value.update(part)
    return value.hexdigest()
with (root / ".publish.lock").open("a") as lock:
    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    if step == "archive":
        part = root / "incoming" / (name + ".part")
        with part.open("wb") as stream:
            shutil.copyfileobj(sys.stdin.buffer, stream)
        if digest(part) != name:
            part.unlink()
            sys.exit("上传内容校验不一致")
        part.chmod(0o644)
        part.replace(public / (name + ".zip"))
    else:
        live = public / "latest.json"
        if (digest(live) if live.exists() else "none") != before:
            sys.exit("服务器上的版本已被更新，请重新运行")
        if live.exists():
            shutil.copy2(live, root / "backups" / ("latest-" + stamp + ".json"))
        part = root / "incoming" / "latest.json"
        part.write_bytes(sys.stdin.buffer.read())
        part.chmod(0o644)
        part.replace(live)
"""


def config():
    try:
        value = json.loads(CONFIG.read_text(encoding="utf-8"))
        url, host, path = value["url"], value["ssh"], value["path"]
    except (OSError, ValueError, KeyError, TypeError) as exc:
        raise ValueError(f"缺少更新服务器配置，请检查 {CONFIG}。") from exc
    if not re.fullmatch(r"https://[^\s?#@]+/", url):
        raise ValueError("更新地址须以 https:// 开头、以 / 结尾。")
    if not re.fullmatch(r"[A-Za-z0-9_][\w.@-]*", host) or not path.startswith("/"):
        raise ValueError("更新服务器的 SSH 主机或目录无效。")
    return url, host, path


def address(style):
    return PUBLIC if style == "public" else config()[0]


def order(build):
    if not BUILD.fullmatch(build):
        raise ValueError(f"构建号无效：{build}")
    parts = [int(part) for part in build.split(".")]
    while len(parts) > 1 and parts[-1] == 0:
        parts.pop()
    return parts


def fetch(url):
    request = urllib.request.Request(url, headers={"Cache-Control": "no-cache", "User-Agent": "Liny-publish"})
    try:
        with urllib.request.urlopen(request, timeout=60) as response:
            return response.read()
    except urllib.error.HTTPError as exc:
        if exc.code == 404:
            return None
        raise


def store(host, path, step, name, before, stamp, data):
    command = shlex.join(["python3", "-c", STORE, path, step, name, before, stamp])
    result = subprocess.run(
        ["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", "--", host, command],
        input=data, capture_output=True)
    if result.returncode:
        reason = result.stderr.decode("utf-8", "replace").strip().splitlines()
        raise ValueError("写入更新服务器失败。" + (reason[-1] if reason else ""))


def inspect(archive, url, style="release"):
    """Check the exact bundle users will receive, not the one it was made from."""
    with tempfile.TemporaryDirectory(prefix="liny-update-") as folder:
        subprocess.run(["/usr/bin/ditto", "-x", "-k", archive, folder], check=True)
        if [item.name for item in Path(folder).iterdir()] != ["Liny.app"]:
            raise ValueError("安装包里应当只有 Liny.app。")
        app = Path(folder) / "Liny.app"
        signing.verify(app, style)
        info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    if info.get("LinyUpdateURL") != url:
        raise ValueError(f"这个构建没有写入当前更新地址，装上后将收不到后续更新。请重新构建 {style}。")
    return info


def describe(info, data, live, notes):
    """The facts an installed copy needs. Refuse a build it would not consider newer."""
    notes = notes.strip()
    if not notes:
        raise ValueError("请填写更新说明。")
    build = info["CFBundleVersion"]
    if live is not None:
        current = json.loads(live)
        if order(build) <= order(current["build"]):
            raise ValueError(f"线上已是构建 {current['build']}，新版构建号须更大，当前为 {build}。")
    order(build)
    return {
        "app": signing.BUNDLE,
        "version": info["CFBundleShortVersionString"],
        "build": build,
        "minimumSystem": info["LSMinimumSystemVersion"],
        "size": len(data),
        "sha256": hashlib.sha256(data).hexdigest(),
        "notes": notes,
        "published": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
    }


def encode(release):
    return (json.dumps(release, ensure_ascii=False, indent=2) + "\n").encode("utf-8")


def github(archive, notes):
    info = inspect(archive, PUBLIC, "public")
    release = describe(info, archive.read_bytes(), fetch(PUBLIC + "latest.json"), notes)
    # An address with the version keeps working for copies that saw this release before a newer one came out.
    release["url"] = f"{RELEASES}download/v{release['version']}/{quote(archive.name)}"
    # Windows and Linux only show a reminder. Their packages may skip a version.
    release["desktop"] = json.loads((ROOT / "Desktop/package.json").read_text(encoding="utf-8"))["version"]
    return release


def publish(archive, notes, dry_run=False):
    url, host, path = config()
    info = inspect(archive, url)
    data = archive.read_bytes()
    live = fetch(url + "latest.json")
    release = describe(info, data, live, notes)
    sha, manifest = release["sha256"], encode(release)
    if dry_run:
        return release
    stamp = time.strftime("%Y%m%d-%H%M%S")
    before = hashlib.sha256(live).hexdigest() if live is not None else "none"
    store(host, path, "archive", sha, before, stamp, data)
    # Clients see the new version only after the archive is downloadable through the public address.
    if hashlib.sha256(fetch(url + sha + ".zip") or b"").hexdigest() != sha:
        raise ValueError("安装包已上传，但从更新地址读回的内容不一致。版本信息没有改动。")
    store(host, path, "manifest", sha, before, stamp, manifest)
    if fetch(url + "latest.json") != manifest:
        raise ValueError(f"版本信息已写入，但从更新地址读回的内容不一致。上一份在服务器的 backups/latest-{stamp}.json。")
    return release


def main():
    parser = argparse.ArgumentParser(description="Liny 在线更新发布")
    commands = parser.add_subparsers(dest="operation", required=True)
    for name, text in (("address", "输出构建时写入应用的更新地址"), ("status", "查看线上版本")):
        item = commands.add_parser(name, help=text)
        item.add_argument("style", choices=("release", "public"), nargs="?", default="release")
    page = commands.add_parser("github", help="为 tools/archive.sh 生成的 public 安装包写 latest.json，附到 GitHub 发布页")
    page.add_argument("archive", type=Path, help="文件名须与发布页附件相同")
    page.add_argument("output", type=Path)
    page.add_argument("--notes", type=Path, required=True, help="更新说明文本文件")
    send = commands.add_parser("publish", help="发布 tools/archive.sh 生成的 release 安装包")
    send.add_argument("archive", type=Path)
    send.add_argument("--notes", type=Path, required=True, help="更新说明文本文件")
    send.add_argument("--dry-run", action="store_true", help="只检查，不上传")
    args = parser.parse_args()
    try:
        if args.operation == "address":
            print(address(args.style))
        elif args.operation == "status":
            live = fetch(address(args.style) + "latest.json")
            print(live.decode("utf-8").strip() if live is not None else "还没有发布版本。")
        elif args.operation == "github":
            release = github(args.archive, args.notes.read_text(encoding="utf-8"))
            args.output.write_bytes(encode(release))
            print(f"已生成 Liny {release['version']}（{release['build']}）的版本信息 {args.output}")
        else:
            release = publish(args.archive, args.notes.read_text(encoding="utf-8"), args.dry_run)
            action = "检查通过，未上传" if args.dry_run else "已发布"
            print(f"{action} Liny {release['version']}（{release['build']}） {release['sha256']}")
    except (OSError, ValueError, KeyError, subprocess.CalledProcessError) as exc:
        sys.exit(f"Liny 更新发布失败。{exc}")


if __name__ == "__main__":
    main()
