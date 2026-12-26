"""Gather installed runtime notices alongside the standalone macOS engine."""

import os
import sys
import sysconfig
from importlib import metadata
from pathlib import Path


def notices():
    stdlib = Path(sysconfig.get_path("stdlib"))
    yield f"Python {sys.version.split()[0]}", stdlib / "LICENSE.txt"
    try:
        packer = metadata.distribution("pyinstaller")
    except metadata.PackageNotFoundError:
        print("未找到 PyInstaller 许可。请使用打包时的 Python 环境生成分发包。", file=sys.stderr)
    else:
        for item in packer.files or ():
            if item.name == "COPYING.txt" and ".dist-info" in str(item):
                yield f"PyInstaller {packer.version}", Path(packer.locate_file(item))
                break
    # Homebrew's CPython links the following system packages into the standalone engine.
    prefix = Path(os.environ.get("HOMEBREW_PREFIX", "/opt/homebrew")) / "opt"
    for title, relative in (
        ("OpenSSL", "openssl@3/LICENSE.txt"),
        ("libmpdec", "mpdecimal/COPYRIGHT.txt"),
        ("XZ Utils / liblzma", "xz/COPYING.0BSD"),
        ("Zstandard", "zstd/LICENSE"),
    ):
        if (prefix / relative).is_file():
            yield title, prefix / relative


def main(output):
    materials = []
    for title, file in notices():
        if file.is_file():
            materials.append(title + "\n\n" + file.read_text(encoding="utf-8").strip())
        else:
            print("未找到许可文件 " + title, file=sys.stderr)
    materials.append("SQLite\n\nSQLite is in the public domain. https://sqlite.org/copyright.html")
    output.write_text(("\n\n" + "-" * 72 + "\n\n").join(materials) + "\n", encoding="utf-8")


if __name__ == "__main__":
    main(Path(sys.argv[1]))
