#!/bin/bash
set -euo pipefail
output_dir=$(cd "${1:?Pass the SS2 output directory}" && pwd)
cd "$(dirname "$0")/.."
python_bin=${PYTHON_BIN:-.venv/bin/python}
"$python_bin" -m pytest -q tools/ss2-to-hesuvi/tests
"$python_bin" - "$output_dir" <<'PY'
from pathlib import Path
import subprocess
import sys
import soundfile

root = Path(sys.argv[1])
presets = sorted(root.rglob("*.wav"))
if len(presets) != 44 or set(root.rglob("*.wav.json")) != {p.with_suffix(".wav.json") for p in presets}:
    sys.exit("Expected 44 SS2 WAVs with matching manifests")
for path in presets:
    info = soundfile.info(path)
    if info.channels != 14 or info.subtype != "FLOAT":
        sys.exit(f"{path} must contain 14 Float32 channels")
subprocess.run(["scripts/verify-spatial-render.sh", *presets], check=True)
PY
