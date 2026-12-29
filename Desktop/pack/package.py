#!/usr/bin/env python3
"""Package the same offline Electron payload for Ubuntu/Debian and Windows."""

import argparse
import base64
import hashlib
import json
import os
import shutil
import subprocess
import tarfile
import tempfile
import urllib.request
import zipfile
from pathlib import Path

DESKTOP = Path(__file__).resolve().parents[1]
PACK = DESKTOP / "pack"
ROOT = DESKTOP.parent
BUILD = ROOT / ".build/desktop"
APP = BUILD / "app"
OUTPUT = ROOT / ".dist"
CACHE = Path(os.environ.get("LINY_RUNTIME_CACHE", BUILD / "runtime")).resolve()
PACKAGE = json.loads((DESKTOP / "package.json").read_text(encoding="utf-8"))
VERSION = PACKAGE["version"]
ELECTRON = PACKAGE["devDependencies"]["electron"]
HASHES = {f.lstrip("*"): h for h, f in (line.split() for line in
          (PACK / "runtime.sha256").read_text().splitlines() if line.strip())}
ARCHES = {"x64": "amd64", "arm64": "arm64"}


def checksum(file):
    digest = hashlib.sha256()
    with file.open("rb") as src:
        for chunk in iter(lambda: src.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def runtime(osname, arch):
    name = f"electron-v{ELECTRON}-{osname}-{arch}.zip"
    expected = HASHES[name]
    CACHE.mkdir(parents=True, exist_ok=True)
    archive = CACHE / name
    if not archive.is_file():
        url = f"https://github.com/electron/electron/releases/download/v{ELECTRON}/{name}"
        print("下载", name, flush=True)
        with tempfile.TemporaryDirectory(dir=CACHE) as directory:
            part = Path(directory) / name
            with urllib.request.urlopen(url, timeout=180) as src, part.open("wb") as dst:
                shutil.copyfileobj(src, dst)
            if checksum(part) != expected:
                raise ValueError(f"下载包校验失败 {name}")
            os.replace(part, archive)
    if checksum(archive) != expected:
        raise ValueError(f"缓存校验失败，请检查 {archive}")
    return archive


def install_terminal(app, osname, arch):
    """Use the target's pinned N-API build, never the packaging host's binary."""
    name = f"@lydell/node-pty-{osname}-{arch}"
    lock = json.loads((DESKTOP / "package-lock.json").read_text())
    dependency = lock["packages"]["node_modules/" + name]
    archive = CACHE / Path(dependency["resolved"]).name
    if not archive.exists():
        with tempfile.TemporaryDirectory(dir=CACHE) as directory:
            part = Path(directory) / "pty.tgz"
            urllib.request.urlretrieve(dependency["resolved"], part)
            if "sha512-" + base64.b64encode(hashlib.sha512(part.read_bytes()).digest()).decode() != dependency["integrity"]:
                raise ValueError(f"终端运行时校验失败 {name}")
            os.replace(part, archive)
    if "sha512-" + base64.b64encode(hashlib.sha512(archive.read_bytes()).digest()).decode() != dependency["integrity"]:
        raise ValueError(f"终端运行时校验失败 {name}")
    with tempfile.TemporaryDirectory(dir=app) as directory:
        with tarfile.open(archive) as package:
            package.extractall(directory, filter="data")
        dest = app / "node_modules" / name
        shutil.move(Path(directory) / "package", dest)
        for helper in dest.rglob("spawn-helper"):
            helper.chmod(0o755)


def prepare(osname, arch):
    archive = runtime(osname, arch)
    work = BUILD / f"{osname}-{arch}"
    if work.exists():
        shutil.rmtree(work)
    dest = work / "Liny"
    dest.mkdir(parents=True)
    with zipfile.ZipFile(archive) as package:
        for info in package.infolist():
            item = Path(package.extract(info, dest))
            if osname == "linux" and item.is_file():
                item.chmod(0o755 if info.external_attr >> 16 & 0o111 else 0o644)
    if (dest / "version").read_text().strip() != ELECTRON:
        raise ValueError("运行时版本与清单不符。")
    (dest / "resources/default_app.asar").unlink()
    shutil.copytree(APP, dest / "resources/app", ignore=shutil.ignore_patterns(".DS_Store", "._*"))
    install_terminal(dest / "resources/app", osname, arch)
    if osname == "linux":
        (dest / "electron").rename(dest / "liny")
    else:
        src = dest / "electron.exe"
        subprocess.run(["node", PACK / "windows.mjs", src, dest / "Liny.exe", VERSION], check=True)
        src.unlink()
    return dest


def tree_size(root):
    return sum((p.stat().st_size + 1023) // 1024 for p in root.rglob("*") if p.is_file())


def record(path):
    print(f"{checksum(path)}  {path.name}", flush=True)


def windows(arch, portable_only):
    dest = prepare("win32", arch)
    prefix = f"Liny-{VERSION}-Windows-{arch}"
    portable = OUTPUT / (prefix + "-portable.zip")
    with zipfile.ZipFile(portable, "w", zipfile.ZIP_DEFLATED, compresslevel=5) as archive:
        for f in sorted(dest.rglob("*")):
            if f.is_file():
                archive.write(f, f.relative_to(dest.parent))
    record(portable)
    if portable_only:
        return
    installer = OUTPUT / (prefix + "-setup.exe")
    cleanup = dest.parent / "uninstall.nsh"
    lines = []
    # Remove only known application files, never the user's settings or projects.
    for f in sorted(dest.rglob("*"), reverse=True):
        command = "RMDir" if f.is_dir() else "Delete"
        rel = f.relative_to(dest).as_posix().replace("/", "\\")
        lines.append(f'{command} "$INSTDIR\\{rel}"')
    cleanup.write_text("\n".join(lines) + "\n", encoding="utf-8")
    define = "/D" if os.name == "nt" else "-D"
    settings = dict(PAYLOAD=dest, OUTPUT=installer, VERSION=VERSION, ARCH=arch,
                    SIZE=tree_size(dest), CLEANUP=cleanup)
    subprocess.run(["makensis", "/V2" if os.name == "nt" else "-V2",
                    *(f"{define}{k}={v}" for k, v in settings.items()), "installer.nsi"], cwd=PACK, check=True)
    record(installer)


def ar(dest, parts):
    with dest.open("wb") as archive:
        archive.write(b"!<arch>\n")
        for part in parts:
            length = part.stat().st_size
            header = f"{part.name:<16}{0:<12}{0:<6}{0:<6}{'100644':<8}{length:<10}" + chr(96) + "\n"
            if len(header) != 60:
                raise ValueError("Debian 包头格式错误。")
            archive.write(header.encode("ascii"))
            with part.open("rb") as data:
                shutil.copyfileobj(data, archive, length=1024 * 1024)
            if length % 2:
                archive.write(b"\n")


def deb_mode(info):
    info.uid = info.gid = 0
    info.uname = info.gname = "root"
    info.mode = 0o755 if info.isdir() or info.mode & 0o111 else 0o644
    if info.name.endswith("/chrome-sandbox"):
        info.mode = 0o4755
    return info


def linux(arch, deb_only):
    dest = prepare("linux", arch)
    work = dest.parent
    if not deb_only:
        standalone = OUTPUT / f"Liny-{VERSION}-Linux-{arch}.tar.gz"
        with tarfile.open(standalone, "w:gz", compresslevel=4) as tar:
            def portable(info):
                info = deb_mode(info)
                info.mode &= 0o777
                return info
            tar.add(dest, arcname="Liny", filter=portable)
        record(standalone)

    control = work / "control"
    control.write_text(f"""Package: liny
Version: {VERSION}
Architecture: {ARCHES[arch]}
Maintainer: Liny contributors <liny@example.invalid>
Section: devel
Priority: optional
Installed-Size: {tree_size(dest) + 128}
Depends: libc6, libgtk-3-0 | libgtk-3-0t64, libnotify4, libnss3, libxss1, libxtst6, libatspi2.0-0 | libatspi2.0-0t64, libgbm1, libasound2 | libasound2t64, libx11-xcb1, libdrm2, libxkbcommon0, libxshmfence1, libcups2 | libcups2t64, libsecret-1-0, libcurl4 | libcurl4t64
Recommends: git, fonts-noto-cjk
Description: Liny desktop AI workspace
 Work with official command-line clients and custom API services in local projects.
""", encoding="utf-8")
    entry = work / "liny.desktop"
    entry.write_text("""[Desktop Entry]
Type=Application
Name=Liny
Comment=Local AI development workspace
Comment[zh_CN]=在本机项目中使用多种模型
Exec=/usr/bin/liny
Icon=liny
Categories=Development;Utility;
StartupWMClass=Liny
StartupNotify=true
Terminal=false
""", encoding="utf-8")
    launcher = work / "launcher.sh"
    launcher.write_text('#!/bin/sh\nexec /opt/liny/liny "$@"\n', encoding="utf-8", newline="\n")
    launcher.chmod(0o755)
    binary = work / "debian-binary"
    binary.write_bytes(b"2.0\n")
    meta = work / "control.tar.gz"
    payload = work / "data.tar.gz"
    with tarfile.open(meta, "w:gz", format=tarfile.GNU_FORMAT) as tar:
        tar.add(control, arcname="./control", filter=deb_mode)
    with tarfile.open(payload, "w:gz", format=tarfile.GNU_FORMAT, compresslevel=4) as tar:
        for directory in ("opt", "usr", "usr/bin", "usr/share", "usr/share/applications",
                          "usr/share/icons", "usr/share/icons/hicolor", "usr/share/icons/hicolor/256x256",
                          "usr/share/icons/hicolor/256x256/apps", "usr/share/doc", "usr/share/doc/liny"):
            item = tarfile.TarInfo("./" + directory)
            item.type = tarfile.DIRTYPE
            tar.addfile(deb_mode(item))
        tar.add(dest, arcname="./opt/liny", filter=deb_mode)
        tar.add(entry, arcname="./usr/share/applications/liny.desktop", filter=deb_mode)
        tar.add(launcher, arcname="./usr/bin/liny", filter=deb_mode)
        tar.add(APP / "renderer/liny.png", arcname="./usr/share/icons/hicolor/256x256/apps/liny.png", filter=deb_mode)
        tar.add(APP / "LICENSE", arcname="./usr/share/doc/liny/copyright", filter=deb_mode)
    package = OUTPUT / f"liny_{VERSION}_{ARCHES[arch]}.deb"
    ar(package, [binary, meta, payload])
    record(package)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description="制作 Liny 跨平台安装包")
    parser.add_argument("--platform", choices=["linux", "windows", "all"], default="all")
    parser.add_argument("--arch", choices=["x64", "arm64", "all"], default="all")
    parser.add_argument("--portable-only", action="store_true", help="Windows 仅制作免安装版")
    parser.add_argument("--deb-only", action="store_true", help="Linux 仅制作 deb 包")
    args = parser.parse_args()
    if not (APP / "main.cjs").exists():
        parser.error("请先运行 node pack/bundle.cjs")
    OUTPUT.mkdir(parents=True, exist_ok=True)
    for cpu in ARCHES if args.arch == "all" else [args.arch]:
        if args.platform in {"linux", "all"}:
            linux(cpu, args.deb_only)
        if args.platform in {"windows", "all"}:
            windows(cpu, args.portable_only)
