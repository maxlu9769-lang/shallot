#!/usr/bin/env bash
# Simulator screenshot, turned upright and scaled down:  simulator/shot.sh NAME [seconds to wait]
sleep "${2:-0}"
source "$(dirname "$0")/../scripts/env.sh"; mkdir -p "$SHALLOT_BUILD/shots"; OUT="$SHALLOT_BUILD/shots/$1.png"
"$(dirname "$0")/sim.sh" screenshot "$OUT" >/dev/null 2>&1
python3 - "$OUT" "${TURN:-270}" <<'P'
import sys
from PIL import Image
im=Image.open(sys.argv[1]).convert("RGB")
# The framebuffer is always portrait; the app is landscape only.
if im.height>im.width: im=im.rotate(int(sys.argv[2]),expand=True)
im.resize((im.width//2,im.height//2),Image.LANCZOS).save(sys.argv[1])
print(sys.argv[1], im.size)
P
