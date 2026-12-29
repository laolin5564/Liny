#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
repo="$PWD"
dest="$1"
mkdir -p "$dest"/{bin,cache}
if [[ -n "${2:-}" ]]; then
  py="$2"
else
  py="$dest/pack-env/bin/python"
fi
if ! test -x "$py"; then
  source_python="${LINY_PYTHON:-}"
  if [[ -z "$source_python" ]]; then
    source_python=/opt/homebrew/opt/python@3.14/bin/python3.14
    if [[ ! -x "$source_python" ]]; then source_python=3.14; fi
  fi
  uv venv --python "$source_python" "$dest/pack-env"
  uv pip install --python "$py" -r "$repo/tools/build-requirements.txt"
fi
"$py" -m PyInstaller --noconfirm --onefile --log-level WARN --additional-hooks-dir "$repo/tools/hooks" --name MiniEngine \
  --paths "$repo/Backend" --add-data "$repo/Backend/remote/control.pl:remote" \
  --add-data "$repo/Backend/remote/worker.pl:remote" --add-data "$repo/Backend/remote/discover.pl:remote" \
  --add-data "$repo/Backend/remote/history.pl:remote" \
  --add-data "$repo/docs/Swarm.md:docs" --add-data "$repo/docs/TeamWorkflow.md:docs" \
  --add-data "$repo/docs/Multi-Model-Orchestration.md:docs" \
  --distpath "$dest/bin" --workpath "$dest/cache" --specpath "$dest/cache" \
  "$repo/Backend/engine.py"
