#!/usr/bin/env python3
"""Sign Liny inside out and check that macOS can recognise the next build."""

import argparse
import plistlib
import re
import subprocess
import sys
import tempfile
from pathlib import Path

CODESIGN = "/usr/bin/codesign"
BUNDLE = "cn.laolin.minicode"
PIN = Path.home() / ".config/liny/local-signing.sha1"
PARTS = (
    ("Contents/Helpers/LinyVision", ".vision"),
    ("Contents/Helpers/MiniEngine", ".worker"),
    ("", ""),
)


def identity():
    try:
        value = PIN.read_text().strip().lower()
    except OSError as exc:
        raise ValueError(f"缺少 Liny 本机签名指纹。请恢复原签名身份和 {PIN}。") from exc
    if not re.fullmatch("[0-9a-f]{40}", value):
        raise ValueError("Liny 本机签名指纹无效。")
    return value


def codesign(*args):
    result = subprocess.run([CODESIGN, *args], capture_output=True, text=True)
    if result.returncode:
        raise ValueError(result.stderr.strip() or "签名或校验失败。")
    return result.stderr + result.stdout


def bundle_id(app, debug):
    expected = BUNDLE + (".qa" if debug else "")
    with (app / "Contents/Info.plist").open("rb") as stream:
        actual = plistlib.load(stream).get("CFBundleIdentifier")
    if actual != expected:
        raise ValueError(f"应用标识不匹配，预期 {expected}。")
    return expected


def sign(app, debug=False, *, community=False):
    prefix = bundle_id(app, debug)
    signer = "-" if debug or community else identity()
    for path, suffix in PARTS:
        codesign(
            "--force",
            "--sign",
            signer,
            "--timestamp=none",
            "--identifier",
            prefix + suffix,
            app / path,
        )
    verify(app, debug, community=community)


def requirement(part):
    text = codesign("--display", "-r-", part)
    for line in text.splitlines():
        if line.startswith("designated => "):
            return line.removeprefix("designated => ")
    raise ValueError(f"{part.name} 缺少稳定的指定要求。")


def verify_contents(app):
    try:
        codesign("--verify", "--deep", "--strict", app)
    except ValueError:
        # Synced folders can immediately re-add a Finder flag to the bundle.
        # Verify the original signature as well as a strict archive-equivalent copy.
        attrs = subprocess.run(["/usr/bin/xattr", app], capture_output=True, text=True)
        names = attrs.stdout.splitlines()
        if "com.apple.FinderInfo" not in names or not any(
            name.startswith("com.apple.fileprovider.") for name in names
        ):
            raise
        codesign("--verify", "--deep", app)
        with tempfile.TemporaryDirectory(prefix="liny-verify-") as tmp:
            clean = Path(tmp) / app.name
            copy = subprocess.run(
                ["/usr/bin/ditto", "--norsrc", "--noextattr", app, clean],
                capture_output=True, text=True,
            )
            if copy.returncode:
                raise ValueError(copy.stderr.strip() or "无法复制应用进行签名检查。")
            codesign("--verify", "--deep", "--strict", clean)


def verify(app, debug=False, *, community=False):
    prefix = bundle_id(app, debug)
    verify_contents(app)
    if debug or community:
        return
    pin = identity()
    for path, suffix in PARTS:
        item = app / path
        # Signature integrity alone also passes for ad hoc builds. Check both
        # the signer and what the OS would remember for a later upgrade.
        expected = f'identifier "{prefix + suffix}" and certificate root = H"{pin}"'
        codesign("--verify", "-R=" + expected, item)
        if requirement(item) != expected:
            raise ValueError(
                f"{item.name} 的签名要求发生变化，无法保证升级时身份连续。"
            )


def compare(previous, current):
    verify(previous)
    verify(current)
    for path, suffix in PARTS:
        old, new = previous / path, current / path
        codesign("--verify", "-R=" + requirement(old), new)
        codesign("--verify", "-R=" + requirement(new), old)
        print(f"{BUNDLE + suffix} 两版签名身份互认")


def main():
    parser = argparse.ArgumentParser(description="Liny 本机签名和更新校验")
    parser.add_argument("operation", choices=("sign", "verify", "compare"))
    parser.add_argument("app", type=Path)
    parser.add_argument("update", type=Path, nargs="?")
    style = parser.add_mutually_exclusive_group()
    style.add_argument("--debug", action="store_true")
    style.add_argument("--community", action="store_true")
    args = parser.parse_args()
    try:
        if args.operation == "compare":
            if args.debug or args.community or not args.update:
                parser.error("compare 需要两个正式版应用路径。")
            compare(args.app, args.update)
        else:
            if args.update:
                parser.error("仅 compare 支持第二个路径。")
            action = sign if args.operation == "sign" else verify
            action(args.app, args.debug, community=args.community)
    except (ValueError, OSError, plistlib.InvalidFileException) as exc:
        sys.exit(f"Liny 签名检查失败。{exc}")


if __name__ == "__main__":
    main()
