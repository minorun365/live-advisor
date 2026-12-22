#!/bin/bash
# README の画像（docs/images/panel.png）を今の UI で撮り直す。UI を変えたら毎回流す
# 使い方: scripts/readme-image.sh
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT

"${PROJECT_DIR}/scripts/snapshot.sh" "${WORK}/panel.png" >/dev/null
uv run -q "${PROJECT_DIR}/scripts/readme-image.py" "${WORK}/panel.png" "${PROJECT_DIR}/docs/images/panel.png"
