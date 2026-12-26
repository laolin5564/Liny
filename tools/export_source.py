#!/usr/bin/env python3
"""Build an independent, reproducible Liny source distribution from an audited file list."""

import argparse
import os
import plistlib
import posixpath
import re
import stat
import tempfile
import zipfile
from pathlib import Path, PurePosixPath
from urllib.parse import unquote, urlsplit

ROOT = Path(__file__).resolve().parents[1]
MANIFEST = "tools/source-files.txt"
PRIVATE = {
    ".git", ".env", ".dist", ".build", "private", "__pycache__", "xcuserdata",
    "node_modules", ".gradle", "Credentials.json", "local.properties", "android-signing",
    "AGENTS.md", "CLAUDE.md", "PhoneLink.json", "Library.json", "QuotaLogos",
}
SENSITIVE = re.compile(
    rb"-----BEGIN (?:[A-Z0-9 ]+ )?PRIVATE KEY-----|"
    rb"\b(?:sk-(?:proj-|ant-)?[A-Za-z0-9_-]{24,}|gh[pousr]_[A-Za-z0-9]{30,})\b|"
    rb"\b100\.(?:6[4-9]|[789]\d|1[01]\d|12[0-7])\.\d{1,3}\.\d{1,3}\b|"
    rb"(?<![\w.-])[\w.-]+\.ts\.net\b|"
    rb"https?://[a-zA-Z0-9_.-]+:[^@\s/]{12,}@(?!example\.test/)"
)
LINK = re.compile(r"\]\(([^)\s]+)\)")


def sources(root):
    manifest = root / MANIFEST
    if manifest.is_symlink() or manifest.resolve() != manifest:
        raise ValueError("文件清单必须是项目中的普通文件")
    records = {}
    for name in manifest.read_text(encoding="utf-8").splitlines():
        path = PurePosixPath(name)
        if (not name or path.is_absolute() or str(path) != name or "\\" in name
                or ".." in path.parts or PRIVATE.intersection(path.parts)
                or name in records or path.suffix.lower() in {".key", ".pem", ".p12", ".mobileprovision", ".pfx", ".jks", ".keystore", ".apk", ".ipa", ".exe"}):
            raise ValueError(f"清单条目不合规或重复：{name}")
        local = root / path
        if not local.is_file() or local.resolve() != local:
            raise ValueError(f"文件不存在或为链接：{name}")
        content = local.read_bytes()
        if local.suffix != ".png" and SENSITIVE.search(content):
            raise ValueError(f"请检查可能的私密信息：{name}")
        mode = 0o755 if local.stat().st_mode & 0o111 else 0o644
        records[name] = content, mode
    required = {MANIFEST, "LICENSE", "README.md", "Resources/Info.plist", "tools/build.sh"}
    if not required.issubset(records):
        raise ValueError("清单缺少必要文件")
    for name, (content, _) in records.items():
        if name.endswith(".md"):
            for link in LINK.findall(content.decode("utf-8")):
                parsed = urlsplit(link)
                if parsed.scheme or parsed.netloc or not parsed.path:
                    continue
                dest = posixpath.normpath(posixpath.join(posixpath.dirname(name), unquote(parsed.path)))
                if dest not in records and not any(f.startswith(dest + "/") for f in records):
                    raise ValueError(f"文档引用在包内不存在：{name} → {link}")
    return records


def export(root, destination=None):
    records = sources(root)
    version = plistlib.loads(records["Resources/Info.plist"][0])["CFBundleShortVersionString"]
    if not re.fullmatch(r"\d+\.\d+\.\d+", version):
        raise ValueError("版本号无效")
    folder = f"Liny-{version}"
    output = destination or root / ".dist" / f"{folder}-source.zip"
    if output.suffix.lower() != ".zip":
        raise ValueError("输出文件须为 .zip")
    output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=output.parent) as temp:
        package = Path(temp) / "source.zip"
        with zipfile.ZipFile(package, "w") as archive:
            for name, (data, mode) in sorted(records.items()):
                item = zipfile.ZipInfo(f"{folder}/{name}")
                item.create_system = 3
                item.external_attr = (stat.S_IFREG | mode) << 16
                archive.writestr(item, data, compress_type=zipfile.ZIP_DEFLATED, compresslevel=9)
        with zipfile.ZipFile(package) as result:
            if result.testzip() or len(result.namelist()) != len(records):
                raise ValueError("源码包完整性校验失败")
        os.replace(package, output)
    return output, len(records)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description="按公开清单导出 Liny 源码包")
    parser.add_argument("output", nargs="?", type=Path)
    try:
        path, count = export(ROOT, parser.parse_args().output)
        print(f"已导出 {count} 个文件至 {path}")
    except (OSError, ValueError) as error:
        parser.exit(1, f"导出失败。{error}\n")
