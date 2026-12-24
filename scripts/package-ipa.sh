#!/usr/bin/env bash
# Packs the app built by scripts/build-app.sh into an unsigned IPA.
set -euo pipefail
source "$(dirname "$0")/env.sh"
APP="$SHALLOT_BUILD/app/device/Shallot.app"; OUT="$SHALLOT_BUILD/Shallot-unsigned.ipa"
[ -d "$APP" ] || { echo "Run scripts/build-app.sh first." >&2; exit 1; }
WORK="$(mktemp -d "$SHALLOT_BUILD/ipa.XXXX")"; trap 'rm -rf "$WORK"' EXIT
mkdir "$WORK/Payload"; cp -R "$APP" "$WORK/Payload/"
rm -f "$OUT"; (cd "$WORK" && zip -qr "$OUT" Payload)
echo "built: $OUT"; sha256sum "$OUT"
