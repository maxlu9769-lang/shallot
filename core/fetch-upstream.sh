#!/usr/bin/env bash
# Downloads the Bambu Studio release this app is based on and applies
# core/bambustudio.patch, which builds its slicing core without the desktop parts.
set -euo pipefail
source "$(dirname "$0")/../scripts/env.sh"
COMMIT=2273faba1db5df289d62bb06884547c632bb9768 # 02.09.02.62
PATCH="$ROOT/core/bambustudio.patch"
if [ ! -d "$UPSTREAM/.git" ]; then
  mkdir -p "$SHALLOT_BUILD"; git init -q "$UPSTREAM"
  git -C "$UPSTREAM" remote add origin https://github.com/bambulab/BambuStudio.git
fi
if ! git -C "$UPSTREAM" cat-file -e "$COMMIT^{commit}" 2>/dev/null; then git -C "$UPSTREAM" fetch --depth 1 origin "$COMMIT"; fi
[ "$(git -C "$UPSTREAM" rev-parse HEAD 2>/dev/null)" = "$COMMIT" ] || git -C "$UPSTREAM" checkout -q "$COMMIT"
if git -C "$UPSTREAM" apply --reverse --check "$PATCH" 2>/dev/null; then echo "already patched"
else git -C "$UPSTREAM" apply "$PATCH"; echo "patched"; fi
